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

  /// N2-P2-1 / N2-P3-7（v3.2.2 审计）：批量编辑的**预演**纯函数。
  ///
  /// 返回 `(将更新, 完全无变化, 日期跳过的重复任务, 无截止被跳过)`。
  /// 判据与 [TaskProvider.batchUpdateAs] 共用 [TaskProvider.batchTransformChanged]，
  /// 因此确认弹窗的「将更新 N 项」与实际落库结果严格一致。测试可直接调用本方法
  /// 钉死「全为重复任务 + 优先级」「全为无截止任务」两条旧实现会算成 0 的路径。
  static (int, int, int, int) previewChanges(
    List<Task> targets,
    Task Function(Task) transform, {
    required bool dateChanging,
  }) {
    var willUpdate = 0;
    var noDueSkipped = 0;
    for (final t in targets) {
      final next = transform(t);
      if (TaskProvider.batchTransformChanged(t, next)) {
        willUpdate++;
      } else if (dateChanging && !t.isRepeating && t.dueDate == null) {
        // 重复任务的日期跳过已有独立口径，这里只统计非重复任务的「无截止」。
        noDueSkipped++;
      }
    }
    final dateSkipped = dateChanging
        ? targets.where((t) => t.isRepeating).length
        : 0;
    return (willUpdate, targets.length - willUpdate, dateSkipped, noDueSkipped);
  }

  /// N2-P3-7（v3.2.2 审计）：零变更时按真实原因给文案。
  ///
  /// 旧实现只有「已是目标状态」一句，对「全为重复任务」「全无截止任务」都不成立；
  /// 反过来「全是重复任务」的一句又把「没选日期却也什么都没选」误说成重复任务问题。
  static String noChangeReason({
    required int total,
    required bool dateChanging,
    required bool otherDims,
    required int dateSkipped,
    required int noDueSkipped,
  }) {
    if (!dateChanging && !otherDims) return '未选择任何要修改的维度';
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
/// - [noDueSkipped]：因无截止日期而无法按日期改动的条数；
/// - [unchanged]：transform 预演后完全无字段变化的条数。
/// [noChangeReason] 由弹层按实际选择给出，文案不再把「无截止」误说成「已是目标状态」。
class BatchEditResult {
  final int batchId;
  final int count;
  final bool saved;
  final int dateSkipped;
  final int noDueSkipped;
  final int unchanged;
  final String? noChangeReason;
  const BatchEditResult(
    this.batchId,
    this.count, {
    this.saved = true,
    this.dateSkipped = 0,
    this.noDueSkipped = 0,
    this.unchanged = 0,
    this.noChangeReason,
  });
}

/// 截止日期改动模式。
enum _DueMode { keep, today, tomorrow, plusDays, clear }

class _BatchEditBody extends StatefulWidget {
  final List<String> ids;
  const _BatchEditBody({required this.ids});

  @override
  State<_BatchEditBody> createState() => _BatchEditBodyState();
}

class _BatchEditBodyState extends State<_BatchEditBody> {
  _DueMode _due = _DueMode.keep;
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

  /// 把截止日期（连同时间段任务的开始时间）整体平移到 [day]；无截止日期的任务
  /// 原样跳过。
  ///
  /// N-P2-1（v3.2.1 审计）：改期统一委托 [Task.shiftedToDay]——旧实现只改
  /// dueDate，14:00–15:00 的任务被批量改到次日后成了「昨天 14:00 → 明天 15:00」
  /// 的跨天区间，与日历拖拽（已改用 shiftedToDay）自相矛盾。
  Task _shiftTo(Task t, DateTime day) => t.shiftedToDay(day);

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
    // 改 dueDate 完全不生效——与日历拖拽「重复任务不支持改期」的既有口径必须一致。
    // 仅在选择了日期改动维度时排除，优先级 / 分类 / 标签 / 置顶仍可批量修改。
    final dateChanging = _due != _DueMode.keep;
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
    if (_due == _DueMode.plusDays && (rawDays == null || days == null)) {
      showSheetSnackBar(context,
        const SnackBar(content: Text('请输入 0 - 3650 之间的天数')),
      );
      if (mounted) setState(() => _applying = false);
      return;
    }

    // 把「改期 + 字段覆盖」收敛成单一 transform：预演与实际落库共用同一份口径，
    // 不会出现「提示了但其实没事 / 没事但提示了」。
    Task transform(Task t) {
      var nt = t;
      // N-P3-4（v3.2.1 审计）：重复任务只跳过**日期维度**。旧实现把整条重复任务
      // 从批量里剔除（excludeIds），于是「顺便把优先级也改了」对它们静默失效。
      if (!dateChanging || !t.isRepeating) {
        switch (_due) {
          case _DueMode.today:
            nt = _shiftTo(nt, today);
            break;
          case _DueMode.tomorrow:
            // P3-2（v3.2.1 审计）：日历日加法，避免 DST 地区「明天」落到今天。
            nt = _shiftTo(nt, addCalendarDays(today, 1));
            break;
          case _DueMode.plusDays:
            // P2-1：改为「各自 dueDate + N 天」——旧实现把每条任务统一平移到
            // 「今天 + N」，对未来截止的任务实际是**提前**（截止被拉近），与弹窗
            // 「按 +N 天顺延」的直觉语义不符。现保留原时分，各自在原截止日上加 N 天；
            // 无截止日期的任务原样跳过（与 today/tomorrow 模式口径一致）。
            // N-P2-1（v3.2.1 审计）：整段平移（startDate 同步），日历日加法。
            final d = nt.dueDate;
            if (days != null && d != null) {
              nt = _shiftTo(nt, addCalendarDays(d, days));
            }
            break;
          case _DueMode.clear:
            // N-P3-3（v3.2.1 审计）：清空截止日期必须同时清掉开始时间——只留
            // startDate 的任务既不会出现在日历（日历要求 dueDate != null），
            // 也没有截止提醒，等于「批量制造被遗忘的任务」。
            nt = nt.copyWith(dueDate: null, startDate: null);
            break;
          case _DueMode.keep:
            break;
        }
      }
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
          noChangeReason: BatchEditSheet.noChangeReason(
            total: count,
            dateChanging: dateChanging,
            otherDims: otherDims,
            dateSkipped: dateSkipped,
            noDueSkipped: noDueSkipped,
          ),
        ),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('确认批量编辑？'),
        content: Text(
          '已选 $count 项：将更新 $willUpdate 项'
          '${unchanged == 0 ? '' : '，无变化 $unchanged 项'}'
          '${dateSkipped == 0 ? '' : '；$dateSkipped 条重复任务的日期不改动（其它已选字段照常生效）'}'
          '${_due == _DueMode.plusDays ? '（按「+N 天」顺延截止日期）' : ''}。'
          '此操作可被撤销。',
        ),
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
                  _chip('今天', _due == _DueMode.today,
                      () => setState(() => _due = _DueMode.today), context),
                  _chip('明天', _due == _DueMode.tomorrow,
                      () => setState(() => _due = _DueMode.tomorrow), context),
                  _chip('+N 天', _due == _DueMode.plusDays,
                      () => setState(() => _due = _DueMode.plusDays), context),
                  _chip('清除', _due == _DueMode.clear,
                      () => setState(() => _due = _DueMode.clear), context),
                ],
              ),
              if (_due == _DueMode.plusDays) ...[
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
