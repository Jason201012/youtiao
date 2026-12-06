/// 多选批量编辑 / 逾期一键顺延（P0-1 / P0-2，纯离线）。
///
/// 早期多选模式只有「批量删除」一个动作，5 个作业统一顺延三天、10 个任务统一打
/// 标签这类高频操作只能逐条点开编辑。这里补上批量操作的安全子集：
/// 改截止日期 / 改优先级 / 改分类 / 追加标签 / 置顶取消置顶。
///
/// 实现上全部收敛到 [TaskProvider.batchUpdate]，落库、拼音重算、提醒重排都复用
/// 既有 [TaskProvider.updateTask] 链路，不新增持久化路径。
library;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/theme/app_theme.dart';
import 'package:todolist/theme/tokens.dart';
import 'package:todolist/widgets/past_due_guard.dart';
import 'package:todolist/widgets/sheet_message.dart';

class BatchEditSheet {
  /// 打开批量编辑面板，返回本次编辑的凭据（`batchId` + 实际更新条数）；
  /// 用户取消则为 null。
  ///
  /// U1-2（v2.9.5 审计）：改返回 [BatchEditResult] 而非裸 `int`——调用方需要
  /// `batchId` 才能做**定向**撤销（点哪条横幅的「撤销」就撤销那次编辑，
  /// 而非「最近一次」；SnackBar 是队列展示的，两条横幅可同时在列）。
  static Future<BatchEditResult?> show(
      BuildContext context, List<String> ids) async {
    if (ids.isEmpty) return null;
    return showModalBottomSheet<BatchEditResult>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SheetMessageHost(child: _BatchEditBody(ids: ids)),
    );
  }

  /// P3-4（v3.2.3 审计）：截止日期维度的**唯一 transform**。
  ///
  /// 重复任务对「改期」（today / tomorrow / +N 天）仍跳过日期维度，但「清除」
  /// 语义不同——它只移除展示 / 逾期判据字段，不改变循环落点，因此对重复任务
  /// 同样生效。旧实现把 clear 一并跳过，用户明确选了「清除」却什么都没发生，
  /// 零变更提示还建议「仅此一次改期」（该入口并不能清除截止日期）。
  static Task applyDueChange(
    Task t, {
    required BatchDueMode mode,
    required DateTime today,
    int? days,
  }) {
    if (mode == BatchDueMode.keep) return t;
    if (t.isRepeating && mode != BatchDueMode.clear) return t;
    switch (mode) {
      case BatchDueMode.today:
        return t.shiftedToDay(today);
      case BatchDueMode.tomorrow:
        // P3-2（v3.2.1 审计）：日历日加法，避免 DST 地区「明天」落到今天。
        return t.shiftedToDay(addCalendarDays(today, 1));
      case BatchDueMode.plusDays:
        // P2-1：各自 dueDate + N 天，保留原时分（整段平移见 Task.shiftedToDay）。
        final d = t.dueDate;
        return days != null && d != null
            ? t.shiftedToDay(addCalendarDays(d, days))
            : t;
      case BatchDueMode.clear:
        // N-P3-3（v3.2.1 审计）：清空截止必须同时清开始时间，否则留下
        // 「有开始无截止」的不可见任务（日历要求 dueDate 非空）。
        return t.copyWith(dueDate: null, startDate: null);
      case BatchDueMode.keep:
        return t;
    }
  }

  /// N2-P2-1 / N2-P3-7（v3.2.2 审计）：批量编辑的**预演**纯函数。
  ///
  /// 返回 `(将更新, 完全无变化, 日期跳过的重复任务, 无截止被跳过,
  /// 日期跳过且完全无变化, 无截止且完全无变化, 无截止但其它字段已更新)`。
  /// 第五项是 P3-3 新增：把「日期跳过」作为
  /// 「无变化」的子集表达，避免同一条重复任务在确认文案里被说两次。
  ///
  /// P2-A（v3.2.4 审计）：第四项不再藏在 `changed == false` 分支里——
  /// 「无截止 + 明天 + 高优先级」的任务会因优先级被计入「将更新」，旧实现
  /// 却漏报「日期未设置」，直接造成文案与事实相反。现在只要日期维度生效且
  /// 任务无截止，就无论其它字段是否变化一律计数。
  ///
  /// P2-2（v3.2.5 审计）：第四项（无截止总数）与 `unchanged` 在混合场景下
  /// **不再有子集关系**——它既可能包含已被其它字段更新的任务。旧文案把总数
  /// 写进「无变化 N 项（其中 …）」，出现「无变化 1 项（其中 2 条…）」的
  /// 条数倒挂。这里把总数拆成第六 / 第七项（互斥且各有归属），文案按归属取用；
  /// 第四项保留为总数，供零变更原因与 `BatchEditResult` 兼容。
  ///
  /// 判据与 [TaskProvider.batchUpdateAs] 共用 [TaskProvider.batchTransformChanged]，
  /// 因此确认弹窗的「将更新 N 项」与实际落库结果严格一致。
  static (int, int, int, int, int, int, int) previewChanges(
    List<Task> targets,
    Task Function(Task) transform, {
    required bool dateChanging,
  }) {
    var willUpdate = 0;
    var noDueTotal = 0;
    var noDueUnchanged = 0;
    var dateSkippedUnchanged = 0;
    for (final t in targets) {
      final next = transform(t);
      final changed = TaskProvider.batchTransformChanged(t, next);
      // P2-A（v3.2.4 审计）：无截止计数与「本次是否因其它字段变化」正交。
      // 重复任务的日期跳过已有独立口径，这里只统计非重复任务的「无截止」。
      final noDue = dateChanging && !t.isRepeating && t.dueDate == null;
      if (noDue) noDueTotal++;
      if (changed) {
        willUpdate++;
      } else if (noDue) {
        // P2-2：无截止且完全没变化——「其中」只能用它，条数必然 ≤ unchanged。
        noDueUnchanged++;
      } else if (dateChanging && t.isRepeating) {
        dateSkippedUnchanged++;
      }
    }
    final dateSkipped = dateChanging
        ? targets.where((t) => t.isRepeating).length
        : 0;
    return (
      willUpdate,
      targets.length - willUpdate,
      dateSkipped,
      noDueTotal,
      dateSkippedUnchanged,
      noDueUnchanged,
      noDueTotal - noDueUnchanged,
    );
  }

  /// N2-P3-7（v3.2.2 审计）：零变更时按真实原因给文案。
  ///
  /// 旧实现只有「已是目标状态」一句，对「全为重复任务」「全无截止任务」都不成立；
  /// 反过来「全是重复任务」的一句又把「没选日期却也什么都没选」误说成重复任务问题。
  ///
  /// P3-A（v3.2.4 审计）：`clear` 也是一种日期维度选择（不适用「改期」的
  /// dateChanging 口径）。全无日期时零变更的真实原因是「已经清空」，旧实现
  /// 因 `dateChanging == false` 误报「未选择任何要修改的维度」，直接否定用户操作。
  static String noChangeReason({
    required int total,
    required bool dateChanging,
    required bool otherDims,
    required int dateSkipped,
    required int noDueSkipped,
    bool clearSelected = false,
  }) {
    if (!dateChanging && !clearSelected && !otherDims) {
      return '未选择任何要修改的维度';
    }
    if (clearSelected && !otherDims && total > 0) {
      return '$total 条均已无截止日期与开始时间，无需清除';
    }
    if (dateChanging && !otherDims && total > 0 && dateSkipped == total) {
      return '$total 条均为重复任务，日期改动请在详情页使用「仅此一次改期」';
    }
    if (dateChanging && total > 0 && noDueSkipped == total) {
      return '$total 条均无截止日期，无法按所选日期改动';
    }
    if (dateChanging &&
        total > 0 &&
        dateSkipped + noDueSkipped == total) {
      return '所选任务为重复任务或无截止日期，本次没有可实际生效的改动';
    }
    return '所选项已是目标状态';
  }

  /// P3-2 / P3-3（v3.2.3 审计）：确认弹窗文案的唯一真源。
  ///
  /// 「日期跳过」只在属于 [unchanged] 时作为子集说明；确有通过其它字段被更新的
  /// 重复任务时，才单独列一行，并且仅在 [otherDims] 为真时说「其它字段照常生效」。
  ///
  /// P2-A（v3.2.4 审计）：无截止提示不再锁死在 `unchanged > 0` 分支——
  /// 「无截止 + 改优先级」时全部任务都会被更新，但日期仍未设置，必须提示。
  ///
  /// P2-2（v3.2.5 审计）：入参由「无截止总数」拆成 [noDueUnchanged] 与
  /// [noDueUpdated]。旧实现把总数写进「无变化 N 项（其中 …）」的括号里，
  /// 混合场景（1 条无截止被更新 + 1 条无截止无变化）会输出
  /// 「无变化 1 项（其中 2 条无截止日期…）」——条数相加超过所选条数。
  /// 现在两个数各归其主：被更新的进「将更新 N 项（其中 …）」，无变化的进
  /// 「无变化 N 项（其中 …）」，任一句的括号内数字都不超过其父项。
  static String confirmationMessage({
    required int count,
    required int willUpdate,
    required int unchanged,
    required int dateSkipped,
    required int dateSkippedUnchanged,
    required int noDueUnchanged,
    required int noDueUpdated,
    required bool otherDims,
    required bool plusDays,
  }) {
    final b = StringBuffer('已选 $count 项：将更新 $willUpdate 项');
    if (noDueUpdated > 0) {
      // P2-A：用户选了「明天」却只改了优先级——日期没设，必须说清。
      b.write('（其中 $noDueUpdated 条无截止日期，未设置日期）');
    }
    if (unchanged > 0) {
      final reasons = <String>[];
      if (dateSkippedUnchanged > 0) {
        reasons.add('$dateSkippedUnchanged 条为重复任务，日期未改动');
      }
      if (noDueUnchanged > 0) {
        reasons.add('$noDueUnchanged 条无截止日期且其它所选字段无变化');
      }
      b.write('，无变化 $unchanged 项');
      if (reasons.isNotEmpty) b.write('（其中 ${reasons.join('；')}）');
    }
    final updatedWithDateSkipped = dateSkipped - dateSkippedUnchanged;
    if (updatedWithDateSkipped > 0) {
      b.write('；$updatedWithDateSkipped 条重复任务的日期未改动');
      if (otherDims) b.write('（其它已选字段照常生效）');
    }
    if (plusDays) b.write('（按「+N 天」顺延截止日期）');
    b.write('。此操作可被撤销。');
    return b.toString();
  }

  /// P3-2（v3.2.3 审计）：成功横幅文案的唯一真源。
  ///
  /// `noDueSkipped` 此前只在零变更原因里出现，混合「明天 + 高优先级」时用户
  /// 完全看不到「无截止任务的日期没有设置」。这里与 `dateSkipped` 一并带出。
  ///
  /// P2-2（v3.2.5 审计）：入参由总数改为 [noDueUpdated]，并统一收进一个括号
  /// ——旧文案「已更新 1 条任务；2 条无截止任务未设置日期」用分号并列两个
  /// 数字，读起来像「一共 3 条」，而其中 1 条本身就是那 2 条之一。
  static String successMessage({
    required int count,
    required int dateSkipped,
    required int noDueUpdated,
  }) {
    final notes = <String>[];
    if (noDueUpdated > 0) notes.add('其中 $noDueUpdated 条无截止日期，未设置日期');
    if (dateSkipped > 0) notes.add('$dateSkipped 条重复任务的日期未改动');
    if (notes.isEmpty) return '已更新 $count 条任务';
    return '已更新 $count 条任务（${notes.join('；')}）';
  }
}

/// 批量编辑的返回值（[TaskProvider.batchUpdateAs] 的 `(batchId, count, saved)`
/// 具名化）。
///
/// [batchId] 供 [TaskProvider.undoBatchEdit] 定向撤销；[count] 为实际更新条数；
/// [saved] 为本次批量落盘是否成功（P2-2，v3.0.7 审计——旧实现丢弃 `_persist()`
/// 结果，DB 异常时横幅照弹、重启回退且零反馈；无实际变更时恒 true）。
///
/// N2-P2-1 / N2-P3-7（v3.2.2 审计）：把旧的单字段 `skippedRepeating` 拆成三个
/// 互不混淆的口径：
/// - [dateSkipped]：日期维度对重复任务无效而跳过的条数（**其它已选字段照常生效**，
///   不能说成「整条已跳过」）；
/// - [noDueSkipped]：因无截止日期而无法按日期改动的条数（总数）；
/// - [unchanged]：transform 预演后完全无字段变化的条数。
/// [noChangeReason] 由弹层按实际选择给出，文案不再把「无截止」误说成「已是目标状态」。
///
/// P2-2（v3.2.5 审计）：[noDueSkipped] 只作总数保留（零变更原因用它判「全无截止」），
/// 成功横幅改用 [noDueUpdated]——它是「无截止但其它字段已被更新」的条数，必然
/// ≤ [count]，与 [noDueUnchanged]（无截止且完全无变化）互斥且并集 = [noDueSkipped]。
class BatchEditResult {
  final int batchId;
  final int count;
  final bool saved;
  final int dateSkipped;
  final int noDueSkipped;
  final int unchanged;
  final int noDueUnchanged;
  final int noDueUpdated;
  final String? noChangeReason;
  const BatchEditResult(
    this.batchId,
    this.count, {
    this.saved = true,
    this.dateSkipped = 0,
    this.noDueSkipped = 0,
    this.unchanged = 0,
    this.noDueUnchanged = 0,
    this.noDueUpdated = 0,
    this.noChangeReason,
  });
}

/// 截止日期改动模式。
enum BatchDueMode { keep, today, tomorrow, plusDays, clear }

class _BatchEditBody extends StatefulWidget {
  final List<String> ids;
  const _BatchEditBody({required this.ids});

  @override
  State<_BatchEditBody> createState() => _BatchEditBodyState();
}

class _BatchEditBodyState extends State<_BatchEditBody> {
  BatchDueMode _due = BatchDueMode.keep;
  final TextEditingController _daysCtl = TextEditingController(text: '3');
  final TextEditingController _tagCtl = TextEditingController();
  Priority? _priority;
  Category? _category;

  /// 置顶：null=不改，true=全部置顶，false=全部取消置顶
  bool? _pinned;

  /// P2-1（v3.0.8 审计）：应用中守卫——v3.0.7 把 batchUpdateAs 异步化后出现
  /// 窗口：确认弹窗关闭后、await 落库期间「应用」按钮仍可点，第二次确认会对
  /// **已经平移过的**任务再平移一次（日期变成 +2N），并产生两条撤销记录与
  /// 二次 pop 风险（该窗口在 batchUpdateAs 同步时基本不存在）。
  bool _applying = false;

  @override
  void dispose() {
    _daysCtl.dispose();
    _tagCtl.dispose();
    super.dispose();
  }

  Future<void> _apply() async {
    // P2-1（v3.0.8 审计）：防重入（见 [_applying]）——覆盖「确认对话框显示
    // 期间 + await 落库期间」整个窗口。
    if (_applying) return;
    setState(() => _applying = true);
    final provider = context.read<TaskProvider>();
    // F1：二次确认 + 影响前瞻——批量编辑一次性改写 N 条且无快照，先让用户确认。
    final targets = widget.ids.map(provider.byId).whereType<Task>().toList();
    final count = targets.length;
    // P2-3（v3.2.0 审计）：重复任务的循环落点由 repeatMinute / repeatsOn 决定，
    // 改 dueDate 完全不生效——与日历拖拽「重复任务不支持改期」的既有口径一致。
    // P3-4（v3.2.3 审计）：「清除」不改变循环落点，故不在此排除，重复任务也生效。
    final dateChanging =
        _due != BatchDueMode.keep && _due != BatchDueMode.clear;
    // 追加标签：支持逗号 / 空格分隔，去重、去空，不覆盖已有标签。
    final tags = _tagCtl.text
        .split(RegExp(r'[,，\s]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final otherDims =
        _priority != null || _category != null || _pinned != null || tags.isNotEmpty;

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final rawDays = int.tryParse(_daysCtl.text.trim());
    // P2-4 / F1：边界校验——「顺延」语义下负数会把截止日期提前（与意图相反），
    // 超大值（如 999999 天）会让日期计算溢出到怪异的远古/远期；用 clamp 兜底。
    final days = rawDays == null ? null : rawDays.clamp(0, 3650);
    // P2-24：「+N 天」模式下输入非法（空 / 非数字）时不应让 batchUpdate 静默通过。
    // 旧逻辑：rawDays == null → days == null → 内部 `days != null` 判空，update 整体
    // 跳过、用户却看到「应用成功」——无任何变化、也无任何提示。
    // N2-P3-7（v3.2.2 审计）：校验提前到预演之前——否则非法输入会先算出
    // willUpdate=0 并直接退出弹层，用户连「请输入合法天数」都看不到。
    if (_due == BatchDueMode.plusDays && (rawDays == null || days == null)) {
      showSheetSnackBar(context,
        const SnackBar(content: Text('请输入 0 - 3650 之间的天数')),
      );
      if (mounted) setState(() => _applying = false);
      return;
    }

    // 把「改期 + 字段覆盖」收敛成单一 transform：预演与实际落库共用同一份口径，
    // 不会出现「提示了但其实没事 / 没事但提示了」。
    Task transform(Task t) {
      // P3-4（v3.2.3 审计）：日期维度统一委托纯函数，预演与落库共用同一口径；
      // 「清除」对重复任务同样生效（见 BatchEditSheet.applyDueChange）。
      var nt = BatchEditSheet.applyDueChange(
        t,
        mode: _due,
        today: today,
        days: days,
      );
      if (_priority != null) nt = nt.copyWith(priority: _priority);
      if (_category != null) nt = nt.copyWith(category: _category);
      if (_pinned != null) nt = nt.copyWith(pinned: _pinned);
      if (tags.isNotEmpty) {
        final merged = <String>{...nt.tags, ...tags}.toList();
        nt = nt.copyWith(tags: merged);
      }
      return nt;
    }

    // N2-P2-1 / N2-P3-7（v3.2.2 审计）：计数改为对 targets 逐条预演 transform，
    // 用与 batchUpdateAs 相同的 [TaskProvider.batchTransformChanged] 判据。
    // 旧实现 `willUpdate = (dateChanging || otherDims) ? count − repeatingCount : 0`
    // 在全为重复任务 + 改优先级时算成 0 并直接 pop，用户选的其它维度被整体丢弃
    // （探针 C）；对无截止任务 / 已是目标状态的任务也会多报「将更新」。
    final preview =
        BatchEditSheet.previewChanges(targets, transform, dateChanging: dateChanging);
    final willUpdate = preview.$1;
    final unchanged = preview.$2;
    final dateSkipped = preview.$3;
    final noDueSkipped = preview.$4;
    final dateSkippedUnchanged = preview.$5;
    final noDueUnchanged = preview.$6;
    final noDueUpdated = preview.$7;
    if (willUpdate == 0) {
      // 没有任何字段会变：不弹确认、不落库，把精确原因交给调用方提示并退出多选。
      Navigator.pop(
        context,
        BatchEditResult(
          0,
          0,
          dateSkipped: dateSkipped,
          noDueSkipped: noDueSkipped,
          unchanged: unchanged,
          noDueUnchanged: noDueUnchanged,
          noDueUpdated: noDueUpdated,
          noChangeReason: BatchEditSheet.noChangeReason(
            total: count,
            dateChanging: dateChanging,
            otherDims: otherDims,
            dateSkipped: dateSkipped,
            noDueSkipped: noDueSkipped,
            clearSelected: _due == BatchDueMode.clear,
          ),
        ),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('确认批量编辑？'),
        content: Text(BatchEditSheet.confirmationMessage(
          count: count,
          willUpdate: willUpdate,
          unchanged: unchanged,
          dateSkipped: dateSkipped,
          dateSkippedUnchanged: dateSkippedUnchanged,
          noDueUnchanged: noDueUnchanged,
          noDueUpdated: noDueUpdated,
          otherDims: otherDims,
          plusDays: _due == BatchDueMode.plusDays,
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('应用'),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      if (mounted) setState(() => _applying = false);
      return;
    }

    // P3-5：预演「改期后截止提醒即永久失效」的条数并提示。典型场景是「顺延到今天」
    // 而原时刻已过——此前只有新建 / 编辑弹层有这条警告，这里补齐口径一致。
    final dead = PastDueGuard.countDeadAfter(targets, transform, now);
    if (dead > 0) {
      final go = await PastDueGuard.confirm(
        context,
        count: dead,
        detail: '$dead 项任务改期后的截止时刻已早于当前时刻，'
            '保存后这些任务的提醒将不会触发。\n\n仍要改期吗？',
      );
      if (!go || !mounted) {
        if (mounted) setState(() => _applying = false);
        return;
      }
    }

    // U1-2：用定向版本拿到 batchId（撤销横幅按 id 定位本次编辑）。
    // P2-2（v3.0.7 审计）：batchUpdateAs 异步化并透传落盘结果（saved 随
    // BatchEditResult 回传给调用方消费）。
    // N-P3-4（v3.2.1 审计）：不再传 excludeIds——日期维度已在 transform 内按
    // 任务粒度跳过，其余维度（优先级 / 分类 / 标签 / 置顶）对重复任务照常生效。
    final r = await provider.batchUpdateAs(widget.ids, transform);
    if (!mounted) return;
    Navigator.pop(
      context,
      BatchEditResult(
        r.$1,
        r.$2,
        saved: r.$3,
        dateSkipped: dateSkipped,
        noDueSkipped: noDueSkipped,
        unchanged: unchanged,
        noDueUnchanged: noDueUnchanged,
        noDueUpdated: noDueUpdated,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final primary = Theme.of(context).colorScheme.primary;
    final onBg = Theme.of(context).colorScheme.onBackground;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('批量编辑（${widget.ids.length} 项）',
                  style: TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w600, color: onBg)),
              const SizedBox(height: 4),
              Text('未勾选的维度保持不变',
                  style: TextStyle(fontSize: 13, color: ext.meta)),
              const Divider(height: 20),

              // ===== 截止日期 =====
              _SectionTitle('截止日期'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  _chip('今天', _due == BatchDueMode.today,
                      () => setState(() => _due = BatchDueMode.today), context),
                  _chip('明天', _due == BatchDueMode.tomorrow,
                      () => setState(() => _due = BatchDueMode.tomorrow), context),
                  _chip('+N 天', _due == BatchDueMode.plusDays,
                      () => setState(() => _due = BatchDueMode.plusDays), context),
                  _chip('清除', _due == BatchDueMode.clear,
                      () => setState(() => _due = BatchDueMode.clear), context),
                ],
              ),
              if (_due == BatchDueMode.plusDays) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _daysCtl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: '顺延天数',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
              const SizedBox(height: 16),

              // ===== 优先级 =====
              _SectionTitle('优先级'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  for (final p in [Priority.high, Priority.medium, Priority.low])
                    _chip(_prioLabel(p), _priority == p,
                        () => setState(() => _priority = _priority == p ? null : p),
                        context),
                ],
              ),
              const SizedBox(height: 16),

              // ===== 分类 =====
              _SectionTitle('分类'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  for (final c in Category.values)
                    _chip(_catLabel(c), _category == c,
                        () => setState(() => _category = _category == c ? null : c),
                        context),
                ],
              ),
              const SizedBox(height: 16),

              // ===== 置顶 =====
              _SectionTitle('置顶'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  _chip('置顶', _pinned == true,
                      () => setState(() => _pinned = _pinned == true ? null : true),
                      context),
                  _chip('取消置顶', _pinned == false,
                      () => setState(() => _pinned = _pinned == false ? null : false),
                      context),
                ],
              ),
              const SizedBox(height: 16),

              // ===== 追加标签 =====
              _SectionTitle('追加标签（逗号分隔）'),
              const SizedBox(height: 6),
              TextField(
                controller: _tagCtl,
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '如：工作, 紧急',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 20),

              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  // P2-1（v3.0.8 审计）：应用窗口内置灰。
                  onPressed: _applying ? null : _apply,
                  child: const Text('应用'),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text('取消', style: TextStyle(color: primary)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(
      String label, bool selected, VoidCallback onTap, BuildContext context) {
    final ext = appColors(context);
    final primary = Theme.of(context).colorScheme.primary;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final selectedText = isDark ? AppColors.lightChip : Colors.white;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: selected ? primary : ext.chip,
          borderRadius: BorderRadius.circular(AppColors.chipRadius),
        ),
        child: Center(
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: selected ? selectedText : ext.meta,
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final String text;
  const _SectionTitle(this.text);

  @override
  Widget build(BuildContext context) {
    return Text(text,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600));
  }
}

String _prioLabel(Priority p) => switch (p) {
      Priority.high => '高',
      Priority.medium => '中',
      Priority.low => '低',
    };

String _catLabel(Category c) => switch (c) {
      Category.work => '工作',
      Category.life => '生活',
      Category.study => '学习',
    };
