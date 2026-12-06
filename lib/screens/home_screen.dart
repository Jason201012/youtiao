import 'package:flutter/material.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';
import 'package:provider/provider.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/models/task_event.dart';
import 'package:todolist/models/habit.dart';
import 'package:todolist/models/review.dart';
import 'package:todolist/models/today.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/services/search_history.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/theme/tokens.dart';
import 'package:todolist/theme/app_theme.dart';
// U3-5：撤销窗口时长的单一真源（任务 / 批量删除 / 跳过循环日共用）。
import 'package:todolist/theme/ui_durations.dart';
import 'package:todolist/widgets/top_app_bar.dart';
import 'package:todolist/widgets/command_palette_button.dart';
import 'package:todolist/widgets/task_row.dart';
import 'package:todolist/widgets/task_toggle_undo.dart';
import 'package:todolist/widgets/new_task_sheet.dart';
import 'package:todolist/widgets/review_card.dart';
import 'package:todolist/widgets/sheet_message.dart';
import 'package:todolist/widgets/today_card.dart';
import 'package:todolist/screens/review_screen.dart';
import 'package:todolist/screens/period_review_screen.dart';
import 'package:todolist/screens/today_screen.dart';
import 'package:todolist/screens/task_detail_screen.dart';
// 新P2-2（v2.9.7 审计）：搜索结果的习惯行直达详情弹层（showHabitDetailSheet）。
import 'package:todolist/screens/habit_screen.dart';
import 'package:todolist/widgets/share_sheet.dart';
import 'package:todolist/widgets/batch_edit_sheet.dart';
import 'package:todolist/widgets/past_due_guard.dart';
import 'package:todolist/widgets/undo_snack_bar.dart';
import 'package:todolist/services/update_checker.dart';
import 'package:todolist/services/search_index.dart';
import 'package:todolist/widgets/update_dialog.dart';

/// 首页所有分区标题共用的字号。
/// 「逾期 / 今天 / 未来 / 每天 / 已完成」必须完全一致，避免视觉层级混乱。
const double _sectionTitleFontSize = 20;

/// 1=周一 … 7=周日 → 中文单字（搜索习惯频率文案用）。
String _wdLabel(int w) =>
    ['一', '二', '三', '四', '五', '六', '日'][(w - 1).clamp(0, 6)];

class HomeScreen extends StatefulWidget {
  /// 搜索态变化回调：用于让宿主 Scaffold 在搜索时隐藏「新增任务」FAB。
  final void Function(bool)? onSearchingChanged;

  const HomeScreen({super.key, this.onSearchingChanged});

  @override
  State<HomeScreen> createState() => HomeScreenState();
}

/// 状态类设为公开：P1-9 桌面端 Ctrl/Cmd+F 需由宿主 MainScaffold 经
/// GlobalKey<HomeScreenState> 调用 [focusSearch] / [exitSearch]，故不能私有。
class HomeScreenState extends State<HomeScreen> {
  /// 同一进程内只自动检测一次（防止 Tab 切换导致 State 重建重复触发）。
  static bool _autoUpdateChecked = false;

  @override
  void initState() {
    super.initState();
    _autoCheckUpdate();
  }

  /// 启动后自动检测一次新版本：每日最多弹一次 + 跳过的版本不再提示。
  void _autoCheckUpdate() {
    if (_autoUpdateChecked) return;
    _autoUpdateChecked = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!await UpdateChecker.shouldAutoPrompt()) return;
      final skip = await UpdateChecker.getSkipVersion();
      final res = await UpdateChecker.check();
      await UpdateChecker.markAutoChecked();
      if (!mounted) return;
      if (res.hasUpdate && res.info != null) {
        if (skip == res.info!.version) return; // 该版本已选择跳过
        await UpdateDialog.show(context, res.info!);
      }
    });
  }

  /// 是否处于多选模式
  bool _selecting = false;

  /// 已选中的任务 id（多选模式）
  final Set<String> _selected = {};

  /// 是否进入搜索模式
  bool _searching = false;

  /// 当前标签筛选（null 表示不过滤）。点击标签芯片切换；再次点击同一标签取消。
  String? _tagFilter;

  /// 搜索关键字输入框
  final TextEditingController _searchCtl = TextEditingController();

  /// A4（v3.1.1 功能增强）：搜索历史（新→旧，最多 10 条）。
  /// 进入搜索态时载入；提交查询时记录；结果区在查询为空时渲染。
  List<String> _searchHistory = const <String>[];

  /// 搜索输入框焦点：P1-9 供桌面端 Ctrl/Cmd+F 快捷键从外部聚焦。
  final FocusNode _searchFocus = FocusNode();

  /// 长按进入多选模式，并把当前任务预选上。
  void _enterSelect(Task task) {
    setState(() {
      _selecting = true;
      _selected.add(task.id);
    });
  }

  /// 点选 / 取消点选某项
  void _toggleSelect(String id) {
    setState(() {
      if (_selected.contains(id)) {
        _selected.remove(id);
      } else {
        _selected.add(id);
      }
      if (_selected.isEmpty) _selecting = false;
    });
  }

  /// 退出多选模式
  void _exitSelect() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  /// 进入搜索模式
  void _enterSearch() {
    setState(() => _searching = true);
    widget.onSearchingChanged?.call(true);
    // A4（v3.1.1 功能增强）：进入搜索态即载入历史（异步回来后刷新一次；
    // 结果区在「查询为空」时渲染历史 chips）。
    SearchHistory.load().then((list) {
      if (mounted && _searching) setState(() => _searchHistory = list);
    });
  }

  /// A4：把历史词条回填到搜索框（程序赋值不触发 onChanged，手动刷新结果）。
  void _applyHistoryQuery(String q) {
    _searchCtl.value = TextEditingValue(
      text: q,
      selection: TextSelection.collapsed(offset: q.length),
    );
    setState(() {});
  }

  /// A4：清空搜索历史。
  Future<void> _clearSearchHistory() async {
    await SearchHistory.clear();
    if (mounted) setState(() => _searchHistory = const <String>[]);
  }

  /// A4：记录一次提交过的查询并刷新历史（回车提交时调用）。
  Future<void> _recordSearchHistory(String q) async {
    final list = await SearchHistory.add(q);
    if (mounted && _searching) setState(() => _searchHistory = list);
  }

  /// 退出搜索模式并清空关键字。
  /// U-7（v3.1.2 审计）：退出时查询非空则记录历史——实时搜索下用户点结果
  /// 即离开、几乎不会按回车，「回车提交」作为唯一记录点会让搜索历史形同虚设；
  /// 退出搜索（返回键 / 左箭头）且查询非空是更自然的记录时机。
  void _exitSearch() {
    final q = _searchCtl.text.trim();
    if (q.isNotEmpty) _recordSearchHistory(q);
    _searchCtl.clear();
    setState(() => _searching = false);
    widget.onSearchingChanged?.call(false);
  }

  /// P1-9：供桌面端 Ctrl/Cmd+F 快捷键从宿主 Scaffold 调用——进入搜索并聚焦输入框。
  /// 已处于搜索态时仅重新聚焦，避免重复重建。
  void focusSearch() {
    if (!_searching) _enterSearch();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) FocusScope.of(context).requestFocus(_searchFocus);
    });
  }

  /// P1-9：供桌面端 Esc 快捷键从宿主 Scaffold 调用——退出搜索（仅搜索态有效）。
  void exitSearch() {
    if (_searching) _exitSearch();
  }

  // 搜索匹配逻辑已下沉到 GlobalSearch（lib/services/search_index.dart），
  // 纯 Dart、可单测，不在此处重复实现。

  @override
  void dispose() {
    _searchCtl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// 全选 / 反选当前可见任务
  void _toggleSelectAll(List<Task> visible) {
    final allSelected = visible.isNotEmpty &&
        visible.every((t) => _selected.contains(t.id));
    setState(() {
      if (allSelected) {
        _selected.clear();
        _selecting = false;
      } else {
        _selected.addAll(visible.map((t) => t.id));
      }
    });
  }

  /// P0-1：批量编辑已选项（改日期 / 优先级 / 分类 / 追加标签 / 置顶）。
  Future<void> _editSelected(BuildContext context) async {
    final ids = _selected.toList();
    if (ids.isEmpty) return;
    final n = await BatchEditSheet.show(context, ids);
    if (!context.mounted) return;
    if (n == null) return;
    // N-P3-4（v3.2.1 审计）：count == 0 时旧实现直接 return——弹层关闭、列表毫无
    // 变化、选择态还在，用户只能怀疑「点了没反应」。现在照样退出多选并说明原因。
    // N2-P3-7（v3.2.2 审计）：原因文案由弹层按实际选择生成（重复任务 / 无截止 /
    // 未选维度 / 已是目标状态），不再用一句「已是目标状态」掩盖全部情况。
    if (n.count == 0) {
      _exitSelect();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('本次没有可更新的任务：'
            '${n.noChangeReason ?? '所选项已是目标状态'}'),
      ));
      return;
    }
    _exitSelect();
    // F1：批量编辑后提供一键撤销（改前快照已由 TaskProvider 保存）。
    // P3-4（v2.9.5 审计）：此前**未设 `duration`**，落到 SnackBar 框架默认的 4 秒，
    // 且文案不带秒数——与删除的 10 秒不一致，用户按删除的节奏去点常已过期。
    // P3-5：改走 `widgets/undo_snack_bar.dart` 的唯一实现（统一时长 + 超时提示）。
    // U1-2：用 [TaskProvider.batchUpdateAs] 返回的 batchId 定向撤销。
    final provider = context.read<TaskProvider>();
    // P2-2（v3.0.7 审计）：BatchEditResult 携带 saved——落盘失败先弹提示
    // （内存编辑已生效、全量写自愈），撤销横幅照常给（撤销本身会重试落盘）。
    if (!n.saved) {
      showTaskPersistFailedHint(context, provider: provider);
    }
    showUndoSnackBar(
      context,
      // P2-3（v3.2.0 审计）：重复任务被跳过的条数如实带出，不再只报「已更新 N 条」。
      // N2-P3-7（v3.2.2 审计）：旧文案「已跳过 N 条重复任务」在「日期 + 其它维度」
      // 混合模式下与事实相反——这些任务的优先级 / 分类 / 标签 / 置顶是生效的。
      // 现只说「日期未改动」，不否定其它字段的更新。
      content: undoContent(BatchEditSheet.successMessage(
        count: n.count,
        dateSkipped: n.dateSkipped,
        // P2-2（v3.2.5 审计）：成功横幅只带「无截止但已被其它字段更新」的条数，
        // 它是 count 的子集；旧实现传总数，会出现「已更新 1 条；2 条无截止…」。
        noDueUpdated: n.noDueUpdated,
      )),
      expiredHint: '这 $n.count 条任务的撤销窗口已结束',
      // P2-2（v2.9.6 审计）：undoBatchEdit 返回是否真正生效，失效时由
      // showUndoSnackBar 统一提示「撤销已失效」。
      // P2-2（v3.0.7 审计）：返回 `(applied, saved)`——saved=false 时任务已
      // 回到编辑前状态（内存撤销生效），弹「写入失败」并按成功返回。
      onUndo: () async {
        final r = await provider.undoBatchEdit(n.batchId);
        if (!r.applied) return false;
        if (!r.saved && context.mounted) {
          showTaskPersistFailedHint(context, provider: provider);
        }
        return true;
      },
    );
  }

  /// 批量删除已选项，并弹出带撤销的提示
  ///
  /// U8：删除是单向不可逆操作（虽然有撤销 snackbar，但用户容易错过撤销时限），
  /// 故在执行前弹确认框，让用户看清影响条数后再继续。
  Future<void> _deleteSelected(BuildContext context) async {
    final ids = _selected.toList();
    if (ids.isEmpty) return;
    final count = ids.length;
    final provider = context.read<TaskProvider>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('批量删除？'),
        content: Text('将删除 $count 项任务（可在 $kUndoWindowSeconds 秒内撤销）。继续吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          FilledButton(
            // U3-6（v2.9.6 审计）：硬编码 `Colors.red` 收口到 `colorScheme.error`。
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(d, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // U1-2（v2.9.5 审计）：取定向 `batchId`——这条横幅的「撤销」只还原**本次**
    // 批量删除（10 秒内又删了别的也不会串）。
    // P2-2（v3.0.7 审计）：deleteTasksAs 异步化并回滚失败——batchId=0 表示
    // 落盘失败（任务仍在列表），如实提示而非弹「已删除 N 个任务」横幅。
    final r = await provider.deleteTasksAs(ids);
    if (!mounted) return;
    if (r.$1 == 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('删除未生效，请重试')),
      );
      return;
    }
    _exitSelect();
    _showBatchUndoSnackBar(context, provider, r.$1, r.$2.length);
  }

  /// P1-6：供桌面端 `Cmd/Ctrl+Enter` 调用，批量完成当前选中项，返回实际完成条数。
  ///
  /// **必须**走 [TaskProvider.toggleDone] 而不是 [TaskProvider.batchUpdate]：
  /// `updateTask` 会强制保留旧的 `status` 与 `completedAt`，经 batchUpdate 提交的
  /// 完成态会被静默丢弃（看似成功实则无效）。toggleDone 同时负责重排重复提醒，
  /// 与点击勾选框的行为完全一致。
  ///
  /// 已完成的项会被跳过——快捷键语义是「完成」而非「反选」，
  /// 否则对混合选区按一次会把已完成的任务又切回未完成。
  ///
  /// P2-7（v2.9.9 审计）：批量完成此前无撤销、无反馈，与「完成即撤销」承诺不统一
  /// （单条勾选 / 看板改状态都有 10 秒撤销）。现在勾选前先取逐条快照，完成后弹
  /// 批量撤销横幅（onUndo 整体快照回滚，与单条 [toggleDoneWithUndo] 同构）。
  int completeSelected() {
    if (_selected.isEmpty) return 0;
    final provider = context.read<TaskProvider>();
    // 先快照成列表再逐条切换：toggleDone 会改动 _tasks，边遍历边改不安全。
    final ids = _selected
        .where((id) {
          final t = provider.byId(id);
          return t != null && !t.done;
        })
        .toList();
    // P2-7：勾选前的逐条快照（撤销 = 整体快照回滚，不用反向 toggleDone——
    // 那会写新的 completedAt / doneDates，无法精确还原）。
    final snapshots = [for (final id in ids) provider.byId(id)!];
    // U2-1（v3.0.6 审计）：消费批量落盘结果——旧实现循环里 fire-and-forget
    // 后无条件弹「已完成 N 项任务」，DB 异常时列表照显完成、重启回退
    // （与通知面 P2-1 同构）。方法签名保持同步（main 的命令面板 / 快捷键
    // 落地路径依赖 int 返回值），故用 Future.wait + .then：失败提示先入队、
    // 撤销横幅紧随其后，用户先看到「写入失败」再看到横幅。撤销改走落盘语义
    // （taskUndoAction 三分支，不再复用「撤销已失效」误报落盘失败）。
    if (ids.isNotEmpty) {
      _exitSelect();
    }
    Future.wait(ids.map((id) => provider.toggleDone(id))).then((results) {
      if (!mounted) return;
      if (results.contains(false)) {
        // P3-3（v3.0.7 审计）：批量路径按「任一任务已不存在」拆 false 双义——
        // 混合批量里有任务刚被删除时，「写入失败」文案会误导用户重试。
        final anyMissing = ids.any((id) => provider.byId(id) == null);
        if (anyMissing) {
          showTaskMissingHint(context);
        } else {
          showTaskPersistFailedHint(context, provider: provider);
        }
      }
      if (ids.isNotEmpty) {
        showUndoSnackBar(
          context,
          content: undoContent('已完成 ${ids.length} 项任务'),
          onUndo: taskUndoAction(context, provider, snapshots),
        );
      }
    });
    return ids.length;
  }

  /// A5（v3.1.1 功能增强）：供命令面板 `/pin` 调用——把当前选中项全部置顶。
  /// 已置顶的项会被跳过（语义是「置顶」而非「反选」，与 [completeSelected]
  /// 一致；取消置顶走批量编辑）。返回实际置顶条数；落盘失败的条目由
  /// [consumeTaskWriteResult] 如实提示（内存已翻转，重启回退）。
  int pinSelected() {
    if (_selected.isEmpty) return 0;
    final provider = context.read<TaskProvider>();
    final targets = <Task>[];
    for (final id in _selected) {
      final t = provider.byId(id);
      if (t != null && !t.pinned) targets.add(t);
    }
    if (targets.isEmpty) return 0;
    _exitSelect();
    for (final t in targets) {
      consumeTaskWriteResult(context, provider, t.id, provider.togglePinned(t.id));
    }
    return targets.length;
  }

  /// 单个任务行（含滑动/多选/编辑），两个分区与筛选列表共用。
  /// [dragIndex] 非 null 时在左侧显示一个拖拽手柄（仅首页默认视图、无标签筛选时启用），
  /// 用于手动重排；其余场景走普通 Padding。
  Widget _tile(BuildContext context, Task t, {Key? key, int? dragIndex}) {
    final provider = context.read<TaskProvider>();
    final dismissible = _DismissibleTask(
      task: t,
      selecting: _selecting,
      selected: _selected.contains(t.id),
      // U5：仅拖拽重排场景保留任务行固定窄标题（绕过 shrinkWrap 弹性零宽 bug）；
      // 搜索结果 / 标签筛选等普通列表用全宽 Expanded，长标题可读、整行可点进详情。
      constrainTitleWidth: dragIndex != null,
      // T3-2（v2.9.2 功能增强）：勾选完成带 10 秒撤销（与看板改状态同构）。
      onToggle: () => toggleDoneWithUndo(context, provider, t),
      onLongPress: () => _enterSelect(t),
      onEdit: () => TaskSheet.show(context, task: t),
      onSelect: () => _toggleSelect(t.id),
      onDeleted: (batchId, removed) =>
          _showUndoSnackBar(context, provider, batchId, removed),
    );
    if (dragIndex == null) {
      return Padding(
        key: key,
        padding: const EdgeInsets.only(bottom: AppColors.contentGap),
        child: dismissible,
      );
    }
    final ext = appColors(context);
    return Padding(
      key: key,
      padding: const EdgeInsets.only(bottom: AppColors.contentGap),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          ReorderableDragStartListener(
            index: dragIndex,
            child: Container(
              width: 26,
              height: 56,
              alignment: Alignment.center,
              child: Icon(Symbols.drag_indicator, size: 20, color: ext.meta),
            ),
          ),
          const SizedBox(width: 2),
          Expanded(child: dismissible),
        ],
      ),
    );
  }

  /// 生成一个首页分区：标题行 + 任务行 + 段间距。
  ///
  /// - 任务为空时整段隐藏，避免首页出现一排「0」的空标题；
  /// - [alwaysShow] 为 true 的分区（「今天」）即使为空也保留标题，让页面不至于全空；
  /// - [countColor] 用于给「逾期」的计数一点醒目色，标题字号/字重/颜色所有分区完全一致；
  /// - [reorderable] 为 true 时（仅默认全量视图、无标签筛选）把任务行包进
  ///   [SliverReorderableList]，左侧拖拽手柄即可手动重排，顺序写入任务的
  ///   [Task.order]。P3-6（v3.1.8 审计）：旧实现用 `shrinkWrap +
  ///   NeverScrollableScrollPhysics` 的 [ReorderableListView] 内嵌在
  ///   [SingleChildScrollView] 里——列表自身不可滚动，拖拽到屏幕边缘时父级
  ///   ScrollView 也不会自动滚动，长列表无法一次拖到底。改 sliver 后融入
  ///   页面级 [CustomScrollView]，拖到边缘可自动滚动（与习惯页 P3-8 同款）。
  ///
  /// 返回 **sliver** 列表（而非普通 Widget），供页面级 CustomScrollView 直接铺排。
  ///
  /// P3-1（v3.1.9 审计）：分区内所有 sliver 都自套 `SliverPadding(horizontal:
  /// pagePadX)`。P3-6 把首页迁到页面级 CustomScrollView 时只给顶部卡片区加了
  /// 水平内边距，任务分区（标题 + 任务行）落在 padding 之外——标题贴屏幕左缘、
  /// 任务卡铺满屏宽、26px 拖拽手柄压住 Android 左缘返回手势区，与上方卡片缩进
  /// 明显不一致。此处按习惯页 v3.1.2 P3-8 的同一做法补齐，调用方不再各自处理。
  List<Widget> _section(
    BuildContext context,
    String title,
    String sectionKey,
    List<Task> items,
    AppColorsExt ext, {
    Color? countColor,
    bool alwaysShow = false,
    bool reorderable = false,
    Widget? headerAction,
  }) {
    // 标签筛选：仅保留含该标签的任务（reorderable 时 _tagFilter 必为 null）。
    final shown = _tagFilter == null
        ? items
        : items.where((t) => t.tags.contains(_tagFilter)).toList();
    if (shown.isEmpty && !alwaysShow) return const [];
    final provider = context.read<TaskProvider>();
    final header = _SectionHeader(
      title: title,
      count: shown.length,
      chipColor: ext.chip,
      metaColor: countColor ?? ext.meta,
      action: headerAction,
    );
    final tiles = shown
        .map((t) => _tile(
              context,
              t,
              key: Key(t.id),
              dragIndex: reorderable ? items.indexOf(t) : null,
            ))
        .toList();
    const sectionPad = EdgeInsets.symmetric(horizontal: AppColors.pagePadX);
    if (reorderable) {
      return [
        SliverPadding(
          padding: sectionPad,
          sliver: SliverToBoxAdapter(child: header),
        ),
        SliverPadding(
          padding: sectionPad,
          sliver: SliverReorderableList(
            // P3-6：itemCount/itemBuilder 版式——每行的 key 由 _tile 的 Key(t.id)
            // 提供，拖拽手柄索引用 items 中的全局下标（见上方 tiles 构造）。
            itemCount: shown.length,
            itemBuilder: (_, i) => tiles[i],
            onReorderItem: (oldIndex, newIndex) {
              // P3-6：onReorderItem 的 newIndex 已是「移除项后的最终落点」，
              // reorderTasks 沿用旧 onReorder 口径（向下拖需 +1 校正）。
              final legacy = newIndex > oldIndex ? newIndex + 1 : newIndex;
              // P3-6（v3.0.8 审计）：消费 reorderTasks 的落盘结果——旧实现丢弃
              // Future<bool>：手动排序落盘失败完全静默（重启后顺序回退且零反馈）。
              provider.reorderTasks(sectionKey, oldIndex, legacy).then((ok) {
                if (ok) return;
                final ctx = context;
                if (!ctx.mounted) return;
                showTaskPersistFailedHint(ctx, provider: provider);
              });
            },
          ),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 8)),
      ];
    }
    return [
      SliverPadding(
        padding: sectionPad,
        sliver: SliverToBoxAdapter(child: header),
      ),
      SliverPadding(
        padding: sectionPad,
        sliver: SliverList(
          delegate:
              SliverChildListDelegate([...tiles, const SizedBox(height: 8)]),
        ),
      ),
    ];
  }

  /// 搜索结果视图：空关键字显示提示，有结果则扁平列出命中任务（复用现有任务行）。
  Widget _buildSearchResults(BuildContext context, TaskProvider provider) {
    final ext = appColors(context);
    final query = _searchCtl.text.trim();
    if (query.isEmpty) {
      // A4（v3.1.1 功能增强）：搜索历史——查询为空时展示最近 10 条，
      // 点击即回填；无历史时维持原「输入关键字」提示。
      if (_searchHistory.isNotEmpty) {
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
              Row(
                children: [
                  Text('最近搜索',
                      style: TextStyle(color: ext.meta, fontSize: 13)),
                  const Spacer(),
                  TextButton(
                    onPressed: _clearSearchHistory,
                    child: const Text('清空'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final h in _searchHistory)
                    ActionChip(
                      label: Text(h),
                      onPressed: () => _applyHistoryQuery(h),
                    ),
                ],
              ),
            ],
          ),
        );
      }
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text('输入关键字搜索任务 / 习惯',
              style: TextStyle(color: ext.meta, fontSize: 14)),
        ),
      );
    }
    final habits = context.read<HabitProvider>().habits;
    final result = GlobalSearch.query(query, tasks: provider.tasks, habits: habits);
    if (result.total == 0) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.only(top: 40),
          child: Text('没有匹配的结果',
              style: TextStyle(color: ext.meta, fontSize: 14)),
        ),
      );
    }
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
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text('找到 ${result.total} 条',
                style: TextStyle(color: ext.meta, fontSize: 13)),
          ),
          if (result.tasks.isNotEmpty) ...[
            _SectionHeader(
              title: '任务',
              count: result.tasks.length,
              chipColor: ext.chip,
              metaColor: ext.meta,
            ),
            ...result.tasks.map((t) => _tile(context, t)),
            const SizedBox(height: 8),
          ],
          if (result.habits.isNotEmpty) ...[
            _SectionHeader(
              title: '习惯',
              count: result.habits.length,
              chipColor: ext.chip,
              metaColor: ext.meta,
            ),
            ...result.habits.map(
              // 新P2-2（v2.9.7 审计）：直达详情弹层而非只切 Tab——归档习惯只出现在
              // 搜索结果（习惯页列表此前不渲染），点击后「跳过去什么都没有」、
              // 详情/编辑层（含取消归档开关）永久不可达。现点行即开详情；
              // 配合习惯页新增的「已归档」折叠区，取消归档恢复可达。
              (h) => _SearchHabitRow(
                habit: h,
                onTap: () => showHabitDetailSheet(context, h),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final scheme = Theme.of(context).colorScheme;
    final primary = scheme.primary;
    final onBg = scheme.onBackground;
    final error = scheme.error;

    return Consumer<TaskProvider>(
      builder: (context, provider, _) {
        final tasks = provider.tasks;

        // —— 首页分区口径（按日期切分）——
        // 1) 未完成 + 非（仍在循环的）重复任务，按截止日期分成「逾期 / 今天 / 未来」三段；
        //    无截止日期的任务归入「今天」（视为当天就要做，且始终跟随当前日期，跨天自动顺延到第二天）。
        // 2) 未完成 + 仍在循环的重复任务单独归入「每天」，不参与日期切分（它每天都要做）。
        // 3) 已完成的任务统一进「已完成」，不按日期切分。
        // 四类互不重叠，任何一个任务在首页只会出现在一个板块里。
        //
        // F-5：口径与 TaskProvider.homeTasks / sectionCounts / _sectionNameOf 严格对齐。
        // 此前这里用「isRepeating」一刀切，导致两处偏差：
        // ① 已「结束重复」或自然到期的任务仍被留在「每天」板块里永远赖着不走
        //    （用户点「结束重复」的本意是让它干净退场，弹窗也承诺「今天起不再出现」）；
        // ② 同一任务在首页与分享卡片 / 拖拽落点被分到不同板块。
        // 现统一按 [Task.isRepeatEnded] 判定是否仍在循环，并把已结束重复任务的
        // 那个过期占位截止日中性化（[endRepeat] 已直接清空；自然到期在判定层处理），
        // 使其回落到「今天」而不是「逾期」。
        // P1-1（v2.8.6 审计）：五个分区直接复用 [TaskProvider.homeTasks] 的同一份
        // 序列（pinned → order → 日期 三级排序）。此前这里本地重排「只看 pinned +
        // 日期」，与 [TaskProvider.reorderTasks] 写回的 order 基准脱节：
        // ① 拖拽改好的顺序在页面重建后立刻被日期排序打回（手动排序承诺失效）；
        // ② 两套排序基准 → UI 序列与 provider 序列错位，拖拽会作用到「视觉相邻、
        //    逻辑不同」的任务上，并反复污染同分区所有任务的 order。
        // 现在 UI 与 reorderTasks 共享同一索引空间，上述问题一并消除；
        // 分享长图等 homeTasks 消费方看到的顺序也与首页完全一致。
        final home = provider.homeTasks;
        final overdue = home['overdue'] ?? const <Task>[];
        final today = home['today'] ?? const <Task>[];
        final future = home['future'] ?? const <Task>[];
        final repeat = home['repeat'] ?? const <Task>[];
        final done = home['done'] ?? const <Task>[];

        final filter = provider.taskFilter;
        final filtered = switch (filter) {
          TaskFilter.todo => tasks.where((t) => t.status == TaskStatus.todo).toList(),
          TaskFilter.done => tasks.where((t) => t.status == TaskStatus.done).toList(),
          // 与「逾期」板块口径保持一致：按「天」判断，今天到点未做不算逾期。
          TaskFilter.overdue =>
            tasks.where((t) => Task.isOverdue(t, DateTime.now())).toList(),
          // P2-5（v3.2.0 审计）：看板「当日事件总数 / 当日已完成」卡片此前跳到
          // TaskFilter.all / done（全量任务），与卡片标题范围不符。新增两个
          // 「仅当日事件」过滤态，判据复用 [isTaskEventOn] 单一真源。
          TaskFilter.todayEvents => tasks
              .where((t) => isTaskEventOn(t, DateTime.now()))
              .toList(),
          // N-P3-1（v3.2.1 审计）：「今日完成」改按**完成日**筛选
          // （[isTaskCompletedOn]），与看板「今日完成」、晚简报同源。旧实现是
          // 「当日事件 ∩ 已完成」，会把「今天到期但一周前就勾掉」的任务列进来。
          TaskFilter.todayDone => tasks
              .where((t) => isTaskCompletedOn(t, DateTime.now()))
              .toList(),
          TaskFilter.all => const <Task>[],
        };
        // H5（v3.0.8 审计）：visible 必须与**屏幕上可见**的任务一致。旧实现在
        // TaskFilter.all 下直接拼接五个分区、不过 [_tagFilter]，而多选顶栏的
        // 「全选」消费的正是这个 visible：点了标签芯片（列表只剩含该标签的
        // 任务）后「全选」→ 选区包含全部不可见任务——确认框虽显示真实条数，
        // 但用户按屏幕所见理解，批量删除 / 改期 / 改优先级会作用到大量没看到
        // 的任务（_toggleSelectAll 的注释自述「全选当前可见任务」，实现与其
        // 自身承诺相悖）。谓词与 _section 内的 shown 过滤保持同一条。
        // （标签芯片仅在 all 视图渲染，_tagFilter 非空即 all 视图。）
        final tagPredicate = _tagFilter == null
            ? null
            : (Task t) => t.tags.contains(_tagFilter);
        final visible = filter == TaskFilter.all
            ? [
                ...overdue,
                ...today,
                ...future,
                ...repeat,
                ...done,
              ].where((t) => tagPredicate == null || tagPredicate(t)).toList()
            : filtered;

        // 拖拽重排仅在默认全量视图、无标签筛选时启用（与 _section 的 reorderable 对齐）。
        final canReorder = filter == TaskFilter.all && _tagFilter == null;

        final appBar = _searching
            ? SizedBox(
                height: 64,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: AppColors.pagePadX),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      IconButton(
                        onPressed: _exitSearch,
                        icon: Icon(Symbols.arrow_back, size: 24, color: onBg),
                        splashRadius: 20,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                      ),
                      const SizedBox(width: 4),
                        Expanded(
                          child: TextField(
                            controller: _searchCtl,
                            focusNode: _searchFocus,
                            autofocus: true,
                            onChanged: (_) => setState(() {}),
                            // A4（v3.1.1 功能增强）：提交（回车）即记录历史。
                            onSubmitted: _recordSearchHistory,
                            style: TextStyle(fontSize: 16, color: onBg),
                          decoration: InputDecoration(
                            hintText: '搜索任务 / 习惯',
                            hintStyle: TextStyle(fontSize: 16, color: ext.meta),
                            border: InputBorder.none,
                            isCollapsed: true,
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            : _selecting
                ? SizedBox(
                    height: 64,
                    child: Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: AppColors.pagePadX),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          IconButton(
                            onPressed: _exitSelect,
                            icon: Icon(Symbols.close, size: 24, color: onBg),
                            splashRadius: 20,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '已选 ${_selected.length}',
                            style: TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.bold,
                              color: onBg,
                            ),
                          ),
                          const Spacer(),
                          TextButton(
                            onPressed: () => _toggleSelectAll(visible),
                            child: Text(
                              '全选',
                              style: TextStyle(fontSize: 15, color: primary),
                            ),
                          ),
                          // P0-1：批量编辑（改日期 / 优先级 / 分类 / 标签 / 置顶）
                          IconButton(
                            onPressed: () => _editSelected(context),
                            icon: Icon(Symbols.edit, size: 24, color: primary),
                            splashRadius: 20,
                            tooltip: '批量编辑所选',
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            onPressed: () => _deleteSelected(context),
                            icon: Icon(Symbols.delete, size: 24, color: error),
                            splashRadius: 20,
                            tooltip: '删除所选',
                          ),
                        ],
                      ),
                    ),
                  )
                : TopAppBar(
                    title: '首页',
                    actions: [
                      // U4：命令面板移动端入口（原来只有桌面 Ctrl+P 可达）。
                      const CommandPaletteButton(currentIndex: 0),
                      IconButton(
                        onPressed: _enterSearch,
                        icon: Icon(Symbols.search, size: 24, color: onBg),
                        tooltip: '搜索',
                        splashRadius: 20,
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const PeriodReviewScreen(),
                          ),
                        ),
                        icon: Icon(Symbols.calendar_month, size: 24, color: onBg),
                        tooltip: '月报 / 年报',
                        splashRadius: 20,
                      ),
                      IconButton(
                        onPressed: () => showShareSheet(context, home: true),
                        icon: Icon(Symbols.ios_share, size: 24, color: onBg),
                        tooltip: '分享首页',
                        splashRadius: 20,
                      ),
                    ],
                  );

        return PopScope(
          // 搜索 / 多选模式下，系统侧滑返回应先退出子模式，而不是直接退出 App 回到桌面
          canPop: !_searching && !_selecting,
          onPopInvokedWithResult: (bool didPop, Object? result) {
            if (didPop) return;
            if (_searching) {
              _exitSearch();
            } else if (_selecting) {
              _exitSelect();
            }
          },
          child: Column(
            children: [
              appBar,
            Expanded(
              child: _searching
                  ? _buildSearchResults(context, provider)
                  // P3-6（v3.1.8 审计）：页面级 CustomScrollView——任务分区用
                  // SliverReorderableList 融入页面滚动，拖到屏幕边缘可自动滚动，
                  // 长列表一次拖到底 / 顶（旧 SingleChildScrollView + 内嵌
                  // ReorderableListView(shrinkWrap + NeverScrollable) 做不到）。
                  : CustomScrollView(
                      slivers: [
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(
                            AppColors.pagePadX,
                            8,
                            AppColors.pagePadX,
                            0,
                          ),
                          sliver: SliverList(
                            delegate: SliverChildListDelegate([
                          // A2（v3.1.1 功能增强）：临时静音期细横幅——让静音
                          // 状态可见 + 一键恢复，避免「忘了关、提醒静悄悄失效」。
                          if (provider.remindersMuted &&
                              provider.remindersMutedUntil != null) ...[
                            _MuteBanner(until: provider.remindersMutedUntil!),
                            const SizedBox(height: 12),
                          ],
                          // 筛选芯片：默认「全部」；看板统计卡点击会套用对应筛选
                          _FilterChips(provider: provider),
                          const SizedBox(height: 12),
                          // 标签筛选芯片：存在标签且非搜索态时才显示
                          if (filter == TaskFilter.all &&
                              !_searching &&
                              provider.allTags.isNotEmpty) ...[
                            _TagFilterChips(
                              allTags: provider.allTags,
                              active: _tagFilter,
                              onTap: (tag) => setState(() {
                                _tagFilter = _tagFilter == tag ? null : tag;
                              }),
                            ),
                            const SizedBox(height: 12),
                          ],
                          // A5（v3.1.1 功能增强）：今日三件（MIT）卡——「今天最
                          // 重要的一件事」的承诺机制，空态按逾期→今天→高优先级
                          // 给建议；可折叠、日切自动清空、不写任务字段。
                          if (filter == TaskFilter.all && !_searching) ...[
                            const _TodayMitCard(),
                            const SizedBox(height: 12),
                          ],
                          // 今日摘要卡：仅默认全量视图、非搜索态显示，点击进入今日聚合页。
                          if (filter == TaskFilter.all && !_searching) ...[
                            Builder(
                              builder: (context) {
                                final t = TodayAggregate.fromProviders(
                                  provider,
                                  context.read<FocusProvider>(),
                                  context.read<HabitProvider>(),
                                );
                                return TodayCard(
                                  today: t,
                                  onTap: () => Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => const TodayScreen(),
                                    ),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(height: 12),
                          ],
                          // 本周回顾摘要卡：仅默认全量视图、非搜索态显示，点击进入完整周报页。
                          if (filter == TaskFilter.all && !_searching) ...[
                            Builder(
                              builder: (context) {
                                final r = WeeklyReview.fromProviders(
                                  provider,
                                  context.read<FocusProvider>(),
                                  context.read<HabitProvider>(),
                                );
                                return WeeklyReviewCard(
                                  review: r,
                                  onTap: () => Navigator.of(context).push(
                                    MaterialPageRoute(
                                      builder: (_) => const ReviewScreen(),
                                    ),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(height: 12),
                          ],
                            ]), // P3-6：SliverChildListDelegate（卡片区）
                          ),
                        ), // P3-6：SliverPadding（卡片区）
                        // P3-6：任务分区为 sliver，直接铺在页面级 CustomScrollView
                        // 中，SliverReorderableList 才能在拖拽时自动滚动页面。
                        if (filter == TaskFilter.all) ...[
                          // 拖拽重排仅在默认全量视图、无标签筛选时启用
                          // 逾期：已过截止日期（计数用醒目色，字号与其他分区一致）
                          // P0-2：逾期区头部「顺延」入口——一键把全部逾期任务改到
                          // 今天 / 明天 / +N 天，省去逐条改期。
                          ..._section(context, '逾期', 'overdue', overdue, ext,
                              countColor: error,
                              reorderable: canReorder,
                              headerAction: overdue.isEmpty
                                  ? null
                                  : _PostponeButton(
                                      ids: overdue.map((t) => t.id).toList(),
                                    )),
                          // 今天：今天到期（唯一常驻分区，为空也保留标题）
                          ..._section(context, '今天', 'today', today, ext,
                              alwaysShow: canReorder, reorderable: canReorder),
                          // 未来：今天之后到期 + 无截止日期
                          ..._section(context, '未来', 'future', future, ext,
                              reorderable: canReorder),
                          // 重复：重复任务（所有规则）
                          ..._section(context, '重复', 'repeat', repeat, ext,
                              reorderable: canReorder),
                          // 已完成
                          ..._section(context, '已完成', 'done', done, ext,
                              reorderable: canReorder),
                        ] else
                          SliverPadding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: AppColors.pagePadX),
                            sliver: SliverList(
                              delegate: SliverChildListDelegate(
                                filtered
                                    .map((t) => _tile(context, t, key: Key(t.id)))
                                    .toList(),
                              ),
                            ),
                          ),
                        const SliverToBoxAdapter(child: SizedBox(height: 20)),
                      ], // P3-6：CustomScrollView.slivers
                    ),
            ),
          ],
          ),
        );
      },
    );
  }
}

/// 首页标签筛选芯片行：列出所有已用标签，点击切换筛选（再次点击同一标签取消）。
/// A2（v3.1.1 功能增强）：临时静音期细横幅——展示静音截止时刻，提供一键恢复。
/// 仅在静音窗口内渲染（调用方已判 [TaskProvider.remindersMuted]）。
class _MuteBanner extends StatelessWidget {
  final DateTime until;
  const _MuteBanner({required this.until});

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final p = context.read<TaskProvider>();
    // U-1（v3.1.2 审计）：跨天静音补日期——只显示 HH:mm 时「静音到明天 08:00」
    // 看起来像今天 08:00（已过去）。今天只给时刻；明天标「明天」；更远给 M月D日
    //（与设置页的 M/D HH:mm 口径对齐）。
    final now = DateTime.now();
    final isToday = until.year == now.year &&
        until.month == now.month &&
        until.day == now.day;
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final isTomorrow = until.year == tomorrow.year &&
        until.month == tomorrow.month &&
        until.day == tomorrow.day;
    final hh = until.hour.toString().padLeft(2, '0');
    final mm = until.minute.toString().padLeft(2, '0');
    final when = isToday
        ? '$hh:$mm'
        : isTomorrow
            ? '明天 $hh:$mm'
            : '${until.month}月${until.day}日 $hh:$mm';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
      decoration: BoxDecoration(
        color: ext.chip,
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
      ),
      child: Row(
        children: [
          Icon(Symbols.notifications_paused, size: 18, color: ext.meta),
          const SizedBox(width: 8),
          Expanded(
            child: Text('提醒已静音至 $when',
                style: TextStyle(fontSize: 13, color: ext.meta)),
          ),
          TextButton(
            onPressed: () => p.setRemindersMutedUntil(null),
            child: const Text('恢复'),
          ),
        ],
      ),
    );
  }
}

/// A5（v3.1.1 功能增强）：今日三件（MIT）卡——「今天最重要的一件事 ×3」的
/// 承诺机制。数据存 prefs `daily_mit`（经 [TaskProvider] 读写，不写任务字段）：
/// - 已选行实时反映完成 / 删除（完成保留展示划线态，删除即消失）；
/// - 空态按「逾期 → 今天到期 → 高优先级」给最多 3 条建议，一键采纳；
/// - 可折叠；日切后由 provider 清理旧键（自动清空）；
/// - 纯偏好存储，不参与统计口径、不遮挡首页主列表。
class _TodayMitCard extends StatefulWidget {
  const _TodayMitCard();

  @override
  State<_TodayMitCard> createState() => _TodayMitCardState();
}

/// U-4（v3.1.3 审计）：今日三件卡片标题文案的单一真源。满员时不再写
/// 「继续添加（最多 3 件）」——下方建议全部置灰、点按弹「最多 3 件」，
/// 旧文案与状态矛盾。抽成纯函数便于回归测试钉死。
@visibleForTesting
String mitTitleFor(int count, int max) {
  if (count == 0) return '从建议中挑选今天最重要的几件事：';
  if (count >= max) return '已满 $max 件，请先移出一件：';
  return '继续添加（最多 $max 件）：';
}

class _TodayMitCardState extends State<_TodayMitCard> {
  bool _collapsed = false;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TaskProvider>();
    final ext = appColors(context);
    final scheme = Theme.of(context).colorScheme;
    final ids = provider.todayMit;
    // P2-2（v3.1.2 审计）：建议列表常驻——不再按 `ids.isEmpty` 收起。已选 id
    // 由 suggestMitCandidates 内部排除，选中 1 件后其余建议仍可继续添加，
    // 「最多 3 件」的承诺在 UI 上可达；满 3 件后建议行置灰仅提示。
    final suggestions = provider.suggestMitCandidates();
    final mitFull = ids.length >= TaskProvider.kDailyMitMax;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 12),
      decoration: BoxDecoration(
        color: ext.chip,
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(width: 8),
              Icon(Symbols.flag, size: 18, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text('今日三件',
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface)),
              ),
              // P3-8（v3.1.3 审计）：「自选任务」入口——建议池只含逾期 / 今天 /
              // 高优先级，候选不足 3 条或想选池外任务时卡片此前永远到不了 3/3。
              // 满员时降低视觉权重，点击给统一提示（见 [_openMitPicker]）。
              TextButton.icon(
                onPressed: () => _openMitPicker(context, provider),
                icon: Icon(Icons.add,
                    size: 15,
                    color: mitFull
                        ? ext.meta.withValues(alpha: 0.4)
                        : scheme.primary),
                label: Text('自选',
                    style: TextStyle(
                        fontSize: 12,
                        color: mitFull
                            ? ext.meta.withValues(alpha: 0.4)
                            : scheme.primary)),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              Text('${ids.length}/${TaskProvider.kDailyMitMax}',
                  style: TextStyle(fontSize: 12, color: ext.meta)),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  _collapsed ? Symbols.expand_more : Symbols.expand_less,
                  size: 20,
                  color: ext.meta,
                ),
                onPressed: () => setState(() => _collapsed = !_collapsed),
                tooltip: _collapsed ? '展开' : '收起',
              ),
            ],
          ),
          if (!_collapsed) ...[
            if (ids.isNotEmpty)
              ...ids.map((id) {
                final t = provider.byId(id);
                // 惰性过滤已兜住悬空 id，这里只为类型收窄兜底。
                if (t == null) return const SizedBox.shrink();
                return _mitRow(context, provider, t);
              }),
            if (suggestions.isNotEmpty) ...[
              Padding(
                // P2-2：top 随「是否已有已选行」变化，不能用 const。
                padding: EdgeInsets.only(left: 8, top: ids.isEmpty ? 0 : 6),
                child: Text(
                  // U-4（v3.1.3 审计）：满员时不再写「继续添加」，文案与
                  // 下方建议全置灰的状态一致（单一真源见 [mitTitleFor]）。
                  mitTitleFor(ids.length, TaskProvider.kDailyMitMax),
                  style: TextStyle(fontSize: 12, color: ext.meta),
                ),
              ),
              const SizedBox(height: 4),
              ...suggestions.map(
                  (t) => _suggestRow(context, provider, t, full: mitFull)),
            ] else if (ids.isEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text('暂无建议任务，点右上角「自选」从全部待办里挑',
                    style: TextStyle(fontSize: 12, color: ext.meta)),
              ),
          ],
        ],
      ),
    );
  }

  /// U-9（v3.1.2 审计）：今日三件写入失败的专用消费——`toggleTodayMit` 的
  /// false 有两个互斥语义：「已满 3 件被拒」与「落盘失败（内存已回滚）」，
  /// 通用 [consumeTaskWriteResult] 的「任务写入失败」文案面向任务库（MIT 是
  /// 偏好存储，没有「后续操作顺带保存」的自愈），语义不符。
  Future<void> _consumeMitToggle(
      BuildContext context, TaskProvider provider, String id) async {
    // P3-1（v3.1.3 审计）：改消费具名结果，不再靠 `todayMit.length` 反猜失败
    // 原因。悬空 id 占名额时旧实现会把「满员被拒」误报成「保存失败」。
    final result = await provider.toggleTodayMitDetailed(id);
    if (result == MitToggleOutcome.ok || !context.mounted) return;
    String msg;
    if (result == MitToggleOutcome.full) {
      msg = '今日三件最多 ${TaskProvider.kDailyMitMax} 件，请先移出一件再添加';
    } else if (result == MitToggleOutcome.invalid) {
      msg = '该任务已不存在，无法加入今日三件';
    } else {
      msg = '保存失败：今日三件未生效，请重试';
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  /// U-1（v3.1.4 审计）：选一件就 `Navigator.pop` 的旧实现要加 3 件得反复
  /// 打开弹层、重新输入搜索词。改为**多选 + 完成**。
  ///
  /// U-4（v3.1.5 审计）：旧版把「已选项」钉成 `enabled: false` 且不可取消，
  /// 想用 A 替换 B 得关弹层 → 点 B 的 × → 重开 → 重搜（四步）；且满员时
  /// 「自选」直接早退，只弹一条 900ms 提示。现在：满员也允许打开（进入
  /// 「管理 / 替换」态）、已选项同样可勾选取消、没有变化时按钮显示「关闭」，
  /// 有变化才「完成」，提交由 [TaskProvider.setTodayMit] 用完整集合覆盖。
  Future<void> _openMitPicker(
      BuildContext context, TaskProvider provider) async {
    final chosen = provider.todayMit;
    final picked = await showDialog<Set<String>>(
      context: context,
      // P2-2（v3.1.6 审计）：AlertDialog 是更高路由，弹内 SnackBar 会被
      // 本 dialog 盖住；挂消息宿主让「满员」提示显示在 dialog 子树内。
      builder: (dctx) {
        var query = '';
        final selected = <String>{...chosen};
        return SheetMessageHost(
          child: StatefulBuilder(builder: (sctx, setDialogState) {
          // P3-7（v3.1.8 审计）：把完整已选集合传入候选池——已完成的已选项
          // 也要出现在列表里才能取消 / 替换（否则满员提示指向一个不可见的项）。
          final pool = provider.selectableMitTasks(
              query: query, includeIds: chosen.toSet());
          final changed = selected.length != chosen.length ||
              !selected.containsAll(chosen);
          return AlertDialog(
            title: Text(
                '今日三件（${selected.length}/${TaskProvider.kDailyMitMax}）'),
            content: SizedBox(
              width: double.maxFinite,
              height: 360,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    autofocus: chosen.isEmpty,
                    decoration: const InputDecoration(
                      hintText: '搜索标题 / 标签 / 分类',
                      isDense: true,
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (v) => setDialogState(() => query = v),
                  ),
                  const SizedBox(height: 8),
                  // U-4：满员时给出明确指引，而不是让所有点击静默失败。
                  if (selected.length >= TaskProvider.kDailyMitMax)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        '已满 ${TaskProvider.kDailyMitMax} 件：先取消一个已选项再换（含已完成的已选项，均在下方列表）',
                        style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(sctx).colorScheme.primary),
                      ),
                    ),
                  Expanded(
                    child: pool.isEmpty
                        ? const Center(child: Text('没有匹配的任务'))
                        : ListView.builder(
                            itemCount: pool.length,
                            itemBuilder: (_, i) {
                              final t = pool[i];
                              final checked = selected.contains(t.id);
                              return ListTile(
                                dense: true,
                                selected: checked,
                                title: Text(
                                  t.title.isEmpty ? '(无标题)' : t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                    // P3-7：已完成的已选项显式标注，避免用户疑惑
                                    // 为何「未完成任务」列表里出现已完成项。
                                    t.done
                                        ? '${t.category.label} · 已完成（点按可取消选择）'
                                        : t.category.label,
                                    style: const TextStyle(fontSize: 11)),
                                trailing: Icon(
                                  checked
                                      ? Icons.check_box
                                      : Icons.check_box_outline_blank,
                                  size: 18,
                                ),
                                // U-4：已选项也可点——取消即移出今日三件。
                                onTap: () {
                                  if (!checked &&
                                      selected.length >=
                                          TaskProvider.kDailyMitMax) {
                                    showSheetMessage(
                                      sctx,
                                      '今日三件最多 ${TaskProvider.kDailyMitMax} 件，请先取消一个选择',
                                      duration: const Duration(milliseconds: 1400),
                                      isError: true,
                                    );
                                    return;
                                  }
                                  setDialogState(() {
                                    if (checked) {
                                      selected.remove(t.id);
                                    } else {
                                      selected.add(t.id);
                                    }
                                  });
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dctx),
                child: const Text('取消'),
              ),
              FilledButton(
                // U-4：没有变化时按钮语义改为「关闭」，不再点了没反应。
                onPressed: () =>
                    Navigator.pop(dctx, changed ? selected : null),
                child: Text(changed ? '完成' : '关闭'),
              ),
            ],
          );
          // P2-2：闭合 SheetMessageHost（StatefulBuilder 之上）。
        }),
        );
      },
    );
    if (picked == null || !context.mounted) return;
    // U-4：用完整集合覆盖（含取消已选项），名额 / 悬空 id / 落盘失败由
    // provider 统一裁决并回执。
    final ok = await provider.setTodayMit(picked.toList());
    if (!context.mounted || ok) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('保存失败：今日三件未生效，请重试')),
    );
  }

  /// 已选行：圆圈（完成，带撤销）+ 标题（进详情）+ 移出。
  Widget _mitRow(BuildContext context, TaskProvider provider, Task t) {
    final ext = appColors(context);
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        children: [
          InkWell(
            customBorder: const CircleBorder(),
            onTap: () => toggleDoneWithUndo(context, provider, t),
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Icon(
                t.done ? Icons.check_circle : Icons.radio_button_unchecked,
                size: 20,
                color: t.done ? scheme.primary : ext.meta,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => TaskDetailScreen(taskId: t.id))),
              child: Text(
                t.title.isEmpty ? '(无标题)' : t.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  color: t.done ? ext.meta : scheme.onSurface,
                  decoration:
                      t.done ? TextDecoration.lineThrough : TextDecoration.none,
                ),
              ),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '移出今日三件',
            icon: Icon(Symbols.close, size: 16, color: ext.meta),
            onPressed: () => _consumeMitToggle(context, provider, t.id),
          ),
        ],
      ),
    );
  }

  /// 建议行：「+」采纳 + 标题。点击即加入今日三件（可再次点移出）。
  /// P2-2（v3.1.2 审计）：[full]（已满 3 件）时「+」置灰、点击仅提示，
  /// 不再静默拒绝。
  Widget _suggestRow(BuildContext context, TaskProvider provider, Task t,
      {required bool full}) {
    final ext = appColors(context);
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        children: [
          InkWell(
            customBorder: const CircleBorder(),
            onTap: () => _consumeMitToggle(context, provider, t.id),
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: Icon(Icons.add_circle_outline,
                  size: 20, color: full ? ext.meta.withValues(alpha: 0.35) : ext.meta),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => TaskDetailScreen(taskId: t.id))),
              child: Text(
                t.title.isEmpty ? '(无标题)' : t.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 14, color: scheme.onSurface),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TagFilterChips extends StatelessWidget {
  final List<String> allTags;
  final String? active;
  final void Function(String tag) onTap;
  const _TagFilterChips({
    required this.allTags,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final primary = Theme.of(context).colorScheme.primary;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final selectedText = isDark ? AppColors.lightChip : Colors.white;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final tag in allTags)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                onTap: () => onTap(tag),
                child: Container(
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    color: active == tag ? primary : ext.chip,
                    borderRadius: BorderRadius.circular(AppColors.chipRadius),
                  ),
                  child: Center(
                    child: Text(
                      '#$tag',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: active == tag ? selectedText : ext.meta,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 首页筛选芯片行：全部 / 待办 / 已完成 / 逾期 / 今日事件 / 今日完成。
class _FilterChips extends StatelessWidget {
  final TaskProvider provider;
  const _FilterChips({required this.provider});

  static const List<(TaskFilter, String)> _items = [
    (TaskFilter.all, '全部'),
    (TaskFilter.todo, '待办'),
    (TaskFilter.done, '已完成'),
    (TaskFilter.overdue, '逾期'),
    // P2-5（v3.2.0 审计）：看板统计卡跳转用的「仅当日」范围，也给用户一个可见出口。
    (TaskFilter.todayEvents, '今日事件'),
    (TaskFilter.todayDone, '今日完成'),
  ];

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final primary = Theme.of(context).colorScheme.primary;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final selectedText = isDark ? AppColors.lightChip : Colors.white;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final (f, label) in _items)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: GestureDetector(
                onTap: () => provider.setTaskFilter(f),
                child: Container(
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    color: provider.taskFilter == f ? primary : ext.chip,
                    borderRadius: BorderRadius.circular(AppColors.chipRadius),
                  ),
                  child: Center(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: provider.taskFilter == f ? selectedText : ext.meta,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  final int count;
  final Color chipColor;
  final Color metaColor;

  /// P0-2：标题右侧的分区级操作（目前仅「逾期」区使用，放「一键顺延」入口）。
  final Widget? action;
  const _SectionHeader({
    required this.title,
    required this.count,
    required this.chipColor,
    required this.metaColor,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final onBg = Theme.of(context).colorScheme.onBackground;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppColors.contentGap),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 字号统一走 _sectionTitleFontSize，保证各分区标题一样大
              Text(title,
                  style: TextStyle(
                      fontSize: _sectionTitleFontSize,
                      fontWeight: FontWeight.bold,
                      color: onBg)),
              if (action != null) ...[
                const SizedBox(width: 10),
                action!,
              ],
            ],
          ),
          Container(
            height: 19,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: chipColor,
              borderRadius: BorderRadius.circular(AppColors.chipRadius),
            ),
            child: Text('$count',
                style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w500, color: metaColor)),
          ),
        ],
      ),
    );
  }
}

/// P0-2：逾期区头部的「顺延」入口——把该区全部任务整体改期到今天 / 明天 / +N 天，
/// 省去「逾期堆积后逐条改期」的机械劳动。改期走 [TaskProvider.postponeTo]，
/// 提醒由既有链路统一重排。
class _PostponeButton extends StatelessWidget {
  final List<String> ids;
  const _PostponeButton({required this.ids});

  Future<void> _postpone(BuildContext context, DateTime day) async {
    final provider = context.read<TaskProvider>();
    // U9：先记录各任务原截止日期（仅取有截止的），供 snackbar 展示「原日期」。
    final originalDates = <String>{};
    for (final id in ids) {
      final t = provider.byId(id);
      if (t?.dueDate != null) {
        originalDates.add(
            '${t!.dueDate!.month}月${t.dueDate!.day}日');
      }
    }
    // P3-5：预演改期结果——「顺延到今天」而原时刻已过时，一次性任务的截止提醒
    // 会被排到过去时刻、**永远不会触发**。此前只有新建 / 编辑弹层有这条警告，
    // 这里补齐口径一致（预演与 postponeToAs 共用同一个 [Task.shiftedToDay]，
    // 时间段任务的开始时间同步平移，N-P2-1 v3.2.1）。
    final dead = PastDueGuard.countDeadAfter(
      ids.map(provider.byId).whereType<Task>().toList(),
      (t) => t.shiftedToDay(day),
      DateTime.now(),
    );
    if (dead > 0) {
      final go = await PastDueGuard.confirm(
        context,
        count: dead,
        detail: '$dead 项任务的截止时刻已早于当前时刻，'
            '顺延后提醒将不会触发（原时刻保留）。\n\n仍要顺延吗？',
      );
      if (!go || !context.mounted) return;
    }
    // P2-3（v3.2.0 审计）：重复任务循环落点不看 dueDate、无截止任务不会被改动，
    // 两类都从「已顺延 N 条」中剔除并如实告知，避免肯定文案掩盖静默 no-op。
    // N-P3-4（v3.2.1 审计）：本按钮的 id 来自「逾期」分区，天然满足「非重复 +
    // 有截止」，所以下面这个计数结构上恒为 0，文案分支实际不可达（保留是因为
    // postponeToAs 本身对任意 id 集都成立，将来入口扩大后这条断言仍然正确）。
    final skippedCount = ids
        .map(provider.byId)
        .whereType<Task>()
        .where((t) => t.isRepeating || t.dueDate == null)
        .length;
    // U1-2：用定向版本拿到 batchId（撤销横幅按 id 定位本次顺延）。
    // P2-2（v3.0.7 审计）：postponeToAs 异步化并返回 `(batchId, 条数, saved)`——
    // saved=false 时先弹写入失败提示（内存顺延已生效、全量写自愈），横幅照常。
    final r = await provider.postponeToAs(ids, day);
    if (!context.mounted) return;
    final n = r.$2;
    if (n <= 0) {
      // N-P3-4（v3.2.1 审计）：静默 return 会让「顺延」看起来毫无反应（弹层已关）。
      // 逾期区的 id 天然是「非重复 + 有截止」，正常不会走到这里；命中说明任务在
      // 处理期间被删除，或本就已在目标日（no-op 不计入条数）。
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('本次没有需要顺延的任务')),
        );
      }
      return;
    }
    if (!r.$3) {
      showTaskPersistFailedHint(context, provider: provider);
    }
    final origText = originalDates.isEmpty
        ? ''
        : '原截止：${originalDates.take(3).join('、')}'
            '${originalDates.length > 3 ? ' 等 ${originalDates.length} 个日期' : ''}';
    // P3-4 / U3-1（v2.9.5 审计）：此前硬编码 `Duration(seconds: 4)`，与删除的
    // 10 秒不一致；且无「窗口结束」提示。改走唯一实现。
    // U1-2：撤销按 batchId 定向，不再依赖「最近一次批量编辑」。
    // P2-2（v3.0.7 审计）：undoBatchEdit 返回 `(applied, saved)`——saved=false
    // 时任务已回到顺延前状态（内存撤销生效），弹「写入失败」并按成功返回。
    showUndoSnackBar(
      context,
      content: undoContent('已顺延 $n 条任务到 '
          '${day.month}月${day.day}日'
          '${origText.isEmpty ? '' : ' · $origText'}'
          '${skippedCount > 0 ? '；已跳过 $skippedCount 条（重复任务请在详情页「仅此一次改期」）' : ''}'),
      expiredHint: '这 $n 条顺延的撤销窗口已结束',
      onUndo: () async {
        final u = await provider.undoBatchEdit(r.$1);
        if (!u.applied) return false;
        if (!u.saved && context.mounted) {
          showTaskPersistFailedHint(context, provider: provider);
        }
        return true;
      },
    );
  }

  /// 自定义天数：弹窗输入后按「今天 + N 天」改期。
  Future<void> _custom(BuildContext context) async {
    final ctl = TextEditingController(text: '3');
    final days = await showDialog<int>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('顺延天数'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(hintText: '输入天数，如 3'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(d), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(d, int.tryParse(ctl.text.trim())),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctl.dispose();
    // L17（v3.0.8 审计）：区分「取消」（null，静默即可）与「非法值」
    // （≤0 / 非数字）——旧实现把两者混在一个条件里，点「取消」也弹
    // 「请输入大于 0 的天数」，文案说谎。
    if (days == null) return;
    if (days <= 0) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请输入大于 0 的天数')),
        );
      }
      return;
    }
    if (!context.mounted) return;
    final now = DateTime.now();
    // P3-2（v3.2.1 审计）：日历日加法。
    await _postpone(context, addCalendarDays(DateTime(now.year, now.month, now.day), days));
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return PopupMenuButton<String>(
      padding: EdgeInsets.zero,
      tooltip: '一键顺延',
      child: Container(
        height: 26,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: primary.withOpacity(0.12),
          borderRadius: BorderRadius.circular(AppColors.chipRadius),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Symbols.schedule, size: 15, color: primary),
            const SizedBox(width: 4),
            Text('顺延',
                style: TextStyle(
                    fontSize: 12,
                    color: primary,
                    fontWeight: FontWeight.w500)),
          ],
        ),
      ),
      onSelected: (v) async {
        switch (v) {
          case 'today':
            await _postpone(context, today);
            break;
          case 'tomorrow':
            // P3-2（v3.2.1 审计）：日历日加法（旧实现在 DST 地区「明天」会落到今天）。
            await _postpone(context, addCalendarDays(today, 1));
            break;
          case 'custom':
            await _custom(context);
            break;
          default:
            final d = int.tryParse(v);
            if (d != null) {
              await _postpone(context, addCalendarDays(today, d));
            }
        }
      },
      itemBuilder: (_) => const [
        PopupMenuItem(value: 'today', child: Text('顺延到今天')),
        PopupMenuItem(value: 'tomorrow', child: Text('顺延到明天')),
        PopupMenuItem(value: '3', child: Text('顺延 3 天')),
        PopupMenuItem(value: '7', child: Text('顺延 7 天')),
        PopupMenuItem(value: 'custom', child: Text('自定义天数…')),
      ],
    );
  }
}

/// 搜索结果中的习惯行：复用习惯卡片的视觉（emoji 圆头像 + 标题 + 连续天数/频率），
/// 点击直达习惯详情弹层（新P2-2，v2.9.7 审计——此前只切 Tab，归档习惯无任何下文）。
class _SearchHabitRow extends StatelessWidget {
  final Habit habit;
  final VoidCallback? onTap;
  const _SearchHabitRow({required this.habit, this.onTap});

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final hp = context.watch<HabitProvider>();
    final streak = hp.currentStreak(habit);
    final freq = habit.weekdays.isEmpty
        ? '每天'
        : '每周 ${habit.weekdays.map(_wdLabel).join(' ')}';
    return Padding(
      padding: const EdgeInsets.only(bottom: AppColors.contentGap),
      child: Material(
        color: ext.chip,
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppColors.cardRadius),
          onTap: onTap,
          child: ListTile(
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            leading: CircleAvatar(
              backgroundColor: Color(habit.colorValue),
              child: Text(habit.emoji, style: const TextStyle(fontSize: 20)),
            ),
            title: Text(habit.title,
                style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text('连续 $streak 天 · $freq',
                style: TextStyle(color: ext.meta, fontSize: 12)),
            trailing: Icon(Symbols.chevron_right, color: ext.meta, size: 20),
          ),
        ),
      ),
    );
  }
}

/// 可滑动的任务行：
/// - 向右滑（startToEnd）删除任务，删除后回调 onDeleted(removed) 并支持撤销；
/// - 向左滑（endToStart）进入编辑，回调 onEdit（通常是打开编辑面板，不删除）；
/// - 长按主体进入多选模式（onLongPress），由父级控制 [selecting]；
/// - [selecting] 为 true 时：禁用滑动手势，整行点击切换选中（onSelect）。
class _DismissibleTask extends StatelessWidget {
  final Task task;
  final bool selecting;
  final bool selected;
  final VoidCallback? onToggle;
  final VoidCallback? onLongPress;
  final VoidCallback? onEdit;
  final VoidCallback? onSelect;
  /// U1-2（v2.9.5 审计）：回调带上 [TaskProvider.deleteTaskAs] 的 `batchId`，
  /// 让撤销横幅能**定向**还原本次删除（而非「最近一次」）。
  final void Function(int batchId, Task removed) onDeleted;
  /// U5：转发给 [TaskRow.constrainTitleWidth]（仅拖拽重排场景为 true）。
  final bool constrainTitleWidth;
  const _DismissibleTask({
    required this.task,
    this.selecting = false,
    this.selected = false,
    this.onToggle,
    this.onLongPress,
    this.onEdit,
    this.onSelect,
    this.constrainTitleWidth = false,
    required this.onDeleted,
  });

  @override
  Widget build(BuildContext context) {
    final row = TaskRow(
      task: task,
      onToggle: selecting ? null : onToggle,
      onLongPress: selecting ? null : onLongPress,
      onTap: selecting
          ? null
          : () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => TaskDetailScreen(taskId: task.id),
                ),
              ),
      selecting: selecting,
      selected: selected,
      onSelect: selecting ? onSelect : null,
      constrainTitleWidth: constrainTitleWidth,
    );

    // 多选模式下不响应滑动手势
    if (selecting) return row;

    final error = Theme.of(context).colorScheme.error;
    final ext = appColors(context);
    return Dismissible(
      key: Key(task.id),
      direction: DismissDirection.horizontal,
      // 向右滑：左侧露出「删除」红色背景
      background: _deleteBg(error, Alignment.centerLeft),
      // 向左滑：右侧露出「编辑」蓝色背景
      secondaryBackground: _editBg(ext.accent, Alignment.centerRight),
      confirmDismiss: (direction) async {
        if (direction == DismissDirection.endToStart) {
          // 向左滑 = 编辑：不让 Dismissible 真正消失，先回弹再打开编辑面板。
          onEdit?.call();
          return false;
        }
        // 向右滑 = 删除。
        // F-09 修复：右滑是**最顺手**的方向（拇指自然起手），此前却无确认直接删除，
        // 与「批量删除有二次确认、清空回收站有二次确认」的其它破坏性操作口径不一致，
        // 只靠 5 秒 SnackBar 兜底（容易错过）。这里补一层轻量确认，
        // 保留滑删的顺手、去掉误触的杀伤力。
        final name = task.title.trim();
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (d) => AlertDialog(
            title: const Text('删除任务？'),
            content: Text(name.isEmpty
                ? '该任务将移入回收站（可在 $kUndoWindowSeconds 秒内撤销）。'
                : '「$name」将移入回收站（可在 $kUndoWindowSeconds 秒内撤销）。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(d, false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: error),
                onPressed: () => Navigator.pop(d, true),
                child: const Text('删除'),
              ),
            ],
          ),
        );
        return confirmed ?? false;
      },
      onDismissed: (_) {
        // 只有右滑（startToEnd）会走到这里。
        // U1-2：取定向 batchId（点这条横幅的撤销只还原本次删除）。
        // P2-2（v3.0.7 审计）：deleteTaskAs 异步化——落盘失败已回滚内存
        // （batchId=0、removed=null），此时不弹横幅（没有真删除，无可撤销
        // 之物），由全局提示「删除未生效」；本回调为 void 契约（Dismissible
        // onDismissed），反馈走 ScaffoldMessenger 单点。
        context.read<TaskProvider>().deleteTaskAs(task.id).then((r) {
          final removed = r.$2;
          if (removed == null) {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('删除未生效，请重试')),
              );
            }
            return;
          }
          onDeleted(r.$1, removed);
        });
      },
      child: row,
    );
  }

  Widget _deleteBg(Color error, Alignment align) => Container(
        decoration: BoxDecoration(
          color: error,
          borderRadius: BorderRadius.circular(AppColors.cardRadius),
        ),
        alignment: align,
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: const Icon(Symbols.delete, color: Colors.white, size: 24),
      );

  Widget _editBg(Color accent, Alignment align) => Container(
        decoration: BoxDecoration(
          color: accent,
          borderRadius: BorderRadius.circular(AppColors.cardRadius),
        ),
        alignment: align,
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: const Icon(Symbols.edit, color: Colors.white, size: 24),
      );
}

/// U3-5 / P3-10（v2.9.4 审计）：删除撤销窗口的时长与文案已统一到
/// `theme/ui_durations.dart` 的 [kUndoWindow]（原为 5 秒、散落四处字面量）。
///
/// P3-5 / P2-4 / U1-2（v2.9.5 审计）：本文件的删除横幅改为走
/// `widgets/undo_snack_bar.dart` 的唯一实现，四个历史问题一次收口：
/// - **P2-4**：删掉了残留的 `Future.delayed(kUndoWindow, controller.close)`
///   ——它会在第 1 条窗口到点时把**队列中正在展示的第 2 条**一起收起
///   （debug 断言失败 / release 静默截断别人的撤销窗口）；
/// - **P3-5**：窗口超时补一句「撤销窗口已结束」，不再让用户点空气；
/// - **U1-2**：撤销按 [batchId] 定向（横幅闭包持有自己那次删除的 id），
///   不再依赖「最近一次」的单槽缓冲；
/// - **U3-2 / U3-8**：全程不调 `hideCurrentSnackBar()`——`ScaffoldMessenger`
///   自带队列，主动清场等于亲手丢掉上一条撤销机会。
///
/// 单个删除后底部提示，支持撤销。
///
/// [batchId] 来自 [TaskProvider.deleteTaskAs]，用于定向撤销；[removed] 为被删
/// 任务（撤销后凭 id 判断内存是否已恢复——P2-2，v3.0.7 审计）。
void _showUndoSnackBar(
    BuildContext context, TaskProvider provider, int batchId, Task removed) {
  showUndoSnackBar(
    context,
    content: undoContent('已删除「${removed.title}」'),
    expiredHint: '「${removed.title}」的撤销窗口已结束',
    // P2-2（v2.9.6 审计）：undoDelete 返回是否真正生效（缓冲被彻底删除 /
    // 清空回收站作废时为 false），由 showUndoSnackBar 统一提示「撤销已失效」，
    // 不再静默 no-op。
    // P2-2（v3.0.7 审计）：undoDelete 返回 `(applied, saved)`——applied=true
    // + saved=false 时任务已回到列表（内存撤销生效、仅未持久化），弹「写入
    // 失败」并按成功返回（全量写自愈），不误报「撤销已失效」。
    onUndo: () async {
      final r = await provider.undoDelete(batchId);
      if (!r.applied) return false;
      if (!r.saved && context.mounted) {
        showTaskPersistFailedHint(context, provider: provider);
      }
      // N-P3-10（v3.2.1 审计）：恢复的任务若占用了今日三件名额，被挤出的那条
      // 如实告知（此前是读取层静默截断，用户只看到「刚选的任务不见了」）。
      final mitNote = provider.takeMitEvictionNote();
      if (mitNote != null && context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(mitNote)));
      }
      return true;
    },
  );
}

/// 批量删除后底部提示，支持整体撤销。
///
/// [batchId] 来自 [TaskProvider.deleteTasksAs]。
void _showBatchUndoSnackBar(
    BuildContext context, TaskProvider provider, int batchId, int count) {
  showUndoSnackBar(
    context,
    content: undoContent('已删除 $count 个任务'),
    expiredHint: '这 $count 个任务的撤销窗口已结束',
    onUndo: () async {
      final r = await provider.undoDelete(batchId);
      if (!r.applied) return false;
      if (!r.saved && context.mounted) {
        showTaskPersistFailedHint(context, provider: provider);
      }
      // N-P3-10（v3.2.1 审计）：恢复的任务若占用了今日三件名额，被挤出的那条
      // 如实告知（此前是读取层静默截断，用户只看到「刚选的任务不见了」）。
      final mitNote = provider.takeMitEvictionNote();
      if (mitNote != null && context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(mitNote)));
      }
      return true;
    },
  );
}
