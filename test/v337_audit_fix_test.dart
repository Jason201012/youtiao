import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/models/task_event.dart';
import 'package:todolist/screens/task_detail_screen.dart';
import 'package:todolist/services/app_version.dart';
import 'package:todolist/services/backup_summary.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/services/task_parser.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';

import 'test_helpers.dart';

/// v3.3.7 双审计报告修复轮回归测试（只写代码轮：不 bump、不 commit、不发版）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.7）》（编号带「v3.3.7 审计」）与
/// 《有条功能与操作审计报告（v3.3.7·补充复审 2026-12-31）》（编号带「v3.3.7 补充复审」）：
/// - 主报告 P2-1：恢复收口改「只提示不自动删」，恢复健康备份的手动连跳/空洞尾巴保留；
/// - 主报告 P3-1：取消暂停（及普通重设暂停、恢复循环）+ 撤销还原窗口内显式撤销记录；
/// - 主报告 P3-2：`endRepeat` 等当次剪枝辅助状态并落 prefs；
/// - 主报告 U-1 / U-2 / U-3：备份写 `appVersion` 激活摘要、空洞尾巴迁移阈值收窄、
///   取消分支 `saved == false` 提示队列与补测盲区；
/// - 补充复审 P2-1 / U-2：`datePickerMonthsToNavigate` 公共助手跨月守护（v333 两个
///   widget 用例已改用 `pickDateInOpenDialog`）；
/// - 补充复审 P3-1 / P3-2 / P3-3：12 点边界（含跨日标志）、2月29日进位校验、倒序区间；
/// - 补充复审 P3-4 / U-2 / U-1：专注暂停恢复时间轴与 pause/resume 首批测试、桌面小组件
///   无截止未完成一次性任务口径。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async => null);

  const secureCh =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(secureCh, (call) async {
    switch (call.method) {
      case 'read':
        return null;
      case 'containsKey':
        return false;
      case 'readAll':
        return <String, String>{};
      default:
        return null;
    }
  });

  late Directory testDocsDir;
  const pathCh = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(pathCh, (call) async => testDocsDir.path);

  const migrationKey = 'pause_window_residual_healed_v335';
  const holeTailKey = 'pause_window_hole_tail_healed_v336';
  const restorePendingKey = 'pause_window_restore_residual_v336';
  const explicitUnskipKey = 'pause_explicit_unskip_days_v336';
  const focusActiveKey = 'focus_active_timer';

  Future<void> resetPrefs({
    bool migrated = true,
    bool holeTailMigrated = true,
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'notifications_enabled': false,
      'sound_enabled': false,
      'samples_seeded_v1': true,
      if (migrated) migrationKey: true,
      if (holeTailMigrated) holeTailKey: true,
    });
    final sp = await SharedPreferences.getInstance();
    assert((sp.getBool(migrationKey) ?? false) == migrated);
    assert((sp.getBool(holeTailKey) ?? false) == holeTailMigrated);
  }

  setUp(() async {
    LocalDatabase.failNextReplaceTasks = false;
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
    testDocsDir =
        Directory.systemTemp.createTempSync('youtiao_v337_test_');
    await resetPrefs();
    await AppVersion.resolve();
    NotificationService.instance.enabled = false;
    NotificationService.instance.clearOccurrenceMemo();
  });

  tearDown(() {
    LocalDatabase.failNextReplaceTasks = false;
    try {
      if (testDocsDir.existsSync()) testDocsDir.deleteSync(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响测试结论
    }
  });

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
  DateTime shiftDay(DateTime d, int n) => addCalendarDays(d, n);

  Task mk(
    String id, {
    String? title,
    DateTime? due,
    RepeatType repeat = RepeatType.none,
    List<int> weekdays = const [],
    int repeatInterval = 1,
    DateTime? repeatAnchor,
    String? repeatUntil,
    String? pausedUntil,
    List<String> skipDates = const [],
  }) =>
      Task(
        id: id,
        title: title ?? '任务$id',
        priority: Priority.medium,
        category: Category.work,
        dueDate: due,
        repeat: repeat,
        repeatWeekdays: weekdays,
        repeatMinute: repeat == RepeatType.none ? null : 9 * 60,
        repeatInterval: repeatInterval,
        repeatAnchor: repeatAnchor,
        repeatUntil: repeatUntil,
        skipDates: skipDates,
        pausedUntil: pausedUntil,
      );

  String backupOf(List<Task> tasks) => jsonEncode({
        'version': 3,
        'app': '有条',
        'tasks': tasks.map((t) => t.toJson()).toList(),
        'trash': <dynamic>[],
        'notifications_enabled': false,
        'sound_enabled': false,
      });

  Future<TaskProvider> buildWith(List<Task> tasks, {bool loadFirst = true}) async {
    final p = TaskProvider();
    if (loadFirst) await p.load();
    await p.restoreFromJson(backupOf(tasks), rescheduleReminders: false);
    return p;
  }

  Widget detailApp(TaskProvider p, String taskId) => MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: p),
          ChangeNotifierProvider<FocusProvider>(create: (_) => FocusProvider()),
          ChangeNotifierProvider<HabitProvider>(create: (_) => HabitProvider()),
        ],
        child: MaterialApp(
          theme: lightTheme,
          home: TaskDetailScreen(taskId: taskId),
        ),
      );

  // ── 主报告 P2-1 恢复只提示不自动删 & U-2 空洞尾巴迁移收窄 ───────────────
  group('P2-1（v3.3.7 审计）恢复窗口外手动跳过保留与空洞尾巴迁移边界', () {
    test('PROBE-1 恢复健康备份（暂停+2、手动连跳+3,+4）→ 缩短到+1 不删 +3,+4（对齐 v3.3.6 V336-CMP-1）',
        () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('h',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 4; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      final p = TaskProvider();
      await p.load();
      final stats = await p.restoreFromJson(backupOf([legacy]),
          rescheduleReminders: false);

      final sp = await SharedPreferences.getInstance();
      expect(stats.suspectedPauseResidualTasks, 1,
          reason: '窗口外有紧邻连续跳过段 → 计数供恢复结果提示');
      expect(sp.getString(restorePendingKey), isNull,
          reason: '只提示不自动删：不再写自动收口记录');

      await p.pauseRepeatsUntil('h', shiftDay(today, 1));
      final t = p.byId('h')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 1)));
      expect(t.skipDates.toSet(), <String>{
        Task.ymdKey(today),
        Task.ymdKey(shiftDay(today, 1)),
        Task.ymdKey(shiftDay(today, 3)),
        Task.ymdKey(shiftDay(today, 4)),
      }, reason: '与 v3.3.6 基线 V336-CMP-1 完全一致：手动 +3,+4 保留');
      expect(t.repeatsOn(shiftDay(today, 3)), isFalse);
      expect(t.repeatsOn(shiftDay(today, 4)), isFalse);
    });

    test('PROBE-2 同一健康备份 → 延长到+3 不吞手动 +4（对齐 V336-CMP-2）', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('h',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 4; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      final p = await buildWith([legacy]);
      await p.pauseRepeatsUntil('h', shiftDay(today, 3));
      final t = p.byId('h')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 3)));
      expect(t.repeatsOn(shiftDay(today, 4)), isFalse,
          reason: '手动 +4 延长后仍在窗口外跳过（修前 v3.3.7 被自动收口删掉）');
      expect(t.skipDates, contains(Task.ymdKey(shiftDay(today, 4))));
    });

    test('PROBE-3 恢复空洞尾巴形态（暂停+1、跳+0,+1,+3..+5）→ 缩短到今天保留 +3..+5（对齐 V336-CMP-3）',
        () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('h',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 1)),
          skipDates: <String>[
            Task.ymdKey(today),
            Task.ymdKey(shiftDay(today, 1)),
            for (var n = 3; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ].toList());
      final p = await buildWith([legacy]);
      await p.pauseRepeatsUntil('h', today);
      final t = p.byId('h')!;
      for (var n = 3; n <= 5; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isFalse,
            reason: '+$n 用户手动跳过在缩短后必须保留（修前 v3.3.7 静默重新出现）');
      }
      expect(t.skipDates, isNot(contains(Task.ymdKey(shiftDay(today, 1)))));
    });

    test('U-2（v3.3.7 审计）空洞尾巴一次性迁移不误删「窗口后仅 +3,+4 两天手动连跳」', () async {
      final today = dayOf(DateTime.now());
      final manual = mk('m',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 1)),
          skipDates: <String>[
            Task.ymdKey(today),
            Task.ymdKey(shiftDay(today, 1)),
            Task.ymdKey(shiftDay(today, 3)),
            Task.ymdKey(shiftDay(today, 4)),
          ]);
      await LocalDatabase.instance
          .replaceTasks([manual], const <Task>[]);
      await resetPrefs(migrated: true, holeTailMigrated: false);

      final p = TaskProvider();
      await p.load();
      expect(p.byId('m')!.skipDates.toSet(), manual.skipDates.toSet(),
          reason: 'U-2 报告反例：窗口内跳过 2 天、尾巴长 2（<3），收紧阈值后不再被一次性迁移误删');
      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(holeTailKey), isTrue);
    });

    test('U-2（v3.3.7 审计）空洞尾巴迁移要求窗口内跳过循环日 ≥2（窗口内仅 1 天跳过不触发）', () async {
      final today = dayOf(DateTime.now());
      final t = mk('m',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 1)),
          skipDates: <String>[
            Task.ymdKey(shiftDay(today, 1)),
            for (var n = 3; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      await LocalDatabase.instance.replaceTasks([t], const <Task>[]);
      await resetPrefs(migrated: true, holeTailMigrated: false);
      final p = TaskProvider();
      await p.load();
      expect(p.byId('m')!.skipDates.toSet(), t.skipDates.toSet(),
          reason: '窗口内只有 +1 一个跳过循环日（<2），不满足收紧后的迁移条件');
    });

    test('无窗口外连续跳过的健康备份不触发疑似提示（suspected == 0），孤立跳过保留', () async {
      final today = dayOf(DateTime.now());
      final normal = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: <String>[
            for (var n = 0; n <= 2; n++) Task.ymdKey(shiftDay(today, n)),
            Task.ymdKey(shiftDay(today, 10)),
          ]);
      final p = TaskProvider();
      await p.load();
      final stats = await p.restoreFromJson(backupOf([normal]),
          rescheduleReminders: false);
      expect(stats.suspectedPauseResidualTasks, 0);
      await p.pauseRepeatsUntil('r', shiftDay(today, 1));
      expect(p.byId('r')!.repeatsOn(shiftDay(today, 10)), isFalse);
    });
  });

  // ── 主报告 P3-1 取消暂停+撤销还原辅助状态 & P3-2 剪枝 & U-3 提示队列 ────
  group('P3-1 / P3-2 / U-3（v3.3.7 审计）窗口辅助状态撤销与剪枝', () {
    test('PROBE-4 取消暂停 + 撤销还原显式撤销记录（内存+prefs），规则往返不复活 +2', () async {
      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final d2 = shiftDay(today, 2);
      final midWeekday = shiftDay(today, 1).weekday;
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily, due: DateTime(today.year, today.month, today.day, 9)),
      ]);

      await p.pauseRepeatsUntil('r', target);
      await p.unskipOccurrence('r', day: d2);
      final d2Key = Task.ymdKey(d2);
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), contains(d2Key));
      final snapshot = p.byId('r')!;
      final unskipsBefore = p.pauseExplicitUnskipsSnapshotFor('r');

      await p.markOccurrenceDone('r', today);
      final r = await p.pauseRepeatsUntil('r', today);
      expect(r.cancelledUntil, target);
      expect(p.byId('r')!.pausedUntil, isNull);
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), isEmpty,
          reason: '取消暂停当下清掉窗口撤销记录（既有行为）');

      // 撤销闭包同序执行：先恢复 Task 快照，再写回显式撤销快照。
      expect(await p.restoreTaskSnapshotPersisted(snapshot), isTrue);
      await p.restorePauseExplicitUnskipsSnapshot('r', unskipsBefore);

      expect(p.byId('r')!.pausedUntil, Task.ymdKey(target));
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), contains(d2Key),
          reason: 'P3-1：撤销后内存显式撤销记录已还原（修前为 null）');
      final sp = await SharedPreferences.getInstance();
      final rawPrefs = sp.getString(explicitUnskipKey);
      expect(rawPrefs, isNotNull);
      expect(jsonDecode(rawPrefs!)['r'], contains(d2Key),
          reason: 'P3-1：prefs 中 pause_explicit_unskip_days_v336 也已还原落盘');

      await p.updateTask(p.byId('r')!.copyWith(
        repeat: RepeatType.weekly,
        repeatWeekdays: [midWeekday],
      ));
      await p.updateTask(p.byId('r')!.copyWith(
        repeat: RepeatType.daily,
        repeatWeekdays: const <int>[],
      ));
      expect(p.byId('r')!.repeatsOn(d2), isTrue,
          reason: 'PROBE-4 核心：撤销后再做规则往返，已撤销的 +2 不得复活为跳过');
      expect(p.byId('r')!.skipDates, isNot(contains(d2Key)));
    });

    testWidgets('widget 端到端：窗口内有撤销日 → 取消暂停 → 点「撤销」→ 撤销记录还原且规则往返保留',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final d2 = shiftDay(today, 2);
      final d2Key = Task.ymdKey(d2);
      final midWeekday = shiftDay(today, 1).weekday;

      final p = (await tester.runAsync(() async {
        final prov = await buildWith([
          mk('r', title: '每日阅读', repeat: RepeatType.daily,
              due: DateTime(today.year, today.month, today.day, 9)),
        ]);
        await prov.pauseRepeatsUntil('r', target);
        await prov.unskipOccurrence('r', day: d2);
        await prov.markOccurrenceDone('r', today);
        return prov;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();
      await pickDateInOpenDialog(tester, today);

      expect(tester.takeException(), isNull);
      expect(find.textContaining('已取消暂停（原至'), findsOneWidget);
      expect(p.byId('r')!.pausedUntil, isNull);

      final undoBtn = find.widgetWithText(SnackBarAction, '撤销');
      expect(undoBtn, findsOneWidget);
      await tester.tap(undoBtn);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
      await tester.pumpAndSettle();

      expect(p.byId('r')!.pausedUntil, Task.ymdKey(target));
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), contains(d2Key),
          reason: '详情页真实 taskUndoAction 接线必须把 unskipsBefore 传进撤销闭包');

      await tester.runAsync(() async {
        await p.updateTask(p.byId('r')!.copyWith(
          repeat: RepeatType.weekly,
          repeatWeekdays: [midWeekday],
        ));
        await p.updateTask(p.byId('r')!.copyWith(
          repeat: RepeatType.daily,
          repeatWeekdays: const <int>[],
        ));
      });
      expect(p.byId('r')!.repeatsOn(d2), isTrue,
          reason: 'UI 撤销后规则往返，+2 仍保持未跳过');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('横向：普通重设暂停窗口的撤销同样还原窗口内显式撤销记录', () async {
      final today = dayOf(DateTime.now());
      final d2 = shiftDay(today, 2);
      final p = await buildWith([mk('r', repeat: RepeatType.daily)]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: d2);

      final snapshot = p.byId('r')!;
      final unskipsBefore = p.pauseExplicitUnskipsSnapshotFor('r');
      // 重设到 +3 会把 +2 重新写进窗口跳过并清掉其显式撤销记录。
      await p.pauseRepeatsUntil('r', shiftDay(today, 3));
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), isEmpty);

      await p.restoreTaskSnapshotPersisted(snapshot);
      await p.restorePauseExplicitUnskipsSnapshot('r', unskipsBefore);
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), contains(Task.ymdKey(d2)));
    });

    test('横向：恢复循环后点撤销一并还原显式撤销记录', () async {
      final today = dayOf(DateTime.now());
      final d2 = shiftDay(today, 2);
      final p = await buildWith([mk('r', repeat: RepeatType.daily)]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: d2);

      final snapshot = p.byId('r')!;
      final unskipsBefore = p.pauseExplicitUnskipsSnapshotFor('r');
      await p.resumeRepeats('r');
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), isEmpty);

      await p.restoreTaskSnapshotPersisted(snapshot);
      await p.restorePauseExplicitUnskipsSnapshot('r', unskipsBefore);
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), contains(Task.ymdKey(d2)));
    });

    test('P3-2（v3.3.7 审计）endRepeat 当次剪枝并落盘 _pauseExplicitUnskips，不等下次 load', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([mk('r', repeat: RepeatType.daily)]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: shiftDay(today, 2));
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString(explicitUnskipKey), isNotNull);

      expect(await p.endRepeat('r'), isTrue);
      expect(p.byId('r')!.pausedUntil, isNull);
      expect(sp.getString(explicitUnskipKey), isNull,
          reason: 'P3-2：endRepeat 后 prefs 当次不再残留该任务的显式撤销记录（修前需下次 load 才清）');
    });

    test('P3-2（v3.3.7 审计）updateTask 改非重复清空 pausedUntil 时当次剪枝 prefs', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([mk('r', repeat: RepeatType.daily)]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: shiftDay(today, 2));
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString(explicitUnskipKey), isNotNull);

      await p.updateTask(p.byId('r')!.copyWith(repeat: RepeatType.none));
      expect(p.byId('r')!.pausedUntil, isNull);
      expect(sp.getString(explicitUnskipKey), isNull,
          reason: 'P3-2：_applyTaskUpdate 清空窗口后当次持久化剪枝结果');
    });

    testWidgets('U-3 #5（v3.3.7 审计）取消分支 saved=false：失败提示先展示，已取消暂停撤销横幅随后入队',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final p = (await tester.runAsync(() async {
        final prov = await buildWith([
          mk('r', title: '每日阅读', repeat: RepeatType.daily,
              due: DateTime(today.year, today.month, today.day, 9)),
        ]);
        await prov.markOccurrenceDone('r', today);
        await prov.pauseRepeatsUntil('r', target);
        return prov;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();

      // 在打开选择器后、点确定写库前注入下一次 replaceTasks 失败。
      LocalDatabase.failNextReplaceTasks = true;
      await pickDateInOpenDialog(tester, today);

      expect(tester.takeException(), isNull);
      expect(p.byId('r')!.pausedUntil, isNull, reason: '内存已执行取消');
      expect(find.textContaining('写入失败：数据未保存'), findsOneWidget,
          reason: 'saved=false 时先弹写入失败提示（队列第 1 位）');
      expect(find.textContaining('已取消暂停'), findsNothing,
          reason: '撤销横幅排在失败提示之后，首屏不抢占（FIFO 队列第 2 位）');

      // 第一条失败提示默认 4 秒，推进 5 秒让它超时收起，第 2 条撤销横幅登场。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.textContaining('写入失败：数据未保存'), findsNothing);
      expect(find.textContaining('已取消暂停（原至'), findsOneWidget,
          reason: '失败提示播完后展示「已取消暂停」横幅，不谎报「无需暂停」');
      expect(find.text('今天已完成，无需暂停'), findsNothing);
      expect(find.widgetWithText(SnackBarAction, '撤销'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── 主报告 U-1 appVersion & 补充复审 U-1 桌面小组件口径 ─────────────────
  group('U-1 备份 appVersion 激活摘要与桌面小组件口径一致', () {
    test('U-1（v3.3.7 审计）backupData 写入非空 appVersion，BackupSummary 显示「应用版本：X」', () async {
      final p = await buildWith([mk('r')]);
      final data = p.backupData();
      final ver = data['appVersion'];
      expect(ver, isA<String>().having((s) => s.isNotEmpty, '非空', isTrue));
      expect(ver, matches(r'^\d+\.\d+\.\d+$'),
          reason: 'appVersion 应来自 pubspec/PackageInfo 的纯版本号（不含 +build）');

      final summary = await BackupSummary.fromMap(
        data,
        currentTaskCount: 1,
        currentHabitCount: 0,
        currentFocusCount: 0,
      );
      expect(summary.appVersion, ver);
      expect(summary.describe(), contains('应用版本：$ver'),
          reason: '修前生产者不写 appVersion，「应用版本：」行永不出现');

      // 旧备份无 appVersion 时不显示该行（向后兼容）。
      final oldData = Map<String, dynamic>.from(data)..remove('appVersion');
      final oldSummary = await BackupSummary.fromMap(oldData,
          currentTaskCount: 1, currentHabitCount: 0, currentFocusCount: 0);
      expect(oldSummary.appVersion, isNull);
      expect(oldSummary.describe(), isNot(contains('应用版本：')));
    });

    test('U-1（v3.3.7 审计）自动快照同源的恢复前快照 payload 同样写入 appVersion', () async {
      final p = await buildWith([mk('r')]);
      final ok = await p.writePreRestoreSnapshot();
      expect(ok, isTrue, reason: '恢复前快照（与自动快照共用 _buildSnapshotPayload）写入成功');
      final preDir = Directory('${testDocsDir.path}/backup/pre-restore');
      final files = preDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList();
      expect(files, isNotEmpty);
      final decoded = jsonDecode(await files.first.readAsString())
          as Map<String, dynamic>;
      expect(decoded['appVersion'], p.backupData()['appVersion'],
          reason: '自动快照 / 恢复前快照 payload 与手动备份同源携带 appVersion');
    });

    test('U-1（v3.3.7 补充复审）桌面小组件纳入「无截止未完成一次性任务」，与 App isTaskEventOn 一致', () {
      final noDue = mk('nd', title: '买牛奶');
      final today = dayOf(DateTime.now());
      expect(isTaskEventOn(noDue, today), isTrue,
          reason: 'App 判据：非重复、无 dueDate、未完成 → 今日事件为 true');

      final ktFile = File(
          'android/app/src/main/kotlin/com/example/todolist/TodayWidgetProvider.kt');
      expect(ktFile.existsSync(), isTrue);
      final src = ktFile.readAsStringSync();
      final start = src.indexOf('private fun isTodayRelevant');
      final end = src.indexOf('private fun titleOf', start);
      expect(start, greaterThan(0));
      expect(end, greaterThan(start));
      final body = src.substring(start, end);
      expect(body, contains('datePart(obj.opt("dueDate")) ?: return true'),
          reason: '无 dueDate 的一次性任务不再被小组件直接排除（走到此处均已过 isActive 未完成判定）');
      expect(body, isNot(contains('datePart(obj.opt("dueDate")) ?: return false')));
    });
  });

  // ── 补充复审 P2-1 日期选择器跨月纯函数守护 ─────────────────────────────
  group('P2-1（v3.3.7 补充复审）DatePicker 跨月导航纯函数守护', () {
    test('连续 730 天：月末日选今天恒需翻回上一个月（months=-1），非月末恒为 0，落点恒为目标年月', () {
      final start = DateTime(2026, 1, 1);
      var monthEndsChecked = 0;
      for (var i = 0; i < 730; i++) {
        final now = addCalendarDays(start, i);
        final today = DateTime(now.year, now.month, now.day);
        final init = addCalendarDays(now, 1); // 详情页 initialDate 真源
        final months = datePickerMonthsToNavigate(today, initialDate: init);
        final landed = DateTime(init.year, init.month + months, 1);
        expect(landed, DateTime(today.year, today.month, 1),
            reason: 'now=$now 导航后必须停在 today 所在月');

        final lastDayOfMonth =
            DateTime(now.year, now.month + 1, 0).day; // 当月最后一天日号
        if (now.day == lastDayOfMonth) {
          monthEndsChecked++;
          expect(init.month == today.month, isFalse,
              reason: '月末时 initialDate（明天）必在下个月，选择器初始显示月 ≠ 今天月');
          expect(months, -1, reason: '月末选今天必须向前翻 1 个月（旧直接点日号写法在此选错月/崩溃）');
        } else {
          expect(months, 0, reason: '非月末 initialDate 与 today 同月，无需翻页');
        }
      }
      expect(monthEndsChecked, greaterThan(20),
          reason: '730 天覆盖约 24 个月末（含闰年 2 月与 28/29/30/31 不同月末）');
    });
  });

  // ── 补充复审 P3-1 / P3-2 / P3-3 自然语言解析边界 ─────────────────────────
  group('P3-1（v3.3.7 补充复审）12 点边界与跨日偏移', () {
    test('晚上/傍晚/夜里 12 点 → 次日 00:00（12点半 → 次日 00:30，12:30 同理）', () {
      final now = DateTime(2026, 12, 31, 18, 0); // 报告 PROBE-P1 基准
      final a = TaskParser.parse('晚上12点 睡觉', now: now);
      expect(a.dueDate, DateTime(2027, 1, 1, 0, 0),
          reason: '修前解析成 2027-01-01 12:00（次日中午），偏 12 小时');
      expect(a.title, '睡觉');

      expect(TaskParser.parse('晚上12点半 睡觉', now: now).dueDate,
          DateTime(2027, 1, 1, 0, 30));
      expect(TaskParser.parse('晚上12:30 睡觉', now: now).dueDate,
          DateTime(2027, 1, 1, 0, 30));
      expect(TaskParser.parse('傍晚12点 收衣服', now: now).dueDate,
          DateTime(2027, 1, 1, 0, 0));
      expect(TaskParser.parse('夜里12点 睡觉', now: now).dueDate,
          DateTime(2027, 1, 1, 0, 0));
      // 即使现在是早晨 08:00，「晚上12点」也指当夜 24:00（明天 00:00），而非已过的今天凌晨。
      expect(
          TaskParser.parse('晚上12点 睡觉', now: DateTime(2026, 12, 31, 8, 0))
              .dueDate,
          DateTime(2027, 1, 1, 0, 0));
    });

    test('上午/早上/早晨 12 点 → 中午 12:00（不再归 0 午夜）；下午/凌晨/中午对照', () {
      final now = DateTime(2026, 12, 31, 18, 0);
      for (final prefix in ['上午', '早上', '早晨']) {
        final r = TaskParser.parse('${prefix}12点 开会', now: now);
        expect(r.dueDate, DateTime(2027, 1, 1, 12, 0),
            reason: '$prefix' '12点 修前被算成 00:00；现按中午 12:00（今天 12 点已过顺延明天）');
        expect(r.dueDate!.hour, 12);
      }
      expect(TaskParser.parse('上午12点半 开会', now: now).dueDate,
          DateTime(2027, 1, 1, 12, 30));
      expect(TaskParser.parse('下午12点 开会', now: now).dueDate,
          DateTime(2027, 1, 1, 12, 0));
      expect(TaskParser.parse('凌晨12点 睡觉', now: now).dueDate,
          DateTime(2027, 1, 1, 0, 0));
      expect(TaskParser.parse('明天中午12点 吃饭', now: now).dueDate,
          DateTime(2027, 1, 1, 12, 0));
    });

    test('显式日期下「晚上12点」落在指定日次日 00:00；凌晨/上午/下午 12 点不跨日', () {
      final now = DateTime(2026, 12, 31, 18, 0);
      expect(TaskParser.parse('1月5日晚上12点 睡觉', now: now).dueDate,
          DateTime(2027, 1, 6, 0, 0),
          reason: '1月5日晚上12点 = 1月5日当夜午夜 = 1月6日 00:00');
      expect(TaskParser.parse('1月5日晚上12点半 睡觉', now: now).dueDate,
          DateTime(2027, 1, 6, 0, 30));
      expect(TaskParser.parse('1月5日凌晨12点 睡觉', now: now).dueDate,
          DateTime(2027, 1, 5, 0, 0));
      expect(TaskParser.parse('1月5日上午12点 开会', now: now).dueDate,
          DateTime(2027, 1, 5, 12, 0));
      expect(TaskParser.parse('1月5日下午12点 开会', now: now).dueDate,
          DateTime(2027, 1, 5, 12, 0));
    });

    test('重复场景「每天晚上12点」repeatMinute 为午夜 0 分钟而非中午 720', () {
      final r = TaskParser.parse('每天晚上12点 睡觉', now: DateTime(2026, 12, 31, 18));
      expect(r.repeat, RepeatType.daily);
      expect(r.repeatMinute, 0);
      expect(TaskParser.parse('每天晚上12点半 睡觉').repeatMinute, 30);
    });
  });

  group('P3-2 / P3-3（v3.3.7 补充复审）2月29日与倒序区间', () {
    test('P3-2 闰年 2/29 之后（now=2028-03-01）输入 2月29日 绝不归一化为次年 3/1', () {
      final r = TaskParser.parse('2月29日 纪念日',
          now: DateTime(2028, 3, 1, 10, 0)); // PROBE-P2 基准
      expect(r.dueDate, isNull,
          reason: '修前进位到 2029 非闰年被 DateTime 归一化成 2029-03-01 静默错记');
      expect(r.title, '2月29日 纪念日', reason: '宁漏勿错，原文完整留在标题');
      expect(r.segments.where((s) => s.kind == TokenKind.date), isEmpty);
    });

    test('P3-2 非闰年（now=2026-12-31）同样不解析 2月29日；闰年 2/29 前与普通日期进位正常', () {
      final nonLeap = TaskParser.parse('2月29日 纪念日',
          now: DateTime(2026, 12, 31, 10, 0)); // PROBE-P2b 基准
      expect(nonLeap.dueDate, isNull);
      expect(nonLeap.title, '2月29日 纪念日');

      final leapBefore = TaskParser.parse('2月29日 纪念日',
          now: DateTime(2028, 1, 15, 10, 0)); // 2028 闰年 2/29 尚未到
      expect(leapBefore.dueDate, DateTime(2028, 2, 29, 9, 0));

      final normalRoll = TaskParser.parse('3月5日 春游',
          now: DateTime(2026, 12, 31, 10, 0));
      expect(normalRoll.dueDate, DateTime(2027, 3, 5, 9, 0),
          reason: '普通月日跨年顺延进位不受新增校验误伤');
    });

    test('P3-3 倒序星期区间「周日~周五」跨到下周（6 天），不再与正序「周五~周日」同结果', () {
      final now = DateTime(2026, 12, 30, 10, 0); // 周三，PROBE-P3 基准
      final rev = TaskParser.parse('周日~周五 出差', now: now);
      final fwd = TaskParser.parse('周五~周日 出差', now: now);

      expect(rev.startDate, DateTime(2027, 1, 3),
          reason: '起点是用户先写的周日（2027-01-03），不被交换');
      expect(rev.startDate!.weekday, 7);
      expect(rev.dueDate, DateTime(2027, 1, 8, 9, 0),
          reason: '终点周五顺延 7 天到下周五 2027-01-08（修前被压成 01-01 周五）');
      expect(rev.dueDate!.weekday, 5);
      expect(rev.title, '出差');

      expect(fwd.startDate, DateTime(2027, 1, 1));
      expect(fwd.dueDate, DateTime(2027, 1, 3, 9, 0));
      expect(rev.dueDate, isNot(fwd.dueDate),
          reason: '修前「周日~周五」与「周五~周日」解析结果完全相同');
    });

    test('P3-3 其它倒序星期顺延 / 同一天 / 具体日期倒序不交换 / 跨年区间 / 起止不倒置', () {
      final now = DateTime(2026, 12, 30, 10, 0); // 周三
      final a = TaskParser.parse('周六~周三 旅行', now: now);
      expect(a.startDate, DateTime(2027, 1, 2)); // 周六
      expect(a.dueDate, DateTime(2027, 1, 6, 9, 0)); // 下周三
      expect(a.dueDate!.difference(a.startDate!).inDays, 4);

      final same = TaskParser.parse('周三~周三 开会', now: now);
      expect(same.startDate, DateTime(2026, 12, 30));
      expect(same.dueDate, DateTime(2026, 12, 30, 9, 0),
          reason: '同日区间保持 1 天，不因顺延规则拉长成 7 天');

      final concreteRev = TaskParser.parse('3月5日-3月1日 出差', now: now);
      expect(concreteRev.startDate, isNull,
          reason: '具体日期倒序放弃区间解析、不静默交换');
      expect(concreteRev.dueDate, DateTime(2027, 3, 5, 9, 0),
          reason: '回落单日期路径取首词 3月5日（修前会被交换成 3/1 起、3/5 止）');

      final crossYear = TaskParser.parse('12月30日~1月2日 跨年',
          now: DateTime(2026, 12, 28, 10, 0));
      expect(crossYear.startDate, DateTime(2026, 12, 30));
      expect(crossYear.dueDate, DateTime(2027, 1, 2, 9, 0));

      for (final s in ['下周日~周一 测试', '明天到后天 出差', '下周一~本周三 计划']) {
        final r = TaskParser.parse(s, now: now);
        if (r.startDate != null) {
          expect(!r.startDate!.isAfter(r.dueDate!), isTrue,
              reason: '$s：任何区间解析结果都不得出现 startDate > dueDate');
        }
      }
    });
  });

  // ── 补充复审 P3-4 / U-2 专注暂停恢复时间轴与测试盲区 ─────────────────────
  group('P3-4 / U-2（v3.3.7 补充复审）pauseTimer / resumeTimer 时间轴与路径覆盖', () {
    Map<String, dynamic> activeJson({
      required int totalSec,
      required int accumSec,
      required int segStartMs,
      required int startedAtMs,
      required int pausedMs,
      bool running = true,
      int interruptCount = 0,
    }) =>
        {
          'totalSec': totalSec,
          'accumulatedSec': accumSec,
          'segmentStartEpochMs': segStartMs,
          'startedAtEpochMs': startedAtMs,
          'pausedMs': pausedMs,
          'pauseStartEpochMs': null,
          'running': running,
          'modeIndex': 0,
          'customSec': totalSec,
          'taskId': null,
          'taskTitle': null,
          'phase': 'focus',
          'focusDoneInCycle': 0,
          'cycleNo': 1,
          'interruptCount': interruptCount,
        };

    test('暂停→恢复→后台跑满后重启 load() 补录：startedAt=首次开始、endedAt=真实跑满（不晚 accumulated 秒）',
        () async {
      final sp = await SharedPreferences.getInstance();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      // 构造物理时间轴完全自洽的杀后台现场：总计划 300s，首段已专注 295s（accumSec），
      // 随后暂停了 30s（pausedMs），于 8 秒前（segStart）恢复最后一段，剩余 5s 在 3 秒前
      // （expectedEndMs）真实跑满，用户在现在（晚于跑满时刻）重开 App 触发 load() 补录。
      const totalSec = 300;
      const accumSec = 295;
      const pausedMsTotal = 30000;
      const remainSec = totalSec - accumSec; // 5
      final segStart = nowMs - 8000; // 最后段恢复起点：8 秒前
      final t0 = segStart - (accumSec * 1000 + pausedMsTotal); // 首次开始 = 恢复点 − 首段 − 暂停
      final expectedEndMs = segStart + remainSec * 1000; // 真实跑满 = 恢复点 + 5s（3 秒前）
      expect(expectedEndMs, lessThan(DateTime.now().millisecondsSinceEpoch));

      await sp.setString(
        focusActiveKey,
        jsonEncode(activeJson(
          totalSec: totalSec,
          accumSec: accumSec,
          segStartMs: segStart,
          startedAtMs: t0,
          pausedMs: pausedMsTotal,
          interruptCount: 0,
        )),
      );

      final p = FocusProvider();
      await p.load();

      expect(p.sessions, hasLength(1), reason: 'load() 检测到后台跑满自动补录 1 条会话');
      final s = p.sessions.single;
      expect(s.completed, isTrue);
      expect(s.durationSec, totalSec);
      expect(s.plannedSec, totalSec);
      expect(s.startedAt.millisecondsSinceEpoch, t0,
          reason: 'P3-4：startedAt 必须是首次开始时刻（修前被写成恢复段起点 segStart）');
      expect(s.endedAt.millisecondsSinceEpoch, expectedEndMs,
          reason: 'P3-4：endedAt 必须是最后段起点 + (total − accumulated)（修前晚 accum=295 秒）');
      expect(s.pausedSec, 30, reason: '累计暂停墙钟 30 秒写入 pausedSec');
      expect(s.endedAt.difference(s.startedAt).inSeconds - s.pausedSec, closeTo(totalSec, 2),
          reason: '时间轴自洽：总跨度 − 暂停 ≈ 有效专注时长（修前 280s − 0 ≠ 300s 或符号颠倒）');
      expect(p.hasActive, isFalse);

      final cells = p.focusExportCells(s);
      expect(cells[4], 5.0, reason: '实际时长列 = durationSec/60（分钟）');
      expect(cells[1], isNot(cells[2]),
          reason: '跨度非零时开始时间与结束时间（分钟粒度）可正常区分，CSV 列不矛盾');
      expect(p.exportCsv(), contains(cells[1].toString()));
      // 同日会话 focusSecOn 全额归当天。
      final day = dayOf(s.endedAt);
      expect(day, dayOf(s.startedAt), reason: '本例时间线不跨午夜（约 5.5 分钟前至 3 秒前）');
      expect(p.focusSecOn(day), s.durationSec);
    });

    test('跨午夜会话归日契约：startedAt 为首次开始 → completedOn / interruptCountOn 归开始日、时长总和守恒',
        () async {
      final p = FocusProvider();
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final yesterday = addCalendarDays(today, -1);
      final s = FocusSession(
        id: 'cross',
        plannedSec: 600,
        durationSec: 600,
        completed: true,
        phase: FocusPhase.focus,
        interruptCount: 2,
        pausedSec: 300, // 跨午夜暂停了 300 秒
        startedAt: yesterday.add(const Duration(hours: 23, minutes: 50)), // 昨天 23:50
        endedAt: today.add(const Duration(minutes: 10)), // 今天 00:10
      );
      await p.addSession(s);

      expect(p.completedOn(yesterday), 1);
      expect(p.completedOn(today), 0,
          reason: '跨午夜番茄按 startedAt（首次开始）归开始日');
      expect(p.interruptCountOn(yesterday), 2);
      expect(p.interruptCountOn(today), 0);
      final sum = p.focusSecOn(yesterday) + p.focusSecOn(today);
      expect(sum, 600, reason: '_secOnDay 跨午夜切分总和守恒、暂停不凭空增时长');
      expect(p.sessionsOn(yesterday).any((e) => e.id == 'cross'), isTrue);
      expect(p.sessionsOn(today).any((e) => e.id == 'cross'), isTrue);
    });

    test('应用内真实 tick：pauseTimer → resumeTimer → 自然跑满，startedAt 保留首次开始时刻（PROBE-F1 路径）',
        () async {
      final p = FocusProvider();
      await p.startTimer(totalSec: 3, modeIndex: 2, customSec: 3);
      expect(p.hasActive, isTrue);

      // 把会话起点整体前移到 1.2 秒前（模拟已专注 1.2 秒），无需真实干等首段。
      final firstStartMs = p.activeStartedAtEpochMs! - 1200;
      p.activeStartedAtEpochMs = firstStartMs;
      p.activeSegmentStartEpochMs = firstStartMs;

      await p.pauseTimer();
      expect(p.activeRunning, isFalse);
      expect(p.activeAccumulatedSec, 1, reason: '首段 1.2s 截断为累计 1 秒');
      expect(p.activeStartedAtEpochMs, firstStartMs, reason: '暂停不清首次开始时刻');

      // 模拟暂停已持续 0.8 秒后立即恢复。
      p.activePauseStartEpochMs = p.activePauseStartEpochMs! - 800;
      await p.resumeTimer();
      expect(p.activeRunning, isTrue);
      expect(p.activeStartedAtEpochMs, firstStartMs,
          reason: 'resumeTimer 不得覆盖 activeStartedAtEpochMs');
      expect(p.activePauseStartEpochMs, isNull);

      // 真实等待剩余约 2 秒让周期 Timer 自然触发 _completeNaturally。
      await Future<void>.delayed(const Duration(milliseconds: 2400));
      expect(p.sessions, hasLength(1),
          reason: '3 秒番茄在暂停恢复后自然跑满并落库 1 条完成记录');
      final s = p.sessions.single;
      expect(s.completed, isTrue);
      expect(s.durationSec, 3);
      expect(s.startedAt.millisecondsSinceEpoch, firstStartMs,
          reason: 'PROBE-F1 核心：startedAt 仍是首次开始（修前被重置成恢复时刻 t_resume，差 ~1.3 秒）');
      final spanMs = s.endedAt.millisecondsSinceEpoch - firstStartMs;
      expect(spanMs, inInclusiveRange(2600, 4000),
          reason: '会话总跨度约 3.2s（1.2s 首段 + 短暂操作 + 2s 尾段），修前仅约 2s');
      expect(p.hasActive, isFalse, reason: '非循环计时自然跑满后清空运行态');
      expect(p.todayCompleted, 1);
      p.activeRunning = false;
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('暂停→恢复→手动停止 stopTimer：按累计专注秒补录未完成会话，跨度含暂停墙钟（pausedSec）', () async {
      final p = FocusProvider();
      await p.startTimer(totalSec: 100, modeIndex: 0, customSec: 100);
      // U-2（v3.3.8 审计）口径变更：旧断言写死「跨度恒等于时长」，导致手动停止会话
      // 跨度不含暂停，而暂停过的完成会话跨度含暂停（两种口径并存无法对账）。现
      // stopTimer 对齐完成路径：startedAt 取首次开始、pausedSec 记录暂停墙钟。
      // 物理时间轴：首次开始 55 秒前 = 首段 30s + 暂停 5s + 尾段 20s。
      p.activeStartedAtEpochMs =
          DateTime.now().millisecondsSinceEpoch - 55000;

      p.activeSegmentStartEpochMs =
          DateTime.now().millisecondsSinceEpoch - 30000; // 30 秒前进入当前段
      await p.pauseTimer();
      expect(p.activeAccumulatedSec, 30);

      p.activePauseStartEpochMs =
          DateTime.now().millisecondsSinceEpoch - 5000;
      await p.resumeTimer();
      p.activeSegmentStartEpochMs =
          DateTime.now().millisecondsSinceEpoch - 20000; // 恢复后再专注 20 秒
      await p.stopTimer();

      expect(p.sessions, hasLength(1));
      final s = p.sessions.single;
      expect(s.completed, isFalse);
      expect(s.durationSec, 50, reason: '首段 30s + 尾段 20s = 50s（不含暂停的 5 秒）');
      expect(s.pausedSec, 5, reason: 'U-2：stopTimer 同样记录暂停墙钟');
      expect(s.endedAt.difference(s.startedAt).inSeconds - s.pausedSec,
          closeTo(50, 2),
          reason: 'U-2：跨度 − 暂停 ≈ 实际专注时长（与完成路径同口径）');
      expect(p.hasActive, isFalse);
    });

    test('暂停中杀进程重启 load()：恢复暂停态与已累计秒数，resumeTimer 后继续计时', () async {
      final p1 = FocusProvider();
      await p1.startTimer(totalSec: 100, modeIndex: 0, customSec: 100);
      p1.activeSegmentStartEpochMs =
          DateTime.now().millisecondsSinceEpoch - 25000;
      await p1.pauseTimer();
      expect(p1.activeAccumulatedSec, 25);
      final firstStart = p1.activeStartedAtEpochMs;
      p1.activeRunning = false; // 防止旧实例残留 tick 干扰（模拟进程已退出）

      final p2 = FocusProvider();
      await p2.load();
      expect(p2.hasActive, isTrue);
      expect(p2.activeRunning, isFalse, reason: '暂停态跨重启保持暂停，不自动偷跑');
      expect(p2.activeAccumulatedSec, 25);
      expect(p2.remainingSec, 75);
      expect(p2.activePauseStartEpochMs, isNotNull,
          reason: '当前暂停段起点持久化恢复，后续 resume 继续累计暂停时长');
      expect(p2.activeStartedAtEpochMs, firstStart);

      await p2.resumeTimer();
      expect(p2.activeRunning, isTrue);
      expect(p2.activeStartedAtEpochMs, firstStart);
      p2.activeRunning = false;
    });

    test('FocusSession.pausedSec 序列化往返、旧数据缺省 0、负数夹取 0', () {
      final now = DateTime(2026, 12, 31, 23, 0);
      final s = FocusSession(
        id: 'p1',
        plannedSec: 100,
        durationSec: 100,
        completed: true,
        pausedSec: 42,
        startedAt: now,
        endedAt: now.add(const Duration(seconds: 142)),
      );
      expect(FocusSession.fromJson(s.toJson()).pausedSec, 42);

      final oldMap = s.toJson()..remove('pausedSec');
      expect(FocusSession.fromJson(oldMap).pausedSec, 0,
          reason: '旧备份 / 旧会话无 pausedSec 字段零迁移兼容');

      final negMap = s.toJson()..['pausedSec'] = -99;
      expect(FocusSession.fromJson(negMap).pausedSec, 0,
          reason: '不可信备份负数夹取为 0');
    });
  });
}
