import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/sheet_message.dart';

import 'test_helpers.dart';

/// v3.2.7 审计报告修复轮回归测试（2026-12-12）。
///
/// 覆盖《有条功能与操作审计报告（v3.2.7）》的 10 条新发现：
/// - **P2-1** 重复 + 跨天任务在同一天被计两次 / 显示两条 / 占时双计；
/// - **P2-2** 日历任务条完成态仍读任务级 `task.done`，与按天勾选互相矛盾；
/// - **P2-3** 日历日期弹层没有 `SheetMessageHost`，撤销条挂在弹层背后；
/// - **P2-4** textScale 2.0 下月格与弹层标题行溢出；
/// - **P3-1** 旧数据（`doneDates` 为空）取消完成无效；
/// - **P3-2** 未来日勾选的撤销会撤掉今天的 snooze；
/// - **P3-3** 今日核心格 KPI 仍用省略号；
/// - **U-1** 日期弹层空态文案仍写「到期」；
/// - **U-2** 每日重复任务铺满月格、挤掉一次性任务；
/// - **U-3** 跨天 + 重复任务的条上时间标签仍是原始日期带。
///
/// 不落用例的项（同历轮口径）：
/// - **P1-1 存量更新桥接**：属发布侧动作（把 APK 同步到主仓 release /
///   releases-4 建说明页），无客户端代码可改；
/// - Kotlin 侧（小组件 / 午夜重置）本轮未改动，工程无 Kotlin 单测基建。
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
    DateTime? due,
    DateTime? start,
    TaskStatus status = TaskStatus.todo,
    RepeatType repeat = RepeatType.none,
    int? repeatMinute,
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
        estimateMinutes: estimateMinutes,
      );

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
  DateTime at(DateTime d, int h, [int m = 0]) =>
      DateTime(d.year, d.month, d.day, h, m);

  TodayAggregate agg({int completed = 7, int focusMinutes = 85}) {
    final today = dayOf(DateTime.now());
    return TodayAggregate(
      date: today,
      pendingTasks: const [],
      completedToday: completed,
      todoCount: completed,
      focusMinutes: focusMinutes,
      pomodoroCount: 2,
      focusGoalMinutes: 120,
      sessions: const <FocusSession>[],
      habits: const <TodayHabitStatus>[],
    );
  }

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

  // ── P2-1 重复 + 跨天去重 ────────────────────────────────────────
  group('P2-1 重复 + 跨天任务只算一条', () {
    test('每日重复 + 跨天：到期列表 / 日历列表 / 计划占时都只计一次', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = today.add(const Duration(days: 1));
      final p = await buildWith([
        mk('x',
            start: at(today, 9),
            due: at(tomorrow, 18),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            estimateMinutes: 60),
      ]);

      expect(p.tasksDueOn(today).where((t) => t.id == 'x').length, 1,
          reason: '重复任务按 repeatsOn 判定，今天只应有一条');
      expect(calendarTasksOnDay(p, today).where((t) => t.id == 'x').length, 1,
          reason: 'P2-1：旧实现同时命中「到期」与「跨天」两条列表，'
              '月格渲染两条同名任务条、弹层两个勾选框');
      expect(planMinutesOn(p, today), 60,
          reason: 'P2-1：旧实现两条分支各计一次完整预估，60 分钟被计成 120');

      expect(
          calendarTasksOnDay(p, tomorrow).where((t) => t.id == 'x').length, 1,
          reason: '截止日已由到期列表收录，区间列表必须排除，否则重复');
      expect(planMinutesOn(p, tomorrow), 60);
    });

    test('非重复跨天任务：中间日只在区间首日计占时（P2-9 口径不倒退）', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('s',
            start: at(today.subtract(const Duration(days: 1)), 9),
            due: at(today.add(const Duration(days: 1)), 18),
            estimateMinutes: 90),
      ]);
      expect(calendarTasksOnDay(p, today).map((t) => t.id), ['s']);
      expect(planMinutesOn(p, today), 0,
          reason: 'P2-9：跨天任务只在区间首日计入完整预估');
    });
  });

  // ── P2-2 任务条按天完成态 ──────────────────────────────────────
  group('P2-2 任务条完成态按天判定', () {
    test('今天勾选 → 明天任务条不划线（不再整月划删除线）', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = today.add(const Duration(days: 1));
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);
      final t = p.byId('r')!;
      expect(t.done, isTrue);
      expect(calendarChipDoneOn(t, today), isTrue);
      expect(calendarChipDoneOn(t, tomorrow), isFalse,
          reason: 'P2-2：任务级 done 被同步置 true，旧实现读它会让明天起'
              '每条任务条都划删除线，而弹层勾选框仍是未勾选');
    });

    test('未来日勾选 → 该日任务条划线，其余日不划线', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = today.add(const Duration(days: 1));
      final p = await buildWith([
        mk('r2',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r2', tomorrow);
      final t = p.byId('r2')!;
      expect(t.done, isFalse);
      expect(calendarChipDoneOn(t, tomorrow), isTrue,
          reason: 'P2-2：未来日勾选不改任务级 done，旧实现读它看不出任何完成');
      expect(calendarChipDoneOn(t, today), isFalse);
    });

    test('一次性任务仍按任务级 done 判定（口径不变）', () {
      final today = dayOf(DateTime.now());
      final t = mk('o',
          due: at(today, 10),
          status: TaskStatus.done,
          completedAt: DateTime.now());
      expect(calendarChipDoneOn(t, today), isTrue);
      expect(calendarChipDoneOn(t, null), isTrue);
    });
  });

  // ── P2-3 日期弹层消息宿主 ──────────────────────────────────────
  group('P2-3 日期弹层的撤销条在弹层内可见', () {
    testWidgets('弹层内勾选后出现 sheet-message 且带「撤销」', (tester) async {
      tester.view.physicalSize = const Size(1400, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(
              () => buildWith([mk('t1', due: at(today, 10))])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(ValueKey(
          'cal-month-cell-${today.year}-${today.month}-${today.day}')));
      await tester.pumpAndSettle();
      expect(find.byType(SheetMessageHost), findsOneWidget,
          reason: 'P2-3：日期弹层此前是本项目唯一没挂消息宿主的弹层');

      await tester.tap(find.byType(Checkbox).first);
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sheet-message')), findsOneWidget,
          reason: '旧实现 SnackBar 落在被弹层整块盖住的根 Scaffold 上');
      expect(find.text('撤销'), findsOneWidget);
    });
  });

  // ── P2-4 大字体月格 / 弹层标题 ─────────────────────────────────
  group('P2-4 大字体日历不溢出', () {
    testWidgets('360dp × textScale 2.0：月视图与日期弹层均无 RenderFlex 溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('d1',
                due: at(today, 9),
                repeat: RepeatType.daily,
                repeatMinute: 9 * 60,
                estimateMinutes: 30),
            mk('d2',
                due: at(today.add(const Duration(days: 2)), 10),
                estimateMinutes: 45),
          ])))!;

      await tester.pumpWidget(calendarApp(p,
          scaler: const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull,
          reason: 'P2-4：旧实现每格纵向溢出 3.3px / 横向 19px，'
              '重复任务铺满未来后满屏黄黑条纹');

      await tester.tap(find.byKey(ValueKey(
          'cal-month-cell-${today.year}-${today.month}-${today.day}')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull,
          reason: 'P2-4：弹层标题行三个裸 Text 在 2.0 下横向溢出 208px');
    });
  });

  // ── P3-1 旧数据取消完成 ────────────────────────────────────────
  group('P3-1 旧数据的取消完成真的生效', () {
    test('done + completedAt 今天 + doneDates 空：取消后 isDoneOn 为 false', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('legacy',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            status: TaskStatus.done,
            completedAt: DateTime.now()),
      ]);
      final before = p.byId('legacy')!;
      expect(before.doneDates, isEmpty);
      expect(before.isDoneOn(today), isTrue,
          reason: 'isDoneOn 兼容 done + completedAt 同日这条历史判据');

      expect(await p.unmarkOccurrenceDone('legacy', today), isTrue);
      final after = p.byId('legacy')!;
      expect(after.isDoneOn(today), isFalse,
          reason: 'P3-1：旧实现只查 doneDates，未命中就幂等返回 true，'
              '用户点「取消」界面毫无变化且无任何失败提示');
      expect(after.done, isFalse);
      expect(after.completedAt, isNull);
    });

    test('该日确实没有完成记录：保持幂等、不改动任务', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('plain',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      expect(await p.unmarkOccurrenceDone('plain', today), isTrue);
      expect(p.byId('plain')!.done, isFalse);
      expect(p.byId('plain')!.completedAt, isNull);
    });
  });

  // ── P3-2 未来日撤销不撤今天的 snooze ───────────────────────────
  group('P3-2 未来日撤销保留今日 snooze', () {
    int? idOf(MethodCall c) {
      final a = c.arguments;
      if (a is Map) return a['id'] as int?;
      if (a is int) return a;
      return null;
    }

    test('keepSnooze:true 不撤 snooze 段；false 才撤', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = today.add(const Duration(days: 1));
      final p = await buildWith([
        mk('7',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      final snapshot = p.byId('7')!;
      // 「稍后提醒」独立段 id = 1900000000 + id % 10000000（见 NotificationService）。
      const snoozeId = 1900000007;

      // ① 默认口径（整体完成态切换）：必须撤 snooze 段，行为不倒退。
      await p.markOccurrenceDone('7', tomorrow);
      notifCalls.clear();
      await p.restoreTaskSnapshotPersisted(snapshot);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final dropped =
          notifCalls.where((c) => c.method == 'cancel').map(idOf).toList();
      expect(dropped.contains(snoozeId), isTrue,
          reason: '默认（整体完成态切换）仍须撤 snooze 段，行为不倒退');

      // ② occurrence-only 的撤销：保留今日 snooze。
      await p.markOccurrenceDone('7', tomorrow);
      notifCalls.clear();
      await p.restoreTaskSnapshotPersisted(snapshot, keepSnooze: true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final kept =
          notifCalls.where((c) => c.method == 'cancel').map(idOf).toList();
      expect(kept.contains(snoozeId), isFalse,
          reason: 'P3-2：未来日的撤销不得撤掉今天已挂的「稍后提醒」'
              '（与 markOccurrenceDone 的 cancelCurrent:false 同口径）');
    });
  });

  // ── P3-3 今日核心格 KPI 不被截断 ───────────────────────────────
  group('P3-3 今日核心格 KPI 不再省略', () {
    testWidgets('320dp × 2.0：数值完整渲染（didExceedMaxLines == false）',
        (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 320,
                child: TodayCoreGrid(
                  today: agg(focusMinutes: 1234567),
                  accent: lightTheme.colorScheme.primary,
                ),
              ),
            ),
          ),
        ),
      ));

      final para =
          tester.renderObject<RenderParagraph>(find.text('1234567'));
      expect(para.didExceedMaxLines, isFalse,
          reason: 'P3-3：旧实现 maxLines:1 + ellipsis，'
              '窄格大字号下 KPI 被截成省略号');
      expect(tester.takeException(), isNull);
    });
  });

  // ── U-1 空态文案 ───────────────────────────────────────────────
  group('U-1 日期弹层空态不再说「到期」', () {
    testWidgets('打开没有任务的日子：显示「当天没有任务」', (tester) async {
      tester.view.physicalSize = const Size(1400, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final target = DateTime(today.year, today.month + 1, 15);
      final p = (await tester.runAsync(() => buildWith(const <Task>[])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('下个月'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(
          'cal-month-cell-${target.year}-${target.month}-${target.day}')));
      await tester.pumpAndSettle();

      expect(find.text('当天没有任务'), findsOneWidget);
      expect(find.text('当天没有到期任务'), findsNothing,
          reason: 'U-1：「到期」一词已被 U-3 从标题里移除，空态须同口径');
    });
  });

  // ── U-2 月格排序 ───────────────────────────────────────────────
  group('U-2 月格任务条排序', () {
    test('一次性任务排在重复任务之前', () {
      final today = dayOf(DateTime.now());
      final rep = mk('rep',
          due: at(today, 9), repeat: RepeatType.daily, repeatMinute: 9 * 60);
      final one = mk('one', due: at(today, 10));
      final ordered = monthCellOrderedTasks([rep, one]);
      expect(ordered.map((t) => t.id), ['one', 'rep'],
          reason: 'U-2：每日重复任务会占满每格两个条位，'
              '真实的一次性安排被挤进 +N');
      // 分区保留各自内部顺序：同样的输入顺序不同，结果仍稳定。
      expect(monthCellOrderedTasks([one, rep]).map((t) => t.id), ['one', 'rep']);
    });
  });

  // ── U-3 跨天重复任务的时刻标签 ─────────────────────────────────
  group('U-3 跨天 + 重复任务的条上时间标签', () {
    test('循环日显示「当天这次循环」的时刻，非循环日仍是日期带', () {
      final today = dayOf(DateTime.now());
      final span = mk('sp',
          start: at(today, 9),
          due: at(today.add(const Duration(days: 2)), 18),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60);
      expect(calendarChipTimeLabel(span, day: today), '09:00 起',
          reason: 'U-3：旧实现在 12/19 这个循环日仍显示「12/18-12/20」，'
              '与 P2-1 的去重叠加后同一天出现两条一模一样的日期带');
      expect(calendarChipTimeLabel(span), contains('-'),
          reason: '不传 day（非日历上下文）时保持旧日期带');
    });
  });
}
