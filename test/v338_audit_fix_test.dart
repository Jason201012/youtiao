import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/screens/calendar_screen.dart';
import 'package:todolist/services/app_version.dart';
import 'package:todolist/services/backup_summary.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/services/task_parser.dart';
import 'package:todolist/services/widget_today_order.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/backup_sheet.dart' show suspectedResidualNote;

import 'test_helpers.dart';

/// v3.3.8 审计报告修复轮回归测试（只写代码轮：不 bump、不 commit、不发版）。
///
/// 覆盖《有条功能与操作审计报告（v3.3.8）》本轮新发现：
/// - P2-1：日期敏感测试（月初 1–9 日 9 项失败）——锚定当月 10 号 + 纯函数档位判定 +
///   1–31 日 × 6 组配置矩阵守护；
/// - P3-1：updateTask / batchUpdate 落盘失败时显式撤销记录回滚不丢失；
/// - P3-2：倒序区间回落单日期后标题无连接符/第二日期残留；
/// - P3-3：「今晚/明晚 12 点」「晚上 12 点（带空格）」时段词与空白容忍；
/// - U-1：恢复提示文案写清两步操作 + 疑似任务首条 id 透出供「查看」；
/// - U-2：专注导出/表格新增「暂停(分)」列、MD 标注暂停、stopTimer 对齐 pausedSec；
/// - U-3：桌件排序分段纯函数镜像（置顶 → 今日到期/循环 → 无截止 → 逾期 + 8 条截断 more）；
/// - U-4：备份摘要 appVersion 空串不渲染 / 截断 32 字符 / 白名单校验。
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

  late Directory testDocsDir;
  const pathCh = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(pathCh, (call) async => testDocsDir.path);

  const explicitUnskipKey = 'pause_explicit_unskip_days_v336';

  setUp(() async {
    LocalDatabase.failNextReplaceTasks = false;
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
    testDocsDir = Directory.systemTemp.createTempSync('youtiao_v338_test_');
    SharedPreferences.setMockInitialValues(<String, Object>{
      'notifications_enabled': false,
      'sound_enabled': false,
      'samples_seeded_v1': true,
      'pause_window_residual_healed_v335': true,
      'pause_window_hole_tail_healed_v336': true,
    });
    await SharedPreferences.getInstance();
    await AppVersion.resolve();
    NotificationService.instance.enabled = false;
    NotificationService.instance.clearOccurrenceMemo();
  });

  tearDown(() {
    LocalDatabase.failNextReplaceTasks = false;
    try {
      if (testDocsDir.existsSync()) testDocsDir.deleteSync(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响测试结论
    }
  });

  DateTime dayOf(DateTime d) => DateTime(d.year, d.month, d.day);
  DateTime shiftDay(DateTime d, int n) => addCalendarDays(d, n);

  Task mk(
    String id, {
    String? title,
    DateTime? due,
    bool pinned = false,
    double order = 1,
    RepeatType repeat = RepeatType.none,
    List<int> weekdays = const [],
    int repeatInterval = 1,
    DateTime? repeatAnchor,
  }) =>
      Task(
        id: id,
        title: title ?? '任务$id',
        priority: Priority.medium,
        category: Category.work,
        dueDate: due,
        pinned: pinned,
        order: order,
        repeat: repeat,
        repeatWeekdays: weekdays,
        repeatMinute: repeat == RepeatType.none ? null : 9 * 60,
        repeatInterval: repeatInterval,
        repeatAnchor: repeatAnchor,
      );

  String backupOf(List<Task> tasks) => jsonEncode({
        'version': 3,
        'app': '有条',
        'tasks': tasks.map((t) => t.toJson()).toList(),
        'trash': <dynamic>[],
        'notifications_enabled': false,
        'sound_enabled': false,
      });

  Future<TaskProvider> buildWith(List<Task> tasks) async {
    final p = TaskProvider();
    await p.load();
    await p.restoreFromJson(backupOf(tasks), rescheduleReminders: false);
    return p;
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
      final loader = FontLoader('AuditRealFontV338')
        ..addFont(Future<ByteData>.value(
            ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      return 'AuditRealFontV338';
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

  Key cellKey(DateTime d) =>
      ValueKey('cal-month-cell-${d.year}-${d.month}-${d.day}');
  Key plusKey(DateTime d) =>
      ValueKey('cal-month-plus-${d.year}-${d.month}-${d.day}');

  // ── P3-2 / P3-3 自然语言解析 ──────────────────────────────────
  group('P3-2（v3.3.8 审计）倒序区间回落不留残留标题', () {
    final now = DateTime(2026, 12, 30, 10, 0);

    test('具体日期倒序：「3月5日-3月1日 出差」标题干净，按首日单日回落并提示', () {
      final r = TaskParser.parse('3月5日-3月1日 出差', now: now);
      expect(r.title, '出差', reason: '修前标题残留「-3月1日」');
      expect(r.startDate, isNull);
      expect(r.dueDate, DateTime(2027, 3, 5, 9, 0));
      final dates = r.segments.where((s) => s.kind == TokenKind.date);
      expect(dates, hasLength(1));
      expect(dates.single.label, contains('区间倒序未生效'),
          reason: '区间段带「未生效」提示，整段已被识别不在标题残留');
      expect(dates.single.raw, '3月5日-3月1日');
    });

    test('相对日倒序：「后天到明天 出差」标题干净；无标题输入只剩纯日期也不残留连接符', () {
      final r = TaskParser.parse('后天到明天 出差', now: now);
      expect(r.title, '出差', reason: '修前标题残留「到明天」');
      expect(r.dueDate, DateTime(2027, 1, 1, 9, 0));

      final bare = TaskParser.parse('3月5日-3月1日', now: now);
      expect(bare.title, '', reason: '修前标题为「-3月1日」');
      expect(bare.dueDate, DateTime(2027, 3, 5, 9, 0));
    });

    test('正序区间与双星期跨周区间不受影响（回归守护）', () {
      final fwd = TaskParser.parse('3月1日-3月5日 出差', now: now);
      expect(fwd.title, '出差');
      expect(fwd.startDate, DateTime(2027, 3, 1));
      expect(fwd.dueDate, DateTime(2027, 3, 5, 9, 0));

      final week = TaskParser.parse('周五~周日 出差', now: now);
      expect(week.title, '出差');
      expect(week.startDate, DateTime(2027, 1, 1));
      expect(week.dueDate, DateTime(2027, 1, 3, 9, 0));
    });
  });

  group('P3-3（v3.3.8 审计）今晚/明晚 12 点与带空格时段词', () {
    test('今晚12点 → 次日 00:00；今晚8点 → 今天 20:00（标题不残留「今晚」）', () {
      final now = DateTime(2026, 12, 30, 10, 0);
      final mid = TaskParser.parse('今晚12点 睡觉', now: now);
      expect(mid.title, '睡觉', reason: '修前标题残留「今晚」');
      expect(mid.dueDate, DateTime(2026, 12, 31, 0, 0),
          reason: '修前被当成今天中午 12:00（偏 12 小时）');

      final eve = TaskParser.parse('今晚8点 看书', now: now);
      expect(eve.title, '看书');
      expect(eve.dueDate, DateTime(2026, 12, 30, 20, 0));

      expect(TaskParser.parse('今夜12点 睡觉', now: now).dueDate,
          DateTime(2026, 12, 31, 0, 0));
    });

    test('明晚12点 → 后天 00:00；明晚8点 → 明天 20:00；重复场景 repeatMinute=0', () {
      final now = DateTime(2026, 12, 30, 10, 0);
      final mid = TaskParser.parse('明晚12点 睡觉', now: now);
      expect(mid.title, '睡觉');
      expect(mid.dueDate, DateTime(2027, 1, 1, 0, 0),
          reason: '明晚 12 点 = 明天当夜 24:00 = 后天 00:00');

      final eve = TaskParser.parse('明晚8点 看电影', now: now);
      expect(eve.title, '看电影');
      expect(eve.dueDate, DateTime(2026, 12, 31, 20, 0));

      final rep = TaskParser.parse('每天明晚8点 复盘', now: now);
      expect(rep.repeat, RepeatType.daily);
      expect(rep.repeatMinute, 20 * 60);
    });

    test('「晚上 12 点」带空格不再退化为单时段词 20:00', () {
      final now = DateTime(2026, 12, 30, 10, 0);
      final r = TaskParser.parse('晚上 12 点 睡觉', now: now);
      expect(r.title, '睡觉', reason: '修前标题残留「12 点」');
      expect(r.dueDate, DateTime(2026, 12, 31, 0, 0),
          reason: '修前命中单时段词「晚上」→ 20:00');

      expect(TaskParser.parse('下午 3 点 开会', now: now).dueDate,
          DateTime(2026, 12, 30, 15, 0));
      expect(TaskParser.parse('上午 11:30 开会', now: now).dueDate,
          DateTime(2026, 12, 30, 11, 30));
    });
  });

  // ── P3-1 落盘失败时显式撤销记录回滚 ────────────────────────────
  group('P3-1（v3.3.8 审计）任务落盘失败不丢显式撤销记录', () {
    test('PROBE-1 复现：updateTask 落盘失败 → 辅助状态回滚，重启后规则往返不复活已撤销日', () async {
      final today = dayOf(DateTime.now());
      final target = shiftDay(today, 5);
      final d2 = shiftDay(today, 2);
      final d2Key = Task.ymdKey(d2);
      final midWeekday = shiftDay(today, 1).weekday;

      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', target);
      await p.unskipOccurrence('r', day: d2);
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString(explicitUnskipKey), contains(d2Key));

      LocalDatabase.failNextReplaceTasks = true;
      final ok =
          await p.updateTask(p.byId('r')!.copyWith(repeat: RepeatType.none));
      expect(ok, isFalse, reason: '前置：本次落盘必须失败');
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), contains(d2Key),
          reason: 'P3-1：落盘失败后内存显式撤销记录必须回滚保留');
      expect(sp.getString(explicitUnskipKey), contains(d2Key),
          reason: 'P3-1：辅助状态不得先于任务库落盘删除（修前 prefs 已被清）');

      // 冷启动重读旧库（失败那次未写入：仍是 daily + 暂停到 +5）。
      LocalDatabase.failNextReplaceTasks = false;
      final p2 = TaskProvider();
      await p2.load();
      expect(p2.byId('r')!.repeat, RepeatType.daily);
      expect(p2.pauseExplicitUnskipsSnapshotFor('r'), contains(d2Key),
          reason: '重启后 prefs 中记录仍在');

      await p2.updateTask(p2.byId('r')!.copyWith(
        repeat: RepeatType.weekly,
        repeatWeekdays: [midWeekday],
      ));
      await p2.updateTask(p2.byId('r')!.copyWith(
        repeat: RepeatType.daily,
        repeatWeekdays: const <int>[],
      ));
      expect(p2.byId('r')!.skipDates, isNot(contains(d2Key)),
          reason: '规则往返后 +2 保持未跳过（修前被重新铺回跳过）');
    });

    test('batchUpdateAs 落盘失败同样回滚辅助状态', () async {
      final today = dayOf(DateTime.now());
      final d2 = shiftDay(today, 2);
      final d2Key = Task.ymdKey(d2);
      final p = await buildWith([
        mk('r', repeat: RepeatType.daily),
      ]);
      await p.pauseRepeatsUntil('r', shiftDay(today, 5));
      await p.unskipOccurrence('r', day: d2);

      LocalDatabase.failNextReplaceTasks = true;
      final (_, changed, saved) = await p.batchUpdateAs(
        ['r'],
        (t) => t.copyWith(repeat: RepeatType.none),
      );
      expect(changed, 1);
      expect(saved, isFalse);
      expect(p.pauseExplicitUnskipsSnapshotFor('r'), contains(d2Key),
          reason: '批量落盘失败不得先剪掉显式撤销记录');
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString(explicitUnskipKey), contains(d2Key));
    });
  });

  // ── U-1 恢复提示文案与首条疑似 id ─────────────────────────────
  group('U-1（v3.3.8 审计）恢复提示两步操作与「查看」入口', () {
    test('提示文案写清「第一次只取消暂停窗口，再点一次清空」且不再以「检测到疑似残留」口吻', () {
      final note = suspectedResidualNote(2);
      expect(note, contains('第一次'));
      expect(note, contains('再点一次'));
      expect(note, contains('已跳过至'));
      expect(note, isNot(contains('检测到')));
    });

    test('restoreFromJson 透出第一条疑似任务 id（供 SnackBar「查看」跳转）', () async {
      final today = dayOf(DateTime.now());
      final legacy = mk('h', repeat: RepeatType.daily)
          .copyWith(
            pausedUntil: Task.ymdKey(shiftDay(today, 2)),
            skipDates: [
              for (var n = 0; n <= 4; n++) Task.ymdKey(shiftDay(today, n)),
            ],
          );
      final p = TaskProvider();
      await p.load();
      final stats = await p.restoreFromJson(backupOf([legacy]),
          rescheduleReminders: false);
      expect(stats.suspectedPauseResidualTasks, 1);
      expect(stats.suspectedPauseResidualTaskId, 'h',
          reason: 'U-1：提示动作需直达首条疑似任务详情页');
    });
  });

  // ── U-4 备份摘要 appVersion 净化 ──────────────────────────────
  group('U-4（v3.3.8 审计）备份摘要 appVersion 空串与长度', () {
    Future<BackupSummary> summaryOf(Map<String, dynamic> data) =>
        BackupSummary.fromMap({
          'version': 3,
          'app': '有条',
          'tasks': <dynamic>[],
          'trash': <dynamic>[],
          ...data,
        }, currentTaskCount: 0, currentHabitCount: 0, currentFocusCount: 0);

    test('空串 / 纯空白 → appVersion 为 null，describe 不出现空「应用版本：」行', () async {
      final s = await summaryOf({'appVersion': ''});
      expect(s.appVersion, isNull);
      expect(s.describe(), isNot(contains('应用版本：')));

      final ws = await summaryOf({'appVersion': '   '});
      expect(ws.appVersion, isNull);
      expect(ws.describe(), isNot(contains('应用版本：')));
    });

    test('超长串截断到 32 字符；非法字符拒绝；正常版本号保留', () async {
      final long = '3.3.8+159${'x' * 80}';
      final s = await summaryOf({'appVersion': long});
      expect(s.appVersion, hasLength(32));
      expect(s.describe(), contains('应用版本：${long.substring(0, 32)}'));

      final bad = await summaryOf({'appVersion': '<script>alert(1)</script>'});
      expect(bad.appVersion, isNull);
      expect(bad.describe(), isNot(contains('应用版本：')));

      final ok = await summaryOf({'appVersion': '3.3.8+159'});
      expect(ok.appVersion, '3.3.8+159');
    });
  });

  // ── U-3 桌件排序分段纯函数镜像 ────────────────────────────────
  group('U-3（v3.3.8 审计）桌件今日排序分段与 8 条名额', () {
    test('置顶 → 今日到期/循环命中 → 无截止 → 逾期；长期无截止任务不再挤占前 8', () {
      final today = DateTime(2027, 1, 1);
      final tasks = <Task>[
        // 长期无截止任务 order 最小（旧排序恒排最前）
        for (var i = 0; i < 6; i++) mk('nodue$i', order: (i + 1).toDouble()),
        // 今天到期的任务 order 较大
        for (var i = 0; i < 4; i++)
          mk('today$i', due: DateTime(2027, 1, 1, 9), order: 100.0 + i),
        // 循环命中今天
        mk('rep', repeat: RepeatType.daily, order: 90.0),
        // 已逾期
        mk('over', due: DateTime(2026, 12, 20, 9), order: 2.0),
        // 置顶（即使逾期也第一档）
        mk('pin', due: DateTime(2026, 12, 20, 9), pinned: true, order: 5.0),
      ];
      // 候选集合按桌件 isActive/isTodayRelevant 口径：这里全部视为候选（含循环命中的）。
      final r = orderWidgetTodayTasks(tasks, today);
      expect(r.shown, hasLength(8));
      expect(r.more, 5, reason: '共 13 条候选，展示 8 条，截断 5 条供「+5 更多」');

      final titles = r.shown.map((t) => t.id).toList();
      expect(titles.first, 'pin', reason: '置顶恒排最前');
      // 第 2–5 位应为今日到期/循环命中（桶 0），按 order 升序：rep(90), today0(100..103)
      expect(titles.sublist(1, 6), ['rep', 'today0', 'today1', 'today2', 'today3'],
          reason: '今日到期/循环命中段排在无截止段之前');
      // 剩余 2 个名额给无截止（order 1,2），逾期与其余无截止被截断
      expect(titles.sublist(6), ['nodue0', 'nodue1']);
      expect(titles, isNot(contains('over')),
          reason: '逾期段排最后，不再挤掉无截止/今日任务；旧排序会把 nodue0..5 全排最前');
    });

    test('分段排序：无截止在逾期之前；同段内按 order；空列表安全', () {
      final today = DateTime(2027, 1, 1);
      final r = orderWidgetTodayTasks([
        mk('over1', due: DateTime(2026, 12, 1, 9), order: 0.0),
        mk('nodue', order: 99.0),
        mk('over2', due: DateTime(2026, 12, 31, 9), order: 0.0),
      ], today);
      expect(r.shown.map((t) => t.id).toList(), ['nodue', 'over1', 'over2']);
      expect(r.more, 0);

      final empty = orderWidgetTodayTasks(const [], today);
      expect(empty.shown, isEmpty);
      expect(empty.more, 0);
    });

    test('Kotlin 桌件排序接线与 Dart 镜像同口径（bucket 分段 + 头部「+N 更多」）', () {
      final kt = File(
              'android/app/src/main/kotlin/com/example/todolist/TodayWidgetProvider.kt')
          .readAsStringSync();
      expect(kt, contains('thenBy { it.bucket }'),
          reason: '桌件排序必须接入 bucket 分段，不能只按 order 升序');
      expect(kt, contains('private fun bucketOf'),
          reason: '分段函数与 Dart widgetTodayBucket 同口径');
      expect(kt, contains('+\$more 更多'),
          reason: '头部显示截断条数「+N 更多」');
      expect(kt, contains('tasks.totalCount - tasks.items.size'));
    });
  });

  // ── U-2 专注导出暂停列 / MD / stopTimer 口径 ──────────────────
  group('U-2（v3.3.8 审计）专注暂停时长进导出与停止口径', () {
    FocusSession pausedSession() => FocusSession(
          id: 'p1',
          taskTitle: '写作',
          plannedSec: 1500,
          durationSec: 1500,
          completed: true,
          pausedSec: 600,
          startedAt: DateTime(2027, 1, 1, 10, 0),
          endedAt: DateTime(2027, 1, 1, 10, 35),
        );

    test('CSV / Excel 表头新增「暂停(分)」列，取值与列对齐', () {
      final p = FocusProvider();
      final s = pausedSession();
      p.addSession(s);

      final idx = FocusProvider.focusExportHeaders.indexOf('暂停(分)');
      expect(idx, greaterThan(0), reason: 'U-2：导出补暂停列');
      final cells = p.focusExportCells(s);
      expect(cells, hasLength(FocusProvider.focusExportHeaders.length));
      expect(cells[idx], 10.0, reason: '600 秒 = 10.0 分');
      expect(cells[FocusProvider.focusExportHeaders.indexOf('实际时长(分)')], 25.0);

      final csv = p.exportCsv();
      final lines = csv.split('\n');
      expect(lines.first.split(','), contains('暂停(分)'));
      final fields = lines[1].split(',').map((e) => e.replaceAll('"', '')).toList();
      expect(fields, hasLength(FocusProvider.focusExportHeaders.length));
      expect(fields[idx], '10.0');
      expect(fields[FocusProvider.focusExportHeaders.indexOf('关联任务')], '写作');
    });

    test('Markdown 导出在时长后标注暂停墙钟', () {
      final p = FocusProvider();
      p.addSession(pausedSession());
      final md = p.exportMarkdown();
      expect(md, contains('25:00（暂停 10:00）'),
          reason: 'U-2：暂停过的会话需标注暂停，避免 10:00→10:35 与 25 分钟对不上账');
    });

    test('stopTimer 对齐口径：pausedSec 写入且 startedAt 取首次开始（跨度含暂停）', () async {
      final p = FocusProvider();
      await p.startTimer(totalSec: 100, modeIndex: 0, customSec: 100);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      // 物理现场：总计划 100s，已专注 30s（当前段跑了 30s）+ 中途暂停 15s，
      // 首次开始 = 45 秒前；立即手动停止 → durationSec≈30、pausedSec=15、跨度≈45。
      p.activeTotalSec = 100;
      p.activeAccumulatedSec = 0;
      p.activePauseStartEpochMs = null;
      p.activePausedMs = 15000;
      p.activeStartedAtEpochMs = nowMs - 45000; // 首次开始 = 45 秒前
      p.activeSegmentStartEpochMs = nowMs - 30000; // 当前段跑了 30 秒
      p.activeRunning = true;
      await p.stopTimer();

      final s = p.sessions.last;
      expect(s.pausedSec, 15, reason: 'U-2：手动停止也要记录暂停墙钟');
      expect(s.durationSec, 30);
      expect(
          s.endedAt.difference(s.startedAt).inSeconds - s.pausedSec, closeTo(30, 2),
          reason: '跨度 − 暂停 ≈ 实际专注时长（与完成路径口径一致）');
      expect(s.startedAt.millisecondsSinceEpoch, lessThan(s.endedAt.millisecondsSinceEpoch - 42000),
          reason: 'startedAt 取首次开始而非 now − elapsed（含暂停墙钟）');
    });
  });

  // ── P2-1 档位判定纯函数 + 1–31 日 × 6 组配置矩阵守护 ─────────
  group('P2-1（v3.3.8 审计）月格 +N 档位纯函数与全月矩阵', () {
    test('纯函数边界：none / full / 9px 9+ / 8px 紧凑 9+ / 裸 +', () {
      // 完整 +10 放得下
      final full = monthPlusDecision(
        hidden: 10,
        budget: 18.0,
        fullNatural: 16.0,
        nineNatural: 11.5,
        compactNineNatural: 9.7,
        compactNineHeight: 13.0,
      );
      expect(full.display, '+10');
      expect(full.fontSize, 9);

      // 完整放不下、9px 9+ 放得下
      final nine = monthPlusDecision(
        hidden: 10,
        budget: 14.0,
        fullNatural: 16.0,
        nineNatural: 11.5,
        compactNineNatural: 9.7,
        compactNineHeight: 13.0,
      );
      expect(nine.display, '9+');
      expect(nine.fontSize, 9);

      // 9px 放不下、8px 微缩高度 ≥ 9.0 准入 → 8px 9+
      final compact = monthPlusDecision(
        hidden: 10,
        budget: 9.0,
        fullNatural: 16.0,
        nineNatural: 11.5,
        compactNineNatural: 9.7,
        compactNineHeight: 13.0,
      );
      expect(compact.display, '9+');
      expect(compact.fontSize, 8);

      // 极窄预算 → 裸 +
      final bare = monthPlusDecision(
        hidden: 10,
        budget: 5.0,
        fullNatural: 16.0,
        nineNatural: 11.5,
        compactNineNatural: 9.7,
        compactNineHeight: 13.0,
      );
      expect(bare.display, '+');
      expect(bare.fontSize, 9);

      // hidden < 10 放不下完整 +N → 裸 +（不进入 9+ 分支）
      final small = monthPlusDecision(
        hidden: 1,
        budget: 3.0,
        fullNatural: 6.0,
        nineNatural: 11.5,
        compactNineNatural: 9.7,
        compactNineHeight: 13.0,
      );
      expect(small.display, '+');
      expect(small.fontSize, 9);

      // hidden <= 0 空文案
      final none = monthPlusDecision(
        hidden: 0,
        budget: 20.0,
        fullNatural: 6.0,
        nineNatural: 11.5,
        compactNineNatural: 9.7,
        compactNineHeight: 13.0,
      );
      expect(none.display, '');
    });

    testWidgets('真实字体：6 组配置下 1–31 日日号宽度的档位矩阵守护（个位数日号绝不劣于两位数）',
        (tester) async {
      final family = await loadRealFont();
      if (family == null) {
        markTestSkipped('当前环境无可用真实字体（Arial / DejaVu），跳过真实度量用例');
        return;
      }
      final now = dayOf(DateTime.now());
      final configs = <(double, double, String, double)>[
        (360, 1.0, '9+', 12.0),
        (360, 2.0, '9+', 12.0),
        (411, 1.0, '+10', 12.0),
        (411, 2.0, '9+', 12.0),
        (320, 1.0, '9+', 9.0),
        (320, 2.0, '+', 12.0),
      ];
      var dayCellsChecked = 0;
      for (final cfg in configs) {
        tester.view.physicalSize = Size(cfg.$1, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final anchor = DateTime(now.year, now.month, 10);
        final p = (await tester.runAsync(() async {
          final prov = TaskProvider();
          await prov.load();
          await prov.restoreFromJson(
            jsonEncode({
              'version': 3,
              'app': '有条',
              'tasks': [
                for (var i = 0; i < 12; i++)
                  mk('t$i',
                          title: '任务$i',
                          due: DateTime(anchor.year, anchor.month, anchor.day))
                      .toJson(),
              ],
              'trash': <dynamic>[],
              'notifications_enabled': false,
            }),
            rescheduleReminders: false,
          );
          return prov;
        }))!;

        await tester.pumpWidget(calendarApp(p,
            fontFamily: family, scaler: TextScaler.linear(cfg.$2)));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '${cfg.$1}dp/${cfg.$2} 无溢出');

        // 两位数基准日（10 号）实际渲染必须命中矩阵期望档位。
        final plusFinder = find.descendant(
            of: find.byKey(plusKey(anchor)), matching: find.byType(Text));
        expect(plusFinder, findsOneWidget);
        final actual = tester.widget<Text>(plusFinder).data;
        expect(actual, cfg.$3,
            reason: '${cfg.$1}dp/${cfg.$2} 两位数日号（10 号）档位 ${cfg.$3}');
        final plusSize = tester.getSize(find.byKey(plusKey(anchor)));
        expect(plusSize.height, greaterThanOrEqualTo(cfg.$4),
            reason: '${cfg.$1}dp/${cfg.$2}「$actual」高度不低于 ${cfg.$4}');

        // 月格内宽 = 单元格外宽 − 外边距 4 − 内边距 6。
        final cellOuter = tester.getSize(find.byKey(cellKey(anchor))).width;
        final inner = cellOuter - 10;
        expect(inner, greaterThan(0));

        // 用同一字体与缩放测量 1–31 日日号文本宽，复算 1–31 日的档位矩阵。
        // 月格内字号按 kMonthCellMaxScale 封顶（见 calendar_screen.dart 网格构建）：
        // 2.0× 系统字号在格内实际以 1.2× 渲染与度量。
        final effScale =
            cfg.$2 > kMonthCellMaxScale ? kMonthCellMaxScale : cfg.$2;
        // 与月格内 `DefaultTextStyle.of(context).style.merge(style)` 同源：
        // 直接取格内日期节点的 DefaultTextStyle（含主题 letterSpacing / fontFamily /
        // 字重继承），仅覆盖 fontSize / fontWeight / color。
        final dateCtx = tester.element(find.byKey(
            ValueKey('cal-month-date-${anchor.year}-${anchor.month}-${anchor.day}')));
        final baseStyle = DefaultTextStyle.of(dateCtx).style;
        Size textSize(String s, double fs, FontWeight w) {
          final tp = TextPainter(
            text: TextSpan(
              text: s,
              style: baseStyle.copyWith(
                fontSize: fs,
                fontWeight: w,
                color: Colors.black,
              ),
            ),
            maxLines: 1,
            textDirection: TextDirection.ltr,
            textScaler: TextScaler.linear(effScale),
          )..layout();
          final sz = tp.size;
          tp.dispose();
          return sz;
        }

        double textWidth(String s, double fs, FontWeight w) =>
            textSize(s, fs, w).width;

        final fullNatural = textWidth('+10', 9, FontWeight.normal);
        final nineNatural = textWidth('9+', 9, FontWeight.normal);
        final compactSize = textSize('9+', 8, FontWeight.normal);
        final compactW = compactSize.width;
        final compactHeight = compactSize.height;

        int rank(String d) => d == '+10' || (d.startsWith('+') && d != '+')
            ? 2
            : (d == '9+' ? 1 : 0);

        // 基准日：非今日 → 常规字重 w500（与实现一致）。
        final dateW10 = textWidth('10', 12, FontWeight.w500);
        final baseDecision = monthPlusDecision(
          hidden: 10,
          budget: inner - 4 - dateW10,
          fullNatural: fullNatural,
          nineNatural: nineNatural,
          compactNineNatural: compactW,
          compactNineHeight: compactHeight,
        );
        expect(baseDecision.display, actual,
            reason: '${cfg.$1}dp/${cfg.$2} 纯函数判定与实际渲染一致（inner=$inner dateW=$dateW10）');

        for (var day = 1; day <= 31; day++) {
          final dateW = textWidth('$day', 12, FontWeight.w500);
          final d = monthPlusDecision(
            hidden: 10,
            budget: inner - 4 - dateW,
            fullNatural: fullNatural,
            nineNatural: nineNatural,
            compactNineNatural: compactW,
            compactNineHeight: compactHeight,
          );
          expect(['+10', '9+', '+'], contains(d.display),
              reason: '${cfg.$1}dp/${cfg.$2} day=$day 只能产出合法档位');
          if (day <= 9) {
            expect(rank(d.display), greaterThanOrEqualTo(rank(actual!)),
                reason: '${cfg.$1}dp/${cfg.$2} day=$day 个位数日号更窄，'
                    '档位信息量不得低于两位数基准（实际 ${d.display} vs 基准 $actual）');
          }
          dayCellsChecked++;
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
      expect(dayCellsChecked, 31 * 6);
    }, timeout: const Timeout(Duration(seconds: 120)));
  });
}
