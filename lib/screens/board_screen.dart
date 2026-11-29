import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';
import 'package:provider/provider.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/theme/tokens.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/widgets/top_app_bar.dart';
import 'package:todolist/widgets/command_palette_button.dart';
import 'package:todolist/widgets/completion_ring.dart';
import 'package:todolist/widgets/stat_card.dart';
import 'package:todolist/widgets/category_progress.dart';
import 'package:todolist/widgets/trend_stats.dart';
import 'package:todolist/widgets/focus_trend_stats.dart';
import 'package:todolist/widgets/priority_distribution.dart';
import 'package:todolist/widgets/guard_status_card.dart';
import 'package:todolist/widgets/kanban_board.dart';
import 'package:todolist/widgets/share_sheet.dart';

class BoardScreen extends StatelessWidget {
  const BoardScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final onBg = Theme.of(context).colorScheme.onBackground;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final progressColor = isDark ? AppColors.darkAccent : AppColors.lightPrimary;
    final today = DateFormat('M月d日').format(DateTime.now());

    return Column(
      children: [
        TopAppBar(
          title: '看板',
          actions: [
            // U4：命令面板移动端入口。
            const CommandPaletteButton(currentIndex: 1),
            // 分享：把看板数据生成一张长图，可保存到相册或直接分享
            IconButton(
              onPressed: () => showShareSheet(context),
              icon: Icon(Symbols.ios_share, size: 24, color: onBg),
              tooltip: '分享看板',
              splashRadius: 20,
            ),
          ],
        ),
        Expanded(
          child: Consumer<TaskProvider>(
            builder: (context, provider, _) {
              final focus = context.watch<FocusProvider>();
              final rate = provider.todayCompletionRate;
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  AppColors.pagePadX,
                  8,
                  AppColors.pagePadX,
                  20,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 概览（标题改为「概览」，统计为全局口径，与数字一致）
                    Padding(
                      padding: const EdgeInsets.only(bottom: AppColors.contentGap),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text('概览',
                              style: TextStyle(
                                  fontSize: 20, fontWeight: FontWeight.bold, color: onBg)),
                          Text(today,
                              style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w500,
                                  color: ext.meta)),
                        ],
                      ),
                    ),
                    // 完成率卡片
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surface,
                        borderRadius: BorderRadius.circular(AppColors.cardRadius),
                      ),
                      child: Row(
                        children: [
                          CompletionRing(
                              value: rate, centerText: '${(rate * 100).round()}%'),
                          const SizedBox(width: 16),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                // N-P3-1（v3.2.1 审计）：本卡片的分子分母必须同域
                                // （当日事件完成数 / 当日事件总数），否则「今日完成」
                                // 改成完成日口径后会出现 >100% 的完成率。用户可见的
                                // 「今日完成」统一走下方统计网格的「今日完成」卡。
                                Text('当日事件完成',
                                    style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                        color: ext.meta)),
                                Text(
                                    '${provider.todayEventsCompleted} / ${provider.todayEventTotal}',
                                    style: TextStyle(
                                        fontSize: 30,
                                        fontWeight: FontWeight.bold,
                                        color: progressColor)),
                                Text('当日任务完成率',
                                    style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                        color: ext.meta)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: AppColors.contentGap),
                    // 后台提醒守护状态卡
                    GuardStatusCard(enabled: provider.backgroundGuardEnabled),
                    const SizedBox(height: AppColors.contentGap),
                    // 统计网格（可点击跳首页筛选）：当日事件总数 / 当日已完成 / 逾期
                    Row(
                      children: [
                        Expanded(
                          child: StatCard(
                            value: '${provider.todayEventTotal}',
                            label: '当日事件总数',
                            valueColor: onBg,
                            // P2-5（v3.2.0 审计）：卡片统计的是「当日事件」，
                            // 点击应跳到同范围的过滤视图，而非全部任务。
                            onTap: () => provider.requestHomeWithFilter(
                                TaskFilter.todayEvents),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: StatCard(
                            value: '${provider.todayCompleted}',
                            // N-P3-1（v3.2.1 审计）：口径改名「今日完成」——按完成日
                            // 统计，与首页「今日完成」筛选、晚简报同一句话。
                            label: '今日完成',
                            // U-1（v3.2.2 审计）：与大卡「当日事件完成」并列时
                            // 必须点明口径，否则用户会拿两个不同分母的完成数互减。
                            subtitle: '按勾选日统计',
                            valueColor: progressColor,
                            // P2-5（v3.2.0 审计）：同上，跳「仅当日已完成」。
                            onTap: () => provider.requestHomeWithFilter(
                                TaskFilter.todayDone),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: StatCard(
                            value: '${provider.overdue}',
                            label: '逾期',
                            valueColor: AppColors.lightHigh,
                            onTap: () =>
                                provider.requestHomeWithFilter(TaskFilter.overdue),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    // 优先级分布
                    PriorityDistribution(counts: provider.priorityCounts),
                    const SizedBox(height: 24),
                    // 分类进度
                    CategoryProgress(progress: provider.categoryProgress()),
                    const SizedBox(height: 24),
                    // 完成趋势 + 连续打卡（周/月/年 + streak）
                    TrendStats(
                      tasks: provider.tasks,
                      currentStreak: provider.currentStreak,
                      longestStreak: provider.longestStreak,
                    ),
                    const SizedBox(height: 24),
                    // 专注趋势（周/月/年 + 今日专注 hero），与专注 Tab 呼应
                    FocusTrendStats(focus: focus),
                    const SizedBox(height: 24),
                    // 看板三列（拖拽 / 点击切换状态）
                    const KanbanBoard(),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
