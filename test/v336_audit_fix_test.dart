import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/screens/task_detail_screen.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';

import 'test_helpers.dart';

/// v3.3.6 审计报告修复轮回归测试（只写代码轮：不 bump、不 commit、不发版）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.6）》本轮 8 项可代码闭环项：
/// - **P3-3**：一次性迁移落库失败后先持久化「冻结基线 + 待删键」，重试只在 DB 仍等于
///   基线时截断，避免误删失败会话内用户新加的紧邻手动跳过（PROBE-F2）；
/// - **P3-2**：v3.3.5 产生的「带空洞断裂残留」（`pausedUntil=+1 / skip=+0,+1,+3,+4,+5`）
///   经独立一次性迁移标记收口（旧 v3.3.5 迁移标记已置位的设备同样覆盖），只跑一次；
/// - **P3-1**：备份恢复保持任务字段保真，但登记窗口外残留待收口记录并持久化到本机
///   prefs，使 App 真实链路（先 `load()` 置迁移标记 → `restoreFromJson` → 甚至恢复后
///   再 `load()`）首次缩短/延长窗口即可精确收口，不重现「+2 出现、+3..+5 消失」；
/// - **P3-4**：`todayDone` 且已暂停到未来时重选「今天」返回 `cancelledUntil`，详情页
///   弹「已取消暂停（原至 M月d日）」撤销横幅并可回滚，不再误报「无需暂停」且无撤销；
/// - **U-1**：DatePicker 初始显示月助手支持前后翻页，并用全年 730 天守护测试钉死跨月
///   计算不依赖「月末」假设（另已修 `v334` 助手与 `v335` PROBE-D3 的星期假设）；
/// - **U-2**：`buildWith` 提供 `loadFirst` 真实启动链路变体；`restoreFromJson` 从 prefs
///   重读 `_windowResidualMigrated` 实例镜像，消除默认值 false 与持久化 true 的漂移；
/// - **U-3**：月格 320dp 1.0× 为 9.0dp 兜底准入档（非设计建议 11.5dp），代码注释与
///   `v333`/`v335` 断言已分离留痕并加棘轮哨兵；
/// - **U-4**：窗口内显式撤销日持久化登记，规则往返（daily → 明天周几 → daily）重铺
///   继续保留空洞；重新跳过该日或取消窗口后记录失效。
///
/// 不在本轮代码侧重写：P1-1（releases-4 存量升级桥，发布侧）、历史 U-2 月视图紧凑模式 /
/// U-4 移交撤销条遮挡（报告声明维持历史开放）。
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
  const holeTailKey = 'pause_window_hole_tail_healed_v336';
  const pendingKey = 'pause_window_residual_pending_v335';
  const restorePendingKey = 'pause_window_restore_residual_v336';
  const explicitUnskipKey = 'pause_explicit_unskip_days_v336';

  Future<void> resetPrefs({
    bool migrated = false,
    bool holeTailMigrated = false,
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'notifications_enabled': false,
      'sound_enabled': false,
      'samples_seeded_v1': true,
      if (migrated) migrationKey: true,
      if (holeTailMigrated) holeTailKey: true,
    });
    final sp = await SharedPreferences.getInstance();
    assert((sp.getBool(migrationKey) ?? false) == migrated);
    assert((sp.getBool(holeTailKey) ?? false) == holeTailMigrated);
  }

  setUp(() async {
    LocalDatabase.failNextReplaceTasks = false;
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
    await resetPrefs();
    NotificationService.instance.enabled = false;
    NotificationService.instance.clearOccurrenceMemo();
  });

  tearDown(() {
    LocalDatabase.failNextReplaceTasks = false;
  });

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
  DateTime shiftDay(DateTime d, int n) => addCalendarDays(d, n);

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

  String backupOf(List<Task> tasks) => jsonEncode({
        'version': 3,
        'app': '有条',
        'tasks': tasks.map((t) => t.toJson()).toList(),
        'trash': <dynamic>[],
        'notifications_enabled': false,
        'sound_enabled': false,
      });

  /// U-2：`loadFirst: true` 走真实 App 启动链路（先 `load()` 完成一次性迁移并置位
  /// 持久化/实例迁移标记），再 `restoreFromJson` 恢复备份。
  Future<TaskProvider> buildWith(
    List<Task> tasks, {
    bool loadFirst = false,
  }) async {
    final p = TaskProvider();
    if (loadFirst) await p.load();
    await p.restoreFromJson(
      backupOf(tasks),
      rescheduleReminders: false,
    );
    return p;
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

  /// 日期无关的 DatePicker 点选助手：初始显示月 = `initialDate`（now + 1 天）所在月，
  /// 支持向前（target 在过去月份，如月末选今天）和向后翻页。
  Future<void> pickDateInOpenDialog(
      WidgetTester tester, DateTime target) async {
    final now = DateTime.now();
    final init = addCalendarDays(now, 1);
    final firstOfDisplayed = DateTime(init.year, init.month, 1);
    final monthsAhead = (target.year - firstOfDisplayed.year) * 12 +
        (target.month - firstOfDisplayed.month);
    final icon = monthsAhead >= 0
        ? Icons.chevron_right
        : Icons.chevron_left;
    for (var i = 0; i < monthsAhead.abs(); i++) {
      final btn = find.descendant(
        of: find.byType(DatePickerDialog),
        matching: find.byIcon(icon),
      );
      expect(btn, findsOneWidget);
      await tester.tap(btn);
      await tester.pumpAndSettle();
    }
    final dayCell = find.descendant(
      of: find.byType(DatePickerDialog),
      matching: find.text('${target.day}'),
    );
    expect(dayCell, findsWidgets);
    await tester.tap(dayCell.first);
    await tester.pump();
    await tester.tap(find
        .descendant(
          of: find.byType(DatePickerDialog),
          matching: find.byType(TextButton),
        )
        .last);
    await tester.pumpAndSettle();
  }

  // ── P3-3 迁移落库失败后的安全重试 ─────────────────────────────────
  group('P3-3 迁移落库失败冻结基线重试（PROBE-F2）', () {
    test('失败后同会话手动 skipOccurrence(+3) → 下次启动 +3 保留、+4/+5 残留被清', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      await LocalDatabase.instance
          .replaceTasks([legacy], const <Task>[]);
      final sp = await SharedPreferences.getInstance();

      // 1) 首次升级启动：迁移内存截断成功，但落库注入失败 → 标记不写、冻结基线写入 prefs。
      LocalDatabase.failNextReplaceTasks = true;
      final p1 = TaskProvider();
      await p1.load();
      expect(sp.getBool(migrationKey), isNot(true));
      expect(sp.getString(pendingKey), isNotNull,
          reason: 'P3-3：首次迁移落库前必须把待删键与基线持久化到 prefs');
      expect(p1.byId('r')!.skipDates.toSet(), <String>{
        Task.ymdKey(today),
        Task.ymdKey(shiftDay(today, 1)),
        Task.ymdKey(shiftDay(today, 2)),
      });
      final dbAfterFail = await LocalDatabase.instance.loadTasks();
      expect(dbAfterFail.single.skipDates, hasLength(6),
          reason: 'DB 仍保留 6 键未截断原貌');

      // 2) 同一会话用户在紧邻位置手动跳过 +3（本次 _persist 成功 → DB 写入截断后内存 + {+3}）。
      await p1.skipOccurrence('r', day: shiftDay(today, 3));
      expect(p1.byId('r')!.repeatsOn(shiftDay(today, 3)), isFalse);
      final dbBeforeBoot = await LocalDatabase.instance.loadTasks();
      expect(dbBeforeBoot.single.skipDates.toSet(), <String>{
        Task.ymdKey(today),
        Task.ymdKey(shiftDay(today, 1)),
        Task.ymdKey(shiftDay(today, 2)),
        Task.ymdKey(shiftDay(today, 3)),
      }, reason: 'skipOccurrence 整表落盘把 +4/+5 从 DB 清掉、并写入用户新加的 +3');

      // 3) 下次冷启动：不得按新指纹把 +3 当残留删掉（修前此处 +3 被删）。
      final p2 = TaskProvider();
      await p2.load();
      final t2 = p2.byId('r')!;
      expect(t2.repeatsOn(shiftDay(today, 3)), isFalse,
          reason: 'P3-3：用户会话内新加的手动跳过 +3 必须在重试迁移后保留（PROBE-F2 核心）');
      expect(t2.skipDates, contains(Task.ymdKey(shiftDay(today, 3))));
      expect(t2.repeatsOn(shiftDay(today, 4)), isTrue,
          reason: '+4 残留已随上次整表写清除，不得复活');
      expect(t2.repeatsOn(shiftDay(today, 5)), isTrue);
      expect(sp.getBool(migrationKey), isTrue,
          reason: '重试确认处理完成后应正常置位一次性迁移标记');
      expect(sp.getString(pendingKey), isNull,
          reason: '迁移完成后冻结基线临时键应清理');
    });

    test('失败会话内用户改动窗口跳过（unskip 窗口内日期）→ 重试不再对偏离基线的任务删键', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      await LocalDatabase.instance
          .replaceTasks([legacy], const <Task>[]);
      final sp = await SharedPreferences.getInstance();

      LocalDatabase.failNextReplaceTasks = true;
      final p1 = TaskProvider();
      await p1.load();
      expect(sp.getBool(migrationKey), isNot(true));
      // 用户在截断后的内存上撤销 +2（使窗口内保留天偏离原基线）。
      await p1.unskipOccurrence('r', day: shiftDay(today, 2));
      expect(p1.byId('r')!.repeatsOn(shiftDay(today, 2)), isTrue);

      final p2 = TaskProvider();
      await p2.load();
      final t2 = p2.byId('r')!;
      expect(t2.repeatsOn(shiftDay(today, 2)), isTrue,
          reason: '偏离冻结基线后重试必须保守保留当前跳过集合，不动用户已改过的任务');
      expect(sp.getBool(migrationKey), isTrue);
      expect(sp.getString(pendingKey), isNull);
    });
  });

  // ── P3-2 v3.3.5 带空洞断裂残留迁移 ─────────────────────────────────
  group('P3-2 v3.3.5 带空洞断裂残留一次性迁移', () {
    test('PROBE-F1：旧迁移标记已 true 的设备升级后，断裂态 +1 / skip=+0,+1,+3..+5 被收口且重启幂等', () async {
      final today = dayOf(DateTime.now());
      // 模拟 v3.3.5 缩短存量窗口后的断裂态：pausedUntil=+1，+2 是空洞，+3..+5 仍跳过。
      final broken = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 1)),
          skipDates: <String>{
            Task.ymdKey(today),
            Task.ymdKey(shiftDay(today, 1)),
            for (var n = 3; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          }.toList());
      await LocalDatabase.instance
          .replaceTasks([broken], const <Task>[]);
      // 关键前提：设备已经在 v3.3.6 启动过一次，旧迁移标记已为 true。
      await resetPrefs(migrated: true, holeTailMigrated: false);

      final p = TaskProvider();
      await p.load();
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 1)),
          reason: '收口只删空洞后的残留段，不改用户设定的窗口终点 +1');
      expect(t.skipDates.toSet(), <String>{
        Task.ymdKey(today),
        Task.ymdKey(shiftDay(today, 1)),
      }, reason: 'P3-2：+3..+5 残留键必须被一次性迁移清掉');
      for (var n = 2; n <= 5; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isTrue,
            reason: '断裂空洞消除：+$n 恢复出现（修前 +3..+5 仍消失）');
      }
      expect(t.repeatsOn(shiftDay(today, 1)), isFalse,
          reason: '窗口内 +1 仍属正常暂停跳过');

      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(migrationKey), isTrue);
      expect(sp.getBool(holeTailKey), isTrue,
          reason: '空洞尾巴迁移使用独立标记并落盘后置位');
      final dbTasks = await LocalDatabase.instance.loadTasks();
      expect(dbTasks.single.skipDates.toSet(), t.skipDates.toSet(),
          reason: '迁移结果已真实落库');

      // 之后继续缩短窗口（+1 → 今天）也不会再出现「+1 出现、+3..+5 消失」。
      await p.pauseRepeatsUntil('r', today);
      for (var n = 1; n <= 5; n++) {
        expect(p.byId('r')!.repeatsOn(shiftDay(today, n)), isTrue,
            reason: '迁移收口后再缩短到今天就彻底恢复 +1..+$n，无二次空洞');
      }

      // 二次冷启动：一次性迁移不再重跑。
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('r')!.skipDates.toSet(), p.byId('r')!.skipDates.toSet());
    });

    test('空洞尾巴迁移一次性生效：标记置位后再写入相似形态不再按指纹删键', () async {
      final today = dayOf(DateTime.now());
      await LocalDatabase.instance.replaceTasks(const <Task>[], const <Task>[]);
      final boot = TaskProvider();
      await boot.load(); // 空库完成一次性迁移（两个标记均置位）
      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(migrationKey), isTrue);
      expect(sp.getBool(holeTailKey), isTrue);

      final manualShape = mk('m',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 1)),
          skipDates: <String>{
            Task.ymdKey(today),
            Task.ymdKey(shiftDay(today, 1)),
            Task.ymdKey(shiftDay(today, 3)),
            Task.ymdKey(shiftDay(today, 4)),
          }.toList());
      await LocalDatabase.instance
          .replaceTasks([manualShape], const <Task>[]);
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('m')!.skipDates.toSet(), manualShape.skipDates.toSet(),
          reason: '一次性标记置位后冷启动不再凭形态指纹删键');
    });

    test('非残留对照：窗口后「仅第 2 起孤立单日跳过」或「第 1 日起连续」不误判为空洞尾巴', () async {
      final today = dayOf(DateTime.now());
      // 仅 +3 单日跳过（长度 1 < 2）+ +5 孤立（中间断开）→ 不满足 ≥2 连续段，不清。
      final t = mk('t',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 1)),
          skipDates: <String>[
            Task.ymdKey(today),
            Task.ymdKey(shiftDay(today, 1)),
            Task.ymdKey(shiftDay(today, 3)),
            Task.ymdKey(shiftDay(today, 5)),
          ]);
      await LocalDatabase.instance.replaceTasks([t], const <Task>[]);
      await resetPrefs(migrated: true, holeTailMigrated: false);
      final p = TaskProvider();
      await p.load();
      expect(p.byId('t')!.skipDates.toSet(), t.skipDates.toSet(),
          reason: '孤立/断续的手动跳过不满足「≥2 连续循环日段」启发式，不误删');
    });
  });

  // ── P3-1 / U-2 备份恢复真实链路收口与镜像一致 ──────────────────────────
  group('P3-1 与 U-2 备份恢复残留收口及实例镜像一致', () {
    test('PROBE-F3b 真实链路：先 load() 置迁移标记 → restoreFromJson 旧备份 → 缩短 +2→+1 无空洞', () async {
      final today = dayOf(DateTime.now());
      await resetPrefs(migrated: true);
      final legacy = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);

      final p = TaskProvider();
      await p.load(); // App 启动：迁移完成，_windowResidualMigrated=true
      final sp = await SharedPreferences.getInstance();
      expect(sp.getBool(migrationKey), isTrue);

      await p.restoreFromJson(backupOf([legacy]), rescheduleReminders: false);
      // 恢复本身保持保真，不偷偷删备份内的 skipDates。
      expect(p.byId('r')!.skipDates, hasLength(6));
      expect(sp.getString(restorePendingKey), isNotNull,
          reason: 'P3-1：恢复时识别到旧窗口残留，持久化待收口记录供后续窗口调整消费');

      await p.pauseRepeatsUntil('r', shiftDay(today, 1));
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 1)));
      expect(t.skipDates.toSet(), <String>{
        Task.ymdKey(today),
        Task.ymdKey(shiftDay(today, 1)),
      }, reason: '缩短 +2→+1 后 +2 不留空洞、+3..+5 不静默消失（修前 F3b 重现 [true,false,false,false]）');
      for (var n = 2; n <= 5; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isTrue);
      }
      expect(sp.getString(restorePendingKey), isNull,
          reason: '首次窗口收口后记录被一次性消费，不长期代管窗口外手动跳过');
    });

    test('PROBE-F3c 真实链路延长 +2→+3 吸收 +4/+5；恢复后新增手动跳过保留；消费后不再越界', () async {
      final today = dayOf(DateTime.now());
      await resetPrefs(migrated: true);
      final legacy = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      final p = TaskProvider();
      await p.load();
      await p.restoreFromJson(backupOf([legacy]), rescheduleReminders: false);

      // 恢复后用户又手动跳过窗口/残留段之外的 +8（不在恢复时登记的残留键集里）。
      await p.skipOccurrence('r', day: shiftDay(today, 8));
      await p.pauseRepeatsUntil('r', shiftDay(today, 3)); // 延长 +2 → +3
      var t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 3)));
      expect(t.repeatsOn(shiftDay(today, 4)), isTrue,
          reason: '延长到 +3 后 +4 旧残留被截断、恢复出现（修前 F3c 延长不吸收）');
      expect(t.repeatsOn(shiftDay(today, 5)), isTrue,
          reason: '延长到 +3 后 +5 旧残留被截断、恢复出现');
      expect(t.repeatsOn(shiftDay(today, 3)), isFalse, reason: '+3 在新窗口内仍跳过');
      expect(t.repeatsOn(shiftDay(today, 8)), isFalse,
          reason: '恢复后用户新加的手动跳过 +8 不得被连带清理');

      // 一次性记录已消费：用户随后手动跳过 +4/+5 再延长 +3→+4，+5 必须保留（不再按延长吸收吞掉）。
      await p.skipOccurrence('r', day: shiftDay(today, 4));
      await p.skipOccurrence('r', day: shiftDay(today, 5));
      await p.pauseRepeatsUntil('r', shiftDay(today, 4));
      t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 4)));
      expect(t.repeatsOn(shiftDay(today, 5)), isFalse,
          reason: '一次性消费完成后，恢复任务后续操作与普通迁移后任务同口径，不再误删 +5');
    });

    test('「同时恢复设置」恢复后再调一次 load()，恢复待收口记录仍保留且缩短生效', () async {
      final today = dayOf(DateTime.now());
      await resetPrefs(migrated: true);
      final legacy = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 5; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      final p = TaskProvider();
      await p.load();
      await p.restoreFromJson(backupOf([legacy]), rescheduleReminders: false);

      // 复刻 backup_sheet.dart「同时恢复设置」分支：applyAppPrefs 后再次 provider.load()。
      await p.load();

      final sp = await SharedPreferences.getInstance();
      expect(sp.getString(restorePendingKey), isNotNull,
          reason: 'P3-1：恢复后的第二次 load() 不得抹掉尚未消费的恢复收口机会');

      await p.pauseRepeatsUntil('r', shiftDay(today, 1));
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 1)));
      for (var n = 2; n <= 5; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isTrue,
            reason: '经二次 load() 后缩短窗口同样无空洞（+$n 正常出现）');
      }
    });

    test('非残留备份不生成收口记录：恢复后缩短窗口不误删孤立手动跳过', () async {
      final today = dayOf(DateTime.now());
      await resetPrefs(migrated: true);
      final normal = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: <String>[
            for (var n = 0; n <= 2; n++) Task.ymdKey(shiftDay(today, n)),
            Task.ymdKey(shiftDay(today, 10)), // +3..+9 未跳过 → 无紧邻残留段
          ]);
      final p = await buildWith([normal], loadFirst: true);
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString(restorePendingKey), isNull,
          reason: '无窗口外紧邻残留的健康备份不应产生恢复收口记录');

      await p.pauseRepeatsUntil('r', shiftDay(today, 1));
      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 1)));
      expect(t.repeatsOn(shiftDay(today, 10)), isFalse,
          reason: '窗口外孤立跳过 +10 不属于暂停窗口残留，缩短窗口必须保留');
      expect(t.skipDates, contains(Task.ymdKey(shiftDay(today, 10))));
    });

    test('U-2：未 load 的新实例 restoreFromJson 从 prefs 同步迁移镜像，避免默认 false 误走迁移前吸收', () async {
      final today = dayOf(DateTime.now());
      await resetPrefs(migrated: true);
      final clean = mk('r',
          repeat: RepeatType.daily,
          pausedUntil: Task.ymdKey(shiftDay(today, 2)),
          skipDates: [
            for (var n = 0; n <= 2; n++) Task.ymdKey(shiftDay(today, n)),
          ]);
      // 故意**不调用 load()**，直接 restoreFromJson（迁移标记在 prefs 已是 true）。
      final p = await buildWith([clean], loadFirst: false);
      expect(p.byId('r')!.repeatsOn(shiftDay(today, 4)), isTrue);

      // 恢复后手动跳过紧邻 +3、+4，再把窗口 +2 延长到 +3（延长段零新增）。
      await p.skipOccurrence('r', day: shiftDay(today, 3));
      await p.skipOccurrence('r', day: shiftDay(today, 4));
      await p.pauseRepeatsUntil('r', shiftDay(today, 3));

      final t = p.byId('r')!;
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 3)));
      expect(t.repeatsOn(shiftDay(today, 4)), isFalse,
          reason: 'U-2：restoreFromJson 已把实例迁移镜像同步为 prefs 的 true，'
              '未 load 的新实例也不会误启用「迁移前延长吸收」吞掉手动跳过 +4（能区分修与未修）');
    });
  });

  // ── P3-4 todayDone + 重选今天不再静默取消暂停 ──────────────────────────
  group('P3-4 今天已完成 + 重选今天语义与撤销', () {
    test('provider：todayDone + 已暂停到 +5 重选今天 → cancelledUntil=+5、取消未来窗口但保留今日完成态', () async {
      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily, due: DateTime(today.year, today.month, today.day, 9)),
      ]);
      await p.markOccurrenceDone('r', today);
      await p.pauseRepeatsUntil('r', target);
      expect(p.byId('r')!.pausedUntil, Task.ymdKey(target));
      expect(p.byId('r')!.isDoneOn(today), isTrue);
      for (var n = 1; n <= 5; n++) {
        expect(p.byId('r')!.repeatsOn(shiftDay(today, n)), isFalse);
      }

      final r = await p.pauseRepeatsUntil('r', today);
      expect(r.cancelledUntil, target,
          reason: 'P3-4：必须显式回报取消了原至 +5 的暂停窗口（修前无此字段，静默落入 until=null）');
      expect(r.until, isNull);
      expect(r.saved, isTrue);
      expect(r.unchanged, isFalse);
      expect(r.alreadySkipped, isFalse);

      final t = p.byId('r')!;
      expect(t.pausedUntil, isNull);
      expect(t.isDoneOn(today), isTrue, reason: '取消暂停不得抹掉今天已完成的记录');
      expect(t.skipDates, isEmpty);
      for (var n = 1; n <= 5; n++) {
        expect(t.repeatsOn(shiftDay(today, n)), isTrue);
      }
    });

    test('provider 对照：未暂停过选今天 / 未完成已暂停到 +5 缩到今天，语义均不变', () async {
      final today = dayOf(DateTime.now());
      final p = await buildWith([
        mk('a', repeat: RepeatType.daily, due: DateTime(today.year, today.month, today.day, 9)),
        mk('b', repeat: RepeatType.daily, due: DateTime(today.year, today.month, today.day, 9)),
      ]);
      // a：今天已完成但未暂停 → 保持「今天已完成，无需暂停」语义（cancelledUntil=null）。
      await p.markOccurrenceDone('a', today);
      final ra = await p.pauseRepeatsUntil('a', today);
      expect(ra.cancelledUntil, isNull);
      expect(ra.until, isNull);
      expect(p.byId('a')!.skipDates, isEmpty);
      expect(p.byId('a')!.isDoneOn(today), isTrue);

      // b：未完成 + 已暂停到 +5 → 缩到今天是正常暂停到今天（pausedUntil=today），不属取消窗口。
      await p.pauseRepeatsUntil('b', shiftDay(today, 5));
      final rb = await p.pauseRepeatsUntil('b', today);
      expect(rb.cancelledUntil, isNull);
      expect(rb.until, today);
      expect(p.byId('b')!.pausedUntil, Task.ymdKey(today));
      expect(p.byId('b')!.repeatsOn(today), isFalse);
      expect(p.byId('b')!.repeatsOn(shiftDay(today, 1)), isTrue);
    });

    testWidgets('widget 端到端：今天已完成 → 暂停到 +5 → 重选今天 → 弹「已取消暂停」撤销横幅，点撤销恢复',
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
              due: DateTime(today.year, today.month, today.day, 9),
              repeat: RepeatType.daily),
        ]);
        await prov.markOccurrenceDone('r', today);
        await prov.pauseRepeatsUntil('r', target);
        return prov;
      }))!;

      await tester.pumpWidget(detailApp(p, 'r'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('暂停直到…'));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
      await pickDateInOpenDialog(tester, today);

      expect(tester.takeException(), isNull);
      expect(
        find.textContaining('已取消暂停（原至 ${target.month}月${target.day}日）'),
        findsOneWidget,
        reason: 'P3-4：重选今天取消了未来暂停窗口，必须如实提示原终点',
      );
      expect(find.text('今天已完成，无需暂停'), findsNothing,
          reason: 'P3-4：不得再用「无需暂停」掩盖「未来暂停已取消」的真实变更');
      expect(p.byId('r')!.pausedUntil, isNull);
      expect(p.byId('r')!.repeatsOn(shiftDay(today, 1)), isTrue);

      // 点击撤销横幅的「撤销」→ 恢复快照（原暂停到 +5、+1..+5 跳过、今天完成态不变）。
      final undoBtn = find.widgetWithText(SnackBarAction, '撤销');
      expect(undoBtn, findsOneWidget, reason: '必须提供可点的撤销入口');
      await tester.tap(undoBtn);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pumpAndSettle();

      final restored = p.byId('r')!;
      expect(restored.pausedUntil, Task.ymdKey(target),
          reason: '撤销后恢复原暂停终点 +5');
      for (var n = 1; n <= 5; n++) {
        expect(restored.repeatsOn(shiftDay(today, n)), isFalse,
            reason: '撤销后原暂停窗口 +$n 恢复跳过');
      }
      expect(restored.isDoneOn(today), isTrue, reason: '撤销后今天完成态仍在');

      await tester.pump(const Duration(seconds: 12));
      await tester.pumpAndSettle();
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  // ── U-1 日期选择器月份计算守护（消除月末假设） ─────────────────────────
  group('U-1 DatePicker 初始显示月计算守护', () {
    test('连续 730 天（含所有月末/跨年）按 initialDate 实际月份计算翻页步数均准确，且覆盖旧公式错误样本', () {
      final start = DateTime(2026, 1, 1);
      final oldBugHits = <int>[0];
      var checked = 0;
      for (var i = 0; i < 730; i++) {
        final now = addCalendarDays(start, i);
        final target = addCalendarDays(now, 5);
        // 与详情页 `initialDate: addCalendarDays(DateTime.now(), 1)` 同源的初始显示月：
        final init = addCalendarDays(now, 1);
        final firstOfDisplayed = DateTime(init.year, init.month, 1);
        final monthsAhead = (target.year - firstOfDisplayed.year) * 12 +
            (target.month - firstOfDisplayed.month);
        expect(monthsAhead, inInclusiveRange(0, 1),
            reason: 'now=$now：target=now+5 距初始显示月最多跨 1 个月且不得为负');
        final landedMonth = DateTime(
            firstOfDisplayed.year, firstOfDisplayed.month + monthsAhead, 1);
        expect(landedMonth, DateTime(target.year, target.month, 1),
            reason: '翻页后落点月份必须等于 target 所在年月（now=$now）');
        expect(target.isBefore(addCalendarDays(now, 0)), isFalse,
            reason: 'target 不早于 firstDate');

        // 对照旧错误公式：DateTime(now.year, now.month + 1, 1)
        final oldFirst = DateTime(now.year, now.month + 1, 1);
        final oldAhead = (target.year - oldFirst.year) * 12 +
            (target.month - oldFirst.month);
        final oldLanded = DateTime(oldFirst.year, oldFirst.month + oldAhead, 1);
        if (oldLanded != DateTime(target.year, target.month, 1) || oldAhead < 0) {
          oldBugHits[0]++;
        }
        checked++;
      }
      expect(checked, 730);
      expect(oldBugHits[0], greaterThan(600),
          reason: '旧公式在绝大多数非月末日期都会算错目标月（本测试同时证明修复前必红）');
    });
  });

  // ── U-4 规则往返保留窗口内显式撤销 ───────────────────────────────────
  group('U-4 窗口内显式撤销在规则往返中保留', () {
    test('PROBE-F5：暂停 +5 撤销 +2 → 改「明天周几」weekly → 改回 daily → +2 不复活跳过', () async {
      final today = dayOf(DateTime.now());
      final d2 = shiftDay(today, 2);
      // 选「明天周几」作中间规则：+1 必在窗口 [today, +5] 内（窗口非空），且 +2（再后一天）
      // 必不是该 weekday —— 与今天是星期几完全无关，稳定复刻 PROBE-F5 前置。
      final midWeekday = shiftDay(today, 1).weekday;

      final p = await buildWith([
        mk('r', repeat: RepeatType.daily, due: DateTime(today.year, today.month, today.day, 9)),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: d2);
      expect(p.byId('r')!.repeatsOn(d2), isTrue, reason: '前置：窗口内 +2 被显式撤销');
      expect(p.byId('r')!.pausedUntil, Task.ymdKey(shiftDay(today, 5)));

      await p.updateTask(p.byId('r')!.copyWith(
        repeat: RepeatType.weekly,
        repeatWeekdays: [midWeekday],
      ));
      expect(p.byId('r')!.occursOnIgnoringSkip(d2), isFalse,
          reason: '前置：中间规则不含 +2（旧代码在此丢掉撤销来源，第二次改回时重铺空洞）');
      expect(p.byId('r')!.pausedUntil, Task.ymdKey(shiftDay(today, 5)),
          reason: '前置：+1 在中间规则下仍为跳过循环日，窗口未消失');

      await p.updateTask(p.byId('r')!.copyWith(
        repeat: RepeatType.daily,
        repeatWeekdays: const <int>[],
      ));

      final t = p.byId('r')!;
      expect(t.occursOnIgnoringSkip(d2), isTrue);
      expect(t.skipDates, isNot(contains(Task.ymdKey(d2))),
          reason: 'U-4：用户在窗口内显式撤销过 +2，规则往返重铺不得重新写回 skipDates（修前 PROBE-F5 重写）');
      expect(t.repeatsOn(d2), isTrue, reason: '改回 daily 后 +2 依然正常出现');
      expect(t.pausedUntil, Task.ymdKey(shiftDay(today, 5)));
      expect(t.repeatsOn(shiftDay(today, 1)), isFalse, reason: '未撤销的窗口日 +1 仍保持跳过');
      expect(t.repeatsOn(shiftDay(today, 3)), isFalse, reason: '未撤销的窗口日 +3 仍保持跳过');
      expect(t.repeatsOn(shiftDay(today, 6)), isTrue, reason: '窗口外正常出现');

      // 持久化核对：冷启动 load 后 skipDates 一致，且 prefs 中显式撤销键未被写成垃圾。
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString(explicitUnskipKey), isNotNull);
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('r')!.skipDates.toSet(), t.skipDates.toSet());
      expect(p2.byId('r')!.repeatsOn(d2), isTrue);
    });

    test('显式撤销记录跨冷启动持久化：重启后规则往返仍保留空洞', () async {
      final today = dayOf(DateTime.now());
      final d2 = shiftDay(today, 2);
      final midWeekday = shiftDay(today, 1).weekday;
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ], loadFirst: true);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: d2);

      // 模拟杀进程冷启动（新实例 load() 从 prefs 读显式撤销记录）。
      final cold = TaskProvider();
      await cold.load();
      await cold.updateTask(cold.byId('r')!.copyWith(
        repeat: RepeatType.weekly,
        repeatWeekdays: [midWeekday],
      ));
      await cold.updateTask(cold.byId('r')!.copyWith(
        repeat: RepeatType.daily,
        repeatWeekdays: const <int>[],
      ));
      expect(cold.byId('r')!.repeatsOn(d2), isTrue,
          reason: '持久化后的显式撤销集合在冷启动后同样约束重铺');
    });

    test('反向失效：撤销后再次手动跳过该日 / 恢复循环后重开窗口，显式撤销记录不再干扰', () async {
      final today = dayOf(DateTime.now());
      final d2 = shiftDay(today, 2);
      final midWeekday = shiftDay(today, 1).weekday;
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
        mk('s', repeat: RepeatType.daily),
      ]);

      // r：unskip(+2) 后又 skipOccurrence(+2) → 用户反悔重新跳过 → 重铺应跳过 +2。
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: d2);
      await p.skipOccurrence('r', day: d2);
      await p.updateTask(p.byId('r')!.copyWith(
          repeat: RepeatType.weekly, repeatWeekdays: [midWeekday]));
      await p.updateTask(p.byId('r')!.copyWith(
          repeat: RepeatType.daily, repeatWeekdays: const <int>[]));
      expect(p.byId('r')!.repeatsOn(d2), isFalse,
          reason: '用户重新执行「跳过」后，旧撤销记录必须失效，按当前暂停窗口正常跳过');

      // s：unskip(+2) → resumeRepeats 恢复循环（窗口取消）→ 再次暂停到 +5（全新窗口）→ +2 属新窗口正常跳过。
      await p.pauseRepeatsUntil('s', shiftDay(today, 5));
      await p.unskipOccurrence('s', day: d2);
      await p.resumeRepeats('s');
      expect(p.byId('s')!.pausedUntil, isNull);
      await p.pauseRepeatsUntil('s', shiftDay(today, 5));
      await p.updateTask(p.byId('s')!.copyWith(
          repeat: RepeatType.weekly, repeatWeekdays: [midWeekday]));
      await p.updateTask(p.byId('s')!.copyWith(
          repeat: RepeatType.daily, repeatWeekdays: const <int>[]));
      expect(p.byId('s')!.repeatsOn(d2), isFalse,
          reason: '恢复循环后重开的全新暂停窗口不受旧窗口撤销记录残留影响');
    });
  });
}
