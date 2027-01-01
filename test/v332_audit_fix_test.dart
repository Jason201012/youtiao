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
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/occurrence_sheet.dart';

import 'test_helpers.dart';

/// v3.3.2 审计报告修复轮回归测试（2026-12-20）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.2）》的新发现：
/// - **P3-1** 导入覆盖（allowStatusChange）写 completed 不清同日 skip、不补完成时间；
/// - **P3-2** `rescheduleOnceOccurrence` 成功路径作废凭据后已完成日撤销丢完成态；
///   弹层 `_task` 不监听 provider；
/// - **P3-3** `endRepeat` 只清 `pausedUntil`、不清暂停窗口写入的 `skipDates`；
/// - **U-1** 月格 `+N` 两位数退化 / 320dp 2.0× 被 FittedBox 缩到 4.3dp；
/// - **U-2** 已完成 + 暂停到今天：零天被跳过却写 `pausedUntil` 并报「已暂停」；
/// - **U-3** 历史遗留「非循环日 skip」让详情页显示「今天已跳过」且无撤销入口。
///
/// 不落用例的项：
/// - **P1-1 存量更新桥接**：纯发布侧动作（releases-4 stub / 改清单），客户端无可改代码；
/// - **U-4 发布说明补 info 数 / dev_dependencies**：文档与依赖清单事项，非本轮产品代码；
/// - **U-2 紧凑模式 / U-4 移交撤销条被新弹层遮住**：报告已声明的历史开放交互项。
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
    // 复用 shared_preferences 自带 mock（不直接引用 platform_interface 包，
    // 避免新增 depend_on_referenced_packages info）。
    SharedPreferences.setMockInitialValues(<String, Object>{});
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
    List<int> weekdays = const [],
    int? repeatMinute,
    DateTime? completedAt,
    int? estimateMinutes,
    List<String> skipDates = const [],
    List<String> doneDates = const [],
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
        repeatWeekdays: weekdays,
        repeatMinute: repeatMinute,
        estimateMinutes: estimateMinutes,
        skipDates: skipDates,
        doneDates: doneDates,
      );

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
  DateTime at(DateTime d, int h, [int m = 0]) =>
      DateTime(d.year, d.month, d.day, h, m);
  DateTime shiftDay(DateTime d, int n) =>
      DateTime(d.year, d.month, d.day + n);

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
      final loader = FontLoader('AuditRealFontV332')
        ..addFont(Future<ByteData>.value(
            ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      return 'AuditRealFontV332';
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

  Key cellKey(DateTime d) =>
      ValueKey('cal-month-cell-${d.year}-${d.month}-${d.day}');
  Key plusKey(DateTime d) =>
      ValueKey('cal-month-plus-${d.year}-${d.month}-${d.day}');

  // ── P3-1 导入覆盖完成态互斥 ──────────────────────────────────────
  group('P3-1 导入覆盖（allowStatusChange）完成态互斥', () {
    test('今天已跳过的每日任务 → CSV 覆盖为已完成：清同日跳过、不出现同日双态',
        () async {
      final today = dayOf(DateTime.now());
      final now = DateTime.now();
      final p = await buildWith([
        mk('r',
            title: '每日晨会',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.skipOccurrence('r', day: today);
      expect(p.byId('r')!.skipDates, contains(Task.ymdKey(today)));

      final incoming = mk('r',
          title: '每日晨会',
          due: at(today, 9),
          status: TaskStatus.done,
          completedAt: now);
      final res = await p.importDedup(
        [incoming],
        [null],
        overwrite: true,
        statuses: [TaskStatus.done],
        completedAts: [now],
      );
      expect(res.overwritten, 1);
      expect(res.saved, isTrue);

      final t = p.byId('r')!;
      expect(t.done, isTrue);
      expect(t.isDoneOn(today), isTrue);
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))),
          reason: 'P3-1：旧实现只写 status / completedAt，不清 skipDates，'
              '同日 done && skipped 并存、repeatsOn(today)=false');
      expect(t.repeatsOn(today), isTrue,
          reason: 'P3-1：清掉同日跳过后循环日应恢复正常出现在今天');
    });

    test('来源只给「状态=已完成」无完成时间：补 completedAt 且 isDoneOn(today)=true',
        () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            title: '每日晨会',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.skipOccurrence('r', day: today);

      final incoming = mk('r',
          title: '每日晨会',
          due: at(today, 9),
          status: TaskStatus.done);
      final res = await p.importDedup(
        [incoming],
        [null],
        overwrite: true,
        statuses: [TaskStatus.done],
      );
      expect(res.overwritten, 1);

      final t = p.byId('r')!;
      expect(t.done, isTrue);
      expect(t.completedAt, isNotNull,
          reason: 'P3-1：旧实现 completedAt 回填为 null → status=done 但 '
              'isDoneOn(today)=false，列表显示已完成、日历 / 统计按未完成算');
      expect(t.isDoneOn(today), isTrue);
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))));
    });
  });

  // ── P3-2 改期成功路径撤销还原完成态 ──────────────────────────────
  group('P3-2 已完成日改期 → 撤销仍还原完成态', () {
    test('副本路径：撤销带 doneUndo 还原原日完成记录', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      final p = await buildWith([
        mk('r',
            title: '每周例会',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: [today.weekday],
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);
      final before = p.byId('r')!;
      expect(before.isDoneOn(today), isTrue);

      final res = await p.rescheduleOnceOccurrence('r', tomorrow);
      expect(res.copy, isNotNull);
      expect(res.doneUndo, isNotNull,
          reason: 'P3-2：成功路径清掉原日完成态，返回值必须携带快照供撤销还原');
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      expect(p.byId('r')!.skipDates, contains(Task.ymdKey(today)));

      // 模拟 UI 的 10 秒撤销：删副本 + 取消跳过并回传快照。
      await p.discardTask(res.copy!.id);
      final ok = await p.unskipOccurrence('r',
          day: today, restoreDone: res.doneUndo);
      expect(ok, isTrue);
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isTrue,
          reason: 'P3-2：旧实现成功路径作废凭据且返回值不带 doneWasCleared，'
              '撤销后原日变成「未完成、未跳过」，统计 / 连续天数少一天');
      expect(t.done, isTrue);
      expect(t.completedAt, isNotNull);
      expect(t.doneDates, contains(Task.ymdKey(today)));
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))));
    });

    test('coveredByLoop 路径：撤销带 doneUndo 还原原日完成记录', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      final p = await buildWith([
        mk('r',
            title: '每天喝水',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);

      final res = await p.rescheduleOnceOccurrence('r', tomorrow);
      expect(res.coveredByLoop, isTrue);
      expect(res.doneUndo, isNotNull);
      expect(p.byId('r')!.isDoneOn(today), isFalse);

      final ok = await p.unskipOccurrence('r',
          day: today, restoreDone: res.doneUndo);
      expect(ok, isTrue);
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isTrue,
          reason: 'P3-2：coveredByLoop 成功路径同样必须可经快照撤销还原完成态');
      expect(t.done, isTrue);
      expect(t.doneDates, contains(Task.ymdKey(today)));
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))));
    });

    test('历史形态（status=done + completedAt 同日、doneDates 空）同样可撤销还原',
        () async {
      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      final now = DateTime.now();
      final p = await buildWith([
        mk('r',
            title: '每周例会',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: [today.weekday],
            repeatMinute: 9 * 60,
            status: TaskStatus.done,
            completedAt: now),
      ]);
      expect(p.byId('r')!.isDoneOn(today), isTrue,
          reason: '前置：v2.9.0 前数据形态以 done && completedAt 同日判完成');

      final res = await p.rescheduleOnceOccurrence('r', tomorrow);
      expect(res.copy, isNotNull);
      expect(res.doneUndo, isNotNull,
          reason: 'P3-2：doneWasCleared 与 isDoneOn / skipOccurrence 同源，'
              '不得只看 doneDates.contains');
      expect(p.byId('r')!.isDoneOn(today), isFalse);

      await p.discardTask(res.copy!.id);
      await p.unskipOccurrence('r', day: today, restoreDone: res.doneUndo);
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isTrue);
      expect(t.done, isTrue);
      expect(t.completedAt, isNotNull);
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))));
    });

    testWidgets('预览弹层监听 provider：打开期间外部标记完成 → 菜单实时不可跳过',
        (tester) async {
      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '晨跑',
                due: at(today, 7),
                repeat: RepeatType.daily,
                repeatMinute: 7 * 60),
          ])))!;

      await tester.pumpWidget(MaterialApp(
        theme: lightTheme,
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => OccurrenceSheet.show(ctx, p.byId('r')!, p),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // 弹层打开期间，经通知动作 / 其它入口把今天标记完成。
      await tester.runAsync(() => p.markOccurrenceDone('r', today));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(PopupMenuButton<String>).first);
      await tester.pumpAndSettle();
      expect(find.text('标记未完成'), findsOneWidget,
          reason: 'P3-2：弹层 `_task` 旧实现不监听 provider，外部标记完成后'
              '仍按陈旧快照显示待处理');
      expect(find.text('跳过一次'), findsNothing,
          reason: 'P3-2：已完成行的菜单不应再提供跳过 / 改期入口');
      expect(find.text('移到下一天'), findsNothing);
    });
  });

  // ── P3-3 结束重复清暂停窗口 skipDates ───────────────────────────
  group('P3-3 结束重复清暂停窗口 skipDates', () {
    test('暂停窗口 → endRepeat(保留待办) → 重开重复后原暂停日不再被静默跳过',
        () async {
      final today = dayOf(DateTime.now());
      final until = shiftDay(today, 5);
      final tomorrow = shiftDay(today, 1);
      final p = await buildWith([
        mk('r',
            title: '每天喝水',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);

      final pr = await p.pauseRepeatsUntil('r', until);
      expect(pr.until, until);
      expect(p.byId('r')!.skipDates, isNotEmpty);
      expect(p.byId('r')!.pausedUntil, Task.ymdKey(until));

      final ended = await p.endRepeat('r');
      expect(ended, isTrue);
      final endedTask = p.byId('r')!;
      expect(endedTask.pausedUntil, isNull);
      expect(endedTask.skipDates, isEmpty,
          reason: 'P3-3：旧实现只清 pausedUntil，暂停窗口写入的 skipDates 原样残留，'
              '重开重复后 12/21–12/25 仍被静默跳过');
      expect(endedTask.repeatEnded, isTrue);

      // 模拟之后在编辑弹层重新开启重复（去掉结束日期）。
      await p.updateTask(endedTask.copyWith(repeatUntil: null));
      final reopened = p.byId('r')!;
      expect(reopened.repeatEnded, isFalse);
      expect(reopened.repeatsOn(today), isTrue);
      expect(reopened.repeatsOn(tomorrow), isTrue,
          reason: 'P3-3：重开重复后原暂停窗口的循环日必须恢复出现');
      expect(reopened.pausedToday, isFalse);
    });

    test('endRepeat(markDone:true)：窗口 skip 清空且今天完成记录保留', () async {
      final today = dayOf(DateTime.now());
      final until = shiftDay(today, 5);
      final tomorrow = shiftDay(today, 1);
      final p = await buildWith([
        mk('r',
            title: '每天喝水',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.pauseRepeatsUntil('r', until);

      final ok = await p.endRepeat('r', markDone: true);
      expect(ok, isTrue);
      final t = p.byId('r')!;
      expect(t.skipDates, isEmpty,
          reason: 'P3-3：markDone 变体旧实现只清今天，明天起仍残留窗口跳过键');
      expect(t.isDoneOn(today), isTrue);
      expect(t.done, isTrue);
      expect(t.doneDates, contains(Task.ymdKey(today)));
      expect(t.pausedToday, isFalse);

      await p.updateTask(t.copyWith(repeatUntil: null));
      final reopened = p.byId('r')!;
      expect(reopened.repeatsOn(tomorrow), isTrue,
          reason: 'P3-3：重开重复后原暂停窗口的循环日必须恢复出现');
    });

    test('只清窗口内键：保留过去历史跳过与窗口外孤立未来跳过', () async {
      final today = dayOf(DateTime.now());
      final yesterday = shiftDay(today, -1);
      final farFuture = shiftDay(today, 10);
      final p = await buildWith([
        mk('r',
            title: '每天喝水',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            skipDates: [Task.ymdKey(yesterday), Task.ymdKey(farFuture)]),
      ]);

      final pr = await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      expect(pr.until, isNotNull);
      await p.endRepeat('r');
      final t = p.byId('r')!;
      expect(t.skipDates, unorderedEquals([Task.ymdKey(yesterday), Task.ymdKey(farFuture)]),
          reason: 'P3-3：清理口径与 resumeRepeats 一致，只清 [today, pausedUntil]，'
              '过去历史与窗口外孤立未来跳过保留');
    });
  });

  // ── U-2 已完成 + 暂停到今天的零跳过 no-op ─────────────────────────
  group('U-2 暂停窗口零跳过日 no-op', () {
    test('已完成今天 + 暂停到今天：不写 pausedUntil、返回 until=null', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            title: '每天喝水',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);

      final r = await p.pauseRepeatsUntil('r', today);
      expect(r.until, isNull,
          reason: 'U-2：旧实现今天已完成时跳过今天仍写 pausedUntil=today 并返回 '
              'until=today，详情页显示「已暂停至 M/d，点按恢复」实际零天被跳过');
      expect(r.saved, isTrue);
      final t = p.byId('r')!;
      expect(t.pausedUntil, isNull);
      expect(t.pausedToday, isFalse);
      expect(t.skipDates, isEmpty);
      expect(t.isDoneOn(today), isTrue);
    });

    test('窗口内不含任何循环日：同样返回 null、不写 pausedUntil', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      final excluded = {today.weekday, tomorrow.weekday};
      final weekday = [1, 2, 3, 4, 5, 6, 7].firstWhere((w) => !excluded.contains(w));
      final p = await buildWith([
        mk('r',
            title: '每周例会',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: [weekday],
            repeatMinute: 9 * 60),
      ]);

      final r = await p.pauseRepeatsUntil('r', tomorrow);
      expect(r.until, isNull);
      expect(r.saved, isTrue);
      final t = p.byId('r')!;
      expect(t.pausedUntil, isNull);
      expect(t.pausedToday, isFalse);
      expect(t.skipDates, isEmpty);
    });

    testWidgets('已完成今天：详情页不再显示「已暂停至今天」恢复入口', (tester) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() async {
        final provider = await buildWith([
          mk('r',
              title: '每天喝水',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60),
        ]);
        await provider.markOccurrenceDone('r', today);
        await provider.pauseRepeatsUntil('r', today);
        return provider;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('已暂停至'), findsNothing,
          reason: 'U-2：零天被跳过时不得显示「已暂停至 M/d」');
      expect(find.textContaining('点按恢复'), findsNothing);
    });
  });

  // ── U-3 非循环日 legacy skip 不再造成死路 ────────────────────────
  group('U-3 非循环日 legacy skip', () {
    testWidgets('非循环日的跳过键被忽略：文案回到「今天不是循环日」且改期不被拦截',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final otherWeekday = today.weekday == DateTime.sunday
          ? DateTime.monday
          : today.weekday + 1;
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '每周例会',
                due: at(today, 9),
                repeat: RepeatType.weekly,
                weekdays: [otherWeekday],
                repeatMinute: 9 * 60,
                skipDates: [todayKey]),
          ])))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.text('今天已跳过'), findsNothing,
          reason: 'U-3：旧判据不看 isRepeatingToday，非循环日的无效 skip 键'
              '让页面显示「今天已跳过」并拦截改期，但没有任何撤销入口');
      final skipBtn = find.widgetWithText(OutlinedButton, '今天不是循环日');
      expect(skipBtn, findsOneWidget);
      expect(tester.widget<OutlinedButton>(skipBtn).onPressed, isNull);

      await tester.tap(find.text('仅此一次改期'));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget,
          reason: 'U-3：非循环日的跳过键无效，不应拦截「仅此一次改期」');
      expect(find.textContaining('今天已跳过'), findsNothing);
      // 关闭日期选择器，避免遗留路由。
      Navigator.of(tester.element(find.byType(DatePickerDialog))).pop();
      await tester.pumpAndSettle();
    });
  });

  // ── U-1 月格 +N 形态与可读性 ─────────────────────────────────────
  group('U-1 月格 +N 形态与可读性', () {
    testWidgets('真实字体 360dp 1.0×：两位数 +N 放不下 → 显示「9+」而非裸「+」',
        (tester) async {
      final family = await loadRealFont();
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
            for (var i = 0; i < 12; i++)
              mk('t$i', title: '任务$i', due: at(today, 9 + i % 3)),
          ])))!;

      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(1.0)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final plus = find.descendant(
          of: find.byKey(cellKey(today)), matching: find.text('9+'));
      expect(plus, findsOneWidget,
          reason: 'U-1：旧实现在 360dp 1.0× 下 +10 放不下时退化回裸「+」，'
              '隐藏条数在主流量配置全部不可见');
      final box = tester.getSize(find.byKey(plusKey(today)));
      expect(box.height, greaterThanOrEqualTo(12.0),
          reason: 'U-1：「9+」应保持完整字号高度，不被 FittedBox 压扁');
    });

    testWidgets('真实字体 411dp 1.0×：完整 +N 仍原样显示', (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.physicalSize = const Size(411, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nowDate = dayOf(DateTime.now());
      // P2-1（v3.3.8 审计）：固定取当月 10 号（两位数日号）作为被测日——每月 1–9
      // 日日号文本自然宽仅 ~6.9dp、+N 预算反更宽，写死两位数的宽度/档位断言必挂。
      final today = DateTime(nowDate.year, nowDate.month, 10);
      final p = (await tester.runAsync(() => buildWith([
            for (var i = 0; i < 12; i++)
              mk('t$i', title: '任务$i', due: at(today, 9 + i % 3)),
          ])))!;

      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(1.0)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final fullPlus = find.descendant(
          of: find.byKey(cellKey(today)),
          matching: find.byWidgetPredicate((w) =>
              w is Text && RegExp(r'^\+\d+$').hasMatch(w.data ?? '')));
      expect(fullPlus, findsOneWidget,
          reason: 'U-1：411dp 1.0× 内宽足够，应保留完整 +N 数量语义');
      expect(find.descendant(
          of: find.byKey(cellKey(today)), matching: find.text('9+')),
          findsNothing);
    });

    testWidgets('真实字体 320dp 2.0×：仍用「+」而不再把完整 +N 压成 4.3dp',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nowDate = dayOf(DateTime.now());
      // P2-1（v3.3.8 审计）：固定取当月 10 号（两位数日号）作为被测日——每月 1–9
      // 日日号文本自然宽仅 ~6.9dp、+N 预算反更宽，写死两位数的宽度/档位断言必挂。
      final today = DateTime(nowDate.year, nowDate.month, 10);
      final p = (await tester.runAsync(() => buildWith([
            for (var i = 0; i < 12; i++)
              mk('t$i', title: '任务$i', due: at(today, 9 + i % 3)),
          ])))!;

      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)), matching: find.text('+')),
          findsOneWidget,
          reason: 'U-1：320dp 2.0× 放不下 +N 时应渲染「+」，'
              '旧实现退回完整 +10 被 FittedBox 压到 5.5×4.3dp 几乎不可辨');
      final box = tester.getSize(find.byKey(plusKey(today)));
      expect(box.height, greaterThanOrEqualTo(10.0),
          reason: 'U-1：缩略为「+」后等比缩放应保留可读高度（旧 +10 仅 4.3dp）');
    });

    testWidgets('U-1‴ 2.0× 补充：800dp 长区间标签隐藏且标题保留 ≥50dp',
        (tester) async {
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
            mk('a',
                title: '每日项目晨会',
                due: at(today, 10),
                estimateMinutes: 60),
          ])))!;

      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)),
              matching: find.text('09:00-10:00')),
          findsNothing,
          reason: 'U-1‴ 2.0×：长区间标签 + 50dp 标题预算超出 800dp 内宽，应隐藏标签');
      final titleSize = tester.getSize(find.descendant(
          of: find.byKey(cellKey(today)), matching: find.text('每日项目晨会')));
      expect(titleSize.width, greaterThanOrEqualTo(50.0),
          reason: 'U-1‴ 2.0×：标题应保留 ≥50dp（探针 84.6dp）');
    });
  });
}
