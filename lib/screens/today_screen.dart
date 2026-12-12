import 'package:flutter/material.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';
import 'package:provider/provider.dart';
// U2-3：排程建议折叠态持久化（与看板分组态同一套 SharedPreferences 做法）。
import 'package:shared_preferences/shared_preferences.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/models/habit.dart';
import 'package:todolist/models/focus_session.dart';
import 'package:todolist/models/today.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/theme/tokens.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/screens/task_detail_screen.dart';
import 'package:todolist/screens/habit_screen.dart'
    show
        toggleHabitWithUndo,
        incrementWithCelebration,
        setTodayQuantityWithCelebration,
        kHabitRestDayLabel;
import 'package:todolist/widgets/top_app_bar.dart';
import 'package:todolist/services/app_nav.dart';
import 'package:todolist/services/schedule_advisor.dart';
import 'package:todolist/widgets/review_card.dart';
// P3-3（v3.2.7 审计）：今日核心格 KPI 与看板统计卡共用「放不下才降字号」实现。
import 'package:todolist/widgets/stat_card.dart' show KpiValueText;
import 'package:todolist/widgets/task_toggle_undo.dart';
import 'package:todolist/widgets/today_share_sheet.dart';

/// 今日聚合页：从首页「今日」摘要卡 push 进来。
///
/// 不新增 tab（6→7 会破坏 Material 3 的节奏），也不新增任何存储，
/// 数据在 build 时由三个 Provider 聚合出一份快照；勾选任务 / 打卡会即时反映（watch）。
class TodayScreen extends StatelessWidget {
  const TodayScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final task = context.watch<TaskProvider>();
    final focus = context.watch<FocusProvider>();
    final habit = context.watch<HabitProvider>();
    final today = TodayAggregate.fromProviders(task, focus, habit);

    final ext = appColors(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? AppColors.darkAccent : AppColors.lightPrimary;
    final onBg = Theme.of(context).colorScheme.onBackground;

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.background,
      body: SafeArea(
        child: Column(
          children: [
            TopAppBar(
              title: '今日',
              onBack: () => Navigator.of(context).pop(),
              actions: [
                IconButton(
                  onPressed: () => showTodayShareSheet(context, today: today),
                  icon: Icon(Symbols.ios_share, size: 24, color: onBg),
                  tooltip: '分享今日',
                  splashRadius: 20,
                ),
              ],
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(
                  AppColors.pagePadX,
                  8,
                  AppColors.pagePadX,
                  24,
                ),
                children: [
                  // 日期 chip
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    decoration: BoxDecoration(
                      color: ext.chip,
                      borderRadius: BorderRadius.circular(AppColors.chipRadius),
                    ),
                    child: Text(
                      today.dateLabel,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: accent,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 今日核心 2×2
                  ReviewSection(child: TodayCoreGrid(today: today, accent: accent)),
                  const SizedBox(height: 12),
                  // 今日待办（可勾选）
                  ReviewSection(
                    child: _TodoList(
                      today: today,
                      accent: accent,
                      // T3-2（v2.9.2 功能增强）：勾选完成带 10 秒撤销。
                      onToggle: (t) => toggleDoneWithUndo(context, task, t),
                    ),
                  ),
                  const SizedBox(height: 12),
                  // T1-1：今日排程建议（纯本地顺延预估，零新存储）
                  ReviewSection(
                    child: _ScheduleAdvisor(
                      today: today,
                      accent: accent,
                      ext: ext,
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 今日待打卡
                  ReviewSection(
                    child: _HabitList(
                      today: today,
                      accent: accent,
                      ext: ext,
                      // U2-2（v2.9.3 审计）：取消打卡改走带 10 秒撤销的入口，
                      // 与习惯列表圆圈同口径（此前轻点即撤、误触无提示）。
                      onToggle: (h) => toggleHabitWithUndo(context, habit, h),
                      // U3-1（v2.9.3 审计）：今日页「+1」改走与习惯页相同的
                      // 庆祝路径——达标那一刻有反馈，用户不再以为没生效。
                      onIncrement: (h) =>
                          incrementWithCelebration(context, habit, h),
                      // P3-9（v2.9.4 审计）：走带庆祝的包装（此前「设置数量」
                      // 直接调 provider，绕过 _maybeCelebrate，于是今日页 +1 会
                      // 庆祝、点「设数量」却毫无反馈）。
                      // U2-2：补可见入口后，这条路径今日页也可直达。
                      onSetQuantity: (h) =>
                          setTodayQuantityWithCelebration(context, habit, h),
                    ),
                  ),
                  const SizedBox(height: 12),
                  // 今日专注
                  ReviewSection(child: _FocusSummary(today: today, ext: ext)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 今日核心 2×2：今日待办 / 今日已完成 / 今日专注(分) / 习惯打卡。
/// U-2（v3.2.3 审计）：公开以便用 320dp / textScale 1.3 的 widget 用例钉死
/// 窄屏布局（此前是私有类，只能靠整页泵测，覆盖不到核心格子）。
class TodayCoreGrid extends StatelessWidget {
  final TodayAggregate today;
  final Color accent;
  const TodayCoreGrid({required this.today, required this.accent});

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    // U-A（v3.2.4 审计）：大字体时让格子随 textScale 增高，而不是缩小文字。
    final rawScale = MediaQuery.of(context).textScaler.scale(1);
    final textScale = rawScale > 1 ? rawScale : 1.0;
    final habitValue = today.habitExpected == 0
        ? '0'
        : '${today.habitDone}/${today.habitExpected}';
    final items = [
      // N-P3-1（v3.2.1 审计）：待办数直接取列表长度。旧写法 `todoCount −
      // completedToday` 在「今日完成」改为完成日口径后会把「提前完成未来任务」
      // 也算成今日已办的减项，数字偏小。
      _Item(value: '${today.pendingTasks.length}', label: '今日待办'),
      // U-2（v3.2.2 审计）：完成日口径会把「提前完成未来任务」也算进来，与
      // 「今日待办」不再满足加法关系，直接标注来源，避免用户以为两个数算错。
      // U-2 / U-3（v3.2.3 审计）：长标签「今日已完成（含提前完成）」在 320dp
      // 格子里必换行；且「含提前完成」会被理解成所有提前完成，实际只统计
      // 完成日 = 今天的任务。标签收短为「今日完成」，口径移入格外说明行。
      _Item(value: '${today.completedToday}', label: '今日完成'),
      _Item(value: '${today.focusMinutes}', label: '今日专注(分)'),
      _Item(value: habitValue, label: '习惯打卡'),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('今日核心',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        // U-3（v3.2.2 / v3.2.3 审计）：todoCount 此前在 lib/ 内零消费，只剩测试
        // 在断言。这里恢复展示位并点明两套口径：事件口径「今日事务」= 待办 +
        // 当日已办；完成数按勾选日统计，只含「今天勾选的未来任务」，不包括
        // 昨天提前勾选、今天到期的任务。
        Text('今日事务 ${today.todoCount} 项（待办 + 当日已办）',
            style: TextStyle(fontSize: 12, color: ext.meta)),
        Text('完成数按勾选日统计（含今日提前勾选）',
            style: TextStyle(fontSize: 11, color: ext.meta)),
        const SizedBox(height: 12),
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          // U-2（v3.2.3 审计）：2.2 在 320dp 下每格仅约 63px 高，大字体时
          // 数值 + 标签两行逼近 / 超过内区；放宽到 2.0 留出约 69px。
          // U-A（v3.2.4 审计）：2.0 的固定格子 + FittedBox 同样会缩回大字体；
          // 按 textScale 等比降低 aspect（格子变高），默认 scale 下仍是 2.0。
          childAspectRatio: 2.0 / textScale,
          children: [
            for (final it in items)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: ext.track.withOpacity(0.35),
                  borderRadius: BorderRadius.circular(AppColors.chipRadius),
                ),
                // U-A：去掉 FittedBox——大字体时由上面的 childAspectRatio
                // 让格子变高，文字按用户设定的 scale 原样渲染。
                // U-1（v3.2.6 审计）：去掉 FittedBox 时顺带丢了它原有的
                // `alignment: centerLeft`——`Column(mainAxisSize: min)` 在
                // GridView 的紧高度约束下被撑满，默认 `mainAxisAlignment.start`
                // 让内容从「垂直居中」变成贴顶（默认字号也会上移约 6px，
                // 与卡片内边距不对称）。显式 center，恢复旧版垂直居中。
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // P3-3（v3.2.7 审计）：与 [StatCard] 同源——此处此前是
                    // `maxLines: 1 + ellipsis`，320dp × textScale 2.0 下「100/100」
                    // 被截成「100/1…」，KPI 信息丢失。改为共享 [KpiValueText]：
                    // 放得下时按用户字号原样渲染，放不下才按比例缩小。
                    KpiValueText(
                      value: it.value,
                      fontSize: 20,
                      color: accent,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      it.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: ext.meta),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _Item {
  final String value;
  final String label;
  const _Item({required this.value, required this.label});
}

/// 今日待办（可勾选）。
class _TodoList extends StatelessWidget {
  final TodayAggregate today;
  final Color accent;
  final void Function(Task) onToggle;
  const _TodoList({
    required this.today,
    required this.accent,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final onBg = Theme.of(context).colorScheme.onBackground;
    final list = today.pendingTasks;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('今日待办',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        if (list.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text('今天已完成所有待办 🎉',
                style: TextStyle(fontSize: 13, color: ext.meta)),
          )
        else
          for (int i = 0; i < list.length; i++)
            _TodoTile(
              task: list[i],
              isLast: i == list.length - 1,
              accent: accent,
              onBg: onBg,
              meta: ext.meta,
              onToggle: onToggle,
            ),
      ],
    );
  }
}

class _TodoTile extends StatelessWidget {
  final Task task;
  final bool isLast;
  final Color accent;
  final Color onBg;
  final Color meta;
  final void Function(Task) onToggle;
  const _TodoTile({
    required this.task,
    required this.isLast,
    required this.accent,
    required this.onBg,
    required this.meta,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    // U6：整行点击进任务详情（与首页/看板交互一致）；勾选完成改由最左侧
    // 的 Checkbox 自身处理，不再让整行 toggle——避免误触「明明想看看详情、
    // 结果被勾掉了」。
    return InkWell(
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => TaskDetailScreen(taskId: task.id)),
      ),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: EdgeInsets.only(bottom: isLast ? 0 : 12),
        child: Row(
          children: [
            // U6：Checkbox 自身即可触发 toggle——保持原 _checkbox 视觉（空心
            // 边框圆角），点击区域仍由 InkWell 接管进入详情；改用 Checkbox
            // 是为了符合 a11y 预期（语义化勾选控件）。
            //
            // U2-5（v2.9.5 审计）：此前 `materialTapTargetSize: shrinkWrap` 把命中
            // 区压到约 18dp——远低于 Material 的 48dp 最小可点目标。勾选框与整行
            // InkWell（进详情）紧邻，瞄偏几像素就跳进详情页，与用户意图完全相反。
            // 处置：去掉 shrinkWrap，命中区回到 48dp。
            // 视觉密度用 `visualDensity: compact` 单独收敛——只压缩视觉，不动命中区
            // （Material 的正确分层：Density 影响视觉，TapTarget 影响命中）。
            Checkbox(
              value: task.done,
              visualDensity: VisualDensity.compact,
              onChanged: (_) => onToggle(task),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                task.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14, color: onBg),
              ),
            ),
            const SizedBox(width: 8),
            Text(_taskTime(task), style: TextStyle(fontSize: 11, color: meta)),
          ],
        ),
      ),
    );
  }
}

/// T1-1：今日「排程建议」卡。
///
/// 输入只是今日未完成待办（[TodayAggregate.pendingTasks]）与当前时刻，输出由
/// [buildScheduleAdvice] 这个纯函数算出「串行顺延」的预计起止时刻——不新增任何
/// 存储、不发任何网络请求，符合项目「严格离线」红线。
///
/// 展示三条信息：① 汇总（项数 / 总时长 / 预计完成时刻）；② 每条任务的预计时段与
/// 时长；③ 两类风险提示——「预计来不及」（超过截止时间）与「可能高估 / 低估」
/// （与累计专注时长比对，仅一次性任务，见 schedule_advisor 的 P2-3 口径）。
///
/// U2-4（v2.9.3 审计）：①全部完成时不再误报「今天没有待办」；②头部可点击折叠，
/// 收起明细行、保留汇总行（折叠态为会话内状态，不落盘）。
class _ScheduleAdvisor extends StatefulWidget {
  final TodayAggregate today;
  final Color accent;
  final AppColorsExt ext;
  const _ScheduleAdvisor({
    required this.today,
    required this.accent,
    required this.ext,
  });

  @override
  State<_ScheduleAdvisor> createState() => _ScheduleAdvisorState();
}

class _ScheduleAdvisorState extends State<_ScheduleAdvisor> {
  /// 最多展示的条目数：再多用户也读不完，且会把页面拉得很长。
  static const int _maxRows = 8;

  /// U2-3（v2.9.4 审计）：折叠态的持久化 key（与看板分组态 `kanban_board.dart`
  /// 同一套做法）。此前是纯 `State` 字段，而今日页由 `pages[_index]` 切换——
  /// 切到看板再回来会**重建**该 State，用户刚收起的明细又展开。
  /// P3-12（v2.9.6 审计）：Tab 保活后本页 State 已常驻不再重建，但持久化
  /// 仍保留——杀后台 / 冷启动时折叠态依旧需要恢复，注释前提同步更新。
  static const String _kCollapsedPrefsKey = 'schedule_advisor_collapsed';

  bool _collapsed = false;

  @override
  void initState() {
    super.initState();
    _restoreCollapsed();
  }

  /// U2-3：读取上次折叠态；读取失败静默保持默认（展开）。
  Future<void> _restoreCollapsed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_kCollapsedPrefsKey) ?? false;
      if (!mounted || saved == _collapsed) return;
      setState(() => _collapsed = saved);
    } catch (_) {
      // 偏好不可读：静默保持默认展开，不影响排程建议可用性。
    }
  }

  /// U2-3：切换折叠并落盘（落盘失败不影响当次切换）。
  void _toggleCollapsed() {
    setState(() => _collapsed = !_collapsed);
    SharedPreferences.getInstance().then((prefs) async {
      try {
        await prefs.setBool(_kCollapsedPrefsKey, _collapsed);
      } catch (_) {
        // 写入失败：仅本次不记忆。
      }
    }).catchError((_) {
      // 取实例失败：忽略。
    });
  }

  @override
  Widget build(BuildContext context) {
    final today = widget.today;
    final accent = widget.accent;
    final ext = widget.ext;
    final onBg = Theme.of(context).colorScheme.onBackground;
    final meta = ext.meta;
    final advice = buildScheduleAdvice(today.pendingTasks);
    final rows = advice.items.take(_maxRows).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // U2-4：头部可点折叠/展开，右侧给状态箭头。
        // U2-3：改走 _toggleCollapsed（同时落盘，切页回来仍保持折叠）。
        InkWell(
          onTap: _toggleCollapsed,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                Text('排程建议',
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w600)),
                const Spacer(),
                Text('截止 → 时长 → 优先级',
                    style: TextStyle(fontSize: 11, color: meta)),
                const SizedBox(width: 6),
                Icon(
                  _collapsed ? Symbols.expand_more : Symbols.expand_less,
                  size: 18,
                  color: meta,
                  semanticLabel: _collapsed ? '展开排程明细' : '收起排程明细',
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        // U2-4：完成态换文案——用户刚做完所有事，不该再被告知「没有待办」。
        Text(
          advice.isEmpty
              ? (today.completedToday > 0
                  ? '今日待办已全部完成'
                  : '今天没有待办，无需排程')
              : advice.summary,
          style: TextStyle(fontSize: 12, color: meta),
        ),
        if (!advice.isEmpty && !_collapsed) ...[
          const SizedBox(height: 10),
          for (int i = 0; i < rows.length; i++)
            _ScheduleRow(
              item: rows[i],
              isLast: i == rows.length - 1,
              accent: accent,
              onBg: onBg,
              meta: meta,
            ),
          if (advice.items.length > rows.length)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('另有 ${advice.items.length - rows.length} 项未列出',
                  style: TextStyle(fontSize: 11, color: meta)),
            ),
          if (advice.missedDueCount > 0) ...[
            const SizedBox(height: 8),
            _AdviceNote(
              // U3-3（v2.9.3 审计）：警示改用体系内的黑白样式（警示图标 + 正文色）。
              icon: Symbols.warning,
              color: onBg,
              text: '${advice.missedDueCount} 项按顺延预计会超过截止时间，'
                  '建议先处理最紧急的一项或缩短预估',
            ),
          ],
          if (advice.overrunMinutes > 0) ...[
            const SizedBox(height: 6),
            _AdviceNote(
              icon: Symbols.schedule,
              color: meta,
              text: '今天剩余时间预计不够，超出约 ${formatMinutes(advice.overrunMinutes)}',
            ),
          ],
          if (advice.guessedCount > 0) ...[
            const SizedBox(height: 6),
            _AdviceNote(
              icon: Symbols.info,
              color: meta,
              text: '${advice.guessedCount} 项未设预计时长，'
                  '按 ${advice.defaultMinutes} 分钟估算（可在任务里填写）',
            ),
          ],
        ],
      ],
    );
  }
}

/// 排程建议的一行：预计时段 + 标题 + 时长 + 风险/偏差标记。
class _ScheduleRow extends StatelessWidget {
  final ScheduleItem item;
  final bool isLast;
  final Color accent;
  final Color onBg;
  final Color meta;
  const _ScheduleRow({
    required this.item,
    required this.isLast,
    required this.accent,
    required this.onBg,
    required this.meta,
  });

  @override
  Widget build(BuildContext context) {
    final bias = item.biasLabel;
    // P3-5（v2.9.4 审计）：抑制偏差时给一行弱化说明，否则「重复任务什么都不显示」
    // 会被读成功能坏了。说明与偏差文案同处副标题行，弱化到 meta 灰。
    final biasNote = item.biasSuppressedNote;
    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 92,
            child: Text(
              item.windowLabel,
              style: TextStyle(fontSize: 12, color: accent, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.task.title.isEmpty ? '(无标题)' : item.task.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: onBg),
                ),
                const SizedBox(height: 2),
                Text(
                  <String>[
                    // 未显式设预估值时加「约」，避免把占位值伪装成用户设定。
                    '${item.explicit ? '' : '约 '}${formatMinutes(item.minutes)}',
                    if (item.missedDue) '预计超过截止',
                    if (bias != null) bias,
                    if (biasNote != null) biasNote,
                  ].join(' · '),
                  style: TextStyle(
                    fontSize: 11,
                    // U3-3（v2.9.3 审计）：超时标记回到黑白——正文色比 meta 更重，
                    // 不引入彩色也能形成层级。
                    color: item.missedDue ? onBg : meta,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 排程建议底部的说明行（图标 + 弱化文案）。
class _AdviceNote extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;
  const _AdviceNote({
    required this.icon,
    required this.color,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 6),
        Expanded(
          child: Text(text, style: TextStyle(fontSize: 11, color: color)),
        ),
      ],
    );
  }
}

/// 今日待打卡。
class _HabitList extends StatelessWidget {
  final TodayAggregate today;
  final Color accent;
  final AppColorsExt ext;
  final void Function(Habit) onToggle;
  /// T1-2：量化习惯的「+1」快速累加。
  final void Function(Habit) onIncrement;
  /// U2-2：量化习惯的「设数量」（可发现的可见入口，不再依赖长按）。
  final void Function(Habit) onSetQuantity;
  const _HabitList({
    required this.today,
    required this.accent,
    required this.ext,
    required this.onToggle,
    required this.onIncrement,
    required this.onSetQuantity,
  });

  @override
  Widget build(BuildContext context) {
    final onBg = Theme.of(context).colorScheme.onBackground;
    final list = today.habits;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('今日待打卡',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        // P3-6（v2.9.3 审计）：量化习惯的「今日合计」叙事入口——
        // 此前 [TodayAggregate.habitValueToday] / [habitValueTarget] 定义后零消费。
        if (today.habitValueTarget > 0)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '量化合计 · 今日 ${today.habitValueToday}/${today.habitValueTarget}',
              style: TextStyle(fontSize: 12, color: ext.meta),
            ),
          ),
        const SizedBox(height: 12),
        if (list.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            // U20：空状态从纯文字改为可操作入口——点「去创建」跳到习惯 Tab。
            child: Row(
              children: [
                Text('还没有习惯，去添加一个吧',
                    style: TextStyle(fontSize: 13, color: ext.meta)),
                const SizedBox(width: 10),
                TextButton.icon(
                  onPressed: () => AppNav.jumpToTab(4),
                  style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8)),
                  icon: const Icon(Symbols.add, size: 16),
                  label: const Text('去创建'),
                ),
              ],
            ),
          )
        else
          for (int i = 0; i < list.length; i++)
            _HabitTile(
              status: list[i],
              isLast: i == list.length - 1,
              accent: accent,
              onBg: onBg,
              meta: ext.meta,
              onToggle: onToggle,
              onIncrement: onIncrement,
              onSetQuantity: onSetQuantity,
            ),
      ],
    );
  }
}

class _HabitTile extends StatelessWidget {
  final TodayHabitStatus status;
  final bool isLast;
  final Color accent;
  final Color onBg;
  final Color meta;
  final void Function(Habit) onToggle;
  final void Function(Habit) onIncrement;
  /// U2-2（v2.9.4 审计）：今日页补「设数量」入口（列表侧已有可点的 ✎，
  /// 今日页此前只能长按计数器——触屏上长按不可发现，等于没有入口）。
  final void Function(Habit) onSetQuantity;
  const _HabitTile({
    required this.status,
    required this.isLast,
    required this.accent,
    required this.onBg,
    required this.meta,
    required this.onToggle,
    required this.onIncrement,
    required this.onSetQuantity,
  });

  @override
  Widget build(BuildContext context) {
    final canCheckIn = status.shouldCheckIn;
    final checked = status.checked;
    final quantified = status.habit.isQuantified;
    // T1-2：量化习惯的按钮语义是「+1 累加」（喝了再点一次），
    // 与布尔习惯的「打卡 / 取消打卡」不同；达标后用文案与图标区分，不再改行为。
    final met = status.met;
    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 12),
      child: Row(
        children: [
          Text(status.habit.emoji, style: const TextStyle(fontSize: 18)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  status.habit.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, color: onBg),
                ),
                if (quantified && canCheckIn)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            // P3-6（v2.9.5 审计）：休息日右侧已改显「今天不打卡」，
                            // 这里却仍报「今日 0/8」——同一行自相矛盾。统一读
                            // [canCheckIn]（= `shouldCheckInOn`），与列表侧
                            // `restDay ? '休息' : '$value/$target'` 同一语义。
                            // U3-1 / P3-4（v2.9.6 审计）：休息日整块 meta 不再渲染
                            // ——按钮位已显示共享常量 [kHabitRestDayLabel]
                            // （原「今日休息」，四种写法之一），不再同屏重复。
                            // A3（v3.1.1 功能增强）：x/y 与单位统一走
                            // [Habit.progressLabelOf] 单一真源（含单位后缀）。
                            met
                                ? '今日 ${status.habit.progressLabelOf(status.value)} · 已达标'
                                : '今日 ${status.habit.progressLabelOf(status.value)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight:
                                  met ? FontWeight.w600 : FontWeight.normal,
                              color: met ? accent : meta,
                            ),
                          ),
                        ),
                        // U2-2（v2.9.4 审计）：可见的「设数量」入口。
                        // 此前今日页只能**长按**计数器改数量——触屏上长按不可发现，
                        // 报告已点名「手机用户（主要受众）仍需靠猜」。这里给常驻 ✎，
                        // 与习惯列表侧（v2.9.3 已加）保持同一形态。
                        // 休息日禁用：与「+1」同口径（不写计划外记录）。
                        IconButton(
                          onPressed: canCheckIn
                              ? () => onSetQuantity(status.habit)
                              : null,
                          icon: Icon(Symbols.edit, size: 14),
                          color: meta,
                          // U3-1：命中区补到 48dp。
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          padding: const EdgeInsets.all(12),
                          visualDensity: VisualDensity.compact,
                          tooltip: '设置今日数量',
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (!canCheckIn)
            // U3-1（v2.9.6 审计）：休息日文案走共享常量（原裸字面「今天不打卡」）。
            Text(kHabitRestDayLabel,
                style: TextStyle(fontSize: 12, color: meta))
          else
            SizedBox(
              // U3-1（v2.9.4 审计）：此前是 `height: 31`——比 Material 最小
              // 可点目标 48 小了 17px，触屏上「+1」明显难点中。改为 48。
              // 按钮自身用 `minimumSize` 撑满，视觉重量靠 padding 控制，
              // 不再用外层 SizedBox 去裁剪命中区。
              height: 48,
              child: quantified
                  ? FilledButton.icon(
                      // 已达标后仍允许继续累加（记录超额量），只是视觉上弱化。
                      onPressed: () => onIncrement(status.habit),
                      icon: const Icon(Symbols.add, size: 14),
                      label: const Text('+1', style: TextStyle(fontSize: 12)),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        // U3-1：撑满 48dp 命中区（视觉上仍是紧凑胶囊，
                        // 因为按钮背景与内边距不变，只是命中区变高）。
                        minimumSize: const Size(0, 48),
                        backgroundColor: met ? accent.withValues(alpha: 0.18) : null,
                        foregroundColor: met ? accent : null,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppColors.chipRadius),
                        ),
                      ),
                    )
                  : checked
                      ? OutlinedButton.icon(
                          onPressed: () => onToggle(status.habit),
                          icon: Icon(Symbols.check, size: 14, color: accent),
                          label: Text('已打卡',
                              style: TextStyle(fontSize: 12, color: accent)),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            minimumSize: const Size(0, 48),
                            shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(AppColors.chipRadius),
                            ),
                            side: BorderSide(color: accent),
                          ),
                        )
                      : FilledButton(
                          onPressed: () => onToggle(status.habit),
                          child: const Text('打卡', style: TextStyle(fontSize: 12)),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            minimumSize: const Size(0, 48),
                            shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(AppColors.chipRadius),
                            ),
                          ),
                        ),
            ),
        ],
      ),
    );
  }
}

/// 今日专注：summary + 进度条 + 会话行。
class _FocusSummary extends StatelessWidget {
  final TodayAggregate today;
  final AppColorsExt ext;
  const _FocusSummary({required this.today, required this.ext});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = isDark ? AppColors.darkAccent : AppColors.lightPrimary;
    final onBg = Theme.of(context).colorScheme.onBackground;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('今日专注',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        Text(
          '今日专注 ${today.focusMinutes} 分 / 目标 ${today.focusGoalMinutes} 分',
          style: TextStyle(fontSize: 13, color: ext.meta),
        ),
        const SizedBox(height: 8),
        Container(
          height: 8,
          decoration: BoxDecoration(
            color: ext.track,
            borderRadius: BorderRadius.circular(AppColors.progressRadius),
          ),
          child: FractionallySizedBox(
            widthFactor: today.focusProgress,
            alignment: Alignment.centerLeft,
            child: Container(
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(AppColors.progressRadius),
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (today.sessions.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text('今天还没有专注记录',
                style: TextStyle(fontSize: 13, color: ext.meta)),
          )
        else
          for (int i = 0; i < today.sessions.length; i++)
            _SessionRow(
              session: today.sessions[i],
              isLast: i == today.sessions.length - 1,
              onBg: onBg,
              meta: ext.meta,
            ),
      ],
    );
  }
}

class _SessionRow extends StatelessWidget {
  final FocusSession session;
  final bool isLast;
  final Color onBg;
  final Color meta;
  const _SessionRow({
    required this.session,
    required this.isLast,
    required this.onBg,
    required this.meta,
  });

  @override
  Widget build(BuildContext context) {
    final h = session.startedAt.hour.toString().padLeft(2, '0');
    final m = session.startedAt.minute.toString().padLeft(2, '0');
    final durMin = (session.durationSec / 60).round();
    final detail = session.taskTitle ?? '独立专注';
    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 8),
      child: Row(
        children: [
          Text('$h:$m · 专注 ${durMin}分',
              style: TextStyle(fontSize: 12, color: onBg)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              detail,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: meta),
            ),
          ),
        ],
      ),
    );
  }
}

/// 任务行右侧时间文案：有截止时间显示 HH:mm；重复无截止显示重复摘要；否则「全天」。
String _taskTime(Task t) {
  final due = t.dueDate;
  if (due != null) {
    // L22（v3.0.8 审计）：纯日期形态（23:59 = 当天截止）显示「全天」而非
    // "23:59"——与日历 / 任务行同口径（同一事实两套呈现的最后一处）。
    if (dueIsPureDateForm(due)) return '全天';
    final h = due.hour.toString().padLeft(2, '0');
    final m = due.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }
  // P3-2（v2.9.1 审计）：已「结束重复」的任务（repeat 字段仍在、repeatUntil 已过）
  // 不能再显示「每天 / 每周 一、三」这类规则文案——它会同时落进「今天 / 未来」分区并
  // 静默不提醒，用户会以为「结束重复」没生效。U3（v2.9.0 审计）已在任务行加了
  // 「已结束重复」角标，此处是同一口径的横向推广。
  if (t.repeatEnded) return '已结束重复';
  if (t.isRepeating) return t.repeatSummary;
  return '全天';
}
