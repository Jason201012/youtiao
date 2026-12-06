import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/models/period_review.dart';
import 'package:todolist/models/review.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/models/task_event.dart';
import 'package:todolist/models/today.dart';
import 'package:todolist/screens/calendar_screen.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/services/update_checker.dart';
import 'package:todolist/services/update_policy.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/batch_edit_sheet.dart';
import 'package:todolist/widgets/period_review_card.dart';
import 'package:todolist/widgets/review_card.dart';
import 'package:todolist/widgets/stat_card.dart';
import 'package:todolist/widgets/today_card.dart';
import 'package:todolist/widgets/update_dialog.dart';

import 'test_helpers.dart';

/// v3.2.5 审计报告修复轮回归测试（2026-12-06）。
///
/// 覆盖本轮 6 项新发现：
/// - P2-1 周报 / 月报指标卡大字体溢出（固定 1.7 宽高比 + GridView 紧约束）；
/// - P2-2 无截止计数与「无变化」不再有子集关系导致的文案条数倒挂；
/// - P3-1 非重复任务 + doneDates 今天的完成态晋升（Dart 侧，原生侧见
///   MidnightResetReceiver / TodayWidgetProvider 同轮改动）；
/// - P3-2 tasksDueOn 历史回填下界、仅开始时间的日历时间标签；
/// - P3-3 TodayCard 标题行大字体横向溢出；
/// - P3-4 更新弹窗「无法应用内更新」前置状态在正式路径可达。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useMemoryDatabase();

  const notifCh = MethodChannel('dexterous.com/flutter/local_notifications');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(notifCh, (call) async => null);

  setUp(() async {
    LocalDatabase.resetMemoryForTest();
    SharedPreferencesStorePlatform.instance =
        InMemorySharedPreferencesStore.empty();
    // SharedPreferences 是进程内单例，换 store 不清缓存。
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
    DateTime? due,
    DateTime? start,
    TaskStatus status = TaskStatus.todo,
    RepeatType repeat = RepeatType.none,
    int? repeatMinute,
    List<int> repeatWeekdays = const [],
    List<String> skipDates = const [],
    List<String> doneDates = const [],
    Priority priority = Priority.medium,
    DateTime? completedAt,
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
        repeatWeekdays: repeatWeekdays,
        skipDates: skipDates,
        doneDates: doneDates,
      );

  // ── P2-1 周报 / 月报指标卡 ───────────────────────────────────────
  group('P2-1 周报 / 月报指标卡大字体', () {
    WeeklyReview weekly() => WeeklyReview(
          weekStart: DateTime(2026, 12, 1),
          weekEnd: DateTime(2026, 12, 7),
          completedCount: 12,
          focusSec: 3600,
          pomodoroCount: 3,
          habitRate: 0.8,
          habitExpected: 20,
          habitDone: 16,
          trend: const [1, 2, 3, 4, 5, 6, 7],
          lastTrend: const [1, 1, 1, 1, 1, 1, 1],
          weekDates: List<DateTime>.generate(7, (i) => DateTime(2026, 12, 1 + i)),
          categoryProgress: const {},
          focusTop: const [],
          habits: const [],
        );

    PeriodReview period() => PeriodReview(
          period: ReviewPeriod.month,
          start: DateTime(2026, 12, 1),
          end: DateTime(2026, 12, 31),
          completedCount: 42,
          prevCompletedCount: 40,
          focusSec: 7200,
          prevFocusSec: 6000,
          pomodoroCount: 9,
          focusInterruptCount: 3,
          focusSessionCount: 20,
          habitRate: 0.75,
          habitExpected: 60,
          habitDone: 45,
          buckets: List<int>.filled(31, 1),
          bucketLabels: List<String>.generate(31, (i) => '${i + 1}'),
          activeDays: 20,
          totalDays: 31,
          bestBucketIndex: 3,
          bestBucketCount: 5,
          categoryCount: const {},
          focusTop: const [],
          focusByCategory: const {},
          focusUntrackedSec: 0,
          habits: const [],
        );

    Future<void> pumpNarrow(WidgetTester tester, Widget child) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 320,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: ReviewSection(child: child),
                ),
              ),
            ),
          ),
        ),
      ));
    }

    testWidgets('WeeklyMetrics：320dp / textScale 2.0 无溢出，4 卡等高且随字号变高',
        (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await pumpNarrow(tester, WeeklyMetrics(weekly()));
      expect(tester.takeException(), isNull,
          reason: '旧实现 fixed childAspectRatio 1.7 → GridView 紧约束压出 RenderFlex');
      final cards = find.byType(StatCard);
      expect(cards, findsNWidgets(4));
      final h0 = tester.getSize(cards.at(0)).height;
      for (var i = 1; i < 4; i++) {
        expect(tester.getSize(cards.at(i)).height, h0, reason: '4 卡必须等高');
      }
      expect(h0, greaterThan(76),
          reason: '大字体下格子必须变高；被压回固定高度即溢出');
      expect(find.text('12'), findsOneWidget);
    });

    testWidgets('PeriodMetrics：320dp / textScale 2.0 无溢出', (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await pumpNarrow(tester, PeriodMetrics(period()));
      expect(tester.takeException(), isNull);
      final cards = find.byType(StatCard);
      expect(cards, findsNWidgets(4));
      final h0 = tester.getSize(cards.at(0)).height;
      expect(h0, greaterThan(76));
      for (var i = 1; i < 4; i++) {
        expect(tester.getSize(cards.at(i)).height, h0);
      }
    });

    testWidgets('gridCellExtent：默认字号沿用旧宽高比，大字体取内容下界',
        (tester) async {
      Future<void> pumpWith(double scale, void Function(BuildContext) onCtx) async {
        await tester.pumpWidget(MediaQuery(
          data: MediaQueryData.fromView(tester.view)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: MaterialApp(
            theme: lightTheme,
            home: Builder(builder: (ctx) {
              onCtx(ctx);
              return const SizedBox();
            }),
          ),
        ));
      }

      double? base;
      await pumpWith(1.0, (ctx) {
        base = StatCard.gridCellExtent(ctx, 140);
      });
      expect(base, closeTo(140 / 1.7, 0.01), reason: '默认字号不得改变旧布局');

      double? large;
      await pumpWith(2.0, (ctx) {
        large = StatCard.gridCellExtent(ctx, 110);
      });
      expect(large, greaterThanOrEqualTo(76 * 2 + 24),
          reason: '大字体至少给到 StatCard 自身的 minHeight');
    });
  });

  // ── P2-2 批量编辑计数文案 ───────────────────────────────────────
  group('P2-2 无截止计数与「无变化」', () {
    test('混合场景：1 条会被更新 + 1 条已是目标状态，计数与文案都不倒挂', () {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final targets = [
        // A：无截止 + 低优先级 → 会被更新
        mk('a', priority: Priority.low),
        // B：无截止 + 已是高优先级 → 完全无变化
        mk('b', priority: Priority.high),
      ];
      Task transform(Task t) {
        var nt = BatchEditSheet.applyDueChange(
          t,
          mode: BatchDueMode.tomorrow,
          today: today,
        );
        return nt.copyWith(priority: Priority.high);
      }

      final preview =
          BatchEditSheet.previewChanges(targets, transform, dateChanging: true);
      final willUpdate = preview.$1;
      final unchanged = preview.$2;
      final noDueTotal = preview.$4;
      final noDueUnchanged = preview.$6;
      final noDueUpdated = preview.$7;

      expect(willUpdate, 1);
      expect(unchanged, 1);
      expect(willUpdate + unchanged, targets.length);
      expect(noDueTotal, 2);
      expect(noDueUpdated, 1);
      expect(noDueUnchanged, 1);
      expect(noDueUpdated, lessThanOrEqualTo(willUpdate),
          reason: '「其中 N 条」不得大于其父项');
      expect(noDueUnchanged, lessThanOrEqualTo(unchanged));
      expect(noDueUnchanged + noDueUpdated, noDueTotal);

      final confirm = BatchEditSheet.confirmationMessage(
        count: targets.length,
        willUpdate: willUpdate,
        unchanged: unchanged,
        dateSkipped: preview.$3,
        dateSkippedUnchanged: preview.$5,
        noDueUnchanged: noDueUnchanged,
        noDueUpdated: noDueUpdated,
        otherDims: true,
        plusDays: false,
      );
      // 旧文案：「无变化 1 项（其中 2 条无截止日期…）」——条数相加超过所选 2 条。
      expect(confirm, contains('将更新 1 项（其中 1 条无截止日期，未设置日期）'));
      expect(confirm, contains('无变化 1 项（其中 1 条无截止日期且其它所选字段无变化）'));
      expect(confirm, isNot(contains('无变化 1 项（其中 2 条')));

      final success = BatchEditSheet.successMessage(
        count: willUpdate,
        dateSkipped: preview.$3,
        noDueUpdated: noDueUpdated,
      );
      // 旧文案：「已更新 1 条任务；2 条无截止任务未设置日期」——像一共 3 条。
      expect(success, '已更新 1 条任务（其中 1 条无截止日期，未设置日期）');
      expect(success, isNot(contains('2 条')));
    });
  });

  // ── P3-1 非重复任务完成态 ───────────────────────────────────────
  group('P3-1 非重复任务 + doneDates 今天', () {
    test('晋升为 done：行勾选 / isDoneOn / todayCompleted / isTaskCompletedOn 四口径一致',
        () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final yesterday = today.subtract(const Duration(days: 1));
      final p = await buildWith([
        // 预打卡 / 备份恢复带来的一次性任务：doneDates 含今天，status 仍 todo。
        mk('n',
            due: today.add(const Duration(hours: 9)),
            doneDates: [Task.ymdKey(today)]),
        // 昨天完成的一次性任务：不得被误重置，也不得被误晋升到今天。
        mk('y',
            due: yesterday.add(const Duration(hours: 9)),
            status: TaskStatus.done,
            completedAt: yesterday.add(const Duration(hours: 10))),
      ]);
      await p.checkDailyReset();

      final n = p.byId('n')!;
      expect(n.done, isTrue,
          reason: '旧实现 `if (!t.isRepeating) continue;` 把一次性任务排除在晋升之外');
      expect(n.isDoneOn(today), isTrue);
      expect(isTaskCompletedOn(n, today), isTrue);
      expect(n.completedAt, isNotNull);
      expect(p.todayCompleted, greaterThanOrEqualTo(1));

      final y = p.byId('y')!;
      expect(y.done, isTrue, reason: '一次性任务没有下一个循环日，不得被重置');
      expect(y.isDoneOn(today), isFalse, reason: '昨天的完成不能算成今天');
    });
  });

  // ── P3-2 日历回填下界与仅开始时间 ───────────────────────────────
  group('P3-2 日历回填下界与仅开始时间', () {
    test('清除截止的每日重复任务：今天 / 未来出现，历史日期不再回填', () async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final src = mk('r',
          due: today.add(const Duration(hours: 9)),
          repeat: RepeatType.daily,
          repeatMinute: 9 * 60);
      final cleared = BatchEditSheet.applyDueChange(
        src,
        mode: BatchDueMode.clear,
        today: today,
      );
      expect(cleared.dueDate, isNull);
      final p = await buildWith([cleared]);

      expect(p.tasksDueOn(today).map((t) => t.id), contains('r'));
      expect(
          p.tasksDueOn(today.add(const Duration(days: 1))).map((t) => t.id),
          contains('r'));
      // P3-2：旧实现在 today − 30 也返回（daily 规则对任意日期恒真），
      // 把历史月的每一天都填满并重算计划占时。
      expect(
          p.tasksDueOn(today.subtract(const Duration(days: 30)))
              .map((t) => t.id),
          isNot(contains('r')),
          reason: '清除截止后不应回填到创建之前的历史月份');
    });

    test('仅开始时间的重复任务：日历时间标签显示开始时刻', () {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final startOnly = mk(
        's',
        start: DateTime(today.year, today.month, today.day, 14, 0),
        repeat: RepeatType.daily,
      );
      expect(calendarChipTimeLabel(startOnly), '14:00 起',
          reason: '旧实现只读 dueDate，仅开始时间的任务条时间标签为空');

      // 回归护栏：纯日期形态（23:59 = 当天截止）仍不带时刻。
      final pureDate = mk('d', due: DateTime(today.year, today.month, today.day, 23, 59));
      expect(calendarChipTimeLabel(pureDate), isEmpty);

      // 带时刻的截止仍显示截止时刻（不受新分支影响）。
      final timed = mk('t', due: DateTime(today.year, today.month, today.day, 18, 30));
      expect(calendarChipTimeLabel(timed), '18:30');
    });
  });

  // ── P3-3 TodayCard 大字体 ──────────────────────────────────────
  group('P3-3 TodayCard 标题行', () {
    TodayAggregate agg() {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      return TodayAggregate(
        date: today,
        pendingTasks: const [],
        completedToday: 3,
        todoCount: 3,
        focusMinutes: 85,
        pomodoroCount: 2,
        focusGoalMinutes: 120,
        sessions: const <FocusSession>[],
        habits: const <TodayHabitStatus>[],
      );
    }

    Future<void> pumpAt(WidgetTester tester, double scale) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData.fromView(tester.view)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: MaterialApp(
          theme: lightTheme,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 320,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: TodayCard(today: agg()),
                ),
              ),
            ),
          ),
        ),
      ));
    }

    testWidgets('320dp / textScale 1.3 不横向溢出', (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await pumpAt(tester, 1.3);
      expect(tester.takeException(), isNull);
      expect(find.text('查看今日安排'), findsOneWidget);
    });

    testWidgets('320dp / textScale 2.0 不横向溢出（入口换行而不是被裁切）',
        (tester) async {
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await pumpAt(tester, 2.0);
      expect(tester.takeException(), isNull);
      expect(find.text('查看今日安排'), findsOneWidget);
      expect(find.text('今日'), findsOneWidget);
    });
  });

  // ── P3-4 更新弹窗前置状态可达 ───────────────────────────────────
  group('P3-4 更新弹窗前置状态', () {
    testWidgets('无 apkUrl：入口按钮为「手动下载」且能走到「无法应用内更新」说明页',
        (tester) async {
      final info = UpdateInfo(
        tagName: 'v3.2.6',
        version: '3.2.6',
        apkUrl: null,
        releaseUrl: UpdatePolicy.currentReleaseTagUrl('v3.2.6'),
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () => UpdateDialog.show(ctx, info),
              child: const Text('打开更新弹窗'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开更新弹窗'));
      await tester.pumpAndSettle();
      expect(find.text('手动下载'), findsOneWidget);
      expect(find.text('立即更新'), findsNothing);

      await tester.tap(find.text('手动下载'));
      await tester.pumpAndSettle();
      // P3-4：旧实现直接外跳浏览器，用户看不到任何原因；现在前置状态在正式路径可达。
      expect(find.text('无法应用内更新'), findsOneWidget);
      expect(find.textContaining('未发起下载'), findsOneWidget);
      expect(find.text('浏览器下载'), findsOneWidget);
    });
  });
}
