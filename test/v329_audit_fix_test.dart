import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/screens/calendar_screen.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/sheet_message.dart';

import 'test_helpers.dart';

/// v3.2.9 审计报告修复轮回归测试（2026-12-13）。
///
/// 覆盖《有条功能与操作审计报告（v3.2.9）》的新发现：
/// - **P2-1′** 周视图任务条「时间挤掉标题」：默认字号标题仅约 17.5dp，
///   textScale ≥1.5 时标题 0 宽并横向溢出（12px / 41px）；
/// - **P2-2′** 弹层关闭后移交的撤销条「撤销失败」完全静默（debug 断言 /
///   release 丢弃）；
/// - **P2-3′** 「今日」2px 边框未计入高度模型 → 今日格少一行元信息；
/// - **P3-1′** 撤销条预留高度固定 56dp，长文案 / 大字号仍遮挡最后一行；
/// - **P3-2′** 无撤销动作的提示也被移交，关闭弹层后重复出现；
/// - **P3-3′** 非重复跨天任务的弹层副标题丢掉「当天截止时刻」；
/// - **P3-4′** 「跳过一次」抹掉完成记录、撤销跳过不恢复；
/// - **U-1** 月视图跨天任务失去区间标识（改用零成本虚线下划线）；
/// - **U-3**「+N」占掉唯一元信息行，把「计划占时」挤没。
///
/// 不落用例的项：
/// - **P1-1 存量更新桥接**：发布侧动作（建 stub release / 换 apkUrl），客户端无可改代码；
/// - **U-2 紧凑模式**：需要新增用户可见的设置项，属功能而非本轮缺陷修复；
/// - **U-4 撤销条被新弹层遮住**：模态路由层级问题，需改根 ScaffoldMessenger
///   的层级位置，风险大于收益，留作后续交互项。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  final List<MethodCall> notifCalls = <MethodCall>[];
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async {
    notifCalls.add(call);
    return null;
  });

  setUp(() async {
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
    SharedPreferencesStorePlatform.instance =
        InMemorySharedPreferencesStore.empty();
    // SharedPreferences 是进程内单例，换 store 不清缓存。
    await SharedPreferences.getInstance();
    NotificationService.instance.enabled = true;
    notifCalls.clear();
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
    String? title,
    DateTime? due,
    DateTime? start,
    TaskStatus status = TaskStatus.todo,
    RepeatType repeat = RepeatType.none,
    int? repeatMinute,
    DateTime? completedAt,
    int? estimateMinutes,
  }) =>
      Task(
        id: id,
        title: title ?? '任务$id',
        priority: Priority.medium,
        category: Category.work,
        dueDate: due,
        startDate: start,
        status: status,
        completedAt: completedAt,
        repeat: repeat,
        repeatMinute: repeatMinute,
        estimateMinutes: estimateMinutes,
      );

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
  DateTime at(DateTime d, int h, [int m = 0]) =>
      DateTime(d.year, d.month, d.day, h, m);

  Widget calendarApp(TaskProvider p, {TextScaler? scaler}) {
    return MediaQuery(
      data: MediaQueryData.fromView(
              TestWidgetsFlutterBinding.instance.platformDispatcher.views.first)
          .copyWith(textScaler: scaler ?? TextScaler.noScaling),
      child: MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: p),
          ChangeNotifierProvider<FocusProvider>(create: (_) => FocusProvider()),
        ],
        child: MaterialApp(
          theme: lightTheme,
          home: const Scaffold(body: CalendarScreen()),
        ),
      ),
    );
  }

  Key cellKey(DateTime d) =>
      ValueKey('cal-month-cell-${d.year}-${d.month}-${d.day}');

  // ── P2-1′ 周视图任务条：时刻换行，标题不再被挤成 0 宽 ─────────────
  group('P2-1′ 周视图任务条标题优先', () {
    Future<void> openWeek(WidgetTester tester, TaskProvider p,
        {TextScaler? scaler}) async {
      await tester.pumpWidget(calendarApp(p, scaler: scaler));
      await tester.pumpAndSettle();
      await tester.tap(find.text('周'));
      await tester.pumpAndSettle();
    }

    testWidgets('默认字号：标题宽度远超 1 个字（旧实现 17.5dp）', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', title: '任务a', due: at(today, 10), estimateMinutes: 45),
          ])))!;

      await openWeek(tester, p);
      expect(tester.takeException(), isNull);

      final title = tester.renderObject<RenderParagraph>(find.text('任务a'));
      expect(title.size.width, greaterThan(30),
          reason: 'P2-1′：旧实现把时刻塞在同一个 Row 里，周列内宽约 104dp 时'
              '「09:15-10:00」（61.5dp）先量，标题只剩 17.5dp（约 1 个字）');
      // 时刻仍然完整可见（周的横轴没有丢信息，只是换了行）。
      expect(find.text('09:15-10:00'), findsOneWidget);
    });

    testWidgets('textScale 2.0：标题宽度 > 0 且无 RenderFlex 溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', title: '任务a', due: at(today, 10), estimateMinutes: 45),
          ])))!;

      await openWeek(tester, p, scaler: const TextScaler.linear(2.0));
      expect(tester.takeException(), isNull,
          reason: 'P2-1′：旧实现在 1.5× / 2.0× 下横向溢出 12px / 41px');

      final title = tester.renderObject<RenderParagraph>(find.text('任务a'));
      expect(title.size.width, greaterThan(0),
          reason: 'P2-1′：旧实现大字号下标题宽度为 0，用户只看到一条时刻');
    });
  });

  // ── P2-2′ 移交后撤销失败必须有回执 ───────────────────────────────
  group('P2-2′ 弹层关闭后的撤销失败回执', () {
    testWidgets('关闭弹层 + 任务已删 + 点撤销：出现「撤销已失效」且不抛断言',
        (tester) async {
      tester.view.physicalSize = const Size(1400, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(
              () => buildWith([mk('t1', due: at(today, 10))])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(cellKey(today)));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox).first);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sheet-message')), findsOneWidget);

      // 关闭弹层：撤销条被移交到根 ScaffoldMessenger。
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(find.text('撤销'), findsOneWidget);

      // 在 10 秒窗口内把任务彻底删除 → 撤销必然失效。
      await tester.runAsync(() async {
        await p.deleteTasks(['t1']);
        await p.clearTrash();
      });
      await tester.pump();
      expect(p.byId('t1'), isNull);

      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull,
          reason: 'P2-2′：旧实现在 deactivated 的弹层 context 上查祖先，'
              'debug 抛「Looking up a deactivated widget\'s ancestor is unsafe」');
      expect(find.text('撤销已失效：该操作已不可恢复'), findsOneWidget,
          reason: 'P2-2′：release 下旧实现静默丢弃——用户点了「撤销」什么都没发生');
    });
  });

  // ── P2-3′ 今日格与非今日格的信息行集合一致 ──────────────────────
  group('P2-3′ 今日月格不再少一行元信息', () {
    testWidgets('今日与非今日格都显示「计划占时」', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final lastDay = DateTime(today.year, today.month + 1, 0).day;
      final other = today.day < lastDay
          ? today.add(const Duration(days: 1))
          : today.subtract(const Duration(days: 1));

      final p = (await tester.runAsync(() => buildWith([
            mk('a', due: at(today, 9), estimateMinutes: 30),
            mk('b', due: at(today, 14), estimateMinutes: 30),
            mk('c', due: at(other, 9), estimateMinutes: 30),
            mk('d', due: at(other, 14), estimateMinutes: 30),
          ])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();

      expect(
          find.descendant(of: find.byKey(cellKey(today)), matching: find.text('1h')),
          findsOneWidget,
          reason: 'P2-3′：`BoxDecoration.border` 会把子节点内缩 2px，今日格可用高'
              '比其它日期少 4dp，`metaRows` 被算成 0，「计划 1h」整行消失');
      expect(
          find.descendant(
              of: find.byKey(cellKey(other)), matching: find.text('1h')),
          findsOneWidget);
    });
  });

  // ── U-3「+N」不再抢走元信息行 ───────────────────────────────────
  group('U-3 「+N」移到日期行', () {
    testWidgets('3 条任务时「+1」与计划占时同时可见', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', due: at(today, 9), estimateMinutes: 20),
            mk('b', due: at(today, 10), estimateMinutes: 20),
            mk('c', due: at(today, 11), estimateMinutes: 20),
          ])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();

      final cell = find.byKey(cellKey(today));
      // U-1（v3.3.2 审计）：默认测试字体（Ahem，每字 1em 宽）下日期「20」占
      // 24dp，剩余宽仅约 3.7dp，+1 与 + 都放不下——新口径统一退到「+」由
      // FittedBox 等比微缩（不再回退完整文案压到更难辨认的高度）。真实字体
      // 360dp 1.0× 下 +1 自然宽约 10.8dp 可完整显示。这里断言数量提示仍在
      // 日期行（+ 或 +N 均可）。
      expect(
          find.descendant(
              of: cell,
              matching: find.byWidgetPredicate((w) =>
                  w is Text &&
                  (w.data == '+' ||
                      RegExp(r'^\+\d+$').hasMatch(w.data ?? '')))),
          findsOneWidget,
          reason: 'U-3：+N 应留在日期行右侧（不得挤占元信息行）');
      expect(
          find.descendant(of: cell, matching: find.text('1h')), findsOneWidget,
          reason: 'U-3：旧实现「+1」占用唯一元信息行，3 条任务时反而看不到'
              '当天的计划占时（2 条时能看到，优先级随条数翻转）');
    });
  });

  // ── U-1 跨天任务在月格里有零成本的区间标识 ──────────────────────
  group('U-1 月格跨天任务虚线下划线', () {
    testWidgets('跨天任务的月格标题带虚线下划线（不挤标题宽度）', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('span',
                title: '跨天任务',
                start: at(today.subtract(const Duration(days: 1)), 9),
                due: at(today.add(const Duration(days: 1)), 18)),
          ])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final text = tester.widget<Text>(find.text('跨天任务').first);
      expect(text.style?.decoration, TextDecoration.underline,
          reason: 'U-1：月格此前对跨天任务没有任何视觉标识，与普通任务无法区分');
      expect(text.style?.decorationStyle, TextDecorationStyle.dashed);
      final para =
          tester.renderObject<RenderParagraph>(find.text('跨天任务').first);
      expect(para.size.width, greaterThan(0),
          reason: 'U-1：区间标识必须是零宽度成本，不能把标题挤没');
    });
  });

  // ── P3-1′ 预留高度按实测横幅高度 ────────────────────────────────
  group('P3-1′ 撤销条预留高度随实测横幅变化', () {
    testWidgets('textScale 2.0 + 长文案：不再压住最后一行', (tester) async {
      tester.view.physicalSize = const Size(360, 420);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final hostKey = GlobalKey<SheetMessageHostState>();
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(
                TestWidgetsFlutterBinding.instance.platformDispatcher.views.first)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 420,
              child: SheetMessageHost(
                key: hostKey,
                child: const Column(
                  children: [
                    Spacer(),
                    Text('最后一行'),
                    SizedBox(height: 8),
                  ],
                ),
              ),
            ),
          ),
        ),
      ));

      hostKey.currentState!.show(
        '已把「一个足够长的任务标题用来把横幅折成很多行以复现遮挡」移到待办'
        '（10 秒内可撤销）',
        duration: const Duration(seconds: 10),
        actionLabel: '撤销',
        onAction: () {},
      );
      await tester.pump(); // 横幅入树
      await tester.pump(); // 测量回调 → setState
      await tester.pump(); // 新 padding 生效

      final measured = hostKey.currentState!.debugBannerHeight;
      expect(measured, isNotNull);
      expect(measured!, greaterThan(56),
          reason: 'P3-1′：旧实现固定预留 56dp，实测横幅高 198dp（屏高 800）时'
              '重叠 98px');

      final banner = tester.getRect(find.byKey(const Key('sheet-message')));
      final lastRow = tester.getRect(find.text('最后一行'));
      expect(banner.top, greaterThanOrEqualTo(lastRow.bottom - 1),
          reason: 'P3-1′：预留高度必须等于横幅真实高度，否则最后一行被盖住 '
              '10 秒');

      // 放掉横幅定时器，避免测试结束时有挂起 Timer。
      await tester.pump(const Duration(seconds: 11));
    });
  });

  // ── P3-2′ 只有带动作的消息才移交 ─────────────────────────────────
  group('P3-2′ 无撤销动作的提示不再移交', () {
    testWidgets('关闭弹层后「已跳过」不再重复出现一次', (tester) async {
      final hostKey = GlobalKey<SheetMessageHostState>();
      await tester.pumpWidget(MaterialApp(
        theme: lightTheme,
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Center(
              child: ElevatedButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: ctx,
                  builder: (_) => SheetMessageHost(
                    key: hostKey,
                    child: const SizedBox(height: 240),
                  ),
                ),
                child: const Text('打开弹层'),
              ),
            ),
          ),
        ),
      ));

      await tester.tap(find.text('打开弹层'));
      await tester.pumpAndSettle();

      hostKey.currentState!.show('已跳过 12月13日 这一次',
          duration: const Duration(seconds: 10));
      await tester.pump();
      expect(find.byKey(const Key('sheet-message')), findsOneWidget);
      expect(find.widgetWithText(TextButton, '撤销'), findsNothing);

      // 点遮罩关闭弹层。
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      expect(find.text('已跳过 12月13日 这一次'), findsNothing,
          reason: 'P3-2′：旧实现无条件移交 `_current` / `_queue` / `_pending`，'
              '没有撤销动作的提示也被搬到页面底部再显示一次（且与当前页面无关）');
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  // ── P3-3′ 跨天副标题保留当天截止时刻 ────────────────────────────
  group('P3-3′ 弹层副标题保留截止时刻', () {
    test('非重复跨天任务：「区间 · 截止 HH:mm」', () {
      final span = mk('span',
          start: DateTime(2026, 12, 18, 9), due: DateTime(2026, 12, 20, 18));
      expect(calendarRowSubtitle(span, day: DateTime(2026, 12, 19)),
          '工作 · 12/18-12/20 · 18:00 截止',
          reason: 'P3-3′：旧实现改用任务条日期带，弹层标题已写明「12月19日」，'
              '副标题再写区间是冗余，真正需要的「当天 18:00 截止」反而消失');
      // 纯日期形态的截止（23:59）不加多余后缀。
      final pure = mk('pure',
          start: DateTime(2026, 12, 18, 9), due: DateTime(2026, 12, 20, 23, 59));
      expect(calendarRowSubtitle(pure, day: DateTime(2026, 12, 19)),
          '工作 · 12/18-12/20');
    });

    test('重复任务在其循环日仍走「当天这次循环」的时刻（P3-6 口径不倒退）', () {
      final d = dayOf(DateTime.now());
      final span = mk('span',
          start: at(d, 9),
          due: at(d.add(const Duration(days: 1)), 18),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60);
      expect(calendarRowSubtitle(span, day: d), '工作 · 09:00 起');
    });
  });

  // ── P3-4′ 撤销跳过必须还原完成记录 ──────────────────────────────
  group('P3-4′ 跳过与撤销跳过严格互逆', () {
    test('今天已完成 → 跳过一次 → 撤销跳过：完成记录回来', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);
      expect(p.byId('r')!.isDoneOn(today), isTrue);

      expect(await p.skipOccurrence('r', day: today), isTrue);
      expect(p.byId('r')!.isDoneOn(today), isFalse,
          reason: '跳过与完成互斥：skipOccurrence 必须清掉当天完成记录（P2-1 v2.9.1）');

      expect(await p.unskipOccurrence('r', day: today), isTrue);
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isTrue,
          reason: 'P3-4′：旧实现 unskipOccurrence 只删 skipDates，完成记录永久丢失，'
              '统计与连续天数凭空少一天（一次误触即不可逆）');
      expect(t.done, isTrue);
      expect(t.completedAt, isNotNull);
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))));
    });

    test('从未完成的日子：撤销跳过不会凭空造完成记录', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.skipOccurrence('r', day: today);
      await p.unskipOccurrence('r', day: today);
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      expect(p.byId('r')!.done, isFalse);
    });
  });
}
