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
import 'package:todolist/widgets/occurrence_sheet.dart';

import 'test_helpers.dart';

/// v3.3.1 审计报告修复轮回归测试（2026-12-20）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.1）》的新发现：
/// - **P3-1‴** 月格两位数「+N」（当天 ≥12 条任务）再次把日期压成极小；
/// - **P3-2‴** 完成/跳过互斥未推广到「暂停直到」「结束并标记完成」；
/// - **P3-3‴** 详情页「今天已跳过」时「本次跳过」仍是假动作、「仅此一次改期」照常可点；
/// - **P3-4‴** 非循环日已完成的重复任务未被「仅此一次改期」守卫拦截；
/// - **P3-1″** 残留：`rescheduleOnceOccurrence` 成功路径不作废凭据、删除落盘失败
///   回滚时凭据已丢；
/// - **U-1‴** 月格时刻阈值按短标签估算，长区间标签把标题挤到约 3 个汉字；
/// - **U-2‴** 字体缺失改 `markTestSkipped`（见 v330 用例）与消息队列边界。
///
/// 不落用例的项：
/// - **P1-1 存量更新桥接**：纯发布侧动作（建 releases-4 stub / 改清单），客户端无可改代码；
/// - **U-2 紧凑模式 / U-4 移交撤销条层级**：报告已声明的遗留交互项，本轮未处理。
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
      final loader = FontLoader('AuditRealFontV331')
        ..addFont(Future<ByteData>.value(
            ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      return 'AuditRealFontV331';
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
  Key dateKey(DateTime d) =>
      ValueKey('cal-month-date-${d.year}-${d.month}-${d.day}');

  // ── P3-1‴ 两位数 +N 不再把日期压成极小 ─────────────────────────
  group('P3-1‴ 月格 +N 两位数时日期保持自然宽', () {
    final cases = <({double width, double scale})>[
      (width: 360, scale: 1.0),
      (width: 360, scale: 2.0),
      (width: 320, scale: 1.0),
      (width: 320, scale: 2.0),
    ];
    for (final c in cases) {
      testWidgets(
          '真实字体 ${c.width.toInt()}dp ${c.scale}×：12 条任务（+10）日期宽 ≥ 无 +N 格 90%',
          (tester) async {
        final family = await loadRealFont();
        if (family == null) {
          markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
          return;
        }
        tester.view.physicalSize = Size(c.width, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final today = dayOf(DateTime.now());
        final lastDay = DateTime(today.year, today.month + 1, 0).day;
        final plain = today.day < lastDay
            ? DateTime(today.year, today.month, today.day + 1)
            : DateTime(today.year, today.month, today.day - 1);

        final p = (await tester.runAsync(() => buildWith([
              // today：12 条 → 超出 maxChips → hidden ≥ 10 → 「+10」两位数
              for (var i = 0; i < 12; i++)
                mk('t$i', title: '任务$i', due: at(today, 9)),
              // plain：2 条 → 无 +N（对照）
              mk('p1', title: '甲', due: at(plain, 9)),
              mk('p2', title: '乙', due: at(plain, 10)),
            ])))!;

        await tester.pumpWidget(calendarApp(p,
            fontFamily: family, scaler: TextScaler.linear(c.scale)));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull,
            reason: 'P3-1‴：新预算不得引入 RenderFlex 溢出或布局异常');

        expect(
            find.descendant(
                of: find.byKey(cellKey(today)),
                matching: find.textContaining('+')),
            findsWidgets,
            reason: '前置：12 条任务必须触发两位数 +N，否则测不到两位数挤压路径');

        final crowd = tester.getSize(find.byKey(dateKey(today)));
        final plainSize = tester.getSize(find.byKey(dateKey(plain)));
        expect(plainSize.width, greaterThan(0));
        expect(crowd.width, greaterThanOrEqualTo(plainSize.width * 0.9),
            reason: 'P3-1‴：旧实现先按 +N 自然宽（1.2× 下 19.1dp）预留，'
                '360dp 2.0× 日期只剩 7.6dp、320dp 2.0× 只剩 1.9dp；'
                '现在日期自然宽优先，+N 只能在剩余宽里渲染');
      });
    }
  });

  // ── U-1‴ 月格时刻阈值按实际标签宽度动态判定 ──────────────────────
  group('U-1‴ 月格时刻阈值动态化', () {
    testWidgets('真实字体 800dp：带预估的区间标签不再出现，标题保留 ≥50dp',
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

      await tester.pumpWidget(calendarApp(p, fontFamily: family));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)),
              matching: find.text('09:00-10:00')),
          findsNothing,
          reason: 'U-1‴：长区间标签约 50.8dp + 14dp 开销 + 50dp 标题 = 约 115dp，'
              '800dp 内宽 94.6dp 不足——旧阈值 88 会让标题只剩约 29.8dp');

      final titleSize = tester.getSize(find.descendant(
          of: find.byKey(cellKey(today)), matching: find.text('每日项目晨会')));
      expect(titleSize.width, greaterThanOrEqualTo(50.0),
          reason: 'U-1‴：隐藏长标签后标题应占满剩余宽（约 80dp），≥5 个 10px 汉字');
    });

    testWidgets('真实字体 1024dp：内宽足够时显示长区间标签且标题仍 ≥50dp',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.physicalSize = const Size(1024, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a',
                title: '每日项目晨会',
                due: at(today, 10),
                estimateMinutes: 60),
          ])))!;

      await tester.pumpWidget(calendarApp(p, fontFamily: family));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)),
              matching: find.text('09:00-10:00')),
          findsOneWidget,
          reason: 'U-1‴：1024dp 内宽约 126.6dp ≥ 约 115dp，长区间标签应可见');

      final titleSize = tester.getSize(find.descendant(
          of: find.byKey(cellKey(today)), matching: find.text('每日项目晨会')));
      expect(titleSize.width, greaterThanOrEqualTo(50.0),
          reason: 'U-1‴：显示长标签时标题仍需保留 ≥50dp（旧探针 1024dp 为 61.8dp）');
    });

    testWidgets('真实字体 800dp：短标签 09:00 仍出现（U-1″ 口径不回退）',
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
            mk('a', title: '会议', due: at(today, 9)),
          ])))!;

      await tester.pumpWidget(calendarApp(p, fontFamily: family));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(
          find.descendant(
              of: find.byKey(cellKey(today)), matching: find.text('09:00')),
          findsOneWidget,
          reason: 'U-1‴：短标签 23.8dp + 64dp ≈ 88dp，800dp 内宽 94.6dp 仍应显示');

      final titleSize = tester.getSize(find.descendant(
          of: find.byKey(cellKey(today)), matching: find.text('会议')));
      expect(titleSize.width, greaterThanOrEqualTo(50.0),
          reason: 'U-1‴：短标签下标题约 56.8dp，阈值注释口径属实');
    });
  });

  // ── P3-2‴ 完成 / 跳过互斥横向推广 ───────────────────────────────
  group('P3-2‴ 完成/跳过互斥横向推广', () {
    test('已完成今天 → 暂停直到：今天不写入 skipDates，从明天起暂停', () async {
      final today = dayOf(DateTime.now());
      final until = shiftDay(today, 3);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);

      await p.markOccurrenceDone('r', today);
      expect(p.byId('r')!.isDoneOn(today), isTrue);

      final r = await p.pauseRepeatsUntil('r', until);
      expect(r.saved, isTrue);
      expect(r.until, isNotNull);

      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))),
          reason: 'P3-2‴：旧实现从 today 起把窗口内循环日全写入 skipDates，'
              '今天同时 done && skipped，预览今天行只剩「撤销跳过」');
      expect(t.skipDates, contains(Task.ymdKey(shiftDay(today, 1))));
      expect(t.skipDates, contains(Task.ymdKey(shiftDay(today, 3))));
      expect(t.isDoneOn(today), isTrue);
      expect(t.done, isTrue);
      expect(t.pausedUntil, isNotNull);
    });

    test('已跳过今天 → 结束并标记完成：清掉当天跳过，不出现同日双态', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);

      await p.skipOccurrence('r', day: today);
      expect(p.byId('r')!.skipDates, contains(Task.ymdKey(today)));

      final ok = await p.endRepeat('r', markDone: true);
      expect(ok, isTrue);

      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(Task.ymdKey(today))),
          reason: 'P3-2‴：旧实现只写 doneDates / status / completedAt，'
              '不调 _clearSkipFor → 同日 done && skipped');
      expect(t.done, isTrue);
      expect(t.isDoneOn(today), isTrue);
      expect(t.doneDates, contains(Task.ymdKey(today)));
    });

    testWidgets('预览弹层：同日 done && skipped（历史脏数据）仍可「标记未完成」',
        (tester) async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '晨跑',
                due: at(today, 7),
                repeat: RepeatType.daily,
                repeatMinute: 7 * 60,
                status: TaskStatus.done,
                completedAt: DateTime.now(),
                skipDates: [todayKey],
                doneDates: [todayKey]),
          ])))!;
      final task = p.byId('r')!;

      await tester.pumpWidget(MaterialApp(
        theme: lightTheme,
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => OccurrenceSheet.show(ctx, task, p),
              child: const Text('open'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(PopupMenuButton<String>).first);
      await tester.pumpAndSettle();

      expect(find.text('标记未完成'), findsOneWidget,
          reason: 'P3-2‴：旧判据 `!skipped` 一票否决，同日 done && skipped 时'
              '菜单只剩「撤销跳过」，用户在该行无法取消完成');
      expect(find.text('撤销跳过'), findsOneWidget);

      await tester.tap(find.text('标记未完成'));
      await tester.pumpAndSettle();
      expect(p.byId('r')!.isDoneOn(today), isFalse);
    });
  });

  // ── P3-3‴ 详情页「今天已跳过」状态 ──────────────────────────────
  group('P3-3‴ 详情页今天已跳过', () {
    testWidgets('「本次跳过」禁用并显示「今天已跳过」；「仅此一次改期」被拦截',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '每天喝水',
                due: at(today, 7),
                repeat: RepeatType.daily,
                repeatMinute: 7 * 60,
                skipDates: [todayKey]),
          ])))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.text('本次跳过'), findsNothing,
          reason: 'P3-3‴：旧实现 canSkipToday 用 occursOnIgnoringSkip，'
              '今天已跳过时「本次跳过」仍可点（幂等假动作 + 错位撤销）');
      final skipBtn = find.widgetWithText(OutlinedButton, '今天已跳过');
      expect(skipBtn, findsOneWidget);
      expect(tester.widget<OutlinedButton>(skipBtn).onPressed, isNull,
          reason: 'P3-3‴：今天已跳过 → 按钮禁用（同屏已有「已跳过至 M/d，点按恢复」）');

      await tester.tap(find.text('仅此一次改期'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
          find.text('今天已跳过，请先点按「已跳过至 '
              '${today.month}/${today.day}」恢复再改期'),
          findsOneWidget,
          reason: 'P3-3‴：今天已跳过时改期会为已跳过实例新建副本，并让撤销解掉早先的跳过；'
              'U-2（v3.3.2 审计）：提示改指同屏「已跳过至 M/d，点按恢复」按钮（旧提示'
              '「请先撤销跳过」指向屏幕上不存在的名字）');
      expect(find.byType(DatePickerDialog), findsNothing,
          reason: 'P3-3‴：被拦截后不得打开日期选择器');
      expect(p.byId('r')!.skipDates, contains(todayKey),
          reason: 'P3-3‴：拦截后原跳过状态保持不变');

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });
  });

  // ── P3-4‴ 非循环日已完成的重复任务 ──────────────────────────────
  group('P3-4‴ 非循环日已完成的重复任务', () {
    testWidgets('「仅此一次改期」被拦截，不打开日期选择、不清完成记录',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final otherWeekday = today.weekday == DateTime.sunday
          ? DateTime.monday
          : today.weekday + 1;
      final p = (await tester.runAsync(() async {
        final provider = await buildWith([
          mk('r',
              title: '每周例会',
              due: at(today, 9),
              repeat: RepeatType.weekly,
              weekdays: [otherWeekday],
              repeatMinute: 9 * 60),
        ]);
        await provider.markOccurrenceDone('r', today);
        return provider;
      }))!;
      expect(p.byId('r')!.isDoneOn(today), isTrue);
      expect(p.byId('r')!.occursOnIgnoringSkip(today), isFalse);

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.text('今天不是循环日'), findsNothing,
          reason: 'P3-4‴：今天已完成 → 文案应为「今天已完成」而非「今天不是循环日」');
      final skipBtn = find.widgetWithText(OutlinedButton, '今天已完成');
      expect(skipBtn, findsOneWidget);
      expect(tester.widget<OutlinedButton>(skipBtn).onPressed, isNull);

      await tester.tap(find.text('仅此一次改期'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('今天已完成，请先取消完成再改期'), findsOneWidget,
          reason: 'P3-4‴：旧判据 doneToday 带 isRepeatingToday 前置，'
              '非循环日已完成漏网 → 直接进日期选择并清掉当天完成记录');
      expect(find.byType(DatePickerDialog), findsNothing);
      expect(p.byId('r')!.isDoneOn(today), isTrue);
      expect(p.byId('r')!.skipDates, isEmpty);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });
  });

  // ── P3-1″ 残留：跳过撤销凭据生命周期 ────────────────────────────
  group('P3-1″ 残留：跳过撤销凭据生命周期', () {
    test('rescheduleOnceOccurrence 成功（副本路径）后作废原日凭据', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: [today.weekday],
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);
      expect(p.byId('r')!.isDoneOn(today), isTrue);

      final res = await p.rescheduleOnceOccurrence('r', tomorrow);
      expect(res.copy, isNotNull, reason: '目标日非循环日 → 应新建一次性副本');
      expect(res.copyFailed, isFalse);
      expect(p.byId('r')!.skipDates, contains(Task.ymdKey(today)));

      await p.unskipOccurrence('r', day: today);
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isFalse,
          reason: 'P3-1″：旧实现成功路径不作废凭据 → 之后撤销跳过把旧完成态复活，'
              '原日完成记录与已存在的副本被重复计入');
      expect(t.done, isFalse);
      expect(p.byId(res.copy!.id), isNotNull);
    });

    test('rescheduleOnceOccurrence 成功（coveredByLoop 路径）后作废原日凭据',
        () async {
      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);

      final res = await p.rescheduleOnceOccurrence('r', tomorrow);
      expect(res.coveredByLoop, isTrue);
      expect(res.copy, isNull);

      await p.unskipOccurrence('r', day: today);
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isFalse,
          reason: 'P3-1″：coveredByLoop 成功路径同样必须作废凭据');
      expect(t.done, isFalse);
    });

    test('删除落盘失败回滚：跳过撤销凭据保留，撤销跳过仍能还原完成态', () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.markOccurrenceDone('r', today);
      await p.skipOccurrence('r', day: today);
      expect(p.byId('r')!.isDoneOn(today), isFalse);
      expect(p.byId('r')!.skipDates, contains(todayKey));

      // 下一次写库失败 → _removeManyAs 回滚内存（任务插回）。
      LocalDatabase.failNextReplaceTasks = true;
      final r = await p.deleteTaskAs('r');
      expect(r.$1, 0, reason: '落盘失败应回滚并返回 batchId 0');
      expect(p.byId('r'), isNotNull, reason: '回滚后任务仍在活动列表');
      expect(p.byId('r')!.skipDates, contains(todayKey));

      await p.unskipOccurrence('r', day: today);
      final t = p.byId('r')!;
      expect(t.isDoneOn(today), isTrue,
          reason: 'P3-1″：旧实现在删除循环内（_persist 之前）就作废凭据，'
              '落盘失败回滚后凭据已丢，「撤销跳过」拿不回当天完成态');
      expect(t.done, isTrue);
    });
  });
}
