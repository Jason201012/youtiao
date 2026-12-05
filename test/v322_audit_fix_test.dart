import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/models/checkin.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/data_health_service.dart';
import 'package:todolist/services/data_io.dart';
import 'package:todolist/services/daily_briefing.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/state/app_lock_provider.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/batch_edit_sheet.dart';

import 'test_helpers.dart';

/// v3.2.2 审计修复轮回归测试（《有条功能与操作审计报告（v3.2.2）》附录 B）。
///
/// 覆盖三条取证探针与新增边界：
/// - N2-P2-1 / N2-P3-7 批量编辑全重复任务 / 全无截止任务的预演与文案；
/// - N2-P3-1 今日三件批量恢复挤出全部超额 id 并汇总提示；
/// - N2-P3-2 无 due 有 start 的重复任务副本落在目标日同一时分；
/// - N2-P3-3 retryLoad 路径下存量快照回填落库；
/// - N2-P3-4 回收站 cutoff 的 date-only 判据；
/// - N2-P3-5 副本失败回滚恢复完成态；
/// - N2-P3-6 分享结果非 success 时清除应用锁豁免；
/// - U-4 晚简报与看板 / 今日页共用 isTaskCompletedOn。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  const shareCh = MethodChannel('dev.fluttercommunity.plus/share');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async => null);

  late Directory docs;

  setUp(() async {
    LocalDatabase.resetMemoryForTest();
    LocalDatabase.testUseMemory = true;
    SharedPreferencesStorePlatform.instance =
        InMemorySharedPreferencesStore.empty();
    // SharedPreferences 是进程内单例，换 store 不清缓存——显式清掉本文件用到的键。
    final sp = await SharedPreferences.getInstance();
    await sp.remove('daily_mit');
    NotificationService.instance.enabled = true;
    AppLockProvider.clearExternalActivity();
    docs = await Directory.systemTemp.createTemp('yt-audit-322-');
    PathProviderPlatform.instance = _FakePathProvider(docs.path);
  });

  tearDown(() {
    try {
      docs.deleteSync(recursive: true);
    } catch (_) {}
    AppLockProvider.clearExternalActivity();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareCh, null);
  });

  Future<void> drain() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<TaskProvider> buildWith(List<Task> tasks) async {
    final p = TaskProvider();
    final json = jsonEncode({
      'version': 2,
      'tasks': tasks.map((t) => t.toJson()).toList(),
      'trash': <dynamic>[],
      'notifications_enabled': false,
      'sound_enabled': false,
    });
    // 本文件不校验通知重排；关掉恢复时的全量重挂，避免 widget 用例里
    // 未来截止的重复任务在测试绑定下反复排程导致 pump 不收敛。
    await p.restoreFromJson(json, rescheduleReminders: false);
    await drain();
    return p;
  }

  Task mk(
    String id, {
    String title = '任务',
    DateTime? due,
    DateTime? start,
    TaskStatus status = TaskStatus.todo,
    DateTime? completedAt,
    RepeatType repeat = RepeatType.none,
    int? repeatMinute,
    List<String> skipDates = const [],
    List<String> doneDates = const [],
    Priority priority = Priority.medium,
    DateTime? deletedAt,
  }) =>
      Task(
        id: id,
        title: title,
        priority: priority,
        category: Category.work,
        dueDate: due,
        startDate: start,
        status: status,
        completedAt: completedAt,
        repeat: repeat,
        repeatMinute: repeatMinute,
        skipDates: skipDates,
        doneDates: doneDates,
        deletedAt: deletedAt,
      );

  // ═════════════ N2-P2-1 / N2-P3-7 批量编辑预演 ═════════════
  group('N2-P2-1 / N2-P3-7 批量编辑计数与文案', () {
    test('全部重复任务 + 日期 + 优先级：优先级计入更新，日期单独标记跳过（探针 C）', () {
      final now = DateTime.now();
      final targets = [
        mk('a', due: now, repeat: RepeatType.daily),
        mk('b', due: now, repeat: RepeatType.weekly),
      ];
      final transform = (Task t) => t.copyWith(priority: Priority.high);
      final r = BatchEditSheet.previewChanges(
        targets,
        transform,
        dateChanging: true,
      );
      expect(r.$1, 2, reason: '旧实现算成 0 并直接退出，优先级一条都没生效');
      expect(r.$2, 0);
      expect(r.$3, 2);
      expect(r.$4, 0);
    });

    test('全部无截止任务 + 改期：0 项更新，原因明确指向无截止日期', () {
      final targets = [mk('a'), mk('b')];
      final r = BatchEditSheet.previewChanges(
        targets,
        (t) => t.copyWith(),
        dateChanging: true,
      );
      expect(r.$1, 0);
      expect(r.$4, 2);
      final reason = BatchEditSheet.noChangeReason(
        total: 2,
        dateChanging: true,
        otherDims: false,
        dateSkipped: r.$3,
        noDueSkipped: r.$4,
      );
      expect(reason, contains('无截止日期'));
      expect(reason, isNot(contains('已是目标状态')));
    });

    test('已是目标优先级 / 未选任何维度：分别给出不同原因', () {
      final targets = [mk('a', priority: Priority.high)];
      final r = BatchEditSheet.previewChanges(
        targets,
        (t) => t.copyWith(priority: Priority.high),
        dateChanging: false,
      );
      expect(r.$1, 0);
      expect(
        BatchEditSheet.noChangeReason(
          total: 1,
          dateChanging: false,
          otherDims: true,
          dateSkipped: 0,
          noDueSkipped: 0,
        ),
        '所选项已是目标状态',
      );
      expect(
        BatchEditSheet.noChangeReason(
          total: 1,
          dateChanging: false,
          otherDims: false,
          dateSkipped: 0,
          noDueSkipped: 0,
        ),
        '未选择任何要修改的维度',
      );
    });

    testWidgets('弹层交互：全重复 + 明天 + 高，优先级生效且日期不变', (tester) async {
      final tomorrow = addCalendarDays(DateTime.now(), 1);
      final p = (await tester.runAsync(() => buildWith([
            mk('a',
                title: 'A', due: DateTime(2026, 12, 1, 9), repeat: RepeatType.daily),
            mk('b',
                title: 'B', due: DateTime(2026, 12, 2, 9), repeat: RepeatType.daily),
          ])))!;
      BatchEditResult? result;
      await tester.pumpWidget(
        // Provider 必须放在 MaterialApp 之外：bottom sheet 是独立 Route，
        // 放在 home 里时新 Route 读不到它（Provider 作用域不跨路由）。
        ChangeNotifierProvider<TaskProvider>.value(
          value: p,
          child: MaterialApp(
            theme: lightTheme,
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async =>
                      result = await BatchEditSheet.show(ctx, ['a', 'b']),
                  child: const Text('打开批量编辑'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开批量编辑'));
      // 弹层内有 SingleChildScrollView / 消息 host，pumpAndSettle 在测试环境
      // 会因持续重排无法收敛；用定时 pump 推进动画帧即可。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('明天'));
      await tester.pump();
      await tester.tap(find.text('高'));
      await tester.pump();
      await tester.ensureVisible(find.text('应用'));
      await tester.pump();
      await tester.tap(find.text('应用'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('确认批量编辑？'), findsOneWidget);
      expect(find.textContaining('将更新 2 项'), findsOneWidget);
      // P3-3（v3.2.3 审计）：日期跳过现作为「无变化」的子集 / 独立补充说明，
      // 旧断言编码的「；N 条重复任务的日期不改动」口径已被取消。
      expect(find.textContaining('2 条重复任务的日期未改动'), findsOneWidget);
      expect(find.textContaining('其它已选字段照常生效'), findsOneWidget);
      await tester.tap(find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('应用'),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(result, isNotNull);
      expect(result!.count, 2);
      expect(result!.dateSkipped, 2);
      expect(p.byId('a')!.priority, Priority.high);
      expect(p.byId('b')!.priority, Priority.high);
      expect(p.byId('a')!.dueDate, DateTime(2026, 12, 1, 9));
      expect(p.byId('b')!.dueDate, DateTime(2026, 12, 2, 9));
      expect(p.byId('a')!.dueDate, isNot(tomorrow));
    });

    testWidgets('弹层交互：全无截止 + 今天，直接退出并给出无截止原因', (tester) async {
      final p = (await tester.runAsync(
          () => buildWith([mk('a'), mk('b')])))!;
      BatchEditResult? result;
      await tester.pumpWidget(
        // Provider 必须放在 MaterialApp 之外：bottom sheet 是独立 Route，
        // 放在 home 里时新 Route 读不到它（Provider 作用域不跨路由）。
        ChangeNotifierProvider<TaskProvider>.value(
          value: p,
          child: MaterialApp(
            theme: lightTheme,
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async =>
                      result = await BatchEditSheet.show(ctx, ['a', 'b']),
                  child: const Text('打开批量编辑'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开批量编辑'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('今天'));
      await tester.pump();
      await tester.ensureVisible(find.text('应用'));
      await tester.pump();
      await tester.tap(find.text('应用'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('确认批量编辑？'), findsNothing);
      expect(result, isNotNull);
      expect(result!.count, 0);
      expect(result!.noDueSkipped, 2);
      expect(result!.noChangeReason, contains('无截止日期'));
    });
  });

  // ═════════════ N2-P3-1 今日三件批量恢复 ═════════════
  group('N2-P3-1 今日三件批量恢复', () {
    test('批量删除 3 条 → 补选 3 条 → 整批撤销：挤出全部 3 条并逐条提示', () async {
      final p = await buildWith([
        mk('A', title: 'A'),
        mk('B', title: 'B'),
        mk('C', title: 'C'),
        mk('D', title: 'D'),
        mk('E', title: 'E'),
        mk('F', title: 'F'),
      ]);
      await p.setTodayMit(['A', 'B', 'C']);
      final (batchId, removed) = await p.deleteTasksAs(['A', 'B', 'C']);
      expect(batchId, greaterThan(0));
      expect(removed.length, 3);
      await p.setTodayMit(['D', 'E', 'F']);
      expect(p.todayMit, ['D', 'E', 'F']);

      final r = await p.undoDelete(batchId);
      expect(r.applied, isTrue);
      // 恢复的 3 条回到前部，补选的 3 条全部让位——读取层不再靠 take(3) 静默截断。
      expect(p.todayMit, ['A', 'B', 'C']);
      final note = p.takeMitEvictionNote();
      expect(note, isNotNull);
      for (final title in ['D', 'E', 'F']) {
        expect(note, contains(title), reason: '$title 被挤出必须有提示');
      }
      expect(p.takeMitEvictionNote(), isNull);
    });
  });

  // ═════════════ N2-P3-2 / N2-P3-5 重复任务「仅此一次改期」 ═════════════
  group('N2-P3-2 / N2-P3-5 副本区间与失败回滚', () {
    test('只有 startDate 没有 dueDate：副本 start 落在目标日同一时分，跨度 ≤ 1 天', () async {
      final now = DateTime.now();
      final origDay = DateTime(now.year, now.month, now.day);
      final target = addCalendarDays(origDay, 1);
      final startDay = addCalendarDays(origDay, -8);
      final p = await buildWith([
        mk('1',
            start: DateTime(startDay.year, startDay.month, startDay.day, 14),
            repeat: RepeatType.daily,
            repeatMinute: 7 * 60,
            skipDates: [Task.ymdKey(target)]),
      ]);
      final r = await p.rescheduleOnceOccurrence('1', target, origDay: origDay);
      final copy = r.copy!;
      expect(copy.startDate, DateTime(target.year, target.month, target.day, 14),
          reason: '旧实现按 startDate − 今天 平移，得到 8 天前的巨型区间（探针 B）');
      expect(copy.dueDate, DateTime(target.year, target.month, target.day, 15));
      expect(calendarDaysBetween(copy.startDate!, copy.dueDate!), 0);
      expect(copy.hasInvalidTimeRange, isFalse);
    });

    test('副本写盘失败：回滚 skip 且恢复当天的完成态', () async {
      final now = DateTime.now();
      final origDay = DateTime(now.year, now.month, now.day);
      final target = addCalendarDays(origDay, 1);
      final ymd = Task.ymdKey(origDay);
      final completedAt = now;
      final p = await buildWith([
        mk('1',
            title: '今天已完成',
            due: DateTime(origDay.year, origDay.month, origDay.day, 9),
            status: TaskStatus.done,
            completedAt: completedAt,
            repeat: RepeatType.daily,
            repeatMinute: 9 * 60,
            doneDates: [ymd],
            skipDates: [Task.ymdKey(target)]),
      ]);
      p.forceRescheduleCopyFailForTest = true;
      final r = await p.rescheduleOnceOccurrence('1', target, origDay: origDay);

      expect(r.copyFailed, isTrue);
      final src = p.byId('1')!;
      expect(src.skipDates, isNot(contains(ymd)), reason: 'skip 必须回滚');
      expect(src.status, TaskStatus.done);
      expect(src.completedAt, completedAt);
      expect(src.doneDates, contains(ymd),
          reason: '旧实现只 unskip，不恢复 _clearDoneFor 清掉的完成记录');
    });
  });

  // ═════════════ N2-P3-3 习惯回填落盘 ═════════════
  group('N2-P3-3 存量打卡快照回填落盘', () {
    test('dbLoadFailed → retryLoad 成功后，回填产物进入数据库', () async {
      final yesterday = addCalendarDays(DateTime.now(), -1);
      final hp0 = HabitProvider();
      await hp0.load();
      await hp0.addHabit(
        title: '喝水',
        emoji: '💧',
        colorValue: 0xFF0061A4,
        weekdays: const [],
        dailyTarget: 8,
      );
      final habit = hp0.activeHabits.single;
      await LocalDatabase.instance.replaceCheckIns([
        CheckIn.forDay(habit.id, yesterday, value: 8),
      ]);
      expect(
        (await LocalDatabase.instance.loadCheckIns()).single.targetAtWrite,
        isNull,
        reason: '构造的是旧版本无快照记录',
      );

      final hp = HabitProvider();
      hp.markDbLoadFailedForTest();
      expect(hp.dbLoadFailed, isTrue);
      expect(await hp.retryLoad(), isTrue);
      final persisted = (await LocalDatabase.instance.loadCheckIns()).single;
      expect(persisted.targetAtWrite, 8,
          reason: '旧实现在回填之后才解除安全模式，_persistCheckIns 直接早退');

      final hp2 = HabitProvider();
      await hp2.load();
      expect(
        (await LocalDatabase.instance.loadCheckIns()).single.targetAtWrite,
        8,
        reason: '重启后仍应保有快照',
      );
    });
  });

  // ═════════════ N2-P3-4 回收站 cutoff ═════════════
  group('N2-P3-4 回收站 cutoff 日历口径', () {
    test('date-only 边界：删除日 == 今天 − N 即报超期（与自动清理同口径）', () {
      final now = DateTime(2026, 11, 28, 10);
      final cutoffDay = addCalendarDays(DateTime(2026, 11, 28), -30);
      final onCutoff = mk(
        'old',
        title: '边界条目',
        deletedAt: DateTime(cutoffDay.year, cutoffDay.month, cutoffDay.day, 23),
      );
      final report = DataHealthService.scan(
        tasks: const [],
        trash: [onCutoff],
        existingAttachmentKeys: const {},
        trashRetentionDays: 30,
        now: now,
      );
      expect(report.countOf(DataHealthIssueType.staleTrash), 1,
          reason: '旧实现按 now − 30×24h 精确比较，23:00 晚于 10:00 被漏报');
      expect(
        report.issues
            .firstWhere((i) => i.type == DataHealthIssueType.staleTrash)
            .detail,
        contains('已存放 30 天'),
      );
    });
  });

  // ═════════════ N2-P3-6 应用锁豁免返回值 ═════════════
  group('N2-P3-6 分享结果如实裁决豁免', () {
    test('share 返回 dismissed（非 success）时清除豁免', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(shareCh, (call) async => '');
      AppLockProvider.markExternalActivity();
      expect(AppLockProvider.hasExternalActivityExemption, isTrue);
      await DataIo.shareImageBytes(Uint8List.fromList([1, 2, 3]));
      expect(AppLockProvider.hasExternalActivityExemption, isFalse);
    });

    test('share 返回 success 时保留一次豁免', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(shareCh, (call) async => 'shared');
      AppLockProvider.clearExternalActivity();
      await DataIo.shareImageBytes(Uint8List.fromList([1, 2, 3]));
      expect(AppLockProvider.hasExternalActivityExemption, isTrue);
    });
  });

  // ═════════════ U-4 晚简报完成口径 ═════════════
  group('U-4 晚简报完成口径单一真源', () {
    test('重复任务只有 doneDates 也计入「今日完成」', () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final p = await buildWith([
        mk('repeat-done',
            due: today,
            repeat: RepeatType.daily,
            doneDates: [Task.ymdKey(today)]),
      ]);
      final hp = HabitProvider();
      await hp.load();
      final brief = buildEveningBriefFromState(
        p,
        FocusProvider(),
        hp,
        forDay: today,
      );
      expect(brief.lines.first, '今日完成任务：1 个',
          reason: '旧实现直读 done && completedAt，重复任务的 doneDates 被漏掉');
    });
  });
}

class _FakePathProvider extends PathProviderPlatform {
  final String docsPath;
  _FakePathProvider(this.docsPath);

  @override
  Future<String?> getApplicationDocumentsPath() async => docsPath;

  @override
  Future<String?> getTemporaryPath() async => docsPath;
}
