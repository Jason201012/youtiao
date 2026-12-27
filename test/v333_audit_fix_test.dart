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

/// v3.3.3 审计报告修复轮回归测试（2026-12-25）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.3）》的新发现与用例盲区：
/// - **P3-1** 导入写入「已完成」（覆盖 `_applyTaskUpdate` / 新建 `applySrcMeta`）
///   只写 `completedAt` 不写 `doneDates` → 重复任务午夜重置后完成从统计消失；
/// - **P3-2** 缩短暂停窗口不清旧窗口多出的 `skipDates` 键 + 显式 `pausedUntil`
///   过期后 `pausedUntilDate` 不回落推导 → 窗口外静默跳过且无恢复入口；
/// - **P3-3** U-3 只忽略 legacy 非循环日 skip 键不清数据 → 改规则后旧键复活为真跳过；
/// - **P3-4** U-2 的 no-op 早退跳过「今日已完成清同日残留 skip」→ 详情页同屏互斥文案；
/// - **U-1** 月格 `9+` 在 360dp 2.0× / 320dp 1.0× 退化裸「+」→ 收回重复间距预算 +
///   8px 紧凑档；6 组配置全矩阵真实字体断言；
/// - **U-2** 先前已手动跳过的日子被算作「暂停生效」（零新增跳过仍写 `pausedUntil`）；
/// - **U-3** 预览弹层监听回调 `latest == null` 直接 return → 任务被删后仍展示旧标题与菜单；
/// - **U-4** 补盲：详情页两条 U-2 文案、「已完成今天 + 暂停到明天起」、单条隐藏 `+1`
///   在真实字体下的数字语义、external-delete 用例。
///
/// 不落产品代码的项：
/// - **P1-1 存量更新桥接**：纯发布侧动作（releases-4 stub / 主仓 APK），本轮只写代码不做；
/// - **历史 U-2 月视图紧凑模式 / U-4 移交撤销条被新弹层遮住**：报告声明留作后续的功能项。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async => null);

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
    // 复用 shared_preferences 自带 mock（不 import platform_interface，
    // 避免新增 depend_on_referenced_packages info）。
    SharedPreferences.setMockInitialValues(<String, Object>{
      'notifications_enabled': false,
      'sound_enabled': false,
      'samples_seeded_v1': true,
    });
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
      final loader = FontLoader('AuditRealFontV333')
        ..addFont(Future<ByteData>.value(
            ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      return 'AuditRealFontV333';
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
  Key plusKey(DateTime d) =>
      ValueKey('cal-month-plus-${d.year}-${d.month}-${d.day}');
  Key dateKey(DateTime d) =>
      ValueKey('cal-month-date-${d.year}-${d.month}-${d.day}');

  // ── P3-1 导入完成态落 doneDates ─────────────────────────────────
  group('P3-1 导入写入已完成落 doneDates', () {
    test('覆盖导入写已完成：doneDates 含今天，模拟午夜重置后仍计入 completionDayCounts',
        () async {
      final now = DateTime.now();
      final today = dayOf(now);
      final todayKey = Task.ymdKey(today);
      final p = await buildWith([
        mk('r',
            title: '每日晨会',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);

      final res = await p.importDedup(
        [mk('r', title: '每日晨会', due: at(today, 9), repeat: RepeatType.daily)],
        [null],
        overwrite: true,
        statuses: const [TaskStatus.done],
        completedAts: [now],
      );
      expect(res.overwritten, 1);
      expect(res.saved, isTrue);

      final t = p.byId('r')!;
      expect(t.done, isTrue);
      expect(t.isDoneOn(today), isTrue);
      expect(t.doneDates, contains(todayKey),
          reason: 'P3-1：旧实现只补 completedAt 不写 doneDates，'
              'occurrence 完成历史真源缺这一天');
      expect(p.completionDayCounts[today], 1);

      // 按 _resetDailyIfNeeded 对重复任务 done → todo 的转换做模拟午夜重置。
      final resetShape =
          t.copyWith(status: TaskStatus.todo, completedAt: null);
      expect(resetShape.completedAt, isNull);
      final pAfter = await buildWith([resetShape]);
      expect(pAfter.byId('r')!.doneDates, contains(todayKey));
      expect(pAfter.completionDayCounts[today], 1,
          reason: 'P3-1：午夜重置清空 status/completedAt 后，'
              'doneDates 仍必须保住这次完成（周报/月报/热力图/streak/成就口径）');
    });

    test('新建导入写已完成（源未给完成时间）：补 completedAt + doneDates，重置后仍计 1',
        () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final p = await buildWith(const []);

      final res = await p.importDedup(
        [
          mk('new',
              title: '每日喝水',
              due: at(today, 8),
              repeat: RepeatType.daily,
              repeatMinute: 8 * 60)
        ],
        [null],
        statuses: const [TaskStatus.done],
      );
      expect(res.added, 1);

      final t = p.tasks.singleWhere((x) => x.title == '每日喝水');
      expect(t.status, TaskStatus.done);
      expect(t.completedAt, isNotNull,
          reason: '源只给状态=已完成、未给完成时间时同样补齐 completedAt');
      expect(t.isDoneOn(today), isTrue);
      expect(t.doneDates, contains(todayKey),
          reason: 'P3-1：新建导入分支 applySrcMeta 旧实现也不写 doneDates');
      expect(p.completionDayCounts[today], 1);

      final resetShape =
          t.copyWith(status: TaskStatus.todo, completedAt: null);
      final pAfter = await buildWith([resetShape]);
      expect(pAfter.completionDayCounts[today], 1);
    });

    test('覆盖导入写已完成：同日已跳过被清除且完成落 doneDates（不双态）', () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.skipOccurrence('r', day: today);
      expect(p.byId('r')!.skipDates, contains(todayKey));

      await p.importDedup(
        [mk('r', due: at(today, 9), repeat: RepeatType.daily)],
        [null],
        overwrite: true,
        statuses: const [TaskStatus.done],
        completedAts: [DateTime.now()],
      );

      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(todayKey)));
      expect(t.doneDates, contains(todayKey));
      expect(t.isDoneOn(today), isTrue);
      expect(t.repeatsOn(today), isTrue);
    });

    test('一次性任务导入写已完成：维持 completedAt 口径、不强写 doneDates', () async {
      final now = DateTime.now();
      final today = dayOf(now);
      final p = await buildWith([
        mk('once', title: '一次性事', due: at(today, 18)),
      ]);
      await p.importDedup(
        [mk('once', title: '一次性事', due: at(today, 18), status: TaskStatus.done)],
        [null],
        overwrite: true,
        statuses: const [TaskStatus.done],
        completedAts: [now],
      );
      final t = p.byId('once')!;
      expect(t.done, isTrue);
      expect(t.doneDates, isEmpty,
          reason: '报告建议：一次性任务维持 completedAt 即可');
      expect(p.completionDayCounts[today], 1);
    });
  });

  // ── P3-2 缩短暂停窗口 + pausedUntilDate 过期回落 ─────────────────
  group('P3-2 缩短暂停窗口与过期回落', () {
    test('暂停到 +5 再缩短到 +2：窗口外残留 skip 清除，repeatsOn(+3)==true（Probe A）',
        () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);

      final r1 = await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      expect(r1.until, isNotNull);
      expect(p.byId('r')!.skipDates, hasLength(6));
      expect(p.byId('r')!.repeatsOn(shiftDay(today, 3)), isFalse);

      final r2 = await p.pauseRepeatsUntil('r', shiftDay(today, 2));
      expect(r2.until, isNotNull,
          reason: '缩短窗口仍是有效的显式暂停调整，必须返回实际新终点供 UI 展示与撤销');
      expect(r2.saved, isTrue);

      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 2)));
      expect(t.skipDates, hasLength(3),
          reason: 'P3-2：旧实现只在 set 上做并集，旧窗口多出的 +3..+5 键残留');
      expect(t.skipDates, isNot(contains(Task.ymdKey(shiftDay(today, 3)))));
      expect(t.repeatsOn(shiftDay(today, 3)), isTrue);
      expect(t.repeatsOn(shiftDay(today, 5)), isTrue);
      expect(t.repeatsOn(shiftDay(today, 2)), isFalse,
          reason: '新窗口终点当天仍应被暂停跳过');
    });

    test('缩短窗口后再 endRepeat → 重开重复：repeatsOn(+3)==true 不复活旧暂停', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.pauseRepeatsUntil('r', shiftDay(today, 2));

      await p.endRepeat('r');
      final ended = p.byId('r')!;
      expect(ended.skipDates, isEmpty,
          reason: 'P3-2：旧实现缩窗残留 +3..+5 超出 endRepeat 的 pausedUntilDate 窗口而清不掉');
      expect(ended.pausedUntil, isNull);

      await p.updateTask(ended.copyWith(repeatUntil: null));
      expect(p.byId('r')!.repeatsOn(shiftDay(today, 3)), isTrue);
    });

    test('缩短清理只清旧窗口范围：窗口外手动跳过保留，被清键的撤销凭据作废', () async {
      final today = dayOf(DateTime.now());
      final d3 = shiftDay(today, 3);
      final d10 = shiftDay(today, 10);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      // 在 +3 预置「完成 → 跳过」以留下 _skippedCompletionUndo 凭据。
      await p.markOccurrenceDone('r', d3);
      await p.skipOccurrence('r', day: d3);
      await p.skipOccurrence('r', day: d10); // 旧窗口（+5）之外的手动跳过

      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      // +10 在旧显式窗口之外：缩短到 +2 不应误伤它。
      await p.pauseRepeatsUntil('r', shiftDay(today, 2));

      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(Task.ymdKey(d3))));
      expect(t.skipDates, contains(Task.ymdKey(d10)),
          reason: '窗口外孤立手动跳过不属于旧暂停窗口，保持 resumeRepeats 同口径隔离');

      // 撤销 +3 的跳过：+3 的跳过键已被缩短清理直接移除，旧完成态凭据也已作废，
      // 不应凭空复活已清掉的完成记录。
      final ok = await p.unskipOccurrence('r', day: d3);
      expect(ok, isTrue);
      expect(p.byId('r')!.isDoneOn(d3), isFalse,
          reason: '被清跳过键的 _skippedCompletionUndo 必须一并作废');
    });

    test('显式 pausedUntil 已过期但 skipDates 仍有未来循环日：回落推导并给出可恢复入口',
        () async {
      final today = dayOf(DateTime.now());
      final yesterday = shiftDay(today, -1);
      final d3 = shiftDay(today, 3);
      final d5 = shiftDay(today, 5);
      // 模拟存量 Probe A 窗口期已过后的终态：显式窗口过期、残留 skip 仍在。
      final legacy = mk(
        'r',
        due: at(today, 9),
        repeat: RepeatType.daily,
        repeatMinute: 9 * 60,
        pausedUntil: Task.ymdKey(yesterday),
        skipDates: [Task.ymdKey(d3), Task.ymdKey(d5)],
      );
      expect(legacy.pausedToday, isTrue,
          reason: 'P3-2 读取侧：旧 pausedUntilDate 显式分支过期直接返回 null，'
              '残留循环日静默消失且详情页无恢复按钮');
      expect(legacy.pausedUntilDate, d5);
      expect(legacy.pauseDisplay, isNotNull);
      expect(legacy.pauseDisplay!.end, d5);
      expect(legacy.pauseDisplay!.derived, isTrue,
          reason: '过期后回落到 skipDates 推导，文案应为「已跳过至 M/d」');

      final p = await buildWith([legacy]);
      final ok = await p.resumeRepeats('r');
      expect(ok, isTrue);
      final t = p.byId('r')!;
      expect(t.skipDates, isEmpty);
      expect(t.pausedUntil, isNull);
      expect(t.pausedToday, isFalse);
      expect(t.repeatsOn(d3), isTrue);
      expect(t.repeatsOn(d5), isTrue);
    });

    test('存量「过期 pausedUntil + 残留未来 skip」直接重设暂停到 +2：残留一并清干净', () async {
      final today = dayOf(DateTime.now());
      final yesterday = shiftDay(today, -1);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            pausedUntil: Task.ymdKey(yesterday),
            skipDates: [
              for (var i = 0; i <= 5; i++)
                Task.ymdKey(shiftDay(today, i)),
            ]),
      ]);

      final r = await p.pauseRepeatsUntil('r', shiftDay(today, 2));
      expect(r.until, shiftDay(today, 2));
      expect(r.saved, isTrue);
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 2)));
      expect(t.skipDates, hasLength(3),
          reason: '复核加固：旧 pausedUntil 虽已过期，重设暂停到 +2 时其残留 +3..+5 也必须清掉');
      expect(t.repeatsOn(shiftDay(today, 3)), isTrue);
      expect(t.repeatsOn(shiftDay(today, 5)), isTrue);
    });

    test('显式窗口过期且未来无残留跳过循环日：仍自然失效（历史跳过键保留）', () {
      final today = dayOf(DateTime.now());
      final yesterday = shiftDay(today, -1);
      final t = mk(
        'r',
        repeat: RepeatType.daily,
        pausedUntil: Task.ymdKey(yesterday),
        skipDates: [Task.ymdKey(yesterday)],
      );
      expect(t.pausedUntilDate, isNull);
      expect(t.pausedToday, isFalse);
      expect(t.pauseDisplay, isNull);
      expect(t.skipDates, contains(Task.ymdKey(yesterday)));
    });
  });

  // ── P3-4 no-op 早退不丢今日残留清理 ─────────────────────────────
  group('P3-4 今日残留 skip 清理', () {
    test('legacy「今天已完成 + 同日 skip」暂停到今天：清残留并真正落盘（Probe C）',
        () async {
      final now = DateTime.now();
      final today = dayOf(now);
      final todayKey = Task.ymdKey(today);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            status: TaskStatus.done,
            completedAt: now,
            doneDates: [todayKey],
            skipDates: [todayKey]),
      ]);

      final r = await p.pauseRepeatsUntil('r', today);
      expect(r.until, isNull, reason: '今天已完成、窗口内零循环日被跳过 → 不报告已暂停终点');
      expect(r.saved, isTrue, reason: '清理动作发生落盘且落盘成功');
      expect(r.alreadySkipped, isFalse);
      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(todayKey)),
          reason: 'P3-4：旧 U-2 早退在清理之前直接 return，今日残留 skip 清不掉');
      expect(t.isDoneOn(today), isTrue);
      expect(t.pausedUntil, isNull);
      expect(t.pausedToday, isFalse);

      // 重新从数据库 load，确认清理不是只改了内存。
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('r')!.skipDates, isNot(contains(todayKey)),
          reason: 'P3-4 建议：若发生了清理则走落盘');
    });

    testWidgets('清理后详情页同屏不再出现「今天已完成」+「点按恢复」互斥文案（Probe C2）',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final now = DateTime.now();
      final today = dayOf(now);
      final todayKey = Task.ymdKey(today);
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                due: at(today, 9),
                repeat: RepeatType.daily,
                repeatMinute: 9 * 60,
                status: TaskStatus.done,
                completedAt: now,
                doneDates: [todayKey],
                skipDates: [todayKey]),
          ])))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();
      expect(find.text('今天已完成'), findsOneWidget);
      expect(find.textContaining('点按恢复'), findsOneWidget,
          reason: '前置确认：未清理前 Probe C2 确实同屏存在互斥的「点按恢复」入口');

      await tester.runAsync(() => p.pauseRepeatsUntil('r', today));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('今天已完成'), findsOneWidget);
      expect(find.textContaining('点按恢复'), findsNothing,
          reason: 'P3-4：暂停清理后「已跳过至…点按恢复」入口必须消失，不再自相矛盾');
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── U-2 已跳过日不算新增暂停 + 详情页文案补盲 ───────────────────
  group('U-2 新增跳过判定与详情页文案', () {
    test('手动跳过今天后再「暂停直到今天」：不写显式 pausedUntil，alreadySkipped=true（Probe B）',
        () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.skipOccurrence('r', day: today);
      final before = p.byId('r')!.pauseDisplay;
      expect(before, isNotNull);
      expect(before!.derived, isTrue);

      final r = await p.pauseRepeatsUntil('r', today);
      expect(r.until, isNull);
      expect(r.saved, isTrue);
      expect(r.alreadySkipped, isTrue,
          reason: 'U-2：窗口内唯一一天早已手动跳过、零新增跳过，应如实回报已处于跳过状态');

      final t = p.byId('r')!;
      expect(t.pausedUntil, isNull,
          reason: '旧 U-2 把已手动跳过的今天写成显式 pausedUntil，按钮从「已跳过至」翻成「已暂停至」');
      expect(t.skipDates, [Task.ymdKey(today)]);
      expect(t.pauseDisplay, before,
          reason: '暂停展示状态保持不变（仍是推导的「已跳过至」）');
    });

    test('手动跳过今明两天后再暂停到 +2：有新增跳过日 → 正常生效写 pausedUntil', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60),
      ]);
      await p.skipOccurrence('r', day: today);
      await p.skipOccurrence('r', day: shiftDay(today, 1));

      final r = await p.pauseRepeatsUntil('r', shiftDay(today, 2));
      expect(r.until, shiftDay(today, 2));
      expect(r.alreadySkipped, isFalse);
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 2)));
      expect(t.skipDates, hasLength(3));
    });

    test('已完成今天 + 暂停到明天起：今天不写 skip、明天起暂停、返回 until=明天（U-4 补盲）',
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

      final r = await p.pauseRepeatsUntil('r', tomorrow);
      expect(r.until, tomorrow);
      expect(r.saved, isTrue);
      final t = p.byId('r')!;
      expect(t.skipDates, [Task.ymdKey(tomorrow)]);
      expect(t.isDoneOn(today), isTrue);
      expect(t.repeatsOn(tomorrow), isFalse);
    });

    testWidgets('widget：手动跳过今天后「暂停直到…」选今天 → 提示「所选范围已处于跳过状态」',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() async {
        final prov = await buildWith([
          mk('r',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60),
        ]);
        await prov.skipOccurrence('r', day: today);
        return prov;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);

      final dayCell = find.descendant(
          of: find.byType(DatePickerDialog), matching: find.text('${today.day}'));
      expect(dayCell, findsWidgets);
      await tester.tap(dayCell.first);
      await tester.pump();
      // Material 3 日期选择器点选日期后需再点「确定」按钮才返回所选日期。
      await tester.tap(find
          .descendant(
              of: find.byType(DatePickerDialog), matching: find.byType(TextButton))
          .last);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('所选范围已处于跳过状态'), findsOneWidget);
      expect(find.textContaining('已暂停「'), findsNothing,
          reason: 'U-2：零新增跳过不得弹「已暂停」撤销横幅');
      expect(p.byId('r')!.pausedUntil, isNull);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));

    testWidgets('widget：已完成今天「暂停直到…」选今天 → 提示「今天已完成，无需暂停」',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() async {
        final prov = await buildWith([
          mk('r',
              due: at(today, 9),
              repeat: RepeatType.daily,
              repeatMinute: 9 * 60),
        ]);
        await prov.markOccurrenceDone('r', today);
        return prov;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();
      final dayCell = find.descendant(
          of: find.byType(DatePickerDialog), matching: find.text('${today.day}'));
      await tester.tap(dayCell.first);
      await tester.pump();
      await tester.tap(find
          .descendant(
              of: find.byType(DatePickerDialog), matching: find.byType(TextButton))
          .last);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('今天已完成，无需暂停'), findsOneWidget);
      expect(find.text('所选范围已处于跳过状态'), findsNothing);
      expect(p.byId('r')!.skipDates, isEmpty);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));

    testWidgets('widget：窗口不含循环日「暂停直到…」选明天 → 提示「所选范围内没有需要暂停的循环日」',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1500);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      // 选一个既不是今天、也不是明天 weekday 的星期几 → [today, tomorrow] 内零循环日。
      final weekday = [1, 2, 3, 4, 5, 6, 7]
          .firstWhere((w) => w != today.weekday && w != tomorrow.weekday);
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                due: at(today, 9),
                repeat: RepeatType.weekly,
                weekdays: [weekday],
                repeatMinute: 9 * 60),
          ])))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();
      final dayCell = find.descendant(
          of: find.byType(DatePickerDialog),
          matching: find.text('${tomorrow.day}'));
      await tester.tap(dayCell.first);
      await tester.pump();
      await tester.tap(find
          .descendant(
              of: find.byType(DatePickerDialog), matching: find.byType(TextButton))
          .last);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('所选范围内没有需要暂停的循环日'), findsOneWidget);
      expect(find.text('今天已完成，无需暂停'), findsNothing);
      expect(p.byId('r')!.pausedUntil, isNull);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── P3-3 legacy 非循环日 skip 数据层清理 ────────────────────────
  group('P3-3 legacy 非循环日 skip 键治理', () {
    test('非循环日 legacy skip → updateTask 改为每天：skipDates 不含今天、repeatsOn(今天)==true（Probe D）',
        () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final yesterday = shiftDay(today, -1);
      final otherWeekday = today.weekday == DateTime.monday
          ? DateTime.tuesday
          : DateTime.monday;
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: [otherWeekday],
            repeatMinute: 9 * 60,
            skipDates: [todayKey, Task.ymdKey(yesterday)]),
      ]);
      expect(p.byId('r')!.occursOnIgnoringSkip(today), isFalse);
      expect(p.byId('r')!.repeatsOn(today), isFalse);

      await p.updateTask(p.byId('r')!.copyWith(
          repeat: RepeatType.daily, repeatWeekdays: const <int>[]));

      final t = p.byId('r')!;
      expect(t.occursOnIgnoringSkip(today), isTrue);
      expect(t.skipDates, isNot(contains(todayKey)),
          reason: 'P3-3：旧实现只忽略不清理，规则改成每天后旧键立刻复活为真跳过');
      expect(t.repeatsOn(today), isTrue,
          reason: '改规则覆盖今天后，任务今天必须正常出现（不再静默消失）');
      expect(t.skipDates, contains(Task.ymdKey(yesterday)),
          reason: '过去的历史跳过记录不受规则变更影响');
      expect(t.pausedToday, isFalse);
    });

    test('把今天星期加进 repeatWeekdays：今天原是非循环日脏键，清掉后今天正常出现', () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final otherWd =
          today.weekday == DateTime.wednesday ? DateTime.friday : DateTime.wednesday;
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: [otherWd],
            skipDates: [todayKey]),
      ]);
      expect(p.byId('r')!.repeatsOn(today), isFalse);

      await p.updateTask(p.byId('r')!
          .copyWith(repeatWeekdays: <int>[otherWd, today.weekday]));

      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(todayKey)));
      expect(t.repeatsOn(today), isTrue);
    });

    test('缩短 repeatUntil 后旧循环结束日之外的日子因 repeatUntil 不再循环', () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final otherWd =
          today.weekday == DateTime.wednesday ? DateTime.friday : DateTime.wednesday;
      // 找今天之后第一个真正的循环日 c1（落在 1..7 天内），cFar = c1 + 7 也是循环日。
      DateTime c1 = shiftDay(today, 1);
      while (c1.weekday != otherWd) {
        c1 = shiftDay(c1, 1);
      }
      final cFar = shiftDay(c1, 7);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.weekly,
            weekdays: [otherWd],
            skipDates: [todayKey, Task.ymdKey(c1), Task.ymdKey(cFar)]),
      ]);

      await p.updateTask(p.byId('r')!.copyWith(repeatUntil: Task.ymdKey(c1)));
      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(todayKey)),
          reason: '今天（非循环日）的脏键在规则变更时被清理');
      expect(t.repeatsOn(cFar), isFalse,
          reason: 'repeatUntil=c1 时 cFar=c1+7 受结束日约束不再循环');
      expect(t.occursOnIgnoringSkip(c1), isTrue,
          reason: 'c1 是 repeatUntil 含当日的最后一个循环日');
    });

    test('常规编辑（不改重复规则）不动 skipDates（含今天与未来键）', () async {
      final today = dayOf(DateTime.now());
      final tomorrow = shiftDay(today, 1);
      final p = await buildWith([
        mk('r',
            due: at(today, 9),
            repeat: RepeatType.daily,
            skipDates: [Task.ymdKey(tomorrow)]),
      ]);
      await p.updateTask(p.byId('r')!.copyWith(title: '新标题'));
      expect(p.byId('r')!.skipDates, [Task.ymdKey(tomorrow)]);
    });

    test('新建导入规范化清理非循环未来 skip；备份恢复（restoreFromJson）保持保真不篡改',
        () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final otherWd = today.weekday == DateTime.monday
          ? DateTime.tuesday
          : DateTime.monday;
      final p = await buildWith(const []);

      await p.importDedup(
        [
          mk('w',
              title: '每周一事',
              repeat: RepeatType.weekly,
              weekdays: [otherWd],
              skipDates: [todayKey])
        ],
        [null],
      );
      final imported =
          p.tasks.singleWhere((x) => x.title == '每周一事');
      expect(imported.skipDates, isNot(contains(todayKey)),
          reason: '导入规范化：非循环日 EXDATE / 脏键不应原样落库');

      // restoreFromJson 保持备份逐字段保真（恢复后详情页仍有 U-3 忽略守卫）。
      final pRestore = await buildWith([
        mk('w2',
            title: '恢复的事',
            repeat: RepeatType.weekly,
            weekdays: [otherWd],
            skipDates: [todayKey])
      ]);
      expect(pRestore.byId('w2')!.skipDates, contains(todayKey),
          reason: '备份恢复不做静默删改，保真优先');
    });

    test('load() 启动自愈清理存量 DB 非循环未来 skip 并写回数据库', () async {
      final today = dayOf(DateTime.now());
      final todayKey = Task.ymdKey(today);
      final yesterday = shiftDay(today, -1);
      final otherWd = today.weekday == DateTime.monday
          ? DateTime.tuesday
          : DateTime.monday;
      final dirty = mk('legacy',
          title: '存量脏键',
          repeat: RepeatType.weekly,
          weekdays: [otherWd],
          skipDates: [todayKey, Task.ymdKey(yesterday)]);

      await LocalDatabase.instance.replaceTasks([dirty], const <Task>[]);
      final p = TaskProvider();
      await p.load();

      expect(p.byId('legacy')!.skipDates, isNot(contains(todayKey)),
          reason: 'load() 自愈：存量库今天及未来的非循环 skip 键在启动时清掉');
      expect(p.byId('legacy')!.skipDates, contains(Task.ymdKey(yesterday)),
          reason: '过去的历史跳过记录保留');

      // 再次冷启动 load，确认自愈结果已 _persistTasksOnly 落库（不是只在内存）。
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('legacy')!.skipDates, isNot(contains(todayKey)));
    });
  });

  // ── U-3 弹层打开期间任务被删除 ──────────────────────────────────
  group('U-3 预览弹层任务删除联动', () {
    testWidgets('弹层打开后外部删除任务 → 切缺失占位（无旧标题与菜单）并可点「关闭」退出（Probe G）',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '待删的晨会',
                due: at(today, 9),
                repeat: RepeatType.daily,
                repeatMinute: 9 * 60),
          ])))!;

      await tester.pumpWidget(sheetHost(p, p.byId('r')!));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();

      expect(find.text('未来循环日预览'), findsOneWidget);
      expect(find.textContaining('待删的晨会'), findsOneWidget);
      expect(find.byType(PopupMenuButton<String>), findsWidgets);

      await tester.runAsync(() => p.deleteTasks(['r']));
      expect(p.byId('r'), isNull);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('任务已删除'), findsOneWidget);
      expect(find.text('未来循环日预览'), findsNothing);
      expect(find.textContaining('待删的晨会'), findsNothing,
          reason: 'U-3：旧实现 latest==null 直接 return，弹层继续显示已删任务标题');
      expect(find.byType(PopupMenuButton<String>), findsNothing,
          reason: 'U-3：任务已不存在，可点菜单不得继续挂在弹层上');

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('任务已删除'), findsNothing);
      expect(find.text('打开预览'), findsOneWidget,
          reason: '点「关闭」后弹层应正常 pop 回宿主页面');
    }, timeout: const Timeout(Duration(seconds: 60)));

    testWidgets('弹层打开后外部标记完成 → 弹层保持打开且实时刷新完成态（不误关正常更新）',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('r',
                title: '保留的晨会',
                due: at(today, 9),
                repeat: RepeatType.daily),
          ])))!;

      await tester.pumpWidget(sheetHost(p, p.byId('r')!));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();

      await tester.runAsync(() => p.markOccurrenceDone('r', today));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('未来循环日预览'), findsOneWidget);
      expect(find.textContaining('保留的晨会'), findsOneWidget);
      expect(find.text('已完成'), findsWidgets);
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── U-1 / U-4 月格 +N 全矩阵与 +1 数字语义 ──────────────────────
  group('U-1 月格 +N 六组配置全矩阵', () {
    testWidgets('真实字体 6 组配置：数量语义覆盖与「+」满高、日期自然宽全部达标',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());

      // U-3（v3.3.6 审计）：把「准入门槛」与「设计建议门槛」分开命名，避免旧版直接把
      // 10.5 改成 9.0 而不留痕：
      // - 设计建议可读高度 = 11.5dp（v3.3.5 报告建议值；v3.3.4 原矩阵为 10.5dp）；
      // - 本版 320dp 1.0× 采用 8px「9+」FittedBox 微缩的「9.0dp 兜底准入档」保住数量语义，
      //   实测 ~9.4dp（高于准入线仅 ~0.4dp，已知低于设计建议 11.5dp）。下方除断言
      //   ≥ 准入下限外，另加「已知低于 11.5」棘轮留痕断言（一旦后续腾出预算达标即提醒
      //   收紧回 11.5）。
      const double kDesignRecommendMinHeight = 11.5;
      const double kFallbackAdmitMinHeight = 9.0;

      // (宽, 外部 textScaler, 期望文案, 准入最低高度, 期望 fontSize)
      // U-1（v3.3.5 审计）改口径说明：维持「外侧独立 SizedBox(2) + 预算预留」（有 +N 时
      // rowGaps=4），保证任何挤压下日期↔农历、农历↔「+N」两处间距恒为 2.0dp；同时允许
      // 8px 紧凑「9+」经 FittedBox 等比微缩（估算微缩后高 ≥ 9.0dp 即采用），修复 v3.3.5
      // 把 360 2.0× / 320 1.0× 两档挤回裸「+」的回退（报告 U-1）：
      //   · 360 1.0×：9px「9+」（实测高 ~13）；411 1.0×：完整「+10」；
      //   · 360 2.0×：8px「9+」微缩进 ~11.2dp 预算，实测高 ~13.6（≥12）；
      //   · 411 2.0×：完整 +10 超预算 → 9px「9+」（实测高 ≥12）；
      //   · 320 1.0×：8px「9+」微缩进 ~8.2dp 预算，实测高 ~9.4（≥ 兜底准入 9.0，< 设计建议 11.5）；
      //   · 320 2.0×：剩余 ~5.5dp 强塞「9+」高仅 ~6.4（<9），维持「+」（实测高 ~12.5）。
      // 日期自然宽（1.0× ≥13.5 / 2.0× ≥13.5）与无溢出保证均不变。
      final cases = <(double, double, String, double, double)>[
        (360, 1.0, '9+', 12.0, 9),
        (360, 2.0, '9+', 12.0, 8), // U-1（v3.3.5）：8px「9+」微缩后实测高 ~13.6 ≥ 12
        (411, 1.0, '+10', 12.0, 9),
        (411, 2.0, '9+', 12.0, 9), // 完整 +10 超预算 → 9px「9+」（仍保数量语义）
        (320, 1.0, '9+', kFallbackAdmitMinHeight, 8), // U-3（v3.3.6）：9.0 为兜底准入下限，非设计建议 11.5
        (320, 2.0, '+', 12.0, 9), // 「+」在剩余预算内微缩（实测高 ~12.5 ≥ 12）
      ];

      for (final c in cases) {
        final w = c.$1;
        final s = c.$2;
        tester.view.physicalSize = Size(w, 900);
        final p = (await tester.runAsync(() => buildWith([
              for (var i = 0; i < 12; i++)
                mk('t$i', title: '任务$i', due: at(today, 9 + i % 3)),
            ])))!;

        await tester.pumpWidget(calendarApp(p,
            fontFamily: family, scaler: TextScaler.linear(s)));
        await tester.pumpAndSettle();

        final label = '${w}dp/$s';
        expect(tester.takeException(), isNull,
            reason: '配置 $label 不得有任何渲染溢出异常');

        final plusTextFinder = find.descendant(
            of: find.byKey(plusKey(today)), matching: find.byType(Text));
        expect(plusTextFinder, findsOneWidget,
            reason: '配置 $label 日期行右侧必须有「+N」指示');
        final plusWidget = tester.widget<Text>(plusTextFinder);
        expect(plusWidget.data, c.$3,
            reason: 'U-1 配置 $label 期望显示 ${c.$3}（实际 ${plusWidget.data}）');

        final plusBox = tester.getSize(find.byKey(plusKey(today)));
        expect(plusBox.height, greaterThanOrEqualTo(c.$4),
            reason: 'U-1 配置 $label 的「+N」指示不得被 FittedBox 压扁'
                '（实测高 ${plusBox.height}，准入阈值 ${c.$4}）');
        if (w == 320 && s == 1.0) {
          // U-3（v3.3.6 审计）已知债务棘轮留痕：本档为 9.0dp 兜底准入档，实测 ~9.4dp
          // 已知低于设计建议 11.5dp。断言「当前确实低于设计建议」：一旦后续布局优化
          // 使高度达到 11.5dp，本条立即失败，提醒同步把 calendar_screen.dart 的准入
          // 阈值提回 11.5 并收紧全部门槛断言。
          expect(plusBox.height, lessThan(kDesignRecommendMinHeight),
              reason: 'U-3 留痕：320dp 1.0× 实测 ${plusBox.height} 已知低于设计建议 '
                  '${kDesignRecommendMinHeight}dp（当前准入下限 ${kFallbackAdmitMinHeight}dp）。'
                  '若此断言失败说明可读高度已改善，请将实现阈值提回 11.5dp 并移除此留痕断言');
        }
        expect(plusWidget.style?.fontSize, c.$5,
            reason: 'U-1 配置 $label 字号档位核对');

        final dateBox = tester.getSize(find.byKey(dateKey(today)));
        expect(dateBox.width, greaterThanOrEqualTo(13.5),
            reason: 'U-1 配置 $label 日期数字必须保持自然宽，不被「+N」挤压');

        // U-2（v3.3.4 审计）补盲区断言：农历右缘与「+N」左缘之间必须保有精确 2dp 视觉间距，
        // 不得 0dp 贴死（v3.3.3 删左 Padding 后实测 4 组配置 gap == 0.0）。外侧 Container
        // 边界与内层 Text 边界同时核对，防止仅靠 FittedBox 缩放对齐伪造间距。
        final lunarFinder = find.byKey(ValueKey(
            'cal-month-lunar-${today.year}-${today.month}-${today.day}'));
        expect(lunarFinder, findsOneWidget, reason: '配置 $label 农历文案必须渲染');
        final lunarRect = tester.getRect(lunarFinder);
        final plusOuterRect = tester.getRect(find.byKey(plusKey(today)));
        final plusRect = tester.getRect(plusTextFinder);
        expect(plusOuterRect.left - lunarRect.right, closeTo(2.0, 0.01),
            reason: 'U-2 配置 $label 「+N」容器与农历之间须保持 2dp（实测 '
                '${plusOuterRect.left - lunarRect.right}）');
        expect(plusRect.left - lunarRect.right, closeTo(2.0, 0.01),
            reason: 'U-2 配置 $label 农历与「+N」文字之间须保持 2dp 间距（实测 '
                '${plusRect.left - lunarRect.right}，lunar=$lunarRect plus=$plusRect）');

        // 卸载当前树，避免跨配置残留元素 / Provider 干扰下一次 pump。
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    }, timeout: const Timeout(Duration(seconds: 90)));

    testWidgets('真实字体 360dp 1.0×：3 条任务隐藏 1 条 → 显示完整「+1」（补回数字语义断言）',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.physicalSize = const Size(360, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final p = (await tester.runAsync(() => buildWith([
            mk('a', title: '甲', due: at(today, 9)),
            mk('b', title: '乙', due: at(today, 10)),
            mk('c', title: '丙', due: at(today, 11)),
          ])))!;

      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(1.0)));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
          find.descendant(
              of: find.byKey(cellKey(today)), matching: find.text('+1')),
          findsOneWidget,
          reason: 'U-4：v329 在 Ahem 字体下放宽为「+ 或 +N」，真实字体下 +1 完整放得下、'
              '必须保住单条隐藏任务的数字语义');
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
