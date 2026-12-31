import 'dart:io';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:todolist/models/task.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/state/task_provider.dart';
import 'package:todolist/state/app_lock_provider.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';
import 'package:todolist/theme/tokens.dart';
import 'package:todolist/theme/app_theme.dart';
// U3-5 的 kUndoWindow 已随 P3-5 收进 undo_snack_bar，本文件不再直接用，删 import。
import 'package:todolist/widgets/new_task_sheet.dart';
import 'package:todolist/widgets/task_template_sheet.dart';
import 'package:todolist/widgets/occurrence_sheet.dart';
import 'package:todolist/widgets/task_toggle_undo.dart';
import 'package:todolist/widgets/past_due_guard.dart';
// P3-5（v2.9.5 审计）：本次跳过的撤销提示改走唯一实现（此前漏加 import，
// analyze 报 undefined_method：showUndoSnackBar / undoContent）。
import 'package:todolist/widgets/undo_snack_bar.dart';
import 'package:just_audio/just_audio.dart';
import 'package:todolist/models/attachment.dart';
import 'package:todolist/services/attachment_service.dart';
import 'package:todolist/services/data_io.dart';
import 'package:todolist/services/habit_migration.dart';
import 'package:todolist/services/schedule_advisor.dart';
import 'package:todolist/services/task_parser.dart';

/// 识别备注中的 http(s) 链接并渲染为可点击文本（其余部分保持普通文本）。
///
/// 安全审计 L-12，两处收口：
///
/// 1. **正则收紧**：只认 `http://` / `https://`，域名段限定为常规域名字符，
///    并把中英文句末标点（`.,;:!?)]}"'。，；：！？）】》"` 等）从尾部剥离，
///    避免「参见 https://a.com。」把句号一起吞进 URL；
/// 2. **默认不外跳**：本 App 定位为「除检查更新外不联网」，点击链接会离开本地
///    并由浏览器发起网络请求。默认行为改为**只复制链接并提示**；用户在设置里
///    显式打开「允许打开备注中的链接」后才真正唤起外部浏览器。
class _NoteText extends StatefulWidget {
  final String text;
  final Color color;

  /// 是否允许点击后唤起外部浏览器（跟随设置项 [TaskProvider.allowExternalLinks]）。
  final bool allowExternal;
  const _NoteText({
    required this.text,
    required this.color,
    required this.allowExternal,
  });

  @override
  State<_NoteText> createState() => _NoteTextState();
}

class _NoteTextState extends State<_NoteText> {
  /// L18（v3.0.8 审计）：recognizer 按 URL 缓存复用 + dispose 统一释放。
  /// 旧实现是 StatelessWidget：每次 build 新建 TapGestureRecognizer 且**从不
  /// dispose**——详情页每次重建（打卡 / 编辑 / 进度通知刷新）都泄漏一个
  /// recognizer。State 的 context 跨 rebuild 稳定，闭包捕获安全；URL 集合
  /// 不变时复用同一实例，rebuild 零新增。
  final Map<String, TapGestureRecognizer> _recognizers = {};

  TapGestureRecognizer _recognizerFor(String url) {
    final existing = _recognizers[url];
    if (existing != null) return existing;
    final r = TapGestureRecognizer()
      ..onTap = () => _onTapLink(context, url);
    _recognizers[url] = r;
    return r;
  }

  @override
  void dispose() {
    for (final r in _recognizers.values) {
      r.dispose();
    }
    _recognizers.clear();
    super.dispose();
  }

  /// 收紧后的 URL 正则：
  /// - `https?://` 开头，不接受其它 scheme（file / javascript / data 等一律不入链）；
  /// - 主体为「非空白且非成对括号/引号」的字符，长度上限 2048，防病态长串卡住布局；
  /// - 末尾不允许落在标点上（由 [_trimTrailingPunct] 二次剥离，正则先行排除）。
  static final RegExp _urlRe = RegExp(
    r'https?://[^\s<>"\x27\\^`{|}]{1,2048}'
    r'(?<![.,;:!?)\]\}。，、；：！？）】》」』”’])',
  );

  /// 剥离 URL 尾部的句末标点（正则的否定环视只挡一次，连续标点需循环剥离）。
  static String _trimTrailingPunct(String s) {
    const tail = '.,;:!?)].,;:!?)]。，、；：！？）】》」』”’"\'';
    var end = s.length;
    while (end > 0 && tail.contains(s[end - 1])) {
      end--;
    }
    return s.substring(0, end);
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    final color = widget.color;
    final matches = _urlRe.allMatches(text).toList();
    if (matches.isEmpty) {
      return Text(text, style: TextStyle(fontSize: 14, color: color));
    }
    final spans = <InlineSpan>[];
    int cursor = 0;
    final linkColor = Theme.of(context).colorScheme.primary;
    for (final m in matches) {
      if (m.start > cursor) {
        spans.add(TextSpan(
          text: text.substring(cursor, m.start),
          style: TextStyle(fontSize: 14, color: color),
        ));
      }
      final url = _trimTrailingPunct(text.substring(m.start, m.end));
      spans.add(TextSpan(
        text: url,
        style: TextStyle(fontSize: 14, color: linkColor, decoration: TextDecoration.underline),
        // L18（v3.0.8 审计）：走缓存 recognizer（见 [_recognizers]）。
        recognizer: _recognizerFor(url),
      ));
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(
        text: text.substring(cursor),
        style: TextStyle(fontSize: 14, color: color),
      ));
    }
    return RichText(text: TextSpan(children: spans));
  }

  /// 点击链接：未授权外跳时只复制 + 提示，授权后走外部浏览器。
  Future<void> _onTapLink(BuildContext context, String url) async {
    final uri = Uri.tryParse(url);
    // 二次校验 scheme：正则已锚定 http(s)，这里再兜一层，杜绝构造出其它 scheme。
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      _tip(context, '链接无法识别');
      return;
    }
    if (!widget.allowExternal) {
      await Clipboard.setData(ClipboardData(text: url));
      if (context.mounted) {
        _tip(context, '已复制链接（可在设置中允许打开外链）');
      }
      return;
    }
    try {
      // U-1：外链属于当前操作的延伸，返回时豁免一次 resumed 上锁。
      // N-P3-8（v3.2.1 审计）：改走 launchWithExemption——旧实现先 mark 再
      // `canLaunchUrl`，链接没打开（无浏览器 / 抛异常）时标记仍残留 90 秒，
      // 这期间用户真正切出 App 再回来可免验证。
      final started = await AppLockProvider.launchWithExemption(() async {
        if (!await canLaunchUrl(uri)) return false;
        // N2-P3-6（v3.2.2 审计）：launchUrl 在「有注册 Activity 但拉起失败」时
        // 返回 false 而不抛异常，旧实现固定 true 会让豁免标记残留整整 90 秒。
        return await launchUrl(uri, mode: LaunchMode.externalApplication);
      });
      if (!started && context.mounted) _tip(context, '没有可打开链接的应用');
    } catch (_) {
      if (context.mounted) _tip(context, '打开链接失败');
    }
  }

  static void _tip(BuildContext context, String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }
}

/// 任务详情页：展示标题 / 备注 / 标签 / 截止重复 / 累计专注 / 子任务勾选，
/// 并提供编辑、开始专注、删除操作。数据通过 [TaskProvider.byId] 实时读取，
/// 子任务勾选与完成态即时反映到列表。
class TaskDetailScreen extends StatelessWidget {
  final String taskId;
  const TaskDetailScreen({super.key, required this.taskId});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TaskProvider>();
    final task = provider.byId(taskId);
    final ext = appColors(context);
    final onBg = Theme.of(context).colorScheme.onBackground;
    final primary = Theme.of(context).colorScheme.primary;

    if (task == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('任务详情')),
        body: const Center(child: Text('任务不存在或已删除')),
      );
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final priorityColor = task.done
        ? ext.meta
        : (isDark ? task.priority.darkColor() : task.priority.lightColor());
    // U1-1（v2.9.1 审计）：今天是否真的是该任务的循环日（忽略「已跳过」）。
    // 非循环日点「本次跳过」会向 skipDates 塞一个当天无意义的日期——当时看不出问题，
    // 但日后规则改成覆盖该日时会被永久静默跳过，且用户被「已跳过今天这一次」的
    // 成功文案误导（假成功）。这里据此禁用按钮并改文案。
    //
    // P3-2″（v3.3.0 审计）：**已完成**的今天同样不能再「跳过 / 仅此一次改期」。
    // P3-4′ 上一轮只改了 occurrence_sheet 的菜单与 `_skip` 兜底，详情页这两个
    // 入口原样保留：点击 → skipOccurrence 走 _clearDoneFor 清掉当天 doneDates /
    // status / completedAt，10 秒撤销错过即永久丢失当天完成记录，与预览弹层
    // 「已完成行隐藏这两个入口」的口径矛盾。这里与弹层同一判据（isDoneOn）。
    final now = DateTime.now();
    final isRepeatingToday =
        task.isRepeating && task.occursOnIgnoringSkip(now);
    // P3-4‴（v3.3.1 审计）：`doneToday` 去掉 `isRepeatingToday` 前置——重复任务
    // 在非循环日也能经顶部勾选框标成完成（toggleDone），旧判据让「仅此一次改期」
    // 漏拦：选中目标日后 skipOccurrence 经 `_clearDoneFor` 清掉今天的完成记录，
    // 并往 skipDates 写入一个非循环日的无意义日期（日后规则覆盖该日会被静默跳过）。
    final doneToday = task.isDoneOn(now);
    // P3-3‴（v3.3.1 审计）：今天是否已被跳过。`occursOnIgnoringSkip` 故意忽略
    // skipDates，旧实现漏判该态：「本次跳过」仍可点，点击后 skipOccurrence 幂等
    // 早退却照弹「已跳过今天这一次」+ 撤销条——撤销反而把早先的跳过解掉；
    // 「仅此一次改期」也照常进入日期选择（为已跳过的实例新建副本）。
    //
    // U-3（v3.3.2 审计）：非循环日的 skip 键是历史版本（v3.3.1 及更早）在
    // 「非循环日已完成」任务上点「仅此一次改期」留下的无效数据：当天本就不是
    // 该任务的循环日，跳过无意义；旧判据不看 isRepeatingToday → 详情页显示
    // 「今天已跳过」并拦截改期，但推导暂停扫描只认循环日、同屏没有任何撤销入口
    // （死路）。现在非循环日直接忽略该键，按钮回到「今天不是循环日」、不拦改期。
    final skippedToday =
        isRepeatingToday && task.skipDates.contains(Task.ymdKey(now));
    final canSkipToday = isRepeatingToday && !doneToday && !skippedToday;
    // P3-2（v3.0.1 审计）：暂停展示一次性取齐——推导态每次调用都全量扫
    // 3 年窗口，build 内只算一次、下方「恢复循环」按钮复用局部值。
    final pause = task.pauseDisplay;
    // U-2（v3.3.2 审计）：「恢复」按钮文案与「仅此一次改期」拦截提示共用同源，
    // 提示里指向的名称必须与屏幕上按钮一致（旧提示说「撤销跳过」，屏幕上只有
    // 「已跳过至 M/d，点按恢复」）。
    final pauseActionLabel = pause == null
        ? null
        : '${pause.derived ? '已跳过至' : '已暂停至'} '
            '${pause.end.month}/${pause.end.day}';
    // T1-1：预估 vs 实际的偏差文案（与今日排程建议共用同一 pure 函数，口径不漂移）。
    // P2-3（v2.9.3 审计）：重复任务的 [Task.focusedMinutes] 是历史累计专注，
    // 与「单次预估」不可比（恒显「可能低估」），故重复任务不展示偏差提示。
    //
    // P3-5（v2.9.4 审计）：抑制范围收窄为「**仍在发生**的重复」
    // （isRepeating && !repeatEnded）——`repeatEnded`（重复已结束、实际只发生过
    // 一次）的累计专注恰好就是那唯一一次的投入，是可比的，此前被一并抑制。
    //
    // U3-2（v2.9.4 审计）：`completed: task.done`——未完成时不判「可能高估」。
    // 投入还在累积，「预估 30、已专注 5」只说明做到哪，不说明估得准不准；
    // 完成时 focusedMinutes 才是这次执行的终值。
    //
    // P3-2（v2.9.5 审计）：抑制时不再返回裸 null——排程侧（`ScheduleItem`）早在
    // v2.9.4 就补了 [biasSuppressedNote]（「重复任务不比较单次预估」），详情页却
    // 漏改：被抑制的用户在今日页看得到一行弱化说明，进详情页反而只看到空白，
    // 会以为偏差功能坏了。两处共用同一文案口径。
    final bool biasSuppressed = task.isRepeating && !task.repeatEnded;
    final String? estimateBias = biasSuppressed
        ? null
        : estimateBiasLabel(
            estimatedMinutes: task.estimateMinutes,
            actualMinutes: task.focusedMinutes,
            completed: task.done,
          );
    // P3-3（v2.9.6 审计）：文案改引 schedule_advisor 的单一真源常量——
    // 此前是复制字面量，改一处必漂移。
    final String? biasSuppressedNote =
        biasSuppressed ? kBiasSuppressedNote : null;

    return Scaffold(
      appBar: AppBar(
        title: const Text('任务详情'),
        actions: [
          IconButton(
            icon: const Icon(Symbols.edit),
            tooltip: '编辑',
            onPressed: () => TaskSheet.show(context, task: task),
          ),
          IconButton(
            icon: const Icon(Symbols.playlist_add),
            tooltip: '另存为模板',
            onPressed: () => TaskTemplateSheet.saveTaskAsTemplate(context, task),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppColors.pagePadX),
        children: [
          // 标题卡：优先级色条 + 勾选框 + 标题
          _Card(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 4,
                  height: 46,
                  margin: const EdgeInsets.only(right: 12, top: 2),
                  decoration: BoxDecoration(
                    color: priorityColor,
                    borderRadius: BorderRadius.circular(AppColors.ringBarRadius),
                  ),
                ),
                GestureDetector(
                  // T3-2（v2.9.2 功能增强）：勾选完成带 10 秒撤销。
                  onTap: () => toggleDoneWithUndo(context, provider, task),
                  child: Container(
                    width: 24,
                    height: 24,
                    margin: const EdgeInsets.only(right: 12, top: 2),
                    decoration: BoxDecoration(
                      color: task.done ? primary : Colors.transparent,
                      shape: BoxShape.circle,
                      border: Border.all(color: ext.meta),
                    ),
                    child: task.done
                        ? const Icon(Symbols.check, size: 16, color: Colors.white)
                        : null,
                  ),
                ),
                Expanded(
                  child: Text(
                    task.title.isNotEmpty ? task.title : '(无标题)',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: task.done ? ext.meta : onBg,
                      decoration: task.done
                          ? TextDecoration.lineThrough
                          : null,
                    ),
                  ),
                ),
              ],
            ),
          ),

          // 备注
          if (task.note.isNotEmpty) ...[
            const SizedBox(height: AppColors.contentGap),
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _Label('备注'),
                  const SizedBox(height: 6),
                  // L-12：外链默认不外跳，跟随设置项「允许打开备注中的链接」。
                  _NoteText(
                    text: task.note,
                    color: onBg,
                    allowExternal: provider.allowExternalLinks,
                  ),
                ],
              ),
            ),
          ],

          // 标签
          if (task.tags.isNotEmpty) ...[
            const SizedBox(height: AppColors.contentGap),
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _Label('标签'),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: task.tags
                        .where((t) => t.isNotEmpty)
                        .map((tag) => Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: ext.chip,
                                borderRadius:
                                    BorderRadius.circular(AppColors.chipRadius),
                              ),
                              child: Text('#$tag',
                                  style:
                                      TextStyle(fontSize: 12, color: ext.meta)),
                            ))
                        .toList(),
                  ),
                ],
              ),
            ),
          ],

          // 截止 / 重复 / 累计专注
          const SizedBox(height: AppColors.contentGap),
          _Card(
            child: Column(
              children: [
                _RowItem(
                    icon: Symbols.event, label: '截止', value: _dueLabel(task.dueDate)),
                if (task.startDate != null)
                  _RowItem(
                      icon: Symbols.event_available,
                      label: '开始',
                      value: _dueLabel(task.startDate)),
                if (task.isRepeating)
                  _RowItem(
                      icon: Symbols.repeat,
                      label: '重复',
                      value: task.repeatFull),
                // T1-1：预计时长（未设则不占位）。
                if (task.hasEstimate)
                  _RowItem(
                      icon: Symbols.hourglass_bottom,
                      label: '预计时长',
                      value: TaskParser.formatDuration(task.estimateMinutes!)),
                _RowItem(
                    icon: Symbols.timer,
                    label: '累计专注',
                    value: _focusLabel(task.focusSecTotal)),
                // T1-1：预估 vs 实际的偏差提示（无预估或无专注记录时为 null）。
                // P3-2（v2.9.5 审计）：被抑制（进行中的重复任务）时补一行弱化说明，
                // 与今日排程侧 `biasSuppressedNote` 同文案——「有解释的沉默」。
                if (estimateBias != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Row(
                      children: [
                        Icon(Symbols.insights, size: 14, color: ext.meta),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            estimateBias,
                            style: TextStyle(fontSize: 11, color: ext.meta),
                          ),
                        ),
                      ],
                    ),
                  )
                else if (biasSuppressedNote != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Row(
                      children: [
                        Icon(Symbols.info, size: 14, color: ext.meta),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            biasSuppressedNote,
                            style: TextStyle(fontSize: 11, color: ext.meta),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),

          // 重复管理（仅重复任务）：本次跳过 / 结束重复 / 仅此一次改期
          //
          // U1-1（v2.9.1 审计）：已「结束重复」的任务（[Task.repeatEnded] 为 true，
          // [Task.isRepeating] 仍为 true）不再展示整块操作区——它已没有任何未来循环日，
          // 跳过 / 改期 / 预览三者都是空操作，摆在那里只会让用户点出「假成功」。
          if (task.isRepeating && !task.repeatEnded) ...[
            const SizedBox(height: AppColors.contentGap),
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _Label('重复管理'),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        // U1-1（v2.9.1 审计）：非循环日（如「每周一」的任务在周三打开）
                        // 时禁用并改文案——旧实现点了照样弹「已跳过今天这一次」，实际只往
                        // skipDates 塞了一个当天无意义的日期，属假成功；而日后把规则改到
                        // 覆盖该日时，会被这条陈旧记录永久静默跳过。
                        onPressed: canSkipToday
                            ? () async {
                                // P2-2（v2.8.8 审计）：本次跳过此前点击即关页、无确认亦无撤销，
                                // 误触后当天该次循环彻底消失（列表不出现、提醒不响）且当天
                                // 无法恢复，只能等 occurrence 滚动过期被清掉——对纯本地无云端的
                                // 待办应用是一条明确的交互死路。这里补 SnackBar 撤销入口
                                // （unskipOccurrence 与 skipOccurrence 严格互逆、同样重排提醒）。
                                // 先取快照：pop 之后本页 context 已失效。
                                // 新P3-12（v2.9.7 审计）：操作发生时固化
                                // date-only 操作日——原实现 skip 与撤销都不传
                                // day（各自落到「执行/点击那一刻的今天」），
                                // 10 秒窗口跨过 00:00 时撤销会去解跳**新的一天**、
                                // 原日保持「已跳过」。与打卡侧 `_dateOnlyNow`
                                // 同款口径。
                                final n0 = DateTime.now();
                                final opDay =
                                    DateTime(n0.year, n0.month, n0.day);
                                // P2-2（v3.0.7 审计）：消费落盘结果——失败弹提示
                                // （内存跳过已生效、全量写自愈），横幅照常给。
                                // P3-3（v3.0.7 审计）：false 双义拆开。
                                // L21（v3.0.8 审计）：改 **await 后按结果提示再 pop**——
                                // 旧实现 fire-and-forget 后立即 Navigator.pop，失败提示
                                // 所用的 context 已随弹层销毁：P2-2 为该入口承诺的失败
                                // 反馈结构性不可达（撤销横幅却照常出现，用户以为成功了）。
                                final ok = await provider.skipOccurrence(
                                    task.id,
                                    day: opDay);
                                if (!context.mounted) return;
                                if (!ok) {
                                  if (provider.byId(task.id) == null) {
                                    showTaskMissingHint(context);
                                  } else {
                                    showTaskPersistFailedHint(context,
                                        provider: provider);
                                  }
                                }
                                Navigator.pop(context);
                                // U2-4（v2.9.4 审计）：不再 `hideCurrentSnackBar()`
                                // ——`ScaffoldMessenger` 自带队列（后一条排在前一条
                                // 播完之后），主动 hide 等于亲手丢掉上一条撤销机会，
                                // 而用户毫不知情。
                                // P3-5（v2.9.5 审计）：改走唯一实现
                                // （`widgets/undo_snack_bar.dart`），补上
                                // 「窗口超时已结束」提示，与首页 / 看板 / 习惯侧一致。
                                showUndoSnackBar(
                                  context,
                                  // U1（v2.9.0）：保留常驻撤销路径提示——窗口错过
                                  // 也不至于无路可走。U3-2（v2.9.1）：该入口是
                                  // **点按**（chip 的 onTap），非长按。
                                  content: undoContent('已跳过今天这一次'
                                      '（也可点按任务行的重复标签，在「未来循环日预览」中撤销跳过）'),
                                  // 仍用 `unskipOccurrence`（与 `skipOccurrence`
                                  // 严格互逆、同样重排提醒），**不**改成整体快照回滚
                                  // ——后者会连带抹掉这 10 秒内用户对同一任务的其它
                                  // 改动（如重新设了提醒时刻），属过度撤销。
                                  onUndo: () async {
                                    // 新P3-8（v2.9.7 审计）：返回**真实结果**——
                                    // 源任务在 10 秒窗口内被他处删除时
                                    // unskipOccurrence 静默 no-op，不能谎报成功。
                                    // 仍用 `unskipOccurrence`（与 `skipOccurrence`
                                    // 严格互逆、同样重排提醒），**不**改成整体快照
                                    // 回滚——后者会连带抹掉这 10 秒内用户对同一任务
                                    // 的其它改动（如重新设了提醒时刻），属过度撤销。
                                    if (provider.byId(task.id) == null) {
                                      return false;
                                    }
                                    // P2-2（v3.0.7 审计）：unskipOccurrence
                                    // 透传落盘结果（consumeUndoWrite 拆双义）。
                                    return consumeUndoWrite(
                                      context,
                                      provider,
                                      task.id,
                                      provider.unskipOccurrence(task.id,
                                          day: opDay),
                                    );
                                  },
                                );
                              }
                            : null,
                        icon: const Icon(Symbols.skip_next, size: 18),
                        // P3-2″（v3.3.0 审计）：已完成时明确说明不可点的原因
                        // （与「今天不是循环日」同款——按钮本身给出理由）。
                        // P3-3‴（v3.3.1 审计）：今天已跳过时同样禁用并改文案
                        // 「今天已跳过」（同屏已有「已跳过至 M/d，点按恢复」入口）。
                        label: Text(canSkipToday
                            ? '本次跳过'
                            : doneToday
                                ? '今天已完成'
                                : skippedToday
                                    ? '今天已跳过'
                                    : '今天不是循环日'),
                      ),
                      // T2-5（v2.9.2 功能增强）：暂停重复直到所选日期——把
                      // [今天, 所选日] 内的全部循环日一次性写入 skipDates，
                      // 到期由 repeatsOn 自然恢复；同时落 pausedUntil 显式窗口
                      // 字段（P1-4，v2.9.9 审计：任何一天都可见、可恢复）。
                      OutlinedButton.icon(
                        onPressed: () async {
                          final picked = await showDatePicker(
                            context: context,
                            // N2-P3-4（v3.2.2 审计）：日历日加法，DST 日不会偏 1 小时。
                            initialDate: addCalendarDays(DateTime.now(), 1),
                            firstDate: DateTime.now(),
                            // U3-2（v3.0.0 审计）：上限从 1 年放宽到 3 年——
                            // 「暂停直到…」是长休学场景的合法入口，固定 1 年
                            // 且无说明会让用户以为只支持一年。上限与
                            // Task.pausedUntilDate 旧数据回退推导的扫描窗一致。
                            lastDate: addCalendarDays(DateTime.now(), 366 * 3),
                          );
                          if (picked == null || !context.mounted) return;
                          // 快照取**操作时刻**的当前对象：暂停期间若他处又改过
                          // 任务，撤销按暂停前状态整体回滚（与看板 _cycle 同构）。
                          final snapshot = provider.byId(task.id);
                          // P3-1（v3.3.7 审计）：`pauseRepeatsUntil` 会清掉被取消窗口
                          // 对应的「窗口内显式撤销记录」（prefs）。点撤销时仅回滚 Task
                          // 快照会让这些记录永久丢失（撤销后规则往返复活已撤销日），
                          // 故在操作前同步留底，撤销时随快照一并写回。
                          final unskipsBefore =
                              provider.pauseExplicitUnskipsSnapshotFor(task.id);
                          // P3-3（v3.9.9 审计）：提示用**实际生效**的暂停终点——
                          // 所选日晚于重复结束日时 Provider 会夹到 repeatUntil，
                          // 旧文案按用户选择的日期报，夸大暂停范围。
                          // P2-2（v3.0.7 审计）：pauseRepeatsUntil 返回
                          // `(until, saved, alreadySkipped, unchanged, cancelledUntil)`——
                          // saved=false 时先弹写入失败提示（内存暂停已生效、全量写自愈），
                          // 横幅与撤销照常给。
                          final r = await provider.pauseRepeatsUntil(
                              task.id, picked);
                          // P3-4（v3.3.6 审计）：「今天已完成 + 已暂停到未来」重选今天时，
                          // provider 实际清掉了 +1..oldWindowEnd 的未来暂停窗口并返回
                          // `cancelledUntil = 原终点`。旧实现落入下方 `eff == null` 分支，
                          // 只弹「今天已完成，无需暂停」且无撤销，使用户误以为零变更
                          // （PROBE-G1）。这里如实告知「已取消暂停」并给 10 秒撤销回退。
                          final cancelledEnd = r.cancelledUntil;
                          if (cancelledEnd != null) {
                            if (!context.mounted) return;
                            if (!r.saved) {
                              showTaskPersistFailedHint(context,
                                  provider: provider);
                            }
                            showUndoSnackBar(
                              context,
                              content: undoContent(
                                  '已取消暂停（原至 ${cancelledEnd.month}月${cancelledEnd.day}日）'),
                              onUndo: snapshot == null
                                  ? null
                                  : taskUndoAction(context, provider, [snapshot],
                                      restoreExplicitUnskips: {
                                        task.id: unskipsBefore,
                                      }),
                            );
                            return;
                          }
                          final eff = r.until;
                          // U-1（v3.3.4 审计）：已暂停任务把终点重设回同一日期时，
                          // provider 走纯 no-op 早退（`unchanged: true` 且 `until` 为当前
                          // 生效终点）。旧实现只看 `eff == null` 把它落入「所选范围内没有
                          // 需要暂停的循环日」，与窗口内实际多个循环日且仍处暂停态矛盾。
                          // 此处如实提示当前暂停终点未改变，不弹「已暂停」撤销横幅（本次
                          // 零变更，撤销无意义）；今天已完成 + 重选同终点变体同此口径。
                          if (r.unchanged && eff != null) {
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                    '已暂停至 ${eff.month}月${eff.day}日（未改变）'),
                                duration: const Duration(seconds: 3),
                              ),
                            );
                            return;
                          }
                          if (eff == null) {
                            if (!context.mounted) return;
                            if (!r.saved) {
                              showTaskPersistFailedHint(context,
                                  provider: provider);
                            } else {
                              // U-2（v3.3.2 审计）：窗口内无任何实际被跳过的循环日
                              // （典型：今天已完成 + 终点选今天）时 provider 不写
                              // pausedUntil 并返回 until=null；旧实现静默 return，
                              // 用户点了日期毫无反馈。这里如实提示，不再弹
                              // 「已暂停至 M/d」横幅。
                              final n0 = DateTime.now();
                              final today0 =
                                  DateTime(n0.year, n0.month, n0.day);
                              final picked0 =
                                  DateTime(picked.year, picked.month, picked.day);
                              final done0 =
                                  provider.byId(task.id)?.isDoneOn(today0) ??
                                      false;
                              // U-2（v3.3.3 审计）：窗口内的循环日本来就已被手动跳过、
                              // 本次零新增跳过时，provider 返回 `alreadySkipped: true`
                              // 且不写显式 pausedUntil——提示「已处于跳过状态」，与
                              // 「窗口内没有循环日」区分，不再把已有跳过包装成新暂停。
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(r.alreadySkipped
                                      ? '所选范围已处于跳过状态'
                                      : (done0 &&
                                              picked0.isAtSameMomentAs(today0)
                                          ? '今天已完成，无需暂停'
                                          : '所选范围内没有需要暂停的循环日')),
                                  duration: const Duration(seconds: 3),
                                ),
                              );
                            }
                            return;
                          }
                          if (!context.mounted) return;
                          if (!r.saved) {
                            showTaskPersistFailedHint(context,
                                provider: provider);
                          }
                          showUndoSnackBar(
                            context,
                            content: undoContent('已暂停「${task.title}」'
                                '至 ${eff.month}月${eff.day}日'),
                            // P2-2②（v3.0.7 审计）：撤销从「存在语义」的
                            // restoreTaskSnapshot 迁到 taskUndoAction 三分支
                            // （落盘失败不再误报「撤销已失效」，一行换一行）。
                            onUndo: snapshot == null
                                ? null
                                : taskUndoAction(context, provider, [snapshot],
                                    restoreExplicitUnskips: {
                                      task.id: unskipsBefore,
                                    }),
                          );
                        },
                        icon: const Icon(Symbols.pause_circle, size: 18),
                        label: const Text('暂停直到…'),
                      ),
                      // T2-5：暂停中给出显式恢复入口（提前恢复不必等到期）。
                      // P3-2（v3.0.1 审计）：回退推导态（无显式窗口字段，终点 =
                      // 最后一个被跳过的循环日，语义实为「跳过」）文案区分——
                      // 「已跳过至 M/d，点按恢复」，不再与实际效果「撤销跳过」
                      // 语义互斥（旧文案「已暂停至」暗示存在暂停窗口）。
                      if (task.pausedToday)
                        OutlinedButton.icon(
                          onPressed: () async {
                            final snapshot = provider.byId(task.id);
                            // P3-1（v3.3.7 审计）：同暂停侧，恢复循环清了显式撤销记录，
                            // 撤销时一并还原，避免「恢复循环→撤销→规则往返」丢空洞。
                            final unskipsBefore =
                                provider.pauseExplicitUnskipsSnapshotFor(task.id);
                            // P2-2（v3.0.7 审计）：resumeRepeats 透传落盘结果。
                            final ok = await provider.resumeRepeats(task.id);
                            if (!ok && context.mounted) {
                              if (provider.byId(task.id) == null) {
                                showTaskMissingHint(context);
                              } else {
                                showTaskPersistFailedHint(context,
                                    provider: provider);
                              }
                              return;
                            }
                            if (!context.mounted) return;
                            showUndoSnackBar(
                              context,
                              content:
                                  undoContent('已恢复「${task.title}」的循环'),
                              // P2-2②（v3.0.7 审计）：同暂停侧迁 taskUndoAction
                              // 三分支（restoreTaskSnapshot → 落盘语义）。
                              onUndo: snapshot == null
                                  ? null
                                  : taskUndoAction(
                                      context, provider, [snapshot],
                                      restoreExplicitUnskips: {
                                        task.id: unskipsBefore,
                                      }),
                            );
                          },
                          icon: const Icon(Symbols.play_circle, size: 18),
                          label: Text(pauseActionLabel == null
                              ? '恢复循环'
                              : '$pauseActionLabel，点按恢复'),
                        ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          // F-3（v2.8.5 审计）：旧文案承诺「今天起不再出现」，实际任务
                          // 却因 dueDate 被清空落进首页「今天」分区（说谎式 UI）。
                          // 改为双动作：结果与用户意图直接对齐——
                          // 「结束并标记完成」= 停止循环 + 计入今日完成，落「已完成」区；
                          // 「结束并保留待办」= 停止循环 + 保留在今天待办中，由用户处置。
                          final action = await showDialog<String>(
                            context: context,
                            builder: (c) => AlertDialog(
                              title: const Text('结束重复'),
                              content: const Text(
                                  '将停止该任务在此之后的循环，历史不受影响。'),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(c, 'cancel'),
                                  child: const Text('取消'),
                                ),
                                TextButton(
                                  onPressed: () => Navigator.pop(c, 'keep'),
                                  child: const Text('结束并保留待办'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(c, 'done'),
                                  child: const Text('结束并标记完成'),
                                ),
                              ],
                            ),
                          );
                          if (action == 'keep') {
                            // P2-2（v3.0.7 审计）：endRepeat 透传落盘结果——
                            // 失败弹提示（内存已结束、全量写自愈）后再 pop，
                            // 不再 fire-and-forget（DB 异常时零反馈）。
                            final ok = await provider.endRepeat(task.id);
                            if (!ok && context.mounted) {
                              if (provider.byId(task.id) == null) {
                                showTaskMissingHint(context);
                              } else {
                                showTaskPersistFailedHint(context,
                                    provider: provider);
                              }
                            }
                            if (context.mounted) Navigator.pop(context);
                          } else if (action == 'done') {
                            final ok =
                                await provider.endRepeat(task.id, markDone: true);
                            if (!ok && context.mounted) {
                              if (provider.byId(task.id) == null) {
                                showTaskMissingHint(context);
                              } else {
                                showTaskPersistFailedHint(context,
                                    provider: provider);
                              }
                            }
                            if (context.mounted) Navigator.pop(context);
                          }
                        },
                        icon: const Icon(Symbols.event_busy, size: 18),
                        label: const Text('结束重复'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () async {
                          // P3-2″（v3.3.0 审计）：仅此一次改期内部同样调
                          // skipOccurrence（会清掉原日完成记录）。今天已完成时
                          // 不放行，先提示用户取消完成——与「本次跳过」禁用同口径，
                          // 但此处按钮保持可点以便给出明确原因（禁用无说明更难懂）。
                          if (doneToday) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('今天已完成，请先取消完成再改期'),
                                duration: Duration(seconds: 3),
                              ),
                            );
                            return;
                          }
                          // P3-3‴（v3.3.1 审计）：今天已跳过时同样拦截——否则会为
                          // 一个已跳过的实例新建一次性副本，且 10 秒撤销调
                          // `unskipOccurrence` 会把早先（非本次操作造成的）跳过一并解掉。
                          if (skippedToday) {
                            // U-2（v3.3.2 审计）：提示指向同屏「恢复」按钮的
                            // 实际文案（与上方按钮共用 pauseActionLabel），
                            // 不再让用户去找不存在的「撤销跳过」。
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(pauseActionLabel == null
                                    ? '今天已跳过，请先恢复循环再改期'
                                    : '今天已跳过，请先点按「$pauseActionLabel」恢复再改期'),
                                duration: const Duration(seconds: 3),
                              ),
                            );
                            return;
                          }
                          // U2-2（v2.9.1 审计）：下面 pop 与提示都发生在 await 之后，
                          // 而本页 pop 后 BuildContext 即失效——先（await 之前）把
                          // Navigator / ScaffoldMessenger 取下来，避免跨异步间隙使用
                          // BuildContext（也避免 analyzer 的 use_build_context 提示）。
                          final navigator = Navigator.of(context);
                          final messenger = ScaffoldMessenger.of(context);
                          final picked = await showDatePicker(
                            context: context,
                            // N2-P3-4（v3.2.2 审计）：同上，统一日历日边界。
                            initialDate: addCalendarDays(DateTime.now(), 1),
                            firstDate: DateTime.now(),
                            lastDate: addCalendarDays(DateTime.now(), 365),
                          );
                          if (picked != null) {
                            final dayLabel = '${picked.month}月${picked.day}日';
                            // P3-3（v2.9.1 审计）：目标日 == 今天时 provider 为**无操作**
                            // （旧实现会 skip 今天 + 新建一条 dueDate=今天的副本，同日出现
                            // 两条任务且副本提醒已过、静默不响）。这里提前拦下并如实反馈。
                            if (Task.isSameDay(picked, DateTime.now())) {
                              if (context.mounted) navigator.pop();
                              // U3-2（v2.9.5 审计）：去掉 `..hideCurrentSnackBar()`。
                              messenger.showSnackBar(const SnackBar(
                                content: Text('目标日就是今天，本次改期无变化'),
                                duration: Duration(seconds: 4),
                              ));
                              return;
                            }
                            // F-2（v2.8.5 审计）：目标日副本提醒时刻已过 → 提前预演提示
                            // 「提醒不会触发」，与新建/编辑弹层、批量顺延的
                            // [PastDueGuard] 口径一致（此前该入口是少数没接上的入口）。
                            // 改期到今天且原 repeatMinute 时刻已过时，副本不会响。
                            final src = provider.byId(task.id);
                            final hhmm = src?.repeatMinute;
                            final h = hhmm != null
                                ? hhmm ~/ 60
                                : (src?.dueDate?.hour ?? 9);
                            final m = hhmm != null
                                ? hhmm % 60
                                : (src?.dueDate?.minute ?? 0);
                            final when = DateTime(
                                picked.year, picked.month, picked.day, h, m);
                            if (when.isBefore(DateTime.now())) {
                              final ok = await PastDueGuard.confirm(
                                context,
                                count: 1,
                                detail:
                                    '目标日（${picked.month}/${picked.day} '
                                    '${h.toString().padLeft(2, '0')}:'
                                    '${m.toString().padLeft(2, '0')}）的提醒时刻'
                                    '已早于当前时刻，改期后提醒将不会触发。\n\n仍要改期吗？',
                              );
                              if (!ok) return;
                            }
                            // 新P3-12（v2.9.7 审计）：原日固化在**操作时刻**并显式
                            // 传给 provider——撤销时同一值回传，跨午夜不落错日期
                            // （原实现 origDay 取 provider 内部默认的执行时刻、
                            // 撤销侧 unskipOccurrence 不传 day 再取一次「撤销时刻
                            // 的今天」，两处都漂移）。
                            final n0 = DateTime.now();
                            final origDay =
                                DateTime(n0.year, n0.month, n0.day);
                            // P2-2（v3.0.7 审计）：rescheduleOnceOccurrence 随
                            // addTask 异步化。P3-2（v3.0.8 审计）：返回值改具名
                            // 记录，copyFailed（副本落盘失败已回滚）单独成义——
                            // 旧实现把这种 null 显示成「$dayLabel 本身是循环日」，
                            // 失败被伪装成预期行为（原日已跳过、目标日无任务）。
                            final r = await provider.rescheduleOnceOccurrence(
                              task.id,
                              picked,
                              origDay: origDay,
                            );
                            final copy = r.copy;
                            if (context.mounted) navigator.pop();
                            // U3-2（v2.9.5 审计）：去掉 `..hideCurrentSnackBar()`
                            // （同上文口径：不清场，靠队列）。
                            //
                            // P3-15（v2.9.6 审计）：补 10 秒撤销——日历拖拽改期
                            // （U2-3）与「移到下一天」都有撤销，同一「仅此一次改期」
                            // 动作在此入口却零保护，力度倒挂。撤销与 occurrence
                            // 弹层「移到下一天」同构：删副本（discardTask，含附件
                            // 清理与撤销缓冲作废）+ 取消原日跳过（unskipOccurrence）。
                            if (context.mounted) {
                              final content = r.missing
                                  ? '任务已不存在，改期未生效'
                                  : r.noop
                                      ? '无需改期（目标日就是原日）'
                                      : r.copyFailed
                                          ? rescheduleCopyFailedMessage(
                                              rollbackFailed: r.rollbackFailed,
                                              unskipSaved: r.unskipSaved)
                                          : r.coveredByLoop
                                              ? '已跳过今天这一次：$dayLabel 本身是循环日，由原循环覆盖，未新建副本'
                                              : '已改期至 $dayLabel（已新建一次性副本）';
                              // P2-2（v3.2.0 审计）：附件复制失败时如实告知副本不含附件。
                              final shownContent = r.attachmentsDropped
                                  ? '$content（附件未能随副本复制，副本不含附件）'
                                  : content;
                              showUndoSnackBar(
                                context,
                                content: undoContent(shownContent),
                                onUndo: () async {
                                  // 新P3-8（v2.9.7 审计）：源任务在窗口内被删时
                                  // 副本清理与「取消跳过」都无从谈起，如实返回失败
                                  // （复合撤销此前恒返回 true，UI 仍报成功）。
                                  // 新P3-12：撤销作用于**操作时刻固化**的原日。
                                  // P2-2（v3.0.7 审计）：discardTask /
                                  // unskipOccurrence 均已透传落盘结果——按
                                  // occurrence 弹层同款口径拆 false 双义
                                  // （实体已不在 = 幂等或未持久化；实体仍在 =
                                  // 移除未生效）。
                                  if (provider.byId(task.id) == null) {
                                    return false;
                                  }
                                  var persisted = true;
                                  if (copy != null) {
                                    final ok =
                                        await provider.discardTask(copy.id);
                                    if (!ok &&
                                        provider.byId(copy.id) != null) {
                                      return false; // 副本仍在列表：真失效
                                    }
                                    if (!ok) persisted = false;
                                  }
                                  final unskipOk = await provider
                                      .unskipOccurrence(task.id,
                                          day: origDay,
                                          restoreDone: r.doneUndo);
                                  if (!unskipOk &&
                                      provider.byId(task.id) == null) {
                                    return false; // 源任务已消失：真失效
                                  }
                                  if (!unskipOk) persisted = false;
                                  if (!persisted && context.mounted) {
                                    showTaskPersistFailedHint(context,
                                        provider: provider);
                                  }
                                  return true;
                                },
                              );
                            }
                          }
                        },
                        icon: const Icon(Symbols.edit_calendar, size: 18),
                        label: const Text('仅此一次改期'),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          OccurrenceSheet.show(context, task, provider);
                        },
                        icon: const Icon(Symbols.calendar_month, size: 18),
                        label: const Text('未来30天预览'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],

          // 子任务
          if (task.subtasks.isNotEmpty) ...[
            const SizedBox(height: AppColors.contentGap),
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const _Label('子任务'),
                      const Spacer(),
                      Text('${task.subtaskDone}/${task.subtaskTotal}',
                          style: TextStyle(fontSize: 13, color: ext.meta)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: task.subtaskTotal == 0
                        ? 0
                        : task.subtaskDone / task.subtaskTotal,
                    minHeight: 4,
                    backgroundColor: ext.track,
                    valueColor: AlwaysStoppedAnimation<Color>(ext.accent),
                    borderRadius: BorderRadius.circular(2),
                  ),
                  const SizedBox(height: 4),
                  for (final s in task.subtasks)
                    _SubTile(
                      sub: s,
                      // P2-2（v3.0.7 审计）：toggleSubTask 透传落盘结果——
                      // 失败弹提示（内存勾选已生效、全量写自愈）。
                      onChanged: (_) => consumeTaskWriteResult(
                        context,
                        provider,
                        task.id,
                        provider.toggleSubTask(task.id, s.id),
                      ),
                    ),
                ],
              ),
            ),
          ],

          // 附件（P0-1）：图片 / 录音 / 文件，全程本地不联网，不触发任何网络请求。
          // 与编辑页一致：图片缩略图点击全屏预览、录音内联播放、其它文件经系统分享打开。
          if (task.attachments.isNotEmpty) ...[
            const SizedBox(height: AppColors.contentGap),
            _Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const _Label('附件'),
                      const Spacer(),
                      Text('${task.attachments.length}',
                          style: TextStyle(fontSize: 13, color: ext.meta)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  for (final ref in task.attachments)
                    _AttachmentTile(taskId: task.id, ref: ref),
                ],
              ),
            ),
          ],

          const SizedBox(height: 24),

          // A5（v3.1.1 功能增强）：置顶 / 取消置顶——此前模型与批量编辑都支持
          // pinned，但任务建好后没有任何单条切换入口（togglePinned 全库零调用）。
          // 消费落盘结果：失败如实提示（内存已翻转，重启回退）。
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () async {
                final ok = await provider.togglePinned(task.id);
                if (!ok && context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('置顶未保存，请重试')),
                  );
                }
              },
              icon: const Icon(Symbols.push_pin),
              label: Text(task.pinned ? '取消置顶' : '置顶'),
            ),
          ),
          const SizedBox(height: 12),

          // 开始专注
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () {
                context.read<FocusProvider>().requestTask(task.id, task.title);
                Navigator.pop(context);
              },
              icon: const Icon(Symbols.timer),
              label: const Text('开始专注'),
            ),
          ),
          const SizedBox(height: 12),

          // 转为习惯（S5）：把当前任务一键转为日常习惯，并询问是否删除原任务（走回收站可撤销）。
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => _convertToHabit(context, task),
              icon: const Icon(Symbols.repeat),
              label: const Text('转为习惯'),
            ),
          ),
          const SizedBox(height: 12),

          // 删除（带二次确认，避免误删）
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () async {
                final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('删除任务'),
                        // U3-1（v2.9.1 审计）：原文案「此操作可在任务列表滑动删除后撤销」
                        // 表述绕且指错路径——详情页删除走的是 provider.deleteTask（入回收站），
                        // 本页 pop 后**不会**展示撤销 SnackBar（那条入口在首页滑删流程里）。
                        // 改为如实说明去向与恢复路径。
                        content: const Text('确认删除该任务？将移入回收站，'
                            '可在「设置 → 回收站」中恢复。'),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: const Text('取消'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, true),
                            child: const Text('删除'),
                          ),
                        ],
                      ),
                    ) ??
                    false;
                if (!confirmed) return;
                // P2-2（v3.0.7 审计）：消费删除结果——旧实现 fire-and-forget
                // 后直接 pop：DB 异常时（provider 已回滚内存）任务其实还在列表，
                // 用户却以为删掉了，重启「复活」且零反馈。失败停留本页并如实
                // 提示（重试可达：删除按钮就在手边），成功才 pop。
                final deleted = await provider.deleteTask(task.id);
                if (deleted == null && context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('删除未生效，请重试')),
                  );
                  return;
                }
                if (context.mounted) Navigator.pop(context);
              },
              icon: const Icon(Symbols.delete),
              label: const Text('删除'),
            ),
          ),
        ],
      ),
    );
  }
}

/// 把任务一键转为习惯（S5 / T1-3）。
///
/// 旧实现（v2.6.2 起）只做了一件事：用任务标题建一条「每天、无提醒、无周目标」的习惯。
/// 星期、提醒时刻、每周循环次数全部丢失，用户还得去习惯页重设一遍——等价于「手工重录
/// 加一次点击」。T1-3 起改为按 [HabitDraft.fromTask] 的映射规则迁移：
///
/// - **打卡日**：`每周一/三/五` → 相同星期；`仅工作日` → 周一~周五；其余 → 每天；
/// - **提醒时刻**：优先取重复提醒时刻，其次取截止时间的时分（「每天 09:00 交周报」的
///   实际响铃点），两者皆无则不提醒（不擅自替用户安排打扰时间）；
/// - **周目标**：按每周循环次数折算（每天 7 / 工作日 5 / 每周X天 X / 每隔N天 ⌈7/N⌉）；
/// - 无法用「星期 + 周目标」表达的规则（`每隔 N 天`、`每月`）会在预览里**如实告知**
///   折算结果，避免「转完发现提醒节奏变了」的黑箱感。
Future<void> _convertToHabit(BuildContext context, Task task) async {
  final habit = context.read<HabitProvider>();
  final draft = HabitDraft.fromTask(task);
  final brandColor = Theme.of(context).colorScheme.primary.value;

  // 转换预览：先让用户看清「会建成什么样的习惯」，再决定原任务去留。
  final confirm = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('转为习惯'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _ConvertRow('名称', draft.title),
          _ConvertRow('打卡日', draft.weekdaysLabel),
          _ConvertRow('提醒', draft.reminderLabel),
          _ConvertRow('周目标', draft.weeklyGoalLabel),
          // U2-1（v2.9.3 审计）：如实告知「不迁移」的字段——否则用户看不出
          // 标签 / 子任务 / 备注 / 附件 / 预计时长去了哪里，若随后选择「删除任务」，
          // 它们会随任务一起进回收站。
          const SizedBox(height: 10),
          const Text('标签、子任务、备注、附件与预计时长不会迁移到习惯。',
              style: TextStyle(fontSize: 12)),
          if (draft.droppedNotes.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final n in draft.droppedNotes)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                // U3-3（v2.9.3 审计）：折算说明回到纯黑白（默认正文色），
                // 以「·」列表前缀承担弱提示，不再引入彩色。
                child: Text('· $n', style: const TextStyle(fontSize: 12)),
              ),
          ],
          const SizedBox(height: 10),
          const Text('原任务可选择保留（任务与习惯互不影响）或删除（移入回收站，可在设置中恢复）。',
              style: TextStyle(fontSize: 12)),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('转为习惯'),
        ),
      ],
    ),
  );
  if (confirm != true) return;

  // U2-1（v3.0.6 审计）：消费落盘结果——null = 创建未生效（provider 已回滚
  // 内存）。旧实现忽略 addHabitFromDraft 的结果：转换落盘失败时照弹
  // 「已转为习惯」并询问是否删除原任务，把用户往数据丢失上引。
  final created = await habit.addHabitFromDraft(
    draft,
    emoji: '✅',
    colorValue: brandColor,
  );
  if (!context.mounted) return;
  if (created == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('写入失败：数据未保存，请重试')),
    );
    return;
  }

  final remove = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('已转为习惯'),
      content: Text('已按「${draft.weekdaysLabel} · ${draft.reminderLabel}」创建习惯。'
          '是否同时删除原任务？（删除后可在回收站恢复）'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('保留任务'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('删除任务'),
        ),
      ],
    ),
  );
  if (remove == true) {
    // P2-2（v3.0.7 审计）：消费删除结果——习惯已建成而任务删除失败（provider
    // 已回滚内存）时如实提示，不静默（用户重启后会发现任务还在）。
    final deleted =
        await context.read<TaskProvider>().deleteTask(task.id);
    if (deleted == null && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('任务删除未生效，请重试')),
      );
      return;
    }
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已转为习惯（可在「习惯」页继续调整）')),
    );
    Navigator.pop(context);
  }
}

/// 转换预览弹层里的一行「字段 → 值」。
class _ConvertRow extends StatelessWidget {
  final String label;
  final String value;
  const _ConvertRow(this.label, this.value);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 56,
            child: Text(label,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(value, style: const TextStyle(fontSize: 13))),
        ],
      ),
    );
  }
}

/// 详情页统一卡片容器。
class _Card extends StatelessWidget {
  final Widget child;
  const _Card({required this.child});
  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          borderRadius: BorderRadius.circular(AppColors.cardRadius),
        ),
        child: child,
      );
}

/// 分区小标题。
class _Label extends StatelessWidget {
  final String text;
  const _Label(this.text);
  @override
  Widget build(BuildContext context) => Text(
        text,
        style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: appColors(context).meta),
      );
}

/// 一行（图标 + 标签 + 值）。
class _RowItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  const _RowItem(
      {required this.icon, required this.label, required this.value});
  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Icon(icon, size: 18, color: ext.meta),
          const SizedBox(width: 10),
          Text(label, style: TextStyle(fontSize: 13, color: ext.meta)),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              value,
              style: TextStyle(fontSize: 14, color: Theme.of(context).colorScheme.onBackground),
              textAlign: TextAlign.end,
            ),
          ),
        ],
      ),
    );
  }
}

/// 子任务勾选项。
class _SubTile extends StatelessWidget {
  final SubTask sub;
  final ValueChanged<bool?> onChanged;
  const _SubTile({required this.sub, required this.onChanged});
  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    return InkWell(
      onTap: () => onChanged(!sub.done),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Icon(
              sub.done ? Symbols.check_circle : Symbols.circle,
              size: 20,
              color: sub.done ? ext.accent : ext.meta,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                sub.title,
                style: TextStyle(
                  fontSize: 14,
                  color: sub.done
                      ? ext.meta
                      : Theme.of(context).colorScheme.onBackground,
                  decoration: sub.done ? TextDecoration.lineThrough : null,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _dueLabel(DateTime? due) {
  if (due == null) return '无截止';
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  // P3-1（v2.9.6 审计）：日差判定统一经 [dueCompareKey]（比较键单一真源），
  // 与排程 / 首页 / 看板同口径。
  final key = dueCompareKey(due);
  final d = DateTime(key.year, key.month, key.day);
  final diff = calendarDaysBetween(today, d);
  // L22（v3.0.8 审计）：纯日期形态省略时刻（同 task_row 口径）。
  final time = dueIsPureDateForm(due)
      ? ''
      : ' ${due.hour.toString().padLeft(2, '0')}:${due.minute.toString().padLeft(2, '0')}';
  if (diff == 0) return '今天$time';
  if (diff == 1) return '明天$time';
  if (diff == -1) return '昨天$time';
  if (diff < 0) return '已逾期$time';
  return '${due.month}月${due.day}日$time';
}

String _focusLabel(int sec) {
  final m = (sec / 60).round();
  if (m < 60) return '$m分钟';
  final h = m ~/ 60;
  final mm = m % 60;
  return mm == 0 ? '${h}小时' : '${h}小时$mm分';
}

/// 详情页附件条目（P0-1）：图片缩略图点击全屏预览（可缩放）、录音内联播放 / 停止、
/// 其它文件经系统分享打开。音频播放用 just_audio 的 [AudioPlayer]，其生命周期随本组件释放
/// （dispose 时 dispose，避免后台持续占用音频通道）。所有文件均位于 App 私有目录，不联网。
class _AttachmentTile extends StatefulWidget {
  final String taskId;
  final AttachmentRef ref;
  const _AttachmentTile({required this.taskId, required this.ref});

  @override
  State<_AttachmentTile> createState() => _AttachmentTileState();
}

class _AttachmentTileState extends State<_AttachmentTile> {
  final AudioPlayer _player = AudioPlayer();
  bool _playing = false;
  bool _loading = false;
  // 播放状态流订阅：仅在播放期间持有，dispose 时取消，避免悬挂监听。
  StreamSubscription<PlayerState>? _sub;
  // 附件实体文件在 App 私有目录（attachments/<taskId>/<fileName>），不存绝对路径。
  late final Future<File> _fileFuture;

  @override
  void initState() {
    super.initState();
    _fileFuture = AttachmentService.fileFor(widget.taskId, widget.ref);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _player.dispose();
    super.dispose();
  }

  Future<void> _onTap() async {
    final ref = widget.ref;
    File file;
    try {
      file = await _fileFuture;
    } catch (e) {
      // M1（v3.0.8 审计）：v3.0.8 之前导入的附件可能带未净化的扩展名
      // （fileFor 抛 ArgumentError），原来此处无兜底，点按毫无反应。
      // 现在给用户明确反馈，并在提示中带原因。
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('附件无法打开：$e')));
      }
      return;
    }
    if (!await file.exists()) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('附件文件不存在')));
      }
      return;
    }
    if (ref.type == AttachmentType.image) {
      // 图片全屏预览：Dialog + InteractiveViewer 支持双指缩放（本地文件，不联网）。
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (_) => Dialog(
            backgroundColor: Colors.transparent,
            insetPadding: const EdgeInsets.all(12),
            child: InteractiveViewer(child: Image.file(file, fit: BoxFit.contain)),
          ),
        );
      }
    } else if (ref.type == AttachmentType.audio) {
      // 录音：首次点击播放，播放中点击停止；播放结束自动复位按钮态。
      if (_playing) {
        _sub?.cancel();
        _sub = null;
        await _player.stop();
        if (mounted) setState(() => _playing = false);
        return;
      }
      if (mounted) setState(() => _loading = true);
      try {
        // 取消上一次可能残留的订阅，避免「停止后再播」场景下的重复监听 / 泄漏。
        _sub?.cancel();
        _sub = null;
        await _player.setFilePath(file.path);
        await _player.play();
        if (mounted) setState(() => _playing = true);
        _sub = _player.playerStateStream.listen((s) {
          if (s.processingState == ProcessingState.completed) {
            if (mounted) setState(() => _playing = false);
          }
        });
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text('播放失败：$e')));
        }
      } finally {
        if (mounted) setState(() => _loading = false);
      }
    } else {
      // 其它文件：经系统分享面板选择对应 App 打开（不联网）。
      await DataIo.shareFile(
          file, mimeType: ref.mimeType ?? 'application/octet-stream');
    }
  }

  IconData _icon() {
    switch (widget.ref.type) {
      case AttachmentType.image:
        return Symbols.image;
      case AttachmentType.audio:
        return _playing ? Symbols.stop : Symbols.graphic_eq;
      case AttachmentType.file:
        return Symbols.description;
    }
  }

  /// 录音时长 mm:ss（仅音频有意义）。
  String _durationLabel(int ms) {
    final s = (ms / 1000).round();
    final m = s ~/ 60;
    final ss = s % 60;
    return '$m:${ss.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final ref = widget.ref;
    final ext = appColors(context);
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: _loading ? null : _onTap,
      borderRadius: BorderRadius.circular(AppColors.chipRadius),
      child: Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: ext.chip,
          borderRadius: BorderRadius.circular(AppColors.chipRadius),
        ),
        child: Row(
          children: [
            if (ref.type == AttachmentType.image)
              // 图片缩略图预览（本地文件，不联网）。
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: FutureBuilder<File>(
                  future: _fileFuture,
                  builder: (ctx, snap) {
                    if (snap.hasData && snap.data!.existsSync()) {
                      return Image.file(
                        snap.data!,
                        width: 40,
                        height: 40,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) =>
                            Icon(Symbols.image, size: 24, color: ext.meta),
                      );
                    }
                    return Icon(Symbols.image, size: 24, color: ext.meta);
                  },
                ),
              )
            else
              Icon(_icon(), size: 22, color: ext.meta),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(ref.fileName,
                      style: TextStyle(fontSize: 14, color: scheme.onSurface),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 2),
                  Text(
                    <String>[
                      ref.type.label,
                      ref.sizeLabel,
                      if (ref.type == AttachmentType.audio && ref.durationMs != null)
                        _durationLabel(ref.durationMs!),
                    ].join(' · '),
                    style: TextStyle(fontSize: 12, color: ext.meta),
                  ),
                ],
              ),
            ),
            if (ref.type == AttachmentType.audio && _loading)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
      ),
    );
  }
}
