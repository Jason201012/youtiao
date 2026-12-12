import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/models/today.dart';
import 'package:todolist/screens/calendar_screen.dart';
import 'package:todolist/screens/today_screen.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/services/update_checker.dart';
import 'package:todolist/services/update_policy.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/stat_card.dart';
import 'package:todolist/widgets/task_toggle_undo.dart';
import 'package:todolist/widgets/today_card.dart';
import 'package:todolist/widgets/update_dialog.dart';

import 'test_helpers.dart';

/// v3.2.6 审计报告修复轮回归测试（2026-12-12）。
///
/// 覆盖《有条功能与操作审计报告（v3.2.6）》的本轮条目：
/// - **P2-1** 首页 TodayCard 右侧入口失去右对齐（v3.2.6 新回归，Wrap 只占内容宽）；
/// - **P2-2** 日历日期弹层勾选「非今天」的重复任务把完成记录写到今天；
/// - **P3-1** APK 直链 / release 页白名单的 `..` 与 `%2f` 路径穿越；
/// - **P3-2** 带 dueDate 的重复任务日历可见性与今日列表 / 小组件不同源；
/// - **P3-3** 日期弹层行副标题丢失「仅开始时间」的时刻；
/// - **P3-4** 大字体 + 窄格下 KPI 数值被省略号吞掉；
/// - **U-1** 今日核心格子默认字号下由垂直居中变成贴顶；
/// - **U-2** 更新弹窗无直链时正文仍写「将升级到 vX」；
/// - **U-3** 日期弹层标题「到期 N 个」把无截止的循环任务计为到期。
///
/// 不落用例的项（同历轮口径）：
/// - **P1-1 存量更新桥接**：属发布侧动作（把 APK 同步到主仓 release / releases-4
///   建说明页），无客户端代码可改；
/// - **Kotlin 侧**（MidnightResetReceiver / TodayWidgetProvider）：本轮未改动，
///   且工程无 Kotlin 单测基建。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async => null);

  setUp(() async {
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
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
    RepeatType repeat = RepeatType.none,
    int? repeatMinute,
    List<int> repeatWeekdays = const [],
    List<String> skipDates = const [],
    List<String> doneDates = const [],
    Priority priority = Priority.medium,
    DateTime? completedAt,
    int? estimateMinutes,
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
        estimateMinutes: estimateMinutes,
      );

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);

  TodayAggregate agg({int completed = 7}) {
    final now = DateTime.now();
    final today = dayOf(now);
    return TodayAggregate(
      date: today,
      pendingTasks: const [],
      completedToday: completed,
      todoCount: completed,
      focusMinutes: 0,
      pomodoroCount: 0,
      focusGoalMinutes: 120,
      sessions: const <FocusSession>[],
      habits: const <TodayHabitStatus>[],
    );
  }

  // ── P2-1 TodayCard 右侧入口对齐 ─────────────────────────────────
  group('P2-1 TodayCard 右侧入口右对齐', () {
    testWidgets('默认字号：入口贴右内边距，不在日期旁留 90dp 空洞', (tester) async {
      tester.view.physicalSize = const Size(360, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MaterialApp(
        theme: lightTheme,
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 360,
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: TodayCard(today: agg()),
              ),
            ),
          ),
        ),
      ));

      final card = tester.getRect(find.byType(TodayCard));
      final entry = tester.getRect(find.byIcon(Symbols.arrow_forward_ios));
      // 卡片 padding = 16dp：入口右缘应落在 card.right − 16 附近。
      // 未修时入口右缘 = 260.3（card.right = 352），空出 91.75dp。
      expect(entry.right, greaterThan(card.right - 17),
          reason: 'Wrap 只占内容宽时 spaceBetween 无空白可分配，'
              '入口退化到紧贴日期（v3.2.6 新回归）');
      expect(tester.takeException(), isNull);
    });
  });

  // ── P3-4 StatCard 数值不得被省略号吞掉 ──────────────────────────
  group('P3-4 StatCard 大字体数值可读', () {
    testWidgets('大字体 + 极窄格：数字完整渲染（降字号而不是省略号）', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 80,
                child: StatCard(
                  value: '1234',
                  label: '计数',
                  valueColor: lightTheme.colorScheme.primary,
                ),
              ),
            ),
          ),
        ),
      ));

      expect(tester.takeException(), isNull);
      final para =
          tester.renderObject<RenderParagraph>(find.text('1234'));
      expect(para.didExceedMaxLines, isFalse,
          reason: '旧实现 maxLines:1 + ellipsis 把 KPI 显示成「1…」，'
              '数字信息直接丢失');
    });

    testWidgets('默认字号：数值仍按原字号渲染（不撤销系统字号）', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MaterialApp(
        theme: lightTheme,
        home: Scaffold(
          body: SizedBox(
            width: 170,
            child: StatCard(
              value: '42',
              label: '今日完成',
              valueColor: lightTheme.colorScheme.primary,
            ),
          ),
        ),
      ));

      final para = tester.renderObject<RenderParagraph>(find.text('42'));
      expect(para.didExceedMaxLines, isFalse);
      expect(tester.takeException(), isNull);
    });
  });

  // ── U-1 今日核心格子垂直居中 ────────────────────────────────────
  group('U-1 今日核心格子垂直居中', () {
    testWidgets('默认字号：内容居中而不是贴顶（与去掉 FittedBox 前的旧版一致）',
        (tester) async {
      tester.view.physicalSize = const Size(400, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MaterialApp(
        theme: lightTheme,
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 320,
              child: TodayCoreGrid(
                today: agg(completed: 7),
                accent: lightTheme.colorScheme.primary,
              ),
            ),
          ),
        ),
      ));

      final value = tester.getRect(find.text('7'));
      final cell = tester.getRect(find
          .ancestor(of: find.text('7'), matching: find.byType(Container))
          .first);
      // 格子高 = (320 − 12) / 2 / 2 = 77；内容高约 42；上下各 8 内边距后
      // 尚有约 19dp 富余。居中 → 值文字顶距格子上缘 ≈ 8 + 9.5 ≈ 17.5；
      // 旧实现 mainAxisAlignment.start → 恒为 8。
      expect(value.top - cell.top, greaterThan(12),
          reason: 'Column 默认 start 在 GridView 紧约束下让内容贴顶');
      expect(tester.takeException(), isNull);
    });
  });

  // ── P3-2 重复任务日历可见性与今日列表同源 ───────────────────────
  group('P3-2 带 dueDate 的重复任务按循环日可见', () {
    test('每日重复 + dueDate：今天之后每个循环日都在 tasksDueOn 里', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('d1',
            due: today.add(const Duration(hours: 9)),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      expect(p.tasksDueOn(today).map((t) => t.id), contains('d1'));
      expect(p.tasksDueOn(today.add(const Duration(days: 3))).map((t) => t.id),
          contains('d1'),
          reason: '旧实现只在 dueDate 那一个占位日返回，'
              '而今日列表 / 小组件（isTaskEventOn）每天都有它');
    });

    test('每周重复 + dueDate：按 repeatWeekdays 而非 dueDate 判定', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = today.add(const Duration(days: 1));
      final p = await buildWith([
        mk('w1',
            due: today,
            repeat: RepeatType.weekly,
            repeatWeekdays: [tomorrow.weekday],
            repeatMinute: 9 * 60),
      ]);
      expect(p.tasksDueOn(tomorrow).map((t) => t.id), contains('w1'),
          reason: 'tomorrow.weekday 是循环日，dueDate 只是占位时刻');
      expect(p.tasksDueOn(today).map((t) => t.id), isNot(contains('w1')),
          reason: '今天不是循环日 → 不得出现（与重复口径一致）');
    });

    test('非重复任务仍按 dueDate 日期相等（口径不变）', () async {
      final today = dayOf(DateTime.now());
      final yesterday = today.subtract(const Duration(days: 1));
      final p = await buildWith([mk('s1', due: yesterday)]);
      expect(p.tasksDueOn(yesterday).map((t) => t.id), contains('s1'));
      expect(p.tasksDueOn(today).map((t) => t.id), isNot(contains('s1')));
    });

    test('重复任务仍不回填历史（v3.2.5 的下界结论不倒退）', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('d2', due: today, repeat: RepeatType.daily, repeatMinute: 9 * 60),
      ]);
      expect(
          p.tasksDueOn(today.subtract(const Duration(days: 30))).map((t) => t.id),
          isNot(contains('d2')));
    });
  });

  // ── P2-2 / P3-3 / U-3 日期弹层（widget） ────────────────────────
  group('P2-2 / P3-3 / U-3 日历日期弹层', () {
    testWidgets('未来循环日勾选写目标日；副标题含「HH:mm 起」；标题为「当天 N 个」',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      // 下个月 1 号：必然晚于今天，且一定能通过「下个月」按钮进入视图。
      final target = DateTime(today.year, today.month + 1, 1);

      final p = (await tester.runAsync(() => buildWith([
            mk('r9',
                start: DateTime(today.year, today.month, today.day, 14, 0),
                repeat: RepeatType.daily),
          ])))!;

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: p),
          ChangeNotifierProvider<FocusProvider>(create: (_) => FocusProvider()),
        ],
        child: MaterialApp(
          theme: lightTheme,
          home: const Scaffold(body: CalendarScreen()),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('下个月'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(
          ValueKey('cal-month-cell-${target.year}-${target.month}-${target.day}')));
      await tester.pumpAndSettle();

      expect(find.text('当天 1 个'), findsOneWidget,
          reason: 'U-3：旧文案「到期 1 个」把无截止日期的循环任务算成「到期」');
      expect(find.text('工作 · 14:00 起'), findsOneWidget,
          reason: 'P3-3：旧实现弹层副标题只读 dueDate，'
              '「仅开始时间」的任务在这里整段丢时刻');

      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      await tester.pumpAndSettle();

      final after = p.byId('r9')!;
      expect(after.isDoneOn(target), isTrue);
      expect(after.isDoneOn(today), isFalse,
          reason: 'P2-2：旧实现 toggleDone 固定用 now() 写完成记录，'
              '未来日勾选会把 doneDates 写到今天');
      expect(after.done, isFalse,
          reason: '未来日标记完成不得把任务级 status 置 done——'
              '否则该日之后所有日期都显示已勾选');
      expect(find.textContaining('已完成「任务r9」'), findsOneWidget,
          reason: '按目标日的撤销入口仍然就位');
    });
  });

  // ── P3-3 时刻文案单一真源（纯函数） ─────────────────────────────
  group('P3-3 时刻文案与任务条同源', () {
    test('仅开始时刻：任务条与弹层副标题都带「HH:mm 起」', () {
      final today = dayOf(DateTime.now());
      final t = mk('s',
          start: DateTime(today.year, today.month, today.day, 14, 0),
          repeat: RepeatType.daily);
      expect(calendarChipTimeLabel(t), '14:00 起');
      expect(calendarTimeLabel(t), '14:00 起');
      expect(calendarRowSubtitle(t), '工作 · 14:00 起');
    });

    test('带时刻的截止：副标题与任务条同源；无时刻只剩分类', () {
      final today = dayOf(DateTime.now());
      final withTime = mk('d',
          due: DateTime(today.year, today.month, today.day, 9, 30));
      expect(calendarChipTimeLabel(withTime), '09:30');
      expect(calendarRowSubtitle(withTime), '工作 · 09:30');

      final noTime = mk('n', due: today);
      expect(calendarChipTimeLabel(noTime), '');
      expect(calendarRowSubtitle(noTime), '工作',
          reason: '纯日期形态不显示多余时刻（与 P3-16 判据同源）');
    });

    test('跨天区间：任务条显示日期带，副标题不重复日期', () {
      final today = dayOf(DateTime.now());
      final span = mk('sp',
          start: DateTime(today.year, today.month, today.day - 2),
          due: today);
      expect(calendarChipTimeLabel(span), isNot(''));
      expect(calendarChipTimeLabel(span), contains('-'));
      expect(calendarRowSubtitle(span), '工作');
    });
  });

  // ── U-3 条数文案（纯函数） ─────────────────────────────────────
  group('U-3 日期弹层条数文案', () {
    test('总数按列表真实条数陈述，跨天段单列', () {
      expect(calendarDayCountLabel(1, 0), '当天 1 个');
      expect(calendarDayCountLabel(3, 1), '当天 3 个 · 其中跨天 1 段');
      expect(calendarDayCountLabel(2, 0), isNot(contains('到期')),
          reason: '无截止的循环任务被算进「到期」是错误语义');
    });
  });

  // ── P3-1 URL 路径穿越 ──────────────────────────────────────────
  group('P3-1 更新链路路径穿越', () {
    test('`..` / `%2f` 变形在 APK 直链与重定向两条入口都被拒绝', () {
      const traversal = [
        // 报告探针 TRAVERSAL1 / TRAVERSAL2（旧实现均为 true）
        'https://gitee.com/jason1012/youtiao/releases/download/'
            '../../../attacker/repo/raw/v1/x.apk',
        'https://gitee.com/jason1012/youtiao/releases/download/'
            '..%2f..%2fattacker/repo/raw/x.apk',
        // %2e%2e（编码的点）与反斜杠变体
        'https://gitee.com/jason1012/youtiao/releases/download/'
            '%2e%2e/%2e%2e/attacker/repo/x.apk',
        'https://gitee.com/jason1012/youtiao/releases/download/'
            '..%5c..%5cattacker%5cx.apk',
      ];
      for (final u in traversal) {
        expect(UpdatePolicy.isAllowedApkUrl(u), isFalse, reason: u);
        expect(UpdatePolicy.isAllowedRedirectTarget(u), isFalse, reason: u);
      }
    });

    test('release 页前缀按路径段命中：`releasesXYZ` 不再冒充 releases', () {
      expect(
          UpdatePolicy.isAllowedReleaseUrl(
              'https://gitee.com/jason1012/youtiao/releasesXYZ/tag/v1'),
          isFalse,
          reason: '报告探针 RELEASE_TYPO = true：startsWith 未按段边界比较');
      // 合法形态零回归
      expect(
          UpdatePolicy.isAllowedReleaseUrl(UpdatePolicy.currentReleaseUrlPrefix),
          isTrue);
      expect(
          UpdatePolicy.isAllowedReleaseUrl(
              UpdatePolicy.currentReleaseTagUrl('v3.2.6')),
          isTrue);
    });

    test('作者发布仓的合法直链仍然放行（含未来仓 releases-6）', () {
      for (final u in <String>[
        'https://gitee.com/jason1012/youtiao-releases-5/releases/download/'
            'v3.2.6/app-release-3.2.6-arm64.apk',
        'https://gitee.com/jason1012/youtiao-releases-6/releases/download/'
            'v3.3.0/app-release-3.3.0-arm64.apk',
        'https://gitee.com/jason1012/youtiao/releases/download/v1/a.apk',
      ]) {
        expect(UpdatePolicy.isAllowedApkUrl(u), isTrue, reason: u);
      }
      // Gitee 附件 302 落点（含百分号编码的文件名）不得被误杀
      expect(
          UpdatePolicy.isAllowedRedirectTarget(
              'https://foruda.gitee.com/attach_file/123/download/'
              '%E6%9C%89%E6%9D%A1.apk?token=t'),
          isTrue);
    });
  });

  // ── U-2 更新弹窗无直链的正文 ────────────────────────────────────
  group('U-2 更新弹窗无直链文案', () {
    testWidgets('apkUrl 缺省时正文改为「前往发布页手动下载」而不是「将升级到」',
        (tester) async {
      final info = UpdateInfo(
        tagName: 'v3.2.6',
        version: '3.2.6',
        apkUrl: null,
        releaseUrl: UpdatePolicy.currentReleaseTagUrl('v3.2.6'),
      );

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => UpdateDialog.show(ctx, info),
              child: const Text('打开'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      expect(find.text('可前往发布页手动下载 v3.2.6 安装包'), findsOneWidget,
          reason: 'U-2：按钮已是「手动下载」，正文却仍承诺「将升级到 v3.2.6」，'
              '与随后「无法应用内更新」的说明互相矛盾');
      expect(find.text('将升级到 v3.2.6'), findsNothing);
      expect(find.text('手动下载'), findsOneWidget);
    });
  });

  // ── P2-2 辅助入口：按目标日切换的撤销包装 ───────────────────────
  group('P2-2 toggleOccurrenceDoneWithUndo', () {
    testWidgets('目标日写入 doneDates，任务级完成态保持不变', (tester) async {
      final today = dayOf(DateTime.now());
      final target = today.add(const Duration(days: 2));

      final p = (await tester.runAsync(
              () => buildWith([mk('o1', repeat: RepeatType.daily)])))!;

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => toggleOccurrenceDoneWithUndo(
                  ctx, p, p.byId('o1')!, target),
              child: const Text('go'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('go'));
      await tester.pump();
      await tester.pumpAndSettle();

      final after = p.byId('o1')!;
      expect(after.doneDates, contains(Task.ymdKey(target)));
      expect(after.doneDates, isNot(contains(Task.ymdKey(today))));
      expect(after.done, isFalse);
      expect(after.isDoneOn(target.add(const Duration(days: 1))), isFalse,
          reason: '其它循环日不得联动');
    });
  });
}
