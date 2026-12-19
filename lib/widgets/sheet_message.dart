/// P2-2（v3.1.6 审计）：**弹层内可见消息**的唯一真源。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;

/// P2-2（v3.1.6 审计）：**弹层内可见消息**的唯一真源。
///
/// 旧实现的所有提示都走 `ScaffoldMessenger.of(context).showSnackBar`，
/// 而 `showModalBottomSheet` / `showDialog` 是 Navigator 中更高的路由：
/// SnackBar 挂在主 Scaffold 上，被弹层整块盖住。审计探针实测
/// 「snack=Rect(0,552,800,600) 落在 sheet=Rect(0,300,800,600) 内、
/// scaffold ancestors: sheet=0 snack=1」，即提示存在但用户永远看不到。
/// 快速录入 500 字上限、新建落盘失败、今日三件满员、习惯名称为空等
/// 多轮补上的「如实告知」因此全部失效。
///
/// 方案：每个弹层的 builder 根部挂一个 [SheetMessageHost]（不改布局约束，
/// 消息条以 Stack 顶层浮在弹层内容之上），并把弹层内的 SnackBar 调用
/// 统一换成 [showSheetSnackBar]。该函数：
/// - 找到最近的 host → 在**弹层子树内**渲染内联消息条（可被命中、可读、可关闭）；
/// - 找不到 host（普通页面）→ 原样退回 `ScaffoldMessenger`，行为零变化。
///
/// 这样「告知载体是否可见」由一处收口，后续新增弹层只需挂 host，
/// 不会再把关键失败回执写进弹层背后的 SnackBar。

/// U-1（v3.1.8 审计）：非交互消息条预留的布局高度（含 margin / padding），
/// 使贴底点穿的提示不会视觉覆盖底部主操作按钮。
///
/// P3-2（v3.2.8 审计）：**交互态（带撤销按钮）同样预留**——旧实现只给非交互态
/// 留空，撤销条直接盖在弹层最后一行任务上 10 秒：用户想再点一次该行，点到的是
/// 「撤销」。（交互态本就拦截点击，覆盖等于「既看不见又点不到」。）
///
/// P3-1′（v3.2.9 审计）：本常量降级为**首帧估计值**。旧实现按固定 56dp 预留，
/// 而消息条高度随文案长度与系统字号变化：textScale 2.0 + 长标题实测横幅高
/// 198dp（屏高 800），预留 56 时重叠 98px，最后一行被整段压住；默认字号下长
/// 标题折两行也会超出。现在由 [_MeasureSize] 实测横幅高度并在下一帧同步
/// （见 [SheetMessageHostState._bannerHeight]），本常量只用于测量完成前的首帧。
const double _kBannerReservedHeight = 56;

/// P3-1′（v3.2.9 审计）：测量子节点实际尺寸的轻量 RenderObject 包装。
///
/// 用于「预留高度必须等于横幅真实高度」：横幅宽度由屏宽决定、与预留高度无关，
/// 因此「测量 → 回写 padding」不会形成布局回路（一轮即收敛）。
class _MeasureSize extends SingleChildRenderObjectWidget {
  const _MeasureSize({required this.onChange, required Widget super.child});

  final ValueChanged<Size> onChange;

  @override
  _RenderMeasureSize createRenderObject(BuildContext context) =>
      _RenderMeasureSize(onChange);

  @override
  void updateRenderObject(
      BuildContext context, _RenderMeasureSize renderObject) {
    renderObject.onChange = onChange;
  }
}

class _RenderMeasureSize extends RenderProxyBox {
  _RenderMeasureSize(this.onChange);

  ValueChanged<Size> onChange;
  Size? _last;

  @override
  void performLayout() {
    super.performLayout();
    final size = child?.size ?? Size.zero;
    if (_last == size) return;
    _last = size;
    // 布局阶段不能 setState：排到帧后回写。
    WidgetsBinding.instance.addPostFrameCallback((_) => onChange(size));
  }
}

/// 弹层内消息条的控制器，由 [SheetMessageHost] 注册到 widget 树中。
class SheetMessageScope extends InheritedWidget {
  const SheetMessageScope({
    super.key,
    required this.hostState,
    required this.show,
    required this.enqueue,
    required super.child,
  });

  /// 宿主 State，供进度层收起后 flush 排队消息。
  final SheetMessageHostState hostState;

  /// 立即显示（当前没有更高路由覆盖时）。
  ///
  /// [onTimeout]：仅当这条消息**真的展示到自然超时**（用户没点动作、没手动
  /// 关闭）时回调。P3-4（v3.1.9 审计）新增——撤销条此前用裸 `Future.delayed`
  /// 补「窗口已结束」，排队中的条目不提前提示这件事只能由宿主裁决。
  ///
  /// [expiredHint]（P3-2，v3.2.8 审计）：弹层在消息展示期间被关闭时，本条会被
  /// **移交给根 ScaffoldMessenger** 继续展示剩余时长；[onTimeout] 里的回调依赖
  /// 已销毁的弹层 context 而无法再弹提示，故把「窗口已结束」文案一并带过来。
  final void Function(
    String message, {
    Duration duration,
    bool isError,
    String? actionLabel,
    VoidCallback? onAction,
    VoidCallback? onTimeout,
    String? expiredHint,
  }) show;

  /// P2-2：进度弹层（更高路由）仍在前台时把消息排队，待它退场后由
  /// `_withRestoreProgress` 调 [SheetMessageHostState.flushQueued] 统一显示。
  final void Function(
    String message, {
    Duration duration,
    bool isError,
    String? actionLabel,
    VoidCallback? onAction,
    VoidCallback? onTimeout,
    String? expiredHint,
  }) enqueue;

  @override
  bool updateShouldNotify(SheetMessageScope oldWidget) => false;
}

/// [_SheetMessage] 的一条待显示消息。
typedef _QueuedMessage = ({
  String text,
  Duration duration,
  bool isError,
  String? actionLabel,
  VoidCallback? onAction,
  VoidCallback? onTimeout,
  String? expiredHint,
});

/// U-3（v3.1.7 审计）：失败 / 校验类文案判定（公开，便于回归测试）。
///
/// 旧实现用 `snackBar.backgroundColor != null` 推断「是否失败」，而全仓
/// SnackBar 几乎从不设置 backgroundColor —— 绝大多数失败提示仍用中性色
/// `inverseSurface`，与 `showSheetMessage(..., isError: true)` 的显式口径
/// 不一致。调用方仍可用 `isError:` 显式覆盖本函数的判定。
bool sheetMessageLooksLikeError(String text) {
  const markers = <String>[
    '失败', '错误', '异常', '无法', '不能', '未保存', '不允许', '损坏',
    '请检查', '请填写', '请输入', '请至少', '请重新', '超出', '已截断',
    '过多', '超限', '上限', '没有', '为空', '已跳过', '不存在', '拒绝',
  ];
  for (final marker in markers) {
    if (text.contains(marker)) return true;
  }
  return false;
}

/// 弹层内消息的唯一展示位。包在弹层内容外层即可，不改变 child 的布局约束。
class SheetMessageHost extends StatefulWidget {
  const SheetMessageHost({super.key, required this.child});

  final Widget child;

  @override
  State<SheetMessageHost> createState() => SheetMessageHostState();
}

class SheetMessageHostState extends State<SheetMessageHost> {
  String? _message;
  bool _isError = false;
  String? _actionLabel;
  VoidCallback? _onAction;
  VoidCallback? _onTimeout;
  Timer? _timer;

  /// P3-2（v3.2.8 审计）：当前展示的消息原文与截止时刻。
  ///
  /// 弹层在消息（尤其是 10 秒撤销条）展示期间被关闭时，[dispose] 里要把**剩余
  /// 窗口**移交给根 ScaffoldMessenger —— 旧实现 `_timer.cancel()` 后消息与撤销
  /// 入口一同消失，用户既点不到「撤销」，也收不到「窗口已结束」的回执。
  _QueuedMessage? _current;
  DateTime? _currentDeadline;

  /// 根 ScaffoldMessenger（P3-2，v3.2.8 审计）：dispose 时用它接管未消费的消息。
  /// 在 [didChangeDependencies] 里捕获——`dispose` 阶段不能再做 InheritedWidget 查找。
  ScaffoldMessengerState? _rootMessenger;

  /// P3-1′（v3.2.9 审计）：**实测**的横幅高度（含 margin），用于精确预留。
  /// 空值 = 还没量过（首帧），退回 [_kBannerReservedHeight]。
  double? _bannerHeight;

  /// P3-4（v3.1.9 审计）：展示中消息的**显示序号**。消息条同一时刻只显示一条，
  /// 但「显示 A → A 超时 → 显示 B」之间旧定时器可能还没被回收；序号让陈旧
  /// 定时器认领不到自己那一代，避免误关后一条。
  int _displaySeq = 0;

  /// 被更高路由（进度弹层 / AlertDialog 覆盖）挡住时排队：退场后只显示最后一条
  /// （结果页语义上的「最终结论」）。
  final List<_QueuedMessage> _pending = <_QueuedMessage>[];

  /// P3-4（v3.1.9 审计）：展示中消息的 **FIFO 队列**。
  ///
  /// 旧实现只有单个 `_message` 槽，弹层内连续两次 `showUndoSnackBar` 时后一条
  /// 直接覆盖前一条——前一次的「撤销」入口被静默吞掉（根 Scaffold 路径是队列，
  /// 会保留两条）。现在与框架 `ScaffoldMessenger` 同口径：一条展示完（超时 /
  /// 点动作 / 手动关闭）后再显示下一条。
  final List<_QueuedMessage> _queue = <_QueuedMessage>[];

  /// 查找当前 context 所属弹层的消息宿主（供进度层收起后 flush 用）。
  static SheetMessageHostState? maybeOf(BuildContext context) => context
      .getInheritedWidgetOfExactType<SheetMessageScope>()
      ?.hostState;

  /// 供 [showSheetSnackBar] / [showSheetMessage] 调用；非弹层场景不会走到这里。
  void show(
    String message, {
    Duration duration = const Duration(seconds: 3),
    bool isError = false,
    String? actionLabel,
    VoidCallback? onAction,
    VoidCallback? onTimeout,
    String? expiredHint,
  }) {
    _present((
      text: message,
      duration: duration,
      isError: isError,
      actionLabel: actionLabel,
      onAction: onAction,
      onTimeout: onTimeout,
      expiredHint: expiredHint,
    ));
  }

  /// 展示一条消息：正在展示别的消息时按 FIFO 排队（P3-4）。
  void _present(_QueuedMessage m) {
    if (!mounted) return;
    if (_message != null) {
      _queue.add(m);
      return;
    }
    _display(m);
  }

  void _display(_QueuedMessage m) {
    if (!mounted) return;
    final seq = ++_displaySeq;
    _current = m;
    _currentDeadline = DateTime.now().add(m.duration);
    setState(() {
      _message = m.text;
      _isError = m.isError;
      _actionLabel = m.actionLabel;
      _onAction = m.onAction;
      _onTimeout = m.onTimeout;
    });
    _timer?.cancel();
    _timer = Timer(m.duration, () {
      if (!mounted || seq != _displaySeq) return;
      // P3-4：超时才回调「窗口已结束」类补白——被动作或手动关闭收起的条目
      // 不补（与根 Scaffold 的 `closed.reason == timeout` 口径一致）。
      final cb = _onTimeout;
      _advance();
      cb?.call();
    });
  }

  /// 收起当前消息并推进队列；队列空则只清空槽位。
  void _advance() {
    _timer?.cancel();
    _timer = null;
    _current = null;
    _currentDeadline = null;
    if (!mounted) return;
    // U-2″（v3.3.0 审计）：队列为空 → 清空槽位并复位实测横幅高。旧实现只在
    // 下次实测回调里覆盖，长文案（2.0 字号约 200dp）结束、下一条短消息
    // （56dp）入树的首帧仍按 200dp 预留，下一帧才收回，动画帧里表现为一次
    // 约 16ms 的跳动。复位后下一条消息首帧退回默认预留。
    // 队列非空（长 → 短排队切换）同理：实测高度只属于刚收起的这条消息，
    // 进入下一条前先复位，由新一轮测量回写。
    _bannerHeight = null;
    if (_queue.isEmpty) {
      if (_message != null) {
        setState(() {
          _message = null;
          _actionLabel = null;
          _onAction = null;
          _onTimeout = null;
        });
      }
      return;
    }
    final next = _queue.removeAt(0);
    _display(next);
  }

  /// P3-4：动作按钮的消费口——**先收起横幅再执行动作**。
  ///
  /// 旧实现按下后不清理槽位，横幅连同「撤销」按钮一直挂到 10 秒定时器结束，
  /// 用户可重复点按撤销闭包（幂等场景无碍，语义上不该可点），也会误以为
  /// 「点了没生效」。失败提示由动作内部另行 `show`（此时槽位已空，直接展示）。
  void _runAction() {
    final act = _onAction;
    _advance();
    act?.call();
  }

  void _dismiss() => _advance();

  /// P3-1′（v3.2.9 审计）：横幅实测高度回写——预留高度与横幅同源。
  void _onBannerMeasured(Size size) {
    if (!mounted) return;
    // U-2″（v3.3.0 审计）：横幅已收起后到达的陈旧测量（排到帧后的回调）不再
    // 回写——否则刚在 _advance 里复位的 _bannerHeight 会被旧高度重新填上。
    if (_message == null) return;
    final h = size.height;
    if (_bannerHeight != null && (_bannerHeight! - h).abs() < 0.5) return;
    setState(() => _bannerHeight = h);
  }

  /// 当前实测的横幅高度（仅测试可见，用于核对「预留 ≥ 实测」）。
  @visibleForTesting
  double? get debugBannerHeight => _bannerHeight;

  /// 进度层（showDialog 等更高路由）仍在前台时先排队，避免消息条被它盖住。
  void enqueue(
    String message, {
    Duration duration = const Duration(seconds: 3),
    bool isError = false,
    String? actionLabel,
    VoidCallback? onAction,
    VoidCallback? onTimeout,
    String? expiredHint,
  }) {
    _pending.add((
      text: message,
      duration: duration,
      isError: isError,
      actionLabel: actionLabel,
      onAction: onAction,
      onTimeout: onTimeout,
      expiredHint: expiredHint,
    ));
    // P3-2（v3.1.7 审计）：入队本身不触发 rebuild，必须主动调度一次检查。
    // 若此刻已被更高路由覆盖，build 中的 ModalRoute.isCurrent 依赖会在
    // 覆盖退场时重建并再次 flush；两条合起来覆盖所有入队路径。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pending.isEmpty) return;
      if (ModalRoute.of(context)?.isCurrent ?? true) flushQueued();
    });
  }

  /// 由 `_withRestoreProgress` 在进度弹层收起后调用；多条排队消息取最后一条
  /// （结果页语义上就是「最终结论」，避免连续闪烁覆盖）。
  void flushQueued() {
    if (_pending.isEmpty) return;
    final last = _pending.removeLast();
    _pending.clear();
    if (!mounted) return;
    _present(last);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // P3-2（v3.2.8 审计）：dispose 阶段不能再做 InheritedWidget 查找，提前抓住
    // 根 messenger（弹层自身不提供 ScaffoldMessenger，拿到的一定是根那个）。
    _rootMessenger = ScaffoldMessenger.maybeOf(context);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _handOffToRoot();
    super.dispose();
  }

  /// P3-2（v3.2.8 审计）：弹层被关闭时把**还没消费完**的消息移交给根
  /// ScaffoldMessenger，保留剩余撤销窗口。
  ///
  /// 旧实现只 `_timer.cancel()`：消息条与「撤销」入口随弹层一起消失，且因为
  /// 定时器被取消，连「撤销窗口已结束」的补白都不会出现——用户以为撤销仍然有效。
  /// 这里按剩余时长重建 SnackBar（撤销动作原样搬运），超时收起时补一句
  /// 该消息自带的 [expiredHint]（或通用「撤销窗口已结束」）。
  ///
  /// P3-2′（v3.2.9 审计）：**只移交带动作的消息**。P3-2 的目标是「别让撤销入口
  /// 消失」，旧实现却把 `_current` / `_queue` / `_pending` 无条件全部搬走：在弹层里
  /// 看到「已跳过」「写入失败」这类没有撤销动作的瞬时提示后立刻关闭弹层，同一句
  /// 话会搬到页面底部**再显示一次**剩余时长，而它已经和当前页面毫无关系；`_pending`
  /// （进度层排队结论）同样会被提前抖出来。无动作消息按旧行为随宿主销毁。
  void _handOffToRoot() {
    final messenger = _rootMessenger;
    final current = _current;
    final currentHasAction = current != null && current.onAction != null;
    final items = <_QueuedMessage>[
      if (currentHasAction) current,
      ..._queue.where((m) => m.onAction != null),
      ..._pending.where((m) => m.onAction != null),
    ];
    _queue.clear();
    _pending.clear();
    if (messenger == null || items.isEmpty) return;
    final now = DateTime.now();
    // dispose 发生在路由退场动画里，直接 showSnackBar 会在退场的 layout 阶段
    // 触发 messenger 的 setState；排到帧后执行。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!messenger.mounted) return;
      for (var i = 0; i < items.length; i++) {
        final m = items[i];
        // 第一条（正在展示的那条）只保留剩余时长；排队中的按其完整时长展示。
        var duration = m.duration;
        if (i == 0 && currentHasAction && _currentDeadline != null) {
          final left = _currentDeadline!.difference(now);
          duration = left > const Duration(seconds: 1)
              ? left
              : const Duration(seconds: 1);
        }
        var actionPressed = false;
        final onAction = m.onAction;
        final controller = messenger.showSnackBar(SnackBar(
          content: Text(m.text),
          duration: duration,
          action: (m.actionLabel != null && onAction != null)
              ? SnackBarAction(
                  label: m.actionLabel!,
                  onPressed: () {
                    actionPressed = true;
                    onAction();
                  },
                )
              : null,
        ));
        if (onAction == null) continue;
        controller.closed.then((reason) {
          if (actionPressed || reason != SnackBarClosedReason.timeout) return;
          if (!messenger.mounted) return;
          messenger.showSnackBar(SnackBar(
            content: Text(m.expiredHint ?? '撤销窗口已结束'),
            duration: const Duration(seconds: 2),
          ));
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // P3-2（v3.1.7 审计）：普通 AlertDialog / 口令框覆盖弹层时 `_dispatch`
    // 会把消息压进 `_queued`，而旧实现唯一的消费者是 backup_sheet 的进度层
    // flush —— 其它路径的消息一直滞留到 host 销毁被丢弃。这里读取
    // ModalRoute.isCurrent 建立依赖：高路由退场、本弹层重新 current 时
    // Flutter 会 rebuild 本 State，再用 post-frame 统一 flush。
    final routeIsCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (_pending.isNotEmpty && routeIsCurrent) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _pending.isEmpty) return;
        if (ModalRoute.of(context)?.isCurrent ?? true) flushQueued();
      });
    }
    final interactive = _actionLabel != null && _onAction != null;
    return SheetMessageScope(
      hostState: this,
      show: show,
      enqueue: enqueue,
      // Stack：消息条是 positioned 子项，不参与 child 的尺寸计算，
      // 因此不会给 bottom sheet 的 SingleChildScrollView 引入无界高度约束。
      // U-2（v3.1.7 审计）：旧实现 `top: 0` 正好压住底部弹层的标题 /
      // 拖拽手柄且拦截点击。改为贴底 + 非交互消息条点穿（自动 3 秒消失，
      // 不留不可点的关闭按钮），既避开顶部控件，也不挡住点击。
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // U-1（v3.1.8 审计）：为消息条预留布局高度。旧实现消息条贴底且
          // IgnorePointer 点穿，视觉上盖住「保存 / 删除 / 确定」主操作，
          // 用户看不到按钮却可能点到它。预留一段空白后消息条只覆盖该空白区，
          // 点穿不再有误触风险。
          // P3-1（v3.2.8 审计）：**交互态也预留**——撤销条盖住最后一行任务
          // 时点击会被它截获（用户想再勾一次该行，点到的是「撤销」）。
          // P3-1′（v3.2.9 审计）：预留量改为**实测横幅高度**——固定 56dp 在
          // 长文案 / textScale 2.0 下远小于真实横幅（实测 198dp），重叠 98px。
          Padding(
            padding: EdgeInsets.only(
                bottom: _message == null
                    ? 0
                    : (_bannerHeight ?? _kBannerReservedHeight)),
            child: widget.child,
          ),
          if (_message != null)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: _MeasureSize(
                onChange: _onBannerMeasured,
                child: IgnorePointer(
                  ignoring: !interactive,
                  child: _SheetMessageBanner(
                    message: _message!,
                    isError: _isError,
                    actionLabel: _actionLabel,
                    // P3-4（v3.1.9 审计）：动作按钮改走「先收起再执行」。
                    onAction: interactive ? _runAction : null,
                    showClose: interactive,
                    onClose: _dismiss,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SheetMessageBanner extends StatelessWidget {
  const _SheetMessageBanner({
    required this.message,
    required this.isError,
    required this.onClose,
    required this.showClose,
    this.actionLabel,
    this.onAction,
  });

  final String message;
  final bool isError;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback onClose;
  /// U-2（v3.1.7 审计）：点穿态下不展示点不到的关闭按钮。
  final bool showClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bg = isError ? scheme.errorContainer : scheme.inverseSurface;
    final fg = isError ? scheme.onErrorContainer : scheme.onInverseSurface;
    return Material(
      color: Colors.transparent,
      child: Container(
        key: const Key('sheet-message'),
        margin: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(12),
          boxShadow: const [BoxShadow(blurRadius: 6, color: Colors.black26)],
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(isError ? Icons.error_outline : Icons.info_outline,
                size: 18, color: fg),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                key: const Key('sheet-message-text'),
                style: TextStyle(fontSize: 13, height: 1.3, color: fg),
              ),
            ),
            if (actionLabel != null && onAction != null)
              TextButton(
                onPressed: onAction,
                style: TextButton.styleFrom(
                  foregroundColor: fg,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(actionLabel!, style: const TextStyle(fontSize: 12)),
              ),
            if (showClose)
              GestureDetector(
                onTap: onClose,
                child: Icon(Icons.close, size: 16, color: fg),
              ),
          ],
        ),
      ),
    );
  }
}

/// P2-2：进度层期间由「主页面 context」发出的消息（backup_sheet 的恢复/备份
/// 结果提示）同样会被进度 AlertDialog 盖住。这里用全局队列 + 层数开关把它们
/// 延后到进度层收起，由 [flushPendingSheetMessages] 统一在主 Scaffold 显示。
int _progressLayers = 0;
final List<SnackBar> _pendingSnackBars = <SnackBar>[];

/// P2-1（v3.1.9 审计）：进度层进出事件订阅表。
///
/// 「进度层期间暂停自动锁」旧实现只在 `_resetIdleTimer()` 里跳过重新计时，
/// 进入进度层**之前**已经挂好的空闲定时器仍然会到点触发锁定。真正的「暂停」
/// 必须由进度层自己通知外界：push 时撤销计时、pop 时重启计时。这里用一份
/// 极简监听表承载该事件，避免 `main.dart` 去轮询 [sheetProgressActive]。
final List<VoidCallback> _progressLayerListeners = <VoidCallback>[];

void addSheetProgressLayerListener(VoidCallback listener) {
  if (!_progressLayerListeners.contains(listener)) {
    _progressLayerListeners.add(listener);
  }
}

void removeSheetProgressLayerListener(VoidCallback listener) {
  _progressLayerListeners.remove(listener);
}

void _notifyProgressLayerListeners() {
  for (final listener in List<VoidCallback>.of(_progressLayerListeners)) {
    try {
      listener();
    } catch (_) {
      // 单个监听方异常不影响其余（进度层主流程绝不能被订阅方拖垮）。
    }
  }
}

/// 进度层计数（由 `_withRestoreProgress` 在 push / pop 时维护）。
void pushSheetProgressLayer() {
  _progressLayers++;
  _notifyProgressLayerListeners();
}

void popSheetProgressLayer() {
  if (_progressLayers > 0) _progressLayers--;
  _notifyProgressLayerListeners();
}

/// P2-4（v3.1.8 审计）：当前是否有长任务进度层（备份 / 恢复）。空闲自动锁
/// 在此期间必须暂停——否则恢复任务仍在后台跑，30 秒后锁屏把进度层弹掉，
/// 结果提示丢失，用户解锁后无从确认恢复是否完成。
bool get sheetProgressActive => _progressLayers > 0;

/// 在进度弹层收起后调用：显示排队期间积累的最后一条结论性提示。
void flushPendingSheetMessages(BuildContext context) {
  if (_pendingSnackBars.isEmpty) return;
  final last = _pendingSnackBars.removeLast();
  _pendingSnackBars.clear();
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(last);
}

/// 宿主 context 已卸载时丢弃排队消息，避免跨页面残留。
void clearPendingSheetMessages() => _pendingSnackBars.clear();

/// 当前弹层是否被更高路由（进度 AlertDialog 等）覆盖。
/// 覆盖期间消息条即便渲染在 bottom sheet 内也看不见，必须排队等待退场。
bool _coveredByHigherRoute(BuildContext context) {
  final route = ModalRoute.of(context);
  return route != null && !route.isCurrent;
}

/// 仅当「确有进度层」且「当前路由被覆盖」时才排队，避免普通 dialog 场景
/// 把消息永久留在队列里。
bool _shouldQueueForProgress(BuildContext context) =>
    _progressLayers > 0 && _coveredByHigherRoute(context);

void _dispatch(
  BuildContext context,
  SheetMessageScope scope,
  String message, {
  required Duration duration,
  required bool isError,
  String? actionLabel,
  VoidCallback? onAction,
  VoidCallback? onTimeout,
  String? expiredHint,
}) {
  if (_coveredByHigherRoute(context)) {
    if (_progressLayers > 0) {
      // 统一走进度层队列，收起后由主 Scaffold 显示（比弹层内 banner 更显眼）。
      // 原生 SnackBar 没有「自然超时」回调，[onTimeout] 在此分支不生效——
      // 进度层期间排队的撤销条本来也不应补「窗口已结束」（用户什么都看不到）。
      _pendingSnackBars.add(SnackBar(
        content: Text(message),
        duration: duration,
        action: actionLabel != null && onAction != null
            ? SnackBarAction(label: actionLabel, onPressed: onAction)
            : null,
      ));
      return;
    }
    scope.enqueue(
      message,
      duration: duration,
      isError: isError,
      actionLabel: actionLabel,
      onAction: onAction,
      onTimeout: onTimeout,
      expiredHint: expiredHint,
    );
    return;
  }
  scope.show(
    message,
    duration: duration,
    isError: isError,
    actionLabel: actionLabel,
    onAction: onAction,
    onTimeout: onTimeout,
    expiredHint: expiredHint,
  );
}

/// P2-2′（v3.2.9 审计）：**可能在弹层销毁之后才触发**的提示器。
///
/// 撤销条被移交到根 `ScaffoldMessenger` 之后（弹层已关闭），用户仍可能点它：
/// 此时 `showUndoSnackBar` 捕获的弹层 `context` 已 deactivate，
/// `showSheetMessage` 里的 `getInheritedWidgetOfExactType` 直接抛
/// `Looking up a deactivated widget's ancestor is unsafe`（debug），release 下
/// 断言被跳过、宿主查找返回 null → **静默丢弃**：用户点了「撤销」什么都没发生，
/// 任务已删也不告知「撤销已失效」，与 v2.9.6「撤销缓冲失效不能静默」的承诺矛盾。
///
/// 本类在**调用时**（context 仍存活）就把根 messenger 抓在手里，展示时按
/// 「context 是否仍挂载」分流：存活 → 弹层内消息条（原行为）；已销毁 → 根
/// SnackBar（失败回执照样可见、可读）。
class SheetMessageTarget {
  SheetMessageTarget(BuildContext context)
      : _context = context,
        _rootMessenger = ScaffoldMessenger.maybeOf(context);

  final BuildContext _context;

  /// 调用时刻的根 messenger；`dispose` 后不能再查 InheritedWidget，必须提前抓。
  final ScaffoldMessengerState? _rootMessenger;

  /// 弹层 context 是否仍然存活（仅测试与调试可见）。
  bool get hasLiveContext => _context.mounted;

  void show(
    String message, {
    Duration duration = const Duration(seconds: 3),
    bool? isError,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    if (_context.mounted) {
      showSheetMessage(
        _context,
        message,
        duration: duration,
        isError: isError,
        actionLabel: actionLabel,
        onAction: onAction,
      );
      return;
    }
    final messenger = _rootMessenger;
    if (messenger == null || !messenger.mounted) return;
    final hasAction = actionLabel != null && onAction != null;
    messenger.showSnackBar(SnackBar(
      content: Text(message),
      duration: duration,
      action: hasAction
          ? SnackBarAction(label: actionLabel, onPressed: onAction)
          : null,
    ));
  }
}

/// 弹层内直接显示一段文字（不需要构造 SnackBar 时的简写）。
///
/// P3-4（v3.1.9 审计）：补 [actionLabel] / [onAction] / [onTimeout]——撤销失效
/// 的「再试一次」在弹层分支此前被丢弃（`showUndoSnackBar` 的 `failureAction`
/// 无载体），失败提示只能挂一句「请重试」而没有可点的按钮。
void showSheetMessage(
  BuildContext context,
  String message, {
  Duration duration = const Duration(seconds: 3),
  // U-3（v3.1.7 审计）：null = 按文案自动判定；显式传值优先。
  bool? isError,
  String? actionLabel,
  VoidCallback? onAction,
  VoidCallback? onTimeout,
  // P3-2（v3.2.8 审计）：弹层若在本条展示期间关闭，移交根 Scaffold 后超时
  // 仍要能补这句回执（此时弹层 context 已销毁，[onTimeout] 里的回调是死路）。
  String? expiredHint,
}) {
  final scope = context.getInheritedWidgetOfExactType<SheetMessageScope>();
  final hasAction = actionLabel != null && onAction != null;
  final snack = SnackBar(
    content: Text(message),
    duration: duration,
    action: hasAction
        ? SnackBarAction(label: actionLabel, onPressed: onAction)
        : null,
  );
  if (scope == null) {
    if (_shouldQueueForProgress(context)) {
      _pendingSnackBars.add(snack);
    } else {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(snack);
    }
    return;
  }
  _dispatch(context, scope, message,
      duration: duration,
      isError: isError ?? sheetMessageLooksLikeError(message),
      actionLabel: actionLabel,
      onAction: onAction,
      onTimeout: onTimeout,
      expiredHint: expiredHint);
}

/// P2-2（v3.1.6 审计）：**替代** `ScaffoldMessenger.of(context).showSnackBar(...)`
/// 的兼容入口。参数仍是原生 [SnackBar]，因此调用点只需换函数名；
/// 命中 [SheetMessageHost] 时把内容渲染成弹层内的可见消息条，
/// 否则原样交给根 ScaffoldMessenger（普通页面行为不变）。
void showSheetSnackBar(BuildContext context, SnackBar snackBar,
    {bool? isError}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final scope = context.getInheritedWidgetOfExactType<SheetMessageScope>();
  if (scope == null) {
    if (_shouldQueueForProgress(context)) {
      _pendingSnackBars.add(snackBar);
    } else {
      messenger?.showSnackBar(snackBar);
    }
    return;
  }
  final content = snackBar.content;
  String? text;
  if (content is Text) {
    text = content.data ?? content.textSpan?.toPlainText();
  }
  if (text == null || text.isEmpty) {
    // 复杂内容不猜语义，退回原生 SnackBar（至少不丢消息）。
    messenger?.showSnackBar(snackBar);
    return;
  }
  final action = snackBar.action;
  _dispatch(
    context,
    scope,
    text,
    duration: snackBar.duration,
    // U-3（v3.1.7 审计）：按文案判定失败 / 校验类提示，显式 isError 优先；
    // 保留 backgroundColor 作为兼容信号（历史调用点确有设色的场合）。
    isError: isError ??
        (sheetMessageLooksLikeError(text) ||
            snackBar.backgroundColor != null),
    actionLabel: action?.label,
    onAction: action?.onPressed,
  );
}
