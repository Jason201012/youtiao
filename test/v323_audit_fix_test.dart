import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/models/habit.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/models/task_event.dart';
import 'package:todolist/models/today.dart';
import 'package:todolist/screens/today_screen.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/services/update_checker.dart';
import 'package:todolist/services/update_policy.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/batch_edit_sheet.dart';
import 'package:todolist/widgets/occurrence_sheet.dart';
import 'package:todolist/widgets/stat_card.dart';

import 'test_helpers.dart';

/// v3.2.3 审计报告修复轮回归测试。
///
/// 覆盖：P1-1 更新白名单 / 兜底 / 解析期拒绝，P2-1 预打卡完成态晋升，
/// P3-1/P3-5 副本失败文案与回滚落盘，P3-2~P3-4 批量文案与清除语义，
/// U-1/U-2/U-3 窄屏布局与完成口径文案。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async => null);

  setUp(() async {
    LocalDatabase.resetMemoryForTest();
    SharedPreferencesStorePlatform.instance =
        InMemorySharedPreferencesStore.empty();
    // SharedPreferences 是进程内单例，换 store 不清缓存。
    await SharedPreferences.getInstance();
    NotificationService.instance.enabled = true;
  });

  Future<TaskProvider> buildWith(List<Task> tasks) async {
    final p = TaskProvider();
    await p.restoreFromJson(
      jsonEncode({
        'version': 2,
        'tasks': tasks.map((t) => t.toJson()).toList(),
        'trash': <dynamic>[],
        'notifications_enabled': false,
      }),
      rescheduleReminders: false,
    );
    return p;
  }

  Task mk(
    String id, {
    DateTime? due,
    DateTime? start,
    TaskStatus status = TaskStatus.todo,
    DateTime? completedAt,
    RepeatType repeat = RepeatType.none,
    int? repeatMinute,
    List<int> repeatWeekdays = const [],
    List<String> skipDates = const [],
    List<String> doneDates = const [],
    Priority priority = Priority.medium,
  }) =>
      Task(
        id: id,
        title: '任务$id',
        priority: priority,
        category: Category.work,
        dueDate: due,
        startDate: start,
        status: status,
        completedAt: completedAt,
        repeat: repeat,
        repeatMinute: repeatMinute,
        repeatWeekdays: repeatWeekdays,
        skipDates: skipDates,
        doneDates: doneDates,
      );

  // ── P1-1 更新分发链 ──────────────────────────────────────────────
  group('P1-1 更新白名单 / 兜底', () {
    test('releases-5 与未来仓的 apkUrl / releaseUrl 放行（P1-A 口径）', () {
      const apk5 =
          'https://gitee.com/jason1012/youtiao-releases-5/releases/download/v3.2.3/app.apk';
      const rel5 =
          'https://gitee.com/jason1012/youtiao-releases-5/releases/tag/v3.2.3';
      expect(UpdatePolicy.isAllowedApkUrl(apk5), isTrue);
      expect(UpdatePolicy.isAllowedReleaseUrl(rel5), isTrue);
      // P1-A（v3.2.4 审计）：旧断言「releases-6 必须拒绝」与新签名信任模型冲突，
      // 已改为作者账号下的模式白名单；非作者仓 / 非 download 路径仍拒绝。
      expect(
          UpdatePolicy.isAllowedApkUrl(
              'https://gitee.com/jason1012/youtiao-releases-6/releases/download/v1.0.0/a.apk'),
          isTrue);
    });

    test('parseManifest 解析阶段丢弃非白名单 apkUrl（不必等下载器失败）', () {
      final info = UpdateChecker.parseManifest({
        'version': '3.2.3',
        'apkUrl': 'https://example.com/evil.apk',
      });
      expect(info, isNotNull);
      expect(info!.apkUrl, isNull,
          reason: '旧实现只查 https，用户点下载后才被拒');
    });

    test('parseManifest 放行白名单内 apkUrl，并在缺 releaseUrl 时兜底当前仓', () {
      const apk5 =
          'https://gitee.com/jason1012/youtiao-releases-5/releases/download/v3.2.3/app.apk';
      final info = UpdateChecker.parseManifest({
        'version': '3.2.3',
        'apkUrl': apk5,
      });
      expect(info!.apkUrl, apk5);
      expect(info.releaseUrl,
          'https://gitee.com/jason1012/youtiao-releases-5/releases/tag/v3.2.3');
      expect(info.releaseUrl, isNot(contains('releases-4')));
    });

    test('currentReleaseTagUrl 净化 tag，兜底不含路径穿越', () {
      final url = UpdatePolicy.currentReleaseTagUrl('../../evil?a=1');
      expect(url, startsWith(UpdatePolicy.currentReleaseUrlPrefix));
      expect(url, isNot(contains('../')));
      expect(url, isNot(contains('?')));
    });
  });

  // ── P2-1 occurrence 完成态晋升 ───────────────────────────────────
  group('P2-1 预打卡 / doneDates 到期晋升', () {
    test('doneDates 命中今天 + status todo → 晋升 done，四个口径一致', () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final p = await buildWith([
        mk('1',
            due: today.add(const Duration(hours: 9)),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            doneDates: [Task.ymdKey(today)]),
      ]);
      expect(p.byId('1')!.done, isFalse);

      await p.checkDailyReset();

      final t = p.byId('1')!;
      expect(t.done, isTrue, reason: 'occurrence 已完成但任务级仍 todo 会四处打架');
      expect(t.completedAt, isNotNull);
      expect(DateTime(t.completedAt!.year, t.completedAt!.month,
              t.completedAt!.day),
          today);
      expect(p.todayCompleted, greaterThanOrEqualTo(1));
      expect(p.todayEventsCompleted, 1);
      final agg = TodayAggregate.fromProviders(
          p, FocusProvider(), HabitProvider());
      expect(agg.pendingTasks.map((e) => e.id), isNot(contains('1')));
      expect(agg.completedToday, greaterThanOrEqualTo(1));
    });

    test('doneDates 命中今天但今天不是循环日 → 仍晋升（P3-B 四口径一致）', () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final otherWeekday = today.weekday % 7 + 1;
      final p = await buildWith([
        mk('w',
            due: today.add(const Duration(hours: 9)),
            repeat: RepeatType.weekly,
            repeatWeekdays: [otherWeekday],
            repeatMinute: 9 * 60,
            doneDates: [Task.ymdKey(today)]),
      ]);
      await p.checkDailyReset();
      // P3-B（v3.2.4 审计）：旧断言「不晋升」编码了缺陷行为——完成日统计
      // 与 isTaskCompletedOn 都记完成，首页行勾选态却未勾选。
      expect(p.byId('w')!.done, isTrue);
      expect(isTaskCompletedOn(p.byId('w')!, today), isTrue);
      expect(p.todayCompleted, greaterThanOrEqualTo(1));
      // 看板完成率分子 / 分母同域：非今日事件不进分子，属刻意口径而非分叉。
      expect(p.todayEventsCompleted, 0);
    });

    test('晋升后落库：重新读库仍是 done', () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final p = await buildWith([
        mk('1', repeat: RepeatType.daily, doneDates: [Task.ymdKey(today)]),
      ]);
      await p.checkDailyReset();
      final loaded = await LocalDatabase.instance.loadTasks();
      expect(loaded.single.id, '1');
      expect(loaded.single.done, isTrue);
    });
  });

  // ── P3-1 / P3-5 改期失败回滚 ─────────────────────────────────────
  group('P3-1 / P3-5 副本失败回滚', () {
    test('回滚文案不再说「已跳过目标日」，并区分最终落盘失败', () {
      expect(rescheduleCopyFailedMessage(rollbackFailed: false),
          contains('原日期保持不变'));
      expect(rescheduleCopyFailedMessage(rollbackFailed: false),
          isNot(contains('已跳过')));
      expect(rescheduleCopyFailedMessage(rollbackFailed: true),
          contains('建议重启后检查'));
    });

    test('unskip 写盘失败后全量写自愈，库里不再残留 skipDates', () async {
      final now = DateTime.now();
      final orig = DateTime(now.year, now.month, now.day);
      final p = await buildWith([
        mk('1',
            due: orig.add(const Duration(hours: 9)),
            repeat: RepeatType.weekly,
            repeatWeekdays: [orig.weekday],
            repeatMinute: 9 * 60),
      ]);
      p.forceRescheduleCopyFailForTest = true;
      // unskip 在内存回滚后返回写盘失败（不改内存），最终全量写应自愈库。
      p.forceUnskipPersistFailForTest = true;

      final r = await p.rescheduleOnceOccurrence(
          '1', orig.add(const Duration(days: 3)),
          origDay: orig);

      expect(r.copyFailed, isTrue);
      expect(r.rollbackFailed, isFalse, reason: '最终全量写已自愈，不应谎报失败');
      expect(p.byId('1')!.skipDates, isEmpty);
      final loaded = await LocalDatabase.instance.loadTasks();
      expect(loaded.single.skipDates, isEmpty,
          reason: '旧实现丢弃 unskip 返回值，库里会永久残留跳过');
    });

    test('最终全量写失败时 rollbackFailed 如实回传', () async {
      final now = DateTime.now();
      final orig = DateTime(now.year, now.month, now.day);
      final p = await buildWith([
        mk('1',
            due: orig.add(const Duration(hours: 9)),
            repeat: RepeatType.weekly,
            repeatWeekdays: [orig.weekday],
            repeatMinute: 9 * 60),
      ]);
      p.forceRescheduleCopyFailForTest = true;
      p.forceRollbackPersistFailForTest = true;

      final r = await p.rescheduleOnceOccurrence(
          '1', orig.add(const Duration(days: 3)),
          origDay: orig);

      expect(r.copyFailed, isTrue);
      expect(r.rollbackFailed, isTrue);
      expect(p.byId('1')!.skipDates, isEmpty, reason: '内存回滚仍应生效');
    });
  });

  // ── P3-2 ~ P3-4 批量编辑 ─────────────────────────────────────────
  group('P3-2~P3-4 批量编辑语义与文案', () {
    test('P3-2 成功文案带出无截止任务未设置日期', () {
      // P2-2（v3.2.5 审计）：入参由「无截止总数」改为「无截止且已被更新」的条数。
      final s = BatchEditSheet.successMessage(
          count: 2, dateSkipped: 0, noDueUpdated: 2);
      expect(s, contains('已更新 2 条任务'));
      expect(s, contains('2 条无截止日期，未设置日期'));
    });

    test('P3-3 确认文案把重复任务日期跳过作为无变化的子集，只说一次', () {
      final s = BatchEditSheet.confirmationMessage(
        count: 2,
        willUpdate: 1,
        unchanged: 1,
        dateSkipped: 1,
        dateSkippedUnchanged: 1,
        noDueUnchanged: 0,
        noDueUpdated: 0,
        otherDims: false,
        plusDays: false,
      );
      expect(s, contains('无变化 1 项（其中 1 条为重复任务，日期未改动）'));
      expect(s, isNot(contains('其它已选字段照常生效')));
    });

    test('P3-3 仅在其它维度真的生效时才说「其它字段照常生效」', () {
      final s = BatchEditSheet.confirmationMessage(
        count: 2,
        willUpdate: 1,
        unchanged: 0,
        dateSkipped: 1,
        dateSkippedUnchanged: 0,
        noDueUnchanged: 0,
        noDueUpdated: 0,
        otherDims: true,
        plusDays: false,
      );
      expect(s, contains('1 条重复任务的日期未改动（其它已选字段照常生效）'));
      expect(s, isNot(contains('无变化')));
    });

    test('P3-4 重复任务 + 清除截止：日期真的被清掉且重复规则保留', () {
      final now = DateTime.now();
      final t = mk('r',
          due: now.add(const Duration(days: 2)),
          start: now.add(const Duration(hours: 2)),
          repeat: RepeatType.daily);
      final next = BatchEditSheet.applyDueChange(
        t,
        mode: BatchDueMode.clear,
        today: now,
      );
      expect(next.dueDate, isNull);
      expect(next.startDate, isNull);
      expect(next.repeat, RepeatType.daily,
          reason: '清除只是移除展示/逾期字段，不改变循环落点');
    });

    test('P3-4 预演把「清除」计入更新，不再算成日期跳过的零变更', () {
      final now = DateTime.now();
      final t = mk('r', due: now, repeat: RepeatType.daily);
      final preview = BatchEditSheet.previewChanges(
        [t],
        (x) => BatchEditSheet.applyDueChange(
          x,
          mode: BatchDueMode.clear,
          today: now,
        ),
        dateChanging: false,
      );
      expect(preview.$1, 1);
      expect(preview.$2, 0);
      expect(preview.$3, 0);
    });

    test('P3-4 改期仍跳过重复任务日期维度（旧口径不回归）', () {
      final now = DateTime.now();
      final t = mk('r', due: now, repeat: RepeatType.daily);
      final next = BatchEditSheet.applyDueChange(
        t,
        mode: BatchDueMode.tomorrow,
        today: now,
      );
      expect(next.dueDate, t.dueDate);
    });
  });

  // ── U-1 / U-2 / U-3 布局与文案 ───────────────────────────────────
  group('U-1/U-2/U-3 窄屏布局与文案', () {
    testWidgets('U-1：三张统计卡固定等高，窄屏 + 大字体无溢出', (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: const TextScaler.linear(1.3)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                children: [
                  Expanded(
                      child: StatCard(
                          value: '12', label: '当日事件总数',
                          valueColor: Colors.black)),
                  const SizedBox(width: 8),
                  Expanded(
                      child: StatCard(
                          value: '3', label: '今日完成', subtitle: '按勾选日统计',
                          valueColor: Colors.black)),
                  const SizedBox(width: 8),
                  Expanded(
                      child: StatCard(
                          value: '1', label: '逾期', valueColor: Colors.black)),
                ],
              ),
            ),
          ),
        ),
      ));
      final cards = find.byType(StatCard);
      expect(cards, findsNWidgets(3));
      final s0 = tester.getSize(cards.at(0));
      final s1 = tester.getSize(cards.at(1));
      final s2 = tester.getSize(cards.at(2));
      expect(s1.height, s0.height);
      expect(s2.height, s0.height);
      expect(tester.takeException(), isNull);
    });

    testWidgets('U-2/U-3：今日核心 320dp + textScale 1.3 无溢出且口径文案准确',
        (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final agg = TodayAggregate(
        date: today,
        pendingTasks: const [],
        completedToday: 3,
        todoCount: 3,
        focusMinutes: 85,
        pomodoroCount: 2,
        focusGoalMinutes: 120,
        sessions: const <FocusSession>[],
        habits: <TodayHabitStatus>[
          TodayHabitStatus(
            habit: Habit(id: 'h', title: '喝水', createdAt: today),
            shouldCheckIn: true,
            checked: true,
            streak: 1,
          ),
        ],
      );
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: const TextScaler.linear(1.3)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                  width: 320,
                  child: TodayCoreGrid(today: agg, accent: Colors.blue)),
            ),
          ),
        ),
      ));
      expect(find.text('今日完成'), findsOneWidget);
      expect(find.text('完成数按勾选日统计（含今日提前勾选）'), findsOneWidget);
      expect(find.text('今日已完成（含提前完成）'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
