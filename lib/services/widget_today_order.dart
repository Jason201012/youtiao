/// U-3（v3.3.8 审计）：桌面小组件「今日相关」任务排序的 Dart 纯函数镜像。
///
/// 原生侧 `TodayWidgetProvider.kt` 的 `bucketOf` + `sortWith` + `take(MAX_ITEMS)`
/// 与这里逐条同口径：
///  1. 置顶（`pinned`）优先；
///  2. 分段：循环命中今天 / 一次性今天到期（0）→ 无截止（1）→ 已逾期（2）；
///  3. 段内按 `order` 升序；
///  4. 只展示前 [widgetTodayMaxItems] 条，其余计入 `more`（桌件头部显示「+N 更多」）。
///
/// 旧排序只按「置顶 → order 升序 → 取 8 条」，长期存在的无截止任务因创建最早
/// （order 最小）恒排最前，会把今天真正到期 / 循环命中的任务挤出 8 条名额。
/// 抽成纯函数是为了能在 Dart 侧做行为级单测（Kotlin 源码文本断言不执行逻辑）。
library;

import 'package:todolist/models/task.dart';

/// 桌面小组件最多展示的任务条数（与 Kotlin `MAX_ITEMS` 一致）。
const int widgetTodayMaxItems = 8;

/// 排序分段：0 = 循环命中今天 / 一次性今天到期，1 = 无截止，2 = 已逾期。
///
/// 传入的 [task] 应已通过「今日相关 + 未完成」筛选（与桌件 candidates 同集合），
/// 因此这里不再重复判定 skipDates / pausedUntil / 完成态。
int widgetTodayBucket(Task task, DateTime today) {
  if (task.repeat != RepeatType.none) return 0;
  final due = task.dueDate;
  if (due == null) return 1;
  final sameDay = due.year == today.year &&
      due.month == today.month &&
      due.day == today.day;
  return sameDay ? 0 : 2;
}

/// 对候选任务按桌件口径排序并截断到 [maxItems]。
///
/// 返回 `(shown: 展示列表, more: 被截断条数)`。
({List<Task> shown, int more}) orderWidgetTodayTasks(
  List<Task> candidates,
  DateTime today, {
  int maxItems = widgetTodayMaxItems,
}) {
  final sorted = List<Task>.of(candidates);
  final bucket = <String, int>{
    for (final t in sorted) t.id: widgetTodayBucket(t, today),
  };
  sorted.sort((a, b) {
    if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
    final ba = bucket[a.id] ?? 0;
    final bb = bucket[b.id] ?? 0;
    if (ba != bb) return ba.compareTo(bb);
    return a.order.compareTo(b.order);
  });
  final shown = sorted.take(maxItems < 0 ? 0 : maxItems).toList();
  return (shown: shown, more: sorted.length - shown.length);
}
