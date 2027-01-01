import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/screens/calendar_screen.dart';
import 'package:todolist/screens/task_detail_screen.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/sheet_message.dart';

import 'test_helpers.dart';

/// v3.3.0 审计报告修复轮回归测试（2026-12-19）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.0）》的新发现：
/// - **P2-1″** 月格带「+N」时日期数字被等权 flex 压成半个字
///   （360dp：13.8dp → 8.5dp；2.0× 字号：7.5dp）；
/// - **P3-1″** 跳过撤销凭据 `_skippedCompletionUndo` 从不作废，撤销跳过会把
///   早已取消的完成态复活；
/// - **P3-2″** 任务详情页对「今天已完成」的循环任务仍可「本次跳过 / 仅此一次改期」；
/// - **U-1″** 月格时刻阈值 96 比的是内宽却按格宽命名，800dp 平板竖屏差 1.4dp 不命中；
/// - **U-2″** 消息收起后 `_bannerHeight` 不复位，下一条消息首帧沿用旧高度。
///
/// 不落用例的项：
/// - **P1-1 存量更新桥接**：发布侧动作（建 stub release / 换 apkUrl），客户端无可改代码；
/// - **U-2 紧凑模式 / U-4 移交撤销条被新弹层遮住**：上轮已确认的遗留交互项，本轮未处理。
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

  /// P2-1″ 回归需要对「日期数字被压窄」敏感的字形度量：flutter_test 默认的
  /// Ahem 等宽字体下日期 2 字符 = 24dp、`+1` = 18dp，与真实系统字体比例不同
  /// （审计报告 §八 已指出 Ahem 会掩盖宽度缺陷）。这里加载真实字体（首选
  /// Windows Arial，与审计探针同源），并把它挂到主题 textTheme 上。
  Future<String?> loadRealFont() async {
    const candidates = <String>[
      r'C:\Windows\Fonts\arial.ttf',
      '/usr/share/fonts/truetype/msttcorefonts/Arial.ttf',
      '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
      '/System/Library/Fonts/Supplemental/Arial.ttf',
    ];
    for (final path in candidates) {
      final f = File(path);
      if (!f.existsSync()) continue;
      final loader = FontLoader('AuditRealFont')
        ..addFont(Future<ByteData>.value(
            ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      return 'AuditRealFont';
    }
    return null;
  }

  Widget calendarApp(TaskProvider p, {TextScaler? scaler, String? fontFamily}) {
    final theme = fontFamily == null
        ? lightTheme
        : lightTheme.copyWith(
            textTheme: lightTheme.textTheme.apply(fontFamily: fontFamily));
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
          theme: theme,
          home: const Scaffold(body: CalendarScreen()),
        ),
      ),
    );
  }

  Widget detailApp(TaskProvider p) => MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: p),
          ChangeNotifierProvider<FocusProvider>(create: (_) => FocusProvider()),
          ChangeNotifierProvider<HabitProvider>(
              create: (_) => HabitProvider()),
        ],
        child: MaterialApp(
          theme: lightTheme,
          home: const TaskDetailScreen(taskId: 'r'),
        ),
      );

  Key cellKey(DateTime d) =>
      ValueKey('cal-month-cell-${d.year}-${d.month}-${d.day}');
  Key dateKey(DateTime d) =>
      ValueKey('cal-month-date-${d.year}-${d.month}-${d.day}');

  // ── P2-1″ 月格带「+N」时日期数字保持自然宽度 ────────────────────
  group('P2-1″ 月格日期数字不被 +N 挤压', () {
    testWidgets('真实字体 360dp 默认字号：带 +1 的格子日期宽度与无 +N 格一致',
        (tester) async {
      final family = await loadRealFont();
      // U-2‴（v3.3.1 审计）：缺字体时跳过而不是失败——原断言在无 Arial /
      // DejaVu 的精简 CI 容器里直接红（环境依赖），不是产品缺陷。
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nowDate = dayOf(DateTime.now());
      // P2-1（v3.3.8 审计）：固定取当月 10 号（两位数日号）作为被测日——每月 1–9
      // 日日号文本自然宽仅 ~6.9dp、+N 预算反更宽，写死两位数的宽度/档位断言必挂。
      final today = DateTime(nowDate.year, nowDate.month, 10);
      final lastDay = DateTime(today.year, today.month + 1, 0).day;
      final plain = today.day < lastDay
          ? DateTime(today.year, today.month, today.day + 1)
          : DateTime(today.year, today.month, today.day - 1);

      final p = (await tester.runAsync(() => buildWith([
            // today：3 条 → 超出 maxChips(2) → 出现 +1
            mk('a', title: '甲', due: at(today, 9)),
            mk('b', title: '乙', due: at(today, 10)),
            mk('c', title: '丙', due: at(today, 11)),
            // plain：2 条 → 无 +N（对照）
            mk('d', title: '丁', due: at(plain, 9)),
            mk('e', title: '戊', due: at(plain, 10)),
          ])))!;

      await tester.pumpWidget(calendarApp(p, fontFamily: family));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)), matching: find.text('+1')),
          findsOneWidget,
          reason: '前置：3 条任务必须触发 +N，否则本用例测不到挤压路径');

      final crowd = tester.getSize(find.byKey(dateKey(today)));
      final plainSize = tester.getSize(find.byKey(dateKey(plain)));
      expect(plainSize.width, greaterThan(0));
      expect(crowd.width, greaterThanOrEqualTo(plainSize.width * 0.9),
          reason: 'P2-1″：旧实现日期与农历等权 flex，+N 先占约 12.8dp，'
              '360dp 屏日期从 13.8dp 被压到 8.5dp（只剩半个字）');
      expect(crowd.width, greaterThanOrEqualTo(12.0),
          reason: 'P2-1″：旧实现「19」实际渲染宽仅 8.5dp，小于一个数字的字宽');
    });

    testWidgets('真实字体 360dp + textScale 2.0：日期不再被压成半个字且无溢出',
        (tester) async {
      final family = await loadRealFont();
      // U-2‴（v3.3.1 审计）：同上一用例，缺字体时 skip 而非 fail。
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nowDate = dayOf(DateTime.now());
      // P2-1（v3.3.8 审计）：固定取当月 10 号（两位数日号）作为被测日——每月 1–9
      // 日日号文本自然宽仅 ~6.9dp、+N 预算反更宽，写死两位数的宽度/档位断言必挂。
      final today = DateTime(nowDate.year, nowDate.month, 10);
      final p = (await tester.runAsync(() => buildWith([
            mk('a', title: '甲', due: at(today, 9)),
            mk('b', title: '乙', due: at(today, 10)),
            mk('c', title: '丙', due: at(today, 11)),
          ])))!;

      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull,
          reason: 'P2-1″：旧实现 2.0 字号下日期 7.5dp，且布局不得出现 RenderFlex 溢出');

      final crowd = tester.getSize(find.byKey(dateKey(today)));
      expect(crowd.width, greaterThanOrEqualTo(12.0),
          reason: 'P2-1″：旧实现 2.0 字号下日期仅 7.5dp（半个字）');
    });
  });

  // ── U-1″ 月格时刻阈值按「格内宽」口径 ────────────────────────────
  group('U-1″ 月格时刻阈值（内宽 ≥ 88dp）', () {
    testWidgets('800dp 平板竖屏：月格出现时刻标签（旧阈值 96 内宽差 1.4dp 不命中）',
        (tester) async {
      // U-1‴（v3.3.1 审计）：阈值改为按**实际标签宽度**动态判定后，本用例
      // 必须用真实字体度量「09:00」≈23.8dp（Ahem 下 5 个字符 = 45dp，
      // 会把短标签也误判为放不下）。缺字体时 skip 而非 fail。
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', title: '会议', due: at(today, 9)),
          ])))!;

      await tester.pumpWidget(calendarApp(p, fontFamily: family));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)), matching: find.text('09:00')),
          findsOneWidget,
          reason: 'U-1″：800dp 逻辑宽月格内宽约 94.6dp ≥ 88 应渲染时刻；'
              '旧常量 kMonthCellTimeMinWidth=96 比的是内宽却按格宽命名→差 1.4dp 永不命中');

      // U-1‴：短标签下标题仍须保底 ≥50dp（约 5 个 10px 汉字）。
      final titleSize = tester.getSize(find.descendant(
          of: find.byKey(cellKey(today)), matching: find.text('会议')));
      expect(titleSize.width, greaterThanOrEqualTo(50.0),
          reason: 'U-1‴：阈值动态化的设计保底＝标题至少 50dp');
    });

    testWidgets('360dp 手机竖屏：内宽远小于阈值，保持标题优先不显示时刻', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', title: '会议', due: at(today, 9)),
          ])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)), matching: find.text('09:00')),
          findsNothing,
          reason: 'U-1″：手机竖屏内宽约 31.7dp，时刻不得挤占标题（标题优先口径不倒退）');
      expect(find.descendant(of: find.byKey(cellKey(today)), matching: find.text('会议')),
          findsOneWidget);
    });
  });

  // ── P3-1″ 跳过撤销凭据随跳过被旁路清除而作废 ────────────────────
  group('P3-1″ 跳过撤销凭据生命周期', () {
    test('审计探针 6 步序列：撤销跳过不得复活旧完成态', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);

      // ① 完成 → ② 跳过（凭据写入 {done, completedAt=t1}）
      await p.markOccurrenceDone('r', today);
      expect(p.byId('r')!.isDoneOn(today), isTrue);
      await p.skipOccurrence('r', day: today);
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      // ③ 再标记完成（_clearSkipFor 清掉跳过 —— 旧实现凭据残留）
      await p.markOccurrenceDone('r', today);
      expect(p.byId('r')!.isDoneOn(today), isTrue);
      // ④ 取消完成 → ⑤ 再次跳过（本次跳过时并未完成，凭据应被清掉）
      await p.unmarkOccurrenceDone('r', today);
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      await p.skipOccurrence('r', day: today);
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      // ⑥ 撤销跳过：该日跳过时并未完成 → 不得凭空变成已完成
      await p.unskipOccurrence('r', day: today);
      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))));
      expect(t.isDoneOn(today), isFalse,
          reason: 'P3-1″：旧实现只在 unskipOccurrence 里删凭据，旁路清跳过'
              '（markOccurrenceDone / toggleDone / setStatus）后凭据残留，'
              '撤销跳过会把旧完成态连同旧 completedAt 一起写回（统计虚增）');
      expect(t.done, isFalse);
      expect(t.completedAt, isNull);
    });

    test('toggleDone 旁路清跳过同样作废凭据', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);

      await p.toggleDone('r'); // 完成
      expect(p.byId('r')!.isDoneOn(today), isTrue);
      await p.skipOccurrence('r', day: today); // 跳过：写凭据并清完成
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      await p.toggleDone('r'); // 再完成：_clearSkipFor 清跳过
      await p.toggleDone('r'); // 取消完成
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      await p.skipOccurrence('r', day: today); // 再次跳过（未完成）
      await p.unskipOccurrence('r', day: today); // 撤销跳过
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isFalse,
          reason: 'P3-1″：toggleDone 清掉跳过时凭据未作废 → 撤销跳过凭空完成');
      expect(t.done, isFalse);
      expect(t.completedAt, isNull);
    });
  });

  // ── P3-2″ 详情页对已完成实例的跳过 / 改期入口 ──────────────────
  group('P3-2″ 任务详情页已完成实例的跳过与改期守卫', () {
    testWidgets('今天已完成：「本次跳过」禁用并改文案；「仅此一次改期」给出提示且不改动',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() async {
        final provider = await buildWith([
          mk('r',
              title: '每天喝水',
              due: at(today, 7),
              repeat: RepeatType.daily,
              repeatMinute: 7 * 60),
        ]);
        await provider.markOccurrenceDone('r', today);
        return provider;
      }))!;
      expect(p.byId('r')!.isDoneOn(today), isTrue);

      await tester.pumpWidget(detailApp(p));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // ① 本次跳过：禁用 + 文案说明原因（旧实现仍可点，点了会清掉当天完成记录）
      expect(find.text('本次跳过'), findsNothing,
          reason: 'P3-2″：旧实现 canSkipToday 不判完成态，已完成实例仍显示可点的「本次跳过」');
      final skipBtnFinder = find.widgetWithText(OutlinedButton, '今天已完成');
      expect(skipBtnFinder, findsOneWidget,
          reason: 'P3-2″：已完成时按钮应改为「今天已完成」');
      expect(tester.widget<OutlinedButton>(skipBtnFinder).onPressed, isNull,
          reason: 'P3-2″：已完成的日子不可再跳过（与 occurrence_sheet 已完成行隐藏入口同口径）');

      // ② 仅此一次改期：点击给出提示，不进日期选择、不写 skipDates、不清完成态
      await tester.tap(find.text('仅此一次改期'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('今天已完成，请先取消完成再改期'), findsOneWidget,
          reason: 'P3-2″：旧实现直接进日期选择，改期内部调 skipOccurrence 清掉完成记录');
      expect(p.byId('r')!.isDoneOn(today), isTrue);
      expect(p.byId('r')!.skipDates, isEmpty);

      // 放掉 SnackBar 定时器。
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });

    testWidgets('今天未完成：本次跳过仍可用（守卫不误伤正常路径）', (tester) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '每天喝水',
                due: at(today, 7),
                repeat: RepeatType.daily,
                repeatMinute: 7 * 60),
          ])))!;

      await tester.pumpWidget(detailApp(p));
      await tester.pumpAndSettle();

      final skipBtn = find.widgetWithText(OutlinedButton, '本次跳过');
      expect(skipBtn, findsOneWidget);
      expect(tester.widget<OutlinedButton>(skipBtn).onPressed, isNotNull,
          reason: 'P3-2″：未完成时「本次跳过」必须保持可点');
      expect(find.text('今天已完成'), findsNothing);
    });
  });

  // ── U-2″ 消息收起后横幅预留高度复位 ────────────────────────────
  group('U-2″ 横幅高度在消息收起后复位', () {
    testWidgets('长文案（2.0×）结束 → 高度复位，下一条短消息首帧不再按旧高度预留',
        (tester) async {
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

      // ① 长文案：实测横幅高度远大于默认预留 56dp。
      hostKey.currentState!.show(
        '已把「一个足够长的任务标题用来把横幅折成很多行以复现遮挡」移到待办'
        '（10 秒内可撤销）',
        duration: const Duration(seconds: 10),
        actionLabel: '撤销',
        onAction: () {},
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(hostKey.currentState!.debugBannerHeight, isNotNull);
      expect(hostKey.currentState!.debugBannerHeight!, greaterThan(56));

      // ② 超时收起：队列空 → 实测高度必须复位为 null。
      await tester.pump(const Duration(seconds: 11));
      expect(hostKey.currentState!.debugBannerHeight, isNull,
          reason: 'U-2″：旧实现 _advance 清 _message 时不清 _bannerHeight，'
              '长文案结束后旧高度 200dp 一直残留');

      // ③ 下一条短消息首帧：按默认 56dp 预留（旧实现首帧仍按 200dp 预留）。
      hostKey.currentState!.show('已保存', duration: const Duration(seconds: 3));
      await tester.pump(); // 首帧：_bannerHeight 尚未实测
      final lastRow = tester.getRect(find.text('最后一行'));
      expect(lastRow.bottom, greaterThan(420 - 56 - 8 - 2),
          reason: 'U-2″：首帧预留应回到默认 56dp（最后一行底约 356dp）；'
              '旧实现沿用旧高度 200dp 时最后一行被顶到约 212dp（一次可见跳动）');

      // 测量回调生效后高度回到短消息真实值（≤ 默认预留附近）。
      await tester.pump();
      expect(hostKey.currentState!.debugBannerHeight, isNotNull);
      expect(hostKey.currentState!.debugBannerHeight!, lessThan(80));

      // 放掉短消息定时器。
      await tester.pump(const Duration(seconds: 4));
    });
  });

  // ── U-2‴ 消息队列边界（长→长切换 / 动作点击后立刻下一条） ────────
  group('U-2‴ 消息队列边界', () {
    Future<GlobalKey<SheetMessageHostState>> pumpHost(WidgetTester tester) async {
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
      return hostKey;
    }

    testWidgets('长文案 A 超时 → 排队的长文案 B 展示，预留高度按 B 重新实测',
        (tester) async {
      final hostKey = await pumpHost(tester);
      const a = '已把「一个足够长的任务标题用来把横幅折成很多行以复现遮挡」移到待办'
          '（10 秒内可撤销）';
      const b = '已把「另一条同样很长但仍然比上一条短一些的标题」移到待办';

      hostKey.currentState!.show(a, duration: const Duration(seconds: 10));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final hA = hostKey.currentState!.debugBannerHeight!;
      expect(hA, greaterThan(56));

      hostKey.currentState!.show(b, duration: const Duration(seconds: 10));
      await tester.pump();
      expect(find.text(a), findsOneWidget,
          reason: 'U-2‴：展示中的 A 未结束，B 应排队而非覆盖');

      await tester.pump(const Duration(seconds: 10));
      await tester.pump();
      expect(find.text(b), findsOneWidget, reason: 'U-2‴：A 超时后应推进到排队的 B');
      expect(find.text(a), findsNothing);
      final hB = hostKey.currentState!.debugBannerHeight;
      expect(hB, isNotNull);
      expect(hB!, lessThan(hA),
          reason: 'U-2‴：长→长切换时旧实现（未在 _advance 复位）会沿用 A 的实测高度');

      // 放掉 B 的定时器。
      await tester.pump(const Duration(seconds: 11));
    });

    testWidgets('点按动作后立刻显示下一条（不等原消息剩余时长）', (tester) async {
      final hostKey = await pumpHost(tester);
      const a = '已把「一个足够长的任务标题用来把横幅折成很多行以复现遮挡」移到待办'
          '（10 秒内可撤销）';
      const b = '下一条提示';
      var acted = 0;

      hostKey.currentState!.show(a,
          duration: const Duration(seconds: 10),
          actionLabel: '撤销',
          onAction: () => acted++);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final hA = hostKey.currentState!.debugBannerHeight!;
      expect(hA, greaterThan(56));

      hostKey.currentState!.show(b, duration: const Duration(seconds: 3));
      await tester.pump();
      expect(find.text(b), findsNothing);

      await tester.tap(find.text('撤销'));
      await tester.pump();
      await tester.pump();
      expect(acted, 1);
      expect(find.text(a), findsNothing);
      expect(find.text(b), findsOneWidget,
          reason: 'U-2‴：动作点击经 _advance 先收起再执行，应立刻推进队列到 B');
      final hB = hostKey.currentState!.debugBannerHeight;
      expect(hB, isNotNull);
      expect(hB!, lessThan(hA),
          reason: 'U-2‴：动作切换时 _advance 必须复位 _bannerHeight，否则首帧沿用 A 的高度');

      // 放掉 B 的定时器。
      await tester.pump(const Duration(seconds: 4));
    });
  });
}
