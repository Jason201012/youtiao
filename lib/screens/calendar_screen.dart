import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';
import 'package:provider/provider.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/schedule_advisor.dart' show kDefaultEstimateMinutes;
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/services/lunar_calendar.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/theme/tokens.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/top_app_bar.dart';
import 'package:todolist/widgets/command_palette_button.dart';
import 'package:todolist/widgets/focus_chart.dart';
import 'package:todolist/widgets/past_due_guard.dart';
// U2-3（v2.9.5 审计）：拖拽改期复用统一撤销条（10 秒 + 超时提示），与逾期顺延同口径。
import 'package:todolist/widgets/undo_snack_bar.dart';
import 'package:todolist/widgets/task_toggle_undo.dart';
// T2-1（v2.9.2 功能增强）：日历格长按直达新建任务（复用 TaskSheet 草稿预填）。
import 'package:todolist/widgets/new_task_sheet.dart';
// U2-4（v2.9.1 审计）：日历日期弹层里的任务行可点进任务详情页。
import 'package:todolist/screens/task_detail_screen.dart';
// P2-3（v3.2.7 审计）：日期弹层挂 SheetMessageHost——撤销条 / 失败提示此前
// 挂在被弹层整块盖住的根 Scaffold 上，用户看不到也点不到。
import 'package:todolist/widgets/sheet_message.dart';

/// 任务日历（月 / 周视图）：
/// - 按任务到期日（dueDate）排布，月视图每格显示当天到期任务，周视图为 7 天列；
/// - 支持长按任务拖拽到目标日期改期（DragTarget + LongPressDraggable）；
/// - 保留完成数热力底色作为装饰（GitHub 贡献图风格），点击日期查看当天明细并可勾选完成。
class CalendarScreen extends StatefulWidget {
  const CalendarScreen({super.key});

  /// U2-3（v2.9.6 审计）：MainScaffold 切到日历 Tab 时调用，通知 State
  /// 「若不在本月则回本月」（保活后 initState 不再随切换执行，见 State 内注释）。
  static void notifyTodaySeen() => _CalendarScreenState.bumpTodaySignal();

  @override
  State<CalendarScreen> createState() => _CalendarScreenState();
}

class _CalendarScreenState extends State<CalendarScreen> {
  late DateTime _focused; // 月视图锚点（当月 1 号）
  late DateTime _viewDate; // 周视图锚点（所在周的某天）
  String _view = 'month'; // 'month' | 'week'
  DateTime? _timelineDay; // 周视图专注时段面板所选日期（null = 今天）

  /// U2-3（v2.9.6 审计）：Tab 保活后 [initState] 不再随切换执行，「进入日历
  /// 自动落在今天所在月份」的旧行为静默失效——翻到几个月前后切走再切回，
  /// 仍停在旧月份，用户可能以为「任务没刷新」。MainScaffold 切到日历 Tab 时
  /// 经 [CalendarScreen.notifyTodaySeen] 触发本信号，State 自行判断是否回
  /// 本月（已在本月则无感）。
  static final ValueNotifier<int> _todaySignal = ValueNotifier<int>(0);

  static void bumpTodaySignal() => _todaySignal.value++;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _focused = DateTime(now.year, now.month, 1);
    _viewDate = now;
    _todaySignal.addListener(_onTodaySignal);
  }

  @override
  void dispose() {
    _todaySignal.removeListener(_onTodaySignal);
    super.dispose();
  }

  void _onTodaySignal() {
    final now = DateTime.now();
    // 仅当不在本月时回跳：用户停在本月（只是周视图翻到了别的周）不受打扰。
    if (_focused.year != now.year || _focused.month != now.month) {
      _goToday();
    }
  }


  void _shiftMonth(int delta) =>
      setState(() => _focused = DateTime(_focused.year, _focused.month + delta, 1));

  /// U19：一键回到「今天」所在月份（翻了很久的月历找不回来时的出路）。
  void _goToday() {
    final now = DateTime.now();
    final target = DateTime(now.year, now.month, 1);
    // 若已在该月（或今天是该月 1 号即聚焦本月）无需重设。
    if (_focused.year == target.year && _focused.month == target.month) return;
    setState(() {
      _focused = target;
      _viewDate = now;
    });
  }

  // P3-2（v3.2.1 审计）：日历日加减（DST 地区翻周不会移位一天）。
  void _shiftWeek(int delta) =>
      setState(() => _viewDate = addCalendarDays(_viewDate, 7 * delta));

  /// 把任务改期到 newDate（保留原时分），并提示。
  ///
  /// P3-1（v2.8.8 审计）：此前直接 `updateTask(copyWith(dueDate))`、无任何判定，
  /// 是 v2.8.4「同一件事的提示口径统一」里唯一漏网的入口——用户可静默把任务拖到
  /// 昨天/上周，改完后任务立刻以「逾期」身份出现且没有任何提醒。现接入统一守卫
  /// [PastDueGuard]（与新建 / 详情页改期 / 批量改期 / 逾期区顺延同口径）。
  Future<void> _reschedule(Task task, DateTime newDate) async {
    final old = task.dueDate;
    if (old == null) return;
    final newDue =
        DateTime(newDate.year, newDate.month, newDate.day, old.hour, old.minute);
    if (_sameDay(newDue, old)) return; // 拖回原日期不处理

    // 目标「提醒时刻」（dueDate − reminderOffsetMin）已早于当前时刻 → 保存后提醒
    // 永远不会触发，弹框让用户显式确认；取消则终止本次改期、不写库。
    //
    // P2-3（v2.9.1 审计）：判定必须**减去提醒提前量**再比较——旧实现只比截止时刻
    // （注释却声称比的是 `dueDate − reminderOffsetMin`，口径与注释不符）。于是
    // 「截止明日 10:15、提前 30 分钟提醒」的任务，今天 10:00 拖到今天 10:15 时
    // 截止时刻还没过、不弹守卫，保存后提醒时刻 09:45 早已过去 → 静默丢提醒，
    // 与 v2.8.4「同一件事提示口径统一」及 P3-1 的承诺相悖。
    final guardAt = newDue.subtract(Duration(minutes: task.reminderOffsetMin));
    if (guardAt.isBefore(DateTime.now())) {
      final ok = await PastDueGuard.confirm(
        context,
        count: 1,
        detail: '目标日（${DateFormat('M月d日').format(newDue)} '
            '${old.hour.toString().padLeft(2, '0')}:'
            '${old.minute.toString().padLeft(2, '0')}）的提醒时刻'
            '${task.reminderOffsetMin > 0 ? '（提前 ${task.reminderOffsetMin} 分钟）' : ''}'
            '已早于当前时刻，改期后提醒将不会触发。\n\n仍要改期吗？',
      );
      if (!ok) return;
    }
    if (!mounted) return; // 弹框期间本页可能已被销毁

    // U2-3（v2.9.5 审计）：**补撤销**。此前拖拽改期只弹一条 2 秒、无 action 的
    // 「已改期至 X」，与逾期顺延 / 批量顺延的 10 秒撤销口径不对等——拖错一次
    // 只能自己再拖回去，而拖拽的落点精度又远不如点选。
    //
    // N18（v3.0.9 审计）：撤销改走 [taskUndoAction]（widgets/task_toggle_undo.dart）
    // ——原注释称走 [TaskProvider.restoreTaskSnapshot]，该 API 已删除。
    // taskUndoAction 内部按完成前快照整体回滚（restoreTaskSnapshotPersisted：
    // 先撤在途提醒再按快照重排），dueDate 变化应触发的提醒重排由 provider
    // 写路径负责，调用方不必自己记得重排（漏一次就是静默丢提醒）。
    final provider = Provider.of<TaskProvider>(context, listen: false);
    // P2-1（v3.2.0 审计）：时间段任务必须**整体平移**——旧实现只改 dueDate，
    // 同日 14:00–15:00 的任务拖到次日会变成「14:00 昨天 → 15:00 今天」的跨天
    // 区间。统一走 [Task.shiftedToDay]（日历日差，DST 安全，起止时分原样保留）。
    final updated = task.shiftedToDay(newDue);
    // P2-2（v3.0.7 审计）：updateTask 透传落盘结果——失败弹提示（内存改期
    // 已生效、全量写自愈），撤销横幅照常给。
    final ok = await provider.updateTask(updated);
    // U3-5 / L16（v3.0.8 审计）：await 后统一先判 mounted 再做后续——旧实现
    // 仅在失败分支检查，成功路径紧接着对（可能已销毁的）context 调
    // showUndoSnackBar → ScaffoldMessenger.of 触发
    // 「Looking up a deactivated widget's ancestor is unsafe」。
    if (!mounted) return;
    if (!ok) {
      if (provider.byId(task.id) == null) {
        showTaskMissingHint(context);
      } else {
        showTaskPersistFailedHint(context, provider: provider);
      }
    }
    showUndoSnackBar(
      context,
      content: undoContent('已改期至 ${DateFormat('M月d日').format(newDue)}'),
      // P2-2（v2.9.6 审计）：撤销返回值曾表示「是否生效」（任务已删除时
      // false），由唯一实现统一提示「撤销已失效」。
      // P2-2②（v3.0.7 审计）：撤销走 taskUndoAction 三分支（落盘语义，
      // 落盘失败不再误报「撤销已失效」；已删除的快照 API「存在语义」恒返
      // true 会把失败当成功——该 API 已于 U3-4（v3.0.8）删除）。
      onUndo: taskUndoAction(context, provider, [task]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final base = isDark ? AppColors.darkAccent : AppColors.lightPrimary;
    final onBg = Theme.of(context).colorScheme.onBackground;
    final provider = Provider.of<TaskProvider>(context);
    final today =
        DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day);

    return Column(
      children: [
        const TopAppBar(
          title: '日历',
          // U4：命令面板移动端入口。
          actions: [CommandPaletteButton(currentIndex: 2)],
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
                AppColors.pagePadX, 8, AppColors.pagePadX, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 概览 + 视图切换
                // P2-4（v3.2.7 审计）：概览文案收进 Flexible——textScale 2.0 时
                // 「连续 N 天」+ 视图切换在 320dp 上横向溢出 52px。
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text('连续 ${provider.currentStreak} 天',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.bold,
                              color: onBg)),
                    ),
                    const SizedBox(width: 8),
                    _buildViewToggle(ext, base),
                  ],
                ),
                const SizedBox(height: AppColors.contentGap),
                if (_view == 'month')
                  _buildMonthCard(provider, base, isDark, onBg, ext, today)
                else
                  _buildWeekView(provider, base, isDark, onBg, ext, today),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildViewToggle(dynamic ext, Color base) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: ext.chip,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          _segBtn('月', _view == 'month', ext, base,
              () => setState(() => _view = 'month')),
          _segBtn('周', _view == 'week', ext, base,
              () => setState(() => _view = 'week')),
        ],
      ),
    );
  }

  Widget _segBtn(
      String label, bool active, dynamic ext, Color base, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
        decoration: BoxDecoration(
          color: active ? base : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: active ? Colors.white : ext.meta)),
      ),
    );
  }

  Widget _buildMonthCard(TaskProvider provider, Color base, bool isDark,
      Color onBg, dynamic ext, DateTime today) {
    final monthCount = provider.completionsInMonthCount(_focused);
    final counts = provider.completionsInMonth(_focused);

    final first = DateTime(_focused.year, _focused.month, 1);
    final daysInMonth = DateTime(_focused.year, _focused.month + 1, 0).day;
    final leading = (first.weekday - 1) % 7;
    final totalCells = leading + daysInMonth;
    final trailing = (7 - (totalCells % 7)) % 7;
    final cells = totalCells + trailing;

    const weekLabels = ['一', '二', '三', '四', '五', '六', '日'];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
      ),
      child: Column(
        children: [
          // 月份导航
          // P2-4（v3.2.7 审计）：月份标题收进 Flexible——textScale 2.0 时
          // 「YYYY年M月 · 完成 N」+ 两个 IconButton 横向溢出 258px。
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              IconButton(
                onPressed: () => _shiftMonth(-1),
                icon: Icon(Symbols.chevron_left, size: 22, color: onBg),
                splashRadius: 18,
                tooltip: '上个月',
              ),
              Flexible(
                child: Text('${_focused.year}年${_focused.month}月 · 完成 $monthCount',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 15, fontWeight: FontWeight.bold, color: onBg)),
              ),
              IconButton(
                onPressed: () => _shiftMonth(1),
                icon: Icon(Symbols.chevron_right, size: 22, color: onBg),
                splashRadius: 18,
                tooltip: '下个月',
              ),
            ],
          ),
          // U19：翻离本月后显示「回到今天」快捷入口（本月内隐藏，避免噪音）。
          if (!(_focused.year == today.year && _focused.month == today.month))
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: _goToday,
                style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10)),
                icon: const Icon(Symbols.today, size: 16),
                label: const Text('回到今天'),
              ),
            ),
          const SizedBox(height: 8),
          // 星期表头
          Row(
            children: [
              for (final w in weekLabels)
                Expanded(
                  child: Center(
                    child: Text(w,
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: ext.meta)),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          // 日期网格
          //
          // P2-4（v3.2.7 审计）：`childAspectRatio: 1.0` 把格子高度钉死为「格宽」，
          // 内部日期数字 / 任务条 / 计划占时全部随系统字号放大 —— textScale 2.0 时
          // 每个「有任务条」的格子纵向溢出 3.3px、横向溢出 19px。v3.2.7 让每日重复
          // 任务铺满未来日期后，从「偶尔一格」变成满屏黄黑条纹。
          // 现改由 [monthCellExtent] 计算格子高度，格内字号按 [kMonthCellMaxScale]
          // 封顶——1/7 屏宽的密集数据格在 2.0 字号下物理上放不下（降字号上限是
          // 表格类密集信息的标准做法，不改变页面其它区域的字号）。
          //
          // P3-4 / U-4（v3.2.8 审计）：旧实现 `raw <= 1 → 直接返回格宽`，把默认字号
          // 短路成「正方形格子」，而默认字号下 2 条任务 + 「+N」+ 计划行实际需要约
          // 88dp（格宽仅 41.7dp）——月格纵向溢出 27px，且 `raw = 1.0 → 1.05` 时高度
          // 从 41.7 直接跳到 88.2（2.1 倍），用户会看到月视图「一屏变两屏」。现在
          // **无条件下按内容与格宽取大**，并按封顶后的实际渲染字号计算，1.0 → 1.2
          // 之间高度连续增长。
          LayoutBuilder(
            builder: (bctx, constraints) {
              final cellWidth = constraints.maxWidth / 7;
              final mq = MediaQuery.of(bctx);
              final capped = mq.textScaler.scale(1) <= kMonthCellMaxScale
                  ? mq
                  : mq.copyWith(
                      textScaler: const TextScaler.linear(kMonthCellMaxScale));
              return MediaQuery(
                data: capped,
                child: GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: cells,
                  itemBuilder: (_, i) => _buildMonthCell(
                      i, leading, daysInMonth, _focused, today, counts, base,
                      isDark, onBg, ext, provider),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 7,
                    mainAxisExtent: monthCellExtent(bctx, cellWidth),
                  ),
                ),
              );
            },
          ),
          const SizedBox(height: 12),
          // 图例
          // P2-4（v3.2.7 审计）：改 Wrap——2.0 字号下「完成越少 + 5 个色块 +
          // 完成越多」在 320dp 上放不进一行。
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6,
            runSpacing: 4,
            children: [
              Text('完成越少', style: TextStyle(fontSize: 11, color: ext.meta)),
              for (int l = 0; l <= 4; l++)
                Container(
                  margin: const EdgeInsets.symmetric(horizontal: 2),
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(
                    color: _heatColor(l, base, isDark),
                    borderRadius: BorderRadius.circular(AppColors.progressRadius),
                  ),
                ),
              const SizedBox(width: 6),
              Text('完成越多', style: TextStyle(fontSize: 11, color: ext.meta)),
            ],
          ),
        ],
      ),
    );
  }
  Widget _buildMonthCell(
    int i,
    int leading,
    int daysInMonth,
    DateTime focused,
    DateTime today,
    Map<DateTime, int> counts,
    Color base,
    bool isDark,
    Color onBg,
    dynamic ext,
    TaskProvider provider,
  ) {
    // 前导/尾随空白格
    if (i < leading || i >= leading + daysInMonth) {
      return const SizedBox.shrink();
    }
    final dayNum = i - leading + 1;
    final date = DateTime(focused.year, focused.month, dayNum);
    final count = counts[date] ?? 0;
    final level = _level(count);
    final isToday = _sameDay(date, today);
    // T2-1/T2-2：当天到期 + 跨天区间覆盖的任务，按 id 去重后统一走
    // [calendarTasksOnDay]（P2-1，v3.2.7 审计：重复 + 跨天任务只算一条）。
    //
    // P3-10（v2.9.9 审计）曾把区间带排在最前，让 take(2) 的截断窗口优先保住
    // 跨天区间带。U-2（v3.2.7 审计）改为「一次性任务优先」——v3.2.7 让带 dueDate
    // 的每日重复任务出现在本月每个未来日，一个「每天」任务就占满每格两个条位，
    // 真实的一次性安排被挤进 `+N`。分区保留原内部顺序（不排序），一次性在前。
    //
    // P3-5（v3.2.8 审计）：旧实现每格独立做 4 次全量扫描 + 4 次排序
    // （calendarTasksOnDay → _dueTasksOn + _spanTasksOn（内含再一次 _dueTasksOn），
    // planMinutesOn → 再来一遍）。改走 [calendarDayOn] 一次取数：任务列表、
    // 到期 / 跨天计数与计划占时同源，42 格从约 168 次/帧降到 42 次/帧。
    final dayData = calendarDayOn(provider, date);
    final orderedTasks = monthCellOrderedTasks(dayData.tasks);
    // T2-1 / P2-8 / P2-9（v2.9.9 审计）：当日「计划占时」合计与列表同源。
    // P2-2（v3.2.8 审计）：完成态按**当天**判定（重复任务读 occurrence），
    // 与任务条 / 弹层勾选框同一口径。
    final planMin = dayData.planMinutes;
    final isFuture = date.isAfter(today);
    // P3-9（v3.1.2 审计）：日格改用 focusSecOn（仅**专注阶段**）——totalSecOn
    // 含休息段，25/5 番茄 4 轮后日历显示 130 分、专注页与周报显示 100 分，
    // 同一天两个口径。P2-4（v3.1.0 审计）已统一专注页 / 报表 / 成就 / 时段
    // 分布，此处补上最后一个漏网面。
    final focusMin =
        (Provider.of<FocusProvider>(context, listen: false).focusSecOn(date) /
                60)
            .round();
    final focusLabel =
        focusMin >= 60 ? '${(focusMin / 60).toStringAsFixed(1)}h' : '${focusMin}分';
    final strong = level >= 3;
    final textColor =
        strong ? Colors.white : (isFuture ? ext.meta.withAlpha(150) : onBg);
    // P0-3：农历 / 节气 / 传统节日标注（纯离线换算；设置项关闭时留空不渲染）。
    final lunar = provider.calendarLunar ? lunarLabelOf(date) : LunarLabel.empty;

    return DragTarget<Task>(
      // 稳定 Key（date-only）：便于自动化测试精确定位某一天的投放目标，
      // 不参与布局与交互逻辑。
      key: ValueKey('cal-month-cell-${date.year}-${date.month}-${date.day}'),
      // P3-2（v2.8.8 审计）：重复任务的 dueDate 只是占位，拖拽改期是「假成功」，
      // 故在投放侧也一并拒绝（兜底：即便有其它来源的拖拽也不放行）。
      onWillAcceptWithDetails: (details) =>
          !details.data.done && !details.data.isRepeating,
      onAcceptWithDetails: (details) => _reschedule(details.data, date),
      builder: (ctx, candidate, rejected) => GestureDetector(
        onTap: () => _openDay(provider, date),
        // T2-1（v2.9.2 功能增强）：长按空档直接建任务（截止日预填为当天）。
        onLongPress: () => _createTaskOn(date),
        child: Container(
          margin: const EdgeInsets.all(2),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: candidate.isNotEmpty
                ? base.withAlpha(70)
                : _heatColor(level, base, isDark),
            borderRadius: BorderRadius.circular(AppColors.progressRadius),
          ),
          // P2-3′（v3.2.9 审计）：今日 / 投放高亮改画在 **foregroundDecoration**。
          //
          // 旧实现用 `decoration.border`：`BoxDecoration.border` 会把子节点再内缩
          // 一个边框宽度，于是「今天」这一格的可用高比其它日期少 2×2dp（360dp
          // 屏上是 85 → 81dp），`MonthCellMetrics` 按实际高算出 `metaRows = 0`，
          // 计划 / 专注 / 「+N」整行被挤掉——用户最关心的一格反而信息最少，而
          // 外层 `monthCellExtent` 是按普通格估高的，两处不同源。
          // 前景装饰只**覆盖绘制**、不参与布局：今日与其它日期的格内可用高完全相同，
          // 边框标记不再需要（也无法）进入高度模型。
          foregroundDecoration: (isToday || candidate.isNotEmpty)
              ? BoxDecoration(
                  borderRadius:
                      BorderRadius.circular(AppColors.progressRadius),
                  border: Border.all(
                      color: base, width: isToday ? 2 : 1.5),
                )
              : null,
          padding: const EdgeInsets.fromLTRB(3, 3, 3, 2),
          // P2-1 / P3-4（v3.2.8 审计）：格内行数由**可用高度**决定，不再由
          // `textScale` 启发式决定。旧实现外层按「1 条任务 + 「+N」+ 计划行」
          // 估算高度、内层却渲染 2 条任务（默认字号），两处不同源 → 默认字号
          // 纵向溢出 27px；这里 [MonthCellMetrics] 用同一组常量算出「放得下几条」，
          // 放不下的行（+N / 专注 / 计划）按优先级让位，永不溢出。
          // FittedBox 只是兜底：字体度量与估算有出入时整体轻微缩小（与
          // [KpiValueText] 的「放不下才降字号」同口径），不会出现黄黑条纹。
          child: LayoutBuilder(builder: (lctx, box) {
            final metrics = MonthCellMetrics(
              height: box.maxHeight,
              scale: monthCellScale(lctx),
            );
            final chipCount = metrics.chipsFit;
            final hidden = orderedTasks.length - chipCount;
            // U-3（v3.2.9 审计）：「+N」**不再占用元信息行**——它挪到日期行右侧
            // （见下方日期 Row）。旧实现 `+N` 与「计划 / 专注」抢同一行且优先级更高：
            // 3 条任务的格子只显示「+1」，当天的「计划 1.5h」被藏起来，同一天的信息
            // 优先级随任务条数翻转（2 条时显示计划、3 条时反而不显示）。
            var metaRows = metrics.metaRows;
            final showFocus = focusMin > 0 && metaRows > 0;
            if (showFocus) metaRows--;
            final showPlan = planMin > 0 && metaRows > 0;
            // P2-1″（v3.3.0 审计）：日期数字 /「+N」都按**自然宽度**渲染，
            // 只让农历（Expanded + 省略号）让位。
            //
            // 旧实现日期数字与农历是两个等权 flex（各分一半剩余宽）：U-3 把
            // 「+N」塞进日期行后它先以非 flex 身份扣掉约 12.8dp，360dp 屏月格
            // 内宽仅 31.7dp → 剩余 16.9dp 平分，日期「19」从 13.8dp 被压成
            // 8.5dp（只剩半个字），411dp 屏也只有 12.1dp，2.0 字号只剩 7.5dp
            // ——任何手机宽度下只要当天任务 >2 条（出现 +N），那一天的日期就
            // 显示不全，日历最基本信息受损。现在：
            //   · 先量出「+N」的自然宽（含 2dp 间距）从格宽里预留，
            //   · 日期数字按自然宽渲染；仅当极端窄格 / 大字号下自然宽仍超出
            //     预算时，由 FittedBox(scaleDown) 兜底降字号（不裁半个字），
            //   · 农历拿到剩余宽度，放不下就省略——它是三者里信息优先级最低的。
            //
            // P3-1‴（v3.3.1 审计）：预算顺序改为「日期自然宽优先，+N 吃剩余」。
            // 上面的顺序只在 +N 为一位数时成立：当天 ≥12 条任务（隐藏 ≥10，
            // `+N` 变两位数）时 +N 自然宽涨到 1.0× 16.0dp / 1.2× 19.1dp，
            // 360dp 2.0× 下日期只剩 7.6dp、320dp 2.0× 只剩 1.9dp（与修复前同级）。
            // 现：
            //   · 日期先拿自然宽（仅当格内宽连「日期 + 两处 2dp 间距」都放不下
            //     时才收缩，由 FittedBox 兜底）；
            //   · +N 只在剩余宽里渲染：放得下保持原样，放不下缩略成「+」并由
            //     FittedBox(scaleDown) 兜底——它是次要信息，不得反过来挤压日期。
            final dateStyle = TextStyle(
                fontSize: 12,
                fontWeight: isToday ? FontWeight.bold : FontWeight.w500,
                color: textColor);
            final plusStyle = TextStyle(fontSize: 9, color: ext.meta);
            // U-1（v3.3.3 审计）：紧凑档「9+」样式（fontSize 8），供 320dp 1.0×
            // 这类 9px 略超剩余宽的窄格使用（实测 9.62×11.0dp，完整不压缩）。
            final compactPlusStyle = TextStyle(fontSize: 8, color: ext.meta);
            final dateText = '$dayNum';
            final plusText = hidden > 0 ? '+$hidden' : '';
            // 行内间距：日期→农历由 `SizedBox(width: 2)` 提供；农历→「+N」的 2dp 由
            // 「+N」前独立的 `SizedBox(width: 2)` 提供（放在 Expanded **外侧**）。
            // U-2（v3.3.4 审计）：农历右间距不能放在 Expanded 内部 Padding——360dp 2.0×
            // 等极窄配置下日期与「+N」自然宽之和几乎吃满格宽，Expanded 实测仅 ~0.4dp，
            // 内部 Padding 会被 deflate 成 0 宽、间距只剩 ~0.4dp。放到 Expanded 外侧并
            // 在预算里显式预留（`hidden > 0` 时 rowGaps=4：左 2dp + 右 2dp）后，无论农历
            // 被压到多窄（甚至 0 宽），农历右缘与「+N」左缘恒有精确 2.0dp 间距。
            // 无「+N」时只预留左 2dp；有「+N」时预留左右两处共 4dp。
            final double rowGaps = hidden > 0 ? 4.0 : 2.0;
            final dateNatural = _singleLineTextWidth(lctx, dateText, dateStyle);
            final dateMaxWidth =
                math.min(dateNatural, math.max(0.0, box.maxWidth - rowGaps));
            final plusMaxWidth = hidden > 0
                ? math.max(0.0, box.maxWidth - rowGaps - dateMaxWidth)
                : 0.0;
            final plusNatural = hidden > 0
                ? _singleLineTextWidth(lctx, plusText, plusStyle)
                : 0.0;
            // U-1（v3.3.5 审计）：放不下完整 +N 时优先保留「≥9 条」数量语义，同时
            // 不回退农历↔「+N」的 2dp 外侧间距，也不挤压日期自然宽。
            // v3.3.5 前一版把「9+」自然宽硬比较作为唯一准入，导致 360dp 2.0×（剩余
            // ~11.2dp < 8px「9+」自然宽 11.45dp）与 320dp 1.0×（剩余 ~8.2dp <
            // 9.62dp）回退为裸「+」，且旧注释仍声称「仍表达 ≥9 条」（自相矛盾）。
            // 现档位（真实 Arial 实测）：
            //   · 完整 +N 放得下 → 原样（411dp 1.0× 为 +10）；
            //   · 9px「9+」自然宽放得下 → 9px「9+」（360dp 1.0×、411dp 2.0×）；
            //   · 8px 紧凑「9+」自然宽放得下，或经 FittedBox 等比微缩后估算渲染高
            //     ≥ 9.0dp → 8px「9+」（360dp 2.0× 微缩进 11.2dp，实测容器高 ~13.6dp）；
            //   · 连微缩高度都 < 9.0dp 的极窄预算（320dp 2.0× 剩余仅 ~5.5dp，强塞
            //     「9+」高度仅 ~6.4dp）→ 回落「+」（FittedBox 后实测高 ~12.5dp）。
            //
            // U-3（v3.3.6 审计）「9.0dp 兜底档」已知取舍留痕（准入阈值 ≠ 设计建议阈值）：
            // - 320dp 1.0× 走的就是 8px「9+」经 FittedBox 微缩的**兜底档**：估算微缩后高
            //   刚过 9.0dp 准入线，实测容器高约 9.4dp（仅高出准入线 ~0.4dp），**低于**
            //   设计建议可读高度 11.5dp（也低于 v3.3.4 矩阵原门槛 10.5dp），字体 glyph
            //   约 6~7dp。启用它是为了在 320dp 小屏 1.0× 下保住「9+」（≥9 条）数量语义、
            //   不退回裸「+」；
            // - 代价：`_singleLineTextSize` 为估算高度，字体度量变化（换中文字体/厂商
            //   字体）时 0.4dp 余量偏小；后续若调整中文字体需复核此档实测高度；
            // - 收口条件：后续若通过农历字号 9→8.5 或日期行间距重排腾出约 2dp 预算，
            //   应把本准入阈值由 9.0 提回 **11.5dp** 设计建议值，并同步收紧
            //   `test/v333_audit_fix_test.dart` 与 `test/v335_audit_fix_test.dart`
            //   中已分离标注的「准入门槛 9.0 / 设计建议门槛 11.5」断言。
            // 所有档位 +N 容器与文字左缘均在外侧 SizedBox(2) 右侧，农历↔「+N」恒为
            // 精确 2.0dp；日期数字保持自然宽优先。
            var plusDisplay = '';
            var plusEffectiveStyle = plusStyle;
            if (hidden > 0) {
              // P2-1（v3.3.8 审计）：档位判定改走顶层纯函数 [monthPlusDecision]
              // （单一真源，可做 1–31 日矩阵守护）。
              final needCompact = hidden >= 10 && plusNatural > plusMaxWidth;
              final compactNatural = needCompact
                  ? _singleLineTextSize(lctx, '9+', compactPlusStyle)
                  : const Size(0, 0);
              final decision = monthPlusDecision(
                hidden: hidden,
                budget: plusMaxWidth,
                fullNatural: plusNatural,
                nineNatural: _singleLineTextWidth(lctx, '9+', plusStyle),
                compactNineNatural: compactNatural.width,
                compactNineHeight: compactNatural.height,
                fullFontSize: plusStyle.fontSize ?? 9,
                compactFontSize: compactPlusStyle.fontSize ?? 8,
                compactFallbackAdmitHeight: 9.0,
              );
              plusDisplay = decision.display;
              plusEffectiveStyle =
                  decision.fontSize == (compactPlusStyle.fontSize ?? 8)
                      ? compactPlusStyle
                      : plusStyle;
            }
            return FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: box.maxWidth,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        // P2-4（v3.2.7 审计）曾用 Flexible 防大字号横向溢出；现由
                        // 上述预算 + FittedBox(scaleDown) 承担同一职责，同时不再
                        // 与农历平分宽度（等权 flex 正是 P2-1″ 的根因）。
                        ConstrainedBox(
                          key: ValueKey(
                              'cal-month-date-${date.year}-${date.month}-${date.day}'),
                          constraints: BoxConstraints(maxWidth: dateMaxWidth),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(dateText,
                                maxLines: 1,
                                softWrap: false,
                                style: dateStyle),
                          ),
                        ),
                        const SizedBox(width: 2),
                        // P0-3：农历小字靠右对齐，格子窄时自动省略，不挤压日期数字。
                        Expanded(
                          child: lunar.text.isEmpty
                              ? const SizedBox.shrink()
                              : Text(
                                  lunar.text,
                                  key: ValueKey(
                                      'cal-month-lunar-${date.year}-${date.month}-${date.day}'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.end,
                                  style: TextStyle(
                                    fontSize: 9,
                                    color: lunar.isFestival
                                        ? (strong
                                            ? Colors.white
                                            : ext.accent)
                                        : textColor.withAlpha(170),
                                  ),
                                ),
                        ),
                        // U-3（v3.2.9 审计）：「+N」移到日期行右侧——日期行恒为
                        // 一行（农历省略），元信息行整行留给「计划 / 专注」。旧实现
                        // 它与计划行抢位且优先，3 条任务时「计划 1.5h」被永久藏起来。
                        // P3-1‴（v3.3.1 审计）：只占日期自然宽之外的剩余宽度，
                        // 放不下时缩略 / 等比缩小，绝不再反过来把日期压成半个字。
                        // U-2（v3.3.4 审计）：左侧 2dp 用 Expanded 外侧独立 SizedBox
                        // 兑现，并在上方 plusMaxWidth 预留（rowGaps=4），确保农历被
                        // 压到极窄时农历与「+N」仍恒有 2dp 间距、不贴死。
                        if (hidden > 0) const SizedBox(width: 2),
                        if (hidden > 0)
                          ConstrainedBox(
                            key: ValueKey(
                                'cal-month-plus-${date.year}-${date.month}-${date.day}'),
                            constraints:
                                BoxConstraints(maxWidth: plusMaxWidth),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerRight,
                              child: Text(plusDisplay,
                                  maxLines: 1,
                                  softWrap: false,
                                  style: plusEffectiveStyle),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    for (final t in orderedTasks.take(chipCount))
                      // P2-3′ / U-1（v3.2.9 审计）：把格宽（已扣内外边距的真实
                      // 可用宽）传给任务条——它用格宽而不是字号决定「能否放下
                      // 时刻标签」，见 [_taskChip] 的 showTime 判据。
                      _taskChip(t, onBg, isDark, ext,
                          dense: true,
                          day: date,
                          denseWidth: box.maxWidth,
                          denseTextScaler: MediaQuery.textScalerOf(lctx)),
                    if (showFocus)
                      Padding(
                        padding: const EdgeInsets.only(top: 1, left: 2),
                        // P2-4（v3.2.7 审计）：行内文案改为 Flexible + 省略号——
                        // 9px 图标 + 无界 Text 在大字号下横向溢出 19px（逐格重复）。
                        child: Row(
                          children: [
                            Icon(Symbols.timer, size: 9, color: ext.meta),
                            const SizedBox(width: 2),
                            Flexible(
                              child: Text(focusLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      TextStyle(fontSize: 10, color: ext.meta)),
                            ),
                          ],
                        ),
                      ),
                    // T2-1：当日计划占时合计（与专注行同款弱化样式，仅有时显示）。
                    if (showPlan)
                      Padding(
                        padding: const EdgeInsets.only(top: 1, left: 2),
                        child: Row(
                          children: [
                            Icon(Symbols.schedule, size: 9, color: ext.meta),
                            const SizedBox(width: 2),
                            Flexible(
                              child: Text(_planLabel(planMin),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      TextStyle(fontSize: 10, color: ext.meta)),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            );
          }),
        ),
      ),
    );
  }

  /// 单个任务条：完成态灰显且不可拖；未完成态可长按拖拽改期。
  ///
  /// [day]：该任务条所在的日期。P2-2（v3.2.7 审计）——旧实现一律读任务级
  /// `task.done`，而日期弹层的勾选框已改读 [Task.isDoneOn]，于是重复任务出现
  /// 两套状态：
  /// ① 今天勾一次 → `markOccurrenceDone(今天)` 同步任务级 `status=done` →
  ///    明天、后天…每条任务条都划删除线，弹层勾选框却是未勾选；
  /// ② 未来日勾选 → 任务级 `done` 保持 false → 该日任务条仍按未完成渲染，
  ///    用户看不到任何完成反馈。
  /// 现按「这一天」判定（见 [calendarChipDoneOn]）：重复任务读该日 occurrence，
  /// 一次性任务仍读任务级 `done`。
  /// [denseWidth]：月格（[dense]）的**真实可用格宽**（已扣格子内外边距）。
  /// 只用于判定「放得下时刻标签」，不参与其它布局。
  Widget _taskChip(Task task, Color onBg, bool isDark, dynamic ext,
      {bool dense = false,
      DateTime? day,
      double? denseWidth,
      TextScaler? denseTextScaler}) {
    final pColor = _priorityColor(task.priority, isDark);
    final done = calendarChipDoneOn(task, day);
    // T2-1 / T2-2（v2.9.2 功能增强）：条上时间标签三态见 [calendarChipTimeLabel]。
    // P3-2（v3.2.5 审计）：计算抽为顶层纯函数，便于直接单测「仅开始时间」分支。
    // U-3（v3.2.7 审计）：跨天 + 重复任务在循环日改显示「当天这次循环」的时刻。
    final String time = calendarChipTimeLabel(task, day: day);
    // U-1（v3.2.9 审计）/ U-1″（v3.3.0 审计）/ U-1‴（v3.3.1 审计）：
    // 月格时刻标签按**实际要渲染的标签宽度**动态判定，而不再用固定阈值 88。
    //
    // 旧实现（88）是按短标签「09:00」约 23.8dp 估算的「还能留约 50dp 标题宽」，
    // 但带预估且未完成的任务条渲染的是区间「09:00-10:00」（9px 下约 50.8dp）：
    // 800dp 平板竖屏内宽 94.6dp 刚好越过 88 → 标题被挤到约 29.8dp（约 3 个
    // 汉字），而 750dp 内宽更小时不显示时刻、标题反而有约 77dp——越过阈值标题
    // 骤降。现在按「内宽 − 标签实际宽 − 条内固定开销 14dp（左右 padding 8 +
    // 边框 2 + 标签前间距 4）≥ 50dp（≥5 个 10px 汉字）」判定：短标签等价于
    // 阈值 88（U-1″ 的平板竖屏命中不回退），长区间标签需内宽 ≥ 约 115dp 才显示。
    final bool showTime;
    if (time.isEmpty) {
      showTime = false;
    } else if (!dense) {
      showTime = true;
    } else if (denseWidth == null) {
      showTime = false;
    } else {
      final timeWidth = _singleLineTextWidth(
          context, time, const TextStyle(fontSize: 9),
          textScaler: denseTextScaler);
      final need = math.max(
          kMonthCellTimeMinInnerWidth,
          timeWidth +
              kMonthCellChipTimeOverhead +
              kMonthCellTimeTitleMinWidth);
      showTime = denseWidth >= need;
    }
    // U-1：跨天区间任务在月格里靠**虚线下划线**标识（零宽度成本，不挤标题），
    // 已完成仍优先用删除线（完成态是更强语义）。
    final spanMark = dense && _isSpanTask(task) && !done;
    final double chipVertical = dense ? 2 : 7;
    final title = Text(task.title.isNotEmpty ? task.title : '(无标题)',
        // U2（v2.9.0 审计）：列表 / 日程视图放宽到 2 行，与任务列表、看板卡片
        // 口径统一（原先此处与任务列表都是 1 行，长标题只剩首行）。
        // 月视图的密集条（dense）保持 1 行：格子高度固定，2 行会溢出。
        maxLines: dense ? 1 : 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
            fontSize: dense ? 10 : 13,
            fontWeight: FontWeight.w500,
            color: done ? ext.meta : onBg,
            decoration: done
                ? TextDecoration.lineThrough
                : (spanMark ? TextDecoration.underline : null),
            decorationStyle:
                spanMark ? TextDecorationStyle.dashed : null,
            decorationColor: spanMark ? ext.meta : null));
    final timeText = Padding(
      padding: EdgeInsets.only(left: dense ? 4 : 0, top: dense ? 0 : 2),
      child: Text(time,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: dense ? 9 : 11, color: ext.meta)),
    );
    // P2-1′（v3.2.9 审计）：周视图（非 dense）改为「标题一行、时刻一行」。
    //
    // 旧实现把时刻放在标题后面的同一个 `Row` 里：`Row` 先按无界宽度量非 flex
    // 的时刻标签，`Expanded` 的标题只能吃剩余宽度。周列固定 132dp（内宽约
    // 104dp），一个「09:15-10:00」在 Arial 下就要 61.5dp，加 9dp 色点、6dp 间距、
    // 16dp 内边距后标题只剩 17.5dp（默认字号，约 1 个字）；textScale 1.5 起标题
    // 宽度归零并横向溢出（实测 12px / 41px）。时间换到第二行后标题独占整行，
    // 与月格「标题优先」的结构同源，且时刻仍然完整可见。
    final child = Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 2),
      padding: EdgeInsets.symmetric(
          horizontal: dense ? 4 : 8, vertical: chipVertical),
      decoration: BoxDecoration(
        color: done ? Colors.transparent : pColor.withAlpha(26),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: pColor.withAlpha(done ? 50 : 110), width: 1),
      ),
      child: dense
          ? Row(
              children: [
                Expanded(child: title),
                if (showTime) timeText,
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                          color: pColor,
                          borderRadius: BorderRadius.circular(2))),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      title,
                      if (showTime) timeText,
                    ],
                  ),
                ),
              ],
            ),
    );

    if (done) return child; // 该日已完成不可拖拽改期

    // T2-2（v2.9.2 功能增强）：跨天区间任务不支持拖拽改期——改 dueDate 会把
    // 区间带撕裂（startDate 仍是旧起点，区间语义残缺），长按给出正确路径提示
    // （详情页调整开始/截止时间）。translucent 让点击仍穿透到日期格。
    if (_isSpanTask(task)) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onLongPress: () {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('跨天任务不支持拖拽改期，请在详情页调整开始/截止时间'),
              duration: Duration(seconds: 3),
            ),
          );
        },
        child: child,
      );
    }

    // P3-2（v2.8.8 审计）：重复任务的提醒 / 循环由 repeatMinute / repeatUntil /
    // skipDates 表达，dueDate 自 v2.8.5 起已不再被录入侧钉为「创建当天 23:59」，
    // 语义上只是占位。此前日历仍允许把它拖到任意日期并写 dueDate：用户看到
    // 「已改期至 X」的 SnackBar 以为生效，实际当天照常循环、提醒时刻不变——假成功；
    // 且这条被拖出的占位 dueDate 在「结束重复」后会重新参与日期分区，让任务显示在
    // 错误日期。故禁用拖拽，长按给出正确路径提示（详情页「仅此一次改期」）。
    if (task.isRepeating) {
      return GestureDetector(
        // translucent（而非 opaque）：本层只「加」一个长按识别器，且让指针继续穿透，
        // 使外层日期格的 onTap（打开当天详情）不被吞掉——opaque 会把点击截留在此处，
        // 让重复任务卡片失去原有的「点一下看当天」行为。
        behavior: HitTestBehavior.translucent,
        onLongPress: () {
          // U3-2（v2.9.5 审计）：去掉 `..hideCurrentSnackBar()`——U2-4 修复
          // （首页删除撤销）已确立「不主动清场、靠 ScaffoldMessenger 队列」
          // 的口径，此处仍清场会把队列里尚未点掉的撤销横幅一起收走。
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('重复任务不支持拖拽改期，请在详情页使用「仅此一次改期」'),
              duration: Duration(seconds: 3),
            ),
          );
        },
        child: child,
      );
    }

    return LongPressDraggable<Task>(
      data: task,
      feedback: Material(
        elevation: 6,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          width: 140,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: pColor.withAlpha(160), width: 1),
          ),
          child: Text(task.title.isNotEmpty ? task.title : '(无标题)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w600, color: onBg)),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.35, child: child),
      child: child,
    );
  }

  Widget _buildWeekView(TaskProvider provider, Color base, bool isDark,
      Color onBg, dynamic ext, DateTime today) {
    final start = _weekStart(_viewDate);
    final days = List.generate(7, (i) => addCalendarDays(start, i));
    const labels = ['一', '二', '三', '四', '五', '六', '日'];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
      ),
      child: Column(
        children: [
          // 周导航
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              IconButton(
                onPressed: () => _shiftWeek(-1),
                icon: Icon(Symbols.chevron_left, size: 22, color: onBg),
                splashRadius: 18,
                tooltip: '上一周',
              ),
              // P2-1′（v3.2.9 审计）：周导航日期收进 Flexible + 省略号。旧实现
              // 是无界 Text：textScale 2.0 时「12月13日 - 12月19日」+ 两个 48dp
              // 图标按钮在 292dp 内横向溢出 228px（周视图整个后退一步到「大字号
              // 必溢出」）。日期换行没有意义，省略号 + 翻周按钮已足够定位。
              Flexible(
                child: Text(
                    '${start.month}月${start.day}日 - ${days[6].month}月${days[6].day}日',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 15, fontWeight: FontWeight.bold, color: onBg)),
              ),
              IconButton(
                onPressed: () => _shiftWeek(1),
                icon: Icon(Symbols.chevron_right, size: 22, color: onBg),
                splashRadius: 18,
                tooltip: '下一周',
              ),
            ],
          ),
          const SizedBox(height: 10),
          // 专注时段块状映射（P1-7）
          _buildFocusTimeline(provider, base, isDark, onBg, ext, today, days),
          const SizedBox(height: 16),
          // 横向 7 天列
          SizedBox(
            height: 460,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (int i = 0; i < 7; i++)
                    _weekColumn(days[i], labels[i], provider, base, isDark,
                        onBg, ext, today),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 专注时段块状映射面板（P1-7）：在周视图中按所选日期展示当天的专注时段条。
  Widget _buildFocusTimeline(TaskProvider provider, Color base, bool isDark,
      Color onBg, dynamic ext, DateTime today, List<DateTime> days) {
    final focus = Provider.of<FocusProvider>(context);
    final selected = _timelineDay ?? today;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Symbols.schedule, size: 18, color: ext.accent),
            const SizedBox(width: 6),
            Text('专注时段',
                style: TextStyle(
                    fontSize: 15, fontWeight: FontWeight.bold, color: onBg)),
          ],
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final d in days)
                _dayChip(d, _sameDay(d, selected), onBg, ext, base, today),
            ],
          ),
        ),
        const SizedBox(height: 8),
        FocusDayTimeline(day: selected, focus: focus),
      ],
    );
  }

  Widget _dayChip(DateTime d, bool active, Color onBg, dynamic ext, Color base,
      DateTime today) {
    final isToday = _sameDay(d, today);
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: GestureDetector(
        onTap: () => setState(() => _timelineDay = d),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: active ? base : ext.chip,
            borderRadius: BorderRadius.circular(20),
            border: isToday && !active ? Border.all(color: base, width: 1) : null,
          ),
          child: Text('${d.month}/${d.day}${isToday ? ' 今' : ''}',
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: active ? Colors.white : ext.meta)),
        ),
      ),
    );
  }

  Widget _weekColumn(DateTime d, String label, TaskProvider provider, Color base,
      bool isDark, Color onBg, dynamic ext, DateTime today) {
    // T2-1/T2-2：当天到期 + 跨天区间覆盖的任务。
    // P3-5（v3.2.8 审计）：任务列表与计划占时改走同一次取数 [calendarDayOn]
    // （旧实现各调一遍，_spanTasksOn 内部还会再扫一遍全量任务表）。
    final dayData = calendarDayOn(provider, d);
    final dueTasks = dayData.tasks;
    final isToday = _sameDay(d, today);
    final track = isDark ? AppColors.darkTrack : AppColors.lightTrack;
    // P3-9（v2.9.9 审计）：周视图补当日计划占时合计（月视图有、周视图此前没有）。
    final planMin = dayData.planMinutes;
    return DragTarget<Task>(
      // P3-2（v2.8.8 审计）：重复任务的 dueDate 只是占位，拖拽改期是「假成功」，
      // 故在投放侧也一并拒绝（兜底：即便有其它来源的拖拽也不放行）。
      onWillAcceptWithDetails: (details) =>
          !details.data.done && !details.data.isRepeating,
      onAcceptWithDetails: (details) => _reschedule(details.data, d),
      builder: (ctx, candidate, rejected) => GestureDetector(
        // T2-1（v2.9.2 功能增强）：周视图列同样支持长按建任务（与月视图格一致）。
        onLongPress: () => _createTaskOn(d),
        child: Container(
        width: 132,
        margin: const EdgeInsets.symmetric(horizontal: 4),
        decoration: BoxDecoration(
          color: candidate.isNotEmpty
              ? base.withAlpha(40)
              : track.withAlpha(120),
          borderRadius: BorderRadius.circular(AppColors.cardRadius),
          border: isToday
              ? Border.all(color: base, width: 2)
              : (candidate.isNotEmpty
                  ? Border.all(color: base, width: 1.5)
                  : Border.all(color: track, width: 1)),
        ),
        child: Column(
          children: [
            // 日期头条
            Container(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                children: [
                  Text(label,
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: ext.meta)),
                  const SizedBox(height: 2),
                  Text('${d.day}',
                      style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: isToday ? base : onBg)),
                ],
              ),
            ),
            Divider(height: 1, color: track),
            // P3-9（v2.9.9 审计）：当日计划占时合计（与月视图同款弱化样式）。
            if (planMin > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 4, 6, 0),
                child: Row(
                  children: [
                    Icon(Symbols.schedule, size: 10, color: ext.meta),
                    const SizedBox(width: 2),
                    // P2-1′（v3.2.9 审计）：与月格同一处口径——文案必须可压缩。
                    // 旧实现是无界 Text，textScale 2.0 时「计划 45分」+ 图标在
                    // 116dp 列宽内横向溢出 18px（周列逐列重复黄黑条纹）。
                    Flexible(
                      child: Text('计划 ${_planLabel(planMin)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10, color: ext.meta)),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: dueTasks.isEmpty
                  ? Center(
                      child: Text('无任务',
                          style: TextStyle(fontSize: 12, color: ext.meta)))
                  : ListView.separated(
                      padding: const EdgeInsets.all(6),
                      itemCount: dueTasks.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                      itemBuilder: (_, idx) =>
                          _taskChip(dueTasks[idx], onBg, isDark, ext, day: d),
                    ),
            ),
          ],
        ),
        ),
      ),
    );
  }

  /// T2-1（v2.9.2 功能增强）：日历格长按直达新建任务——落点日期预填为截止日，
  /// 补上「日历直接建任务」的入口空白（此前日历纯只读，看到空档还得回首页新建）。
  /// 23:59 = 纯日期形态（dueIsPureDateForm），语义即「当天截止」而非具体时刻。
  void _createTaskOn(DateTime date) {
    TaskSheet.show(
      context,
      draft: Task(
        id: '',
        title: '',
        priority: Priority.medium,
        category: Category.work,
        dueDate: DateTime(date.year, date.month, date.day, 23, 59),
      ),
    );
  }

  // P2-8 / P2-9 / P2-11 的当日任务与占时逻辑见文件尾部的顶层函数
  //（_dueTasksOn / _spanTasksOn / calendarTasksOnDay / planMinutesOn）——纯
  // 「provider + date → 结果」，不读 State 字段，顶层化后可不经 widget 直测。

  void _openDay(TaskProvider provider, DateTime date) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final onBg = Theme.of(context).colorScheme.onBackground;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.5,
        maxChildSize: 0.85,
        expand: false,
        // P2-3（v3.2.7 审计）：日期弹层此前是**唯一**没挂 [SheetMessageHost]
        // 的弹层——`showUndoSnackBar` / 落盘失败提示挂在被弹层整块盖住的主
        // Scaffold 上，v3.2.7 承诺的「撤销仍为 10 秒」在这里不可达（探针实测
        // hosts=0、SnackBar 完全落在弹层矩形内）。挂上宿主后，弹层内的勾选
        // 提示与失败回执改为在弹层子树上渲染。
        builder: (_, controller) => SheetMessageHost(
          child: Consumer<TaskProvider>(
            builder: (ctx2, p, _) {
            // T2-1/T2-2：当天到期 + 跨天区间覆盖的任务。
            // P3-5（v3.2.8 审计）：下面三处此前各扫一遍全量任务表（共 4 次扫描
            // + 4 次排序），现统一由 [calendarDayOn] 一次给出列表 / 计数 / 占时。
            final dayData = calendarDayOn(p, date);
            final tasks = dayData.tasks;
            // P3-9（v2.9.9 审计）：计数拆开——旧文案「到期 N 个」把跨天任务一并
            // 计入（把「覆盖到当天」说成「当天到期」）；同时补当日计划占时合计。
            //
            // U-3（v3.2.6 审计）：`_dueTasksOn` 自 v3.2.5 起还包含「无截止、当天
            // 循环」的任务，于是「到期 N 个」会把根本没有截止日期的循环任务算成
            // 「到期」，而跨天任务又被排除在外，标题与列表条数三处口径互不自洽。
            // 现按「当天 N 个」陈述真实条数，跨天段仍单列（跨天任务在当天只是被
            // 区间覆盖，不是「到期」）。
            final spanCount = dayData.spanCount;
            final planMin = dayData.planMinutes;
            // U7：取 appColors 让暗色模式也能正确显示次要文本。
            final ext = appColors(ctx2);
            // P2-4（v3.2.7 审计）：大字号下标题行改用「纯文本 + Wrap」形态。
            final hugeText = MediaQuery.of(ctx2).textScaler.scale(1) > 1;
            return Column(
              children: [
                const SizedBox(height: 10),
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: isDark ? AppColors.darkTrack : AppColors.lightTrack,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
                  // P2-4（v3.2.7 审计）：旧实现是三个裸 `Text` 的 `Row`——日期 +
                  // 「当天 N 个 · 其中跨天 M 段」+「计划 Xh」在 textScale 2.0 时
                  // 横向溢出 208px。现日期固定、右侧计数与计划收进 Expanded(Wrap)：
                  // 放不下就换行，永不溢出。
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(DateFormat('M月d日').format(date),
                          style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              color: onBg)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Wrap(
                          spacing: 10,
                          runSpacing: 2,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              calendarDayCountLabel(tasks.length, spanCount),
                              // U7：用 ext.meta 替代硬编码的 lightMeta，否则暗色
                              // 模式下「M 月 d 日」旁的次要文本仍是浅灰、读不清。
                              style: TextStyle(fontSize: 13, color: ext.meta),
                            ),
                            if (planMin > 0)
                              // P2-4：大字号下计划文案退化为纯文本（去掉前导
                              // 图标）——`Row(mainAxisSize.min)` 在 Wrap 里拿到的是
                              // 「换行后剩余宽度」（探针实测 94.5dp），图标 + 文本
                              // 的自然宽仍会横向溢出 65px。纯 Text 由 Wrap 整行放下。
                              hugeText
                                  ? Text('计划 ${_planLabel(planMin)}',
                                      style: TextStyle(
                                          fontSize: 12, color: ext.meta))
                                  : Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Symbols.schedule,
                                            size: 12, color: ext.meta),
                                        const SizedBox(width: 2),
                                        Text('计划 ${_planLabel(planMin)}',
                                            style: TextStyle(
                                                fontSize: 12, color: ext.meta)),
                                      ],
                                    ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 16),
                Expanded(
                  child: ListView(
                    controller: controller,
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                    children: [
                      if (tasks.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 20),
                          // U-1（v3.2.7 审计）：空态旧文案是「当天没有到期任务」，
                          // 而「到期」这个词已被 U-3 从标题里移除——对只有循环
                          // 任务、没有截止日期的日子会把用户再引向「到期」口径。
                          child: Center(
                              child: Text('当天没有任务',
                                  style: TextStyle(color: ext.meta))),
                        )
                      else
                        for (final t in tasks)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            // U2-4（v2.9.1 审计）：整个日历模块此前**没有**任何到达
                            // 任务详情页的路径（弹层里只有勾选框可点，点标题毫无反应），
                            // 用户在日历上看到任务却无法查看/编辑它的备注、子任务、附件。
                            // 现让整行可点：先收起日期弹层，再推详情页；返回即回到日历。
                            child: InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: () {
                                Navigator.pop(ctx2);
                                Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        TaskDetailScreen(taskId: t.id),
                                  ),
                                );
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 4),
                                child: Row(
                                  children: [
                                    SizedBox(
                                      width: 22,
                                      height: 22,
                                      child: Checkbox(
                                        // P2-2（v3.2.6 审计）：重复任务的勾选态必须
                                        // 按**被点击的那一天**读——旧实现读任务级
                                        // `t.done`，于是「未来循环日勾了 12/20」会让
                                        // 12/20 之后每一天都显示已勾选，直到午夜
                                        // 重置（今天不是该任务的循环日时甚至跨多天
                                        // 不复位）。
                                        // U-2（v3.2.8 审计）：旧实现另有一份同义私有
                                        // 实现 `_sheetCheckboxDone`（isRepeating ?
                                        // isDoneOn : done），与任务条的
                                        // [calendarChipDoneOn] 完全等价——本轮刚因
                                        // 「两套完成态」出过 P2-2，这里直接复用同一
                                        // 真源，避免下一轮再来一次。
                                        value: calendarChipDoneOn(t, date),
                                        materialTapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        // T3-2（v2.9.2 功能增强）：勾选完成带 10 秒撤销。
                                        // P2-2（v3.2.6 审计）：重复任务改走
                                        // [toggleOccurrenceDoneWithUndo]（按目标日写
                                        // doneDates）；旧实现对重复任务也走 toggleDone，
                                        // 固定用 now() 写完成记录 → 完成历史 / 今日完成 /
                                        // 提醒全错位。非重复任务保持原地提前勾选记今天。
                                        // P2-3（v3.2.7 审计）：回调 context 必须是
                                        // **弹层内**的 `ctx2`——旧实现传的是页面
                                        // context，`showUndoSnackBar` 找不到弹层宿主，
                                        // 撤销条 / 失败提示落到被遮住的根 Scaffold。
                                        onChanged: (v) => t.isRepeating
                                            ? toggleOccurrenceDoneWithUndo(
                                                ctx2, p, t, date)
                                            : toggleDoneWithUndo(ctx2, p, t),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Container(
                                        width: 10,
                                        height: 10,
                                        decoration: BoxDecoration(
                                            color: _priorityColor(
                                                t.priority, isDark),
                                            borderRadius:
                                                BorderRadius.circular(3))),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(t.title,
                                              style: TextStyle(
                                                  fontSize: 15,
                                                  fontWeight: FontWeight.w600,
                                                  color: onBg,
                                                  decoration: calendarChipDoneOn(
                                                              t, date)
                                                      ? TextDecoration
                                                          .lineThrough
                                                      : null)),
                                          const SizedBox(height: 2),
                                          Text(
                                            // P3-16（v3.0.0 审计）：纯日期形态
                                            // （00:00/23:59）不再显示「00:00」
                                            // 式时刻，与 P2-10 的 _hasTime 判据
                                            // 同源（月格/周视图口径一致）。
                                            // P3-3（v3.2.6 审计）：时刻文案与任务条
                                            // 收成同源函数——v3.2.5 只给任务条补了
                                            // 「仅开始时间 → HH:mm 起」，弹层行副标题
                                            // 仍只读 dueDate，同一条任务在月格显示
                                            // 「14:00 起」、点进来却只剩分类。
                                            // P3-6（v3.2.8 审计）：再补 [day]——跨天 +
                                            // 重复任务的任务条在循环日显示「09:00 起」，
                                            // 弹层副标题却仍读 dueDate 排出「18:00」，
                                            // 同一天两个时刻。
                                            calendarRowSubtitle(t, day: date),
                                            // U7：同上。
                                            style: TextStyle(
                                                fontSize: 12, color: ext.meta),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Icon(Symbols.chevron_right,
                                        size: 18, color: ext.meta),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      _focusSectionForDay(context, date, onBg),
                    ],
                  ),
                ),
              ],
            );
            },
          ),
        ),
      ),
    );
  }
}

/// 某日期所在周的周一（每周首日）。
DateTime _weekStart(DateTime d) {
  final base = DateTime(d.year, d.month, d.day);
  return addCalendarDays(base, -(base.weekday - 1));
}

bool _sameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// P2-11（v2.9.9 审计）：当天到期任务——重复任务须 [Task.repeatsOn] 当天才
/// 展示（repeatsOn 含 skipDates 判定：暂停中 / 已跳过的重复任务不再出现在
/// 日历、不计占时）。旧实现只按 dueDate 匹配，暂停态的重复任务照常出现。
///
/// 顶层纯函数（provider + date → 结果，不读 State 字段），月格 / 周视图 /
/// 日期弹层与单测共用；v2.9.9 验收轮自 `_CalendarScreenState` 上提。
List<Task> _dueTasksOn(TaskProvider provider, DateTime date) {
  final day = DateTime(date.year, date.month, date.day);
  return provider.tasksDueOn(day).where((t) {
    if (t.isRepeating && !t.repeatsOn(day)) return false;
    return true;
  }).toList();
}

/// T2-1 / T2-2（v2.9.2 功能增强）：跨天区间覆盖的天。区间任务在其截止日已由
/// 到期列表收录，这里只补「起止之间的其余天」，天然去重；区间内按开始日排序。
///
/// P3-13（v3.0.0 审计）：区间任务的中间日若落在该任务的跳过集合内
/// （暂停窗口写入的循环日 / 单独跳过日）则不再显示——暂停中的重复「区间
/// 任务」在中间日此前照常出现，与到期列表的 P2-11 过滤口径矛盾。非循环日
/// 的中间日不在 skipDates 内，区间显示不受影响（保守过滤，不破坏现有
/// 非暂停区间的展示）。
///
/// P2-1（v3.2.7 审计）：**已被到期列表收录的同一任务不再重复出现在区间列表**。
/// v3.2.7 让 `tasksDueOn` 对重复任务一律按 `repeatsOn` 判定后，一条「每天」且
/// `startDate < dueDate` 的任务会在区间内每个循环日同时命中「到期」与「跨天」
/// 两条列表：月格渲染两条同名任务条、弹层列出两行两个勾选框、计划占时翻倍
/// （60 分钟的任务被计成 120）。这里按 id 排除，`calendarTasksOnDay` 的拼接天然无重复。
///
/// P3-5（v3.2.8 审计）：[dueIds] 由调用方传入——旧实现在本函数内再调一次
/// [`_dueTasksOn`]（全量 `where` + `sort`），与调用方的同一次调用叠成两次；
/// 月格每帧 4 次扫描 + 4 次排序即由此而来。现在「到期列表」只算一次。
List<Task> _spanTasksOn(TaskProvider provider, DateTime date,
    {Set<String>? dueIds}) {
  final day = DateTime(date.year, date.month, date.day);
  // 当天到期（含当天循环）的 id 集合——它们由 [_dueTasksOn] 负责，不再重复。
  final dueIds0 =
      dueIds ?? _dueTasksOn(provider, day).map((t) => t.id).toSet();
  final span = provider.tasks
      .where((t) {
        if (t.deletedAt != null || t.dueDate == null || t.startDate == null) {
          return false;
        }
        if (!_isSpanTask(t)) return false;
        if (Task.isSameDay(t.dueDate!, day)) return false; // 截止日已在 due 列表
        if (dueIds0.contains(t.id)) return false; // P2-1：当天循环日已在 due 列表
        // P3-13：该日被显式跳过（含暂停窗口内的循环日）→ 不显示。
        if (t.isRepeating && t.skipDates.contains(Task.ymdKey(day))) {
          return false;
        }
        final s0 =
            DateTime(t.startDate!.year, t.startDate!.month, t.startDate!.day);
        final d0 =
            DateTime(t.dueDate!.year, t.dueDate!.month, t.dueDate!.day);
        return !day.isBefore(s0) && !day.isAfter(d0);
      })
      .toList()
    ..sort((a, b) => a.startDate!.compareTo(b.startDate!));
  return span;
}

/// 一天的日历取数结果（P3-5，v3.2.8 审计）：**月格 / 周列 / 日期弹层的一次性真源**。
///
/// 旧实现月格每帧做 4 次全量扫描 + 4 次排序（`calendarTasksOnDay` 与
/// `planMinutesOn` 各调一遍 `_dueTasksOn`，而 `_spanTasksOn` 内部又各再调一次），
/// 42 格约 168 次/帧；任务上千时是可感知的掉帧。现在三个消费点都只调本函数一次。
typedef CalendarDay = ({
  List<Task> tasks,
  int dueCount,
  int spanCount,
  int planMinutes,
});

/// 取某一天的全部日历数据（任务列表 / 计数 / 计划占时），见 [CalendarDay]。
CalendarDay calendarDayOn(TaskProvider provider, DateTime date) {
  final day = DateTime(date.year, date.month, date.day);
  final due = _dueTasksOn(provider, day);
  final dueIds = due.map((t) => t.id).toSet();
  final span = _spanTasksOn(provider, day, dueIds: dueIds);
  final tasks = <Task>[];
  final seen = <String>{};
  for (final t in [...due, ...span]) {
    if (seen.add(t.id)) tasks.add(t);
  }
  // P2-8 / P2-9：未完成无预估按 [kDefaultEstimateMinutes] 兜底（与排程建议同源），
  // 跨天区间任务只在首日计入完整预估；P3-14：取值走 [Task.hasEstimate]。
  // P2-1（v3.2.7）：按 id 去重，重复 + 跨天任务在两条分支只计一次。
  // P2-2（v3.2.8 审计）：完成态改按**当天**判定——旧实现读任务级 `t.done`，
  // 「今天勾了每日任务」会让明天的计划占时被扣掉，而明天的任务条仍显示未完成。
  var plan = 0;
  final counted = <String>{};
  for (final t in due) {
    if (calendarChipDoneOn(t, day)) continue;
    if (!counted.add(t.id)) continue;
    plan += t.hasEstimate ? t.estimateMinutes! : kDefaultEstimateMinutes;
  }
  for (final t in span) {
    if (calendarChipDoneOn(t, day)) continue;
    if (!counted.add(t.id)) continue;
    final s0 =
        DateTime(t.startDate!.year, t.startDate!.month, t.startDate!.day);
    if (s0 != day) continue; // P2-9：只在区间首日计入完整预估
    plan += t.hasEstimate ? t.estimateMinutes! : kDefaultEstimateMinutes;
  }
  return (
    tasks: tasks,
    dueCount: due.length,
    spanCount: span.length,
    planMinutes: plan,
  );
}

/// T2-1 / T2-2：日历某天应展示的任务 = 当天到期（[P2-11 过滤]）+ 跨天区间。
///
/// P2-1（v3.2.7 审计）：按 id 去重（到期优先）——[`_spanTasksOn`] 已排除当期
/// 到期 id，这里再加一道兜底，保证月格 / 周列 / 日期弹层三个消费点永远一致。
/// P3-5（v3.2.8 审计）：本函数与 [planMinutesOn] 都改为 [calendarDayOn] 的薄包装
/// ——保留公开 API（既有测试直测），但不再各自重复扫描。
List<Task> calendarTasksOnDay(TaskProvider provider, DateTime date) =>
    calendarDayOn(provider, date).tasks;

/// P2-8 / P2-9（v2.9.9 审计）：当日「计划占时」合计（单一口径，月视图 /
/// 周视图 / 日期弹层共用）。顶层纯函数（provider + date → 结果），可不经
/// widget 直测（v2.9.9 验收轮自 `_CalendarScreenState` 上提）。
///
/// - **P2-8**：未完成任务无预估时按 [kDefaultEstimateMinutes] 兜底——与排程
///   建议（schedule_advisor）同一口径，此前日历只计有预估任务、两处「计划
///   占时」不可比；
/// - **P2-9**：跨天区间任务**只在首日**计入完整预估——旧实现区间覆盖到的
///   每天各计一次完整值，N 天任务被计 N 次（日合计虚高）；
/// - 已完成不计；暂停中的重复任务已在 [_dueTasksOn] 被过滤（P2-11）。
///
/// P3-14（v3.0.0 审计）：取值口径与排程建议**完全同源**——旧实现
/// `estimateMinutes ?? kDefaultEstimateMinutes` 在「预估=0」（UI 不可产生，
/// 仅手改备份 / iCal 可达）时计 0，而排程侧 hasEstimate（>0 才有效）计 30，
/// 两处「计划占时」在病态数据上仍不可比。统一改走 [Task.hasEstimate]。
///
/// P2-1（v3.2.7 审计）：按 id 去重——重复 + 跨天任务此前在「到期」与「区间
/// 首日」两条分支各计一次（60 分钟变 120），并补 `counted` 兜底。
///
/// P3-5（v3.2.8 审计）：实现上提到 [calendarDayOn]（与任务列表同一次取数），
/// 本函数保留为公开薄包装，既有单测与外部调用零变化。
int planMinutesOn(TaskProvider provider, DateTime date) =>
    calendarDayOn(provider, date).planMinutes;

/// T2-2（v2.9.2 功能增强）：跨天区间任务判定——startDate 的日期部分**严格早于**
/// dueDate 的日期部分（同日起止是「时段任务」，不算区间）。
bool _isSpanTask(Task t) {
  final s = t.startDate;
  final d = t.dueDate;
  if (s == null || d == null) return false;
  final s0 = DateTime(s.year, s.month, s.day);
  final d0 = DateTime(d.year, d.month, d.day);
  return s0.isBefore(d0);
}

/// T2-1（v2.9.2 功能增强）：分钟 → 紧凑时长文案（<60 显示「N分」，否则「X.Xh」），
/// 与月视图专注行的既有口径一致。
String _planLabel(int mins) {
  if (mins < 60) return '${mins}分';
  final h = mins / 60;
  return h == h.roundToDouble() ? '${h.round()}h' : '${h.toStringAsFixed(1)}h';
}

/// T2-1：截止是否带「具体时刻」。
/// P2-10（v2.9.9 审计）：复用 [dueIsPureDateForm]（00:00 与 23:59 都是纯日期
/// 形态）——旧实现只判 `hour != 0 || minute != 0`，长按新建预填的 23:59 被
/// 误判为「带时刻」，任务条恒显示「起-止」时刻（如 23:29-23:59），与
/// 「23:59 = 当天截止」的语义自相矛盾。判秒口径与 dueIsPureDateForm 一致
/// （不判秒）。
bool _hasTime(DateTime? d) => d != null && !dueIsPureDateForm(d);

/// 日期弹层标题里的条数文案（U-3，v3.2.6 审计）。
///
/// 旧文案「到期 N 个」的两个前提都不成立：
/// 1. `_dueTasksOn` 自 v3.2.5 起包含「无截止、当天循环」的任务——它们不是「到期」；
/// 2. 跨天区间任务在当天只是被区间覆盖，被排除在 N 之外，于是「到期 1 个 ·
///    另有跨天 1 段」与列表实际 2 条读起来像三条。
/// 现按「当天 N 个（列表真实条数）」陈述，跨天段作为来源说明附后。
String calendarDayCountLabel(int total, int spanCount) => spanCount > 0
    ? '当天 $total 个 · 其中跨天 $spanCount 段'
    : '当天 $total 个';

/// 日期弹层的勾选态 —— **已合并进 [calendarChipDoneOn]**（U-2，v3.2.8 审计）。
///
/// v3.2.6 在这里引入 `_sheetCheckboxDone`（重复任务读该日 occurrence、一次性
/// 任务读任务级 done），v3.2.7 又给任务条加了内容完全一致的 [calendarChipDoneOn]
/// ——同一判据两份实现，正是 P2-2「两套完成态」的同型隐患。本轮删掉私有实现，
/// 弹层勾选框 / 划线标题与月格 / 周视图任务条共用同一个函数。
///
/// 日历「时刻」标签（不含跨天区间日期带）——月格 / 周视图任务条与日期弹层
/// 行副标题的**单一真源**（P3-3，v3.2.6 审计）。
///
/// 三态：
/// ① 带时刻的截止：有预估且**该日**未完成时显示「起-止」时刻（截止 − 预估 =
///    占用起点），否则只显示截止「HH:mm」；
/// ② 只有开始时刻：显示「HH:mm 起」；
/// ③ 其余：空串（纯日期形态不带时刻，不显示多余信息）。
///
/// P2-2（v3.2.8 审计）：①的「未完成」改按 [calendarChipDoneOn]（该日 occurrence）
/// 判定。旧实现读任务级 `task.done`：今天勾掉一条「每天」任务后，明天任务条
/// 仍显示未完成、副标题却已按「已完成」退化成单点时刻，同一天两套口径。
String calendarTimeLabel(Task task, {DateTime? day}) {
  if (_hasTime(task.dueDate)) {
    final end = task.dueDate!;
    if (!calendarChipDoneOn(task, day) && task.hasEstimate) {
      final start = end.subtract(Duration(minutes: task.estimateMinutes!));
      return '${DateFormat('HH:mm').format(start)}-'
          '${DateFormat('HH:mm').format(end)}';
    }
    return DateFormat('HH:mm').format(end);
  }
  if (_hasTime(task.startDate)) {
    return '${DateFormat('HH:mm').format(task.startDate!)} 起';
  }
  return '';
}

/// 日期弹层行副标题：「分类 · 时刻」，时刻与任务条同源（[calendarTimeLabel]）。
///
/// P3-3（v3.2.6 审计）：旧实现内联 `category + (dueDate 有时刻 ? " · HH:mm" : "")`，
/// 「仅开始时间」的任务在弹层整段丢时刻——正是本项目反复出现的「修复不横向
/// 推广」模式。抽成顶层纯函数便于直接单测。
///
/// P3-6（v3.2.8 审计）：补 [day]——跨天 + 重复任务的任务条在循环日显示
/// 「09:00 起」（当天这次循环），弹层副标题却仍读 `dueDate` 排出「18:00」，
/// 同一天两个时刻。现在弹层与任务条走同一条 [calendarChipTimeLabel] 分支。
String calendarRowSubtitle(Task task, {DateTime? day}) {
  // 跨天任务在弹层里仍要写清楚「这是区间带哪一段」——任务条显示日期带或
  // 「当天这次循环」，副标题沿用同一分支；非区间任务走 [calendarTimeLabel]。
  // [day] 为空（旧调用 / 单测）时保持 v3.2.6 的行为。
  //
  // P3-3′（v3.2.9 审计）：**非重复跨天任务**在此前把「当天截止时刻」整段丢掉。
  // 弹层标题已经写了「M月d日」，副标题再显示「12/18-12/20」是冗余，而用户真正
  // 需要的是「当天 18:00 截止」——只能进详情页看。现在拼成
  // 「区间 · 截止 HH:mm」；重复任务在其循环日仍走「当天这次循环」的时刻
  // （P3-6 口径不倒退），纯日期形态的截止（23:59 / 00:00）不加多余后缀。
  final String time;
  if (_isSpanTask(task) && day != null) {
    final band = calendarChipTimeLabel(task, day: day);
    final end = task.dueDate!;
    final cycleToday = task.isRepeating && task.repeatsOn(day);
    final endLabel = _hasTime(end) ? DateFormat('HH:mm').format(end) : '';
    time = (cycleToday || endLabel.isEmpty || band.contains(endLabel))
        ? band
        : '$band · $endLabel 截止';
  } else {
    time = calendarTimeLabel(task, day: day);
  }
  return time.isEmpty ? task.category.label : '${task.category.label} · $time';
}

/// 日历任务条上的时间标签（T2-1 / T2-2 起，P3-2 v3.2.5 审计抽为顶层纯函数）。
///
/// 四态：
/// ① **跨天区间任务**：显示「起-止」日期带（M/d-M/d），一眼看出这是区间带的一段；
/// ② **带时刻的截止**：有预估且未完成时显示「起-止」时刻（截止 − 预估 = 占用起点），
///    周视图的轻量「时间网格」表达；否则只显示截止「HH:mm」；
/// ③ **只有开始时刻**（P3-2，v3.2.5 审计）：显示「HH:mm 起」。清除截止后的重复任务
///    靠 startDate 参与日历，旧实现只读 dueDate，时间标签整段消失——用户看到一条
///    任务条却不知道它 14:00 开始；
/// ④ 其余：空串（纯日期形态不带时刻，不显示多余信息）。
///
/// 抽成顶层函数是为了让「仅开始时间」这条新分支能被直接单测（widget 测试需要
/// 整个 CalendarScreen 的 Provider 环境）。
/// P3-3（v3.2.6 审计）：②③④ 三态收进 [calendarTimeLabel]，与日期弹层共用。
///
/// U-3（v3.2.7 审计）：跨天 + 重复任务在**循环日**改为展示「当天这次循环」的
/// 时刻，而不是整段原始日期带——「12/18-12/20」在 12/19 这一天读起来像另一条
/// 任务，与 P2-1 的去重叠加后同一天会出现两条一模一样的日期带。
String calendarChipTimeLabel(Task task, {DateTime? day}) {
  if (_isSpanTask(task)) {
    if (task.isRepeating && day != null && task.repeatsOn(day)) {
      if (_hasTime(task.startDate)) {
        return '${DateFormat('HH:mm').format(task.startDate!)} 起';
      }
      return '循环';
    }
    final s = task.startDate!;
    final d0 = task.dueDate!;
    return '${s.month}/${s.day}-${d0.month}/${d0.day}';
  }
  return calendarTimeLabel(task, day: day);
}

/// 日历任务条的完成态（P2-2，v3.2.7 审计）：与日期弹层勾选框同源。
///
/// - 重复任务读**该日** occurrence（[Task.isDoneOn]）——任务级 `done` 只在
///   今天被标记完成时才同步，用它渲染未来日期会让整月划删除线；反向地，
///   未来日勾选不改任务级 `done`，用它渲染则看不出完成。
/// - 一次性任务仍读任务级 [Task.done]（没有 occurrence 概念）。
/// - [day] 为空（调用方没传）时退回任务级 `done`，与旧行为一致。
bool calendarChipDoneOn(Task task, DateTime? day) {
  if (day == null || !task.isRepeating) return task.done;
  return task.isDoneOn(day);
}

/// 月格任务条的展示顺序（U-2，v3.2.7 审计）：**一次性任务在前、重复任务在后**。
///
/// v3.2.7 让带 `dueDate` 的每日重复任务出现在本月每个未来日，一个「每天」任务
/// 就会占满每格两个条位（`take(maxChips)`），真实的一次性安排被挤进 `+N`。
/// 分区保留各自内部顺序（不使用不稳定排序），行为可预测。
List<Task> monthCellOrderedTasks(List<Task> tasks) => [
      ...tasks.where((t) => !t.isRepeating),
      ...tasks.where((t) => t.isRepeating),
    ];

/// 月格格内字号上限（P2-4，v3.2.7 审计）。
///
/// 月格只有 1/7 屏宽（360dp 上约 42dp），textScale 2.0 时日期数字 + 任务条 +
/// 计划占时在物理上放不下——即使把格子撑高也会横向溢出。密集数据表格按固定
/// 上限渲染是标准做法（不改变页面其它区域与其余日历视图的字号）。
const double kMonthCellMaxScale = 1.2;

/// U-1（v3.2.9 审计）/ U-1″（v3.3.0 审计）：月格任务条渲染时刻标签所需的最小
/// **格内宽**（即传入 [_taskChip] 的 `denseWidth` = `box.maxWidth`，已扣格子
/// margin 4 + 内边距 6）。
///
/// 360dp 屏的月格内宽约 31.7dp，「10:00」在系统字体下要约 24dp，强塞必然把
/// 标题挤成 0 宽——所以手机竖屏继续只显示标题（区间任务用虚线下划线标识，见
/// [_taskChip]）。内宽达到本阈值（平板 / 横屏 / 大屏分栏）后时刻排到标题右侧
/// 仍能留下足够标题宽，此时才渲染，恢复「10:00 截止」与「全天」的区分。
///
/// 阈值取 88（短标签基线）：800dp 逻辑宽的平板竖屏月格内宽约 94.6dp（旧值
/// 96 比的是内宽却按格宽命名，差 1.4dp 永远不命中），短标签「09:00」约
/// 23.8dp 时仍能留出约 50dp 标题宽（≥5 个 10px 汉字）。
///
/// U-1‴（v3.3.1 审计）：实际判据按**标签实测宽**动态取
/// `max(88, 标签宽 + [kMonthCellChipTimeOverhead] + [kMonthCellTimeTitleMinWidth])`
/// ——旧注释只按短标签估算，带预估任务的区间标签「09:00-10:00」（约 50.8dp）
/// 在 800dp 内宽 94.6dp 下把标题挤到 29.8dp，与「≥5 个汉字」相差近一倍。
/// 本常量作为短标签基线下限保留。
const double kMonthCellTimeMinInnerWidth = 88;

/// U-1‴（v3.3.1 审计）：月格任务条内除标题与时刻标签之外的固定横向开销：
/// 左右 padding 8 + 边框 2 + 时刻标签前间距 4。
const double kMonthCellChipTimeOverhead = 14;

/// U-1‴（v3.3.1 审计）：时刻标签出现时，标题至少应保留的宽度
/// （约 5 个 10px 汉字）。
const double kMonthCellTimeTitleMinWidth = 50;

/// P2-1″（v3.3.0 审计）：按格内**实际渲染样式与缩放**测量单行文字宽度。
///
/// 月格日期行需要先知道「+N」的自然宽度才能给它留位（见日期 Row 注释）；
/// 样式必须与真正渲染的 `Text` 同源（DefaultTextStyle 合并 + MediaQuery
/// textScaler，格内已被 [kMonthCellMaxScale] 封顶），否则预算偏差会让日期或
/// 「+N」被意外缩放。
/// U-1‴（v3.3.1 审计）：[textScaler] 不传时取当前 MediaQuery 的原始缩放；
/// 月格场景由调用方传入格内**已封顶**的 scaler（见 [kMonthCellMaxScale]），
/// 否则 2.0× 字号会把标签量宽算大一倍。
double _singleLineTextWidth(
    BuildContext context, String text, TextStyle style,
    {TextScaler? textScaler}) {
  final tp = TextPainter(
    text: TextSpan(
        text: text, style: DefaultTextStyle.of(context).style.merge(style)),
    maxLines: 1,
    // intl 也导出同名的 TextDirection，这里显式取 dart:ui 的。
    textDirection: ui.TextDirection.ltr,
    textScaler: textScaler ?? MediaQuery.textScalerOf(context),
  )..layout();
  final w = tp.width;
  tp.dispose();
  return w;
}

/// U-1（v3.3.5 审计）：与 [_singleLineTextWidth] 同源的整行尺寸测量，供紧凑「9+」
/// 在 `FittedBox(scaleDown)` 微缩前估算渲染高度，避免极窄预算把双字符压到不可读。
Size _singleLineTextSize(
    BuildContext context, String text, TextStyle style) {
  final tp = TextPainter(
    text: TextSpan(
        text: text, style: DefaultTextStyle.of(context).style.merge(style)),
    maxLines: 1,
    textDirection: ui.TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final s = tp.size;
  tp.dispose();
  return s;
}

/// P2-1（v3.3.8 审计）：月格「+N」档位判定纯函数（单一真源）。
///
/// 输入全部来自真实字体度量（格内宽、日期自然宽、+N / 9+ / 8px 9+ 的自然宽与高），
/// 因此与「今天的日号是个位数还是两位数」无关——旧实现把判定内联在 Widget 里，
/// 测试只能把「今天」当日号写死为两位数，每月 1–9 日日期更窄、预算更宽，9 项
/// 真实字体用例反向失败。抽成纯函数后可用 1–31 日 × 多组配置做矩阵守护。
///
/// 返回 `(display, fontSize)`：
/// - `hidden <= 0` → `('', fullFontSize)`；
/// - 完整 `+N` 放得下 → `('+N', fullFontSize)`；
/// - 放不下且 `hidden >= 10`：9px `9+` 放得下 → `('9+', fullFontSize)`；
///   否则 8px 紧凑 `9+` 经 FittedBox 等比微缩后估算高度 ≥ [compactFallbackAdmitHeight]
///   → `('9+', compactFontSize)`；再否则回落 `('+', fullFontSize)`。
({String display, double fontSize}) monthPlusDecision({
  required int hidden,
  required double budget,
  required double fullNatural,
  required double nineNatural,
  required double compactNineNatural,
  required double compactNineHeight,
  double fullFontSize = 9,
  double compactFontSize = 8,
  double compactFallbackAdmitHeight = 9.0,
}) {
  if (hidden <= 0) return (display: '', fontSize: fullFontSize);
  if (fullNatural <= budget) return (display: '+$hidden', fontSize: fullFontSize);
  if (hidden >= 10) {
    if (nineNatural <= budget) return (display: '9+', fontSize: fullFontSize);
    final fitScale = compactNineNatural > 0
        ? math.min(1.0, budget / compactNineNatural)
        : 1.0;
    if (compactNineHeight * fitScale >= compactFallbackAdmitHeight) {
      return (display: '9+', fontSize: compactFontSize);
    }
  }
  return (display: '+', fontSize: fullFontSize);
}

/// 月格实际生效的字号系数（P3-4，v3.2.8 审计）。
///
/// 高度与内容必须按**同一个**系数计算：旧实现 `monthCellExtent` 用
/// `MediaQuery.textScaler` 的原始值，而格内渲染用的是 [kMonthCellMaxScale]
/// 封顶后的值——`raw = 2.0` 时按 2.0 估高、按 1.2 渲染，两处不同源。
double monthCellScale(BuildContext context) {
  final raw = MediaQuery.textScalerOf(context).scale(1);
  return raw > kMonthCellMaxScale ? kMonthCellMaxScale : raw;
}

/// 月格内部行高模型（P2-1 / P3-4，v3.2.8 审计）：**高度与内容同源**。
///
/// 旧实现外层按「1 条任务条 + 「+N」+ 计划行」估高、内层在默认字号下渲染 2 条
/// 任务条：默认字号格内高 36.7dp，而真实内容约 64dp → 每格纵向溢出 27px；
/// 与此同时 `raw <= 1` 的短路让 1.0 → 1.05 的高度从 41.7 跳到 88.2（2.1 倍）。
///
/// 现在唯一模型是「给定格内高，能放几行」：日期行 + 任务条 + 元信息行
/// （「+N」/ 专注 / 计划）。[monthCellExtent] 用同一组常量算出「2 条任务 +
/// 1 行元信息」所需的格高，[MonthCellMetrics] 再用它决定每格实际渲染几行，
/// 两者不可能再漂移。行高统一按 1.5 倍行距估算（中文字体的实际行距）。
class MonthCellMetrics {
  /// [height]：格内可用高（已扣除格子内外边距与内边距）；
  /// [scale]：实际渲染字号系数（见 [monthCellScale]）。
  const MonthCellMetrics({required this.height, required this.scale});

  final double height;
  final double scale;

  /// 每格最多几条任务条（U-2，v3.2.7：一次性任务优先，超出走 `+N`）。
  static const int maxChips = 2;

  /// 每格最多几行元信息（「+N」/ 专注 / 计划）。
  static const int maxMetaRows = 3;

  static const double _lineHeight = 1.5;

  /// P2-3′（v3.2.9 审计）：行数取整的容差（dp）。
  ///
  /// 高度估算与实际字形度量总有零点几 dp 的出入：审计探针实测格内高 84.999
  /// 时 `metaRows` 直接算成 0（「差 0.001dp 就整行消失」），而 85.0 时为 1。
  /// 这种刀锋判据会让「今日 / 非今日」这种本该一致的格子在临界点上分叉。
  /// 容差按下取整前补齐：多估的 ≤0.5dp 由外层 `FittedBox(scaleDown)` 兜底。
  static const double _fitTolerance = 0.5;

  /// 日期数字行（12px）。
  static const double dateFontSize = 12;

  /// 任务条 / 元信息行字号（10px）。
  static const double metaFontSize = 10;

  /// 格子上下内边距合计（Container padding 3 + 2）。
  static const double verticalPadding = 5;

  /// 格子四周外边距合计（Container margin 2 × 2）。
  static const double verticalMargin = 4;

  /// 任务条高度：文字行 + 上下内边距 4 + 边框 2 + 底距 2。
  static double chipHeightOf(double scale) =>
      metaFontSize * scale * _lineHeight + 8;

  /// 元信息行高度：文字行 + 上间距 1 + 行距余量 3。
  static double metaRowHeightOf(double scale) =>
      metaFontSize * scale * _lineHeight + 4;

  double get dateRowHeight => dateFontSize * scale * _lineHeight;

  double get chipHeight => chipHeightOf(scale);

  double get metaRowHeight => metaRowHeightOf(scale);

  double get _bodyHeight => height - dateRowHeight - 2;

  /// 放得下的任务条数（0..[maxChips]）。
  int get chipsFit {
    final n = ((_bodyHeight + _fitTolerance) / chipHeight).floor();
    return n.clamp(0, maxChips);
  }

  /// 任务条之后还能放几行元信息（0..[maxMetaRows]）。
  int get metaRows {
    final rest = _bodyHeight - chipsFit * chipHeight;
    final n = ((rest + _fitTolerance) / metaRowHeight).floor();
    return n < 0 ? 0 : (n > maxMetaRows ? maxMetaRows : n);
  }
}

/// 月格高度（P2-4 v3.2.7 / P3-4 v3.2.8 审计）。
///
/// **无条件下按内容与格宽取大**：`GridView` 给子项的是紧约束，格子高度不跟
/// 内容长就只能溢出。基准内容 = 日期行 + 2 条任务条 + 1 行元信息（最常见的
/// 「有任务且有计划占时」形态），其余行由 [MonthCellMetrics] 视剩余高度取舍。
///
/// 代价（如实记录）：默认字号下格子由「正方形（= 格宽 41.7dp）」变为约 94dp
/// —— 月视图从此需要少量滚动。这是「标题不被挤成 0 宽 + 内容不溢出」的必然
/// 代价；若后续要压回一屏，应减少 `maxChips` 而不是回到「格宽 = 格高」。
///
/// P2-3′（v3.2.9 审计）：今日 2px 边框已改画在 `foregroundDecoration`（不内缩
/// 子节点），因此本函数**不需要**为「今天」额外加高——所有日期的格内可用高
/// 现在完全相同，高度模型与实际渲染重新同源。
double monthCellExtent(BuildContext context, double cellWidth) {
  final scale = monthCellScale(context);
  final need = MonthCellMetrics.dateFontSize * scale * 1.5 +
      2 +
      MonthCellMetrics.maxChips * MonthCellMetrics.chipHeightOf(scale) +
      MonthCellMetrics.metaRowHeightOf(scale) +
      MonthCellMetrics.verticalPadding +
      MonthCellMetrics.verticalMargin;
  return need > cellWidth ? need : cellWidth;
}

/// 完成数 → 热力等级（0~4）。
int _level(int n) {
  if (n <= 0) return 0;
  if (n == 1) return 1;
  if (n == 2) return 2;
  if (n == 3) return 3;
  return 4;
}

/// 热力等级 → 颜色（level0 用轨道灰，其余用主题主色按透明度递增）。
Color _heatColor(int level, Color base, bool isDark) {
  switch (level) {
    case 0:
      return isDark ? AppColors.darkTrack : AppColors.lightTrack;
    case 1:
      return base.withAlpha(60);
    case 2:
      return base.withAlpha(110);
    case 3:
      return base.withAlpha(170);
    default:
      return base.withAlpha(235);
  }
}

/// 优先级 → 主色（与看板/首页配色一致）。
Color _priorityColor(Priority p, bool isDark) {
  if (p == Priority.high) return isDark ? AppColors.darkHigh : AppColors.lightHigh;
  if (p == Priority.medium)
    return isDark ? AppColors.darkMedium : AppColors.lightMedium;
  return isDark ? AppColors.darkLow : AppColors.lightLow;
}

/// 某天的专注记录区块（在日历「日期详情」底部展示）：列出当天结束的专注会话。
Widget _focusSectionForDay(BuildContext context, DateTime date, Color onBg) {
  final focus = Provider.of<FocusProvider>(context, listen: false);
  final sessions = focus.sessionsOn(date);
  if (sessions.isEmpty) return const SizedBox.shrink();
  final ext = appColors(context);
  // U7：用 ext.meta 替代硬编码的 lightMeta，暗色模式下「N 次」计数可读。
  final meta = ext.meta;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const SizedBox(height: 16),
      Row(
        children: [
          Icon(Symbols.timer, size: 16, color: ext.meta),
          const SizedBox(width: 6),
          Text('专注记录',
              style: TextStyle(
                  fontSize: 15, fontWeight: FontWeight.bold, color: onBg)),
          const Spacer(),
          Text('${sessions.length} 次',
              style: TextStyle(fontSize: 12, color: meta)),
        ],
      ),
      const SizedBox(height: 8),
      for (final s in sessions)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
            decoration: BoxDecoration(
              color: ext.chip,
              borderRadius: BorderRadius.circular(AppColors.cardRadius),
            ),
            child: Row(
              children: [
                Icon(
                  s.completed ? Symbols.local_fire_department : Symbols.timer,
                  size: 18,
                  color: ext.meta,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(s.taskTitle ?? '独立专注',
                          style: TextStyle(fontSize: 13, color: onBg),
                          overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 2),
                      Text(
                        '${TimeOfDay.fromDateTime(s.startedAt).format(context)} → '
                        '${TimeOfDay.fromDateTime(s.endedAt).format(context)}',
                        style: TextStyle(fontSize: 11, color: meta),
                      ),
                    ],
                  ),
                ),
                Text(formatFocusDuration(s.durationSec),
                    style: TextStyle(fontSize: 13, color: meta)),
              ],
            ),
          ),
        ),
    ],
  );
}
