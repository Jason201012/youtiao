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

/// v3.3.5 审计报告修复轮回归测试（只写代码轮，不 bump / 不 commit / 不发版）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.5）》本轮 6 项新发现：
/// - **P3-1** `load()` 窗口外连续残留截断改为持久化一次性迁移（先落库成功再置位）；
///   运行期「延长吸收」与缩短分支的越界尾残留清理同样只在迁移完成前启用，
///   迁移后不再误删窗口后紧邻的手动跳过（Probe A1/A2/A3/B1）；
/// - **P3-2** 存量残留态（`pausedUntil=+2 / skip=+0..+5`）再缩短到 +1 时，除清
///   `(untilD, oldWindowEnd]` 外一并截断旧终点后的连续残留段，不再留下「+2 空洞 +
///   +3..+5 残留」的断裂状态（Probe C1）；
/// - **U-2** 撤销跳过（及 `_clearSkipFor` 完成互斥）移除显式窗口内跳过后，同步把
///   `pausedUntil` 收缩到窗口内仍被跳过的最晚循环日，无则清空，消除「报已暂停至 X
///   但 X 当天实际出现」（Probe E1）；
/// - **P3-3** 规则变更重铺保留窗口内用户已显式撤销/完成的日期（`old` 规则循环日但
///   `old.skipDates` 不含者，以及 `next.isDoneOn` 完成日不再写 skip），且尾部撤销经
///   U-2 收缩 `pausedUntil` 后天然落在重铺区间外（Probe D1）；
/// - **P3-4** 规则变更重铺时把 `pausedUntil` 夹紧到有效窗口终点（不越 `repeatUntil`），
///   并清掉旧显式窗口在 `(pd.end, oldWindowEnd]` 段内的旧循环日键（Probe D3）；
/// - **U-1** 月格保留外侧 `SizedBox(2)`（农历↔「+N」恒 2dp）的前提下，允许 8px 紧凑
///   「9+」在估算微缩高度 ≥9.0dp 时经 `FittedBox` 微缩：360dp 2.0×（实测 ~13.6dp）与
///   320dp 1.0×（实测 ~9.4dp）恢复「9+」数量语义；320dp 2.0× 极窄预算仍保满高「+」，
///   并修正旧注释与行为不一致的问题。
///
/// 历史项（非本轮新发现、报告声明维持开放/发布侧）不在此重写：
/// - P1-1（v2.8.8）Gitee releases-4 → releases-5 升级桥：纯发布侧动作；
/// - U-2（v3.3.0）紧凑模式日历任务条截断 / U-4（v3.3.1）撤销条遮挡：历史开放项。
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

  const pathCh = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(pathCh, (call) async {
    return Directory.systemTemp.path;
  });

  const migrationKey = 'pause_window_residual_healed_v335';

  Future<void> resetPrefs({bool migrated = false}) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'notifications_enabled': false,
      'sound_enabled': false,
      'samples_seeded_v1': true,
      if (migrated) migrationKey: true,
    });
    final sp = await SharedPreferences.getInstance();
    assert((sp.getBool(migrationKey) ?? false) == migrated);
  }

  setUp(() async {
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
    await resetPrefs();
    await SharedPreferences.getInstance();
    NotificationService.instance.enabled = false;
    NotificationService.instance.clearOccurrenceMemo();
  });

  /// 构造任务 Provider。
  /// U-2（v3.3.6 审计）：新增 `loadFirst` 变体——`true` 时先执行真实 `p.load()`（完成
  /// 一次性迁移并把 `_windowResidualMigrated` 置为生产态 true），再 `restoreFromJson`
  /// 恢复备份，复刻 App「启动 load → 恢复备份」真实链路，而不是只测未 load 的新实例。
  Future<TaskProvider> buildWith(List<Task> tasks,
      {bool loadFirst = false}) async {
    final p = TaskProvider();
    if (loadFirst) {
      await p.load();
    }
    await p.restoreFromJson(
      jsonEncode({
        'version': 2,
        'tasks': tasks.map((t) => t.toJson()).toList(),
        'trash': <dynamic>[],
        'notifications_enabled': false,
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
    RepeatType repeat = RepeatType.none,
    List<int> weekdays = const [],
    int repeatInterval = 1,
    DateTime? repeatAnchor,
    String? repeatUntil,
    String? pausedUntil,
    List<String> skipDates = const [],
  }) =>
      Task(
        id: id,
        title: title ?? '任务$id',
        priority: Priority.medium,
        category: Category.work,
        dueDate: due,
        repeat: repeat,
        repeatWeekdays: weekdays,
        repeatMinute: repeat == RepeatType.none ? null : 9 * 60,
        repeatInterval: repeatInterval,
        repeatAnchor: repeatAnchor,
        repeatUntil: repeatUntil,
        skipDates: skipDates,
        pausedUntil: pausedUntil,
      );

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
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
      final loader = FontLoader('AuditRealFontV335')
        ..addFont(Future<ByteData>.value(
            ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      return 'AuditRealFontV335';
    }
    return null;
  }

  Widget calendarApp(TaskProvider p, {TextScaler? scaler, String? fontFamily}) {
    final theme = fontFamily == null
        ? lightTheme
        : lightTheme.copyWith(
            textTheme: lightTheme.textTheme.apply(fontFamily: fontFamily));
    return MediaQuery(
      data: MediaQueryData(textScaler: scaler ?? TextScaler.noScaling),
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

  Key dateKey(DateTime d) =>
      ValueKey('cal-month-date-${d.year}-${d.month}-${d.day}');
  Key plusKey(DateTime d) =>
      ValueKey('cal-month-plus-${d.year}-${d.month}-${d.day}');
  Key lunarKey(DateTime d) =>
      ValueKey('cal-month-lunar-${d.year}-${d.month}-${d.day}');

  // ── P3-1 冷启动一次性迁移与手动跳过保护 ─────────────────────────
  group('P3-1 一次性迁移与紧邻手动跳过保护', () {
    test('契约保护：pauseRepeatsUntil 同步改内存并同步 notify（不 await 调用也立即生效）', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([mk('r', repeat: RepeatType.daily)]);
      var notified = 0;
      void listener() => notified++;
      p.addListener(listener);
      try {
        // 故意不 await 立即同步读取（v292b 等既有调用方依赖该同步语义）。
        final future = p.pauseRepeatsUntil('r', shiftDay(today, 3));
        expect(p.byId('r')!.pausedUntil, Task.ymdKey(shiftDay(today, 3)),
            reason: '改内存前不得有 await prefs 等异步挂起点');
        expect(p.byId('r')!.repeatsOn(shiftDay(today, 1)), isFalse);
        expect(notified, 1, reason: 'notifyListeners 同步触发');
        final r = await future;
        expect(r.saved, isTrue);
        expect(r.until, shiftDay(today, 3));
      } finally {
        p.removeListener(listener);
      }
    });
    test('load() 一次性迁移清理存量残留、落库并置位标记；标记置位后不再按指纹删键', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('legacy',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
            Task.ymdKey(shiftDay(today, 10)), // 连续段之后的孤立跳过
          ]);
      await LocalDatabase.instance
          .replaceTasks([legacy], const <Task>[]);

      final p1 = TaskProvider();
      await p1.load();
      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(migrationKey), isTrue,
          reason: '首次 load 完成迁移并落库后必须写入一次性标记');
      expect(p1.byId('legacy')!.skipDates.toSet(), <String>{
        for (var n = 0; n <= 2; n++) Task.ymdKey(shiftDay(today, n)),
        Task.ymdKey(shiftDay(today, 10)),
      });
      expect(p1.byId('legacy')!.pausedUntil,
          Task.ymdKey(shiftDay(today, 2)));

      // DB 落库核对：不是只在内存删了。
      final dbTasks = await LocalDatabase.instance.loadTasks();
      expect(dbTasks.single.skipDates.toSet(), p1.byId('legacy')!.skipDates.toSet());

      // 标记已置位后，即使后续导入/恢复把同样的「窗口+紧邻连续跳过」形态写进 DB，
      // 再次冷启动 load() 也不得按指纹静默删除。
      final restored = mk('restored',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      await LocalDatabase.instance
          .replaceTasks([restored], const <Task>[]);
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('restored')!.skipDates.toSet(), restored.skipDates.toSet(),
          reason: 'P3-1：迁移标记置位后 load() 不再重跑残留截断');
    });

    test('PROBE-A1：迁移完成后暂停到 +2 手动跳过紧邻 +3 → 两次冷启动均保留（修前每次启动被删）',
        () async {
      final today = dayOf(DateTime.now());
      await LocalDatabase.instance.replaceTasks(const <Task>[], const <Task>[]);
      final boot = TaskProvider();
      await boot.load(); // 完成一次性迁移

      await LocalDatabase.instance.replaceTasks(
          [mk('r', repeat: RepeatType.daily)], const <Task>[]);
      final p = TaskProvider();
      await p.load();

      await p.pauseRepeatsUntil('r', shiftDay(today, 2));
      await p.skipOccurrence('r', day: shiftDay(today, 3));
      expect(p.byId('r')!.repeatsOn(shiftDay(today, 3)), isFalse,
          reason: '前置确认手动跳过已生效');

      for (var bootCount = 1; bootCount <= 2; bootCount++) {
        final reloaded = TaskProvider();
        await reloaded.load();
        final t = reloaded.byId('r')!;
        expect(t.repeatsOn(shiftDay(today, 3)), isFalse,
            reason: '第 $bootCount 次重启后用户手动跳过的 +3 不得被静默恢复');
        expect(t.skipDates, contains(Task.ymdKey(shiftDay(today, 3))));
        expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 2)));
        expect(t.pauseDisplay, (end: shiftDay(today, 2), derived: false));
      }
    });

    test('PROBE-A2 / PROBE-A3：每周一手动跳过下一周一、暂停到今天手动跳过明天，重启均保留', () async {
      final today = dayOf(DateTime.now());
      await LocalDatabase.instance.replaceTasks(const <Task>[], const <Task>[]);
      final boot = TaskProvider();
      await boot.load(); // 一次性迁移完成

      DateTime m1 = today;
      while (m1.weekday != DateTime.monday) {
        m1 = shiftDay(m1, 1);
      }
      final m2 = shiftDay(m1, 7);
      await LocalDatabase.instance.replaceTasks([
        mk('w', repeat: RepeatType.weekly, weekdays: const [DateTime.monday]),
        mk('d', repeat: RepeatType.daily),
      ], const <Task>[]);

      final p = TaskProvider();
      await p.load();
      await p.pauseRepeatsUntil('w', m1);
      await p.skipOccurrence('w', day: m2); // 窗口后紧邻的下一个周一

      await p.pauseRepeatsUntil('d', today); // 暂停到今天
      await p.skipOccurrence('d', day: shiftDay(today, 1)); // 手动跳过明天

      final p2 = TaskProvider();
      await p2.load();

      final w = p2.byId('w')!;
      expect(w.skipDates.toSet(), <String>{Task.ymdKey(m1), Task.ymdKey(m2)});
      expect(w.repeatsOn(m2), isFalse, reason: 'PROBE-A2：下一周一手动跳过不得丢');

      final d = p2.byId('d')!;
      expect(d.pausedUntil, Task.ymdKey(today));
      expect(d.skipDates.toSet(),
          <String>{Task.ymdKey(today), Task.ymdKey(shiftDay(today, 1))});
      expect(d.repeatsOn(shiftDay(today, 1)), isFalse,
          reason: 'PROBE-A3：暂停到今天后手动跳过明天，重启后明天仍应跳过');
    });

    test('迁移自愈落库失败不置位标记；下次启动重试成功落库后才置位', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('legacy',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      await LocalDatabase.instance
          .replaceTasks([legacy], const <Task>[]);

      LocalDatabase.failNextReplaceTasks = true;
      final p1 = TaskProvider();
      await p1.load();
      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(migrationKey), isNot(true),
          reason: 'P3-1：_persistTasksOnly 失败时不得提前写迁移完成标记（否则残留永久漏修）');
      final dbAfterFail = await LocalDatabase.instance.loadTasks();
      expect(dbAfterFail.single.skipDates, hasLength(6),
          reason: '前置确认注入的写库失败确实让 DB 保留了原残留');

      final p2 = TaskProvider();
      await p2.load();
      expect(sp.getBool(migrationKey), isTrue,
          reason: '重试落库成功后应正常置位一次性迁移标记');
      final dbAfterRetry = await LocalDatabase.instance.loadTasks();
      expect(dbAfterRetry.single.skipDates.toSet(), <String>{
        for (var n = 0; n <= 2; n++) Task.ymdKey(shiftDay(today, n)),
      });
    });

    test('PROBE-B1：迁移完成后延长窗口不再吞掉窗口后紧邻手动跳过；迁移前存量吸收仍有效', () async {
      final today = dayOf(DateTime.now());
      await LocalDatabase.instance.replaceTasks(const <Task>[], const <Task>[]);
      final boot = TaskProvider();
      await boot.load(); // 迁移完成

      await LocalDatabase.instance.replaceTasks(
          [mk('m', repeat: RepeatType.daily)], const <Task>[]);
      final p = TaskProvider();
      await p.load();

      await p.pauseRepeatsUntil('m', shiftDay(today, 2));
      // 用户手动跳过窗口后紧邻的 +3、+4。
      await p.skipOccurrence('m', day: shiftDay(today, 3));
      await p.skipOccurrence('m', day: shiftDay(today, 4));
      expect(p.byId('m')!.skipDates, hasLength(5));

      // 把暂停窗口从 +2 延长到 +3：+3 本来就被手动跳过 → 延长段零新增，旧吸收分支
      // 会据此把 untilD(+3) 之后的 +4 误判成残留删掉（PROBE-B1）。
      await p.pauseRepeatsUntil('m', shiftDay(today, 3));
      final t = p.byId('m')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 3)));
      expect(t.skipDates, contains(Task.ymdKey(shiftDay(today, 4))),
          reason: 'P3-1：延长吸收迁移后必须关闭，+4 手动跳过不得被连带删除');
      expect(t.repeatsOn(shiftDay(today, 4)), isFalse);

      // 冷启动再次 load 也仍保留 +4。
      final reloaded = TaskProvider();
      await reloaded.load();
      expect(reloaded.byId('m')!.repeatsOn(shiftDay(today, 4)), isFalse);
    });

    test('迁移未完成时（同会话恢复/导入的存量态）延长吸收兜底仍有效', () async {
      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(migrationKey), isNull,
          reason: '前置：本用例未经 load()，一次性迁移标记尚未置位');

      final today = dayOf(DateTime.now());
      final legacy = mk('legacy',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      final pre = await buildWith([legacy]);
      await pre.pauseRepeatsUntil('legacy', shiftDay(today, 3));
      expect(pre.byId('legacy')!.repeatsOn(shiftDay(today, 4)), isTrue,
          reason: '迁移完成前的存量吸收兜底保留，不误伤同会话未迁移存量态');
      expect(pre.byId('legacy')!.repeatsOn(shiftDay(today, 5)), isTrue);
    });
  });

  // ── P3-2 存量残留态缩短窗口 ────────────────────────────────────
  group('P3-2 存量残留态缩短窗口收口', () {
    test('PROBE-C1：缩短 pausedUntil=+2 / skip=+0..+5 到 +1 的迁移前后分口径行为（含 loadFirst 真实链路）',
        () async {
      final today = dayOf(DateTime.now());
      // U-2（v3.3.6 审计）：旧版只测 `buildWith`（未 load() 的新 provider），而 App 生产
      // 恒为「先 load() 置迁移标记 → 再恢复旧备份」。此处同时跑未 load 与 loadFirst
      // 两条链路。
      // P2-1（v3.3.7 审计）口径修正：v3.3.6/v3.3.7 曾要求两条链路都在缩短时连带删掉
      // `oldWindowEnd` 之后的 +3..+5；v3.3.7 报告实证「窗口后连续跳过」与合法手动跳过
      // 完全同形，自动删除会把健康备份里的手动跳过静默删掉（PROBE-1）。现改回与报告
      // 认可的无回归基线 v3.3.6（V336-CMP-1）一致：迁移已完成（loadFirst=true）后
      // 只清「旧显式窗口内、新窗口外」(untilD, oldWindowEnd] 的键，窗口外键一律保留，
      // 恢复结果给出提示；仅迁移尚未执行（_windowResidualMigrated=false）的导入兜底
      // 分支保留迁移前连续残留截断。
      for (final loadFirst in <bool>[false, true]) {
        LocalDatabase.resetMemoryForTest();
        LocalDatabase.testUseMemory = true;
        await resetPrefs();
        final legacy = mk('r',
            repeat: RepeatType.daily,
            pausedUntil: Task.ymdKey(shiftDay(today, 2)),
            skipDates: [
              for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
            ]);
        final p = await buildWith([legacy], loadFirst: loadFirst);
        final sp = await SharedPreferences.getInstance();
        if (loadFirst) {
          expect(sp.getBool(migrationKey), isTrue,
              reason: 'loadFirst=true 必须先经 load() 把一次性迁移标记置为生产态 true');
          expect(p.byId('r')!.skipDates, hasLength(6),
              reason: 'restoreFromJson 保真：恢复后原样保留备份内 6 个跳过键');
        }

        final r = await p.pauseRepeatsUntil('r', shiftDay(today, 1));
        expect(r.until, shiftDay(today, 1), reason: 'loadFirst=$loadFirst');
        final t = p.byId('r')!;
        expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 1)));
        if (loadFirst) {
          // 生产链路（迁移已完成）：窗口外键按用户数据保留（与 v3.3.6 V336-CMP-1 一致）。
          expect(t.skipDates.toSet(), <String>{
            for (var n = 0; n <= 5; n++)
              if (n != 2) Task.ymdKey(shiftDay(today, n)),
          }, reason: 'loadFirst=true：缩短只清 (untilD, oldWindowEnd] 的 +2，窗口外 +3..+5 不得被静默删除');
          expect(t.repeatsOn(shiftDay(today, 2)), isTrue);
          // 用户若确认这些都是旧残留：resumeRepeats 先清当前显式窗口，窗口外键随即
          // 回落为可见的派生跳过态（derived: true，详情页仍显示「点按恢复」入口），
          // 再次恢复即清净——全程可见可控，绝不静默删键也不会变成不可见残留。
          await p.resumeRepeats('r');
          expect(p.byId('r')!.pausedUntil, isNull);
          expect(p.byId('r')!.pauseDisplay?.derived, isTrue,
              reason: '窗口外保留的 +3..+5 回落为可见派生跳过入口，不隐形残留');
          await p.resumeRepeats('r');
          expect(p.byId('r')!.skipDates, isEmpty);
        } else {
          // 迁移未执行兜底（_windowResidualMigrated=false）：保留旧连续残留截断。
          expect(t.skipDates.toSet(), <String>{
            Task.ymdKey(today),
            Task.ymdKey(shiftDay(today, 1)),
          }, reason: 'loadFirst=false：迁移前导入兜底仍截断旧终点后连续残留段');
          expect(t.repeatsOn(shiftDay(today, 2)), isTrue);
          for (var n = 3; n <= 5; n++) {
            expect(t.repeatsOn(shiftDay(today, n)), isTrue);
          }
        }
        expect(t.pauseDisplay, (end: shiftDay(today, 1), derived: false));

        final p2 = TaskProvider();
        await p2.load();
        if (loadFirst) {
          expect(p2.byId('r')!.skipDates.toSet(), isEmpty,
              reason: 'resumeRepeats 清空后重启一致');
        } else {
          expect(p2.byId('r')!.skipDates.toSet(), t.skipDates.toSet());
          expect(p2.byId('r')!.repeatsOn(shiftDay(today, 3)), isTrue);
        }
      }
    });

    test('存量残留缩短到 +0（今天）→ 仅保留今天窗口键，+1..+5 全部恢复', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      final p = await buildWith([legacy]);

      await p.pauseRepeatsUntil('r', today);
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(today));
      expect(t.skipDates, <String>[Task.ymdKey(today)]);
      for (var n = 1; n <= 5; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isTrue);
      }
    });
  });

  // ── U-2 + P3-3 窗口内撤销与重铺一致性 ──────────────────────────
  group('U-2 与 P3-3 窗口内撤销跳过口径统一', () {
    test('U-2（PROBE-E1）：窗口内撤销最后一天 → pausedUntil 收缩至 +4，+5 恢复出现而角标不夸大', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));

      final ok = await p.unskipOccurrence('r', day: shiftDay(today, 5));
      expect(ok, isTrue);
      final t = p.byId('r')!;
      expect(t.skipDates, isNot(contains(Task.ymdKey(shiftDay(today, 5)))));
      expect(t.repeatsOn(shiftDay(today, 5)), isTrue);
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 4)),
          reason: 'U-2：撤销窗口终点后 pausedUntil 必须收缩到最后仍跳过的循环日');
      expect(t.pausedToday, isTrue);
      expect(t.pauseDisplay, (end: shiftDay(today, 4), derived: false));
      for (var n = 0; n <= 4; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isFalse);
      }

      // 持久化一致性：重新 load 后口径不变。
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('r')!.pausedUntil, Task.ymdKey(shiftDay(today, 4)));
      expect(p2.byId('r')!.repeatsOn(shiftDay(today, 5)), isTrue);
    });

    test('U-2：连续撤销至窗口清空 → pausedUntil 清空（无窗口外跳过则非暂停；有则回落派生）', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('a', repeat: RepeatType.daily),
        mk('b', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('a', shiftDay(today, 3));
      await p.pauseRepeatsUntil('b', shiftDay(today, 3));
      await p.skipOccurrence('b', day: shiftDay(today, 10)); // 窗口外孤立手动跳过

      for (var n = 3; n >= 1; n--) {
        await p.unskipOccurrence('a', day: shiftDay(today, n));
        await p.unskipOccurrence('b', day: shiftDay(today, n));
      }
      // 仅剩 today 被跳过 → 显式窗口终点收缩到今天。
      expect(p.byId('a')!.pausedUntil, Task.ymdKey(today));
      expect(p.byId('a')!.pauseDisplay, (end: today, derived: false));

      // 连今天也撤销 → 窗口内已无跳过键 → 显式 pausedUntil 清空。
      await p.unskipOccurrence('a', day: today);
      await p.unskipOccurrence('b', day: today);

      final a = p.byId('a')!;
      expect(a.pausedUntil, isNull);
      expect(a.pausedToday, isFalse);
      expect(a.pauseDisplay, isNull);
      for (var n = 0; n <= 5; n++) {
        expect(a.repeatsOn(shiftDay(today, n)), isTrue);
      }

      // b 在窗口外还有 +10 孤立跳过：回落派生态如实显示「已跳过至 +10」，不静默丢恢复入口。
      final b = p.byId('b')!;
      expect(b.pausedUntil, isNull);
      expect(b.pauseDisplay, (end: shiftDay(today, 10), derived: true));
      expect(b.repeatsOn(shiftDay(today, 10)), isFalse);
    });

    test('横向写入口覆盖：窗口内 markOccurrenceDone（经 _clearSkipFor）同样收缩窗口终点且不双态', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));

      final ok = await p.markOccurrenceDone('r', shiftDay(today, 5));
      expect(ok, isTrue);
      final t = p.byId('r')!;
      expect(t.isDoneOn(shiftDay(today, 5)), isTrue);
      expect(t.skipDates, isNot(contains(Task.ymdKey(shiftDay(today, 5)))),
          reason: '完成/跳过互斥：完成日不得留在 skipDates');
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 4)),
          reason: '完成互斥清掉窗口尾跳过后，pausedUntil 同步对齐实际跳过范围');
      expect(t.pauseDisplay, (end: shiftDay(today, 4), derived: false));
    });

    test('P3-3（PROBE-D1 强化）：尾部撤销 +5 后改 repeatUntil（+5 仍是新循环日）→ +5 不被重铺回 skipDates',
        () async {
      final today = dayOf(DateTime.now());
      final d5 = shiftDay(today, 5);
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', d5);
      await p.unskipOccurrence('r', day: d5);
      expect(p.byId('r')!.repeatsOn(d5), isTrue, reason: '前置：用户撤销 +5 后当天恢复');

      // 改 repeatUntil 属于 _repeatRuleChanged（修前重铺会把 [today, pausedUntil] 全量
      // 重写，而旧 pausedUntil 未收缩时含 +5；这里断言最终 skipDates 绝不含 +5）。
      await p.updateTask(
          p.byId('r')!.copyWith(repeatUntil: Task.ymdKey(shiftDay(today, 20))));

      final t = p.byId('r')!;
      expect(t.occursOnIgnoringSkip(d5), isTrue,
          reason: '前置：+5 在改后的规则下依然是循环日（能区分修与未修）');
      expect(t.skipDates, isNot(contains(Task.ymdKey(d5))),
          reason: 'P3-3：用户在窗口内撤销的 +5 不得在编辑改规则后被重新跳过');
      expect(t.repeatsOn(d5), isTrue);
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 4)));
      expect(t.repeatsOn(shiftDay(today, 4)), isFalse);
      expect(t.repeatsOn(shiftDay(today, 6)), isTrue, reason: '窗口外未被暂停的日子正常出现');
    });

    test('P3-3：窗口内中间日撤销（内部空洞）后改 interval 规则且该日仍是新循环日 → 空洞保留', () async {
      final today = dayOf(DateTime.now());
      final d2 = shiftDay(today, 2);
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: d2);
      expect(p.byId('r')!.repeatsOn(d2), isTrue);

      // 切到「每隔 2 天」，锚点取 d2 - 2 天 → d2 距锚点恰好 2 天，必是新规则循环日；
      // 且与 old（daily）规则不同，触发 _repeatRuleChanged。
      await p.updateTask(p.byId('r')!.copyWith(
        repeat: RepeatType.interval,
        repeatInterval: 2,
        repeatAnchor: shiftDay(d2, -2),
      ));

      final t = p.byId('r')!;
      expect(t.occursOnIgnoringSkip(d2), isTrue,
          reason: '前置：空洞日在新 interval 规则下同样是循环日');
      expect(t.skipDates, isNot(contains(Task.ymdKey(d2))),
          reason: 'P3-3：old 规则循环日但 old.skipDates 已不含（用户显式撤销）的日子不得重铺塞回');
      expect(t.repeatsOn(d2), isTrue);
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 5)));
      expect(t.pauseDisplay, (end: shiftDay(today, 5), derived: false));
      expect(t.repeatsOn(shiftDay(today, 1)), isFalse, reason: '其余未撤销窗口日仍保持跳过');
    });

    test('P3-3 回滚安全：窗口内空洞日改期建副本失败回滚 unskip 后，pausedUntil 与跳过集合完全复原', () async {
      final today = dayOf(DateTime.now());
      DateTime m1 = today;
      while (m1.weekday != DateTime.monday) {
        m1 = shiftDay(m1, 1);
      }
      final m2 = shiftDay(m1, 7);
      final m3 = shiftDay(m1, 14);
      final p = await buildWith([
        mk('w', repeat: RepeatType.weekly, weekdays: const [DateTime.monday]),
      ]);
      await p.pauseRepeatsUntil('w', m3); // 窗口覆盖 m1/m2/m3 三个周一
      await p.unskipOccurrence('w', day: m2); // 窗口内中间空洞 m2
      final beforeSkip = p.byId('w')!.skipDates.toSet();
      final beforeUntil = p.byId('w')!.pausedUntil;
      expect(beforeUntil, Task.ymdKey(m3));

      // 目标日选一个非周一（m2 后一天即周二）→ 新建一次性副本；注入副本落库失败触发回滚。
      p.forceRescheduleCopyFailForTest = true;
      final res = await p.rescheduleOnceOccurrence(
          'w', shiftDay(m2, 1),
          origDay: m2);
      expect(res.copyFailed, isTrue, reason: '前置确认走了副本失败回滚分支');

      final t = p.byId('w')!;
      expect(t.skipDates.toSet(), beforeSkip,
          reason: '回滚后 m2 应回到「未跳过空洞」，其余窗口跳过不变');
      expect(t.pausedUntil, beforeUntil,
          reason: '回滚链内部 unskip 不得把原本未变的窗口元数据缩掉');
      expect(t.repeatsOn(m2), isTrue);
      expect(t.repeatsOn(m3), isFalse);
    });

    testWidgets('widget 端到端：弹层菜单点「撤销跳过」最后一天 → provider 缩窗 + 详情页按钮文案同步',
        (tester) async {
      tester.view.physicalSize = const Size(420, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final today = dayOf(DateTime.now());
      final d4 = shiftDay(today, 4);
      final d5 = shiftDay(today, 5);
      final p = (await tester.runAsync(() async {
        final prov = await buildWith([
          mk('r',
              title: '每日阅读',
              due: DateTime(today.year, today.month, today.day, 9),
              repeat: RepeatType.daily),
        ]);
        await prov.pauseRepeatsUntil('r', d5);
        return prov;
      }))!;

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<TaskProvider>.value(value: p),
          ChangeNotifierProvider<FocusProvider>(create: (_) => FocusProvider()),
          ChangeNotifierProvider<HabitProvider>(create: (_) => HabitProvider()),
        ],
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => OccurrenceSheet.show(ctx, p.byId('r')!, p),
                child: const Text('打开预览'),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();
      expect(find.text('未来循环日预览'), findsOneWidget);

      final label5 =
          '${d5.month.toString().padLeft(2, '0')}-${d5.day.toString().padLeft(2, '0')}';
      final tileByText = find.ancestor(
        of: find.textContaining(label5),
        matching: find.byType(ListTile),
      );
      expect(tileByText, findsOneWidget);
      await tester.ensureVisible(tileByText);
      await tester.pumpAndSettle();
      final menu5 = find.descendant(
          of: tileByText, matching: find.byType(PopupMenuButton<String>));
      expect(menu5, findsOneWidget);
      await tester.tap(menu5);
      await tester.pumpAndSettle();
      expect(find.text('撤销跳过'), findsOneWidget);
      await tester.tap(find.text('撤销跳过'));
      await tester.pumpAndSettle();

      expect(p.byId('r')!.pausedUntil, Task.ymdKey(d4));
      expect(p.byId('r')!.repeatsOn(d5), isTrue);
      expect(p.byId('r')!.repeatsOn(d4), isFalse);

      // 关闭弹层，进入详情页核对按钮文案与窗口终点一致（不再显示「已暂停至 d5」）。
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      nav.pop();
      await tester.pumpAndSettle();
      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('已暂停至 ${d4.month}/${d4.day}，点按恢复'), findsOneWidget);
      expect(find.text('已暂停至 ${d5.month}/${d5.day}，点按恢复'), findsNothing,
          reason: 'U-2：终点 d5 已撤销跳过，详情页不得继续报「已暂停至 d5」');
      expect(p.byId('r')!.pausedUntilDate, d4);
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── P3-4 改规则 + 缩短 repeatUntil ──────────────────────────────
  group('P3-4 pausedUntil 与 repeatUntil 一致性', () {
    test('PROBE-D3：暂停 +10 改每周六 + repeatUntil 缩到 +4 → pausedUntil 夹紧到 +4、尾键清零、reload 一致',
        () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 10));
      expect(p.byId('r')!.skipDates, hasLength(11));

      await p.updateTask(p.byId('r')!.copyWith(
        repeat: RepeatType.weekly,
        repeatWeekdays: const [DateTime.saturday],
        repeatUntil: Task.ymdKey(shiftDay(today, 4)),
      ));

      final winEnd = shiftDay(today, 4);
      final t = p.byId('r')!;
      expect(t.repeatUntil, Task.ymdKey(winEnd));

      // U-1（v3.3.6 审计）：旧用例断言「[today, today+4] 必有 1 个周六」，但 5 个连续
      // 自然日只在今天是周二~周六时才含周六；周日/周一不含周六 → 窗口内无新循环日，
      // 实现按 P3-4 设计清空 pausedUntil 与跳过键。这里不写死星期假设，按实际周六
      // 存在与否分别断言两条合法分支（空窗分支恰好正向覆盖「无循环日 → 清空窗口」，
      // 不跳过）：重铺后窗口终点字段为 winEnd（= min(原暂停+10, repeatUntil+4) = +4）。
      final expectedSaturdays = <String>[
        for (var d = today; !d.isAfter(winEnd); d = addCalendarDays(d, 1))
          if (d.weekday == DateTime.saturday) Task.ymdKey(d),
      ];
      expect(expectedSaturdays.length, lessThanOrEqualTo(1),
          reason: '5 个连续自然日至多含 1 个周六（数学恒真，标注用）');
      for (var n = 5; n <= 10; n++) {
        expect(t.skipDates, isNot(contains(Task.ymdKey(shiftDay(today, n)))),
            reason: '旧显式窗口在 repeatUntil 之后的残留键 +$n 必须清除（与星期无关）');
      }

      final p2 = TaskProvider();
      await p2.load();
      final t2 = p2.byId('r')!;
      if (expectedSaturdays.isEmpty) {
        expect(t.pausedUntil, isNull,
            reason: '今天=${today.weekday}：[today, +4] 不含周六，窗口内无新规则循环日 → pausedUntil 清空');
        expect(t.pauseDisplay, isNull);
        expect(t.skipDates, isEmpty);
        expect(t2.pausedUntil, isNull, reason: '冷启动重载后空窗字段仍一致');
        expect(t2.skipDates, isEmpty);
      } else {
        expect(t.pausedUntil, Task.ymdKey(winEnd),
            reason: 'P3-4：有循环日被跳过时，pausedUntil 字段夹紧到有效窗口终点 repeatUntil(+4)');
        expect(t.pauseDisplay, (end: winEnd, derived: false));
        expect(t.skipDates.toSet(), expectedSaturdays.toSet());
        expect(t2.pausedUntil, Task.ymdKey(winEnd));
        expect(t2.skipDates.toSet(), expectedSaturdays.toSet(),
            reason: '落库后冷启动重载保持一致的字段与跳过集合');
      }
    });

    test('P3-4 边界：缩短 repeatUntil + 改规则时，窗口外孤立手动跳过保留、窗口内旧键按新规则收口', () async {
      final today = dayOf(DateTime.now());
      final outsideSkip = shiftDay(today, 20);
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.skipOccurrence('r', day: outsideSkip);

      // 仅改 repeatUntil 即命中 _repeatRuleChanged；daily 规则本身不变。
      await p.updateTask(p.byId('r')!.copyWith(
        repeatUntil: Task.ymdKey(shiftDay(today, 4)),
      ));

      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 4)));
      expect(t.skipDates.toSet(), <String>{
        for (var n = 0; n <= 4; n++) Task.ymdKey(shiftDay(today, n)),
        Task.ymdKey(outsideSkip),
      }, reason: '旧窗口尾 +5 被清掉，而窗口外（> oldWindowEnd=+5）手动跳过 +20 保持不动');
      expect(t.repeatsOn(outsideSkip), isFalse);
    });
  });

  // ── U-1 月格「9+」数量语义与 2dp 间距兼得 ──────────────────────
  group('U-1 月格 9+ 与 2dp 间距兼得', () {
    testWidgets('真实字体：360dp 2.0× / 320dp 1.0× 恢复「9+」（含 +12），保持 2.0dp 农历间距与日期自然宽',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nowDate = dayOf(DateTime.now());
      // P2-1（v3.3.8 审计）：固定取当月 10 号（两位数日号）作为被测日——每月 1–9
      // 日日号文本自然宽仅 ~6.9dp、+N 预算反更宽，写死两位数的宽度/档位断言必挂。
      final today = DateTime(nowDate.year, nowDate.month, 10);
      // U-3（v3.3.6 审计）：元组第三项为「兜底准入下限」（非设计建议门槛 11.5dp）——
      // 320 1.0× 的 9.0 仅对应实现放行下限（实测 ~9.4dp，已知低于设计建议 11.5dp，
      // 留痕断言见 v333 六组矩阵用例与 calendar_screen.dart 的 U-3 注释）。
      final configs = <(double, double, double)>[
        (360, 2.0, 12.0), // 微缩后实测 ~13.6dp
        (320, 1.0, 9.0), // 兜底准入下限 9.0（非设计建议 11.5），实测 ~9.4dp
      ];

      for (final cfg in configs) {
        for (final taskCount in [12, 14]) {
          // taskCount=12 → hidden=10；taskCount=14 → hidden=12（+12 同样应缩略为「9+」）。
          tester.view.physicalSize = Size(cfg.$1, 900);
          final p = (await tester.runAsync(() => buildWith([
                for (var i = 0; i < taskCount; i++)
                  mk('t$i', title: '任务$i', due: DateTime(today.year, today.month, today.day, 9 + i % 3)),
              ])))!;

          await tester.pumpWidget(calendarApp(p,
              fontFamily: family, scaler: TextScaler.linear(cfg.$2)));
          await tester.pumpAndSettle();

          final label = '${cfg.$1}dp/${cfg.$2}/$taskCount 条';
          expect(tester.takeException(), isNull, reason: '$label 不得有渲染溢出');

          final plusTextFinder = find.descendant(
              of: find.byKey(plusKey(today)), matching: find.byType(Text));
          expect(plusTextFinder, findsOneWidget);
          final plusText = tester.widget<Text>(plusTextFinder);
          expect(plusText.data, '9+',
              reason: 'U-1：$label 必须恢复「9+」数量语义，不得回退成裸「+」');
          expect(plusText.style?.fontSize, 8, reason: '$label 采用 8px 紧凑档');

          final plusOuterRect = tester.getRect(find.byKey(plusKey(today)));
          expect(plusOuterRect.height, greaterThanOrEqualTo(cfg.$3),
              reason: '$label 「9+」微缩后高度须 ≥ ${cfg.$3}（实测 ${plusOuterRect.height}）');
          expect(plusOuterRect.width, greaterThan(plusOuterRect.height * 0.8),
              reason: '$label 「9+」渲染宽应保持双字符比例（不被横向压成一点）');

          final dateBox = tester.getSize(find.byKey(dateKey(today)));
          expect(dateBox.width, greaterThanOrEqualTo(13.5),
              reason: '$label 日期数字保持自然宽');

          final lunarFinder = find.byKey(lunarKey(today));
          expect(lunarFinder, findsOneWidget, reason: '$label 农历文案仍在树中');
          final lunarRect = tester.getRect(lunarFinder);
          final plusTextRect = tester.getRect(plusTextFinder);
          expect(lunarRect.left - tester.getRect(find.byKey(dateKey(today))).right,
              closeTo(2.0, 0.01),
              reason: '$label 日期↔农历保持 2dp');
          expect(plusOuterRect.left - lunarRect.right, closeTo(2.0, 0.01),
              reason: '$label 「+N」容器与农历间距须精确 2.0dp');
          expect(plusTextRect.left - lunarRect.right, closeTo(2.0, 0.01),
              reason: '$label 「+N」文字与农历视觉间距须精确 2.0dp');

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      }
    }, timeout: const Timeout(Duration(seconds: 90)));

    testWidgets('真实字体：320dp 2.0× 极窄预算仍保满高「+」（不把「9+」压成不可读双字符）',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体，跳过真实度量用例');
        return;
      }
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      tester.view.physicalSize = const Size(320, 900);

      final nowDate = dayOf(DateTime.now());
      // P2-1（v3.3.8 审计）：固定取当月 10 号（两位数日号）作为被测日——每月 1–9
      // 日日号文本自然宽仅 ~6.9dp、+N 预算反更宽，写死两位数的宽度/档位断言必挂。
      final today = DateTime(nowDate.year, nowDate.month, 10);
      final p = (await tester.runAsync(() => buildWith([
            for (var i = 0; i < 12; i++)
              mk('t$i', title: '任务$i', due: DateTime(today.year, today.month, today.day, 9)),
          ])))!;
      await tester.pumpWidget(calendarApp(p,
          fontFamily: family, scaler: const TextScaler.linear(2.0)));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final plusTextFinder = find.descendant(
          of: find.byKey(plusKey(today)), matching: find.byType(Text));
      expect(tester.widget<Text>(plusTextFinder).data, '+');
      expect(tester.getRect(find.byKey(plusKey(today))).height,
          greaterThanOrEqualTo(12.0));
      expect(tester.getSize(find.byKey(dateKey(today))).width,
          greaterThanOrEqualTo(13.5));
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
