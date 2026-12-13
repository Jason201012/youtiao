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
import 'package:todolist/widgets/stat_card.dart';

import 'test_helpers.dart';

/// v3.2.8 审计报告修复轮回归测试（2026-12-13）。
///
/// 覆盖《有条功能与操作审计报告（v3.2.8）》的新发现：
/// - **P2-1** 默认字号下月格任务条标题宽度为 0（时刻标签吃满整条）+ 纵向溢出；
/// - **P2-2** 计划占时 / 时间标签仍读任务级 `done`，与按天完成口径分叉；
/// - **P3-1** 未来日撤销仍撤掉今天的重复提醒槽位；
/// - **P3-2** 日期弹层一关，撤销条与「窗口已结束」回执一起消失；
/// - **P3-3** 旧数据 skip 路径仍「完成 + 跳过」双态并存；
/// - **P3-4** 月格高度在 1.0 → 1.05 跳变 2.1 倍（默认字号仍按格宽）；
/// - **P3-5** 月格每格 4 次全量扫描（改为一次取数后的计数口径）；
/// - **P3-6** 弹层副标题与任务条时间标签不同源；
/// - **U-1** 交互态撤销条不预留高度、覆盖最后一行；
/// - **U-2** 勾选态两份同义实现合并为 `calendarChipDoneOn`；
/// - **U-3** KPI 口径定案「放不下才降字号」（用例标题与断言对齐）。
///
/// 不落用例的项：
/// - **P1-1 存量更新桥接**：发布侧动作，客户端无可改代码。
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

  // ── P2-1 默认字号下月格任务条标题不被挤成 0 宽 ──────────────────
  group('P2-1 默认字号月格任务条仍有标题', () {
    testWidgets('360dp × textScale 1.0：标题宽度 > 0 且无 RenderFlex 溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', due: at(today, 10), estimateMinutes: 45),
            mk('b', due: at(today, 15), estimateMinutes: 30),
            mk('c', due: at(today, 18)),
            mk('r',
                due: at(today, 7),
                repeat: RepeatType.daily,
                repeatMinute: 7 * 60),
          ])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull,
          reason: 'P2-1：旧实现时间标签先按无界宽度量，标题拿 0 宽；'
              '2 条任务 + 计划行还会在默认字号下纵向溢出 27px');

      // 月格里第一条任务的标题：旧实现 RenderParagraph.size.width == 0。
      final title = tester.renderObject<RenderParagraph>(find.text('任务a'));
      expect(title.size.width, greaterThan(0),
          reason: 'P2-1：标题被时刻标签挤成 0 宽，用户只看到一条只有时间的空条');
    });

    testWidgets('textScale 2.0 仍然无溢出（口径不倒退）', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a',
                due: at(today, 9),
                repeat: RepeatType.daily,
                repeatMinute: 9 * 60,
                estimateMinutes: 30),
            mk('b', due: at(today.add(const Duration(days: 2)), 10)),
          ])))!;

      await tester.pumpWidget(
          calendarApp(p, scaler: const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  // ── P3-4 月格高度按内容计算，1.0 → 1.05 不再跳变 ─────────────────
  group('P3-4 月格高度连续增长', () {
    Future<double> extentAt(
        WidgetTester tester, double scale, double cellWidth) async {
      late double value;
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(
                TestWidgetsFlutterBinding.instance.platformDispatcher.views.first)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: Builder(builder: (ctx) {
          value = monthCellExtent(ctx, cellWidth);
          return const SizedBox.shrink();
        }),
      ));
      return value;
    }

    testWidgets('默认字号按内容估高、1.05 不出现 2.1 倍跳变', (tester) async {
      const cell = 41.7;
      final at1 = await extentAt(tester, 1.0, cell);
      final at105 = await extentAt(tester, 1.05, cell);
      final at20 = await extentAt(tester, 2.0, cell);

      expect(at1, greaterThan(cell),
          reason: 'P3-4 / U-4：旧实现 `raw <= 1 → 返回格宽`，默认字号继续溢出');
      expect(at105 / at1, lessThan(1.2),
          reason: 'P3-4：旧实现 41.7 → 88.2（2.1 倍），月视图「一屏变两屏」');
      expect(at20, greaterThanOrEqualTo(at105),
          reason: '大字号按封顶后的实际字号计算，不应比小字号更矮');
    });
  });

  // ── P2-2 计划占时 / 时间标签按天判定 ────────────────────────────
  group('P2-2 计划占时与时间标签读该日 occurrence', () {
    test('今天完成的每日任务：明天的计划占时仍计入、任务条不划线', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = today.add(const Duration(days: 1));
      final p = await buildWith([
        mk('d',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            estimateMinutes: 45),
      ]);

      await p.markOccurrenceDone('d', today);
      final t = p.byId('d')!;
      expect(t.done, isTrue);

      expect(calendarChipDoneOn(t, tomorrow), isFalse);
      expect(planMinutesOn(p, tomorrow), 45,
          reason: 'P2-2：旧实现读任务级 done → 明天的「计划占时」被凭空扣成 0，'
              '而明天任务条仍显示未完成，同一天两套口径');
      expect(planMinutesOn(p, today), 0,
          reason: '今天确实已完成，仍不计占时');
      expect(calendarTimeLabel(t, day: tomorrow), contains('-'),
          reason: '未完成的日子仍显示「起-止」占用区间');
    });
  });

  // ── P3-1 未来日撤销不撤今天的重复提醒槽位 ───────────────────────
  group('P3-1 未来日撤销保留重复提醒槽位', () {
    int? idOf(MethodCall c) {
      final a = c.arguments;
      if (a is Map) return a['id'] as int?;
      if (a is int) return a;
      return null;
    }

    test('keepRepeatSlots:true：不撤 0 号槽（今天已展示的那条）', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = today.add(const Duration(days: 1));
      final p = await buildWith([
        mk('7',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      final snapshot = p.byId('7')!;
      final firstSlot = NotificationService.repeatNotifyIdOf('7', 0);

      await p.markOccurrenceDone('7', tomorrow);
      notifCalls.clear();
      await p.restoreTaskSnapshotPersisted(snapshot,
          keepSnooze: true, keepRepeatSlots: true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final cancelled =
          notifCalls.where((c) => c.method == 'cancel').map(idOf).toList();
      expect(cancelled.contains(firstSlot), isFalse,
          reason: 'P3-1：旧实现无条件 cancelRepeatReminder(id)，把 0..7 号槽'
              '（含今天已展示、用户还没处理的提醒）一并撤掉且不会重建');

      // 默认口径（整体完成态切换）仍须撤槽位，行为不倒退。
      await p.markOccurrenceDone('7', tomorrow);
      notifCalls.clear();
      await p.restoreTaskSnapshotPersisted(snapshot);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final dropped =
          notifCalls.where((c) => c.method == 'cancel').map(idOf).toList();
      expect(dropped.contains(firstSlot), isTrue,
          reason: '默认撤销（非 occurrence-only）仍须撤展示槽位');
    });
  });

  // ── P3-2 弹层关闭后撤销条移交根 Scaffold ────────────────────────
  group('P3-2 弹层关闭后撤销条仍可见', () {
    testWidgets('勾选后关闭日期弹层：根 Scaffold 上仍有「撤销」', (tester) async {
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
      expect(find.byKey(const Key('sheet-message')), findsNothing);

      await tester.tap(find.byType(Checkbox).first);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sheet-message')), findsOneWidget);

      // 关闭弹层（点障碍层）：旧实现 host dispose → 定时器取消 → 撤销条与
      // 「窗口已结束」回执一起消失。
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('sheet-message')), findsNothing,
          reason: '弹层已关闭，弹层内的消息条自然消失');
      expect(find.text('撤销'), findsOneWidget,
          reason: 'P3-2：撤销条必须移交到根 ScaffoldMessenger 并保留剩余窗口，'
              '否则用户以为撤销仍然有效却无处可点');
    });
  });

  // ── P3-3 旧数据 skip 不再「完成 + 跳过」双态 ────────────────────
  group('P3-3 旧数据跳过时复位完成态', () {
    test('done + completedAt 今天 + doneDates 空：跳过之后不再是已完成', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('legacy',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            status: TaskStatus.done,
            completedAt: DateTime.now()),
      ]);
      expect(p.byId('legacy')!.isDoneOn(today), isTrue);

      expect(await p.skipOccurrence('legacy', day: today), isTrue);
      final after = p.byId('legacy')!;
      expect(after.isDoneOn(today), isFalse,
          reason: 'P3-3：旧实现 `_clearDoneFor` 只看 doneDates，历史数据不命中，'
              '同一天「已完成 + 已跳过」双态并存，勾选框仍是勾上的');
      expect(after.done, isFalse);
      expect(after.completedAt, isNull);
      expect(after.skipDates, contains(Task.ymdKey(today)));
    });
  });

  // ── P3-5 单次取数：任务列表 / 计数 / 占时同源 ────────────────────
  group('P3-5 calendarDayOn 一次取数', () {
    test('到期 + 跨天：计数与两条公开包装函数一致', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('due', due: at(today, 10), estimateMinutes: 30),
        mk('span',
            start: at(today.subtract(const Duration(days: 1)), 9),
            due: at(today.add(const Duration(days: 2)), 18),
            estimateMinutes: 60),
      ]);

      final data = calendarDayOn(p, today);
      expect(data.dueCount, 1);
      expect(data.spanCount, 1);
      expect(data.tasks.map((t) => t.id), ['due', 'span']);
      expect(data.planMinutes, 30,
          reason: 'P2-9：跨天任务只在区间首日计入预估');
      expect(data.tasks.map((t) => t.id).toList(),
          calendarTasksOnDay(p, today).map((t) => t.id).toList());
      expect(data.planMinutes, planMinutesOn(p, today));
    });
  });

  // ── P3-6 弹层副标题与任务条同源 ─────────────────────────────────
  group('P3-6 弹层副标题与任务条同源', () {
    test('跨天 + 每日重复：两处都显示「当天这次循环」的时刻', () {
      final today = dayOf(DateTime.now());
      final t = mk('span',
          start: at(today, 9),
          due: at(today.add(const Duration(days: 1)), 18),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60);

      expect(calendarChipTimeLabel(t, day: today), '09:00 起');
      expect(calendarRowSubtitle(t, day: today), '工作 · 09:00 起',
          reason: 'P3-6：旧实现副标题仍读 dueDate → 「工作 · 18:00」，'
              '同一天两个时刻');
      // 不带 day 时保持 v3.2.6 的行为（退回 dueDate 口径，旧调用方零变化）。
      expect(calendarRowSubtitle(t), '工作 · 18:00');
    });
  });

  // ── U-1 交互态撤销条预留高度，不覆盖最后一行 ────────────────────
  group('U-1 撤销条不覆盖最后一条任务行', () {
    testWidgets('弹层内勾选最后一行：撤销条在最后一行下方', (tester) async {
      tester.view.physicalSize = const Size(1400, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('n1', title: '第一行', due: at(today, 9)),
            mk('n2', title: '最后一行', due: at(today, 10)),
          ])))!;

      await tester.pumpWidget(calendarApp(p));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(
          'cal-month-cell-${today.year}-${today.month}-${today.day}')));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(Checkbox).last);
      await tester.pumpAndSettle();

      final banner = tester.getRect(find.byKey(const Key('sheet-message')));
      // 月格里也有同名任务条，取弹层里的那一行（树序靠后者）。
      final lastRow = tester.getRect(find.text('最后一行').last);
      expect(banner.top, greaterThanOrEqualTo(lastRow.bottom - 1),
          reason: 'U-1：旧实现交互态不预留高度，撤销条盖住最后一行 10 秒，'
              '用户想再点该行却点到「撤销」');
    });
  });

  // ── U-3 KPI 口径定案：放不下才降字号 ────────────────────────────
  group('U-3 KpiValueText 只在放不下时缩放', () {
    testWidgets('宽容器不缩放、窄容器才降字号', (tester) async {
      Future<double> heightIn(double width) async {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: width,
                child: const KpiValueText(value: '85', color: Colors.black),
              ),
            ),
          ),
        ));
        // RenderParagraph.size 是**缩放前**的文字尺寸，看不出 `scaleDown`；
        // 取 FittedBox 自身尺寸（缩放后占位）才反映「是否被缩小」。
        return tester
            .getSize(find.descendant(
                of: find.byType(KpiValueText),
                matching: find.byType(FittedBox)))
            .height;
      }

      final wide = await heightIn(200);
      final narrow = await heightIn(24);
      expect(wide, greaterThan(narrow),
          reason: 'U-3：`scaleDown` 只在放不下时生效；旧口径标题写「不再 FittedBox」，'
              '断言却是 findsWidgets，两者互相矛盾');
    });
  });
}
