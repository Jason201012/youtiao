import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/models/task_event.dart';
import 'package:todolist/models/today.dart';
import 'package:todolist/screens/today_screen.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/services/update_checker.dart';
import 'package:todolist/services/update_policy.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/batch_edit_sheet.dart';
import 'package:todolist/widgets/occurrence_sheet.dart';
import 'package:todolist/widgets/stat_card.dart';
import 'package:todolist/widgets/update_download_dialog.dart';

import 'test_helpers.dart';

/// v3.2.4 审计报告修复轮回归测试（2026-12-05）。
///
/// 覆盖：P1-A 换仓分发死锁 / P2-A 无截止计数 / P3-A 清除零变更文案 /
/// P3-B 非循环日完成态 / P3-C 清除截止后日历可见性 / P3-D 回滚误报 /
/// P3-E 无可用直链前置状态 / U-A 大字体 / U-B README 顶栏。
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
    TaskStatus status = TaskStatus.todo,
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
        status: status,
        repeat: repeat,
        repeatMinute: repeatMinute,
        repeatWeekdays: repeatWeekdays,
        skipDates: skipDates,
        doneDates: doneDates,
      );

  // ── P1-A / U-B / P3-E 更新链路 ──────────────────────────────────
  group('P1-A / U-B / P3-E 更新链路', () {
    test('P1-A：作者账号下未来发布仓放行，非作者仓 / 非发布路径仍拒绝', () {
      const apk6 =
          'https://gitee.com/jason1012/youtiao-releases-6/releases/download/v3.2.5/app.apk';
      const rel6 =
          'https://gitee.com/jason1012/youtiao-releases-6/releases/tag/v3.2.5';
      expect(UpdatePolicy.isAllowedApkUrl(apk6), isTrue,
          reason: '枚举白名单会让新仓必须等客户端先升级，形成分发死锁');
      expect(UpdatePolicy.isAllowedReleaseUrl(rel6), isTrue);
      for (final u in <String>[
        'https://gitee.com/jason1012/youtiao-evil/releases/download/v1/a.apk',
        'https://gitee.com/jason1012x/youtiao/releases/download/v1/a.apk',
        'https://gitee.com/attacker/youtiao/releases/download/v1/a.apk',
        'https://gitee.com/jason1012/youtiao/releases/download/v1/a.txt',
        'https://gitee.com/jason1012/youtiao/raw/master/a.apk',
        'https://github.com/jason1012/youtiao/releases/download/v1/a.apk',
      ]) {
        expect(UpdatePolicy.isAllowedApkUrl(u), isFalse, reason: u);
      }
      expect(
          UpdatePolicy.isAllowedReleaseUrl(
              'https://gitee.com/attacker/youtiao/releases/tag/v1'),
          isFalse);
    });

    test('P1-A：parseManifest 保留未来仓直链并兜底当前发布仓 releaseUrl', () {
      const apk =
          'https://gitee.com/jason1012/youtiao-releases-6/releases/download/v3.2.5/app.apk';
      final info = UpdateChecker.parseManifest({
        'version': '3.2.5',
        'apkUrl': apk,
      });
      expect(info, isNotNull);
      expect(info!.apkUrl, apk);
      expect(info.releaseUrl, UpdatePolicy.currentReleaseTagUrl('v3.2.5'));
    });

    test('U-B：README 顶部横幅「最新」链接与当前发布仓一致', () {
      final lines = File('README.md').readAsLinesSync();
      final banner = lines.firstWhere((l) => l.contains('全部发行版列表（最新）'));
      expect(banner, contains(UpdatePolicy.currentReleaseUrlPrefix),
          reason: 'U-B：顶部横幅曾停留在 releases-4，第一眼下载入口落到旧仓');
      expect(banner, isNot(contains('youtiao-releases-4/releases>')));
    });

    test('P3-E：无可用直链文案是前置状态，不冒充下载失败', () {
      expect(UpdateDownloadDialog.noApkUrlMessage,
          contains('未提供可用的应用内下载地址'));
      expect(UpdateDownloadDialog.noApkUrlMessage,
          isNot(contains('下载或安装失败')));
      expect(UpdateDownloadDialog.noApkUrlDetail, contains('未发起下载'));
    });

    testWidgets('P3-E：apkUrl 为 null 时弹窗标题 / 按钮走浏览器兜底', (tester) async {
      final info = UpdateInfo(
        tagName: 'v3.2.5',
        version: '3.2.5',
        apkUrl: null,
        releaseUrl: UpdatePolicy.currentReleaseTagUrl('v3.2.5'),
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => UpdateDownloadDialog.show(ctx, info),
              child: const Text('打开更新弹窗'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开更新弹窗'));
      await tester.pumpAndSettle();
      expect(find.text('无法应用内更新'), findsOneWidget);
      expect(find.textContaining('下载或安装失败'), findsNothing);
      expect(find.text('浏览器下载'), findsOneWidget);
    });
  });

  // ── P2-A / P3-A / P3-C 批量编辑 ─────────────────────────────────
  group('P2-A / P3-A / P3-C 批量编辑', () {
    test('P2-A：无截止 + 明天 + 高优先级 → 计数与两处文案都提示日期未设置', () {
      final tasks = [mk('a'), mk('b')];
      final preview = BatchEditSheet.previewChanges(
        tasks,
        (t) => t.copyWith(priority: Priority.high),
        dateChanging: true,
      );
      expect(preview.$1, 2);
      expect(preview.$2, 0);
      expect(preview.$4, 2,
          reason: '旧实现把 noDueSkipped 锁在 changed==false 分支，真实场景恒为 0');
      expect(preview.$7, 2, reason: 'P2-2：两条都被其它字段更新，无截止且已更新 = 2');
      final confirm = BatchEditSheet.confirmationMessage(
        count: 2,
        willUpdate: preview.$1,
        unchanged: preview.$2,
        dateSkipped: preview.$3,
        dateSkippedUnchanged: preview.$5,
        noDueUnchanged: preview.$6,
        noDueUpdated: preview.$7,
        otherDims: true,
        plusDays: false,
      );
      expect(confirm, contains('2 条无截止日期，未设置日期'));
      final success = BatchEditSheet.successMessage(
        count: 2,
        dateSkipped: preview.$3,
        noDueUpdated: preview.$7,
      );
      expect(success, contains('2 条无截止日期，未设置日期'));
    });

    test('P3-A：全无日期 + 清除时零变更原因不得否定用户操作', () {
      final reason = BatchEditSheet.noChangeReason(
        total: 2,
        dateChanging: false,
        otherDims: false,
        dateSkipped: 0,
        noDueSkipped: 0,
        clearSelected: true,
      );
      expect(reason, isNot('未选择任何要修改的维度'));
      expect(reason, contains('清除'));
      expect(
          BatchEditSheet.noChangeReason(
            total: 2,
            dateChanging: false,
            otherDims: false,
            dateSkipped: 0,
            noDueSkipped: 0,
          ),
          '未选择任何要修改的维度');
    });

    test('P3-C：清除截止后的重复任务仍在循环日出现在 tasksDueOn', () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final src = mk('r',
          due: today.add(const Duration(hours: 9)),
          repeat: RepeatType.weekly,
          repeatWeekdays: [today.weekday],
          repeatMinute: 9 * 60);
      final cleared = BatchEditSheet.applyDueChange(
        src,
        mode: BatchDueMode.clear,
        today: today,
      );
      expect(cleared.dueDate, isNull);
      expect(cleared.isRepeating, isTrue);
      final p = await buildWith([cleared]);
      expect(p.tasksDueOn(today).map((t) => t.id), contains('r'));
      // 非循环日仍不出现；避免把「清除截止」误做成“每天都显示”。
      final other = DateTime(today.year, today.month, today.day + 1);
      expect(p.tasksDueOn(other).map((t) => t.id), isNot(contains('r')));
    });
  });

  // ── P3-B / P3-D 完成态与回滚 ────────────────────────────────────
  group('P3-B / P3-D 完成态与回滚', () {
    test('P3-B：跳过日 + doneDates 命中今天 → 勾选态与今日完成一致', () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final otherWeekday = today.weekday % 7 + 1;
      final p = await buildWith([
        mk('w',
            due: today.add(const Duration(hours: 9)),
            repeat: RepeatType.weekly,
            repeatWeekdays: [otherWeekday],
            repeatMinute: 9 * 60,
            skipDates: [Task.ymdKey(today)],
            doneDates: [Task.ymdKey(today)]),
      ]);
      await p.checkDailyReset();
      final t = p.byId('w')!;
      expect(t.done, isTrue, reason: '今日完成 +1 但任务行未勾选是 P3-B 的分叉');
      expect(t.isDoneOn(today), isTrue);
      expect(isTaskCompletedOn(t, today), isTrue);
      expect(p.todayCompleted, greaterThanOrEqualTo(1));
    });

    test('P3-D：unskip 成功但全量写失败 → 不提示「原日期可能仍为跳过」', () async {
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
      expect(r.unskipSaved, isTrue, reason: 'unskip 内部已成功落盘');
      final msg = rescheduleCopyFailedMessage(
          rollbackFailed: r.rollbackFailed, unskipSaved: r.unskipSaved);
      expect(msg, isNot(contains('原日期可能仍为跳过')));
      expect(msg, contains('写入异常'));
    });

    test('P3-D：unskip 与全量写都失败时才如实提示可能仍为跳过', () async {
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
      p.forceUnskipPersistFailForTest = true;
      p.forceRollbackPersistFailForTest = true;
      final r = await p.rescheduleOnceOccurrence(
          '1', orig.add(const Duration(days: 3)),
          origDay: orig);
      expect(r.rollbackFailed, isTrue);
      expect(r.unskipSaved, isFalse);
      expect(
          rescheduleCopyFailedMessage(
              rollbackFailed: r.rollbackFailed, unskipSaved: r.unskipSaved),
          contains('原日期可能仍为跳过'));
    });
  });

  // ── U-A 大字体 ──────────────────────────────────────────────────
  //
  // U-3（v3.2.8 审计）定案：**保留 `FittedBox(scaleDown)`**，口径统一为
  // 「放不下才降字号」——格子随 textScale 变高（`childAspectRatio` /
  // `minHeight`），只有内容确实超出可用宽度时才按比例缩小，放得下时逐像素
  // 等于用户设定的字号。取舍理由：截断（旧 `maxLines + ellipsis`）会直接丢失
  // KPI 信息，而「极端窄格 + 超大字号」下必然放不下，降字号是可读性的下限。
  // 本组用例的标题随之改写（v3.2.4 时曾主张「完全不缩放」，v3.2.8 起是
  // 「仅在放不下时缩放」），断言不再与标题互相矛盾。
  group('U-A 大字体不被整体缩回默认观感', () {
    testWidgets('统计卡随 textScale 增高、三卡等高且不再缩放文字', (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                children: [
                  Expanded(
                      child: StatCard(
                          value: '12',
                          label: '总数',
                          valueColor: Colors.black)),
                  const SizedBox(width: 8),
                  Expanded(
                      child: StatCard(
                          value: '3',
                          label: '完成',
                          subtitle: '按勾选日统计',
                          valueColor: Colors.black)),
                  const SizedBox(width: 8),
                  Expanded(
                      child: StatCard(
                          value: '1',
                          label: '逾期',
                          valueColor: Colors.black)),
                ],
              ),
            ),
          ),
        ),
      ));
      final cards = find.byType(StatCard);
      expect(cards, findsNWidgets(3));
      final h0 = tester.getSize(cards.at(0)).height;
      expect(tester.getSize(cards.at(1)).height, h0);
      expect(tester.getSize(cards.at(2)).height, h0);
      expect(h0, greaterThan(76),
          reason: '大字体下卡片应变高，而不是把文字缩回默认字号');
      // P3-4（v3.2.6 审计）改口径：数值现在包了一层 `FittedBox(scaleDown)`，
      // 但**放得下时缩放比 = 1.0**（只在极端窄格降字号，替代 v3.2.5 的省略号）。
      // 判据从「不能有 FittedBox」改为「文字仍按 2.0 放大且未被截断」：
      // 48px 字号的单行高度约 56dp，被整体缩回默认字号时会掉到 28dp 以下。
      final valuePara = tester.renderObject<RenderParagraph>(find.text('12'));
      expect(valuePara.size.height, greaterThan(44),
          reason: '数值仍按用户字号渲染（U-A 的原意）；'
              'scaleDown 只在内容放不下时才生效');
      expect(valuePara.didExceedMaxLines, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('今日核心格子 textScale 2.0 下数值完整且无溢出（放不下才降字号）',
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
        habits: const <TodayHabitStatus>[],
      );
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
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
      // P3-3（v3.2.7 审计）改口径：今日核心格的数值也改走 `KpiValueText`
      // （`FittedBox(scaleDown)`），与看板统计卡同源——判据从「不能有 FittedBox」
      // 改为「文字未被截断」：放得下时缩放比 = 1.0，只在极端窄格降字号。
      expect(find.ancestor(of: find.text('85'), matching: find.byType(FittedBox)),
          findsWidgets);
      expect(
          tester
              .renderObject<RenderParagraph>(find.text('85'))
              .didExceedMaxLines,
          isFalse);
      expect(tester.takeException(), isNull);
    });
  });
}
