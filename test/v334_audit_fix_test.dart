import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/screens/calendar_screen.dart';
import 'package:todolist/screens/task_detail_screen.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/occurrence_sheet.dart';

import 'test_helpers.dart';

/// v3.3.4 审计报告修复轮回归测试（2026-12-26，只写代码轮）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.4）》的新发现与用例盲区：
/// - **P3-1** 未过期显式暂停窗口之后的窗口外连续残留 skip：在 `pauseRepeatsUntil`
///   延长分支吸收（延长段循环日全部早已跳过时截断新终点后的连续循环日残留段），
///   并在 `load()` 启动自愈截断未过期显式窗口后紧邻的连续循环日残留段并落盘；
/// - **P3-2** 暂停进行中修改重复规则：`_applyTaskUpdate` 在规则变化且显式暂停窗口
///   未过期时按**新规则**重铺窗口内 `skipDates`（窗口外手动跳过与过去历史保留），
///   消除「UI 报已暂停至 X 但任务按新规则照常出现」与反向非循环键残留；
/// - **U-1**（本轮回归）已暂停到同一终点再重设：provider 返回 `unchanged: true` 与
///   当前生效终点，详情页提示「已暂停至 M月d日（未改变）」，不再误报「所选范围内
///   没有需要暂停的循环日」，也不弹撤销横幅；
/// - **U-2**（本轮回归）月格农历与「+N」0dp 贴死：农历与「+N」之间用 Expanded **外侧**
///   独立 `SizedBox(width: 2)` 并在 `plusMaxWidth` 预算预留（有 +N 时 rowGaps=4），
///   保证农历被压到 0 宽时仍有精确 2dp 间距（六组矩阵按方案 B 重跑更新并补间距断言
///   于 `v333_audit_fix_test.dart`）；
/// - **U-3** 预览弹层缺失态不可逆：任务在弹层打开期间经回收站恢复 / `undoDelete`
///   回到库中后，弹层退出「任务已删除」占位并恢复循环日预览；
/// - **U-4** `scheduleChanged` 改比 `next.skipDates` / `next.doneDates` 的调度用例
///   （含「比 anchored 就不会重排」的正例与「无差异不重排」的负向对照）。
///
/// 不落产品代码的项：
/// - **P1-1 存量更新桥接**：纯发布侧动作（releases-4 stub / 主仓 APK），本轮只写代码不做；
/// - **历史 U-2 月视图紧凑模式 / U-4 移交撤销条被新弹层遮住**：报告声明留作后续的交互项；
/// - **发布说明 / CHANGELOG 文案**：属发版流水线产物，本轮「只写代码」不 bump 不改发布说明。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  // 记录型通知插件 mock：留档全部 MethodCall，用于验证撤挂重排真实发生。
  final notifCalls = <MethodCall>[];
  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async {
    notifCalls.add(call);
    return null;
  });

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

  setUp(() async {
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'notifications_enabled': false,
      'sound_enabled': false,
      'samples_seeded_v1': true,
    });
    await SharedPreferences.getInstance();
    NotificationService.instance.enabled = true;
    NotificationService.instance.clearOccurrenceMemo();
    notifCalls.clear();
  });

  Future<TaskProvider> buildWith(
    List<Task> tasks, {
    bool notificationsEnabled = false,
  }) async {
    final p = TaskProvider();
    await p.restoreFromJson(
      jsonEncode({
        'version': 2,
        'tasks': tasks.map((t) => t.toJson()).toList(),
        'trash': <dynamic>[],
        'notifications_enabled': notificationsEnabled,
        'sound_enabled': false,
      }),
      rescheduleReminders: false,
    );
    return p;
  }

  Task mk(
    String id, {
    String? title,
    DateTime? due,
    TaskStatus status = TaskStatus.todo,
    RepeatType repeat = RepeatType.none,
    List<int> weekdays = const [],
    int? repeatMinute,
    int repeatInterval = 1,
    DateTime? repeatAnchor,
    String? repeatUntil,
    DateTime? completedAt,
    String? pausedUntil,
    List<String> skipDates = const [],
    List<String> doneDates = const [],
  }) =>
      Task(
        id: id,
        title: title ?? '任务$id',
        priority: Priority.medium,
        category: Category.work,
        dueDate: due,
        status: status,
        completedAt: completedAt,
        repeat: repeat,
        repeatWeekdays: weekdays,
        repeatMinute: repeatMinute,
        repeatInterval: repeatInterval,
        repeatAnchor: repeatAnchor,
        repeatUntil: repeatUntil,
        skipDates: skipDates,
        doneDates: doneDates,
        pausedUntil: pausedUntil,
      );

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
  DateTime at(DateTime d, int h, [int m = 0]) =>
      DateTime(d.year, d.month, d.day, h, m);
  DateTime shiftDay(DateTime d, int n) =>
      DateTime(d.year, d.month, d.day + n);

  Future<void> drainMicrotasks() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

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
      final loader = FontLoader('AuditRealFontV334')
        ..addFont(Future<ByteData>.value(
            ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      return 'AuditRealFontV334';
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

  Widget sheetHost(TaskProvider p, Task initial) => MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: p),
        ],
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => OccurrenceSheet.show(ctx, initial, p),
                child: const Text('打开预览'),
              ),
            ),
          ),
        ),
      );

  Key cellKey(DateTime d) =>
      ValueKey('cal-month-cell-${d.year}-${d.month}-${d.day}');
  Key dateKey(DateTime d) =>
      ValueKey('cal-month-date-${d.year}-${d.month}-${d.day}');
  Key plusKey(DateTime d) =>
      ValueKey('cal-month-plus-${d.year}-${d.month}-${d.day}');
  Key lunarKey(DateTime d) =>
      ValueKey('cal-month-lunar-${d.year}-${d.month}-${d.day}');

  /// 在已打开的 DatePickerDialog 中导航到 [target] 所在月并点选该日，再点确定。
  Future<void> pickDateInOpenDialog(
      WidgetTester tester, DateTime target) async {
    final now = DateTime.now();
    // U-1（v3.3.6 审计）：旧实现把初始显示月写死成 `DateTime(now.year, now.month + 1, 1)`，
    // 误以为 `initialDate = now + 1 天` 总在「下个月」——只有今天是月末最后一天才成立。
    // 12-27 时 initialDate 为 12-28（选择器仍显示 12 月），助手却按 2027-01 算得
    // monthsAhead=0 不翻页，随后点到禁用的 12/1，目标 1/1 未选中 → 每月末约 4~5 天必红。
    // 现按 `initialDate` 的实际日历加法结果取所在月第一天，与详情页 showDatePicker 同源。
    final init = addCalendarDays(now, 1);
    final firstOfDisplayed = DateTime(init.year, init.month, 1);
    final monthsAhead = (target.year - firstOfDisplayed.year) * 12 +
        (target.month - firstOfDisplayed.month);
    expect(monthsAhead, greaterThanOrEqualTo(0),
        reason: 'target（$target）不得早于选择器初始显示月（$firstOfDisplayed）');
    for (var i = 0; i < monthsAhead; i++) {
      final nextBtn = find.descendant(
          of: find.byType(DatePickerDialog),
          matching: find.byIcon(Icons.chevron_right));
      expect(nextBtn, findsOneWidget);
      await tester.tap(nextBtn);
      await tester.pumpAndSettle();
    }
    final dayCell = find.descendant(
        of: find.byType(DatePickerDialog), matching: find.text('${target.day}'));
    expect(dayCell, findsWidgets);
    await tester.tap(dayCell.first);
    await tester.pump();
    await tester.tap(find
        .descendant(
            of: find.byType(DatePickerDialog), matching: find.byType(TextButton))
        .last);
    await tester.pumpAndSettle();
  }

  // ── P3-2 暂停进行中修改重复规则 ─────────────────────────────────
  group('P3-2 暂停进行中修改重复规则', () {
    test('每周一暂停到 +10 → 改每天：窗口内每天跳过、repeatsOn(+1/+9)==false、pausedToday 名副其实（Probe 7）',
        () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: const [DateTime.monday],
            repeatMinute: 9 * 60),
      ]);

      await p.pauseRepeatsUntil('r', shiftDay(today, 10));
      expect(p.byId('r')!.pausedToday, isTrue);
      expect(p.byId('r')!.pauseDisplay!.derived, isFalse);

      await p.updateTask(p.byId('r')!.copyWith(
          repeat: RepeatType.daily, repeatWeekdays: const <int>[]));


      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 10)),
          reason: 'P3-2 采用「按新规则重铺窗口」方案，显式终点保持不变');
      expect(t.pausedToday, isTrue);
      expect(t.pauseDisplay!.derived, isFalse);
      expect(t.pauseDisplay!.end, shiftDay(today, 10));
      for (var n = 0; n <= 10; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isFalse,
            reason: '改每天后窗口内第 +$n 天仍处于暂停窗口，必须真的被跳过');
      }
      expect(t.repeatsOn(shiftDay(today, 11)), isTrue,
          reason: '暂停终点（含当日 +10）之后第一天起恢复正常');
      expect(t.skipDates, hasLength(11));
    });

    test('每天暂停到 +5 → 改每周一：skipDates 窗口内只含周一，窗口外手动跳过保留', () async {
      final today = dayOf(DateTime.now());
      final d5 = shiftDay(today, 5);
      final d20 = shiftDay(today, 20);
      final p = await buildWith([
        mk('r', due: at(today, 9), repeat: RepeatType.daily, repeatMinute: 9 * 60),
      ]);
      await p.pauseRepeatsUntil('r', d5);
      expect(p.byId('r')!.skipDates, hasLength(6));
      await p.skipOccurrence('r', day: d20); // 窗口外孤立手动跳过

      await p.updateTask(p.byId('r')!
          .copyWith(repeat: RepeatType.weekly, repeatWeekdays: [DateTime.monday]));

      final mondaysInWindow = <String>[
        for (var d = today; !d.isAfter(d5); d = shiftDay(d, 1))
          if (d.weekday == DateTime.monday) Task.ymdKey(d),
      ];
      // [today, today+5] 共 6 个连续自然日，鸽巢原理必含至少 1 个周一。
      expect(mondaysInWindow, isNotEmpty);

      final t = p.byId('r')!;
      expect(t.skipDates.toSet(),
          <String>{...mondaysInWindow, Task.ymdKey(d20)});
      expect(t.skipDates, hasLength(mondaysInWindow.length + 1));
      expect(t.repeatsOn(today), isFalse); // 今天非周一或周一在窗口内跳过均不出现
      for (final k in mondaysInWindow) {
        final md = DateTime.parse(k);
        expect(t.repeatsOn(md), isFalse, reason: '窗口内周一 $k 必须处于跳过状态');
      }
      expect(t.pausedUntil, Task.ymdKey(d5));
      expect(t.pausedToday, isTrue);
      expect(t.repeatsOn(d20), isFalse, reason: '窗口外孤立手动跳过不被暂停重铺误伤');
    });

    test('暂停中且今天已完成 → 改规则重铺窗口：今天不写 skip 且保持已完成', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r', due: at(today, 9), repeat: RepeatType.daily, repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      expect(p.byId('r')!.skipDates, isNot(contains(Task.ymdKey(today))));

      await p.updateTask(p.byId('r')!
          .copyWith(repeat: RepeatType.weekly, repeatWeekdays: const [1, 2, 3, 4, 5, 6, 7]));

      final t = p.byId('r')!;
      expect(t.skipDates, hasLength(5));
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))),
          reason: '与 pauseRepeatsUntil 同口径：今天已完成时窗口自明天起写 skip');
      expect(t.isDoneOn(today), isTrue);
      for (var n = 1; n <= 5; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isFalse);
      }
    });

    test('边界：规则未变（仅改名）不动 skipDates；纯手动跳过（无显式窗口）改规则不凭空造 pausedUntil',
        () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r1', due: at(today, 9), repeat: RepeatType.daily),
        mk('r2', due: at(today, 10), repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r1', shiftDay(today, 5));
      await p.skipOccurrence('r1', day: shiftDay(today, 12));
      final before = p.byId('r1')!.skipDates;
      await p.updateTask(p.byId('r1')!.copyWith(title: '只改标题'));
      expect(p.byId('r1')!.skipDates, before,
          reason: '规则未变时不触发窗口重铺，孤立未来手动跳过原样保留');

      // r2 仅手动跳过今天（skipDates 非空但 pausedUntil == null，派生跳过态）。
      await p.skipOccurrence('r2', day: today);
      final otherWd = today.weekday == DateTime.tuesday ? DateTime.friday : DateTime.tuesday;
      await p.updateTask(p.byId('r2')!
          .copyWith(repeat: RepeatType.weekly, repeatWeekdays: <int>[otherWd]));
      expect(p.byId('r2')!.pausedUntil, isNull,
          reason: '非显式暂停窗口不代管写 pausedUntil，保持原有派生口径');
    });
  });

  // ── P3-1 未过期显式窗口 + 窗口外残留 skip ───────────────────────
  group('P3-1 未过期存量残留自愈与延长吸收', () {
    test('存量 pausedUntil=+2 / skip=+0..+5 → 延长到 +3：截断连续残留，repeatsOn(+4)==true（Probe 4）',
        () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('r',
          due: at(today, 9),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      // restoreFromJson 保真，模拟未触发 load() 自愈的同会话存量/恢复态。
      final p = await buildWith([legacy]);
      expect(p.byId('r')!.repeatsOn(shiftDay(today, 4)), isFalse);

      final r = await p.pauseRepeatsUntil('r', shiftDay(today, 3));
      expect(r.until, shiftDay(today, 3));
      expect(r.unchanged, isFalse);
      expect(r.saved, isTrue);

      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 3)));
      expect(t.skipDates.toSet(), <String>{
        for (var n = 0; n <= 3; n++) Task.ymdKey(shiftDay(today, n)),
      });
      expect(t.repeatsOn(shiftDay(today, 3)), isFalse, reason: '新窗口终点含当日仍跳过');
      expect(t.repeatsOn(shiftDay(today, 4)), isTrue,
          reason: '旧窗口外残留 +4 必须被清掉、重新出现');
      expect(t.repeatsOn(shiftDay(today, 5)), isTrue,
          reason: '旧窗口外残留 +5 同属连续残留段，一并截断');
      expect(t.pauseDisplay, (end: shiftDay(today, 3), derived: false));
    });

    test('存量残留态一次延长越过残留末端到 +6 → 正常并集写入（不触发吸收截断）', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('r',
          due: at(today, 9),
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      final p = await buildWith([legacy]);

      await p.pauseRepeatsUntil('r', shiftDay(today, 6));
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 6)));
      expect(t.skipDates, hasLength(7),
          reason: '延长段 (+2, +6] 含未跳过的新日期 +6，说明用户在真实扩展暂停，按并集生效');
      for (var n = 0; n <= 6; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isFalse);
      }
      expect(t.repeatsOn(shiftDay(today, 7)), isTrue);
    });

    test('窗口外孤立手动跳过（与窗口不连续）延长时不被误伤', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('r',
          due: at(today, 9),
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            Task.ymdKey(shiftDay(today, 0)),
            Task.ymdKey(shiftDay(today, 1)),
            Task.ymdKey(shiftDay(today, 2)),
            Task.ymdKey(shiftDay(today, 10)), // 孤立手动跳过，+3 未跳过
          ]);
      final p = await buildWith([legacy]);

      // 延长到 +4：延长段 (+2, +4] 的 +3/+4 原先未跳过 → extNewlyAdded=true，不吸收；
      // 即便 +3 原先被跳过，新终点后的 +4 未跳过也会断开连续段，+10 仍保留。
      await p.pauseRepeatsUntil('r', shiftDay(today, 4));
      var t = p.byId('r')!;
      expect(t.skipDates.contains(Task.ymdKey(shiftDay(today, 10))), isTrue);

      // 再把窗口从 +4 延到 +10（跨过孤立键 +10）：+4 已在 skipDates、+5..+9 未跳过
      // → 延长段有新跳过日 → 仍按正常并集，不会吞掉窗口终点。
      await p.pauseRepeatsUntil('r', shiftDay(today, 10));
      t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 10)));
      expect(t.repeatsOn(shiftDay(today, 6)), isFalse);
    });

    test('load() 启动自愈：截断未过期显式窗口后连续循环日残留并落盘；孤立跳过与已过期窗口不误伤',
        () async {
      final today = dayOf(DateTime.now());
      final dailyA = mk('a',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
            Task.ymdKey(shiftDay(today, 10)), // 连续段之后的孤立手动跳过
          ]);
      final dailyB = mk('b',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            Task.ymdKey(shiftDay(today, 0)),
            Task.ymdKey(shiftDay(today, 2)),
            Task.ymdKey(shiftDay(today, 5)), // +3 未跳过 → 起点即不连续，不动
          ]);
      // weekly 周一：从 +2 之后第一个周一起连续 3 个周一 + 隔一周的孤立第 5 个周一。
      DateTime m1 = shiftDay(today, 3);
      while (m1.weekday != DateTime.monday) {
        m1 = shiftDay(m1, 1);
      }
      final m2 = shiftDay(m1, 7);
      final m3 = shiftDay(m1, 14);
      final m5 = shiftDay(m1, 28);
      final weeklyC = mk('c',
          repeat: RepeatType.weekly,
          weekdays: const [DateTime.monday],
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            Task.ymdKey(m3),
            Task.ymdKey(m5),
            Task.ymdKey(m1),
            Task.ymdKey(m2),
          ]);
      final expiredD = mk('d',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, -1)),
          skipDates: [
            Task.ymdKey(shiftDay(today, 1)),
            Task.ymdKey(shiftDay(today, 2)),
          ]);

      await LocalDatabase.instance
          .replaceTasks([dailyA, dailyB, weeklyC, expiredD], const <Task>[]);
      final p = TaskProvider();
      await p.load();

      final a = p.byId('a')!;
      expect(a.skipDates.toSet(), <String>{
        Task.ymdKey(shiftDay(today, 0)),
        Task.ymdKey(shiftDay(today, 1)),
        Task.ymdKey(shiftDay(today, 2)),
        Task.ymdKey(shiftDay(today, 10)),
      });
      expect(a.pausedUntil, Task.ymdKey(shiftDay(today, 2)));
      expect(a.repeatsOn(shiftDay(today, 3)), isTrue);
      expect(a.repeatsOn(shiftDay(today, 4)), isTrue);
      expect(a.repeatsOn(shiftDay(today, 10)), isFalse,
          reason: '孤立的窗口外手动跳过键 +10 不属于连续残留段，必须保留');

      expect(p.byId('b')!.skipDates.toSet(), dailyB.skipDates.toSet(),
          reason: '紧邻窗口的第一个循环日未跳过 → 无残留段，孤立 +5 保留');

      final c = p.byId('c')!;
      expect(c.skipDates, <String>[Task.ymdKey(m5)],
          reason: 'weekly 的连续「循环日」指相邻 occurrence（跨非循环日也算连续），'
              'm1..m3 截断而隔开的 m5 保留');
      expect(c.repeatsOn(m1), isTrue);
      expect(c.repeatsOn(m2), isTrue);
      expect(c.repeatsOn(m3), isTrue);
      expect(c.repeatsOn(m5), isFalse);

      expect(p.byId('d')!.skipDates.toSet(), expiredD.skipDates.toSet(),
          reason: '已过期显式窗口由 v3.3.3 的回落推导负责展示恢复入口，本自愈只针对未过期窗口');
      expect(p.byId('d')!.pauseDisplay!.derived, isTrue);

      // 重启再次 load：确认截断结果已 _persistTasksOnly 落库。
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('a')!.skipDates, a.skipDates);
      expect(p2.byId('c')!.skipDates, <String>[Task.ymdKey(m5)]);
    });
  });

  // ── U-1 同终点重设不再误报「没有需要暂停的循环日」 ────────────────
  group('U-1 同终点重设语义与文案', () {
    test('Provider：已暂停到 +5 重选 +5（含今天已完成变体）→ unchanged=true 且 until=+5，状态零变更',
        () async {
      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final p = await buildWith([
        mk('r', due: at(today, 9), repeat: RepeatType.daily),
      ]);
      final r1 = await p.pauseRepeatsUntil('r', target);
      expect(r1.unchanged, isFalse);
      expect(r1.until, target);

      final r2 = await p.pauseRepeatsUntil('r', target);
      expect(r2.unchanged, isTrue);
      expect(r2.until, target, reason: 'unchanged + until 非空专供详情页展示当前生效暂停终点');
      expect(r2.alreadySkipped, isFalse);
      expect(r2.saved, isTrue);
      expect(p.byId('r')!.skipDates, hasLength(6));

      // 变体：今天已完成 + 已暂停到 +5 → 重选 +5。
      final p2 = await buildWith([
        mk('r2', due: at(today, 9), repeat: RepeatType.daily),
      ]);
      await p2.markOccurrenceDone('r2', today);
      await p2.pauseRepeatsUntil('r2', target);
      final beforeSkips = p2.byId('r2')!.skipDates;
      final r3 = await p2.pauseRepeatsUntil('r2', target);
      expect(r3.unchanged, isTrue);
      expect(r3.until, target);
      expect(p2.byId('r2')!.skipDates, beforeSkips);
      expect(p2.byId('r2')!.isDoneOn(today), isTrue);
    });

    test('Provider 边界：非窗口 no-op（手动跳过今天后选今天）unchanged=true 但 until=null、alreadySkipped=true',
        () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r', due: at(today, 9), repeat: RepeatType.daily),
      ]);
      await p.skipOccurrence('r', day: today);
      final r = await p.pauseRepeatsUntil('r', today);
      expect(r.unchanged, isTrue);
      expect(r.until, isNull,
          reason: '未建立显式暂停窗口时 until 仍为 null，详情页走「已处于跳过状态」文案而非「已暂停至」');
      expect(r.alreadySkipped, isTrue);
      expect(p.byId('r')!.pausedUntil, isNull);
    });

    testWidgets('widget：已暂停到 +5 后重选同一天 → 「已暂停至 M月d日（未改变）」，无撤销横幅（Probe 1W）',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final p = (await tester.runAsync(() async {
        final prov = await buildWith([
          mk('r',
              title: '每日晨跑',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60),
        ]);
        await prov.pauseRepeatsUntil('r', target);
        return prov;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
      await pickDateInOpenDialog(tester, target);

      expect(tester.takeException(), isNull);
      expect(find.text('已暂停至 ${target.month}月${target.day}日（未改变）'),
          findsOneWidget);
      expect(find.text('所选范围内没有需要暂停的循环日'), findsNothing,
          reason: 'U-1 回归：窗口内明明有循环日且正处于暂停态，不得再报「没有需要暂停的循环日」');
      expect(find.textContaining('已暂停「'), findsNothing,
          reason: 'U-1：同终点重设零变更，不得弹「已暂停至…」撤销横幅');
      expect(p.byId('r')!.pausedUntil, Task.ymdKey(target));

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));

    testWidgets('widget：今天已完成 + 已暂停到 +5 重选 +5 → 「已暂停至 M月d日（未改变）」，不误报「今天已完成，无需暂停」',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final p = (await tester.runAsync(() async {
        final prov = await buildWith([
          mk('r',
              title: '每日阅读',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60),
        ]);
        await prov.markOccurrenceDone('r', today);
        await prov.pauseRepeatsUntil('r', target);
        return prov;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();
      await pickDateInOpenDialog(tester, target);

      expect(tester.takeException(), isNull);
      expect(find.text('已暂停至 ${target.month}月${target.day}日（未改变）'),
          findsOneWidget);
      expect(find.text('今天已完成，无需暂停'), findsNothing);
      expect(find.text('所选范围内没有需要暂停的循环日'), findsNothing);
      expect(find.textContaining('已暂停「'), findsNothing);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── U-3 预览弹层缺失态可逆 ──────────────────────────────────────
  group('U-3 预览弹层任务恢复联动', () {
    testWidgets('弹层打开期间删除 → 缺失占位 → restoreFromTrash 恢复 → 弹层回到循环日预览（Probe 3）',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '待恢复的晨会',
                due: at(today, 9),
                repeat: RepeatType.daily,
                repeatMinute: 9 * 60),
          ])))!;

      await tester.pumpWidget(sheetHost(p, p.byId('r')!));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();
      expect(find.text('未来循环日预览'), findsOneWidget);

      await tester.runAsync(() => p.deleteTasks(['r']));
      await tester.pumpAndSettle();
      expect(find.text('任务已删除'), findsOneWidget);
      expect(find.text('未来循环日预览'), findsNothing);

      var ok = false;
      await tester.runAsync(() async {
        ok = await p.restoreFromTrash('r');
      });
      expect(ok, isTrue);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(p.byId('r'), isNotNull);
      expect(find.text('任务已删除'), findsNothing,
          reason: 'U-3：任务已恢复到库中，弹层不得继续停在缺失占位');
      expect(find.text('未来循环日预览'), findsOneWidget);
      expect(find.textContaining('待恢复的晨会'), findsOneWidget);
      expect(find.byType(PopupMenuButton<String>), findsWidgets,
          reason: '恢复后行操作菜单必须回来（说明回到真实预览分支而非仅改文案）');
    }, timeout: const Timeout(Duration(seconds: 60)));

    testWidgets('弹层打开期间删除 → 缺失占位 → undoDelete 撤销删除 → 弹层回到循环日预览',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '撤销删除的任务',
                due: at(today, 9),
                repeat: RepeatType.daily,
                repeatMinute: 9 * 60),
          ])))!;

      await tester.pumpWidget(sheetHost(p, p.byId('r')!));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();

      var batchId = 0;
      await tester.runAsync(() async {
        final r = await p.deleteTasksAs(['r']);
        batchId = r.$1;
      });
      await tester.pumpAndSettle();
      expect(find.text('任务已删除'), findsOneWidget);

      var applied = false;
      await tester.runAsync(() async {
        final r = await p.undoDelete(batchId);
        applied = r.applied;
      });
      expect(applied, isTrue);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('任务已删除'), findsNothing);
      expect(find.text('未来循环日预览'), findsOneWidget);
      expect(find.textContaining('撤销删除的任务'), findsOneWidget);
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── U-2 农历与「+N」2dp 间距 ────────────────────────────────────
  group('U-2 月格农历与「+N」间距', () {
    testWidgets('真实字体 PROBE-2 四组配置：农历→+N 为 2dp、日期→农历为 2dp、日期自然宽与 +N 档位不降',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final cases = <(double, double, int, String)>[
        (360, 1.0, 12, '9+'),
        (360, 1.0, 3, '+1'),
        (411, 1.0, 12, '+10'),
        (411, 1.0, 3, '+1'),
      ];

      for (final c in cases) {
        tester.view.physicalSize = Size(c.$1, 900);
        final p = (await tester.runAsync(() => buildWith([
              for (var i = 0; i < c.$3; i++)
                mk('t$i', title: '任务$i', due: at(today, 9 + i % 3)),
            ])))!;

        await tester.pumpWidget(calendarApp(p,
            fontFamily: family, scaler: TextScaler.linear(c.$2)));
        await tester.pumpAndSettle();

        final label = '${c.$1}dp/${c.$2}/${c.$3}条';
        expect(tester.takeException(), isNull, reason: '配置 $label 不得有渲染溢出');
        expect(find.byKey(cellKey(today)), findsOneWidget);

        final plusTextFinder = find.descendant(
            of: find.byKey(plusKey(today)), matching: find.byType(Text));
        expect(plusTextFinder, findsOneWidget);
        expect(tester.widget<Text>(plusTextFinder).data, c.$4,
            reason: '配置 $label 农历让出 2dp 后不得降低「+N」既有档位（实际 ${tester.widget<Text>(plusTextFinder).data}）');
        expect(tester.widget<Text>(plusTextFinder).style?.fontSize, 9,
            reason: '配置 $label「+N」保持 9px 原档位');

        final dateRect = tester.getRect(find.byKey(dateKey(today)));
        final lunarFinder = find.byKey(lunarKey(today));
        expect(lunarFinder, findsOneWidget);
        final lunarRect = tester.getRect(lunarFinder);
        final plusRect = tester.getRect(plusTextFinder);

        expect(dateRect.width, greaterThanOrEqualTo(13.5),
            reason: '配置 $label 日期保持自然宽');
        expect(lunarRect.left - dateRect.right, closeTo(2.0, 0.01),
            reason: '配置 $label 日期↔农历保持 2dp（实测 ${lunarRect.left - dateRect.right}）');
        expect(plusRect.left - lunarRect.right, closeTo(2.0, 0.01),
            reason: 'U-2 配置 $label 农历↔「+N」必须为 2dp（修前为 0.0，实测 '
                '${plusRect.left - lunarRect.right}）');

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    }, timeout: const Timeout(Duration(seconds: 90)));

    testWidgets('真实字体：无「+N」（隐藏数 0）时日格无溢出、日期自然宽', (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体，跳过');
        return;
      }
      tester.view.physicalSize = const Size(360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', title: '甲', due: at(today, 9)),
            mk('b', title: '乙', due: at(today, 10)),
          ])))!;
      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(1.0)));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(plusKey(today)), findsNothing);
      expect(tester.getSize(find.byKey(dateKey(today))).width,
          greaterThanOrEqualTo(13.5));
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── U-4 scheduleChanged 改比 next 的调度用例 ────────────────────
  group('U-4 导入覆盖提醒重排判据（scheduleChanged 比 next）', () {
    test('next.skipDates 因互斥清理改变（anchored.skipDates 与 old 相同）→ 触发撤挂重排', () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final at8 = at(today, 8);
      // 存量脏数据：同一天既在 skipDates 又在 doneDates，status 已为 done。
      final old = mk('334001',
          title: '晨会',
          due: at(today, 9),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60,
          status: TaskStatus.done,
          completedAt: at8,
          skipDates: [todayKey],
          doneDates: [todayKey]);
      final p = await buildWith([old], notificationsEnabled: true);
      notifCalls.clear();

      // 导入源携带相同 skipDates/doneDates（故 anchored.skipDates == old.skipDates），
      // 且源显式给 status=done：_applyTaskUpdate 互斥清掉 next.skipDates 的 todayKey、
      // doneDates 幂等不变、status 不变 → 唯一能让 scheduleChanged 为真的是比 next.skipDates。
      await p.importDedup(
        [
          mk('334001',
              title: '晨会',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60,
              status: TaskStatus.todo,
              skipDates: [todayKey],
              doneDates: [todayKey]),
        ],
        [null],
        overwrite: true,
        statuses: const [TaskStatus.done],
        completedAts: [at8],
      );
      await drainMicrotasks();

      expect(p.byId('334001')!.skipDates, isEmpty,
          reason: '前置确认互斥清理确实只改在 next 上');
      expect(p.byId('334001')!.doneDates, [todayKey]);
      expect(notifCalls.where((c) => c.method == 'cancel'), isNotEmpty,
          reason: 'U-4：next.skipDates 变化必须撤掉旧重复提醒槽位');
      expect(notifCalls.where((c) => c.method == 'zonedSchedule'), isNotEmpty,
          reason: 'U-4：若 scheduleChanged 退回比 anchored.skipDates，此处 0 次 zonedSchedule');
    });

    test('next.doneDates 因导入补写而改变（status 恒 done、anchored.doneDates 与 old 相同）→ 触发撤挂重排',
        () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final at8 = at(today, 8);
      // v3.3.3 P3-1 修复针对的典型存量任务：status 已是 done、completedAt 在今日，
      // 但 doneDates 缺失；导入源也未携带 doneDates → anchored.doneDates == [] == old.doneDates。
      final old = mk('334002',
          title: '读书',
          due: at(today, 9),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60,
          status: TaskStatus.done,
          completedAt: at8,
          doneDates: const [],
          skipDates: const []);
      final p = await buildWith([old], notificationsEnabled: true);
      notifCalls.clear();

      await p.importDedup(
        [
          mk('334002',
              title: '读书',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60,
              status: TaskStatus.todo),
        ],
        [null],
        overwrite: true,
        statuses: const [TaskStatus.done],
        completedAts: [at8],
      );
      await drainMicrotasks();

      final t = p.byId('334002')!;
      expect(t.doneDates, [todayKey], reason: '前置确认 next.doneDates 已补写完成日落点');
      expect(t.status, TaskStatus.done);
      expect(t.skipDates, isEmpty);
      // status 未翻转（statusChanged == false）、title 未变、skipDates 未变、doneDates
      // 仅在 next 上改变 → 只有 scheduleChanged 的 `next.doneDates` 分支能触发重排。
      expect(notifCalls.where((c) => c.method == 'cancel'), isNotEmpty,
          reason: 'U-4：doneDates 补写改变提醒落点过滤，必须重排');
      expect(notifCalls.where((c) => c.method == 'zonedSchedule'), isNotEmpty);
    });

    test('负向对照：导入覆盖无任何影响提醒的字段差异 → 不做多余撤挂重排', () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final at8 = at(today, 8);
      final clean = mk('334003',
          title: '干净晨会',
          due: at(today, 9),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60,
          status: TaskStatus.done,
          completedAt: at8,
          doneDates: [todayKey],
          skipDates: const []);
      final p = await buildWith([clean], notificationsEnabled: true);
      notifCalls.clear();

      await p.importDedup(
        [
          mk('334003',
              title: '干净晨会',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60,
              status: TaskStatus.done,
              completedAt: at8,
              doneDates: [todayKey]),
        ],
        [null],
        overwrite: true,
        statuses: const [TaskStatus.done],
        completedAts: [at8],
      );
      await drainMicrotasks();

      expect(notifCalls.where((c) => c.method == 'cancel'), isEmpty,
          reason: '字段与最终 next 完全一致时不应触发无意义撤挂（证明前两例的正向信号非环境噪音）');
      expect(notifCalls.where((c) => c.method == 'zonedSchedule'), isEmpty);
    });
  });
}
