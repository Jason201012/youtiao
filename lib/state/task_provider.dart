import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate'; // P3-3（v3.1.3 审计）：快照序列化 / 加密移出主 isolate
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:todolist/services/app_log.dart';
import 'package:todolist/services/app_version.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/services/attachment_service.dart';
import 'package:todolist/services/data_health_service.dart';
import 'package:todolist/services/data_io.dart';
import 'package:todolist/services/csv_safe.dart';
import 'package:todolist/services/backup_crypto.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/secure_window.dart';
import 'package:todolist/services/prefs_backup.dart';
import 'package:todolist/services/task_templates.dart'; // M2（v3.0.8 审计）：自动快照纳入用户模板
import 'package:todolist/models/task.dart';
import 'package:todolist/models/task_event.dart';
import 'package:todolist/services/notification_service.dart';
import 'package:todolist/services/background_service.dart';
import 'package:todolist/services/widget_refresh.dart';
import 'package:todolist/state/focus_provider.dart';
import 'package:todolist/state/habit_provider.dart';

/// 首页列表筛选（看板统计卡点击后跳转首页并套用）。
enum TaskFilter { all, todo, done, overdue, todayEvents, todayDone }

/// P3-1（v3.1.3 审计）：今日三件切换的具名结果——`false` 不再一义多指。
/// 详见 [TaskProvider.toggleTodayMitDetailed]。
enum MitToggleOutcome { ok, full, invalid, persistFailed }

/// P1-1（v3.1.7 审计）：开启「加密本地自动备份」并清理历史明文的结果。
///
/// 旧返回值是单个 `bool`（开启成功即 true），UI 因此无条件回报「已补写今日
/// 加密快照」；实际上补写可能被自动备份关闭 / 安全模式 / 并发 / 写盘异常
/// 静默跳过。现在把「删除是否真的发生」和「新快照是否真的写出并校验通过」
/// 分开回传，UI 只能按事实出文案。
typedef AutoBackupEncryptOutcome = ({
  /// 开关本身是否成功（缺口令时为 false）。
  bool ok,
  /// 是否执行了「先写后删」并确认新快照可用（不代表一定有文件被删）。
  bool purged,
  /// 实际删除的历史明文份数。
  int removed,
  /// 今日加密快照是否写出且读回校验通过。
  bool snapshotWritten,
  /// 未清理 / 失败时的如实说明，供设置页展示。
  String? note,
});

/// P3-2（v3.3.2 审计）：`rescheduleOnceOccurrence` 成功路径清掉的原日完成态快照。
///
/// 旧实现在成功路径直接作废跳过撤销凭据（P3-1″）：此后 10 秒撤销只做
/// `discardTask(copy)` + `unskipOccurrence(origDay)`，只能拿到「未完成、未跳过」，
/// 当天的 `doneDates` / `completedAt` / `status` 永久丢失。现在由调用方把本快照
/// 回传给 [TaskProvider.unskipOccurrence] 的 `restoreDone`（仅 UI 撤销闭包持有，
/// 不落盘、不给通用跳过撤销用，避免「旧完成复活」）。
typedef RescheduleCompletionSnapshot = ({
  TaskStatus status,
  DateTime? completedAt,
  List<String> doneDates,
});

/// P3-3（v3.3.6 审计）：暂停窗口存量残留一次性迁移的计划条目——冻结的迁移前
/// `skipDates` 基线（baseline）与首次计算出的待删残留键集（drop）。
typedef WindowResidualPlanEntry = ({List<String> baseline, List<String> drop});

/// 内存状态 + shared_preferences 持久化（任务列表与开关设置落盘，重启不丢）
class TaskProvider extends ChangeNotifier {
  static const String _kTasks = 'tasks';
  static const String _kNotify = 'notifications_enabled';
  static const String _kSound = 'sound_enabled';
  static const String _kGuard = 'background_guard';
  static const String _kTrashRetention = 'trash_retention_days';
  /// 是否已执行过「首启示例预置」决策。一旦置位（预置过 mock 或用户选过「从零开始」），
  /// 即便日后任务库被清空，[load] 也不再重新塞回 7 条 mock，避免「从零开始」后重启复活示例。
  static const String _kSeeded = 'samples_seeded_v1';
  /// P3-1（v3.3.5 审计）：显式暂停窗口外「存量缩窗残留 skip」一次性迁移标记。
  /// 本机迁移状态，不进备份白名单（[_backedUpPrefKeys] 白名单本就不含本键）。
  /// 首次升级到本版的 `load()` 执行一次残留截断并落库成功后置 true；此后
  /// `load()` 与 `pauseRepeatsUntil` 均不再按「窗口后紧邻连续被跳过循环日」
  /// 指纹删键——该指纹无法区分存量残留与用户后来手动添加的紧邻跳过日。
  static const String _kPauseWindowResidualHealed =
      'pause_window_residual_healed_v335';
  /// P3-3（v3.3.6 审计）：一次性迁移首次执行时冻结的「待删键 + 迁移前基线」。
  /// 落库失败重试时按此表核对，不再按最新 DB 重算指纹，避免误删用户在失败会话内
  /// 新加的紧邻手动跳过。结构：`{taskId: {baseline: [...], drop: [...]}}`。
  static const String _kPauseWindowResidualPending =
      'pause_window_residual_pending_v335';
  /// P3-2（v3.3.6 审计）：v3.3.5 缩短存量窗口产生的「带空洞断裂残留」一次性迁移标记。
  /// 独立于 [_kPauseWindowResidualHealed]——v3.3.6 首启已经写过旧标记的设备，升级后
  /// 仍需跑一次针对「窗口后第 1 个循环日缺失、随后紧跟 ≥2 个连续跳过循环日」的收口。
  static const String _kPauseWindowHoleTailHealed =
      'pause_window_hole_tail_healed_v336';
  /// [_kPauseWindowHoleTailHealed] 的冻结基线 / 待删键重试表（同 P3-3 机制）。
  static const String _kPauseWindowHoleTailPending =
      'pause_window_hole_tail_pending_v336';
  /// P2-1（v3.3.7 审计）：v3.3.7 曾用本键持久化「恢复待收口残留记录」并在首次调整
  /// 暂停窗口时自动删键。复审证明该指纹与合法手动跳过完全同形（连 v3.3.7 自己产出的
  /// 无 `appVersion` 备份也会被误删），故自本轮起废弃自动删除，改为「只提示不自动删」；
  /// 保留常量仅用于在 `load()` / `restoreFromJson()` 主动清除设备上遗留的旧键，
  /// 防止从 v3.3.7 升级的用户带着未消费的记录继续被误删。
  static const String _kRestoreWindowResidualPending =
      'pause_window_restore_residual_v336';
  /// U-4（v3.3.6 审计）：未过期显式暂停窗口内用户**显式撤销跳过**的日期键集合。
  /// 结构：`{taskId: ['yyyy-MM-dd', ...]}`。用于规则往返（如 daily → 每周一 → daily）
  /// 重铺窗口时继续尊重用户的撤销空洞，不因中间规则不含该日而重新塞回 skipDates。
  static const String _kPauseExplicitUnskips =
      'pause_explicit_unskip_days_v336';
  /// [_kPauseWindowResidualHealed] 的实例内存镜像，由 `load()` / `restoreFromJson()`
  /// 从持久化 prefs 同步维护。
  /// `pauseRepeatsUntil` 必须保持「同步改内存 + notify、异步落盘」契约（调用方可能
  /// 不 await 就连读 `_tasks`），故函数体内不能在改内存前 `await` prefs，改读本字段。
  bool _windowResidualMigrated = false;

  /// [_kPauseExplicitUnskips] 的实例内存镜像。
  Map<String, Set<String>> _pauseExplicitUnskips = <String, Set<String>>{};
  bool _pauseExplicitUnskipsDirty = false;

  // ===== 稍后提醒时长（分钟）=====
  /// 点击通知「稍后提醒」后的顺延时长，默认 10 分钟。可选 10/30/60/120。
  static const List<int> snoozeOptions = [10, 30, 60, 120];
  static const String _kSnooze = 'snooze_minutes';
  int _snoozeMinutes = 10;
  int get snoozeMinutes => _snoozeMinutes;
  Future<void> setSnoozeMinutes(int v) async {
    if (v == _snoozeMinutes) return;
    _snoozeMinutes = v;
    notifyListeners();
    await _persistSettings();
  }

  // ===== 早晚简报推送（P0-1）=====
  /// 晚间「今日小结」默认 22:00；晨间「今日待办」默认 07:30；两者默认均开启。
  static const String _kBriefEveningOn = 'brief_evening_on';
  static const String _kBriefEveningH = 'brief_evening_h';
  static const String _kBriefEveningM = 'brief_evening_m';
  static const String _kBriefMorningOn = 'brief_morning_on';
  static const String _kBriefMorningH = 'brief_morning_h';
  static const String _kBriefMorningM = 'brief_morning_m';
  static const String _kHabitNudgeOn = 'habit_nudge_on';
  static const String _kHabitNudgeMin = 'habit_nudge_min';
  // F4：习惯漏卡「挽留」通知独立配置——开关 + 固定时刻（自 00:00 起的分钟数）。
  // 硬编码 23:00 迁移为「可配置入参」，并感知勿扰区间（见 notification_service）。
  bool _habitNudgeEnabled = true;
  int _habitNudgeMinute = 23 * 60;
  bool get habitNudgeEnabled => _habitNudgeEnabled;
  int get habitNudgeMinute => _habitNudgeMinute;
  Future<void> setHabitNudge({required bool enabled, int? minute}) async {
    _habitNudgeEnabled = enabled;
    if (minute != null) _habitNudgeMinute = minute.clamp(0, 24 * 60 - 1);
    notifyListeners();
    await _persistSettings();
  }
  bool _briefingEveningEnabled = true;
  int _briefingEveningHour = 22;
  int _briefingEveningMinute = 0;
  bool _briefingMorningEnabled = true;
  int _briefingMorningHour = 7;
  int _briefingMorningMinute = 30;
  bool get briefingEveningEnabled => _briefingEveningEnabled;
  int get briefingEveningHour => _briefingEveningHour;
  int get briefingEveningMinute => _briefingEveningMinute;
  bool get briefingMorningEnabled => _briefingMorningEnabled;
  int get briefingMorningHour => _briefingMorningHour;
  int get briefingMorningMinute => _briefingMorningMinute;
  Future<void> setBriefingEvening(
      {required bool enabled, int? hour, int? minute}) async {
    _briefingEveningEnabled = enabled;
    if (hour != null) _briefingEveningHour = hour.clamp(0, 23);
    if (minute != null) _briefingEveningMinute = minute.clamp(0, 59);
    notifyListeners();
    await _persistSettings();
  }

  Future<void> setBriefingMorning(
      {required bool enabled, int? hour, int? minute}) async {
    _briefingMorningEnabled = enabled;
    if (hour != null) _briefingMorningHour = hour.clamp(0, 23);
    if (minute != null) _briefingMorningMinute = minute.clamp(0, 59);
    notifyListeners();
    await _persistSettings();
  }

  // ===== 勿扰时段（本地时间，小时 0-23）=====
  /// 勿扰开始/结束小时；[dndEnabled]=false 时表示不启用勿扰。
  /// 提醒若落在勿扰区间，自动顺延到时段结束 + 5 分钟再弹。
  /// v2.8.5（F-3）起重复 / 习惯提醒同样逐落点感知勿扰（此前注释称
  /// 「重复/习惯提醒不动」已过时——现在任何落点撞进区间都会被顺延）。
  static const String _kDndEnabled = 'dnd_enabled';
  static const String _kDndStart = 'dnd_start';
  static const String _kDndEnd = 'dnd_end';
  bool _dndEnabled = false;
  bool get dndEnabled => _dndEnabled;
  int _dndStartHour = 22;
  int get dndStartHour => _dndStartHour;
  int _dndEndHour = 7;
  int get dndEndHour => _dndEndHour;
  Future<void> setDnd({
    required bool enabled,
    int? startHour,
    int? endHour,
  }) async {
    _dndEnabled = enabled;
    if (startHour != null) _dndStartHour = startHour.clamp(0, 23);
    if (endHour != null) _dndEndHour = endHour.clamp(0, 23);
    notifyListeners();
    await _persistSettings();
    // P2-5'：勿扰时段/开关变更后必须重排已调度通知。
    // 此前只有「通知开关 / 声音开关」会重排，导致「周一排的周三 23:30 提醒，
    // 周二才开勿扰 22:00-07:00」时旧闹钟照常深夜弹出；反向关闭也恢复不了顺延。
    // P3-3：落点内容缓存里冻结了按旧勿扰窗口顺延的结果，必须一并清掉，
    // 否则缓存命中会让「新勿扰窗口」在当日剩余时间里不被消费。
    NotificationService.instance.clearOccurrenceMemo();
    if (_notificationsEnabled) {
      _rescheduleAllActive();
      // P3-4（v3.1.8 审计）：勿扰变更须立即重排固定时刻提醒。旧实现只重排
      // _tasks，简报 ×2 / 习惯挽留 / 回收站预告在调度时消费一次 dndDefer，
      // 之后 DND 变化不会自动重排——下午开 22:00–23:00 勿扰，今晚已排好的
      // 22:00 简报照响。与「临时静音开始」(setRemindersMutedUntil) 同口径。
      onGuardTick?.call();
      onFixedTimeRemindersReschedule?.call();
    }
  }

  /// 判断给定小时（0-23）是否处于勿扰区间内。区间可跨午夜（start>end 表示
  /// 如 22→07 覆盖当晚到次晨）。勿扰未启用时恒为 false。
  bool isDndHour(int hour) {
    if (!_dndEnabled) return false;
    if (_dndStartHour == _dndEndHour) return false; // 起止相同视为全天不限制
    if (_dndStartHour < _dndEndHour) {
      return hour >= _dndStartHour && hour < _dndEndHour;
    }
    // 跨午夜：[22,24) ∪ [0,7)
    return hour >= _dndStartHour || hour < _dndEndHour;
  }

  // ===== 全局提醒临时静音（A2，v3.1.1 功能增强）=====
  /// 静音窗口终点（ISO 时间戳存 prefs；null = 未静音）。
  /// 调度侧的消费点在 [NotificationService.isReminderMuted]（六个调度入口
  /// 统一判定，落点在窗口内不排、错过不补发）；本类负责状态、持久化与
  /// 「静音开始撤已排提醒 / 静音结束全量重排」的编排。
  static const String _kRemindersMutedUntil = 'reminders_muted_until';
  DateTime? _remindersMutedUntil;

  /// 静音窗口终点；null = 未静音。**可能已过期**（尚未被守护轮次清理），
  /// UI 展示请用 [remindersMuted]。
  DateTime? get remindersMutedUntil => _remindersMutedUntil;

  /// 当前是否处于静音中（终点严格晚于现在）。过期的窗口不算静音。
  bool get remindersMuted {
    final u = _remindersMutedUntil;
    return u != null && u.isAfter(DateTime.now());
  }

  /// 设置/解除临时静音。
  ///
  /// - 开始静音：先**撤销已排**的任务一次性 / 重复 / 习惯 / 简报 / 挽留 / 回收站
  ///   提醒，再全量重排——重排时调度入口会把窗口内落点跳过，窗口外落点原样
  ///   重挂（「窗口外未来提醒仍在」）。专注进行中的常驻进度 / 完成通知与打卡 /
  ///   完成确认条不是「提醒」，不在撤销范围。
  /// - 解除静音（含到期自愈）：全量重排补挂未来的落点；窗口内错过的提醒不补发。
  /// - 过期时间戳一律归一为 null（不保留已失效的静音态）。
  Future<void> setRemindersMutedUntil(DateTime? until) async {
    final now = DateTime.now();
    if (until != null && !until.isAfter(now)) until = null;
    _remindersMutedUntil = until;
    NotificationService.remindersMutedUntil = until;
    notifyListeners();
    await _persistSettings();
    // U-3：无论通知总开关状态，横幅/设置行都消费静音态——到期 Timer 一并重挂。
    _armMuteExpiryTimer();
    if (!_notificationsEnabled) return;
    if (until != null) {
      await _cancelScheduledReminderNotifications();
      _rescheduleAllActive();
      onGuardTick?.call(); // 习惯打卡提醒重挂（窗口内落点被调度入口跳过）
      onFixedTimeRemindersReschedule?.call(); // 简报 ×2 / 挽留 / 回收站预告
    } else {
      // 解除：与「勿扰/声音变更」同口径全量重排。
      NotificationService.instance.clearOccurrenceMemo();
      rescheduleAllNotifications();
      onFixedTimeRemindersReschedule?.call();
    }
  }

  /// U-3（v3.1.2 审计）：静音到期一次性 Timer——`remindersMuted` 是按 now
  /// 现算的，到期若没有任何重建触发，首页横幅 / 设置行会一直显示「静音中」，
  /// 直到 15 分钟守护兜底。挂到期 Timer 到点自愈（清键 + 全量重排 + 通知 UI），
  /// 恢复不再依赖守护轮次。解除静音 / 重新设置时旧 Timer 先取消。
  Timer? _muteExpiryTimer;

  void _armMuteExpiryTimer() {
    _muteExpiryTimer?.cancel();
    _muteExpiryTimer = null;
    final u = _remindersMutedUntil;
    if (u == null) return;
    final delay = u.difference(DateTime.now());
    if (delay <= Duration.zero) {
      // 已过期（setRemindersMutedUntil 入口已归一，理论不可达）——立即自愈。
      _autoRestoreIfMuteExpired();
      return;
    }
    _muteExpiryTimer = Timer(delay, _autoRestoreIfMuteExpired);
  }

  @override
  void dispose() {
    // U-3：随 Provider 生命周期取消到期 Timer，避免泄漏（回调触碰已释放状态）。
    _muteExpiryTimer?.cancel();
    _muteExpiryTimer = null;
    super.dispose();
  }

  /// A2：撤销全部「提醒类」已排通知（静音开始时调用）。
  /// 逐类显式取消而非 cancelAll——后者会连专注进行中常驻通知与确认条一并清掉，
  /// 违背 A2「不取消非提醒类通知」的边界。
  ///
  /// P3-6（v3.1.2 审计）：习惯侧传 `keepConfirm: true`——9 号槽「已打卡 ✓ /
  /// 撤销」确认条是进行态回执而非提醒，静音开始不得连带清掉（否则用户刚通过
  /// 通知打卡留下的确认条与撤销入口会消失，与发布承诺矛盾）。
  ///
  /// U-4（v3.1.2 审计）：取消按 32 一批并发——旧实现逐条 await（每任务 2 次、
  /// 每习惯 1 次内部再 10 次平台往返，全串行），大库（500 条任务）≈ 上千次
  /// 通道往返串行等待，设置页明显卡顿。平台通道调用本身线程安全，单个取消
  /// 失败仍吞异常不阻断（与原语义一致）。
  Future<void> _cancelScheduledReminderNotifications() async {
    final n = NotificationService.instance;
    Future<void> inBatches(List<Future<void> Function()> jobs) async {
      const batch = 32;
      for (var i = 0; i < jobs.length; i += batch) {
        await Future.wait([
          for (final job in jobs.skip(i).take(batch)) job().catchError((_) {}),
        ]);
      }
    }

    await inBatches([
      for (final t in _tasks)
        () async {
          await n.cancel(t.id); // 一次性截止提醒 + snooze（同 id 段撤销）
          await n.cancelRepeatReminder(t.id);
        },
    ]);
    final habit = HabitProvider.instanceOrNull;
    if (habit != null) {
      await inBatches([
        // P3-6：keepConfirm——保留 9 号槽「已打卡 ✓ / 撤销」确认条。
        for (final h in habit.habits)
          () => n.cancelHabitReminder(h.id, keepConfirm: true),
      ]);
    }
    try {
      await n.cancelBriefing(true);
      await n.cancelBriefing(false);
      await n.cancelHabitNudge();
      await n.cancelTrashExpireNotice();
    } catch (_) {}
  }

  /// A2：静音到期自愈——上一轮守护时仍在静音、现已过期 → 清键并全量重排
  /// （补挂未来的落点）。挂在 15 分钟守护 / 回前台的 [checkDailyReset] 上，
  /// 无需额外定时器；最长 15 分钟的恢复延迟可接受（期间仅横幅滞后）。
  Future<void> _autoRestoreIfMuteExpired() async {
    final u = _remindersMutedUntil;
    if (u == null || u.isAfter(DateTime.now())) return;
    await setRemindersMutedUntil(null);
  }

  // ===== 今日三件 / MIT（A5，v3.1.1 功能增强）=====
  /// 「今天最重要的一件事 ×3」的承诺机制：prefs `daily_mit` 存
  /// `YYYY-MM-DD → [taskId,…]` 的 JSON map（最多 [kDailyMitMax] 个），
  /// 日切后旧键自动清理（纯偏好存储，不写任务字段、不参与统计口径）。
  static const String _kDailyMit = 'daily_mit';
  /// 今日三件的数量上限（读写两侧共用）。
  static const int kDailyMitMax = 3;
  Map<String, List<String>> _dailyMit = {};

  /// 今日三件的任务 id（按用户排列序）。**惰性过滤**：已删除（含入回收站）
  /// 的 id 不再出现——删除任务后卡片不出现悬空 id；已完成任务**保留**在列表里
  /// （行内以完成态呈现，兑现「完成时行内反映」；日切后整卡清空）。
  List<String> get todayMit {
    final key = _ymd(DateTime.now());
    final ids = _dailyMit[key] ?? const <String>[];
    // P3-1（v3.2.0 审计）：写入侧保留撤销删除的悬空 id（排在列表前部），
    // 撤销后它先回到这里；名额恒为 3，撤销时新补选的那一条让位。
    return ids
        .where((id) => _tasks.any((t) => t.id == id))
        .take(kDailyMitMax)
        .toList();
  }

  /// 某任务是否已被选为今日三件。
  bool isTodayMit(String id) => todayMit.contains(id);

  /// 空态建议：逾期 → 今天到期 → 高优先级（复用 [homeTasks] 的同口径分区，
  /// 已选中的不再出现），最多 [kDailyMitMax] 条。
  List<Task> suggestMitCandidates() {
    final home = homeTasks;
    final chosen = todayMit.toSet();
    final out = <Task>[];
    void takeFrom(Iterable<Task> pool) {
      for (final t in pool) {
        if (out.length >= kDailyMitMax) return;
        if (t.status != TaskStatus.todo) continue;
        if (chosen.contains(t.id)) continue;
        if (out.any((x) => x.id == t.id)) continue;
        out.add(t);
      }
    }

    takeFrom(home['overdue'] ?? const <Task>[]);
    takeFrom(home['today'] ?? const <Task>[]);
    if (out.length < kDailyMitMax) {
      takeFrom(_tasks.where((t) => t.priority == Priority.high));
    }
    return out;
  }

  /// 覆写今日三件（有效 id 去重并截断到 [kDailyMitMax]）并落盘。
  /// 返回落盘是否成功。
  ///
  /// U-9（v3.1.2 审计）：落盘失败时回滚内存——MIT 是纯偏好存储，不像任务库
  /// 有「后续任意写入口顺带全量落盘」的自愈，若内存不回滚，UI 显示已选中 /
  /// 已移出而重启后回到旧状态，「看似成功实则未保存」。回滚后再次通知 UI。
  ///
  /// P3-1（v3.2.0 审计）：旧实现在每次写入时把「已入回收站、可能撤销回来」的
  /// 悬空 id 一并洗掉，与 [_pruneMitIds] 注释承诺的「撤销删除后原选择自动回来」
  /// 相悖。现只在**读取层**过滤悬空 id，写入时保留它们；真正永久删除仍由
  /// [_pruneMitIds] 清理，避免无界增长。上限只约束有效 id，保持 v3.1.3 的
  /// 「先滤悬空再截断」口径（悬空 id 不挤占用户可选名额）。
  Future<bool> setTodayMit(List<String> ids) async {
    final key = _ymd(DateTime.now());
    final prevRaw = _dailyMit[key];
    final prev = prevRaw ?? const <String>[];
    final passed = ids.toSet();
    final dangling = prev
        .where((id) =>
            !passed.contains(id) && !_tasks.any((t) => t.id == id))
        .toSet()
        .take(kDailyMitMax);
    final valid = passed
        .where((id) => _tasks.any((t) => t.id == id))
        .take(kDailyMitMax)
        .toList();
    _dailyMit[key] = [...dangling, ...valid];
    _pruneOldMit(keepKey: key);
    notifyListeners();
    final ok = await _persistDailyMit();
    if (!ok) {
      if (prevRaw == null) {
        _dailyMit.remove(key);
      } else {
        _dailyMit[key] = prevRaw;
      }
      notifyListeners();
    }
    return ok;
  }

  /// 今日键下的**有效** id（按原始顺序），惰性剔除已删 / 已入回收站的任务。
  /// P3-1（v3.1.3 审计）：上限判断、加入、移出三条路径统一消费本方法，
  /// 不再各自直接读 `_dailyMit[key]`（那里可能残留悬空 id）。
  List<String> _validMitIds(String key) => (_dailyMit[key] ?? const <String>[])
      .where((id) => _tasks.any((t) => t.id == id))
      .toList();

  /// P3-1（v3.1.3 审计）：加入 / 移出今日三件的**具名结果**。
  ///
  /// 旧实现用一个 `false` 同时承载「满员被拒」「落盘失败」「任务不存在」，
  /// UI 只能靠 `todayMit.length` 反猜：悬空 id 占名额时有效 2/3、原始 3 个，
  /// 点「+」早退 false，UI 判定「未满」→ 弹「保存失败：今日三件未生效」，
  /// 与真实原因完全相反。返回枚举后文案与原因一一对应。
  Future<MitToggleOutcome> toggleTodayMitDetailed(String id) async {
    final key = _ymd(DateTime.now());
    final list = _validMitIds(key);
    if (list.contains(id)) {
      list.remove(id);
      return await setTodayMit(list)
          ? MitToggleOutcome.ok
          : MitToggleOutcome.persistFailed;
    }
    if (!_tasks.any((t) => t.id == id)) return MitToggleOutcome.invalid;
    if (list.length >= kDailyMitMax) return MitToggleOutcome.full;
    list.add(id);
    return await setTodayMit(list)
        ? MitToggleOutcome.ok
        : MitToggleOutcome.persistFailed;
  }

  /// U-1（v3.1.4 审计）：自选弹层「多选后一次提交」的单一真源。
  ///
  /// 旧 UI 每次选中就 pop 单层 id、再逐条 toggle，加 3 件要开关弹层 3 次；
  /// 改为弹层内收集后一次落盘。名额与悬空 id 仍由 [_validMitIds] /
  /// [setTodayMit] 统一裁决，UI 不再自己拼 chosen 列表。
  Future<MitToggleOutcome> addTodayMitBatch(Iterable<String> ids) async {
    final key = _ymd(DateTime.now());
    final list = _validMitIds(key);
    var added = 0;
    for (final id in ids) {
      if (list.contains(id)) continue;
      if (!_tasks.any((t) => t.id == id)) return MitToggleOutcome.invalid;
      if (list.length >= kDailyMitMax) return MitToggleOutcome.full;
      list.add(id);
      added++;
    }
    if (added == 0) return MitToggleOutcome.ok;
    return await setTodayMit(list)
        ? MitToggleOutcome.ok
        : MitToggleOutcome.persistFailed;
  }

  /// 兼容既有调用方 / 测试的 bool 包装；UI 应改用 [toggleTodayMitDetailed]。
  Future<bool> toggleTodayMit(String id) async =>
      await toggleTodayMitDetailed(id) == MitToggleOutcome.ok;

  /// P3-8（v3.1.3 审计）：「自选任务」候选池——**全部未完成任务**，而非
  /// `suggestMitCandidates()` 的「逾期 / 今天 / 高优先级」三池。候选池不足 3
  /// 条、或用户想选明天到期 / 无截止日的任务时，卡片此前没有任何补足入口。
  /// [query] 为空时不过滤；命中标题 / 标签 / 分类，大小写不敏感。
  List<Task> selectableMitTasks({String query = '', Set<String> includeIds = const {}}) {
    final q = query.trim().toLowerCase();
    return _tasks.where((t) {
      // P3-7（v3.1.8 审计）：已选中的任务即使已完成也要留在候选池——今日三件
      // 保留已完成任务用于划线展示，但旧实现只返回 todo，于是「3 件里有 1 件
      // 已完成」时弹层只显示另 2 件，满员提示让人先取消一个已选项，而那个
      // 已选项根本不在列表里，用户无法替换。includeIds 由选择器传入完整
      // 已选集合，绕过 status 过滤。
      // P3-6（v3.1.9 审计）：已选项还要绕过 **query** 过滤。旧实现只放过 status，
      // 用户输入一个不匹配已选项的搜索词后，已选项再次从列表里消失，而满员
      // 提示仍承诺「均在下方列表」——与 P3-7 修复前同一类「提示指向不可见项」。
      final isIncluded = includeIds.contains(t.id);
      if (t.status != TaskStatus.todo && !isIncluded) return false;
      if (isIncluded) return true;
      if (q.isEmpty) return true;
      return t.title.toLowerCase().contains(q) ||
          t.tags.any((tag) => tag.toLowerCase().contains(q)) ||
          t.category.label.toLowerCase().contains(q);
    }).toList();
  }

  /// P3-1（v3.1.3 审计）：彻底删除（不可撤销）时清掉 MIT 里的悬空 id。
  /// 移入回收站的路径**故意不清**——用户撤销删除后原选择自动回来；读取侧
  /// [todayMit] / [_validMitIds] 已惰性过滤，悬空 id 不再占名额。
  void _pruneMitIds(Iterable<String> ids) {
    final gone = ids.toSet();
    if (gone.isEmpty) return;
    var changed = false;
    for (final entry in _dailyMit.entries.toList()) {
      final kept = entry.value.where((id) => !gone.contains(id)).toList();
      if (kept.length != entry.value.length) {
        _dailyMit[entry.key] = kept;
        changed = true;
      }
    }
    if (changed) unawaited(_persistDailyMit());
  }

  /// 清理其它日期的 MIT 键（日切 / 覆写时调用）——报告要求「旧日期自动清理」，
  /// 避免无限增长。仅内存；下次任意 MIT 写入顺带落盘。
  void _pruneOldMit({required String keepKey}) {
    _dailyMit.removeWhere((k, _) => k != keepKey);
  }

  /// N2-P3-5（v3.2.2 审计）：测试钩子——让「仅此一次改期」的副本写盘固定失败，
  /// 用于钉死失败回滚必须同时恢复完成态。生产路径恒 false。
  @visibleForTesting
  bool forceRescheduleCopyFailForTest = false;

  /// P3-5（v3.2.3 审计）：测试钩子——让副本失败回滚链的**最终全量写**固定失败，
  /// 用于钉死 `rollbackFailed` 必须如实回传给 UI。生产路径恒 false。
  @visibleForTesting
  bool forceRollbackPersistFailForTest = false;

  /// P3-5（v3.2.3 审计）：测试钩子——让 [unskipOccurrence] 在内存回滚后
  /// 返回落盘失败（不改内存），用于验证调用方会补一次全量写自愈。
  @visibleForTesting
  bool forceUnskipPersistFailForTest = false;

  /// N-P3-10（v3.2.1 审计）：最近一次「恢复删除把某条挤出今日三件」的提示。
  String? _lastMitEvictionNote;

  /// 取出并清空上面那条提示（UI 在撤销 / 恢复后追加告知，一次性消费）。
  String? takeMitEvictionNote() {
    final note = _lastMitEvictionNote;
    _lastMitEvictionNote = null;
    return note;
  }

  /// N-P3-10（v3.2.1 审计）：恢复已删除的任务后，把今日三件的名额结算清楚。
  ///
  /// 场景：删除 B → 补选 D（原始列表里 B 作为悬空 id 留在最前）→ 撤销删除 B。
  /// 读取层 [todayMit] 过滤后取前 3 个，D 会被**静默**挤出去——用户刚选的任务
  /// 消失且没有任何提示。这里先在原始列表上显式挤掉「最后一个有效 id」（即最近
  /// 补选的那一条），把结果记成提示交给 UI，再落盘；读取层不再需要靠截断兜底。
  ///
  /// N2-P3-1（v3.2.2 审计）：旧实现一次只挤一条。批量删除 3 条再补选 3 条时，
  /// 有效 id 从 3 变 6，只挤掉 1 条后仍有 6 > 3，剩下 2 条被读取层 `take(3)`
  /// 静默截断（探针 A：D/E 消失且无提示）。现一次性保留前 [kDailyMitMax] 个
  /// 有效 id，把**全部**被挤出的标题合并进同一条提示。悬空 id 不占名额，照旧
  /// 留在原始列表前部等待后续恢复。
  void _settleMitAfterRestore(Iterable<String> restoredIds) {
    final key = _ymd(DateTime.now());
    final raw = _dailyMit[key];
    if (raw == null || raw.isEmpty) return;
    if (!restoredIds.any(raw.contains)) return; // 恢复的任务本就不在今日三件里
    final valid = raw.where((id) => _tasks.any((t) => t.id == id)).toList();
    if (valid.length <= kDailyMitMax) return;
    final kept = valid.take(kDailyMitMax).toSet();
    final evicted = valid.skip(kDailyMitMax).toList();
    _dailyMit[key] = raw
        .where((id) => !_tasks.any((t) => t.id == id) || kept.contains(id))
        .toList();
    final titles = evicted
        .map((id) => _tasks.firstWhere((t) => t.id == id).title)
        .join('」「');
    _lastMitEvictionNote = '「$titles」已移出今日三件（恢复的任务占用了名额）';
    unawaited(_persistDailyMit());
  }

  /// N-P3-10（v3.2.1 审计）：剪掉「既不在活动列表、也不在回收站」的 MIT id。
  ///
  /// 这类 id 永远不可能再被恢复（彻底删除是不可逆的），留着只会占住今日三件的
  /// 原始列表位置，并在 id 被复用时产生「新任务莫名其妙已在今日三件」的错觉。
  /// 由 [load] 在读库成功后调用，覆盖 Dart 与原生两条回收站清理路径。
  void _pruneUnknownMitIds() {
    if (_dailyMit.isEmpty) return;
    final known = <String>{
      for (final t in _tasks) t.id,
      for (final t in _trash) t.id,
    };
    var changed = false;
    for (final entry in _dailyMit.entries.toList()) {
      final kept = entry.value.where(known.contains).toList();
      if (kept.length != entry.value.length) {
        _dailyMit[entry.key] = kept;
        changed = true;
      }
    }
    if (changed) unawaited(_persistDailyMit());
  }

  Future<bool> _persistDailyMit() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kDailyMit, jsonEncode(_dailyMit));
      return true;
    } catch (e) {
      AppLog.d('[TaskProvider] 今日三件落盘失败：$e');
      return false;
    }
  }

  /// 从 prefs 载入今日三件（[load] 调用）。脏 JSON / 非法形态一律按空处理
  /// （备份是不可信输入，恢复路径同样经此收敛）；只保留今天与未来的键没有
  /// 意义——仅保留今天，其余清理。
  Future<void> _loadDailyMit(SharedPreferences prefs) async {
    _dailyMit = {};
    final raw = prefs.getString(_kDailyMit);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      decoded.forEach((k, v) {
        if (k is! String || v is! List) return;
        _dailyMit[k] = v.whereType<String>().toList();
      });
    } catch (e) {
      AppLog.d('[TaskProvider] 今日三件数据损坏（已按空处理）：$e');
    }
    _pruneOldMit(keepKey: _ymd(DateTime.now()));
  }

  // ===== 每日专注目标（分钟）=====
  /// 用户自定的「每日专注目标」分钟数；0 表示不启用目标（今日卡不展示进度环）。
  /// 默认 120（与历史硬编码值一致）。在设置页可调，持久化到 SharedPreferences。
  static const String _kFocusGoal = 'focus_goal_minutes';
  int _focusGoalMinutes = 120;
  int get focusGoalMinutes => _focusGoalMinutes;
  /// 人类可读文案：0=关闭，否则「N 分钟」。
  String get focusGoalLabel => _focusGoalMinutes <= 0 ? '关闭' : '$_focusGoalMinutes 分钟';
  Future<void> setFocusGoalMinutes(int v) async {
    final val = v.clamp(0, 1440);
    if (val == _focusGoalMinutes) return;
    _focusGoalMinutes = val;
    notifyListeners();
    await _persistSettings();
  }

  // ===== 周目标（本周完成任务数，B1）=====
  /// 用户自定的「每周完成任务数」目标；0 表示不启用目标（周报卡不展示进度）。
  /// 默认 0（关闭）。在设置页可调，持久化到 SharedPreferences。
  static const String _kWeeklyGoal = 'weekly_goal_count';
  int _weeklyGoalCount = 0;
  int get weeklyGoalCount => _weeklyGoalCount;
  /// 人类可读文案：0=关闭，否则「N 个」。
  String get weeklyGoalLabel => _weeklyGoalCount <= 0 ? '关闭' : '$_weeklyGoalCount 个';
  Future<void> setWeeklyGoalCount(int v) async {
    final val = v.clamp(0, 200);
    if (val == _weeklyGoalCount) return;
    _weeklyGoalCount = val;
    notifyListeners();
    await _persistSettings();
  }

  /// F7：全库「完成日 → 完成次数」映射（occurrence 级，date-only）。
  ///
  /// 这是全部完成类统计的**单一事实源**。此前统计只读 [Task.completedAt] 单槽，
  /// 而重复任务的 completedAt 会在午夜重置时被清空 → 「连续 30 天完成每天喝水」
  /// 在热力图 / 周报 / 连续天数上只算 1 天。现在按「任务 × 完成日」去重计数，
  /// 一次性任务（doneDates 为空、仅 completedAt）与历史数据同样正确。
  Map<DateTime, int> get completionDayCounts {
    final map = <DateTime, int>{};
    for (final t in _tasks) {
      final keys = <String>{...t.doneDates};
      if (t.done && t.completedAt != null) keys.add(_ymd(t.completedAt!));
      for (final k in keys) {
        final d = _parseYmdSafe(k);
        if (d == null) continue;
        map[d] = (map[d] ?? 0) + 1;
      }
    }
    return map;
  }

  /// 解析 yyyy-MM-dd 串为 date-only [DateTime]；非法串返回 null（避免脏数据污染统计）。
  static DateTime? _parseYmdSafe(String s) {
    final parts = s.split('-');
    if (parts.length != 3) return null;
    final y = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    final d = int.tryParse(parts[2]);
    if (y == null || m == null || d == null) return null;
    if (m < 1 || m > 12 || d < 1 || d > 31) return null;
    return DateTime(y, m, d);
  }

  /// 本周（周一 00:00 – 周日 23:59:59）已完成的任务数。
  /// F7：改按 [completionDayCounts] 的 occurrence 级口径统计——重复任务本周
  /// 完成 3 次即计 3 次，而不是被午夜重置抹成 1 次。
  int get weeklyCompletedCount {
    final start = _mondayOf(DateTime.now());
    // P3-2（v3.2.1 审计）：周日 23:59:59 = 下周一减 1 秒，全程日历日运算。
    final end = addCalendarDays(start, 7).subtract(const Duration(seconds: 1));
    int n = 0;
    for (final entry in completionDayCounts.entries) {
      if (!entry.key.isBefore(start) && !entry.key.isAfter(end)) n += entry.value;
    }
    return n;
  }

  /// 取 [d] 所在周的周一（00:00），与 [WeeklyReview._mondayOf] 口径一致。
  static DateTime _mondayOf(DateTime d) {
    final today = DateTime(d.year, d.month, d.day);
    final diff = today.weekday - DateTime.monday;
    return addCalendarDays(today, -diff);
  }

  // ===== 本地自动备份（滚动快照，S1）=====
  /// 是否启用「本地自动备份」：跨日首启自动生成当日滚动快照，默认开启。
  /// 纯本地文件（App 私有文档目录 backup/auto/），不上传任何服务器。
  static const String _kAutoBackup = 'auto_backup_enabled';
  /// P1-13：已归档标签名集合（JSON 数组），归档后首页筛选不可见但数据保留。
  static const String _kArchivedTags = 'archived_tags';
  /// P0-3：日历月视图是否显示农历 / 节气 / 传统节日（纯离线计算，默认开启）。
  static const String _kCalendarLunar = 'calendar_lunar';
  /// P2-17：最近一次成功快照的日期也持久化。此前只存内存，每次冷启动都会重写
  /// 当日快照（拖慢启动）；加密开关切换当天还会出现「明文 + 加密」两份并存，
  /// 挤占 7 份滚动名额，与面板文案「保留最近 7 天」不符。
  static const String _kLastAutoBackup = 'last_auto_backup_date';
  /// P3-7（v3.1.5 审计）：最近一次自动备份的**警告**也持久化。
  ///
  /// 旧实现只存内存：冷启动恢复 `_lastAutoBackupDate` 后，`_writeAutoBackup`
  /// 因「当日快照已存在」早退并返回 null，`_autoBackupIfNeeded` 随即把
  /// `_lastAutoBackupError` 置空 —— 设置页只剩「最近快照：今天」，用户完全
  /// 不知道这份快照「不含附件 / 缺用户模板」，真正要恢复时才发现。
  static const String _kLastAutoBackupError = 'last_auto_backup_error';
  /// P3-2（v3.1.6 审计）：警告 / 失败所属的**快照日期**。
  /// 旧实现只存错误串，当日已有新快照时「前一天的失败」依然以现行异常
  /// 展示；关掉自动备份后也没人清理。绑定日期后展示层能区分「本次」与「上次」。
  static const String _kLastAutoBackupErrorDate = 'last_auto_backup_error_date';
  bool _autoBackupEnabled = true;
  bool get autoBackupEnabled => _autoBackupEnabled;
  /// 最近一次自动备份成功的本地日期（YYYY-MM-DD），null 表示从未成功过。
  DateTime? _lastAutoBackupDate;
  DateTime? get lastAutoBackupDate => _lastAutoBackupDate;
  /// 最近一次自动备份失败的提示（用于设置页展示）；null = 无错误。
  String? _lastAutoBackupError;
  String? get lastAutoBackupError => _lastAutoBackupError;
  String? _lastAutoBackupErrorDate;
  /// P3-2（v3.1.6 审计）：当日快照是否「不含附件」，由**真实文件名**推导，
  /// 不再靠错误串里有没有「剥离附件」四个字（旧版写的 .noattach 快照、
  /// 错误键没来得及持久化、重启后都会丢失标注）。
  bool _lastAutoBackupNoAttach = false;
  bool get lastAutoBackupNoAttach => _lastAutoBackupNoAttach;

  /// 设置页副标题：日期 + 状态两段式，日期永不被错误分支盖掉。
  String get lastAutoBackupLabel {
    if (_lastAutoBackupDate == null) return '尚未生成快照';
    final mention = _lastAutoBackupNoAttach ? ' · 不含附件' : '';
    return '最近快照：${_dateKey(_lastAutoBackupDate!)}$mention';
  }

  /// 错误是否属于**上一次**（更早日期）的快照：当天已有新成功快照时不再
  /// 当成现行异常，也不触发首页失败横幅。旧格式（无日期键）保守保留。
  ///
  /// P2-1（v3.1.7 审计）：旧实现拿「最近一次**成功**日期」当基准，而失败
  /// 从不推进成功日期 —— 「今天失败 + 昨天/从未成功」会被判 stale，
  /// `autoBackupHasFailure` 恒 false，首页横幅几乎不可达；设置页还把今天
  /// 刚发生的失败写成「上次自动备份异常」。判定基准改为**今天**：只有真正
  /// 跨日残留的旧错误才加「上次」前缀。
  bool get lastAutoBackupErrorIsStale {
    if (_lastAutoBackupError == null || _lastAutoBackupErrorDate == null) {
      return false;
    }
    return _lastAutoBackupErrorDate != _dateKey(DateTime.now());
  }

  /// 降级类提示（数据完整，只是不含附件 / 缺模板 / 组装位置降级），
  /// 不算「自动备份失败」，不触发首页告警横幅。
  static bool _isAutoBackupWarningNote(String note) =>
      note.contains('剥离附件') ||
      note.contains('未包含用户模板') ||
      note.contains('在主线程完成组装');

  /// 状态注记：null = 一切正常；warning 原样展示，真失败按是否过期加前缀。
  String? get autoBackupStatusNote {
    final err = _lastAutoBackupError;
    if (err == null) return null;
    if (_isAutoBackupWarningNote(err)) return err;
    return lastAutoBackupErrorIsStale
        ? '上次自动备份异常：$err'
        : '自动备份异常：$err';
  }

  /// P3-2 / U-3（v3.1.6 审计）：设置页与首页横幅共用的单一真源副标题。
  String get autoBackupSubtitle {
    final note = autoBackupStatusNote;
    return note == null ? lastAutoBackupLabel : '${lastAutoBackupLabel} · $note';
  }

  /// U-3（v3.1.6 审计）：是否存在**需要主动告知**的自动备份失败。
  /// 降级提示与跨日残留的旧失败都不算，避免首页横幅反复误报。
  bool get autoBackupHasFailure =>
      _lastAutoBackupError != null &&
      !_isAutoBackupWarningNote(_lastAutoBackupError!) &&
      !lastAutoBackupErrorIsStale;

  Future<void> setAutoBackupEnabled(bool v) async {
    if (v == _autoBackupEnabled) return;
    _autoBackupEnabled = v;
    notifyListeners();
    await _persistSettings();
    // P3-2（v3.1.6 审计）：关闭自动备份时清掉失败留痕。旧实现留着错误键，
    // 用户关闭功能后设置页仍显示「自动备份异常」，且重新开启时又像旧病复发。
    if (!v) {
      _lastAutoBackupError = null;
      _lastAutoBackupErrorDate = null;
      try {
        final p = await SharedPreferences.getInstance();
        await p.remove(_kLastAutoBackupError);
        await p.remove(_kLastAutoBackupErrorDate);
      } catch (_) {}
      notifyListeners();
      return;
    }
    // 开启后立即尝试补一次（若今天还没备），关闭则不动作。
    try {
      await _autoBackupIfNeeded();
    } catch (_) {
      // 错误已在内部记录，不阻断 UI。
    }
  }

  // ===== 隐私加固（安全审计 L-06 / L-07 / L-12）=====
  /// L-06：锁屏是否隐藏通知正文（默认 **隐藏**）。
  ///
  /// Android 通知默认 `PUBLIC`，锁屏会完整显示任务标题；而用户开了应用锁却管不到
  /// 锁屏，隐私承诺存在缺口。默认隐藏后，锁屏只提示「有 N 条待办提醒」。
  static const String _kLockScreenPrivate = 'lock_screen_private';
  bool _lockScreenPrivate = true;
  bool get lockScreenPrivate => _lockScreenPrivate;
  Future<void> setLockScreenPrivate(bool v) async {
    if (v == _lockScreenPrivate) return;
    _lockScreenPrivate = v;
    // 立即同步给通知服务，后续新建的通知即按新可见性投递。
    NotificationService.lockScreenPrivate = v;
    notifyListeners();
    await _persistSettings();
  }

  /// L-07：是否禁止截屏 / 录屏（FLAG_SECURE，默认 **开启**）。
  ///
  /// 未开启时最近任务缩略图会完整定格任务内容，任意录屏 / 投屏软件也能录制界面。
  static const String _kScreenSecurity = 'flag_secure';
  bool _screenSecurityEnabled = true;
  bool get screenSecurityEnabled => _screenSecurityEnabled;
  Future<void> setScreenSecurityEnabled(bool v) async {
    if (v == _screenSecurityEnabled) return;
    _screenSecurityEnabled = v;
    notifyListeners();
    await _persistSettings();
    // 运行时切换窗口标志（失败静默，不影响设置项本身）。
    unawaited(SecureWindow.setFlagSecure(v));
  }

  /// L-12：是否允许点击备注里的 http(s) 链接唤起外部浏览器。
  ///
  /// 默认 **关闭**——本 App 定位为「除检查更新外不联网」，点击链接会离开本地
  /// 并由浏览器发起联网。关闭时点击链接只复制链接并提示，不静默外跳。
  static const String _kAllowExternalLinks = 'allow_external_links';
  bool _allowExternalLinks = false;
  bool get allowExternalLinks => _allowExternalLinks;
  Future<void> setAllowExternalLinks(bool v) async {
    if (v == _allowExternalLinks) return;
    _allowExternalLinks = v;
    notifyListeners();
    await _persistSettings();
  }

  // ===== L-08：本地自动备份加密 =====
  /// 是否加密每日自动快照（默认关闭）。开启后快照写为 `YYYY-MM-DD.enc.json`，
  /// 复用手动备份的 AES-256-GCM + PBKDF2 信封。
  static const String _kAutoBackupEncrypt = 'auto_backup_encrypt';
  bool _autoBackupEncrypt = false;
  bool get autoBackupEncrypt => _autoBackupEncrypt;

  /// 自动备份口令的密钥库后端（P1-1 修复）。
  ///
  /// 旧实现把口令以明文写在 SharedPreferences 的 XML 里（路径
  /// `/data/data/com.example.todolist/shared_prefs/`），任何有 ADB / root
  /// 权限的应用都能直接读出口令。改为 `flutter_secure_storage`：
  /// - Android 走 EncryptedSharedPreferences（底层 AES-256 + Android 密钥库），
  ///   口令不再以明文落在磁盘上；
  /// - iOS 走 Keychain。
  /// 该后端使用独立的存储文件，与主 SharedPreferences 互不干扰。
  ///
  /// 能力边界（与旧实现一致，须如实告知用户）：它防的是「口令被静态读出」，
  /// **不**防已取得 root / 物理接触并能读取 App 私有目录、且逆向密钥库实现的攻击者。
  /// 设置页文案已同步收紧。
  static const FlutterSecureStorage _secureStore = FlutterSecureStorage(
    // v11 起 AndroidOptions 默认即 AES-GCM + Android KeyStore 硬件加密，
    // 不再需要（也已移除）encryptedSharedPreferences 选项。
    aOptions: AndroidOptions(),
  );
  static const String _kSecureAutoBackupPass = 'auto_backup_pass';
  /// 旧版（v2.7.9 之前）明文存储口令的 SharedPreferences key，仅用于一次性迁移。
  static const String _kAutoBackupPassLegacy = 'auto_backup_pass';

  /// 自动备份口令。仅保存在本机密钥库（见 [_secureStore]），**不纳入备份白名单**
  /// （见 prefs_backup.dart）——换机恢复后不会带走它，届时若开关仍处于开启态，
  /// 自动备份会以「口令缺失」显式失败并提示重设，绝不静默降级为明文。
  ///
  /// 能力边界：它防的是「快照文件被单独拷出后可读」（文件管理器、ADB pull、
  /// 误分享等）以及「口令在磁盘上以明文静态存储」，**不**防已取得 root / 物理接触
  /// 并能逆向密钥库实现的攻击者（那种场景下口令仍可能被读出）。设置页文案需如实说明这一点。
  String? _autoBackupPass;
  bool get hasAutoBackupPassphrase =>
      _autoBackupPass != null && _autoBackupPass!.isNotEmpty;

  /// 从密钥库载入口令；兼容旧版曾明文存于 SharedPreferences 的情况，
  /// 读到旧值后迁移进密钥库并删除明文副本。
  ///
  /// P2-11：迁移是「写密钥库 → 删明文」两步操作，进程若在两步之间被杀，
  /// 下次启动 `secureStore.read` 已能读到值，迁移分支不再执行，
  /// 明文口令就永久残留在 shared_prefs XML 里。现改为**每次启动都尝试清理**
  /// legacy key（只要密钥库里已有口令，或本次刚写入成功），把两步收敛为幂等。
  Future<void> _loadAutoBackupPass() async {
    // P1-1（v3.1.4 审计）：密钥库读取是平台通道，Android KeyStore 失效 /
    // 桌面端插件缺失 / 通道异常都会抛。这一步位于 `_loadSettings` 中段，
    // 旧实现无 try/catch：整个 load() 在读库前退出 → 7 条示例继续运行。
    // 现在吞异常并按「无口令」降级：加密开关仍是读到的真实值，缺口令时
    // 自动备份按既有逻辑**显式失败并提示重设**，绝不静默降级为明文，
    // 也绝不阻断启动。
    String? pass;
    try {
      pass = await _secureStore.read(key: _kSecureAutoBackupPass);
    } catch (e, s) {
      AppLog.d('[TaskProvider] 密钥库读取失败，按「无口令」降级：$e\n$s');
    }
    final prefs = await SharedPreferences.getInstance();
    final legacy = prefs.getString(_kAutoBackupPassLegacy);
    if (pass == null) {
      // 旧版兼容：口令曾明文存于 SharedPreferences，迁移到密钥库后删除明文。
      if (legacy != null && legacy.isNotEmpty) {
        try {
          await _secureStore.write(key: _kSecureAutoBackupPass, value: legacy);
          pass = legacy;
        } catch (e, s) {
          // 写入失败时保留 legacy 明文副本（下次启动再迁移），本会话按无口令
          // 处理；绝不把明文口令直接塞进内存当作已迁移成功。
          AppLog.d('[TaskProvider] 旧版口令迁移失败（保留明文）：$e\n$s');
        }
      }
    }
    // 无论本次是否发生迁移：只要密钥库已有口令（或刚写入成功），
    // legacy 明文副本就是冗余且危险的，无条件清理（幂等）。
    if (legacy != null && pass != null && pass.isNotEmpty) {
      try {
        await prefs.remove(_kAutoBackupPassLegacy);
      } catch (e) {
        AppLog.d('[TaskProvider] 清理旧版明文口令失败：$e');
      }
    }
    _autoBackupPass = pass;
    // T3-1（v2.9.2 功能增强）：口令提示为明文本机存储，启动时一并载入。
    try {
      _autoBackupPassHint = prefs.getString(_kAutoBackupPassHint) ?? '';
    } catch (e) {
      AppLog.d('[TaskProvider] 读取口令提示失败（按空处理）：$e');
    }
  }

  // ===== T3-1（v2.9.2 功能增强）：加密备份「口令提示」 =====
  /// 口令提示：**明文**存本机 SharedPreferences。提示本身就是要能被用户直接
  /// 看懂的回忆文案，加密存储没有意义；key **不进** prefs_backup.dart 的导出
  /// 白名单（显式枚举制，未列出的键不会被 collectAppPrefs 带走），因此
  /// **不随任何备份文件导出**——换机后提示同样不可得，与「口令不随备份保存、
  /// 换机后无法找回」的设置页告知保持同一口径。纯本地，不联网。
  static const String _kAutoBackupPassHint = 'auto_backup_pass_hint';
  String _autoBackupPassHint = '';

  /// 当前保存的口令提示（未设置时为空串）。
  String get autoBackupPassHint => _autoBackupPassHint;

  /// 设置 / 清空口令提示（trim 后为空即删除本机存储）。
  Future<void> setAutoBackupPassHint(String hint) async {
    final v = hint.trim();
    if (v == _autoBackupPassHint) return;
    _autoBackupPassHint = v;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (v.isEmpty) {
        await prefs.remove(_kAutoBackupPassHint);
      } else {
        await prefs.setString(_kAutoBackupPassHint, v);
      }
    } catch (_) {
      // 持久化失败只影响下次启动，本轮内存值仍可用。
    }
    notifyListeners();
  }

  /// 设置 / 更新自动备份口令（不为空即可，长度下限 6 由 UI 侧校验）。
  /// 空串表示清空口令，从密钥库删除而非写入空值。
  Future<void> setAutoBackupPassphrase(String pass) async {
    _autoBackupPass = pass;
    if (pass.isEmpty) {
      try {
        await _secureStore.delete(key: _kSecureAutoBackupPass);
      } catch (_) {
        // 密钥库删除失败（无平台实现 / 系统异常）：内存态已清空，本轮生效；
        // 残留密钥在下一次成功设置口令时被覆盖，不阻断提示联动清理。
      }
      // T3-1：口令清空后提示失去对应关系，一并清掉，避免残留过期提示误导回忆。
      await setAutoBackupPassHint('');
    } else {
      await _secureStore.write(key: _kSecureAutoBackupPass, value: pass);
    }
    notifyListeners();
  }

  /// 校验输入是否与密钥库中现存口令一致（F15「修改口令」先验证旧口令用）。
  /// 密钥库中无口令时恒返回 false（无从比对）。
  bool verifyAutoBackupPassphrase(String pass) {
    final cur = _autoBackupPass;
    if (cur == null || cur.isEmpty) return false;
    return pass == cur;
  }

  /// F15：修改 / 重设自动备份口令。
  ///
  /// - 记得旧口令：[oldPass] 传入并校验通过后才写入新口令（返回 -1 = 旧口令不对）。
  /// - 忘记旧口令：[oldPass] 传 null（或 [force]=true）强制重设——调用方必须在 UI 上
  ///   明示后果：**历史加密快照将永远无法解开**，本操作只保证此后的快照可用新口令打开。
  /// - 同时清掉 legacy 明文副本（若仍残留），避免换口令后旧明文仍躺在 shared_prefs。
  ///
  /// P2-4（v2.8.6 审计）：换口令成功后，把 `backup/auto/` 里旧口令加密的快照
  /// 统一改名标记为 stale（见 [_markStaleEncryptedBackups]）。
  /// 返回值：-1 = 修改失败；否则 = 被标记的旧加密快照数（0 = 没有旧快照）。
  /// P3-1b（v3.1.8 审计）：仅保留旧契约供既有调用方 / 测试使用；设置页需要
  /// 知道「是否真的尝试补写今日快照」，请改用 [changeAutoBackupPassphraseDetailed]。
  Future<int> changeAutoBackupPassphrase(
    String newPass, {
    String? oldPass,
    bool force = false,
  }) async {
    final r = await changeAutoBackupPassphraseDetailed(
      newPass, oldPass: oldPass, force: force);
    return r.count;
  }

  /// P3-1b（v3.1.8 审计）：换口令的结构化回执。
  /// `count` = 被标 stale 的旧快照数；`backupAttempted` = 是否真的尝试补写今日
  /// 快照。旧实现只有 `todayStaled` 分支才补写，而设置页只要 `count > 0`
  /// 就显示「已尝试补写今日新快照」——历史快照被标 stale 时根本没补写，文案
  /// 与事实不符。设置页据本回执生成如实文案。
  Future<({int count, bool backupAttempted})> changeAutoBackupPassphraseDetailed(
    String newPass, {
    String? oldPass,
    bool force = false,
  }) async {
    if (newPass.isEmpty) return (count: -1, backupAttempted: false);
    if (!force) {
      if (oldPass == null || !verifyAutoBackupPassphrase(oldPass)) {
        return (count: -1, backupAttempted: false);
      }
    }
    await setAutoBackupPassphrase(newPass);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kAutoBackupPassLegacy);
    } catch (_) {
      // 明文副本清理失败不阻断换口令主流程。
    }
    // P2-4：旧加密快照无法再用新口令解开。改名标记后恢复面板不再展示，
    // 滚动保留按日期自然淘汰，避免用户对着「废快照」反复试错口令。
    // P3-3（v3.1.6 审计）：若**当天**的快照也被标 stale，必须立即清日期
    // 并补一份新口令快照——否则设置页仍写「最近快照：今天」，恢复面板
    // 却是空的，用户以为换口令把备份弄坏了；杀掉进程后当天甚至没有可用快照。
    final marked = await _markStaleEncryptedBackups();
    var backupAttempted = false;
    if (marked.todayStaled) {
      _lastAutoBackupDate = null;
      _lastAutoBackupNoAttach = false;
      _lastAutoBackupError = null;
      _lastAutoBackupErrorDate = null;
      try {
        final p = await SharedPreferences.getInstance();
        await p.remove(_kLastAutoBackup);
        await p.remove(_kLastAutoBackupError);
        await p.remove(_kLastAutoBackupErrorDate);
      } catch (_) {}
      notifyListeners();
      backupAttempted = true;
      try {
        await _autoBackupIfNeeded();
      } catch (_) {
        // 失败原因已由 _autoBackupIfNeeded 记入 lastAutoBackupError 并在
        // 设置页 / 首页横幅如实展示，不阻断「口令已修改」这个事实。
      }
    }
    return (count: marked.count, backupAttempted: backupAttempted);
  }

  /// P2-4：把 `backup/auto/` 与 `backup/pre-restore/` 下所有 `.enc.json`
  /// 加密快照改名为 `<原名>.stale.enc.json`（原名保持不变）。
  ///
  /// - 恢复面板（[listAutoBackups]）跳过 stale 文件——它们已不可用当前口令解开；
  /// - 滚动保留（[_rotateAutoBackups] / [_rotatePreRestoreSnapshots]）仍按
  ///   文件名时间把它们当最旧的一批淘汰，数日内自然清完，无需立即删除
  ///   （保留文件本体，万一用户找回旧口令仍可手工解）。
  /// 返回成功改名的文件数；失败逐文件静默，不阻断换口令主流程。
  ///
  /// P3-3（v3.1.2 审计）：恢复前快照（pre-restore）纳入同款 stale 标记——
  /// 此前只标 backup/auto，换口令后旧口令加密的回滚点仍以「已加密」正常
  /// 列出、点了必失败，用户无法判断哪个回滚点可用。
  /// P3-3（v3.1.6 审计）：额外回传「是否把当日快照标成 stale」，供换口令
  /// 后即时补写新口令快照（只影响历史快照时不必惊动日期与面板）。
  Future<({int count, bool todayStaled})> _markStaleEncryptedBackups() async {
    final auto = await _markStaleEncryptedBackupsIn('backup/auto');
    final pre = await _markStaleEncryptedBackupsIn('backup/pre-restore');
    return (
      count: auto.count + pre.count,
      todayStaled: auto.todayStaled || pre.todayStaled,
    );
  }

  /// [_markStaleEncryptedBackups] 的单目录实现。
  Future<({int count, bool todayStaled})> _markStaleEncryptedBackupsIn(
      String relDir) async {
    var n = 0;
    var todayStaled = false;
    final todayStem = _dateKey(DateTime.now());
    try {
      final dir = await getApplicationDocumentsDirectory();
      final base = Directory('${dir.path}/$relDir');
      if (!await base.exists()) return (count: 0, todayStaled: false);
      for (final f in base.listSync().whereType<File>().toList()) {
        final name = _autoBackupName(f);
        if (!name.endsWith('.enc.json') || name.contains('.stale.')) continue;
        try {
          final newPath =
              '${f.path.substring(0, f.path.length - '.enc.json'.length)}'
              '.stale.enc.json';
          await f.rename(newPath);
          n++;
          if (name.startsWith(todayStem)) todayStaled = true;
        } catch (_) {}
      }
    } catch (e) {
      AppLog.d('标记旧口令快照失败（忽略，$relDir）：$e');
    }
    return (count: n, todayStaled: todayStaled);
  }

  /// P2-3（v3.1.6 审计）：列出仍以**明文**躺在本机的快照（含恢复前回滚点）。
  /// 开启「加密本地自动备份」只影响后续写入，旧明文此前既不加密、不删除、
  /// 也不告知，用户以为所有本地快照都受保护，实际最多 7 份可直接读出。
  Future<List<File>> _plaintextSnapshotFiles() async {
    final out = <File>[];
    try {
      final dir = await getApplicationDocumentsDirectory();
      for (final rel in const ['backup/auto', 'backup/pre-restore']) {
        final base = Directory('${dir.path}/$rel');
        if (!await base.exists()) continue;
        for (final f in base.listSync().whereType<File>()) {
          final n = _autoBackupName(f);
          if (!n.endsWith('.json') ||
              n.endsWith('.enc.json') ||
              n.contains('.stale.')) {
            continue;
          }
          out.add(f);
        }
      }
    } catch (e) {
      AppLog.d('[TaskProvider] 扫描明文快照失败（按 0 份处理）：$e');
    }
    return out;
  }

  /// 供设置页在开启加密前询问用户：本机已有多少份明文快照。
  Future<int> countPlaintextSnapshots() async =>
      (await _plaintextSnapshotFiles()).length;

  /// P2-3：按用户明确选择删除历史明文快照；逐文件失败不阻断其余。
  Future<int> _purgePlaintextSnapshots() async {
    var n = 0;
    for (final f in await _plaintextSnapshotFiles()) {
      try {
        await f.delete();
        n++;
      } catch (e) {
        AppLog.d('[TaskProvider] 删除历史明文快照失败（保留原文件）：${f.path} $e');
      }
    }
    return n;
  }

  /// 开关自动备份加密。开启时若尚无口令则拒绝（[AutoBackupEncryptOutcome.ok]
  /// 为 false），由 UI 引导先设口令。
  ///
  /// P1-1（v3.1.7 审计）：**先写后删 + 读回校验**。旧实现先
  /// `_purgePlaintextSnapshots()` 删光 `backup/auto` 与 `backup/pre-restore`
  /// 下的全部明文（含恢复前回滚点），再在 `try/catch(_){}` 里调
  /// `_autoBackupIfNeeded()`；后者三条静默早退（自动备份关闭 / 数据源不健康 /
  /// 并发）以及写盘抛错都会导致「一份新快照也没写」，而 UI 无条件回报
  /// 「已补写今日加密快照」。`allowBackup=false` 下本地滚动快照是唯一数据
  /// 防线，这等于把用户最后一份可恢复副本清空。
  ///
  /// 现在只有「前置条件满足」且「新加密快照确实写出、能用当前口令解出
  /// `tasks` 段」才删除旧明文；任何失败都保留旧明文并回执。
  Future<AutoBackupEncryptOutcome> setAutoBackupEncrypt(bool v,
      {bool purgePlaintext = false}) async {
    if (v && !hasAutoBackupPassphrase) {
      return (
        ok: false,
        purged: false,
        removed: 0,
        snapshotWritten: false,
        note: '开启加密前需要先设置备份口令',
      );
    }
    final changed = v != _autoBackupEncrypt;
    _autoBackupEncrypt = v;
    notifyListeners();
    await _persistSettings();

    final wantsPurge = v && purgePlaintext;
    var removed = 0;
    var snapshotWritten = false;
    String? note;

    if (wantsPurge) {
      final now = DateTime.now();
      // 三条会让 _autoBackupIfNeeded 静默返回的门槛，必须在删除**之前**挡住。
      if (!_autoBackupEnabled) {
        note = '未清理：本地自动备份已关闭，无法先补写今日加密快照；旧快照仍在本机';
      } else if (!snapshotSourcesHealthy) {
        note = '未清理：数据尚未加载完成（安全模式），无法补写今日加密快照；旧快照仍在本机';
      } else if (_autoBackupInFlight) {
        note = '未清理：自动备份正在进行，请稍后重试；旧快照仍在本机';
      } else {
        // P3-5（v3.1.8 审计）：补写与后台自动备份共用 `_autoBackupInFlight`
        // 互斥锁。旧实现只检查不置位，与 resumed / 跨天触发的 `_autoBackupIfNeeded`
        // 可能并发写同名 `.enc.json` 与固定 `.tmp`，互相 rename 覆盖。
        _autoBackupInFlight = true;
        try {
          // force：当日已有明文快照时存在性检查会命中早退，那样永远写不出
          // `.enc.json`。两种形态文件名不同，可先并存再删旧明文。
          final written = await _writeAutoBackup(now, force: true);
          // P2-1（v3.1.8 审计）：覆盖降级 / 超大跳过时不满足「新快照覆盖旧
          // 快照全部数据」的前提——即使任务段能解开，也绝不删旧明文，并按
          // _writeAutoBackup 返回的真实原因回执。
          // P3-1c（v3.1.8 审计）：超限/剥离是体积问题，与口令/解密无关，不能
          // 统一报成「读回校验未通过（无法解密）」。
          // P3-2（v3.1.9 审计）：只有**覆盖降级**才阻止删除旧明文。「本次快照
          // 在主线程完成组装」数据完整、仅耗时，旧实现按 `note != null` 一刀切
          // → 发生过 isolate 回退的设备上「开启加密 → 删除旧明文」永久失败，
          // 回执还反过来暗示数据不完整。现在照常校验、清理，并把提示附在成功回执后。
          if (written.degraded) {
            note = '未清理：${written.note}；旧快照仍在本机';
          } else if (await _verifyEncryptedAutoBackup(now)) {
            snapshotWritten = true;
            // 新快照已读回校验通过，才推进「今天已备」并删除历史明文。
            _lastAutoBackupDate = DateTime(now.year, now.month, now.day);
            final sp = await SharedPreferences.getInstance();
            await sp.setString(_kLastAutoBackup, _dateKey(now));
            // P3-1a（v3.1.8 审计）：确认今日快照可用后清掉任何残留错误，
            // 包括升级自旧版、没有日期键而永远不会过期的旧格式错误。
            await _clearAutoBackupError();
            removed = await _purgePlaintextSnapshots();
            AppLog.d('[TaskProvider] 先写后删：加密快照校验通过，清理明文 $removed 份');
            // 非降级提示（如主线程组装耗时）如实附在成功回执后，不改变结论。
            note = written.note;
          } else {
            note = '未清理：今日加密快照读回校验未通过（无法解密或缺少任务/附件/模板数据），旧快照仍在本机';
            await _recordAutoBackupFailure('自动备份失败：今日加密快照读回校验未通过', now);
          }
        } catch (e) {
          note = '未清理：今日加密快照写入失败，旧快照仍在本机';
          AppLog.d('[TaskProvider] P1-1 补写加密快照失败：$e');
          await _recordAutoBackupFailure('自动备份失败：$e', now);
        } finally {
          _autoBackupInFlight = false;
        }
      }
    } else if (v && changed) {
      // 保留旧明文 / 普通开启：沿用「尽力补写」路径，不删任何数据。
      // 当日已有快照时不重写，加密从下一份跨日快照开始生效。
      try {
        await _autoBackupIfNeeded();
      } catch (_) {}
    }

    notifyListeners();
    return (
      ok: true,
      purged: snapshotWritten,
      removed: removed,
      snapshotWritten: snapshotWritten,
      note: note,
    );
  }

  /// P1-1（v3.1.7 审计）：当日 `.enc.json` 必须能用**当前口令**解开且明文
  /// 含 `tasks` 段，才算「新防线已就位」。只看文件存在 / 只看信封结构都不够：
  /// 口令变更后写出的空壳或错口令密文同样会通过 `_snapshotFileUsable`。
  ///
  /// P2-1（v3.1.8 审计）：覆盖面也必须校验——旧实现只认 `tasks` 段，于是
  /// 附件被 `trimForExport` 剥离（文件名带 `.noattach`）或用户模板收集失败
  /// 的降级快照同样「校验通过」，随后旧明文被删光，附件/模板不再有任何
  /// 本地副本。现在这两种都视为**不满足覆盖条件**，不删旧明文。
  ///
  /// P3-2（v3.1.8 审计）：解密 + PBKDF2（35 万轮）移到后台 isolate，设置页
  /// 打开加密并选择删除旧明文时不再冻结数秒。
  Future<bool> _verifyEncryptedAutoBackup(DateTime now) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final base = Directory('${dir.path}/backup/auto');
      if (!await base.exists()) return false;
      final stem = _dateKey(now);
      final pass = _autoBackupPass;
      if (pass == null || pass.isEmpty) return false;
      for (final f in base.listSync().whereType<File>()) {
        final n = _autoBackupName(f);
        if (!n.startsWith(stem) ||
            !n.endsWith('.enc.json') ||
            n.contains('.stale.')) {
          continue;
        }
        // P2-1：附件被剥离的快照不覆盖旧明文中的附件，不能作为「新防线已就位」。
        if (n.contains('.noattach')) continue;
        if (!await _snapshotFileUsable(f, n)) continue;
        final raw = await f.readAsString();
        if (!isEncryptedEnvelope(raw)) continue;
        final decoded = await decodeEncryptedSnapshotOffMainThread(raw, pass);
        // P2-1：任务 + 用户模板两段都必须存在（附件已由文件名后缀保证未被
        // 剥离），缺一即「覆盖降级」，不删旧明文。
        if (decoded != null &&
            decoded['tasks'] is List &&
            decoded['user_templates'] is List) {
          return true;
        }
      }
    } catch (e) {
      AppLog.d('[TaskProvider] 加密快照读回校验失败：$e');
    }
    return false;
  }

  // ===== P0-3：日历农历 / 节气展示 =====
  /// 日历月视图每格是否显示农历日与节气 / 传统节日。默认 true——v2.7.0 已支持
  /// 「农历重复」录入，但日历页不显示农历会形成认知断层（设了农历任务却找不到
  /// 对应阳历位置）。转换由 `package:lunar` 纯 Dart 离线完成，零联网。
  bool _calendarLunar = true;
  bool get calendarLunar => _calendarLunar;
  Future<void> setCalendarLunar(bool v) async {
    if (v == _calendarLunar) return;
    _calendarLunar = v;
    notifyListeners();
    await _persistSettings();
  }

  // ===== P1-2：无操作自动锁定（应用锁增强）=====
  /// 解锁后无操作多久自动重新上锁，单位秒。0 = 永不（仅依赖「回到前台」锁定）。
  /// 可选值：0 / 30 / 60 / 300。仅在应用锁开启（AppLockProvider.appLockEnabled）时生效。
  static const String _kAppLockIdleSeconds = 'app_lock_idle_seconds';
  int _appLockIdleSeconds = 0;
  int get appLockIdleSeconds => _appLockIdleSeconds;
  /// 解析为 Duration；<=0 视为「永不」（返回 null）。
  Duration? get appLockIdleDuration =>
      _appLockIdleSeconds <= 0 ? null : Duration(seconds: _appLockIdleSeconds);
  Future<void> setAppLockIdleSeconds(int seconds) async {
    if (seconds == _appLockIdleSeconds) return;
    _appLockIdleSeconds = seconds;
    notifyListeners();
    await _persistSettings();
  }

  // ===== P1-13：全局标签管理 =====

  /// 已归档标签名集合（JSON 数组持久化）。归档后首页筛选不可见，但数据保留。
  Set<String> _archivedTags = {};
  Set<String> get archivedTags => Set.unmodifiable(_archivedTags);

  /// 归档标签：标记为不可见但保留数据。返回是否实际变更（含落盘结果）。
  ///
  /// P3-4（v3.0.8 审计）：**删掉无条件的全表 `_persist()`**——归档只改
  /// [_archivedTags]（走 [_persistTagArchive] 写 SharedPreferences），不碰任务表
  /// （同段注释自述「任务表改动（rename/merge/delete 会触发）才走 `_persist()`」，
  /// 但实现每次都调）：旧实现每次归档/取消归档都触发一次全量 replaceTasks +
  /// 小组件刷新（大库上纯写放大）；安全模式下 `_persist()` 恒 false 会误报
  /// 「安全模式下更改不会保存」（归档其实已写进 prefs、重启仍在，提示与事实相反）；
  /// 正常模式下任务表写入失败也会把「已保存」报成失败。现只写 prefs，prefs 失败
  /// 才如实返回 false。测试 `v307_audit_fix_test.dart` 的「archiveTag 失败 false」
  /// 断言同步改口径（见该测试注释）。
  ///
  /// N9（v3.0.9 审计）：prefs 写失败时**回滚内存**——旧实现 notifyListeners 已把
  /// 「已归档」显示出来，写盘失败却不回滚：界面显示已归档、重启回退；且失败走
  /// 通用提示「继续其它操作会自动一并保存」，对纯 prefs 态不成立（归档集合不
  /// 经过任务表 `_persist()`，没有任何后续写入会把它带回来）。
  Future<bool> archiveTag(String name) async {
    if (!_archivedTags.add(name)) return true;
    notifyListeners(); // 乐观刷新：归档筛选即时生效
    final ok = await _persistTagArchive();
    if (!ok) {
      _archivedTags.remove(name);
      notifyListeners();
    }
    return ok;
  }

  /// 取消归档：重新在首页筛选中可见。同 [archiveTag] 口径（只写 prefs，
  /// 失败回滚内存——N9，v3.0.9 审计）。
  Future<bool> unarchiveTag(String name) async {
    if (!_archivedTags.remove(name)) return true;
    notifyListeners(); // 乐观刷新：取消归档筛选即时生效
    final ok = await _persistTagArchive();
    if (!ok) {
      _archivedTags.add(name);
      notifyListeners();
    }
    return ok;
  }

  /// 重命名标签：全库替换所有任务上的 [oldName] 为 [newName]，并持久化。
  /// 重命名后旧标签不再存在，新标签自动加入筛选。
  ///
  /// P2-23：原实现循环内逐条 `updateTask`，每条都会 notifyListeners + 全量落库，
  /// 500 条任务的标签重命名 = 501 次全量序列化。现改为循环内只改内存
  /// （[`_applyTaskUpdate`] 不 notify / 不落库），循环后统一 notify + 落库一次。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（无实际变更 = true 无操作）。
  ///
  /// P3-5（v3.1.0 审计）：归档集合迁移消费落盘结果——N9 只修了
  /// archiveTag/unarchiveTag，同族的 rename/merge/delete 仍把 `_persistTagArchive`
  /// 的 bool 丢掉：prefs 写失败时任务表的标签已改、归档集合却回退，重启后
  /// 「标签名变了、归档态还是旧的」。改动前留快照，失败回滚并返回 false。
  Future<bool> renameTag(String oldName, String newName) async {
    if (oldName == newName || newName.trim().isEmpty) return true;
    final trimmed = newName.trim();
    final auxSnapshot = _snapshotPauseExplicitUnskipsAux();
    var changed = false;
    for (final t in _tasks) {
      if (t.tags.contains(oldName)) {
        final newTags = t.tags.map((e) => e == oldName ? trimmed : e).toList();
        if (_applyTaskUpdate(t.copyWith(tags: newTags))) changed = true;
      }
    }
    final archivedSnapshot = Set<String>.of(_archivedTags);
    // 归档状态迁移：旧标签已归档 → 新标签继承归档状态
    if (_archivedTags.remove(oldName)) {
      _archivedTags.add(trimmed);
    }
    var ok = true;
    if (changed) {
      notifyListeners();
      // P3-1（v3.3.8 审计）：辅助状态后置落盘 + 失败回滚。
      ok = await _persistWithPauseAux(auxSnapshot);
    }
    final okArchive = await _persistTagArchive();
    if (!okArchive) {
      _archivedTags
        ..clear()
        ..addAll(archivedSnapshot);
      notifyListeners();
      return false;
    }
    return ok;
  }

  /// 合并标签：把 [source] 标签的所有任务改为 [target] 标签，然后删除 [source]。
  /// P2-23：任务改写走「逐条改内存 + 单次落库」，消除 N 倍写放大。
  ///
  /// P3-6（v3.1.0 审计）：返回 `(changed, batchId, saved)`——任务改写收编进
  /// [batchUpdateAs]（改前快照 + 定向撤销日志 + 单次落库），UI 据此挂 10 秒
  /// 撤销横幅（[undoMergeTags]）；合并前由调用方弹确认（显示影响条数）。
  /// U-10（v3.1.2 审计）：batchId == 0 = 无可撤销变更（0 条任务受影响且
  /// source 未归档，未登记撤销条目）——UI 不得对 batchId 0 弹撤销横幅。
  ///
  /// P3-5（v3.1.0 审计）：归档集合迁移消费落盘结果、失败回滚（同 [renameTag]）。
  Future<(int, int, bool)> mergeTags(String source, String target) async {
    if (source == target) return (0, 0, true);
    final archivedSnapshot = Set<String>.of(_archivedTags);
    // 先快照命中列表再改写：batchUpdateAs 内部同样按 id 回查，两步一致。
    final ids = _tasks
        .where((t) => t.tags.contains(source))
        .map((t) => t.id)
        .toList();
    var batchId = 0;
    var changed = 0;
    var okTasks = true;
    if (ids.isNotEmpty) {
      (batchId, changed, okTasks) = await batchUpdateAs(ids, (t) {
        final newTags = <String>[];
        for (final e in t.tags) {
          if (e == source) {
            if (!newTags.contains(target)) newTags.add(target);
          } else {
            if (!newTags.contains(e)) newTags.add(e);
          }
        }
        return t.copyWith(tags: newTags);
      });
    }
    // 归档集合迁移：source 已归档 → target 继承归档状态。
    final sourceWasArchived = _archivedTags.remove(source);
    if (sourceWasArchived) _archivedTags.add(target);
    final okArchive = await _persistTagArchive();
    if (!okArchive) {
      _archivedTags
        ..clear()
        ..addAll(archivedSnapshot);
      notifyListeners();
      return (changed, batchId, false);
    }
    // P3-6：登记合并撤销条目（归档集合还原信息）。任务部分无改动时
    // batchId 为 0（batchUpdateAs 早退未分配），这里补分配一个仅供归档还原。
    if (changed > 0 || sourceWasArchived) {
      final undoId = batchId == 0 ? _nextBatchId++ : batchId;
      _mergeUndoLog[undoId] = _MergeUndoEntry(
        source: source,
        target: target,
        sourceWasArchived: sourceWasArchived,
      );
      _trimUndoLog(_mergeUndoLog);
      if (batchId == 0) batchId = undoId;
      notifyListeners(); // 归档集合变化通知筛选刷新（与 archiveTag 同口径）
    }
    return (changed, batchId, okTasks && okArchive);
  }

  /// P3-6（v3.1.0 审计）：撤销一次标签合并——按 [mergeTags] 返回的 batchId
  /// 定向还原：任务 tags 复用 [undoBatchEdit] 的快照，归档集合迁移一并还原。
  Future<({bool applied, bool saved})> undoMergeTags(int batchId) async {
    final entry = _mergeUndoLog.remove(batchId);
    if (entry == null) return (applied: false, saved: false);
    final taskResult = await undoBatchEdit(batchId);
    // 归档集合还原：target 撤销继承，source 回归（若原本归档）。
    var archiveChanged = false;
    final archivedSnapshot = Set<String>.of(_archivedTags);
    if (entry.sourceWasArchived) {
      if (_archivedTags.remove(entry.target)) archiveChanged = true;
      if (_archivedTags.add(entry.source)) archiveChanged = true;
    }
    var okArchive = true;
    if (archiveChanged) {
      okArchive = await _persistTagArchive();
      if (!okArchive) {
        _archivedTags
          ..clear()
          ..addAll(archivedSnapshot);
      }
    }
    if (taskResult.applied || archiveChanged) notifyListeners();
    return (
      applied: entry.sourceWasArchived ? true : taskResult.applied,
      saved: taskResult.saved && okArchive,
    );
  }

  /// P2-2（v3.0.7 审计）：返回落盘是否成功（无实际变更 = true 无操作）。
  ///
  /// P3-5（v3.1.0 审计）：归档集合消费落盘结果、失败回滚（同 [renameTag]）。
  Future<bool> deleteTag(String name) async {
    final auxSnapshot = _snapshotPauseExplicitUnskipsAux();
    var changed = false;
    for (final t in _tasks) {
      if (t.tags.contains(name)) {
        final newTags = t.tags.where((e) => e != name).toList();
        if (_applyTaskUpdate(t.copyWith(tags: newTags))) changed = true;
      }
    }
    final archivedSnapshot = Set<String>.of(_archivedTags);
    _archivedTags.remove(name);
    var ok = true;
    if (changed) {
      notifyListeners();
      // P3-1（v3.3.8 审计）：辅助状态后置落盘 + 失败回滚。
      ok = await _persistWithPauseAux(auxSnapshot);
    }
    final okArchive = await _persistTagArchive();
    if (!okArchive) {
      _archivedTags
        ..clear()
        ..addAll(archivedSnapshot);
      notifyListeners();
      return false;
    }
    return ok;
  }

  /// 某标签下的任务数（含所有状态）。
  int tagTaskCount(String name) =>
      _tasks.where((t) => t.tags.contains(name)).length;

  /// 某标签的任务完成率（0.0~1.0，无任务时返回 0.0）。
  double tagCompletionRate(String name) {
    final matched = _tasks.where((t) => t.tags.contains(name)).toList();
    if (matched.isEmpty) return 0.0;
    return matched.where((t) => t.status == TaskStatus.done).length / matched.length;
  }

  /// 获取所有标签（首页筛选用，排除已归档）。
  List<String> get allTags {
    final seen = <String>{};
    final out = <String>[];
    for (final t in _tasks) {
      for (final tag in t.tags) {
        if (tag.isNotEmpty && !_archivedTags.contains(tag) && seen.add(tag)) {
          out.add(tag);
        }
      }
    }
    return out;
  }

  /// 获取所有标签（含已归档，仅管理页使用）。
  List<String> get allTagsIncludingArchived {
    final seen = <String>{};
    final out = <String>[];
    for (final t in _tasks) {
      for (final tag in t.tags) {
        if (tag.isNotEmpty && seen.add(tag)) out.add(tag);
      }
    }
    return out;
  }

  /// 仅持久化归档标签集合（写入 SharedPreferences JSON 数组）。
  /// 归档态写 SharedPreferences（P3-4，v3.0.8 审计：改为返回落盘结果——
  /// 归档/取消归档是纯 prefs 操作，失败必须如实上报，调用方（tag_manage_screen）
  /// 据此提示，不再被任务表写失败冒名）。
  Future<bool> _persistTagArchive() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_archivedTags.isEmpty) {
        await prefs.remove(_kArchivedTags);
      } else {
        await prefs.setStringList(_kArchivedTags, _archivedTags.toList());
      }
      return true;
    } catch (e) {
      AppLog.d('[TaskProvider] 归档标签写 prefs 失败：$e');
      return false;
    }
  }

  /// P2-2（v3.1.4 审计）：快照数据源是否**三侧健康**。
  ///
  /// 主流程在三个 Provider 都 load 之后才触发自动备份，而习惯 / 专注加载
  /// 失败时会把 `_habits` / `_sessions` 清空并置 `dbLoadFailed=true`；旧实现
  /// 只看任务侧 `_dbLoadFailed`，于是照样把空习惯 / 空专注写进当日快照，
  /// 用户日后从这份「正常快照」恢复会清空习惯与专注历史。单例未注册时
  /// （测试 / 极早期的调用）视为健康，不改变既有旁路行为。
  bool get snapshotSourcesHealthy =>
      !_dbLoadFailed &&
      _tasksLoadedFromDb &&
      (HabitProvider.instanceOrNull?.dbLoadFailed != true) &&
      (FocusProvider.instanceOrNull?.dbLoadFailed != true);

  /// P3-3（v3.1.4 审计）：跨天回调与 resumed 都会触发备份，需互斥去重。
  bool _autoBackupInFlight = false;

  /// 跨日首启时生成当日滚动快照；今天已有快照则跳过。失败静默（仅记录 _lastAutoBackupError）。
  Future<void> _autoBackupIfNeeded() async {
    if (!_autoBackupEnabled) return;
    // P1-2 / P2-2（v3.1.3 / v3.1.4 审计）：只读保护期一律不写快照。
    // 三侧任一处于安全模式时，内存集是空 / 示例数据，写出去会污染当日
    // 唯一一份滚动快照（且同日存在性检查会锁死这一天，事后无法修正）。
    if (!snapshotSourcesHealthy) {
      AppLog.d('[TaskProvider] 数据源未就绪（安全模式或尚未读库）：跳过当日自动备份');
      return;
    }
    if (_autoBackupInFlight) return;
    _autoBackupInFlight = true;
    try {
      final now = DateTime.now();
      final todayKey = _dateKey(now);
      if (_lastAutoBackupDate != null &&
          _dateKey(_lastAutoBackupDate!) == todayKey) {
        // P3-2（v3.1.4 审计）：prefs 里的「今天已备」只是意图，不是事实。
        // 快照被文件管理器删除 / 系统清理 / 换成 .tmp 残片后，旧实现直接
        // 早退，设置页说「最近成功」、恢复面板却「暂无本地快照」。这里
        // 校验文件真实存在（且不是 partial 废快照），不存在则清掉日期补备。
        final day = await _autoBackupOfDayExists(now);
        if (day.exists) {
          // P3-2（v3.1.6 审计）：命中文件顺便同步「不含附件」事实，
          // 不再依赖错误串里是否含「剥离附件」。
          _lastAutoBackupNoAttach = day.stripped;
          // P3-1a（v3.1.8 审计）：旧格式错误（无日期键）永远不会过期；
          // 既然今日快照确实存在，就清掉这条残留，避免首页横幅长期挂旧错误。
          if (_lastAutoBackupError != null &&
              _lastAutoBackupErrorDate == null) {
            await _clearAutoBackupError();
          }
          return;
        }
        _lastAutoBackupNoAttach = false;
        _lastAutoBackupDate = null;
        final stalePrefs = await SharedPreferences.getInstance();
        await stalePrefs.remove(_kLastAutoBackup);
      }
      try {
        // 新P2-1（v2.9.7 审计）：_writeAutoBackup 返回剥离提示（null = 正常）。
        // 成功落盘后以返回值覆盖错误栏——有剥离时设置页显示 warning，无则清空。
        // P3-7（v3.1.5 审计）：返回值区分「本次真的写了」与「当日已有快照早退」——
        // 后者必须保留此前持久化的警告，不能顺手清空。
        final written = await _writeAutoBackup(now);
        _lastAutoBackupDate = DateTime(now.year, now.month, now.day);
        // P2-17：落盘最近成功日期，避免重启重复写当日快照 / 同日双形态并存。
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_kLastAutoBackup, todayKey);
        if (!written.existing) {
          // P3-2（v3.1.9 审计）：这里仍把 note 记入 `_lastAutoBackupError`——
          // 「在主线程完成组装」已被 [_isAutoBackupWarningNote] 判为 warning，
          // `autoBackupHasFailure` 因此为 false，**不会**进首页横幅；它只作为
          // 设置页副标题的一条如实提示（保留可观测性）。
          // 本条目真正需要修的是 purge 判据：`setAutoBackupEncrypt` 曾把这条
          // warning 当成覆盖降级，永久阻止「删除旧明文」。
          final problem = written.note;
          _lastAutoBackupError = problem;
          _lastAutoBackupErrorDate = problem == null ? null : todayKey;
          if (problem == null) {
            await prefs.remove(_kLastAutoBackupError);
            await prefs.remove(_kLastAutoBackupErrorDate);
          } else {
            await prefs.setString(_kLastAutoBackupError, problem);
            await prefs.setString(_kLastAutoBackupErrorDate, todayKey);
          }
        }
      } catch (e, s) {
        // P1-1（v3.1.7 审计）：失败留痕收口到 _recordAutoBackupFailure，
        // 与「先写后删」补写失败共用同一份内存 + 日期 + 持久化口径。
        AppLog.d('自动备份失败：$e\n$s');
        await _recordAutoBackupFailure('自动备份失败：$e', now);
      }
      notifyListeners();
    } finally {
      _autoBackupInFlight = false;
    }
  }

  /// P1-1（v3.1.7 审计）：自动备份失败留痕的单一真源（内存 + 日期 + prefs）。
  /// P2-1 修订判定基准后，这里的日期必须是**今天**才会触发首页横幅。
  Future<void> _recordAutoBackupFailure(String message, DateTime now) async {
    _lastAutoBackupError = message;
    _lastAutoBackupErrorDate = _dateKey(now);
    AppLog.d(message);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kLastAutoBackupError, message);
      await prefs.setString(_kLastAutoBackupErrorDate, _dateKey(now));
    } catch (_) {
      // 持久化失败不影响主流程（内存态仍展示）。
    }
  }

  /// P3-1a（v3.1.8 审计）：确认当日快照已就位后清掉残留错误留痕（内存 +
  /// prefs 的 error / 日期两键）。旧格式错误只有 error 没有日期键，
  /// [lastAutoBackupErrorIsStale] 恒 false，升级用户可能长期看到假横幅；
  /// 补写成功、日常快照确认存在两条路径都调用本方法收口。
  Future<void> _clearAutoBackupError() async {
    _lastAutoBackupError = null;
    _lastAutoBackupErrorDate = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kLastAutoBackupError);
      await prefs.remove(_kLastAutoBackupErrorDate);
    } catch (_) {}
    notifyListeners();
  }

  /// 供 [main] 在所有 Provider（FocusProvider / HabitProvider）加载完成后显式触发一次
  /// 跨日快照。必须在单例注册之后调用，否则快照内 focus_sessions / 习惯打卡会因
  /// [FocusProvider.instanceOrNull] / [HabitProvider.instanceOrNull] 尚未就绪而恒为空（P0-2）。
  Future<void> triggerAutoBackup() async {
    // P2-2（v3.1.4 审计）：健康检查统一收在 [_autoBackupIfNeeded]，这里不再
    // 只查任务侧（习惯 / 专注故障同样不得产出快照）。跨天 / resumed / 开关
    // 切换 / 启动四条入口共用本方法，靠 _autoBackupInFlight + 日期早退去重。
    await _autoBackupIfNeeded();
  }

  /// 把当前全部数据（任务 + 回收站 + 偏好 + 专注 + 习惯 + 打卡）写入当日滚动快照。
  /// 文件名 backup/auto/YYYY-MM-DD.json（开启加密时为 .enc.json），复用
  /// [backupData] + 其余 Provider 的导出；用 DataIo 原子写（.tmp + rename）
  /// 避免写入中途打断导致快照损坏。
  ///
  /// L-08：手动备份可以选口令加密，而自动快照此前**恒为明文**，与产品「加密备份」
  /// 的口径不一致（root / 取证 / MDM 场景可直接还原全部隐私数据，用户却无从感知）。
  /// 现在按 [autoBackupEncrypt] 走同一套 AES-GCM 信封。口令缺失时**显式失败**并
  /// 把原因展示在设置页，绝不静默降级为明文（沿用 P0-1 的「不降级」原则）。
  ///
  /// 新P2-1（v2.9.7 审计）：返回 String? 提示（null = 正常无剥离）。此前自动
  /// 快照不接 `trimForExport`——附件累计（base64 内联）超 32MB 时快照仍落盘
  /// 成功，等用户真正需要还原时却被导入端 32MB 硬限拒绝（「写得出去、取不
  /// 回来」），本地滚动备份可能连续多日**静默失效**。现与手动备份同口径：
  /// 落盘前剥离超限附件，并把剥离事实经返回值记入 `_lastAutoBackupError`
  /// 展示在设置页。
  ///
  /// 新P3-3（v2.9.7 审计）：加密快照按**密文尺寸**预算——base64 承载密文约
  /// 1.33× 膨胀，明文预算 = 上限 × 3/4 再减 1MB；附件剥离后仍超预算的极端
  /// 场景（元数据本身超大）直接跳过本日快照并如实记录，绝不写「取不回来」
  /// 的废快照。
  /// P3-7（v3.1.4 审计）：组装全量快照 payload——自动备份与「恢复前快照」
  /// **共用**（单一真源）。
  ///
  /// 与 v3.1.3 的差别：这里只产出**不含 attachments 的基础 payload** 与附件
  /// 的「路径清单」，不再在主 isolate 里读二进制 / base64 / trimForExport。
  /// 那些重活与 indent JSON、AES 一起由 [buildSnapshotBodyOffMainThread]
  /// 在后台 isolate 内一次完成——大附件库首启与恢复进度层的帧冻结由此解除。
  Future<SnapshotAssembly> _buildSnapshotPayload(DateTime now) async {
    final focus = FocusProvider.instanceOrNull;
    final habit = HabitProvider.instanceOrNull;
    // P3-4（v3.1.5 审计）：组装阶段仍在主 isolate —— Task / Habit 等模型不是
    // 可跨 isolate 发送的类型，硬搬会退化成「序列化两次」。折中做法：把
    // 四段重活（任务表 / 模板枚举 / 附件目录规划 / 偏好收集）之间各让出一帧，
    // 首启白屏与恢复进度层不再是一次不可中断的长任务；真正的字节级重活
    // （附件读取 / base64 / trim / indent JSON / AES）仍全部在后台 isolate。
    await Future<void>.delayed(Duration.zero);
    // U-1（v3.3.7 审计）：确保快照 payload 写入准确的 `appVersion`（自动快照与恢复前快照同源）。
    await AppVersion.resolve();
    final base = backupData(includeTrash: true);
    // N5（v3.0.9 审计）：消费模板收集失败信号——旧实现 exportAllForBackup
    // 吞错返回空列表：快照里 user_templates 恒空且用户不知情（换机后才发觉
    // 模板没进备份）。失败记入设置页可见的错误栏（warning 性质）。
    final tplExport = await UserTemplateStore.exportAllForBackup();
    await Future<void>.delayed(Duration.zero);
    final plan = await AttachmentService.planBlobSources(
        <Task>[..._tasks, ..._trash]);
    await Future<void>.delayed(Duration.zero);
    final prefsJson = await collectAppPrefs();
    final payload = <String, dynamic>{
      'version': 3,
      'app': '有条',
      'schemaVersion': 1, // 自动备份标记（区别于手动导出的纯任务备份）
      'generatedAt': now.toIso8601String(),
      ...base,
      'focus_sessions': focus?.sessionsJson ?? [],
      ...habit?.backupData() ?? {'habits': [], 'check_ins': []},
      // 纳入 App 级偏好（外观/锁/专注/免打扰/通用开关），换机后体验更完整。
      // 排除系统生物特征、更新检查状态、运行中的计时器（见 prefs_backup.dart）。
      'prefs': prefsJson,
      // P0-1：附件二进制在后台 isolate 内按 [SnapshotAssembly.sources]
      // 读取并内联（base64），此处只完成轻量路径规划。
      // M2（v3.0.8 审计）：用户自定义模板纳入自动快照。
      'user_templates': tplExport.templates,
    };
    return (
      payload: payload,
      sources: plan.sources,
      preSkipped: plan.skipped,
      tplCollectFailed: tplExport.failed,
    );
  }

  /// [force] = true 时跳过「当日已有快照」早退，供 P1-1「先写后删」在
  /// 当日明文快照还在时就先产出一份 `.enc.json`（两者文件名不同，不冲突）。
  ///
  /// P3-2（v3.1.9 审计）：返回值把「降级」与「提示」拆成两个字段。
  /// 旧实现只用 `note != null` 表达三种语义不同的情况——「附件被剥离 /
  /// 模板缺失 / 超限」是**数据覆盖降级**（绝不能删旧明文），而「本次在主线程
  /// 完成组装」数据完整、只是耗时。调用方统一按 `note != null` 处理，于是在
  /// 发生过 isolate 回退的设备上，「开启加密 → 删除旧明文」被永久无谓阻止，
  /// 回执还反过来暗示数据不完整。
  /// - [degraded] = true：快照未覆盖全部数据，禁止据此删除旧明文 / 推进「今天已备」；
  /// - `note != null && !degraded`：仅提示（耗时较长），不影响任何后续动作。
  ///   注意这条提示仍会记入 `_lastAutoBackupError` 以便设置页副标题如实展示，
  ///   但它被 `_isAutoBackupWarningNote` 判为 warning，不会进首页失败横幅。
  Future<({bool existing, String? note, bool degraded})> _writeAutoBackup(
      DateTime now, {bool force = false}) async {
    // P1-2（v3.1.3 审计）：同日已有任一形态的快照就不再覆盖。`_lastAutoBackupDate`
    // 只能挡住「本次进程记得写过」的情况；冷启动 / 手工改过 prefs / 安全模式
    // 下该值为 null，旧实现会用空任务集覆盖当天滚动快照中的一份有效数据。
    // P3-7（v3.1.4 审计）：判定提到**组装之前**——跳过路径连附件路径规划
    // 都不必做，更不必白跑一次序列化 / AES。
    if (!force) {
      final day = await _autoBackupOfDayExists(now);
      if (day.exists) {
        AppLog.d('[TaskProvider] 当日已存在自动快照，跳过覆盖：${_dateKey(now)}');
        _lastAutoBackupDate = DateTime(now.year, now.month, now.day);
        _lastAutoBackupNoAttach = day.stripped;
        final sp = await SharedPreferences.getInstance();
        await sp.setString(_kLastAutoBackup, _dateKey(now));
        // P3-7（v3.1.5 审计）：早退 = 本次没写新快照，调用方必须保留既有警告。
        return (existing: true, note: null, degraded: false);
      }
    }
    // P3-5（v3.1.5 审计）：加密已开但口令读不出来时**先失败**，不进组装。
    // 旧实现把「加密但缺口令」一路拖到最后：后台 isolate 抛
    // BackupEncryptException → 回退同步 → 主线程重新读全部附件、base64、trim
    // 后再次抛错，每次冷启动 / resumed / 跨天都要重复一次数百 MB 的重活。
    _assertAutoBackupEncryptReady();
    final asm = await _buildSnapshotPayload(now);
    // 新P3-3：加密路径的明文预算（3/4 上限 − 1MB 信封与估算余量）。
    final budget = _autoBackupEncrypt
        ? (DataIo.maxExportPayloadBytes * 3 ~/ 4) - (1 << 20)
        : DataIo.maxExportPayloadBytes;
    // P3-3 / P3-7（v3.1.3 / v3.1.4 审计）：附件读取、base64、trimForExport、
    // 体积预算、indent JSON 与 AES/PBKDF2 合并在**一次**后台 isolate 里完成。
    // 「要求加密但无口令」时 buildBackupPayload 抛 BackupEncryptException，
    // 此处不捕获，交由 _autoBackupIfNeeded 记入错误提示（不静默降级为明文）。
    // P3-5（v3.1.5 审计）：记录本次是否发生了「回退主 isolate」，如实告知用户。
    final fallbacksBefore = buildSnapshotMainIsolateFallbacks;
    final encoded = await buildSnapshotBodyOffMainThread(
        asm.payload,
        asm.sources,
        asm.preSkipped,
        _autoBackupEncrypt,
        _autoBackupPass,
        budget);
    final usedMainIsolate = buildSnapshotMainIsolateFallbacks != fallbacksBefore;
    if (encoded.oversize) {
      // 附件已剥离仍超限：元数据本身超大（理论极端）。跳过本日快照并
      // 如实记录——写出去的任何东西都会在还原时被导入端拒绝。
      _lastAutoBackupError =
          '自动备份已跳过：数据体积超过还原上限（附件已剥离仍超限）';
      AppLog.d(_lastAutoBackupError!);
      notifyListeners();
      return (existing: false, note: _lastAutoBackupError, degraded: true);
    }
    final body = encoded.body;
    final attachmentsStripped = encoded.stripped;
    final tplCollectFailed = asm.tplCollectFailed;
    // P3-2（v3.1.3 审计）：自动快照与恢复前快照同口径——附件被剥离时把事实
    // 写进文件名，恢复面板才能如实标注「不含附件」。后缀次序固定为
    // [.noattach][.enc].json，保证 endsWith('.enc.json') 判定恒成立。
    final noAttachMark = attachmentsStripped ? '.noattach' : '';
    final suffix = '$noAttachMark${_autoBackupEncrypt ? '.enc' : ''}.json';
    final rel = 'backup/auto/${_dateKey(now)}$suffix';
    await DataIo.saveToAppDocs(rel, body);
    // P3-2（v3.1.6 审计）：本次真实落盘的形态才是「不含附件」标注的真源。
    _lastAutoBackupNoAttach = attachmentsStripped;
    _rotateAutoBackups();
    if (attachmentsStripped) {
      // 新P2-1：剥离事实不静默——记入设置页可见的错误栏（warning 性质：
      // 任务/习惯/专注数据完整，仅附件被剥离）。
      _lastAutoBackupError = '自动备份已剥离附件（数据体积超限），任务/习惯/专注数据完整';
      AppLog.d(_lastAutoBackupError!);
      notifyListeners();
      return (existing: false, note: _lastAutoBackupError, degraded: true);
    }
    // N5（v3.0.9 审计）：模板收集失败同样不静默（优先级低于附件剥离，
    // 故放在其后独立分支）——快照本身有效，仅缺用户模板段。
    if (tplCollectFailed) {
      _lastAutoBackupError = '自动备份未包含用户模板（模板目录读取失败）';
      AppLog.d(_lastAutoBackupError!);
      notifyListeners();
      return (existing: false, note: _lastAutoBackupError, degraded: true);
    }
    // P3-5（v3.1.5 审计）：后台 isolate 不可用、本次在主线程完成组装时如实
    // 记录一条提示（不夸大：数据完整，只是耗时）。
    // P3-2（v3.1.9 审计）：这是**提示**不是降级——数据完整，不能据此阻止
    // 「删除旧明文」，也不该进「自动备份失败」横幅。
    if (usedMainIsolate) {
      final warning = '本次快照在主线程完成组装（后台 isolate 不可用），数据完整但耗时较长';
      AppLog.d(warning);
      return (existing: false, note: warning, degraded: false);
    }
    return (existing: false, note: null, degraded: false);
  }

  /// P3-5（v3.1.5 审计）：加密已开而口令读不出来时立即失败，绝不进入组装。
  /// 与 [buildBackupPayload] 的 P0-1「不静默降级明文」同一口径，只是把失败
  /// 时机从「跑完所有重活之后」提前到「一行判断」。
  void _assertAutoBackupEncryptReady() {
    if (!_autoBackupEncrypt) return;
    final pass = _autoBackupPass;
    if (pass == null || pass.isEmpty) {
      throw const BackupEncryptException(
          '自动备份已开启口令加密，但本机读不到加密口令。请到「设置 → 备份与恢复」重新设置口令，或关闭自动备份加密。');
    }
  }

  /// P1-2（v3.1.3 审计）：当日滚动快照是否已存在（明文 / 加密 / 含 .noattach
  /// 四种形态任一即算）。`.stale.` 是换口令后不可解的旧信封，不算有效快照。
  ///
  /// P3-3（v3.1.5 审计）：只按「文件名 + 存在性」判定会把 0 字节 / 被文件
  /// 管理器改坏 / 只写了一半的当日 `.json` 当成「今天已备份」，当天不再补备，
  /// 设置页却显示「最近快照：今天」。现在逐个做轻量完整性校验（体积阈值 +
  /// 能否解析 / 是否加密信封 + 是否含 `tasks` 段），不可用的改名 `.stale`
  /// 后允许重写——既修复当天，也不再让它出现在恢复列表里。
  /// P3-2（v3.1.6 审计）：返回命中快照的「是否不含附件」标记，供设置页
  /// 副标题从**真实文件名**推导，不再靠错误串猜。[markStale] = false 时
  /// 只读扫描（load 期间不做文件改名副作用）。
  Future<({bool exists, bool stripped})> _autoBackupOfDayExists(
    DateTime now, {
    bool markStale = true,
  }) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final base = Directory('${dir.path}/backup/auto');
      if (!await base.exists()) return (exists: false, stripped: false);
      final stem = _dateKey(now);
      for (final f in base.listSync().whereType<File>()) {
        final n = _autoBackupName(f);
        if (!n.startsWith(stem) ||
            !n.endsWith('.json') ||
            n.contains('.stale.')) {
          continue;
        }
        if (await _snapshotFileUsable(f, n)) {
          return (exists: true, stripped: n.contains('.noattach'));
        }
        if (!markStale) continue;
        AppLog.d('[TaskProvider] 当日快照不可用（0 字节 / 损坏 / 尾部截断），'
            '允许重写：${f.path}');
        try {
          await f.rename('${f.path}.stale');
        } catch (e) {
          AppLog.d('[TaskProvider] 标记废快照失败（不影响重写）：$e');
        }
      }
      return (exists: false, stripped: false);
    } catch (e) {
      AppLog.d('[TaskProvider] 检查当日快照失败（按不存在处理）：$e');
      return (exists: false, stripped: false);
    }
  }

  /// P3-2（v3.1.6 审计）：冷启动回读「最近快照日期」时，同步恢复该快照的
  /// `.noattach` 事实。旧版写的 .noattach 快照 / 错误键丢失 / 重启后都不会
  /// 再带「不含附件」标注，用户恢复后才发现附件不在。
  Future<void> _refreshLastAutoBackupMeta() async {
    final d = _lastAutoBackupDate;
    if (d == null) return;
    final info = await _autoBackupOfDayExists(d, markStale: false);
    if (info.exists) _lastAutoBackupNoAttach = info.stripped;
  }

  /// P3-3（v3.1.5 审计）：快照文件是否**可还原**的轻量校验。
  ///
  /// 判据：体积 ≥ [_kMinSnapshotBytes]；加密备份看信封是否可解析；明文备份
  /// 看能否解析出含 `tasks` 列表的 JSON。为避免在启动路径上把几十 MB 的快照
  /// 整个读进内存并 jsonDecode（那本身又是一次冻结），>1MB 的文件只读文件头
  /// 做「含 `tasks` 键」判定——0 字节 / 截断 / 非法文本都会在此被拦下。
  static const int _kMinSnapshotBytes = 256;
  static const int _kSnapshotProbeBytes = 16 * 1024;

  /// P3-1（v3.1.6 审计）：>1MB 快照的**头 + 尾**完整性纯函数（可单测）。
  ///
  /// 旧实现只读前 16KB：明文看 `"tasks"`、加密看 `encrypted/kdf/aead`，
  /// 文件被截断一半、密文 `ct` 被置空、JSON 尾部丢失都照样判「今天已备份」，
  /// 当天不再补备，直到用户真正恢复时才失败。
  /// 加密信封由 `JsonEncoder.withIndent` 生成，最后一个字段必为 `ct`，
  /// 因此尾部形态可判定「ct 非空且字符串正确闭合」；明文 JSON 必须闭合。
  @visibleForTesting
  static bool snapshotLargeFileLooksComplete({
    required String head,
    required String tail,
    required bool encrypted,
  }) {
    final h = head.trimLeft();
    final t = tail.trimRight();
    if (!h.startsWith('{')) return false;
    if (encrypted) {
      if (!h.contains('"encrypted"') ||
          !h.contains('"kdf"') ||
          !h.contains('"aead"') ||
          !h.contains('"tag"')) {
        return false;
      }
      // 尾部须为「≥16 个 base64 字符 + 引号 + (可选空白) + 右花括号」：
      // 空 ct 是 `""}`，截断的密文没有收尾引号 / 花括号，均不匹配。
      return RegExp(r'[A-Za-z0-9+/=]{16,}"\s*\}$').hasMatch(t);
    }
    return h.contains('"tasks"') && t.endsWith('}');
  }

  Future<bool> _snapshotFileUsable(File f, String name) async {
    try {
      final len = await f.length();
      if (len < _kMinSnapshotBytes) return false;
      final encrypted = name.endsWith('.enc.json');
      if (len <= 1024 * 1024) {
        final raw = await f.readAsString();
        if (encrypted || isEncryptedEnvelope(raw)) {
          if (!isEncryptedEnvelope(raw)) return false;
          // P3-1：小文件同样校验信封**内容**，不能只验「是不是 Map」。
          // `ct: ""` / 缺 tag 的空壳信封过去会被判可用。
          final map = jsonDecode(raw);
          if (map is! Map) return false;
          final ct = map['ct'];
          final aead = map['aead'];
          return ct is String &&
              ct.isNotEmpty &&
              aead is Map &&
              aead['tag'] is String &&
              (aead['tag'] as String).isNotEmpty;
        }
        final map = jsonDecode(raw);
        return map is Map && map['tasks'] is List;
      }
      final raf = await f.open();
      try {
        final head = utf8.decode(await raf.read(_kSnapshotProbeBytes),
            allowMalformed: true);
        final tailLen = (len - _kSnapshotProbeBytes) > _kSnapshotProbeBytes
            ? _kSnapshotProbeBytes
            : (len - _kSnapshotProbeBytes);
        await raf.setPosition(len - tailLen);
        final tail =
            utf8.decode(await raf.read(tailLen), allowMalformed: true);
        // 文件名不带 .enc 但正文是信封时也要按信封判据校验，
        // 避免「改扩展名」的旧文件被明文规则放过。
        final looksEncrypted = encrypted ||
            head.trimLeft().startsWith('{') &&
                head.contains('"encrypted"') &&
                head.contains('"kdf"');
        return snapshotLargeFileLooksComplete(
            head: head, tail: tail, encrypted: looksEncrypted);
      } finally {
        await raf.close();
      }
    } catch (e) {
      AppLog.d('[TaskProvider] 快照完整性校验失败（按不可用处理）：$e');
      return false;
    }
  }

  /// A1（v3.1.1 功能增强）：恢复前自动快照——真正覆盖前把当前全量状态写入
  /// `backup/pre-restore/pre-restore-YYYYMMDD-HHMMSS.json(.enc.json)`，
  /// 与自动快照**同构**（同一 payload 组装 + 可加密），滚动保留 3 份。
  ///
  /// - 失败**不阻断恢复**（返回 false，调用方在结果里如实提示「本次恢复
  ///   不可回滚」），但绝不静默：日志留痕。
  /// - 与自动快照同口径的尺寸预检：写出去取不回来的废快照绝不落盘。
  /// - 「恢复成功后保留 7 天」由保留 3 份的滚动策略自然覆盖（每次恢复前
  ///   都会生成新快照，3 份内必然含最近一次的回滚点）。
  Future<bool> writePreRestoreSnapshot() async {
    // P2-3 / P2-2（v3.1.4 审计）：任务 DB 加载失败时 `_tasks` 保留构造器的
    // 7 条内置示例（catch 分支只置标志、不清空）；旧实现照样用这份内存生成
    // 「恢复前」回滚点，用户反复尝试恢复时 3 份真实回滚点被示例快照轮流
    // 挤掉，事后从它们还原会把示例数据写回库。习惯 / 专注侧故障同理会
    // 产出空数据的假回滚点。数据源不可信时直接返回 false（调用方如实提示
    // 「本次恢复不可回滚」），绝不写 pre-restore 目录。
    if (!snapshotSourcesHealthy) {
      AppLog.d('[TaskProvider] 数据源未就绪：跳过恢复前快照（避免示例/空数据回滚点）');
      return false;
    }
    try {
      final now = DateTime.now();
      // P3-2（v3.1.2 审计）：附件被剥离的回滚点必须标注（文件名 .noattach），
      // 否则用户回滚后任务仍挂着已不存在的附件引用。
      // P3-7（v3.1.4 审计）：与自动快照共用后台组装 + 编码入口。
      // P3-5（v3.1.5 审计）：加密但缺口令时在组装前直接失败，不再空跑重活。
      _assertAutoBackupEncryptReady();
      final asm = await _buildSnapshotPayload(now);
      final budget = _autoBackupEncrypt
          ? (DataIo.maxExportPayloadBytes * 3 ~/ 4) - (1 << 20)
          : DataIo.maxExportPayloadBytes;
      final encoded = await buildSnapshotBodyOffMainThread(
          asm.payload,
          asm.sources,
          asm.preSkipped,
          _autoBackupEncrypt,
          _autoBackupPass,
          budget);
      if (encoded.oversize) {
        AppLog.d('[TaskProvider] 恢复前快照跳过：数据体积超过还原上限');
        return false;
      }
      final attachmentsStripped = encoded.stripped;
      final body = encoded.body;
      // 后缀次序固定为 [.noattach][.enc].json——保证 endsWith('.enc.json')
      // 的加密判定与列表解析在两种标记组合下都成立。
      final noAttachMark = attachmentsStripped ? '.noattach' : '';
      final suffix = '$noAttachMark${_autoBackupEncrypt ? '.enc' : ''}.json';
      final p = (int n) => n.toString().padLeft(2, '0');
      final name = 'pre-restore-'
          '${now.year}${p(now.month)}${p(now.day)}-'
          '${p(now.hour)}${p(now.minute)}${p(now.second)}$suffix';
      await DataIo.saveToAppDocs('backup/pre-restore/$name', body);
      await _rotatePreRestoreSnapshots();
      return true;
    } catch (e) {
      AppLog.d('[TaskProvider] 恢复前快照失败（继续恢复，本次不可回滚）：$e');
      return false;
    }
  }

  /// A1：恢复前快照滚动保留 3 份（backup/pre-restore/），只认 .json，
  /// 按文件名（含时间戳）字典序 = 时间序。失败静默，不阻断恢复主流程。
  Future<void> _rotatePreRestoreSnapshots() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final base = Directory('${dir.path}/backup/pre-restore');
      if (!await base.exists()) return;
      final all = base.listSync().whereType<File>().toList();
      // P3-5（v3.1.9 审计）：原子写残片（`.tmp.<hex>`）此前只在 auto 目录被
      // 清理，pre-restore 只过滤 `.json`，失败写盘留下的残片（可能含完整明文
      // 快照与附件 base64）永久堆积且用户不可见。与 `_rotateAutoBackups` 同口径：
      // 非 `.json` 一律视为废片删除。
      for (final f in all) {
        if (!f.path.endsWith('.json')) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      final files =
          all.where((f) => f.path.endsWith('.json')).toList();
      files.sort((a, b) => _autoBackupName(a).compareTo(_autoBackupName(b)));
      final excess = files.length - 3;
      for (var i = 0; i < excess; i++) {
        try {
          await files[i].delete();
        } catch (_) {
          // 单文件删除失败不影响其余
        }
      }
    } catch (e) {
      AppLog.d('恢复前快照清理失败（忽略）：$e');
    }
  }

  /// 滚动保留：仅保留最近 7 份当日快照（backup/auto/ 目录），删除更早的。
  /// 明文（YYYY-MM-DD.json）与加密（YYYY-MM-DD.enc.json）快照一并计入，
  /// 排序用文件名前缀的日期串（YYYY-MM-DD 字典序=时间序），与扩展名无关。
  /// 失败静默，不阻断主流程。
  Future<void> _rotateAutoBackups() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final base = Directory('${dir.path}/backup/auto');
      if (!await base.exists()) return;
      final all = base.listSync().whereType<File>().toList();
      // P2-18：原子写中断留下的 .tmp / .bak 残片（含附件 base64，可达数十 MB）
      // 此前既不参与滚动清理、也不展示给用户，属于「看不到也删不掉」的永久泄漏。
      // 这里无条件清理（只认 .json 为有效快照）。
      for (final f in all) {
        if (!f.path.endsWith('.json')) {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      final files = all.where((f) => f.path.endsWith('.json')).toList();
      // 旧→新：按文件名（含日期）比较，'.' < '-'，故 .enc.json 与 .json 同日排序稳定。
      files.sort((a, b) => _autoBackupName(a).compareTo(_autoBackupName(b)));
      // 保留最新 7 份，其余删除
      final excess = files.length - 7;
      if (excess > 0) {
        for (var i = 0; i < excess; i++) {
          try {
            await files[i].delete();
          } catch (_) {
            // 单文件删除失败不影响其余
          }
        }
      }
    } catch (e) {
      AppLog.d('滚动快照清理失败（忽略）：$e');
    }
  }

  /// 取快照文件名（不含目录），用于排序。
  static String _autoBackupName(File f) =>
      f.path.split(RegExp(r'[\\/]')).last;

  /// 列出本地自动备份快照（新→旧），供「备份与恢复」面板还原。
  /// 每项含 date(DateTime)、file(File) 与 encrypted 标记（L-08）。
  ///
  /// A1（v3.1.1 功能增强）：一并列出「恢复前快照」（backup/pre-restore/，
  /// 文件名 pre-restore-YYYYMMDD-HHMMSS[.enc].json），面板内以「恢复前」
  /// 标签展示、可一键还原（走与自动快照同一套解析 / 校验 / 恢复流程）。
  Future<List<AutoBackupEntry>> listAutoBackups() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final out = <AutoBackupEntry>[];
      // —— 自动快照（backup/auto/）——
      final base = Directory('${dir.path}/backup/auto');
      if (await base.exists()) {
        final files = base
            .listSync()
            .whereType<File>()
            // P2-4：`*.stale.enc.json` 是换口令后已不可解的旧口令快照标记，
            // 不再出现在恢复面板（滚动保留会按日期自然淘汰）。
            .where((f) =>
                f.path.endsWith('.json') &&
                !_autoBackupName(f).contains('.stale.'))
            .toList();
        files.sort((a, b) => _autoBackupName(b).compareTo(_autoBackupName(a))); // 新→旧
        for (final f in files) {
          final name = _autoBackupName(f);
          // 文件名形如 YYYY-MM-DD[.noattach][.enc].json（P3-2：自动快照也
          // 携带附件剥离标记，与 pre-restore 分支同款解析顺序）。
          final encrypted = name.endsWith('.enc.json');
          var key = encrypted
              ? name.substring(0, name.length - '.enc.json'.length)
              : name.substring(0, name.length - '.json'.length);
          final stripped = key.endsWith('.noattach');
          if (stripped) {
            key = key.substring(0, key.length - '.noattach'.length);
          }
          final parts = key.split('-');
          if (parts.length == 3) {
            final y = int.tryParse(parts[0]);
            final m = int.tryParse(parts[1]);
            final d = int.tryParse(parts[2]);
            if (y != null && m != null && d != null) {
              out.add(AutoBackupEntry(
                date: DateTime(y, m, d),
                file: f,
                encrypted: encrypted,
                attachmentsStripped: stripped,
              ));
            }
          }
        }
      }
      // —— 恢复前快照（backup/pre-restore/）——
      final preDir = Directory('${dir.path}/backup/pre-restore');
      if (await preDir.exists()) {
        final preFiles = preDir
            .listSync()
            .whereType<File>()
            // P3-3（v3.1.2 审计）：stale（换口令后已不可解）同样不出现在面板，
            // 与 backup/auto 口径一致——否则旧口令加密回滚点仍以「已加密」
            // 正常列出，点进去只能失败。
            .where((f) =>
                f.path.endsWith('.json') &&
                !_autoBackupName(f).contains('.stale.'))
            .toList();
        preFiles.sort(
            (a, b) => _autoBackupName(b).compareTo(_autoBackupName(a))); // 新→旧
        for (final f in preFiles) {
          final name = _autoBackupName(f);
          final encrypted = name.endsWith('.enc.json');
          var stem = encrypted
              ? name.substring(
                  0, name.length - '.enc.json'.length)
              : name.substring(0, name.length - '.json'.length);
          // P3-2（v3.1.2 审计）：附件剥离标记（.noattach）不参与时间戳解析，
          // 摘出后透传给面板副标题如实标注。
          final stripped = stem.endsWith('.noattach');
          if (stripped) {
            stem = stem.substring(0, stem.length - '.noattach'.length);
          }
          // pre-restore-YYYYMMDD-HHMMSS
          final m = RegExp(r'^pre-restore-(\d{8})-(\d{6})$').firstMatch(stem);
          if (m == null) continue;
          final y = int.tryParse(m.group(1)!.substring(0, 4));
          final mo = int.tryParse(m.group(1)!.substring(4, 6));
          final d = int.tryParse(m.group(1)!.substring(6, 8));
          final hh = int.tryParse(m.group(2)!.substring(0, 2));
          final mi = int.tryParse(m.group(2)!.substring(2, 4));
          final ss = int.tryParse(m.group(2)!.substring(4, 6));
          if (y == null ||
              mo == null ||
              d == null ||
              hh == null ||
              mi == null ||
              ss == null) {
            continue;
          }
          out.add(AutoBackupEntry(
            date: DateTime(y, mo, d, hh, mi, ss),
            file: f,
            encrypted: encrypted,
            preRestore: true,
            attachmentsStripped: stripped,
          ));
        }
      }
      // 混排后仍按时间新→旧（两类文件名前缀不同，不能直接按文件名互比）。
      out.sort((a, b) => b.date.compareTo(a.date));
      return out;
    } catch (e) {
      AppLog.d('列出自动备份失败：$e');
      return const [];
    }
  }

  /// 把日期格式化为 YYYY-MM-DD（本地时区）。
  static String _dateKey(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  // ===== 回收站自动清理（保留天数）=====
  /// 回收站条目超过该天数后，在每日 00:00 的原生重置接收器 + App 启动时兜底清理。
  /// -1 表示「永不自动清理」（回收站仅手动管理）。可选 7 / 30 / 90 / -1。
  static const List<int> trashRetentionOptions = [7, 30, 90, -1];
  int _trashRetentionDays = 30;
  int get trashRetentionDays => _trashRetentionDays;

  /// P3-20（v3.0.0 审计）：保留期值域归一（load 白名单 + 写入侧共用的唯一口径）。
  /// ≤0 → -1（永不清理）；正天数原样保留（自定义天数语义自洽）。
  static int _normalizeTrashRetention(int v) => v <= 0 ? -1 : v;
  /// 人类可读的保留期文案（含「永不」）。
  /// P3-20（v3.0.0 审计）：判据统一为 `<= 0`（与清理/扫描两侧同口径）。
  String get trashRetentionLabel {
    return _trashRetentionDays <= 0 ? '永不' : '$_trashRetentionDays 天';
  }
  Future<void> setTrashRetentionDays(int v) async {
    // P3-20（v3.0.0 审计）：写入侧归一——≤0 一律收口为 -1（永不），杜绝
    // 「0 = cutoff=now 清空回收站」的危险语义经任何入口写盘。
    v = _normalizeTrashRetention(v);
    if (v == _trashRetentionDays) return;
    _trashRetentionDays = v;
    notifyListeners();
    await _persistSettings();
    // 立即按新规则清理一次（仅影响内存中的回收站，落盘在 _persist）。
    await _cleanupTrashIfNeeded(persist: true);
    _syncTrashExpireNotice(); // P1-12：保留期变更后重排预告通知
  }

  /// 按当前保留期移除过期的回收站条目；[persist]=true 时变更会落 SQLite。
  /// 返回是否发生了实际清理。被 load() 兜底与 setTrashRetentionDays 调用。
  ///
  /// P3-5（v3.0.8 审计）：附件目录清理移到落盘成功**之后**——旧实现先删文件、
  /// `_persist()` 连结果都不看（fire-and-forget）：DB 失败后条目重启复活、附件
  /// 已物理删除，用户完全无感知（「引用还在、文件已没」的半删除态）。
  Future<bool> _cleanupTrashIfNeeded({bool persist = false}) async {
    // P3-20（v3.0.0 审计）：门槛从 `< 0` 收紧为 `<= 0`——「≤0 = 永不清理」
    // 与体检侧（DataHealthService.scan 的 `> 0`）同口径。旧判据下「0」会执行
    // 清理且 cutoff=now，把回收站全部条目判超期清空（0 仅可经手改备份写入，
    // UI 值域只有 7/30/90/-1）；归一后 0 与负值同等安全。
    if (_trashRetentionDays <= 0) return false; // 永不自动清理
    // P3-3（v3.0.3 审计）：到期判定三处口径统一为 **date-only**（本处 /
    // [trashRemainingDays] 的预告口径 / MidnightResetReceiver.cleanupTrashSqlite），
    // 并在双端注释中固化。统一判据：dateOnly(deletedAt) <= today − N，即
    // 「删除日起整保留 N 天」，于「删除日 + N」当天 00:00（原生午夜重置）或
    // 该日首次触发本方法的时机（打开 App / 改保留期）清理。旧实现此处用
    // 「精确时刻」（now − N 天），与 Kotlin 的「date-only 严格小于」在删除时刻
    // 上相差至多约 1 天——同一条目在 App 内打开已判过期、午夜路径却还保留
    // （或反之）。trashRemainingDays == 1 ⇔ 明天 00:00 删除（与预告一致）。
    final now = DateTime.now();
    // P3-2（v3.0.4 审计）：**构造器日历减法**替代 subtract(Duration)——
    // DateTime(y, m, d - N) 按日历字段进位/借位，不经时长运算；DST 切换日的
    // ±1h 会把「date-only 边界」推到 23:00 / 次日 01:00，与 Kotlin 侧（v3.0.3
    // P3-2 已 UTC 化的 dayDiff）再度分叉。中国无夏令时，国内零感知；自定义
    // IANA 时区（提醒时区设置）指向 DST 地区时三端口径才会一致。
    // _trashRetentionDays 此处必 > 0（≤0 已在上方早退），无 day - 0 语义问题。
    final cutoff = DateTime(now.year, now.month, now.day - _trashRetentionDays);
    final before = _trash.length;
    bool expiredEntry(Task t) {
      final d = t.deletedAt;
      if (d == null) return false; // 无删除时间视为新近，保留
      final dd = DateTime(d.year, d.month, d.day);
      return !dd.isAfter(cutoff); // date-only 比较：deletedDate <= cutoff
    }

    // P2-13：回收站到期自动清理此前只 removeWhere，不删附件目录
    // （对比 permanentDelete / clearTrash 都有 AttachmentService.removeDir），
    // 导致 attachments/<taskId>/ 成孤儿目录持续占空间，也与「到期即销毁」的隐私预期不符。
    final expired = _trash.where(expiredEntry).toList();
    _trash.removeWhere(expiredEntry);
    // 通知撤销不设落盘门控（撤通知无害，且过期条目本就不该再响）。
    for (final t in expired) {
      NotificationService.instance.cancel(t.id);
      NotificationService.instance.cancelRepeatReminder(t.id);
    }
    final removed = _trash.length != before;
    if (removed && persist) {
      // P1-3（v3.1.3 审计）：清理只写任务表。保留期由 setTrashRetentionDays
      // 显式写偏好；load() 内的兜底清理更不该顺带把偏好全量重写。
      final ok = await _persistTasksOnly();
      // P3-5（v3.0.8 审计）：文件删除移到落盘成功之后（见方法注释）。
      if (ok) {
        for (final t in expired) {
          AttachmentService.removeDir(t.id);
        }
        // N-P3-10（v3.2.1 审计）：到期清理同样是不可逆删除，必须剪掉 MIT 里的
        // 对应 id——旧实现只覆盖 permanentDelete / clearTrash，这条路径漏了。
        _pruneMitIds(expired.map((t) => t.id));
      } else {
        // N10（v3.0.9 审计）：落盘失败**回滚内存**——旧实现 removeWhere 已
        // 生效、通知已撤、文件保留，但条目重启复活且全程无提示（与同文件
        // _removeManyAs / addTasksForTemplateApply 的失败回滚纪律不一致）。
        // 回滚到清理前状态并刷新；撤销的通知无需补排——任务提醒唯一重排
        // _rescheduleAllActive 只覆盖 _tasks（回收站条目不挂提醒，撤销本是
        // 安全空操作），下次到期清理 / 午夜路径会重试。
        _trash.addAll(expired);
        notifyListeners();
      }
    }
    return removed;
  }

  // ===== P1-12：回收站过期预告 =====

  /// 某条回收站任务的剩余保留天数。
  /// P3-3（v3.0.3 审计）口径固化（三处统一为 date-only，与
  /// [_cleanupTrashIfNeeded] / 原生 MidnightResetReceiver.cleanupTrashSqlite 一致）：
  /// remaining = N − elapsed。remaining == 1 ⇔「明天 00:00 被原生午夜重置删除」
  /// （[trashExpiringTomorrow] 同判）；remaining == 0 ⇔ 删除日 + N 当天，正常
  /// 路径下已先于展示被 [_cleanupTrashIfNeeded] 清理。负数 = 已过期（理论上
  /// 不应出现在列表中）。-1（永不清理）统一返回 99999。
  int trashRemainingDays(Task t) {
    if (_trashRetentionDays <= 0) return 99999; // P3-20（v3.0.0 审计）：≤0=永不
    if (t.deletedAt == null) return _trashRetentionDays; // 无删除时间视为新近
    final deletedDate = DateTime(t.deletedAt!.year, t.deletedAt!.month, t.deletedAt!.day);
    final today = DateTime.now();
    final todayDate = DateTime(today.year, today.month, today.day);
    // P3-2（v3.0.4 审计）：**UTC 日历差**替代本地 difference().inDays——两端
    // date-only 各构 UTC 时间戳后取整天数差，恒为精确日历日；本地时区下
    // difference 是绝对时长，DST 切换日 ±1h 会让截断除法偏差 1 天（与
    // _cleanupTrashIfNeeded 的日历减法口径分叉）。
    final elapsed = calendarDaysBetween(deletedDate, todayDate);
    return _trashRetentionDays - elapsed;
  }

  /// 将于明天 00:00 被永久删除的任务列表（trashRemainingDays == 1）。
  List<Task> get trashExpiringTomorrow =>
      _trash.where((t) => trashRemainingDays(t) == 1).toList();

  /// N 天内将被删除的回收站任务数量（含今天到期、明天到期……）。
  int trashExpiringCountWithin(int days) =>
      _trash.where((t) {
        final r = trashRemainingDays(t);
        return r >= 0 && r <= days;
      }).length;

  /// 同步「回收站过期预告」通知：有将于明天删除的任务则调度聚合预告，否则取消。
  /// 为 fire-and-forget（由 [_cleanupTrashIfNeeded] / [load] 触发，无需等待）。
  void _syncTrashExpireNotice() {
    final expiring = trashExpiringTomorrow;
    NotificationService.instance.scheduleTrashExpireNotice(expiring).catchError((_) {});
  }

  // ===== T3-4（v2.9.2 功能增强）：数据体检 =====

  /// 扫描常态数据健康问题（委托 [DataHealthService] 纯函数；附件实体存在性
  /// 由本方法做文件 IO 后传入，保持纯函数零 IO）。
  Future<DataHealthReport> scanDataHealth() async {
    final (keys, uncertain) = await _collectExistingAttachmentKeys();
    return DataHealthService.scan(
      tasks: _tasks,
      trash: _trash,
      existingAttachmentKeys: keys,
      uncertainAttachmentKeys: uncertain,
      trashRetentionDays: _trashRetentionDays,
    );
  }

  /// 收集本机附件私有目录实际存在的实体 key（`taskId/fileName`）。
  /// 单任务附件数上限 20、整体量级有限，逐个 existsSync 可接受。
  ///
  /// P2-13（v2.9.9 审计）：返回**两组** key——`existing` 为确认存在的实体；
  /// `uncertain` 为探测时抛异常（路径非法 / 权限等）的引用。旧实现把异常一律
  /// 按「文件不存在」处理，修复会把本可用的引用当失效剔除；现异常与「真缺失」
  /// 分离：uncertain 的引用既不报「失效」也不参与剔除（异常不参与判定）。
  Future<(Set<String>, Set<String>)> _collectExistingAttachmentKeys() async {
    final keys = <String>{};
    final uncertain = <String>{};
    for (final t in [..._tasks, ..._trash]) {
      if (t.attachments.isEmpty) continue;
      for (final a in t.attachments) {
        final key = '${t.id}/${a.fileName}';
        try {
          final f = await AttachmentService.fileFor(t.id, a);
          if (f.existsSync()) {
            keys.add(key);
          }
          // else：fileFor 成功但实体不存在 = **确认缺失**——不进 keys、也不进
          // uncertain，scan/修复按「失效」处理（P2-13 豁免的只是探测异常，
          // 绝不豁免确认缺失，否则失效引用将永远无法被报出与清理）。
        } catch (_) {
          // P2-13：探测异常 ≠ 文件缺失。该引用不报「失效」、不被修复剔除，
          // 交由用户在任务详情里自行确认（宁可漏报不可误删）。
          uncertain.add(key);
        }
      }
    }
    return (keys, uncertain);
  }

  /// 修复体检报告中的问题。
  ///
  /// [includeStaleTrash]=false（默认）：只执行**可逆**修复——
  /// 1. 重复任务 → 组内除锚点外移入回收站（软删，可反悔）；
  /// 2. 空白子任务 → 从任务的 `subtasks` 剔除空白项；
  /// 3. 失效附件引用 → 从任务的 `attachments` 剔除失效条目（探测异常的引用
  ///    不参与判定，见 [_collectExistingAttachmentKeys]）。
  /// 动手前仍会尝试写一份自动快照兜底（失败不阻断——软删本身可反悔）。
  ///
  /// [includeStaleTrash]=true：**只**执行 4. 超期回收站 → 彻底删除（含附件
  /// 目录与通知，与 permanentDelete 同径，**不可逆**）。
  /// P2-12（v2.9.9 审计）：执行前**必须**拿到一份完整自动快照——`_writeAutoBackup`
  /// 体积超限时返回错误串而非抛异常，旧实现不看返回值也不看异常，快照缺失时
  /// 仍然永久删除、无还原依据。现在：快照抛异常或返回非 null 提示（剥离 / 跳过）
  /// 一律视为「无还原依据」，直接抛 [StateError] 拒绝执行不可逆分支，由 UI
  /// 如实提示。
  ///
  /// P1-5（v2.9.9 审计）：不可逆删除从「一键修复」拆出——必须由 UI 显式传
  /// [includeStaleTrash]=true 并先行二次确认，不再与可逆修复混在一次点击里。
  ///
  /// P2-1（v3.0.0 审计）：旧实现把「可逆修复」（步骤 1–3）与「不可逆删除」
  /// （步骤 4）并列在同一函数里，仅步骤 4 受门控——purge 路径会连带把重复
  /// 任务软删、字段剔除（二次确认框未披露的**未告知数据变更**），且返回值把
  /// 两类合计、UI 显示「已彻底删除 N 条」谎报。现在两条路径**互斥**：
  /// purge 只跑步骤 4；返回值分列 `(permanentDeleted, reversibleFixed)`，
  /// UI 按实际执行的路径取数。
  ///
  /// P3-11（v2.9.9 审计）：返回值 = 实际处置的**任务条数**（重复组按移入回收站
  /// 的条数计，不再一组只计 1）；旧实现 `relatedIds.isEmpty` 分支不可达（扫描层
  /// 必然填充），已并入空组守卫。
  /// P3-6（v3.0.8 审计）：返回值补 `saved`（统一落盘结果）——旧实现可逆分支
  /// 末尾 `_persist()` fire-and-forget、purge 分支同样不看结果：「已彻底删除
  /// N 条 / 已修复 N 项」可能不实（DB 异常时重启全部回退）。调用方
  /// （settings_screen 数据体检）据此追加「未保存」提示。
  Future<({int permanentDeleted, int reversibleFixed, bool saved})>
      fixDataHealthIssues(
    DataHealthReport report, {
    bool includeStaleTrash = false,
  }) async {
    if (report.isHealthy) {
      return (permanentDeleted: 0, reversibleFixed: 0, saved: true);
    }
    if (includeStaleTrash) {
      // P2-12：不可逆分支的前置门——快照必须完整成功。
      var backupOk = false;
      try {
        // P3-7（v3.1.5 审计）：返回值改为 record（existing / note / degraded）。
        // P3-2（v3.1.9 审计）：判据从「note == null」改为「未降级」——「在主线程
        // 组装」的提示不影响快照完整性，不该阻止不可逆删除。
        final written = await _writeAutoBackup(DateTime.now());
        backupOk = !written.degraded;
      } catch (_) {
        backupOk = false;
      }
      if (!backupOk) {
        throw StateError(
            '修复前自动快照未成功（加密口令缺失或体积超限），'
            '为避免不可恢复的数据丢失已中止「彻底删除」。请先在'
            '「备份到文件」手动备份，或关闭加密后再试');
      }
      // P2-1（v3.0.0 审计）：purge 路径**只**执行超期回收站彻底删除——
      // 重复任务软删 / 空白子项与失效附件剔除属「可逆修复」，超出
      // 「彻底清理超期回收站」按钮的语义，不再连带触发。
      var permanent = 0;
      for (final issue in report.issues) {
        if (issue.type != DataHealthIssueType.staleTrash) continue;
        if (_trash.indexWhere((x) => x.id == issue.taskId) < 0) continue;
        // P3-6（v3.0.8 审计）：按 permanentDelete 的真实返回值计数——旧实现
        // 无条件 permanent++，不在回收站的条目也被计入「已彻底删除」。
        if (await permanentDelete(issue.taskId)) permanent++;
      }
      notifyListeners();
      final ok = await _persist();
      _syncTrashExpireNotice();
      return (permanentDeleted: permanent, reversibleFixed: 0, saved: ok);
    }
    // 可逆修复：快照尽力而为（软删可反悔），失败不阻断。
    try {
      await _writeAutoBackup(DateTime.now());
    } catch (_) {
      // 修复前快照失败不阻断：修复动作本身可反悔（重复任务软删），
      // 快照链路异常已由 lastAutoBackupError 呈现。
    }
    var fixed = 0;
    final (keys, uncertain) = await _collectExistingAttachmentKeys();

    // 1) 重复任务：组内除锚点外全部移入回收站。
    //    P3-11：按实际移入条数计数（一组 N-1 条就计 N-1）。
    for (final issue in report.issues) {
      if (issue.type != DataHealthIssueType.duplicateTask) continue;
      if (issue.relatedIds.isEmpty) continue;
      // P2-2（v3.0.7 审计）：deleteTasksAs 异步化，同 await。
      // P3-6（v3.0.8 审计）：按真实软删条数计数——deleteTasksAs 返回
      // (batchId, batch)，batch 为实际移入回收站的条目（落盘失败已整批
      // 回滚 → 空 batch 计 0）；旧实现按报告条数 unconditional 累加会多计。
      final (_, batch) = await deleteTasksAs(issue.relatedIds);
      fixed += batch.length;
    }

    // 2) 空白子任务 / 3) 失效附件引用：按任务改列表。
    //    注意 _applyTaskUpdate 只作用于活动列表（回收站任务查不到会返回 false），
    //    因此回收站里的任务直接以 copyWith 写回 _trash 后统一 _persist。
    final auxSnapshot = _snapshotPauseExplicitUnskipsAux();
    for (final issue in report.issues) {
      final isSub = issue.type == DataHealthIssueType.emptySubtask;
      final isAtt = issue.type == DataHealthIssueType.missingAttachment;
      // N-P3-3（v3.2.1 审计）：起止时间非法同样按任务就地修复。
      final isRange = issue.type == DataHealthIssueType.invalidTimeRange;
      if (!isSub && !isAtt && !isRange) continue;
      Task? t;
      final i = _tasks.indexWhere((x) => x.id == issue.taskId);
      var inTrash = false;
      if (i >= 0) {
        t = _tasks[i];
      } else {
        final j = _trash.indexWhere((x) => x.id == issue.taskId);
        if (j >= 0) {
          t = _trash[j];
          inTrash = true;
        }
      }
      if (t == null) continue; // 已被前面的步骤（如重复软删）处理掉
      var changed = false;
      var next = t;
      if (isSub) {
        final cleaned = DataHealthService.dropEmptySubtasks(t.subtasks);
        if (cleaned.length != t.subtasks.length) {
          next = next.copyWith(subtasks: cleaned);
          changed = true;
        }
      }
      if (isAtt) {
        final cleaned = DataHealthService.dropMissingAttachments(
            next.attachments, next.id, keys,
            uncertainKeys: uncertain);
        if (cleaned.length != next.attachments.length) {
          next = next.copyWith(attachments: cleaned);
          changed = true;
        }
      }
      if (isRange && next.hasInvalidTimeRange) {
        next = DataHealthService.dropInvalidStart(next);
        changed = true;
      }
      if (changed) {
        if (inTrash) {
          final j = _trash.indexWhere((x) => x.id == next.id);
          if (j >= 0) _trash[j] = next;
        } else {
          _applyTaskUpdate(next);
        }
        fixed++;
      }
    }

    // 4) 超期回收站：彻底删除（含附件目录、通知、撤销缓冲作废，同 permanentDelete）。
    //    P2-1（v3.0.0 审计）：已上移到 purge 独立分支——可逆路径**不再**包含
    //    不可逆删除，两条路径彻底互斥。
    notifyListeners();
    // P3-1（v3.3.8 审计）：辅助状态后置落盘 + 失败回滚（同 updateTask 口径）。
    final ok = await _persistWithPauseAux(auxSnapshot); // P3-6（v3.0.8 审计）：await 并透传结果
    _syncTrashExpireNotice();
    return (permanentDeleted: 0, reversibleFixed: fixed, saved: ok);
  }

  // ===== 通知总开关 =====
  bool _notificationsEnabled = true;
  bool get notificationsEnabled => _notificationsEnabled;
  Future<void> setNotificationsEnabled(bool v) async {
    _notificationsEnabled = v;
    NotificationService.instance.enabled = v;
    if (v) {
      // P2-10：打开开关时重新请求通知权限（若之前被拒可再次弹窗）。
      // 此前未 await 也不看返回值：用户首启拒绝后界面仍显示「已开启」，
      // 而所有提醒静默失效，只有点「发送测试通知」才会发现。
      final granted = await NotificationService.instance.requestPermission();
      if (granted != null) _lastNotificationPermissionDenied = !granted;
      // 重新调度所有「未完成且未过期」的截止提醒 + 每日提醒，应用新状态
      _rescheduleAllActive();
      // L25（v3.0.8 审计）：固定时刻提醒（简报 ×2 / 习惯挽留 / 回收站预告）同
      // 步重排——它们也是「一次性闹钟」，cancelAll 之后不会自己回来（见
      // [onFixedTimeRemindersReschedule] 注释）。15 分钟守护周期内还会补挂习惯。
      onFixedTimeRemindersReschedule?.call();
    } else {
      NotificationService.instance.cancelAll();
    }
    notifyListeners();
    await _persistSettings();
  }

  /// P2-10：最近一次查询到的「通知权限被系统拒绝」状态（null = 未查询/平台不支持）。
  /// 设置页据此提示用户去系统设置开启，避免「开关已开但提醒从不响」的静默失效。
  bool? _lastNotificationPermissionDenied;
  bool? get notificationPermissionDenied => _lastNotificationPermissionDenied;

  /// P2-10：主动查询一次通知权限状态并刷新 [notificationPermissionDenied]。
  /// 在 App 回到前台 / 设置页展示时调用（Android 13+ 才有效）。
  Future<void> refreshNotificationPermission() async {
    final r = await NotificationService.instance.checkPermission();
    _lastNotificationPermissionDenied = (r == null) ? null : !r;
    notifyListeners();
  }

  /// 请求通知权限并返回是否授予（设置页「发送测试通知」前调用，
  /// 未授予时引导用户去系统设置开启）。Android 13+ 才需要。
  Future<bool?> requestNotificationPermission() =>
      NotificationService.instance.requestPermission();

  // ===== 声音开关（控制提醒是否响铃）=====
  bool _soundEnabled = true;
  bool get soundEnabled => _soundEnabled;

  // ===== 后台提醒守护（前台服务保活）=====
  bool _backgroundGuard = true;
  bool get backgroundGuardEnabled => _backgroundGuard;

  /// 午夜守护是否已启动（防止 [load] 被重复调用时叠加多个周期定时器 / 生命周期观察者）。
  bool _midnightWatchStarted = false;

  /// P1-1：上一次执行跨天检查时所在的本地日期（yyyy-MM-dd）。
  ///
  /// 跨天判定必须与「列表里是否有内容发生变化」解耦：原实现把简报 / 挽留的一次性
  /// 闹钟重排挂在 [_resetDailyIfNeeded] 的返回值上，而后者只在「恰有已完成且今天是
  /// 循环日的重复任务被重置」时才为 true。用户若**只有一次性任务**（或今天恰好没有
  /// 循环日重复任务），App 后台跨过 00:00 时返回值恒为 false → 不重排 → 次日简报 /
  /// 挽留静默消失。这里改为纯日期比较：只要日边界变了就触发 [onDayChanged]。
  String? _lastResetDay;
  Future<void> setSoundEnabled(bool v) async {
    _soundEnabled = v;
    // P2-6（v3.1.8 审计）：注入通知服务单一真源——习惯 / 简报 / 挽留 / 回收站 /
    // snooze 全部读它，不再硬编码有声。必须在重排**之前**写入，否则本轮挂出的
    // 习惯 / 简报仍用旧声音渠道（签名已纳入 sound，重排会真正下发）。
    NotificationService.soundEnabled = v;
    // 重新调度所有提醒（截止 + 每日），应用新的声音设置
    if (_notificationsEnabled) {
      _rescheduleAllActive();
      // 习惯提醒 / 习惯挽留 / 简报 / 回收站预告也在声音开关范围内（P2-6）。
      onGuardTick?.call();
      onFixedTimeRemindersReschedule?.call();
    }
    notifyListeners();
    await _persistSettings();
  }

  /// 后台提醒守护开关：开启则拉起前台服务（进程常驻），关闭则停止。
  /// ColorOS 等国产 ROM 划掉后台后会速冻第三方 App，前台服务是唯一可靠的保活手段。
  Future<void> setBackgroundGuard(bool v) async {
    if (_backgroundGuard == v) return;
    _backgroundGuard = v;
    if (v) {
      await BackgroundService.instance.start();
    } else {
      await BackgroundService.instance.stop();
    }
    notifyListeners();
    _persistSettings();
  }

  // ===== 持久化（shared_preferences + sqflite）=====
  /// P1-1 / P1-2 / P1-3（v3.1.3 审计）：**只读偏好**，与 SQLite 载入彻底解耦。
  ///
  /// 旧实现把这段读取放在 `load()` 尾部、DB 读取与回收站清理 / 拼音回填之后：
  /// - 自愈或清理触发的 `_persist()` 会先经 `_persistSettings()` 把**构造器默认值**
  ///   写回 prefs（用户的所有开关 / 保留期 / 自动备份加密被静默重置，P1-1）；
  /// - 启动回收站清理用的是默认 30 天，选「永不 / 90 天」的条目被提前销毁
  ///   且不可恢复（P1-3）；
  /// - DB 读取失败时 `rethrow`，整段读取根本不执行，安全模式下内存恒为默认值，
  ///   后续 `_persist()` 又把默认值写成真实设置（P1-2）。
  ///
  /// 现在设为 `load()` 的第一步：任何清理 / 自愈 / 落盘之前设置都已就绪，
  /// 且 DB 失败时设置页仍显示用户真实偏好。只有「有原生副作用」的开关应用
  /// （FLAG_SECURE / 前台服务）留在 `load()` 尾部，与 DB 结果同批生效。
  Future<void> _loadSettings(SharedPreferences prefs) async {
    _notificationsEnabled = prefs.getBool(_kNotify) ?? true;
    _soundEnabled = prefs.getBool(_kSound) ?? true;
    // P2-6（v3.1.8 审计）：与 setSoundEnabled / restore 同源注入通知服务。
    NotificationService.soundEnabled = _soundEnabled;
    _backgroundGuard = prefs.getBool(_kGuard) ?? true;
    _snoozeMinutes = prefs.getInt(_kSnooze) ?? 10;
    _dndEnabled = prefs.getBool(_kDndEnabled) ?? false;
    _dndStartHour = prefs.getInt(_kDndStart) ?? 22;
    _dndEndHour = prefs.getInt(_kDndEnd) ?? 7;
    // P3-20（v3.0.0 审计）：读取侧归一（load 值域白名单）。
    _trashRetentionDays = _normalizeTrashRetention(
        prefs.getInt(_kTrashRetention) ?? 30);
    _focusGoalMinutes = prefs.getInt(_kFocusGoal) ?? 120;
    _weeklyGoalCount = prefs.getInt(_kWeeklyGoal) ?? 0;
    _autoBackupEnabled = prefs.getBool(_kAutoBackup) ?? true;
    // P2-17：恢复最近一次成功快照日期（无记录则回退 null，本次启动会补写）。
    final lastBackup = prefs.getString(_kLastAutoBackup);
    if (lastBackup != null && lastBackup.length >= 10) {
      final y = int.tryParse(lastBackup.substring(0, 4));
      final m = int.tryParse(lastBackup.substring(5, 7));
      final d = int.tryParse(lastBackup.substring(8, 10));
      if (y != null && m != null && d != null) {
        _lastAutoBackupDate = DateTime(y, m, d);
      }
    }
    // P3-7（v3.1.5 审计）：恢复最近一次自动备份的警告（附件已剥离 / 缺模板 /
    // 失败原因）。否则重启后「最近快照：今天」会掩盖「这份快照不含附件」。
    _lastAutoBackupError = prefs.getString(_kLastAutoBackupError);
    // P3-2（v3.1.6 审计）：错误所属日期一起回读；缺键 = 旧版本写入的
    // 无日期错误，保守按「不过期」处理，避免把历史警告无声抹掉。
    _lastAutoBackupErrorDate = prefs.getString(_kLastAutoBackupErrorDate);
    // P3-2：按真实文件名恢复「不含附件」标注（不再靠错误串推断）。
    await _refreshLastAutoBackupMeta();
    _archivedTags = (prefs.getStringList(_kArchivedTags) ?? []).toSet();
    _calendarLunar = prefs.getBool(_kCalendarLunar) ?? true;
    _lockScreenPrivate = prefs.getBool(_kLockScreenPrivate) ?? true;
    NotificationService.lockScreenPrivate = _lockScreenPrivate;
    _screenSecurityEnabled = prefs.getBool(_kScreenSecurity) ?? true;
    _allowExternalLinks = prefs.getBool(_kAllowExternalLinks) ?? false;
    _autoBackupEncrypt = prefs.getBool(_kAutoBackupEncrypt) ?? false;
    // P1-1：口令改从密钥库读取（含旧版明文迁移），不再读 SharedPreferences 明文副本。
    await _loadAutoBackupPass();
    _appLockIdleSeconds = prefs.getInt(_kAppLockIdleSeconds) ?? 0;
    _briefingEveningEnabled = prefs.getBool(_kBriefEveningOn) ?? true;
    _briefingEveningHour = prefs.getInt(_kBriefEveningH) ?? 22;
    _briefingEveningMinute = prefs.getInt(_kBriefEveningM) ?? 0;
    _briefingMorningEnabled = prefs.getBool(_kBriefMorningOn) ?? true;
    _briefingMorningHour = prefs.getInt(_kBriefMorningH) ?? 7;
    _briefingMorningMinute = prefs.getInt(_kBriefMorningM) ?? 30;
    _habitNudgeEnabled = prefs.getBool(_kHabitNudgeOn) ?? true;
    _habitNudgeMinute = prefs.getInt(_kHabitNudgeMin) ?? 23 * 60;
    // A2（v3.1.1 功能增强）：临时静音窗口——过期键顺手清掉。
    final mutedRaw = prefs.getString(_kRemindersMutedUntil);
    if (mutedRaw != null) {
      final parsed = DateTime.tryParse(mutedRaw);
      if (parsed != null && parsed.isAfter(DateTime.now())) {
        _remindersMutedUntil = parsed;
      } else {
        await prefs.remove(_kRemindersMutedUntil);
      }
    }
    NotificationService.remindersMutedUntil = _remindersMutedUntil;
    // U-3（v3.1.2 审计）：冷启动带出未过期的静音窗口到期 Timer。
    _armMuteExpiryTimer();
    await _loadDailyMit(prefs);
    NotificationService.instance.enabled = _notificationsEnabled;
    // P2-2（v3.1.5 审计）：读入设置即代表「内存与 prefs 已一致」，必须把
    // 值签名同步刷新。旧实现不回填签名，于是「外部重写 prefs（恢复备份的
    // applyAppPrefs）+ load()」之后，用户把某项设置改回恢复前的值 → 整组值
    // 与旧签名完全一致 → `_persistSettings` 直接 return，界面显示已改、
    // 重启后弹回恢复值。刷新后这个坑闭合。
    // 所有「外部改写 prefs」的生产路径（`applyAppPrefs` 的两处恢复调用点）
    // 都在改写后紧跟 `load()`，因此只需在此刷新，不必再单开一个作废入口。
    _lastSettingsSignature = jsonEncode(_settingsValues());
    // P3-2（v3.1.5 审计）：设置读取成功，清掉「本会话设置未保存」的脏标记。
    _hasUnsavedSettingsEdits = false;
  }

  /// 启动时调用：从本地读取任务列表与开关设置；首次启动则保留 7 条 mock 并落盘。
  Future<void> load() async {
    // U-1（v3.3.7 审计）：预热版本号缓存，供同步 `backupData()` 写入 `appVersion`。
    unawaited(AppVersion.resolve());
    final prefs = await SharedPreferences.getInstance();
    // P1-1（v3.1.3 审计）：偏好读取必须先于任何清理 / 自愈 / 落盘。
    // `_settingsLoaded` 门闩只在「已进入 load 但尚未读完设置」的窗口内为 false，
    // 默认 true 以兼容「未调用 load() 就直接调 setter」的调用方（含既有测试）。
    _settingsLoaded = false;
    // P1-1（v3.1.4 审计）：进入 load 即先声明「尚未成功读库」。下面任一步
    // 抛错（设置读取 / DB 读取）都会保持 false，_tasks 里的 7 条内置示例
    // 因此永远不被 replaceTasks 写回真实数据库。
    _tasksLoadedFromDb = false;
    try {
      await _loadSettings(prefs);
      _settingsLoadFailed = false;
    } catch (e, s) {
      // P1-1（v3.1.4 审计）：v3.1.3 把设置读取前置到 DB 之前，却没有失败分支。
      // 密钥库 / SharedPreferences 一抛错，load() 在读库前就退出：_dbLoadFailed
      // 仍是 false、内存是 7 条示例、UI 无横幅，用户任意一次操作就把示例写回
      // 真实库；同时口令之后的设置项被默认值覆盖。这里统一降级为只读安全模式：
      // 置标志 + 通知（横幅立即出现）+ 拒绝一切偏好写回，再 rethrow 交给
      // main._safeLoad 按既有语义继续启动。
      _settingsLoadFailed = true;
      _dbLoadFailed = true;
      AppLog.d('[TaskProvider] 设置读取失败，进入只读安全模式（不覆盖真实库）：$e\n$s');
      notifyListeners();
      rethrow;
    } finally {
      _settingsLoaded = true;
    }
    // 确保数据库已打开（首次启动会建表）。内存测试后端无需真实 SQLite，跳过打开。
    final db = LocalDatabase.instance;
    // 快照内置首启示例：下面的 DB 载入会用库内容覆盖 _tasks（clear + addAll），
    // 全新安装（库为空）时必须靠这份快照把 7 条示例预置回去。
    // 历史缺陷：此前没有快照，新用户首启实际看到 0 条示例而非设计的 7 条。
    final builtInSamples = List<Task>.from(_tasks);
    try {
      if (!LocalDatabase.testUseMemory) {
        await db.db;
      }
      // —— 从旧版 SharedPreferences JSON 迁移到 SQLite（仅首次：DB 为空且旧 key 存在）——
      // L9（v3.0.8 审计）：旧 JSON 损坏时 migrate 抛错——此处捕获并保留旧 key
      // （migrate 内部在 replaceTasks 之前中止，不会覆盖写空库），按空库继续启动，
      // 绝不因一份坏 JSON 让 App 起不来；日志留痕便于用户/开发者定位。
      if (await db.tasksEmpty && prefs.getString(_kTasks) != null) {
        try {
          await db.migrateTasksFromPrefs(prefs);
        } catch (e, s) {
          AppLog.d('[TaskProvider] 旧版 SP 数据迁移失败（已保留旧 key）：$e\n$s');
        }
      }
      final loadedTasks = await db.loadTasks();
      final loadedTrash = await db.loadTrash();
      // P2-3（v2.9.6 审计）：整体替换路径同样清空撤销缓冲——备份恢复分支
      // （applyAppPrefs → load()）与启动加载共用此处，覆盖 `_tasks` 前不清，
      // 残留的撤销横幅就可能复活 / 回写恢复前快照（同 [restoreFromJson]）。
      _editUndoLog.clear();
      _deleteUndoLog.clear();
      _mergeUndoLog.clear(); // P3-6（v3.1.0 审计）：合并撤销同样随重载作废
      // P3-1″（v3.3.0 审计）：整库重载 → 跳过撤销凭据全部作废。
      _skippedCompletionUndo.clear();
      _tasks
        ..clear()
        ..addAll(loadedTasks);
      _trash
        ..clear()
        ..addAll(loadedTrash);
      // P3-1（v3.1.4 审计）：与习惯 / 专注侧一致——**在读库成功的同一分支**
      // 立即清零，而不是拖到 load() 最后一行。retryLoad() 复用 load()，清零
      // 之前的回收站清理 / repeatAnchor / 拼音自愈都走 _persistTasksOnly()，
      // 旧实现顶部 `if (_dbLoadFailed) return false` 会把「重试成功那一次」
      // 的自愈全部拒掉（内存改了、库没写，回执却说已解除）。
      _dbLoadFailed = false;
      _tasksLoadedFromDb = true;
      // N-P3-10（v3.2.1 审计）：今日三件悬空 id 的统一收口。
      //
      // v3.2.1 只在 permanentDelete / clearTrash 两条路径清了 MIT；而「回收站
      // 到期清理」有两条路径都不清——Dart 侧 _cleanupTrashIfNeeded 与原生
      // MidnightResetReceiver.cleanupTrashSqlite（Kotlin 只碰 sqlite）。悬空 id
      // 于是可长期驻留，并可能在某次 id 复用后「继承」今日三件位置。
      // 这里在读库成功后按「既不在活动列表、也不在回收站」剪一次：回收站条目
      // 仍可恢复，必须保留其 id（撤销删除后原选择要能自动回来）。
      _pruneUnknownMitIds();
    } catch (e, s) {
      // S13 修复：数据库加载/读取失败 → 进入只读安全模式，禁止后续 [_persist]
      // 用内存态（可能为空）覆盖尚可抢救的坏库。标记后 rethrow，由 main._safeLoad
      // 捕获并允许 App 继续启动（UI 显示安全模式横幅引导导出/修复）。
      _dbLoadFailed = true;
      AppLog.d('[TaskProvider] 数据库加载失败，进入只读安全模式：$e\n$s');
      rethrow;
    }
    final seeded = prefs.getBool(_kSeeded) ?? false;
    if (_tasks.isEmpty && _trash.isEmpty && !seeded) {
      // 全新安装：DB 为空 → 回填内置 7 条示例并落库；置位标志，
      // 避免「从零开始」后重启又被塞回。
      _tasks.addAll(builtInSamples);
      // P1-1（v3.1.3 审计）：首启预置只写任务表，偏好由 setter 显式写。
      // P3-6（v3.1.5 审计）：先看落盘结果再置 `seeded`。旧实现丢弃
      // `_persistTasksOnly()` 的返回值，磁盘满 / DB 忙时示例只在本会话内存里，
      // 下次启动 DB 为空而 `seeded=true` → 用户看到空列表，7 条示例永不回来，
      // 且没有安全模式横幅提示发生了什么。落盘失败时保持未置位，
      // 下次启动会再试一次。
      final seededOk = await _persistTasksOnly();
      if (seededOk) {
        await prefs.setBool(_kSeeded, true);
      } else {
        AppLog.d('[TaskProvider] 首启示例预置落盘失败：本次仅存内存，'
            '下次启动将重新预置（seeded 标志不置位）');
      }
    } else {
      // 兜底清理：App 启动时按保留期移除过期回收站条目（原生 MidnightResetReceiver
      // 负责「App 已关闭」的每日 00:00 清理，这里覆盖 App 已开、长期未跨午夜边界的情况）。
      // P1-3（v3.1.3 审计）：`_loadSettings` 已先读到用户真实保留期，
      // 这里的启动清理不再用构造器默认 30 天误删「永不 / 90 天」条目。
      await _cleanupTrashIfNeeded(persist: true);
      // P2-2（v3.0.2 审计）：启动兜底——清理「整目录孤儿」附件。原生午夜路径
      // 的 cleanupExpiredTrashResources 自 v2.8.6 起漏接线（本轮已补），历史漏删
      // 的 attachments/<taskId>/ 在 Dart 侧已无记录可见，正常清理永久错过；此处
      // 按「目录名不在 tasks ∪ trash」删除整目录孤儿，防再次漏接沉淀。只删
      // 整目录孤儿（无误伤面），文件级无主文件仍归「清理无主文件」显式语义。
      // 全程吞异常，失败不影响启动，也不在此 await（不阻塞首帧）。
      AttachmentService.deleteOrphanTaskDirs([..._tasks, ..._trash]);
      _syncTrashExpireNotice(); // P1-12：启动时兜底重排过期预告通知
      // 已有数据，或用户已做过首启示例决策（含「从零开始」）：标记已预置，
      // 日后即便任务库被清空也不再复活示例。
      await prefs.setBool(_kSeeded, true);
    }
    // F-8（v2.8.5 审计）：interval 任务缺 repeatAnchor 的自愈（详见
    // [_healRepeatAnchors]）。一次性写回数据库，之后不再反复触发。
    // P2-1（v3.1.2 审计）：旧任务拼音索引回填并入同一次落盘——历史版本只落库
    // initials（pinyinFull 为空串），若不回填，升级后存量任务的全拼搜索永远
    // 命中不了，与发布说明「加载后自动补齐」矛盾（习惯侧 A4 已有同款）。
    var healed = _healRepeatAnchors();
    if (_healPinyinIndexes()) {
      healed = true;
    }
    // P3-3（v3.3.3 审计）：存量库里「今天及未来」的非循环日 legacy skip 键
    // 在升级后首次启动一次性清掉并落盘（见 [_pruneNonCycleFutureSkips]）。
    if (_healNonCycleFutureSkips()) {
      healed = true;
    }
    // P3-1（v3.3.5 审计）：未过期显式暂停窗口外的存量残留截断改为**一次性迁移**。
    // v3.3.4/v3.3.5 每次冷启动都跑残留截断，把用户在窗口之后紧邻位置手动跳过的循环日
    // 也当成存量残留静默删除（PROBE-A1/A2/A3）。
    // 现用持久化标记只处理升级瞬间的存量：落库成功（或本次无改动）后才置位标记，
    // 落库失败则不置位、下次启动重试，绝不出现「标记已写但库未更新」的永久漏修。
    //
    // P3-3（v3.3.6 审计）：首次迁移落库失败后，下次启动若重新按最新 DB 算指纹，
    // 会把用户在本会话内重新手动跳过的紧邻日（如恢复失败的 +3）一并截掉（PROBE-F2）。
    // 现在首次迁移前先把「迁移前基线 baseline + 待删键 drop」持久化到 prefs；重试时
    // 仅当 DB 当前 skipDates 与 baseline 完全一致（说明 DB 从未收到截断后的内存快照）
    // 才应用 drop；一旦不一致（整表快照写入已把截断后状态落库，drop 中仍存在的键必为
    // 用户随后重新跳过）则保留该任务全部现有键，宁可少清残留也不再删用户新操作。
    //
    // P3-2（v3.3.6 审计）：新增独立的「带空洞断裂残留」一次性迁移标记，覆盖已在
    // v3.3.6 首启写过 `_kPauseWindowResidualHealed` 的设备（PROBE-F1）。
    final residualMigrationDone =
        prefs.getBool(_kPauseWindowResidualHealed) ?? false;
    final holeTailMigrationDone =
        prefs.getBool(_kPauseWindowHoleTailHealed) ?? false;
    var residualMarked = residualMigrationDone;

    var phase1Plan = residualMigrationDone
        ? <String, ({List<String> baseline, List<String> drop})>{}
        : _readWindowMigrationPlan(prefs, _kPauseWindowResidualPending);
    final phase1IsRetry = phase1Plan.isNotEmpty;
    if (!residualMigrationDone && !phase1IsRetry) {
      phase1Plan = _planExplicitWindowResidualTruncation();
    }

    var phase2Plan = holeTailMigrationDone
        ? <String, ({List<String> baseline, List<String> drop})>{}
        : _readWindowMigrationPlan(prefs, _kPauseWindowHoleTailPending);
    final phase2IsRetry = phase2Plan.isNotEmpty;
    if (!holeTailMigrationDone && !phase2IsRetry) {
      phase2Plan = _planHoleTailWindowResidualTruncation();
    }

    // 先写待迁移基线再改库：确保「内存已截断但 DB 未落盘」时，下次启动手里有冻结基线。
    if (!residualMigrationDone) {
      await _writeWindowMigrationPlan(
          prefs, _kPauseWindowResidualPending, phase1Plan);
    }
    if (!holeTailMigrationDone) {
      await _writeWindowMigrationPlan(
          prefs, _kPauseWindowHoleTailPending, phase2Plan);
    }

    final m1Changed =
        _applyWindowMigrationPlan(phase1Plan, isRetry: phase1IsRetry);
    final m2Changed =
        _applyWindowMigrationPlan(phase2Plan, isRetry: phase2IsRetry);
    if (m1Changed || m2Changed) healed = true;

    Future<void> finishMarker({
      required String markerKey,
      required String pendingKey,
    }) async {
      final ok = await prefs.setBool(markerKey, true);
      if (ok) await prefs.remove(pendingKey);
    }

    if (healed) {
      // P1-1（v3.1.3 审计）：任务数据本身只经 _persistTasksOnly() 写任务表，不走
      // _persist() 顺带写设置；迁移完成标记作为本机布尔标志单独显式写 prefs。
      final persisted = await _persistTasksOnly();
      if (persisted) {
        if (!residualMigrationDone) {
          await finishMarker(
              markerKey: _kPauseWindowResidualHealed,
              pendingKey: _kPauseWindowResidualPending);
          residualMarked = prefs.getBool(_kPauseWindowResidualHealed) ?? false;
        }
        if (!holeTailMigrationDone) {
          await finishMarker(
              markerKey: _kPauseWindowHoleTailHealed,
              pendingKey: _kPauseWindowHoleTailPending);
        }
      }
    } else {
      if (!residualMigrationDone) {
        await finishMarker(
            markerKey: _kPauseWindowResidualHealed,
            pendingKey: _kPauseWindowResidualPending);
        residualMarked = prefs.getBool(_kPauseWindowResidualHealed) ?? false;
      }
      if (!holeTailMigrationDone) {
        await finishMarker(
            markerKey: _kPauseWindowHoleTailHealed,
            pendingKey: _kPauseWindowHoleTailPending);
      }
    }
    _windowResidualMigrated = residualMarked;

    // U-4（v3.3.6 审计）/ P2-1（v3.3.7 审计）：从本机 prefs 同步窗口内显式撤销集合
    // 并剪除已失效条目；v3.3.7 的恢复自动收口记录不再读取，遗留键在此一并清除。
    await _reloadWindowAuxStateFromPrefs(prefs);
    // P1-1 / P1-2 / P1-3（v3.1.3 审计）：偏好已在 load() 开头由 [_loadSettings]
    // 读取完毕（含 DB 读取失败的安全模式路径），此处不再重复读，也不允许
    // 任何写盘路径早于它。
    // P2-6（v2.9.4 审计）：把**有原生副作用**的两个开关纳入 load() 的应用范围。
    //
    // 此前这两个字段在 load() 里是直写内存（见上方 `_backgroundGuard = …` 与
    // `_screenSecurityEnabled = …`），而它们的 setter 才带副作用
    // （setFlagSecure / BackgroundService.start|stop），副作用只在用户手动
    // 切换开关、或 main 启动时触发。后果：「从备份恢复偏好」这一路径
    // （backup_sheet 恢复分支 → provider.load()）**不碰原生侧**——
    // 防截屏显示为已开启、实际窗口未加 FLAG_SECURE（隐私开关的安全错觉），
    // 后台守护显示为关闭、实际前台服务仍在跑。须重启才一致。
    //
    // 这里刻意选「load() 内应用」而非「在恢复分支显式调一次」：
    // 自动备份还原、首次启动、备份恢复三条路径共用 load()，改一处即全覆盖；
    // 在恢复分支补调用只能盖住一条路径，下一条重载路径又会复现。
    // 均为 fire-and-forget + 静默失败：原生侧异常绝不阻断偏好恢复主流程。
    // 注意 [BackgroundService.start/stop] 返回 Future<bool>，其 catchError 回退值
    // 必须同为 bool，故用 `(Object _) => false` 而不是空闭包。
    unawaited(SecureWindow.setFlagSecure(_screenSecurityEnabled).catchError((_) {}));
    if (_backgroundGuard) {
      // 已开启：确保前台服务在跑（幂等，重复 start 无副作用）。
      unawaited(BackgroundService.instance
          .start()
          .catchError((Object _) => false));
    } else {
      // 已关闭：显式停掉——恢复前是开着的，不 stop 就等于没恢复。
      unawaited(BackgroundService.instance
          .stop()
          .catchError((Object _) => false));
    }
    // 每日任务：若今天之前已完成且未到截止日期，则重置为未完成，实现「每天循环」提醒。
    // （原生 MidnightResetReceiver 会在每天 00:00 后台自动做同样的事，这里作为
    //  App 启动时的兜底，并在 App 前台时由 _startMidnightWatch 周期性刷新。）
    // P3-8（v3.1.0 审计）：await 落盘结果（签名改 Future<bool>）。
    // P3-1（v3.1.5 审计）：load 内改用只写任务表的通道——retryLoad 期间
    // _loadInFlight 为 true，走 _persist 会被加载期闸拒绝。
    unawaited(_resetDailyIfNeeded(tasksOnly: true));
    // P1-1：记录本次启动的日边界基线——启动阶段 main.dart 已显式重排过一次简报 /
    // 挽留，这里同步基线可避免紧随其后的第一次 15 分钟守护再做一次冗余重排。
    _lastResetDay = _ymd(DateTime.now());
    // 挂上「当天 00:00 自动重置」的午夜闹钟（不依赖 App 是否打开）。
    NotificationService.instance.armMidnightReset();
    // 启动时为已有「未完成且未过期」的任务 + 每日提醒重新调度（老任务/初始 mock 也能响）
    if (_notificationsEnabled) _rescheduleAllActive();
    _recomputeIdSeq();
    _startMidnightWatch();
    // P3-1（v3.1.4 审计）：清零已上移到「DB 读取成功」分支（见上）。这里
    // 只做幂等兜底：设置读取失败 / DB 失败都在上方 rethrow，不会走到此行。
    _dbLoadFailed = false;
    _hasUnsavedSafeModeEdits = false;
    notifyListeners();
  }

  /// P2-1（v3.1.3 审计）：安全模式的显式修复出口（供横幅 / 设置页按钮调用）。
  ///
  /// 只做「重新从数据库载入」这一件事：DB 已可访问时读到真实任务并顺势清零
  /// [_dbLoadFailed]，后续 `_persist()` 恢复正常；DB 仍坏则保持安全模式并返回
  /// false，**绝不**用内存态（可能为空 / 是刚恢复但未落盘的备份数据）强行覆盖
  /// 尚可抢救的坏库。调用方需知悉：成功重试会以数据库内容重建内存列表。
  Future<bool> retryLoad() async {
    // P3-6（v3.1.4 审计）：无重入保护时连点两次会并发跑两遍 load()——
    // 第二次覆盖第一次、重复重排提醒、清空撤销缓冲。横幅按钮也据此禁用。
    if (_loadInFlight) return false;
    _loadInFlight = true;
    notifyListeners();
    try {
      await load();
    } catch (e, s) {
      AppLog.d('[TaskProvider] 重试加载失败，仍保持只读安全模式：$e\n$s');
      return false;
    } finally {
      _loadInFlight = false;
      notifyListeners();
    }
    return !_dbLoadFailed;
  }

  /// 把「已完成、且今天是其循环日、且上次完成早于今天」的重复任务重置为未完成。
  /// 返回是否发生了变更（仅在变更时落盘 + 通知 UI）。与原生 MidnightResetReceiver 逻辑一致。
  ///
  /// F-1 连带：此前这里额外要求 `dueDate == null || !_dateHasPassed(dueDate)`，
  /// 而录入侧把重复任务的截止日钉成「创建当天 23:59」——创建次日该条件恒为 false，
  /// 于是「每天喝水」第二天**永远不会被重置回未完成**，一直挂在「已完成」区，
  /// 与 [Task.isRepeatEnded] / [Task.repeatsOn] 两套判定脱节。
  /// 重复任务是否继续循环只由 `repeatsOn`（内含 repeatUntil + skipDates）决定。
  ///
  /// P3-8（v3.1.0 审计）：签名改 `Future<bool>`，落盘结果不再丢弃——旧实现
  /// `if (dailyDirty) _persist();` 既不 await 也不看结果：午夜重置写库失败时
  /// 内存已重置、库仍是「已完成」，次日冷启动任务继续显示已完成且无任何提示，
  /// 提醒已按新状态重排，形成「列表说未完成、库说已完成」的分歧。现在 await
  /// 并在失败时记日志（无 UI 上下文可弹）；内存态与库的偏差由后续任意一次
  /// 成功写入的全量替换自愈（与任务侧「修改类写入口不内存回滚」口径一致），
  /// 安全模式下 [_persist] 恒 false 也会在此留痕。
  ///
  /// P3-1（v3.1.5 审计）：新增 [tasksOnly]。每日重置只改任务表，与偏好无关；
  /// 旧实现走 [_persist]，而 [load] 尾部调用它时 [_loadInFlight] 仍为 true
  /// （retryLoad 整段保持该标志），写入被「加载期拒写」闸挡下——用户点
  /// 「重试加载」看到成功，本轮重置却只存内存，与「重试当轮自愈落库」的
  /// 承诺不符。load 内调用改走 [_persistTasksOnly]，既不碰偏好也不受该闸
  /// 影响（该闸的语义是「拒绝用户发起的写入」，内部自愈不属于此列）。
  ///
  /// P2-1（v3.2.3 审计）：补「occurrence 级完成态晋升」。旧版本预打卡 /
  /// 备份恢复 / 导入可带入 `doneDates` 含今天但 `status` 仍为 todo 的数据，
  /// 当日重置只做「重复任务 done → todo」，没有任何反向晋升路径：今日页
  /// `completedToday` 与晚简报按 `isTaskCompletedOn` 把它算作完成，而看板
  /// 完成率、首页行勾选态仍读 `t.done`，同屏出现两套结果。现在重复任务的
  /// [doneDates] 命中今天时统一晋升为 done 并补 [completedAt]（循环日限制见下）。
  /// P3-B（v3.2.4 审计）：晋升条件原限定 `repeatsOn(today)`，但
  /// `isTaskCompletedOn` 只读 `doneDates`、不看今天是不是循环日——旧数据
  /// 「非循环日 / 跳过日 + doneDates 今天」会出现「今日完成 +1、任务行未勾选」。
  /// 现将晋升条件放宽为「doneDates 命中今天」（不要求当天是循环日），
  /// 与 [isTaskCompletedOn] / [Task.isDoneOn] 同源；重置为 todo 仍只在循环日
  /// 发生，避免改变「非循环日保持任务级状态」的既有行为。
  ///
  /// P3-1（v3.2.5 审计）：晋升条件再放宽到**非重复任务**。`Task.isDoneOn` /
  /// `isTaskCompletedOn` 对任何任务都先读 [doneDates]，而旧实现在循环顶部
  /// `if (!t.isRepeating) continue;` 把一次性任务整体排除——备份恢复 / iCal /
  /// 旧数据带来的「非重复任务 + doneDates 含今天」仍会出现「今日完成 +1、
  /// 任务行未勾选」。现在按每个任务先判晋升，再按「是否重复」分流重置分支。
  Future<bool> _resetDailyIfNeeded({bool tasksOnly = false}) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final todayKey = _ymd(today);
    var dailyDirty = false;
    for (var i = 0; i < _tasks.length; i++) {
      final t = _tasks[i];
      if (t.doneDates.contains(todayKey)) {
        // P2-1：完成日口径优先于任务级状态——即使 completedAt 是昨天，
        // doneDates 命中今天也说明今天这一 occurrence 已被勾掉。
        // P3-B：不再要求 `repeatsOn(today)`——跳过日 / 规则变更后的空日子
        // 若已留下完成记录，也必须让任务行勾选态与「今日完成」一致。
        // P3-1（v3.2.5）：非重复任务同享该口径（isDoneOn 不区分是否重复）。
        final c = t.completedAt;
        if (t.status != TaskStatus.done ||
            c == null || DateTime(c.year, c.month, c.day) != today) {
          _tasks[i] = t.copyWith(status: TaskStatus.done, completedAt: now);
          dailyDirty = true;
        }
        continue;
      }
      // 重置分支（done → todo）只对重复任务生效：一次性任务没有下一个循环日，
      // 昨天完成的记录就该留在已完成区。
      if (!t.isRepeating) continue;
      if (!t.repeatsOn(today)) continue;
      if (t.status == TaskStatus.done) {
        final c = t.completedAt;
        if (c == null || DateTime(c.year, c.month, c.day).isBefore(today)) {
          _tasks[i] = t.copyWith(status: TaskStatus.todo, completedAt: null);
          dailyDirty = true;
        }
      }
    }
    if (dailyDirty) {
      final ok = tasksOnly ? await _persistTasksOnly() : await _persist();
      if (!ok) {
        AppLog.d('[TaskProvider] 午夜重置落盘失败（重置仅存内存，'
            '重启前将由下一次成功写入自愈）');
      }
    }
    return dailyDirty;
  }

  /// 供生命周期/周期守护调用的对外入口：跨天则重置每日任务并刷新 UI。
  ///
  /// F5 / F-2：本 App 的全部重复提醒都是**一次性**闹钟，响过一次后不会自动挂
  /// 下一个周期；而本 App 默认开启「后台提醒守护」保进程常驻，用户恰恰最不容易
  /// 重启 App——「每隔 3 天浇水」「每天 7:00 喝水」响一次后就此静默失踪。
  /// 这里在每次回到前台 / 每 15 分钟守护周期补挂一次全部重复提醒（见
  /// [_rescheduleOneShotReminders]）。
  ///
  /// P3-5（v3.0.8 审计）：改 async——回收站清理（[_cleanupTrashIfNeeded]）内的
  /// 附件目录删除已移到落盘成功之后，需要 await 其结果；两个调用点（守护循环 /
  /// 回前台观察者）分别 await 与 unawaited。
  Future<void> checkDailyReset() async {
    // P1-1：先单独判定「日边界是否真的变了」，与列表内容变化解耦。
    // 只有一次性任务的用户跨天时 _resetDailyIfNeeded() 恒为 false，旧实现因此
    // 永不重排简报 / 挽留（次日静默断更）。这里以日期为准，与列表内容无关。
    // 基线未知（null，未走过 load）时按「已跨天」处理——宁可多排一次，不可漏排。
    final today = _ymd(DateTime.now());
    final dayChanged = _lastResetDay != today;
    _lastResetDay = today;
    // A2（v3.1.1 功能增强）：静音到期自愈——已过期则清键并全量重排补挂落点。
    // 挂在守护 / 回前台的公共入口上，无需额外定时器。
    await _autoRestoreIfMuteExpired();
    // P3-3（v3.0.4 审计）：跨天分支补一次回收站清理（与原生午夜清理同口径）。
    // 旧行为：进程存活跨 00:00 时，原生 MidnightResetReceiver.cleanupTrashSqlite
    // 已删除过期 trash 行 + 附件目录，但本 Provider 的内存 _trash 不重载
    // （_cleanupTrashIfNeeded 只在 load() 冷启动与 setTrashRetentionDays 触发）；
    // 此后任意编辑触发 _persist 的按 id 差量 upsert 会把已删行**复活**回 DB
    // （附件已被原生删除，条目空壳），且每次 persist 持续复活——「到期即销毁」
    // 被违背，直至下次冷启动才自愈。此处与 load / setTrashRetentionDays 同口径
    // 补清理 + 同步预告通知。
    if (dayChanged) {
      await _cleanupTrashIfNeeded(persist: true);
      _syncTrashExpireNotice();
      // A5：日切后清理昨日（及更早）的今日三件键——「日切自动清空」承诺。
      _pruneOldMit(keepKey: today);
    }
    final changed = await _resetDailyIfNeeded(); // P3-8：await 落盘结果
    if (_notificationsEnabled) _rescheduleOneShotReminders();
    // F-2：习惯打卡提醒同样是一次性闹钟，需在每次守护周期补挂（见 [onGuardTick]）。
    if (_notificationsEnabled) onGuardTick?.call();
    if (changed || dayChanged) {
      // F-07：简报 / 习惯挽留已改为一次性闹钟（不再由系统按天重发），
      // 跨天时必须重排，否则 App 一直挂在前台跨过 00:00 后次日就没有简报了。
      // 钩子由 main.dart 注入，避免 TaskProvider 反向依赖 daily_briefing（会成环）。
      onDayChanged?.call();
      notifyListeners();
    }
  }

  /// F-07：跨天回调（由 main.dart 注册为重排简报 / 习惯挽留）。可空，未注册时静默跳过。
  static void Function()? onDayChanged;

  /// F-2：每次周期守护都**无条件**回调一次，供 main.dart 重挂「一次性闹钟」类提醒。
  ///
  /// 习惯打卡提醒与任务重复提醒同属一次性闹钟（不再由 OS 周期循环承载），
  /// 必须在进程存活期间持续补挂，否则预挂的若干次响完后就会静默断档。
  /// 与 [onDayChanged] 区分：后者只在「日边界真的变了」时触发。
  /// 回调实现必须幂等且自带代价控制（通知服务的落点签名缓存已能跳过多余下发）。
  static void Function()? onGuardTick;

  /// L25（v3.0.8 审计）：通知总开关「关 → 开」时触发的固定时刻提醒重排回调
  /// （由 main.dart 注册为 rescheduleFixedTimeReminders：简报 ×2 + 习惯挽留 +
  /// 回收站预告）。旧实现重开分支只调 [_rescheduleAllActive]（任务提醒）+ 守护
  /// 周期内补挂习惯，简报 / 挽留要等「回前台」或「跨天」才回来——App 常驻前台
  /// 场景下当晚 22:00 简报与 23:00 挽留静默丢失（`cancelAll` 不影响这些已挂的
  /// 一次性闹钟，已核实插件与原生侧行为）。与 [onDayChanged] 同型：经静态回调
  /// 注入，避免本类反向 import daily_briefing（会成环）。
  static void Function()? onFixedTimeRemindersReschedule;

  /// F5 / F-03 / F-2：为「一次性闹钟」类重复任务重挂下一次 occurrence。
  ///
  /// F-2 起**全部**重复类型的提醒都改为一次性闹钟（见 notification_service
  /// `scheduleRepeatReminder` 的说明），不再有任何任务依赖 OS 的
  /// `matchDateTimeComponents` 周期循环，因此这里统一覆盖所有重复任务：
  /// - interval（每隔 N 天）：系统没有该原语，只能排一次性闹钟；
  /// - monthly 的复杂规则（每月最后一天 / 倒数第 N 天 / 第 N 个周几 / 29~31 号）：
  ///   目标日每月都在变或在某些月份不存在，交给系统按「号」循环会日期漂移 / 漏响（F-03）；
  /// - daily / weekly / weekday / 简单 monthly：系统周期闹钟无法消费
  ///   `skipDates` 与 `repeatUntil`（「没到点就本次跳过」无效、提前跳过未来某个
  ///   星期无效、结束日到期后长期不开 App 仍照响），故同样按一次性处理。
  ///
  /// 与 [_rescheduleAllActive] 区分：后者是全量重排（含一次性截止提醒），代价更高，
  /// 不适合每 15 分钟跑一次；这里只补挂真正会丢的那部分。
  void _rescheduleOneShotReminders() {
    for (final t in _tasks) {
      if (!t.isRepeating) continue;
      if (!shouldScheduleRepeatReminder(t)) continue;
      NotificationService.instance
          .scheduleRepeatReminder(t, playSound: _soundEnabled);
    }
  }

  /// App 在前台/后台存活期间的轻量守护：周期性（15 分钟）+ 回到前台时检查「日期是否已跨天」，
  /// 若跨天则重置每日任务。原生午夜闹钟负责「App 已关闭」的情况，本守护负责「App 正开着」的边界。
  void _startMidnightWatch() {
    if (_midnightWatchStarted) return; // 防止 load() 重复调用叠加观察者/定时器
    _midnightWatchStarted = true;
    // 周期性检查（App 进程存活时有效）
    //
    // F-06 修复：循环体此前没有 try/catch，`checkDailyReset()`（内含跨天重置 +
    // 通知重排）一旦抛出任何异常，整个 Future 立即进入错误态并被**永久**终止，
    // 之后不再有任何 15 分钟轮询，interval / 复杂月重复的一次性闹钟静默失效，
    // 且没有任何报错——直到用户下次冷启动。这里整体包 try/catch：
    // 记录日志后始终返回 true，让守护活到进程结束。
    Future.doWhile(() async {
      await Future.delayed(const Duration(minutes: 15));
      try {
        await checkDailyReset();
      } catch (e, s) {
        AppLog.d('[守护] 周期检查异常（已忽略，继续循环）：$e\n$s');
      }
      return true; // 持续循环直到进程退出
    });
    // 回到前台时补一次（覆盖后台被系统节流、多年未触发的边界）
    WidgetsBinding.instance.addObserver(_LifecycleObserver(this));
  }

  /// P1-1（v3.1.3 审计）：偏好读取完成门闩。默认 `true`——未进入 [load] 的
  /// 调用方（含直接调 setter 的既有测试）不受限；仅 `load()` 内「已开始但
  /// 尚未读完设置」的窗口为 `false`，此时任何写回都被拒绝，绝不把构造器
  /// 默认值当作用户偏好落盘。与「load 内只调 [_persistTasksOnly]」互为二道闸。
  bool _settingsLoaded = true;

  /// P3-5（v3.1.4 审计）：上次成功写回偏好时的值签名。任务勾选 / 置顶 /
  /// 删除并不改变任何设置，旧实现却每次都串行写 27 个键（一次平台通道往返
  /// × 27，还共享同一条 UI 事件循环），既放大延迟又无意义。值未变即跳过。
  String? _lastSettingsSignature;

  List<dynamic> _settingsValues() => <dynamic>[
        _notificationsEnabled,
        _soundEnabled,
        _backgroundGuard,
        _snoozeMinutes,
        _dndEnabled,
        _dndStartHour,
        _dndEndHour,
        _trashRetentionDays,
        _focusGoalMinutes,
        _weeklyGoalCount,
        _autoBackupEnabled,
        _calendarLunar,
        _lockScreenPrivate,
        _screenSecurityEnabled,
        _allowExternalLinks,
        _autoBackupEncrypt,
        _appLockIdleSeconds,
        _briefingEveningEnabled,
        _briefingEveningHour,
        _briefingEveningMinute,
        _briefingMorningEnabled,
        _briefingMorningHour,
        _briefingMorningMinute,
        _habitNudgeEnabled,
        _habitNudgeMinute,
        _remindersMutedUntil?.toIso8601String(),
      ];

  /// 仅持久化开关/主题等偏好（写入 SharedPreferences）。任务数据由 [_persist] 落 SQLite。
  Future<void> _persistSettings() async {
    if (!_settingsLoaded) {
      AppLog.d('[TaskProvider] 偏好尚未读取完成，拒绝写回默认值');
      return;
    }
    // P1-1（v3.1.4 审计）：设置读取失败期间内存里混着构造器默认值，显式
    // setter 同样不能写回，否则「口令之后的设置项」会被静默重置。
    // P3-2（v3.1.5 审计）：拒绝写回必须留痕——旧实现只是一个 return，
    // 界面照样即时变化，用户以为保存成功、重启全部回弹，且重试加载会
    // 静默丢弃这些修改。这里记下脏标记（横幅 / 重试确认框据实提示）。
    if (_settingsLoadFailed) {
      AppLog.d('[TaskProvider] 偏好读取失败，拒绝写回（防止重置用户设置）');
      _hasUnsavedSettingsEdits = true;
      return;
    }
    final signature = jsonEncode(_settingsValues());
    if (signature == _lastSettingsSignature) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kNotify, _notificationsEnabled);
    await prefs.setBool(_kSound, _soundEnabled);
    await prefs.setBool(_kGuard, _backgroundGuard);
    await prefs.setInt(_kSnooze, _snoozeMinutes);
    await prefs.setBool(_kDndEnabled, _dndEnabled);
    await prefs.setInt(_kDndStart, _dndStartHour);
    await prefs.setInt(_kDndEnd, _dndEndHour);
    await prefs.setInt(_kTrashRetention, _trashRetentionDays);
    await prefs.setInt(_kFocusGoal, _focusGoalMinutes);
    await prefs.setInt(_kWeeklyGoal, _weeklyGoalCount);
    await prefs.setBool(_kAutoBackup, _autoBackupEnabled);
    await prefs.setBool(_kCalendarLunar, _calendarLunar); // P0-3
    // L-06 / L-07 / L-12：隐私开关。口令单独存（不进 prefs 备份白名单）。
    await prefs.setBool(_kLockScreenPrivate, _lockScreenPrivate);
    await prefs.setBool(_kScreenSecurity, _screenSecurityEnabled);
    await prefs.setBool(_kAllowExternalLinks, _allowExternalLinks);
    await prefs.setBool(_kAutoBackupEncrypt, _autoBackupEncrypt);
    await prefs.setInt(_kAppLockIdleSeconds, _appLockIdleSeconds); // P1-2
    await prefs.setBool(_kBriefEveningOn, _briefingEveningEnabled);
    await prefs.setInt(_kBriefEveningH, _briefingEveningHour);
    await prefs.setInt(_kBriefEveningM, _briefingEveningMinute);
    await prefs.setBool(_kBriefMorningOn, _briefingMorningEnabled);
    await prefs.setInt(_kBriefMorningH, _briefingMorningHour);
    await prefs.setInt(_kBriefMorningM, _briefingMorningMinute);
    await prefs.setBool(_kHabitNudgeOn, _habitNudgeEnabled);
    await prefs.setInt(_kHabitNudgeMin, _habitNudgeMinute);
    // A2（v3.1.1 功能增强）：临时静音窗口（null = 未静音，清键）。
    if (_remindersMutedUntil != null) {
      await prefs.setString(
          _kRemindersMutedUntil, _remindersMutedUntil!.toIso8601String());
    } else {
      await prefs.remove(_kRemindersMutedUntil);
    }
    // P3-5：仅在全部写成功后记录签名；中途抛错下次会重试整轮写回。
    _lastSettingsSignature = signature;
  }

  /// 完整持久化：偏好写 SharedPreferences，任务 / 回收站写 SQLite。
  /// 捕获写盘异常并输出，避免「变更仅存于内存、重启即回退」被静默吞掉。
  ///
  /// P2-1（v3.0.5 审计）：返回落盘是否成功。旧实现吞掉 DB 异常后 Future 正常
  /// 完成，任务侧通知「完成 / 撤销完成」action 无从得知落盘结果，无条件弹
  /// 「已完成 ✓」——与习惯侧 P2-1（v3.0.4 审计）完全同构的缺口。现透传给
  /// [setStatus] / [toggleDone] / [restoreTaskSnapshotPersisted]，由
  /// main._doComplete / _doTaskUndo 按结果分支（失败不谎报）。
  Future<bool> _persist() async {
    if (_dbLoadFailed || !_tasksLoadedFromDb) {
      // P1-1 / P1-2（v3.1.3 / v3.1.4 审计）：安全模式必须名副其实地「只读」。
      // 旧实现在此仍调 `_persistSettings()`，而 DB 失败时偏好读取块被
      // rethrow 跳过、内存全是默认值——横幅承诺「本次修改不会保存」，实际却
      // 把全部用户设置写成默认值。设置改动一律走显式 setter（它们直接调
      // `_persistSettings`），与任务落盘解耦，故此处**什么都不写**。
      // P2-1（v3.0.5 审计）：任务未落盘（重启即回退），如实返回 false。
      // P1-1（v3.1.4）：追加 `_tasksLoadedFromDb` 二道闸——设置读取抛错时
      // `_dbLoadFailed` 已被置位，但为防止未来新增失败路径漏置标志，凡是
      // 未成功读库都拒绝写，绝不让 7 条内置示例覆盖真实任务库。
      if (_dbLoadFailed) _hasUnsavedSafeModeEdits = true;
      return false;
    }
    // P3-6（v3.1.4 审计）：主动重试加载期间拒绝写入，避免用户操作被随后
    // 的 `load()` 整体替换静默丢弃。load 内部的自愈走 _persistTasksOnly，
    // 不受此闸影响（见 P3-1）。
    if (_loadInFlight) {
      AppLog.d('[TaskProvider] 正在重新加载数据，本次写入已拒绝');
      return false;
    }
    // P3-5（v3.1.4 审计）：偏好存储异常（磁盘满 / 平台通道错误）此前沿途
    // return false，连带**完全可写**的任务库也不落盘，UI 误报「保存失败」。
    // 偏好与任务数据无关，改为 best-effort：只记日志，任务照常落盘。
    try {
      await _persistSettings();
    } catch (e, s) {
      AppLog.d('TaskProvider 偏好持久化失败（不影响任务落盘）：$e\n$s');
    }
    return _persistTasksOnly();
  }

  /// P1-1（v3.1.3 审计）：**只写任务表 / 回收站**，不碰 SharedPreferences。
  ///
  /// `load()` 内的首启预置、回收站兜底清理、repeatAnchor / 拼音自愈都是
  /// 「任务数据修复」，与偏好无关；旧实现统一调 [_persist]，顺带把当时的
  /// 内存设置（读取前置前 = 构造器默认值）全量写回 prefs，是 P1-1 的根因。
  /// 单一真源：[_persist] 也在写完偏好后委托本方法，两条路径的 DB 写入、失败
  /// 日志与桌面小组件刷新口径完全一致。
  Future<bool> _persistTasksOnly() async {
    // P1-1（v3.1.4 审计）：与 [_persist] 同口径的二道闸。load() 内自愈走本
    // 方法，DB 成功分支已先置 `_tasksLoadedFromDb = true`，不会误伤。
    if (_dbLoadFailed || !_tasksLoadedFromDb) return false;
    try {
      await LocalDatabase.instance.replaceTasks(_tasks, _trash);
      // 任务变更后主动刷新桌面小组件（今日任务列表），不必等系统定时刷新兜底。
      requestWidgetRefresh();
      return true;
    } catch (e, s) {
      AppLog.d('TaskProvider 持久化失败（变更仅存于内存，重启将回退）：$e\n$s');
      return false;
    }
  }

  /// F-8（v2.8.5 审计）：interval 任务缺 [Task.repeatAnchor] 的自愈。
  ///
  /// 此前锚点缺失（旧备份 / 手改数据库）时任务仍带着「每隔 N 天」标签出现在
  /// 列表，但 [Task._baseRepeatsOn] 对 anchor==null 恒返回 false——永远不是
  /// 循环日、永远不提醒的「哑循环」，且无任何异常提示、无修复入口。
  /// 这里补锚点为「今天」（date-only，无 createdAt 字段可用，取当日使循环
  /// 从载入当天重新起算），并返回是否有修复、由调用方统一落库。
  /// 只在 load / 覆盖恢复时执行（一次性自愈 + 持久化），避免每次解析都漂移。
  bool _healRepeatAnchors() {
    var changed = false;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    for (var i = 0; i < _tasks.length; i++) {
      final t = _tasks[i];
      if (t.repeat == RepeatType.interval && t.repeatAnchor == null) {
        _tasks[i] = t.copyWith(repeatAnchor: today);
        changed = true;
        AppLog.d('[F-8] interval 任务缺锚点已补为今天：id=${t.id} "${t.title}"');
      }
    }
    return changed;
  }

  /// P2-1（v3.1.2 审计）/ P3-7（v3.1.3 审计）：按标题重算两串，返回「确实
  /// 有变化」的新对象；无变化返回 null，调用方据此决定是否落盘。
  ///
  /// P3-7 的关键修正：旧实现的触发条件是「任一索引串为空就重算」，而纯英文 /
  /// 数字 / 标点 / emoji 标题经 PinyinIndex 计算**本来就该是空串**——重算后
  /// 仍然为空，下一次 `load()` 又满足条件 → 每次冷启动都全量重写任务表 +
  /// 刷新桌面小组件（大库启动变慢、闪存写放大），叠加 P1-1 还会每次重置设置。
  /// 现在只对「补算结果非空、且与现值不同」的任务返回新对象；生僻字导致
  /// full 恒空但 initials 已正确时同样不再反复触发。
  ///
  /// 同时作为 [restoreFromTrash] 的单任务入口（P3-5）：恢复自回收站的旧任务
  /// 不必等下一次冷启动才有全拼索引。
  /// P3-4（v3.1.4 审计）：汉字快速判定。v3.1.3 为修「写放大」改成每次
  /// load() 对**全表**跑两遍拼音转换，成本从每次写盘变成每次启动的 O(n)
  /// 字符串处理（长中文标题尤甚）。拼音索引只对含汉字的标题有意义，这里
  /// 让「索引已完整」与「标题无汉字」两类任务直接跳过，只有真正需要回填
  /// 的旧数据（含汉字且任一串为空）才计算。
  static final RegExp _hanInTitle = RegExp(r'[\u3400-\u9fff]');

  Task? _tryHealPinyin(Task t) {
    if (t.title.isEmpty) return null;
    if (t.pinyinInitials.isNotEmpty && t.pinyinFull.isNotEmpty) return null;
    if (!_hanInTitle.hasMatch(t.title)) return null;
    final initials = Task.computePinyinInitials(t.title);
    final full = Task.computePinyinFull(t.title);
    if (initials.isEmpty && full.isEmpty) return null;
    if (initials == t.pinyinInitials && full == t.pinyinFull) return null;
    return t.copyWith(pinyinInitials: initials, pinyinFull: full);
  }

  /// P2-1（v3.1.2 审计）：旧任务拼音索引回填，返回是否有回填、由调用方统一
  /// 落库。历史版本只落库 `pinyinInitials`（`pinyinFull` 恒空串），不回填则
  /// 存量任务的全拼搜索永远无结果。
  bool _healPinyinIndexes() {
    var changed = false;
    for (var i = 0; i < _tasks.length; i++) {
      final healed = _tryHealPinyin(_tasks[i]);
      if (healed == null) continue;
      _tasks[i] = healed;
      changed = true;
    }
    return changed;
  }

  /// 载入后重算自增 id 起点，避免新任务 id 与已有（含回收站）冲突。
  void _recomputeIdSeq() {
    int max = 7;
    for (final t in [..._tasks, ..._trash]) {
      final n = int.tryParse(t.id);
      if (n != null && n > max) max = n;
    }
    _idSeq = max + 1;
  }

  /// 清空首启示例任务（引导页「从零开始」选项调用）。
  /// 把内存中的 7 条 mock 与回收站清空并落库为空，使全新用户可以从空白开始。
  /// 必须在 [load] 预置 mock 之后、主页渲染之前调用（引导页完成环节里触发）。
  ///
  /// M18（v3.0.8 审计）：清空前**逐一撤销示例任务已排的提醒**（截止 + 重复 +
  /// snooze 段）——旧实现只清内存与回收站：首启 7 条 mock 中 id 1-4 带未来截止
  /// 时间，load() 已为其排好一次性截止提醒，「从零开始」后任务消失但闹钟仍在
  /// 系统里，几小时内陆续弹出「整理周会纪要」等不存在任务的提醒，点「完成」
  /// 还对 null task 静默无反应。这是选「从零开始」用户的最初体验。
  ///
  /// P3-6（v3.0.8 审计）：返回落盘结果（旧实现 await 但不消费）——引导页据此
  /// 如实反馈，DB 失败时不会误报「已清空」而重启后 7 条示例又回来。
  Future<bool> clearSampleTasks() async {
    // M18：先撤提醒再清内存（撤的是当前内存中全部任务 + 回收站条目的调度）。
    final ids = {..._tasks.map((t) => t.id), ..._trash.map((t) => t.id)};
    for (final id in ids) {
      _cancelRemindersFor(id);
      NotificationService.instance.cancelSnooze(id);
    }
    _tasks.clear();
    _trash.clear();
    // N12（v3.0.9 审计）：一并清空撤销缓冲——旧实现只清任务表：引导前 10 秒
    // 内删过示例任务（_deleteUndoLog 残留）→「从零开始」→点残留横幅撤销 →
    // 示例任务复活进「空库」且提醒已撤（幽灵行）。与 restoreFromJson 的
    // P2-3「整体重载前清撤销缓冲」同口径。
    _editUndoLog.clear();
    _deleteUndoLog.clear();
    _mergeUndoLog.clear(); // P3-6（v3.1.0 审计）：合并撤销同样作废
    _skippedCompletionUndo.clear(); // P3-1″（v3.3.0 审计）：清空示例 → 凭据作废
    NotificationService.instance.cancelTrashExpireNotice(); // P1-12：首启清空时取消预告
    _recomputeIdSeq(); // 重置自增 id 起点（空库 → 8 起）
    notifyListeners();
    final ok = await _persist();
    // 标记已做过首启示例决策，避免下次启动因 DB 为空又把 7 条 mock 塞回来。
    // 落盘失败也照记——否则重启后 load 发现 DB 仍有旧示例 + 标志未置，会再次
    // 塞回 mock；而「从零开始」的意愿已表达，应以空库为准（与旧行为一致：
    // 旧实现同样无条件置位）。
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kSeeded, true);
    return ok;
  }

  // ===== 首页筛选状态（已移除搜索 / 筛选功能）=====

  // ===== Mock 数据（7 条，分类进度：工作 75% / 生活 100% / 学习 50%）=====
  final List<Task> _tasks = [
    Task(
      id: '1',
      title: '整理周会纪要',
      priority: Priority.high,
      category: Category.work,
      dueDate: DateTime.now().add(const Duration(hours: 6)),
    ),
    Task(
      id: '2',
      title: '回复客户邮件',
      priority: Priority.medium,
      category: Category.work,
      dueDate: addCalendarDays(DateTime.now(), 1),
    ),
    Task(
      id: '3',
      title: '买周末食材',
      priority: Priority.low,
      category: Category.life,
      dueDate: addCalendarDays(DateTime.now(), 2),
    ),
    Task(
      id: '4',
      title: '阅读《设计心理学》',
      priority: Priority.medium,
      category: Category.study,
      dueDate: addCalendarDays(DateTime.now(), 3),
    ),
    Task(
      id: '5',
      title: '提交季度报表',
      priority: Priority.high,
      category: Category.work,
      dueDate: addCalendarDays(DateTime.now(), -1),
      status: TaskStatus.done,
      completedAt: addCalendarDays(DateTime.now(), -2),
    ),
    Task(
      id: '6',
      title: '给绿植浇水',
      priority: Priority.low,
      category: Category.life,
      status: TaskStatus.done,
      completedAt: addCalendarDays(DateTime.now(), -4),
    ),
    Task(
      id: '7',
      title: '完成算法作业',
      priority: Priority.high,
      category: Category.study,
      status: TaskStatus.done,
      completedAt: addCalendarDays(DateTime.now(), -6),
    ),
  ];

  List<Task> get tasks => List.unmodifiable(_tasks);

  /// S13 修复：数据库加载是否失败（只读安全模式标志）。
  /// 一旦置位，[_persist] 不会向可疑数据库落盘，避免用内存态（可能是空/示例）
  /// 覆盖掉尚可抢救的坏库；UI 据此展示安全模式横幅引导用户导出/修复。
  bool _dbLoadFailed = false;
  bool get dbLoadFailed => _dbLoadFailed;

  /// P1-1（v3.1.4 审计）：本进程是否**真的成功从 SQLite 读过任务表**。
  ///
  /// 默认 `true` 是刻意的兼容口径：大量调用方（含既有测试、备份恢复的
  /// [restoreFromJson] 路径）不经过 [load] 就构造 Provider 并直接写盘，不能因为
  /// 新增标志把它们全判为「未就绪」。只有进入 [load] 才先置 false，DB 读取
  /// 成功后才置 true；设置读取失败 / DB 读取失败时恒 false，此时 [_tasks] 仍是
  /// 构造器里的 7 条示例，绝不能被 [replaceTasks] 写回真实库。
  bool _tasksLoadedFromDb = true;
  bool get tasksLoadedFromDb => _tasksLoadedFromDb;

  /// P1-1（v3.1.4 审计）：偏好读取是否失败。置位期间 [_persistSettings] 一律
  /// 拒绝写盘——密钥库中段抛错时后半段设置项仍是构造器默认值，任何一次
  /// setter / [_persist] 都会把默认值写回 prefs，静默重置用户设置。
  bool _settingsLoadFailed = false;
  bool get settingsLoadFailed => _settingsLoadFailed;

  /// P3-6（v3.1.4 审计）：[retryLoad] 互斥标志。仅由主动重试设置，普通
  /// [load]（冷启动）不置位，因此 load 内部的自愈落盘不受影响。
  bool _loadInFlight = false;
  bool get loadInFlight => _loadInFlight;

  /// P3-6（v3.1.4 审计）：安全模式期间是否发生过用户写入（这些修改没落盘）。
  /// 重试加载会以数据库内容重建 [_tasks]，需先提示用户这些修改会丢失。
  bool _hasUnsavedSafeModeEdits = false;

  /// P3-2（v3.1.5 审计）：偏好读取失败期间是否发生过设置写入。这些写入被
  /// [_persistSettings] 静默拒绝（内存已变、prefs 未变），重试加载会整体丢弃，
  /// 必须与任务脏编辑一起进入确认提示。
  bool _hasUnsavedSettingsEdits = false;
  bool get hasUnsavedSettingsEdits => _hasUnsavedSettingsEdits;

  /// 是否有任何「只存在于本会话」的修改（任务 + 设置）。
  bool get hasUnsavedSafeModeEdits =>
      _hasUnsavedSafeModeEdits || _hasUnsavedSettingsEdits;

  /// P1-2 / P2-1（v3.1.3 审计）：与习惯侧 / 专注侧同款的测试钩子，用于在不
  /// 真的破坏 SQLite 的前提下验证「安全模式只读」与 [retryLoad] 推出路径。
  @visibleForTesting
  void markDbLoadFailedForTest() => _dbLoadFailed = true;

  /// 回收站（已删除但可恢复的任务，按删除时间倒序）
  final List<Task> _trash = [];
  List<Task> get trash => List.unmodifiable(_trash);
  int get trashCount => _trash.length;

  /// 今日待办（未完成）
  List<Task> get todayTasks => _tasks.where((t) => !t.done).toList();

  /// 已完成
  List<Task> get doneTasks => _tasks.where((t) => t.done).toList();

  // ===== 聚合统计 =====
  int get total => _tasks.length;
  int get completed => _tasks.where((t) => t.done).length;
  int get overdue =>
      _tasks.where((t) => Task.isOverdue(t, DateTime.now())).length;
  double get completionRate => total == 0 ? 0 : completed / total;

  /// 当日事件判据委托给 [isTaskEventOn]（models/task_event.dart）——今日聚合、
  /// 分享卡片与本处统计共用同一真源（P2-5，v3.2.0）。
  bool _isEventToday(Task t, DateTime now) => isTaskEventOn(t, now);

  /// 当日事件总数：截止今天或今天循环出现的任务数（不含已删除）。
  int get todayEventTotal {
    final now = DateTime.now();
    return _tasks.where((t) => _isEventToday(t, now)).length;
  }

  /// 当日事件中已勾选的任务数（**事件口径**）。
  ///
  /// N-P3-1（v3.2.1 审计）：这个值只用于「当日任务完成率」的分子——分母是
  /// [todayEventTotal]，两者必须同域，否则完成率会算出 >100%。用户可见的
  /// 「今日完成」一律走 [todayCompleted]。
  int get todayEventsCompleted {
    final now = DateTime.now();
    return _tasks.where((t) => _isEventToday(t, now) && t.done).length;
  }

  /// 今日完成的任务数（**完成日口径**）。
  ///
  /// N-P3-1（v3.2.1 审计）：旧实现是「当日事件 ∩ 已完成」，于是「今天到期、
  /// 3 天前就勾掉」的任务被算进今天的「已完成」，而晚简报按 `completedAt`
  /// 统计为 0（同一屏两套口径）。现统一为完成日：
  /// [isTaskCompletedOn] → [Task.isDoneOn]（重复任务读 doneDates，
  /// 一次性任务读 completedAt），与简报 / 首页「今日完成」筛选同源。
  int get todayCompleted {
    final now = DateTime.now();
    return _tasks.where((t) => isTaskCompletedOn(t, now)).length;
  }

  /// 当日任务完成率：当日事件中已完成 / 当日事件总数（同域，恒 ≤ 1）。
  double get todayCompletionRate =>
      todayEventTotal == 0 ? 0 : todayEventsCompleted / todayEventTotal;

  /// 各分类完成比例
  Map<Category, double> categoryProgress() {
    final Map<Category, int> total = {};
    final Map<Category, int> done = {};
    for (final c in Category.values) {
      total[c] = 0;
      done[c] = 0;
    }
    for (final t in _tasks) {
      total[t.category] = total[t.category]! + 1;
      if (t.done) done[t.category] = done[t.category]! + 1;
    }
    return {
      for (final c in Category.values)
        c: total[c]! == 0 ? 0 : done[c]! / total[c]!,
    };
  }

  /// 近 7 日（含今天）的完整日期列表，旧→新。
  List<DateTime> get weekTrendDates {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    // P3-3（v3.2.0 审计）：日历日减法，DST 日不会落到前一天的 23:00。
    return List.generate(7, (i) => addCalendarDays(today, i - 6));
  }

  /// 近 7 日每日完成数（旧→新）。F7：按 occurrence 级 [completionDayCounts] 统计。
  List<int> get weekTrend {
    final days = weekTrendDates;
    final counts = List.filled(7, 0);
    final src = completionDayCounts;
    for (var i = 0; i < days.length; i++) {
      counts[i] = src[days[i]] ?? 0;
    }
    return counts;
  }

  /// 上一周（往前 8-14 天）每日完成数（旧→新），用于环比。
  /// F7：同样改按 occurrence 级统计口径。
  List<int> get lastWeekTrend {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final days = List.generate(7, (i) => addCalendarDays(today, i - 13));
    final counts = List.filled(7, 0);
    final src = completionDayCounts;
    for (var i = 0; i < days.length; i++) {
      counts[i] = src[days[i]] ?? 0;
    }
    return counts;
  }

  /// 有完成记录（当天 ≥1 个完成任务）的所有日期（date-only）。
  /// F7：来源由「遍历 completedAt」改为 [completionDayCounts]，
  /// 重复任务被午夜重置掉的历史完成日不再丢失。
  Set<DateTime> get completionDays => completionDayCounts.keys.toSet();

  static DateTime _dateOnly(DateTime d) =>
      DateTime(d.year, d.month, d.day);

  /// 当前连续打卡天数：从最近一个完成日往回数连续天数；若最近完成日距今 >1 天则视为中断，记为 0。
  int get currentStreak {
    final days = completionDays;
    if (days.isEmpty) return 0;
    final today = _dateOnly(DateTime.now());
    DateTime last = days.first;
    for (final d in days) {
      if (d.isAfter(last)) last = d;
    }
    // P3-3（v3.2.0 审计）：日历日差（UTC），DST 日不会把「昨天」算成「今天」。
    final gap = calendarDaysBetween(last, today);
    if (gap > 1) return 0; // 中间空了一整天 → 中断
    int streak = 0;
    var cursor = last;
    while (days.contains(cursor)) {
      streak++;
      cursor = addCalendarDays(cursor, -1);
    }
    return streak;
  }

  /// 历史最长连续打卡天数。
  int get longestStreak {
    final days = completionDays.toList()..sort();
    if (days.isEmpty) return 0;
    int best = 1;
    int run = 1;
    for (int i = 1; i < days.length; i++) {
      if (calendarDaysBetween(days[i - 1], days[i]) == 1) {
        run++;
        if (run > best) best = run;
      } else {
        run = 1;
      }
    }
    return best;
  }

  /// 指定月份内「每天完成数」映射（date-only → 完成数），用于日历热力图。
  /// F7：改按 [completionDayCounts] 统计，重复任务的历史完成日不再因午夜重置而消失。
  Map<DateTime, int> completionsInMonth(DateTime monthAnchor) {
    final map = <DateTime, int>{};
    for (final entry in completionDayCounts.entries) {
      final d = entry.key;
      if (d.year == monthAnchor.year && d.month == monthAnchor.month) {
        map[d] = entry.value;
      }
    }
    return map;
  }

  /// 某月累计完成数（日历页顶部概览用）。
  int completionsInMonthCount(DateTime monthAnchor) =>
      completionsInMonth(monthAnchor).values.fold(0, (a, b) => a + b);

  /// 某天完成的所有任务，按完成时间倒序；点击日历格查看当天明细用。
  /// F7：命中条件改为 [Task.isDoneOn]——重复任务当天完成但已被午夜重置为未完成
  /// 时，仍然要出现在「那天完成了什么」的明细里。
  List<Task> tasksCompletedOn(DateTime day) {
    final d = _dateOnly(day);
    final list = _tasks.where((t) => t.isDoneOn(d)).toList();
    list.sort((a, b) {
      final ca = a.completedAt ?? d;
      final cb = b.completedAt ?? d;
      return cb.compareTo(ca);
    });
    return list;
  }

  /// 某天到期的所有任务（未删除，含已完成灰显），按截止时间升序；
  /// 日历月/周视图展示当天任务、以及拖拽改期后定位目标日用。
  ///
  /// P3-C（v3.2.4 审计）：批量「清除截止」会保留重复规则但清掉 `dueDate`，
  /// 旧实现仅按 dueDate 命中日期，导致这种重复任务仍循环 / 仍提醒，却从日历
  /// 月 / 周 / 日视图完全消失。这里对其回退为 `repeatsOn(day)` 展示（与
  /// `isTaskEventOn` 的无截止重复任务口径一致），有 dueDate 的行为保持不变。
  ///
  /// P3-2（v3.2.5 审计）：回退分支补下界 `day >= 今天`。旧实现只有上界
  /// （repeatUntil / skipDates），daily 规则对任意日期恒为 true——一条「每天」
  /// 任务被清除截止后会在**全部历史月份**的每一天出现，并把历史日期的
  /// 「计划占时」重新计入。Task 模型没有 createdAt，无法精确回到创建日，
  /// 故以「当前日」为下界：清除截止后从今天起继续可见，不回填历史。
  ///
  /// P3-2（v3.2.6 审计）：**重复任务一律按循环规则判定**，`dueDate` 只作排序 /
  /// 展示时刻。旧实现对「带 dueDate 的重复任务」只做日期相等，于是同一条「每天」
  /// 任务会出现两套口径：
  /// - 有 dueDate（旧数据占位，或「一次性任务 → 编辑改成重复」保留了原截止日）
  ///   → 日历只在那一个占位日出现一次，之后每个循环日都不显示、计划占时只算一天；
  /// - 无 dueDate → 从今天起每个循环日都显示。
  /// 而 [isTaskEventOn]（今日列表 / 看板 / 小组件）本就在 dueDate 不匹配时继续走
  /// `repeatsOn`，两边对「今天有没有它」给出相反答案，用户会认为日历漏任务。
  /// 现统一为与 [isTaskEventOn] 同源；下界仍保留（v3.2.5 的「不回填历史」结论
  /// 不倒退，重复任务的完成历史由 doneDates / 热力图单独呈现）。
  List<Task> tasksDueOn(DateTime day) {
    final d = _dateOnly(day);
    final today = _dateOnly(DateTime.now());
    final list = _tasks.where((t) {
      if (t.deletedAt != null) {
        return false;
      }
      if (t.isRepeating) return !d.isBefore(today) && t.repeatsOn(d);
      return t.dueDate != null && _dateOnly(t.dueDate!) == d;
    }).toList();
    // 无 dueDate 的重复任务没有可比较的时刻，统一排在当天有时刻的任务之后。
    list.sort((a, b) {
      final ad = a.dueDate;
      final bd = b.dueDate;
      if (ad == null && bd == null) return a.title.compareTo(b.title);
      if (ad == null) return 1;
      if (bd == null) return -1;
      return ad.compareTo(bd);
    });
    return list;
  }

  // ===== 首页筛选（看板统计卡点击跳转）=====
  TaskFilter _taskFilter = TaskFilter.all;
  TaskFilter get taskFilter => _taskFilter;
  void setTaskFilter(TaskFilter f) {
    if (_taskFilter == f) return;
    _taskFilter = f;
    notifyListeners();
  }

  /// 看板/首页注册的「跳回首页」回调：统计卡点击后由 scaffold 切换 Tab。
  void Function()? _onRequestHome;
  set onRequestHome(void Function()? cb) => _onRequestHome = cb;
  void requestHomeWithFilter(TaskFilter f) {
    _taskFilter = f;
    _onRequestHome?.call();
    notifyListeners();
  }

  /// 看板两列分组：待办 / 已完成（保留列表原顺序）。
  Map<TaskStatus, List<Task>> get kanbanGroups {
    final map = {for (final s in TaskStatus.values) s: <Task>[]};
    for (final t in _tasks) {
      map[t.status]!.add(t);
    }
    return map;
  }

  /// 未完成任务的优先级分布（高/中/低），用于看板「优先级」进度条。
  Map<Priority, int> get priorityCounts {
    final map = {for (final p in Priority.values) p: 0};
    for (final t in _tasks) {
      if (!t.done) map[t.priority] = map[t.priority]! + 1;
    }
    return map;
  }

  /// 首页分区计数：逾期 / 今天 / 未来 / 每天 / 已完成。
  /// 口径与首页完全一致（按「天」比较截止日期，每日提醒任务单独成段、不参与日期切分），
  /// 供分享卡片直接复用，避免再依赖首页私有的 _dueDayDiff。
  Map<String, int> get sectionCounts {
    final now = DateTime.now();
    // P2-1：「结束重复」（repeatUntil = 昨天）后，重复任务不再属于「重复」分区，
    // 回落到日期分区——此前弹窗承诺「今天起不再出现」，首页却仍把它留在重复区。
    // 口径统一为 [Task.isRepeatEnded]，与首页 / 分享卡片 / 拖拽落点共用。
    bool inRepeat(Task t) => t.isRepeating && !t.isRepeatEnded(now);

    final stillRepeating = _tasks.where((t) => !t.done && inRepeat(t)).length;
    // 新P3-9：日差统一走 [_dueDayDiff]（比较键真源管道）。
    final overdue = _tasks.where((t) {
      if (t.done || inRepeat(t)) return false;
      return (_dueDayDiff(_effectiveDue(t, now), now) ?? 0) < 0;
    }).length;
    final today = _tasks.where((t) {
      if (t.done || inRepeat(t)) return false;
      final ed = _effectiveDue(t, now);
      return _dueDayDiff(ed, now) == 0 || ed == null;
    }).length;
    final future = _tasks.where((t) {
      if (t.done || inRepeat(t)) return false;
      final d = _dueDayDiff(_effectiveDue(t, now), now);
      return d != null && d > 0;
    }).length;
    final done = _tasks.where((t) => t.done).length;
    return {
      'overdue': overdue,
      'today': today,
      'future': future,
      'repeat': stillRepeating,
      'done': done,
    };
  }

  /// 首页分区任务列表：逾期 / 今天 / 未来 / 每天 / 已完成（各自已排序）。
  /// 与首页 [_section] 完全一致的分组与排序口径，供分享卡片列出「详细事件 / 任务」，
  /// 而非只有计数。置顶(pinned)任务在各分区内优先于 order / 截止时间排最前。
  Map<String, List<Task>> get homeTasks {
    final now = DateTime.now();
    // P2-1 / F6：重复分区口径统一为「仍在循环期内」（[Task.isRepeatEnded]），
    // 「结束重复」后的任务回落到日期分区，与 [sectionCounts] 完全一致。
    bool inRepeat(Task t) => t.isRepeating && !t.isRepeatEnded(now);

    // 未完成 + 非（仍在循环的）重复任务，按截止日期切分为 逾期 / 今天 / 未来。
    // F-5：已结束的重复任务用 [_effectiveDue] 中性化其过期占位截止日。
    final active = _tasks.where((t) => !t.done && !inRepeat(t)).toList();
    // 新P3-9：日差统一走 [_dueDayDiff]（比较键真源管道）。
    final overdue = active
        .where((t) => (_dueDayDiff(_effectiveDue(t, now), now) ?? 0) < 0)
        .toList()
      ..sort((a, b) {
        // 置顶优先；其次手动排序 order；最后截止时间早的排前（拖最久的排前）。
        // P3-1（v2.9.6 审计）：截止比较统一过 [dueCompareKey]——此前用完整时刻
        // `compareTo`，而排程排序（schedule_advisor）已归一为同一比较键，纯日期
        // 形态（00:00/23:59）在两处列表里的相对顺序可能相反。归一后同一份数据
        // 顺序一致，且截止口径改动只需动真源一处。
        final p = _comparePinned(a, b);
        if (p != 0) return p;
        final c = a.order.compareTo(b.order);
        if (c != 0) return c;
        return dueCompareKey(a.dueDate!).compareTo(dueCompareKey(b.dueDate!));
      });
    final today = active
        .where((t) {
          final ed = _effectiveDue(t, now);
          return _dueDayDiff(ed, now) == 0 || ed == null;
        })
        .toList()
      ..sort((a, b) {
        final p = _comparePinned(a, b);
        if (p != 0) return p;
        final c = a.order.compareTo(b.order);
        if (c != 0) return c;
        // 排序键：优先用截止时间；无截止但有开始时间时用开始时间；两者皆无排末。
        // P3-1（v2.9.6 审计）：同样过 [dueCompareKey] 归一（与 overdue/future 及
        // 排程排序同口径）。
        DateTime? keyA = a.dueDate ?? a.startDate;
        DateTime? keyB = b.dueDate ?? b.startDate;
        if (keyA == null && keyB == null) return 0;
        if (keyA == null) return 1;
        if (keyB == null) return -1;
        return dueCompareKey(keyA).compareTo(dueCompareKey(keyB));
      });
    final future = active.where((t) {
      final d = _dueDayDiff(_effectiveDue(t, now), now);
      return d != null && d > 0;
    }).toList()
      ..sort((a, b) {
        final p = _comparePinned(a, b);
        if (p != 0) return p;
        final c = a.order.compareTo(b.order);
        if (c != 0) return c;
        // P3-1（v2.9.6 审计）：同 [dueCompareKey] 归一。
        return dueCompareKey(a.dueDate!).compareTo(dueCompareKey(b.dueDate!));
      });
    // 重复任务单独成段，按提醒时刻升序（置顶优先，其次 order 优先）。
    final repeat = _tasks.where((t) => !t.done && inRepeat(t)).toList()
      ..sort((a, b) {
        final p = _comparePinned(a, b);
        if (p != 0) return p;
        final c = a.order.compareTo(b.order);
        if (c != 0) return c;
        return (a.repeatMinute ?? 24 * 60)
            .compareTo(b.repeatMinute ?? 24 * 60);
      });
    // 已完成统一进「已完成」（置顶优先，其次 order 优先）。
    final done = _tasks.where((t) => t.done).toList()
      ..sort((a, b) {
        final p = _comparePinned(a, b);
        if (p != 0) return p;
        return a.order.compareTo(b.order);
      });
    return {
      'overdue': overdue,
      'today': today,
      'future': future,
      'repeat': repeat,
      'done': done,
    };
  }

  /// 按「天」计算截止日期相对今天的差值（忽略时分秒）。
  /// 负数=逾期，0=今天，正数=未来，null=无截止。供分区与拖拽落点复用。
  static int? _dayDiff(DateTime? due) {
    if (due == null) return null;
    // P3-3（v3.2.0 审计）：日历日差走 UTC 零点，DST 切换日不偏一天。
    return calendarDaysBetween(DateTime.now(), due);
  }

  /// 置顶排序比较器：置顶(pinned=true)任务始终排在前（降序），与首页 home_screen 一致。
  static int _comparePinned(Task a, Task b) {
    if (a.pinned == b.pinned) return 0;
    return a.pinned ? -1 : 1;
  }

  /// 判断某任务在首页属于哪个分区（逾期/今天/未来/每天/已完成）。
  /// 与 [homeTasks] 的分组口径一致，供新建任务落点与拖拽写回 order 使用。
  String _sectionNameOf(Task t) {
    if (t.done) return 'done';
    // P2-1：已结束的重复任务回落到日期分区，与 [homeTasks] / [sectionCounts] 同源。
    if (t.isRepeating && !t.isRepeatEnded(DateTime.now())) return 'repeat';
    final d = _dayDiff(_effectiveDue(t, DateTime.now()));
    if (d == null) return 'today';
    if (d < 0) return 'overdue';
    if (d == 0) return 'today';
    return 'future';
  }

  /// F-5：某任务在「日期分区」判定中应使用的截止日。
  ///
  /// 已结束的重复任务（主动「结束重复」或自然到期）不再把那个早已过期的
  /// 「创建当天 23:59」占位截止日当作真实期限——否则它会以 `d < 0` 被永久归入
  /// 「逾期」分区，每天挂在列表里等用户手动完成 / 删除。
  /// 主动结束已在 [endRepeat] 里直接清空 dueDate；自然到期无法在数据层改写
  /// （判定是派生的），故在此统一中性化，两条路径口径一致。
  static DateTime? _effectiveDue(Task t, DateTime now) =>
      (t.isRepeating && t.isRepeatEnded(now)) ? null : t.dueDate;

  /// 新P3-9（v2.9.7 审计）：date-only 取日差的**单一实现**——比较键统一过
  /// [dueCompareKey]（纯日期形态归 date-only、带时刻保留）再落 date-only。
  /// 此前 [sectionCounts] / [homeTasks] 各自内联同名 `dayDiff` 闭包（两份
  /// 逐字相同的 `DateTime(y,m,d)` 取日差），与比较键真源并行——当前结果
  /// 恒等，但判据一旦调整（如 P3-13 的判秒统一）就会逐处漂移。
  static int? _dueDayDiff(DateTime? due, DateTime now) {
    if (due == null) return null;
    final k = dueCompareKey(due);
    // P3-3（v3.2.0 审计）：归一后的日期同样用 UTC 日历差。
    return calendarDaysBetween(now, k);
  }

  /// 专注会话回填：把某次专注时长（秒）累加到关联任务的 [Task.focusSecTotal]，
  /// 并持久化。任务已删除（不在 _tasks）则忽略。回调自 FocusProvider.addSession。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（旧实现 fire-and-forget `_persist()`，
  /// DB 异常时累计专注仅存内存、重启回退且零反馈）。专注回调（main 的
  /// onFocusRecorded）仍是 void 契约，暂不消费返回值——失败由顶部横幅与后续
  /// 任意成功写入的全量替换自愈，与任务侧「修改类写入口不内存回滚」口径一致。
  Future<bool> addFocusSec(String taskId, int sec) async {
    if (sec <= 0) return true;
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    _tasks[i] = _tasks[i].copyWith(
      focusSecTotal: _tasks[i].focusSecTotal + sec,
    );
    notifyListeners();
    return _persist();
  }

  /// P2-9（v2.9.6 审计）：与 [addFocusSec] **对称**的扣减——专注记录被删除时
  /// 同步扣掉任务累计专注。此前只加不减：删除记录不扣减，而「撤销删除」走
  /// `addSession` 又回填一次，任务的「已专注」凭空多出一段，直接污染详情页
  /// 「预估 vs 实际」偏差与排程建议等下游口径。结果夹到 0，防御重复扣减与脏
  /// 数据；任务已删除则忽略。回调自 FocusProvider.removeSession。
  ///
  /// P2-2（v3.0.7 审计）：同 [addFocusSec] 透传落盘结果。
  Future<bool> removeFocusSec(String taskId, int sec) async {
    if (sec <= 0) return true;
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    _tasks[i] = _tasks[i].copyWith(
      focusSecTotal: _tasks[i].focusSecTotal - sec > 0
          ? _tasks[i].focusSecTotal - sec
          : 0,
    );
    notifyListeners();
    return _persist();
  }

  /// 拖拽重排某分区内的任务顺序：把分区当前显示列表的 [oldIndex] 移到 [newIndex]，
  /// 并把它及其后续任务的 [Task.order] 顺次写为 1,2,3…，使手动顺序持久化（order 优先于日期排序）。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（下标守卫不命中 = 无操作 → true）。
  Future<bool> reorderTasks(String section, int oldIndex, int newIndex) async {
    final list = homeTasks[section];
    if (list == null || list.isEmpty) return true;
    if (oldIndex < 0 || oldIndex >= list.length) return true;
    if (newIndex < 0 || newIndex > list.length) return true;
    final reordered = List<Task>.from(list);
    // Flutter ReorderableListView 的 newIndex 系「移除后」下标，下移需 -1 对齐。
    final insertAt = oldIndex < newIndex ? newIndex - 1 : newIndex;
    if (insertAt < 0 || insertAt >= reordered.length) return true;
    final moved = reordered.removeAt(oldIndex);
    reordered.insert(insertAt, moved);
    for (var i = 0; i < reordered.length; i++) {
      final t = reordered[i];
      final idx = _tasks.indexWhere((x) => x.id == t.id);
      if (idx != -1) {
        _tasks[idx] = _tasks[idx].copyWith(order: (i + 1).toDouble());
      }
    }
    notifyListeners();
    return _persist();
  }

  /// F-12：对外暴露的「偏好已变更，请重建」入口。
  ///
  /// 备份恢复（[backup_sheet]）写回 SharedPreferences 后需要让设置面板立刻反映新值，
  /// 此前 UI 层直接调 `Provider.of<TaskProvider>(...).notifyListeners()`——
  /// notifyListeners 是 ChangeNotifier 的 **protected** 成员，外部调用会触发
  /// analyzer 的 invalid_use_of_protected_member（当前能跑，但破坏封装、
  /// 依赖框架的内部容忍）。这里给出公开方法，语义也更明确。
  void refreshAfterPrefs() => notifyListeners();

  /// 把任务在 待办/已完成 之间移动（看板拖拽 / 点击切换）。
  ///
  /// P2-1（v3.0.5 审计）：返回落盘是否成功（任务不存在 = false；已是请求态 =
  /// true 幂等早退）。既有调用方均为 fire-and-forget（不 await），签名从 void
  /// 改为 Future<bool> 对它们零影响；通知「完成」action（main._doComplete）按
  /// 本结果决定是否弹「已完成 ✓」，DB 异常不再谎报成功。
  /// [force]（P3-3，v3.0.8 审计）：通知「完成重试」的跨进程重放入口——冷启动后
  /// `load()` 已把任务重载为**未完成**（上一次 `_persist()` 失败就没写进去），
  /// 按完成意图重放必须真正写一次盘；而上面的「已是请求态 → return true」幂等
  /// 早退会拿到假成功（内存态没变、盘上也没变，却回报成功）。force=true 时
  /// 命中幂等分支也走一次 `_persist()`（与 restoreTaskSnapshotPersisted 的
  /// identical 分支同型修复，v3.0.6）。App 内调用方一律不传（保持幂等语义）。
  Future<bool> setStatus(String id, TaskStatus s, {bool force = false}) async {
    final i = _tasks.indexWhere((t) => t.id == id);
    if (i == -1) return false;
    final cur = _tasks[i];
    if (cur.status == s) {
      // 幂等早退（v3.0.5 固化口径）；force = 真正重试落盘（见方法注释）。
      if (force) return _persist();
      return true;
    }
    final now = DateTime.now();
    var next = cur.copyWith(
      status: s,
      completedAt: s == TaskStatus.done ? now : null,
      // F7：完成/取消完成同步维护 occurrence 级完成历史。
      doneDates: _withDoneDate(cur, s == TaskStatus.done, now),
    );
    // P2-1（v2.9.1 审计）：完成与跳过互斥——看板拖拽 / 点击是首页勾选之外的
    // 另一个完成入口，此前同样只写 doneDates 不清当日 skipDates，导致同一天双双
    // 命中（撤销跳过后 `isDoneOn` 仍判完成、提醒不回弹）。
    if (s == TaskStatus.done) {
      next = _clearSkipFor(next, now);
      // P3-1″（v3.3.0 审计）：完成态改写会清掉当天的跳过 —— 那张「跳过时
      // 被清掉的完成态」凭据随之过期，必须同步作废，否则下一次撤销跳过会
      // 把这份旧完成态复活（统计 / 连续天数虚增）。
      _dropSkipUndoFor(id, now);
    }
    _tasks[i] = next;
    if (_tasks[i].isRepeating) {
      _rescheduleRepeatOnCompletion(_tasks[i]);
    } else {
      _reconcileDeadlineOnCompletion(_tasks[i]);
    }
    notifyListeners();
    return _persist();
  }

  /// 按 id 取任务（详情页实时读取用）。找不到返回 null。
  Task? byId(String id) {
    for (final t in _tasks) {
      if (t.id == id) return t;
    }
    return null;
  }

  /// P3-10（v2.9.4 审计）：把任务整体回滚为 [snapshot] 捕获时的状态（撤销改状态）。
  ///
  /// 必须用快照**整体替换**而非反向再调一次 [setStatus]：setStatus 会写
  /// completedAt（取 now）、追加 doneDates、清理 skipDates，这些都无法靠
  /// 「再切一次」精确还原（时间戳与列表内容已丢），撤销后任务会静默偏移。
  /// 找不到该任务（已删除）时返回 false 不抛错（P2-2，v2.9.6 审计）。
  ///
  /// P2-4（v2.9.6 审计）：写回前先取消该任务**当前**的全部提醒，再按快照统一
  /// 重排。原实现只走 `_reconcileDeadlineOnCompletion`——它仅在
  /// `dueDate.isAfter(now)` 时 schedule、**从不 cancel**，于是「日历把逾期任务
  /// 拖到明天（改期时已挂明天闹钟）→ 10 秒内撤销回逾期快照」时，明天的提醒
  /// 仍然存活（含应用内兜底定时器）——幽灵提醒。先 cancel 再重排对全部场景
  /// 安全：快照未到期 → reconcile 重新 schedule；快照已完成 / 已逾期 → 本就
  /// 不该有在途提醒；重复任务 → 重排链路按快照重挂。
  ///
  /// U3-4（v3.0.8 审计）：本方法（`restoreTaskSnapshot`，丢弃 `_persist()`
  /// 结果的「存在语义」公共版）**已删除**——v3.0.8 起三处生产调用全部迁到
  /// 下面的 [restoreTaskSnapshotPersisted]，全仓 lib/ 已无调用者，仅测试在用。
  /// 留着它，下一次新增撤销入口很容易再次拿到「恒 true」的假成功（DB 异常时
  /// 内存撤销已生效、盘上没变，却回报成功）。测试统一改走 persisted 版。

  /// P2-1（v3.0.5 审计）：通知「撤销完成」action 专用——应用快照并**等待落盘
  /// 结果**。返回值语义：false = 任务不存在（快照失效）**或**落盘失败；
  /// true = 快照已应用且落盘成功。App 内撤销横幅走 [taskUndoAction]
  /// （widgets/task_toggle_undo.dart，消费本方法的落盘语义三分支），本方法
  /// 另供通知场景按结果决定是否弹「已撤销完成」——DB 异常不再谎报成功。
  ///
  /// N18（v3.0.9 审计）：上文原称「App 内撤销横幅继续用 restoreTaskSnapshot」，
  /// 该 API 已于 U3-4（v3.0.8）删除，注释与现状相反——改写为如实记载，
  /// 防止后来者按死 API 名找实现。
  ///
  /// P3-1（v3.0.6 审计）：identical 早退分支改为**真正重试落盘**——旧实现
  /// 「已安装过即 return true」假设「装了就是落了」，而 DB 异常路径下首次
  /// 安装后 `_persist()` 返回 false、`_tasks[i]` 恰是快照对象本身，main
  /// 归还快照后的第二次撤销会命中 identical 直接拿到 true：用户得到
  /// 「已撤销完成」的假确认，库里仍是完成态。重复调用本应只是多写一遍相同
  /// 状态（幂等），改为重试后成功路径行为不变、失败路径不再假成功。
  /// P3-2（v3.2.7 审计）：[keepSnooze] 透传给 [_installTaskSnapshot]。
  ///
  /// occurrence-only 的撤销（日历日期弹层里对未来循环日的勾选）必须与
  /// [markOccurrenceDone] 的 `cancelCurrent: false` 同口径：未来日操作不波及
  /// 今天。旧实现撤销走整体快照安装，[`_cancelRemindersFor`] 无条件撤 snooze 段
  /// → 用户在对「明天」标记完成后 10 秒内点撤销，今天已挂的「稍后提醒」被静默
  /// 撤掉且不会重建（[NotificationService.cancel] 默认 keepSnooze:false）。
  ///
  /// P3-1（v3.2.8 审计）：[keepRepeatSlots] 透传给 [_installTaskSnapshot]——
  /// 上一轮只保住了 snooze 段，`cancelRepeatReminder` 仍撤 0..7 号重复槽位
  /// （含今天已展示的那条），已展示的通知不会重建。见 [_cancelRemindersFor]。
  Future<bool> restoreTaskSnapshotPersisted(Task snapshot,
      {bool keepSnooze = false, bool keepRepeatSlots = false}) async {
    final i = _tasks.indexWhere((t) => t.id == snapshot.id);
    if (i == -1) return false;
    if (identical(_tasks[i], snapshot)) return _persist();
    _installTaskSnapshot(snapshot, i,
        keepSnooze: keepSnooze, keepRepeatSlots: keepRepeatSlots);
    return _persist();
  }

  /// P2-1（v3.0.5 审计）：[restoreTaskSnapshot] 与
  /// [restoreTaskSnapshotPersisted] 的共用安装体（内存替换 + 提醒重排 +
  /// notifyListeners）。撤提醒 / 重排的唯一责任点保持收口在两个公开入口
  /// （U3-3，v3.0.4 审计：cancelCurrent: false，撤一轮）。
  void _installTaskSnapshot(Task snapshot, int i,
      {bool keepSnooze = false, bool keepRepeatSlots = false}) {
    _tasks[i] = snapshot;
    // P3-1″（v3.3.0 审计）：整体快照覆写后，快照之前的跳过凭据不再对应当前状态。
    _dropSkipUndoForTask(snapshot.id);
    // 与 setStatus 保持同一套副作用口径：状态变了，提醒与重复锚点要跟着重排。
    // P2-4（v2.9.6 审计）：先撤在途，再重排。
    // U3-3（v3.0.4 审计）：重复任务分支此前在 _rescheduleRepeatOnCompletion 内
    // **再撤一次**——同一操作双重撤提醒，幂等无害但属无谓的插件 IPC 往返，也让
    // 「谁负责撤」的读代码心智负担变重。现 cancelCurrent: false，撤的唯一责任点
    // 收口到本入口这一次（对非重复任务同样必要：_reconcileDeadlineOnCompletion
    // 从不 cancel，「改期已挂明日闹钟 → 撤销回逾期快照」的幽灵提醒场景靠入口撤兜住）。
    _cancelRemindersFor(snapshot.id,
        keepSnooze: keepSnooze, keepRepeatSlots: keepRepeatSlots);
    if (_tasks[i].isRepeating) {
      // P3-1（v3.2.8 审计）：未撤重复槽时也不能漏重排——`_armedSignatures`
      // 里记的是「标记完成」时那次下发的落点，签名随 doneDates 变化而不匹配，
      // 于是这里会真实重算并覆盖落点，只是不先撤「今天已展示」的旧槽。
      _rescheduleRepeatOnCompletion(_tasks[i], cancelCurrent: false);
    } else {
      _reconcileDeadlineOnCompletion(_tasks[i]);
    }
    notifyListeners();
  }

  /// 切换某任务的某个子任务勾选态，并持久化。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（任务不存在 = false；旧实现
  /// fire-and-forget，DB 异常时勾选仅存内存、重启回退且零反馈）。
  Future<bool> toggleSubTask(String taskId, String subId) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    final subs = _tasks[i].subtasks.map((s) {
      return s.id == subId ? s.copyWith(done: !s.done) : s;
    }).toList();
    _tasks[i] = _tasks[i].copyWith(subtasks: subs);
    notifyListeners();
    return _persist();
  }

  /// P2-1（v3.0.5 审计）：返回落盘是否成功（任务不存在 = false）。既有调用方
  /// 均为 fire-and-forget，签名变化对它们零影响。
  Future<bool> toggleDone(String id) async {
    final i = _tasks.indexWhere((t) => t.id == id);
    if (i == -1) return false;
    final now = DateTime.now();
    final willDone = !_tasks[i].done;
    var next = _tasks[i].copyWith(
      status: willDone ? TaskStatus.done : TaskStatus.todo,
      completedAt: willDone ? now : null,
      // F7：完成/取消完成同步维护 occurrence 级完成历史。
      doneDates: _withDoneDate(_tasks[i], willDone, now),
    );
    // P2-1（v2.9.1 审计）：完成与跳过互斥。v2.9.1 的 P3-3 只把互斥做进
    // [markOccurrenceDone]（详情页弹层专用），而首页 / 今日页勾选走的是本方法——
    // 「本次跳过」后再勾选完成会同时命中 doneDates 与 skipDates：撤销跳过后当天仍被
    // `isDoneOn` 判为已完成、提醒不回弹、完成统计虚计（状态机矛盾，用户可见的 UI 说谎）。
    // 这里与弹层同口径：勾选完成时原子移除当日的「跳过一次」。
    if (willDone) {
      next = _clearSkipFor(next, now);
      // P3-1″（v3.3.0 审计）：同 setStatus —— 完成清掉跳过时作废过期凭据。
      _dropSkipUndoFor(id, now);
    }
    _tasks[i] = next;
    // 重复任务完成/取消完成：重排重复提醒。当天已完成则跳过今日（不弹今天提醒），
    // 否则照常挂今日；同一通知 id 覆盖掉旧闹钟。
    if (_tasks[i].isRepeating) {
      _rescheduleRepeatOnCompletion(_tasks[i]);
    } else {
      _reconcileDeadlineOnCompletion(_tasks[i]);
    }
    notifyListeners();
    return _persist();
  }

  /// 切换任务置顶/星标状态：置顶任务在所属分区内固定排最前（优先于手动 order）。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（任务不存在 = false）。
  /// U-11③（v3.1.2 审计）：注释更实——A5（v3.1.1 功能增强）起已有三个 App 内
  /// 接线入口：任务详情页置顶按钮、首页多选批量 /pin、命令面板 `/pin`；
  /// 本签名自 v3.0.7 起即为透传语义，入口开箱即用。
  Future<bool> togglePinned(String id) async {
    final i = _tasks.indexWhere((t) => t.id == id);
    if (i == -1) return false;
    _tasks[i] = _tasks[i].copyWith(pinned: !_tasks[i].pinned);
    notifyListeners();
    return _persist();
  }

  /// 把 DateTime 格式化为 yyyy-MM-dd（date-only），与 [Task.skipDates] 的存储格式一致。
  static String _ymd(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// 在 [t.doneDates] 中加入 / 移除 [day]（date-only），保持升序去重。
  /// F7：occurrence 级完成历史的唯一写入口，供完成态切换与循环日「标记完成」共用。
  /// F-7：写回前统一过一遍滚动保留窗口（见 [Task.pruneHistory]），
  /// 避免「每天」任务用几年后把上千条历史内联进单任务 JSON（写放大）。
  static List<String> _withDoneDate(Task t, bool done, DateTime day) {
    final key = _ymd(DateTime(day.year, day.month, day.day));
    final set = <String>{...t.doneDates};
    if (done) {
      set.add(key);
    } else {
      set.remove(key);
    }
    final out = set.toList()..sort();
    return Task.pruneHistory(out, day) ?? out;
  }

  /// 「完成 / 跳过互斥」的写盘助手（P2-1 / U1-1，v2.9.1 审计）。
  ///
  /// [Task.skipDates] 与 [Task.doneDates] 是同一「日」上的两种互斥状态：同一天既算
  /// 「跳过」又算「已完成」时，撤销跳过之后当天仍被 `isDoneOn` 判为已完成、提醒不回弹、
  /// 完成统计虚计——状态机自相矛盾，且是用户可见的 UI 说谎。此前互斥只做在
  /// [markOccurrenceDone] 一个入口（弹层专用），首页勾选（[toggleDone]）、看板拖拽
  /// （[setStatus]）与反向的 [skipOccurrence] 全都绕过去了。
  /// 这里把「清掉某日的 skipDates」与「清掉某日的 doneDates」各收成一个助手，
  /// 让四个入口共用同一口径。返回新任务；无该日记录时原样返回（不触发无谓 copyWith）。
  static Task _clearSkipFor(Task t, DateTime day) {
    final key = _ymd(day);
    if (!t.skipDates.contains(key)) return t;
    final rest = t.skipDates.where((s) => s != key).toList();
    final nextSkips = Task.pruneHistory(rest, day) ?? rest;
    return _alignExplicitPauseWindowToSkips(
        t, t.copyWith(skipDates: nextSkips), day);
  }

  /// U-2（v3.3.5 审计）：从跳过集合移除窗口内某日后，同步收缩/清除显式
  /// [Task.pausedUntil]，使「已暂停至 X」的窗口元数据与实际跳过范围一致。
  ///
  /// 旧实现（`unskipOccurrence` 只删 `skipDates`、`_clearSkipFor` 也不动窗口字段）
  /// 允许「`pausedUntil` 仍是 12/31、但 12/31 已被撤销跳过而重新出现」——
  /// `pausedToday` / `pauseDisplay` 只看显式字段不看 `skipDates`，详情页与角标
  /// 继续报「已暂停至 12/31」，终点当天任务却照常出现（PROBE-E1）。
  ///
  /// 口径（报告 U-2 建议）：仅当移除日位于**未过期显式窗口** `[today, pd.end]`
  /// 内时，取窗口内仍被跳过的最晚循环日作为新 `pausedUntil`；窗口内已无被跳过的
  /// 循环日则置 null（若窗口外仍有孤立手动跳过，`pauseDisplay` 自然回落为
  /// `derived: true` 的「已跳过至…」，恢复入口仍可达且终点与实际一致）。
  /// 窗口外移除、`pausedUntil == null` 或派生跳过态原样返回，保持幂等无副作用。
  static Task _alignExplicitPauseWindowToSkips(
      Task before, Task afterSkipsRemoved, DateTime removedDay) {
    final pd = before.pauseDisplay;
    if (pd == null || pd.derived) return afterSkipsRemoved;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final d0 = DateTime(removedDay.year, removedDay.month, removedDay.day);
    if (d0.isBefore(today) || d0.isAfter(pd.end)) return afterSkipsRemoved;
    // 防御手改备份写入超远终点：扫描上限与 pauseDisplay 推导一致（3 年）。
    final limit = addCalendarDays(today, 366 * 3);
    final scanEnd = pd.end.isAfter(limit) ? limit : pd.end;
    final remaining = afterSkipsRemoved.skipDates.toSet();
    DateTime? lastSkipped;
    for (var d = today; !d.isAfter(scanEnd); d = addCalendarDays(d, 1)) {
      if (afterSkipsRemoved.occursOnIgnoringSkip(d) &&
          remaining.contains(_ymd(d))) {
        lastSkipped = d;
      }
    }
    final nextPausedUntil = lastSkipped == null ? null : _ymd(lastSkipped);
    if (nextPausedUntil == before.pausedUntil) return afterSkipsRemoved;
    return afterSkipsRemoved.copyWith(pausedUntil: nextPausedUntil);
  }

  /// P3-3（v3.3.3 审计）：按 [ruleSource] 规则清理 [skipDates] 中「今天及未来」
  /// 且在该规则下**不是循环日**的跳过键。
  ///
  /// 背景：v3.3.1 及更早版本允许在「非循环日已完成」的重复任务上点「仅此一次改期」，
  /// 经 `skipOccurrence` 把非循环日写进 `skipDates`（导入 / 手改备份也可带入）。
  /// v3.3.3 的 U-3 修复只在详情页「忽略」这类键（`isRepeatingToday &&`），数据本身
  /// 未清：一旦用户把规则改到覆盖该日（如「每周一」改「每天」），`repeatsOn` 只查
  /// `skipDates.contains` → 旧键立刻复活为真跳过，任务当天静默消失并反手显示
  /// 「今天已跳过」。
  ///
  /// [ruleSource] 取谁决定清理基准（关键口径）：
  /// - **规则变更**（`_applyTaskUpdate`）传 `old`（编辑前规则）：清掉「旧规则下本
  ///   就不是循环日」的存量脏键（如每周一任务上的周五键）。若误按新规则 `next` 判，
  ///   改成每天后周五已是循环日，脏键会被判为合法而保留、当场复活；而在旧规则下
  ///   就是合法循环日的用户手动跳过不属于脏键，予以保留。
  /// - **导入规范化 / load() 自愈**传任务自身：清掉当前规则下非循环日的跳过键。
  ///
  /// 过去（< 今天）的跳过键一律视为历史记录保留。
  static List<String> _pruneNonCycleFutureSkips(
      Task ruleSource, List<String> skipDates) {
    if (skipDates.isEmpty) return skipDates;
    final now = DateTime.now();
    final todayKey = _ymd(DateTime(now.year, now.month, now.day));
    final kept = <String>[];
    for (final s in skipDates) {
      if (s.compareTo(todayKey) < 0) {
        kept.add(s); // 过去的历史跳过键保留
        continue;
      }
      final d = _parseYmdSafe(s);
      if (d != null && ruleSource.occursOnIgnoringSkip(d)) kept.add(s);
    }
    return kept.length == skipDates.length ? skipDates : kept;
  }

  static bool _repeatRuleChanged(Task a, Task b) =>
      a.repeat != b.repeat ||
      a.repeatUntil != b.repeatUntil ||
      a.repeatInterval != b.repeatInterval ||
      a.repeatAnchor != b.repeatAnchor ||
      !_listEq(a.repeatWeekdays, b.repeatWeekdays) ||
      a.monthlyDay != b.monthlyDay ||
      a.monthlyWeekday != b.monthlyWeekday ||
      a.monthlyWeekIndex != b.monthlyWeekIndex ||
      a.monthlyFromEnd != b.monthlyFromEnd;

  /// P3-3（v3.3.3 审计）：`load()` 启动自愈——清理存量数据库里「今天及未来」的
  /// 非循环日 skip 键，返回是否有改动（由 `load()` 并入 `_persistTasksOnly()`）。
  /// 不放进 `restoreFromJson`：备份恢复须逐字段保真，恢复后仍有详情页 U-3 守卫
  /// 与下次编辑 / 冷启动自愈兜底。
  bool _healNonCycleFutureSkips() {
    var changed = false;
    for (var i = 0; i < _tasks.length; i++) {
      final t = _tasks[i];
      if (t.skipDates.isEmpty) continue;
      final cleaned = _pruneNonCycleFutureSkips(t, t.skipDates);
      if (cleaned.length != t.skipDates.length) {
        _tasks[i] = t.copyWith(skipDates: cleaned);
        changed = true;
      }
    }
    return changed;
  }

  /// P3-1（v3.3.4 审计）：求 [windowEnd] 之后**紧邻的连续被跳过循环日段**的键集。
  ///
  /// 「从 windowEnd 后第一个循环日起，按规则顺序连续都在 [skipDates] 内」的键是
  /// 暂停窗口（或缩窗残留）的典型指纹；一旦遇到第一个未跳过的循环日立即停止——
  /// 因此「窗口外孤立手动跳过某天」（其后紧邻循环日未被跳过，或段中遇到未跳过
  /// 循环日断开）不会被连带清掉。扫描上限与 [Task.pausedUntilDate] 推导一致（3 年）。
  static Set<String> _trailingWindowResidualKeys(
    Task ruleSource,
    DateTime windowEnd,
    Iterable<String> skipDates,
  ) {
    final present = skipDates.toSet();
    if (present.isEmpty) return const <String>{};
    final remove = <String>{};
    final limit = addCalendarDays(windowEnd, 366 * 3);
    for (var d = addCalendarDays(windowEnd, 1);
        !d.isAfter(limit);
        d = addCalendarDays(d, 1)) {
      if (!ruleSource.occursOnIgnoringSkip(d)) continue;
      final k = _ymd(d);
      if (!present.contains(k)) break;
      remove.add(k);
    }
    return remove;
  }

  /// P3-2（v3.3.6 审计）：求 [windowEnd] 之后「带空洞尾巴」的存量残留键集。
  ///
  /// v3.3.5 的 P3-2 缺陷会把存量残留 `pausedUntil=+2 / skip=+0..+5` 缩短到 +1 后
  /// 留下 `pausedUntil=+1 / skip=+0,+1,+3,+4,+5`（PROBE-F1）：`windowEnd` 之后
  /// 第 1 个循环日（+2）未跳过（空洞），但紧接着从第 2 个循环日起有长度 ≥ 3 的
  /// 连续被跳过循环日段（如 +3..+5）。
  ///
  /// 判据（严格三条件，且只在一次性迁移里跑）：
  /// 1. `[today, windowEnd]` 窗口内被跳过的循环日数 **≥ 2**（确属持续多日的活跃暂停窗口）；
  /// 2. `windowEnd` 之后第 1 个循环日**不在** `skipDates`（空洞打断普通连续段指纹）；
  /// 3. 紧随其后从第 2 个循环日开始的连续被跳过循环日段长度 **≥ 3**；
  ///
  /// U-2（v3.3.7 审计）：旧阈值为「窗口内 ≥1 且尾巴 ≥2」，会把「暂停到明天
  /// （`+0,+1`）+ 手动跳过后天、大后天（`+3,+4`，中间 `+2` 不跳）」误判为残留删键。
  /// 收紧为「窗口内 ≥2 且尾巴 ≥3」后，该典型合法连跳形态（v3.3.7 报告 U-2 反例）
  /// 不再被触碰，同时真实 v3.3.5 断裂残留（如 `pausedUntil=+1 / skip=+0,+1,+3..+5`）
  /// 仍命中迁移。启发式对「连跳 ≥3 天且恰好留 1 天空洞」的极端手动组合仍存在一次性
  /// 取舍边界，已在此披露；迁移只跑一次（由 `_kPauseWindowHoleTailHealed` 门控），
  /// 重试走冻结基线保护（P3-3），不在运行期或恢复路径重复执行。
  static Set<String> _holeTailWindowResidualKeys(
    Task ruleSource,
    DateTime windowEnd,
    Iterable<String> skipDates,
  ) {
    final present = skipDates.toSet();
    if (present.isEmpty) return const <String>{};
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    var windowSkipCount = 0;
    for (var d = today; !d.isAfter(windowEnd); d = addCalendarDays(d, 1)) {
      if (ruleSource.occursOnIgnoringSkip(d) && present.contains(_ymd(d))) {
        windowSkipCount++;
      }
    }
    if (windowSkipCount < 2) return const <String>{};

    final limit = addCalendarDays(windowEnd, 366 * 3);
    DateTime? firstAfter;
    for (var d = addCalendarDays(windowEnd, 1);
        !d.isAfter(limit);
        d = addCalendarDays(d, 1)) {
      if (ruleSource.occursOnIgnoringSkip(d)) {
        firstAfter = d;
        break;
      }
    }
    if (firstAfter == null || present.contains(_ymd(firstAfter))) {
      return const <String>{};
    }
    final tail = <String>{};
    for (var d = addCalendarDays(firstAfter, 1);
        !d.isAfter(limit);
        d = addCalendarDays(d, 1)) {
      if (!ruleSource.occursOnIgnoringSkip(d)) continue;
      final k = _ymd(d);
      if (!present.contains(k)) break;
      tail.add(k);
    }
    return tail.length >= 3 ? tail : const <String>{};
  }

  /// 未过期显式暂停窗口的有效终点（`min(pausedUntil, repeatUntil)`），非有效显式窗口
  /// 或 `skipDates` 为空时返回 null。供迁移计划与恢复收口共用同一夹取口径。
  static DateTime? _windowEndForExplicitPause(Task t, DateTime today) {
    if (t.skipDates.isEmpty || t.pausedUntil == null) return null;
    if (!t.isRepeating || t.repeatEnded) return null;
    final pu = _parseYmdSafe(t.pausedUntil!);
    if (pu == null || pu.isBefore(today)) return null;
    final u = t.repeatUntil == null ? null : _parseYmdSafe(t.repeatUntil!);
    return (u != null && u.isBefore(pu)) ? u : pu;
  }

  // P3-3（v3.3.6 审计）：迁移计划的持久化读写与执行。每个迁移计划是
  // `{taskId: (baseline: 迁移前 skipDates, drop: 计划删除的残留键)}`（类型见顶层 typedef）。
  Map<String, WindowResidualPlanEntry> _planExplicitWindowResidualTruncation() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final out = <String, WindowResidualPlanEntry>{};
    for (final t in _tasks) {
      final we = _windowEndForExplicitPause(t, today);
      if (we == null) continue;
      final drop = _trailingWindowResidualKeys(t, we, t.skipDates).toList()
        ..sort();
      if (drop.isNotEmpty) {
        final base = t.skipDates.toList()..sort();
        out[t.id] = (baseline: base, drop: drop);
      }
    }
    return out;
  }

  Map<String, WindowResidualPlanEntry> _planHoleTailWindowResidualTruncation() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final out = <String, WindowResidualPlanEntry>{};
    for (final t in _tasks) {
      final we = _windowEndForExplicitPause(t, today);
      if (we == null) continue;
      final drop = _holeTailWindowResidualKeys(t, we, t.skipDates).toList()
        ..sort();
      if (drop.isNotEmpty) {
        final base = t.skipDates.toList()..sort();
        out[t.id] = (baseline: base, drop: drop);
      }
    }
    return out;
  }

  Map<String, WindowResidualPlanEntry> _readWindowMigrationPlan(
      SharedPreferences prefs, String key) {
    final out = <String, WindowResidualPlanEntry>{};
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return out;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return out;
      decoded.forEach((k, v) {
        if (k is! String || v is! Map) return;
        final b = v['baseline'];
        final d = v['drop'];
        if (b is! List || d is! List) return;
        final base = b.whereType<String>().toList();
        final baseSet = base.toSet();
        final drop = d
            .whereType<String>()
            .where(baseSet.contains)
            .toSet()
            .toList()
          ..sort();
        if (base.isNotEmpty && drop.isNotEmpty) {
          out[k] = (baseline: base, drop: drop);
        }
      });
    } catch (e) {
      AppLog.d('[TaskProvider] 读取暂停残留迁移基线失败（忽略）：$e');
    }
    return out;
  }

  Future<void> _writeWindowMigrationPlan(
    SharedPreferences prefs,
    String key,
    Map<String, WindowResidualPlanEntry> plan,
  ) async {
    try {
      if (plan.isEmpty) {
        if (prefs.containsKey(key)) await prefs.remove(key);
      } else {
        await prefs.setString(
          key,
          jsonEncode({
            for (final e in plan.entries)
              e.key: <String, dynamic>{
                'baseline': e.value.baseline,
                'drop': e.value.drop,
              },
          }),
        );
      }
    } catch (e) {
      AppLog.d('[TaskProvider] 写入暂停残留迁移基线失败：$e');
    }
  }

  bool _applyWindowMigrationPlan(
    Map<String, WindowResidualPlanEntry> plan, {
    required bool isRetry,
  }) {
    var changed = false;
    for (final entry in plan.entries) {
      final i = _tasks.indexWhere((t) => t.id == entry.key);
      if (i == -1) continue;
      final t = _tasks[i];
      final dropSet = <String>{};
      if (!isRetry) {
        dropSet.addAll(entry.value.drop);
      } else {
        final curSet = t.skipDates.toSet();
        final baseSet = entry.value.baseline.toSet();
        final sameBaseline =
            curSet.length == baseSet.length && curSet.containsAll(baseSet);
        if (sameBaseline) {
          // DB 从未收到本次会话截断后的整表快照：drop 仍是未落库的存量残留。
          dropSet.addAll(entry.value.drop);
        } else {
          // 本会话已有截断后的整表快照写入 DB（或用户已改动跳过集合）：
          // drop 中仍留在当前 skipDates 的键只可能是用户截断后重新手动跳过的，
          // 一律保留，宁可少清残留也不静默删用户操作（P3-3 核心不变式）。
          AppLog.d('[TaskProvider] 暂停残留迁移重试：任务 ${entry.key} '
              'skipDates 已偏离基线，跳过该任务以保护会话内用户操作');
          continue;
        }
      }
      final cleaned =
          t.skipDates.where((s) => !dropSet.contains(s)).toList();
      if (cleaned.length != t.skipDates.length) {
        _tasks[i] = t.copyWith(skipDates: cleaned);
        changed = true;
      }
    }
    return changed;
  }

  // ── U-4（v3.3.6 审计）窗口内显式撤销集合持久化 / P2-1（v3.3.7 审计）恢复提示计数 ──

  /// P2-1（v3.3.7 审计）：统计备份任务中「未过期显式窗口外带紧邻连续跳过段或空洞尾巴」
  /// 的任务条数，仅供恢复结果提示使用——**绝不**据此自动删键。
  /// U-1（v3.3.8 审计）：同时回传第一条命中任务 id，供提示里的「查看」动作直达详情页。
  static ({int count, String? firstId}) _scanSuspectedWindowResidualTasks(
      Iterable<Task> tasks) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    var count = 0;
    String? firstId;
    for (final t in tasks) {
      final we = _windowEndForExplicitPause(t, today);
      if (we == null) continue;
      final hasTrailing =
          _trailingWindowResidualKeys(t, we, t.skipDates).isNotEmpty;
      final hasHoleTail =
          _holeTailWindowResidualKeys(t, we, t.skipDates).isNotEmpty;
      if (hasTrailing || hasHoleTail) {
        count++;
        firstId ??= t.id;
      }
    }
    return (count: count, firstId: firstId);
  }

  Map<String, Set<String>> _prunePauseExplicitUnskipsMap() {
    final byId = <String, Task>{for (final t in _tasks) t.id: t};
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final out = <String, Set<String>>{};
    for (final e in _pauseExplicitUnskips.entries) {
      final t = byId[e.key];
      if (t == null || t.pausedUntil == null) continue;
      final pd = t.pauseDisplay;
      if (pd == null || pd.derived) continue;
      final kept = <String>{};
      for (final k in e.value) {
        final d = _parseYmdSafe(k);
        if (d == null || d.isBefore(today) || d.isAfter(pd.end)) continue;
        // U-4（v3.3.6 审计）：这里刻意**不**要求 `d` 在「当前规则」下是循环日——
        // 规则往返（daily → 每周一 → daily）的中间规则恰好不含该日时，该撤销记录
        // 正是需要在改回原规则时继续生效的依据。只要窗口仍覆盖该日且当前未被跳过即保留。
        if (!t.skipDates.contains(k)) {
          kept.add(k);
        }
      }
      if (kept.isNotEmpty) out[e.key] = kept;
    }
    return out;
  }

  Future<void> _savePauseExplicitUnskips(SharedPreferences prefs) async {
    try {
      final pruned = _prunePauseExplicitUnskipsMap();
      _pauseExplicitUnskips = pruned;
      _pauseExplicitUnskipsDirty = false;
      if (pruned.isEmpty) {
        if (prefs.containsKey(_kPauseExplicitUnskips)) {
          await prefs.remove(_kPauseExplicitUnskips);
        }
      } else {
        await prefs.setString(
          _kPauseExplicitUnskips,
          jsonEncode({
            for (final e in pruned.entries) e.key: e.value.toList()..sort(),
          }),
        );
      }
    } catch (e) {
      AppLog.d('[TaskProvider] 写入窗口内显式撤销集合失败：$e');
    }
  }

  /// `load()` 内调用：从 prefs 读入窗口内显式撤销集合并按当前任务态剪枝，若与持久化
  /// 原文不同则回写剪枝结果（不触发任务表写入）；同时清除 v3.3.7 遗留的恢复自动收口键。
  Future<void> _reloadWindowAuxStateFromPrefs(
      SharedPreferences prefs) async {
    try {
      // P2-1（v3.3.7 审计）：v3.3.7 遗留的待自动收口记录不再恢复、不再生效，直接清除。
      if (prefs.containsKey(_kRestoreWindowResidualPending)) {
        await prefs.remove(_kRestoreWindowResidualPending);
      }

      final rawU = prefs.getString(_kPauseExplicitUnskips);
      final parsedU = <String, Set<String>>{};
      if (rawU != null && rawU.isNotEmpty) {
        final decoded = jsonDecode(rawU);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (k is String && v is List) {
              parsedU[k] = v.whereType<String>().toSet();
            }
          });
        }
      }
      _pauseExplicitUnskips = parsedU;

      await _savePauseExplicitUnskips(prefs);
    } catch (e) {
      AppLog.d('[TaskProvider] 读取窗口辅助状态失败（忽略）：$e');
      _pauseExplicitUnskips = <String, Set<String>>{};
    }
  }

  /// P3-1（v3.3.7 审计）：读取任务当前窗口内显式撤销集合的快照（无记录返回空集），
  /// 供「暂停 / 取消暂停 / 恢复循环」的撤销闭包在操作前留底。
  Set<String> pauseExplicitUnskipsSnapshotFor(String taskId) =>
      Set<String>.from(_pauseExplicitUnskips[taskId] ?? const <String>{});

  /// P3-1（v3.3.7 审计）：撤销「取消暂停 / 暂停 / 恢复循环」时，把操作前的窗口内
  /// 显式撤销集合并回内存并落盘 prefs。调用前须先恢复 Task 快照（本方法按恢复后的
  /// `pausedUntil` / `skipDates` 做剪枝，避免把已不合法的键写回）。
  Future<void> restorePauseExplicitUnskipsSnapshot(
      String taskId, Set<String> snapshot) async {
    _pauseExplicitUnskips.remove(taskId);
    if (snapshot.isNotEmpty) {
      _pauseExplicitUnskips[taskId] = Set<String>.from(snapshot);
    }
    await _savePauseExplicitUnskips(await SharedPreferences.getInstance());
  }

  /// U-4（v3.3.6 审计）：同步记录窗口内显式撤销日（不改 prefs，由调用方异步尾部落盘）。
  bool _recordExplicitWindowUnskip(String taskId, DateTime day) {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    final t = _tasks[i];
    final pd = t.pauseDisplay;
    if (t.pausedUntil == null || pd == null || pd.derived) return false;
    final d0 = DateTime(day.year, day.month, day.day);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    if (d0.isBefore(today) || d0.isAfter(pd.end)) return false;
    final set = _pauseExplicitUnskips.putIfAbsent(taskId, () => <String>{});
    final added = set.add(_ymd(d0));
    if (added) _pauseExplicitUnskipsDirty = true;
    return added;
  }

  /// U-4（v3.3.6 审计）：同步移除任务若干日期的显式撤销记录；返回是否有变更。
  bool _forgetExplicitUnskips(String taskId, Iterable<String> ymdKeys) {
    final cur = _pauseExplicitUnskips[taskId];
    if (cur == null) return false;
    var changed = false;
    for (final k in ymdKeys) {
      if (cur.remove(k)) changed = true;
    }
    if (cur.isEmpty) _pauseExplicitUnskips.remove(taskId);
    if (changed) _pauseExplicitUnskipsDirty = true;
    return changed;
  }

  Future<void> _flushExplicitUnskipsIfDirty() async {
    if (!_pauseExplicitUnskipsDirty) return;
    _pauseExplicitUnskipsDirty = false;
    final sp = await SharedPreferences.getInstance();
    await _savePauseExplicitUnskips(sp);
  }

  /// P3-1（v3.3.8 审计）：窗口内显式撤销集合的改前快照（含 dirty 标志），供
  /// 任务落盘失败时回滚——旧实现 `_applyTaskUpdate` 在 `_persist()` 之前就剪枝并
  /// `unawaited(_flush…)`，DB 失败时任务仍是旧态（重复 + 暂停窗口）而撤销记录已
  /// 被永久删除，冷启动后规则往返把用户撤销过的日期重新铺回跳过。
  ({Map<String, Set<String>> map, bool dirty}) _snapshotPauseExplicitUnskipsAux() {
    final copy = <String, Set<String>>{
      for (final e in _pauseExplicitUnskips.entries) e.key: Set<String>.from(e.value),
    };
    return (map: copy, dirty: _pauseExplicitUnskipsDirty);
  }

  /// P3-1（v3.3.8 审计）：把窗口内显式撤销集合恢复为改前快照并复位 dirty。
  void _restorePauseExplicitUnskipsAux(
      ({Map<String, Set<String>> map, bool dirty}) snap) {
    _pauseExplicitUnskips = <String, Set<String>>{
      for (final e in snap.map.entries) e.key: Set<String>.from(e.value),
    };
    _pauseExplicitUnskipsDirty = snap.dirty;
  }

  /// P3-1（v3.3.8 审计）：任务库落盘 + 辅助状态后置落盘。
  /// 先 `_persist()`；成功后再 `await _flushExplicitUnskipsIfDirty()` 把剪枝结果写进
  /// prefs；失败则回滚内存快照——保证「辅助状态不先于任务库落盘」且撤销空洞不丢失。
  Future<bool> _persistWithPauseAux(
      ({Map<String, Set<String>> map, bool dirty}) auxSnapshot) async {
    final ok = await _persist();
    if (ok) {
      await _flushExplicitUnskipsIfDirty();
    } else {
      _restorePauseExplicitUnskipsAux(auxSnapshot);
    }
    return ok;
  }

  /// 见 [_clearSkipFor]：完成态撤销时清掉某日的完成记录（并复位今天的完成态）。
  ///
  /// P3-3（v3.2.8 审计）：判据与 [Task.isDoneOn] **同源**——旧实现只看
  /// `doneDates.contains(day)`，v2.9.0 之前的数据形态（`status=done` +
  /// `completedAt=当日` + `doneDates` 空）在这里直接幂等返回：弹层里点「本次跳过」
  /// 后同一天同时处于「已完成」与「已跳过」，勾选框仍是勾上的，撤销跳过后
  /// 提醒也不回弹。[unmarkOccurrenceDone]（P3-1，v3.2.7）已补的历史判据
  /// 同步搬到这里，两个互斥入口不再分叉。
  static Task _clearDoneFor(Task t, DateTime day) {
    final key = _ymd(day);
    final hasDoneDate = t.doneDates.contains(key);
    final now = DateTime.now();
    final isToday =
        day.year == now.year && day.month == now.month && day.day == now.day;
    // 历史判据（仅 v2.9.0 前的数据能命中）：任务级 done 且完成时刻就在该日。
    final legacyDone = !hasDoneDate &&
        t.done &&
        t.completedAt != null &&
        Task.isSameDay(t.completedAt!, day);
    if (!hasDoneDate && !legacyDone) return t;
    final resetTaskLevel = legacyDone || (isToday && t.done);
    return t.copyWith(
      doneDates: hasDoneDate ? _withDoneDate(t, false, day) : t.doneDates,
      status: resetTaskLevel ? TaskStatus.todo : t.status,
      completedAt: resetTaskLevel ? null : t.completedAt,
    );
  }

  /// N2-P3-5（v3.2.2 审计）：回滚 `skipOccurrence` 顺带清掉的完成态。
  ///
  /// [unskipOccurrence] 只撤 skipDates，不是 [skipOccurrence] 的严格逆操作：
  /// 后者还经 [_clearDoneFor] 删掉 doneDates / 复位 status / 清空 completedAt。
  /// 「移到下一天」副本写盘失败时只 unskip 会让今天的完成记录永久丢失，而
  /// 文案还承诺「世界回到操作前」。这里按跳过前的快照原样恢复三处完成字段，
  /// 并对重复任务重排提醒（今天完成的任务不再响当天重复提醒）。
  void _restoreOccurrenceCompletion(
    String taskId,
    DateTime day, {
    required TaskStatus status,
    required DateTime? completedAt,
    required List<String> doneDates,
  }) {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return;
    final restored = _tasks[i].copyWith(
      status: status,
      completedAt: completedAt,
      doneDates: doneDates,
    );
    _tasks[i] = restored;
    // P3-1″（v3.3.0 审计）：完成态已被显式恢复，该日的旧跳过凭据不再适用。
    _dropSkipUndoFor(taskId, day);
    final now = DateTime.now();
    final isToday =
        day.year == now.year && day.month == now.month && day.day == now.day;
    if (restored.isRepeating) {
      _rescheduleRepeatOnCompletion(restored, cancelCurrent: isToday);
    }
    notifyListeners();
  }

  /// F1：把任务在某个循环日标记为完成（occurrence 级）。
  ///
  /// 此前「未来循环日预览 → 标记完成」走的是 `updateTask(copyWith(status: done))`，
  /// 而 `_applyTaskUpdate` 会强制回填旧的 status / completedAt，写入被静默丢弃、
  /// 界面毫无反应——该功能 100% 无效。这里提供显式入口，走与 [toggleDone] 一致的
  /// 完成态 + 重排链路：
  /// - 无论哪一天，都把该日记入 [Task.doneDates]（完成历史不被午夜重置抹除）；
  /// - 若 [day] 恰为今天，同步把任务置为已完成（并触发「今日已完成 → 跳过今日提醒」）。
  /// - P3-3（v2.9.0 审计）：[day] 若已在 [Task.skipDates] 中，则**原子地撤销跳过**
  ///   ——「跳过」与「完成」互斥，不允许同一天双态并存（否则撤销跳过之后当天仍被
  ///   判为已完成，提醒不回弹，UI 对用户说谎）。
  ///
  /// U2-1（v3.0.6 审计）：返回落盘是否成功（任务不存在 = false；已是完成态 =
  /// true 幂等早退）。旧实现 void + fire-and-forget `_persist()`，
  /// occurrence_sheet 的「标记完成」无条件 `_refresh()`——DB 异常时 UI 已显示
  /// 完成、重启回退，与任务侧 P2-1（v3.0.5 审计）同构。调用方按结果给 SnackBar。
  Future<bool> markOccurrenceDone(String taskId, DateTime day) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    final cur = _tasks[i];
    final d = DateTime(day.year, day.month, day.day);
    if (cur.isDoneOn(d)) return true; // 幂等
    final now = DateTime.now();
    final isToday = d.year == now.year && d.month == now.month && d.day == now.day;
    // P3-3（v2.9.0 审计）：完成与跳过是**互斥**状态，这里与 skipDates 原子互斥——
    // 命中「已跳过」的日子时一并撤销跳过（旧实现不检查 skipDates，于是同一天会同时
    // 进入 doneDates 与 skipDates：撤销跳过后 `isDoneOn` 仍判为已完成、当次提醒不回弹，
    // 用户会困惑「撤销了怎么还是不响」）。
    // P2-1（v2.9.1 审计）：互斥口径收进 [_clearSkipFor]，与 toggleDone / setStatus 共用。
    final next = cur.copyWith(
      doneDates: _withDoneDate(cur, true, d),
      status: isToday ? TaskStatus.done : cur.status,
      completedAt: isToday ? now : cur.completedAt,
    );
    _tasks[i] = _clearSkipFor(next, d);
    // P3-1″（v3.3.0 审计）：标记完成清掉该日跳过时同步作废旧凭据。
    _dropSkipUndoFor(taskId, d);
    if (_tasks[i].isRepeating) {
      // P2-2（v3.0.4 审计）：仅今日变更才撤当前调度——未来日标记完成不再波及
      // 今日展示中的提醒 / 挂起的 snooze / 确认条（snooze 撤得掉、不重建，
      // 属静默丢失）。见 _rescheduleRepeatOnCompletion 的 cancelCurrent 说明。
      _rescheduleRepeatOnCompletion(_tasks[i], cancelCurrent: isToday);
    }
    notifyListeners();
    return _persist();
  }

  /// F1 配套：取消某循环日的完成记录（从 [Task.doneDates] 移除）。
  /// 若 [day] 为今天且任务当前为已完成，则一并取消完成态并恢复今日提醒。
  ///
  /// U2-1（v3.0.6 审计）：同 [markOccurrenceDone] 透传落盘结果。
  ///
  /// P3-1（v3.2.7 审计）：**旧数据形态的取消必须真的取消**。
  /// [Task.isDoneOn] 兼容「`done && completedAt` 同一天」这条历史判据，而本方法
  /// 旧实现只看 `doneDates.contains`，未命中就幂等返回 true：v2.9.0 之前（doneDates
  /// 引入前）的备份 / 手改数据 / iCal 导入里「重复任务 status=done + completedAt=今天 +
  /// doneDates 为空」时，弹层勾选框显示已勾选，用户点一下想取消 → 返回「成功」、
  /// `isDoneOn` 仍为 true、状态仍是 done、doneDates 仍为空，界面毫无变化且无失败
  /// 提示（「只能看、不能改」）。这里按与 [Task.isDoneOn] 完全同源的判据补分支。
  Future<bool> unmarkOccurrenceDone(String taskId, DateTime day) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    final cur = _tasks[i];
    final d = DateTime(day.year, day.month, day.day);
    final now = DateTime.now();
    final isToday = d.year == now.year && d.month == now.month && d.day == now.day;
    if (!cur.doneDates.contains(_ymd(d))) {
      // 历史判据命中（仅供 v2.9.0 前的数据）：只复位任务级完成字段。
      final legacyDone =
          cur.done && cur.completedAt != null && Task.isSameDay(cur.completedAt!, d);
      if (!legacyDone) return true; // 幂等：该日确实没有完成记录
      _tasks[i] = cur.copyWith(status: TaskStatus.todo, completedAt: null);
      if (_tasks[i].isRepeating) {
        _rescheduleRepeatOnCompletion(_tasks[i], cancelCurrent: isToday);
      }
      notifyListeners();
      return _persist();
    }
    _tasks[i] = cur.copyWith(
      doneDates: _withDoneDate(cur, false, d),
      status: (isToday && cur.done) ? TaskStatus.todo : cur.status,
      completedAt: (isToday && cur.done) ? null : cur.completedAt,
    );
    if (_tasks[i].isRepeating) {
      // P2-2（v3.0.4 审计）：同 markOccurrenceDone，仅今日变更才撤当前调度。
      _rescheduleRepeatOnCompletion(_tasks[i], cancelCurrent: isToday);
    }
    notifyListeners();
    return _persist();
  }

  /// P3-4′（v3.2.9 审计）：[skipOccurrence] 清掉的完成态**撤销凭据**（会话级，不落盘）。
  ///
  /// 跳过与完成在同一「日」上互斥（P2-1，v2.9.1：先勾完成再跳过会双态并存），
  /// 所以 `skipOccurrence` 必须经 [_clearDoneFor] 清掉当天的 `doneDates`、并把
  /// 任务级 `status` / `completedAt` 一起复位。但 `unskipOccurrence` 原本只删
  /// `skipDates`——「撤销跳过」拿不回完成记录，统计与连续天数凭空少一天，
  /// 与「跳过 ≠ 完成、互不影响连续天数」的文案承诺相反（一次误触即不可逆）。
  ///
  /// 这里把被清掉的三处完成字段按 `任务 id|yyyy-MM-dd` 暂存在内存里，
  /// `unskipOccurrence` 时一并还原。只存内存的理由：撤销窗口是 10 秒，
  /// 重启后不存在「还能撤销的跳过」，不新增任何持久字段、零迁移。
  final Map<String, ({TaskStatus status, DateTime? completedAt})>
      _skippedCompletionUndo =
      <String, ({TaskStatus status, DateTime? completedAt})>{};

  /// P3-1″（v3.3.0 审计）：作废某任务某日的「跳过撤销凭据」。
  ///
  /// 凭据只在「该日仍处于由 [skipOccurrence] 造成的跳过态」时才有意义：
  /// 完成态改写（[_clearSkipFor] 的三处调用）、整体快照回滚、暂停恢复清掉的
  /// 跳过日、任务被删除 / 整库重载，都会让旧凭据过期——旧实现只在
  /// [unskipOccurrence] 里 remove，旁路清掉跳过后凭据残留，下一次「撤销跳过」
  /// 会把早已取消的完成态凭空写回任务（`completedAt` 还是上一次的时间）。
  void _dropSkipUndoFor(String taskId, DateTime day) {
    _skippedCompletionUndo.remove('$taskId|${_ymd(day)}');
  }

  /// P3-1″：作废某任务**全部日期**的跳过撤销凭据（任务移除 / 整任务快照覆写）。
  void _dropSkipUndoForTask(String taskId) {
    final prefix = '$taskId|';
    _skippedCompletionUndo.removeWhere((k, _) => k.startsWith(prefix));
  }

  /// 本次跳过：把 [day]（默认今天）追加进任务的 [Task.skipDates]。
  /// 跳过 ≠ 完成——当天不出现、不打卡、不影响连续天数；次日恢复正常。
  /// 对 interval 重复任务额外重排提醒，避免「跳过当天仍弹提醒」。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（任务不存在 = false；已是跳过态 =
  /// true 幂等早退）。旧实现 fire-and-forget，DB 异常时弹层照显「已跳过」、
  /// 重启回退且零反馈。
  Future<bool> skipOccurrence(String taskId, {DateTime? day}) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    final d = day ?? DateTime.now();
    final now = DateTime.now();
    final isToday =
        d.year == now.year && d.month == now.month && d.day == now.day;
    final ymd = _ymd(DateTime(d.year, d.month, d.day));
    if (_tasks[i].skipDates.contains(ymd)) return true; // 已跳过，幂等
    // F-7：跳过日期在其 occurrence 过去后即无用途，统一走滚动保留窗口清掉。
    final skip2 = [..._tasks[i].skipDates, ymd];
    var updated = _tasks[i].copyWith(
      skipDates: Task.pruneHistory(skip2, d) ?? skip2,
    );
    // P2-1（v2.9.1 审计）：反方向也要互斥——跳过某日时清掉同一日的完成记录
    // （含「今天已完成」的完成态复位）。否则「先勾完成、再点本次跳过」同一天双态并存，
    // 与 P3-3 声称消除的症状完全相同，只是入口相反。
    //
    // P3-4′（v3.2.9 审计）：清之前先按 [skipOccurrence] 的「撤销凭据」口径留底，
    // 由 [unskipOccurrence] 还原——否则「撤销跳过」拿不回完成记录。
    final day0 = DateTime(d.year, d.month, d.day);
    if (_tasks[i].isDoneOn(day0)) {
      _skippedCompletionUndo['$taskId|$ymd'] = (
        status: _tasks[i].status,
        completedAt: _tasks[i].completedAt,
      );
    } else {
      // P3-1″（v3.3.0 审计）：本次跳过**没有**清掉任何完成态 → 该日不得留下
      // 可被 unskipOccurrence 还原的凭据。旧实现在「跳过完成日 → 再完成
      // （_clearSkipFor 清掉跳过但凭据残留）→ 取消完成 → 再次跳过（未完成，
      // 不覆盖凭据）→ 撤销跳过」序列里，会把第一次的旧完成态复活。
      _skippedCompletionUndo.remove('$taskId|$ymd');
    }
    updated = _clearDoneFor(updated, day0);
    _tasks[i] = updated;
    // U-4（v3.3.6 审计）：用户对该日重新执行「跳过」后，此前的「显式撤销」记录失效。
    final forgotUnskip = _forgetExplicitUnskips(taskId, <String>[ymd]);
    // P2-2：此前只有 interval 重排提醒——「每天 07:00 喝水」点「本次跳过」后
    // 列表层生效、07:00 提醒照响，与 occurrence_sheet 的「已跳过」标记自相矛盾。
    // 现对所有重复类型统一重排（daily/weekly/monthly 的 OS 周期闹钟会被
    // 通知服务按新的 skipDates 重新计算首个落点）。
    // P2-2（v3.0.4 审计）：仅今日跳过才撤当前调度（与 markOccurrenceDone 同型
    // 门控）——未来日跳过不再波及今日展示中的提醒 / 挂起的 snooze / 确认条。
    if (updated.isRepeating) {
      if (isToday) _cancelRemindersFor(updated.id);
      _scheduleRemindersFor(updated);
    }
    notifyListeners();
    if (forgotUnskip) {
      await _savePauseExplicitUnskips(
          await SharedPreferences.getInstance());
    }
    return _persist();
  }

  /// P2-1：撤销一次 [skipOccurrence]——把 [day]（默认今天）从 [Task.skipDates] 移除。
  ///
  /// 与 skipOccurrence 严格互逆（幂等：不在列表里则什么都不做），供「移到下一天」的
  /// 撤销使用——原实现只删副本、不退 skipDates，撤销后原日仍显示「已跳过」，
  /// UI 对用户说谎。方法内部同样重排提醒，避免撤销后当天提醒仍被跳过。
  ///
  /// P2-2（v3.0.7 审计）：同 [skipOccurrence] 透传落盘结果。
  ///
  /// P3-2（v3.3.2 审计）：可选 [restoreDone] 为 `rescheduleOnceOccurrence` 成功
  /// 返回的原日完成态快照——供其 10 秒撤销把 [skipOccurrence] 清掉的完成记录
  /// 一并还原（成功路径已作废通用跳过撤销凭据，普通 `unskipOccurrence` 不传本参数，
  /// 不会让改期后原日的旧完成复活）。
  Future<bool> unskipOccurrence(
      String taskId, {DateTime? day, RescheduleCompletionSnapshot? restoreDone}) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    final d = day ?? DateTime.now();
    final now = DateTime.now();
    final isToday =
        d.year == now.year && d.month == now.month && d.day == now.day;
    final ymd = _ymd(DateTime(d.year, d.month, d.day));
    final dayOnly = DateTime(d.year, d.month, d.day);
    final src = _tasks[i];
    final hadSkip = src.skipDates.contains(ymd);
    if (!hadSkip && restoreDone == null) return true; // 未跳过，幂等
    // F-7：顺带把已过期的跳过日期一并清掉（历史版本可能留下超期条目）。
    final remaining = src.skipDates.where((s) => s != ymd).toList();
    var updated = hadSkip
        ? src.copyWith(
            skipDates: Task.pruneHistory(remaining, d) ?? remaining,
          )
        : src;
    // P3-4′（v3.2.9 审计）：还原 [skipOccurrence] 清掉的完成态——撤销跳过必须
    // 与跳过**严格互逆**。旧实现只删 skipDates，完成记录（doneDates 当日、
    // 任务级 status / completedAt）永久丢失，统计与连续天数少一天，
    // 而横幅承诺的正是「撤销」。
    //
    // P3-2（v3.3.2 审计）：改期撤销带快照时按快照原样还原（含 doneDates 整体，
    // 不依赖已被成功路径作废的 _skippedCompletionUndo 凭据）。
    final stored = _skippedCompletionUndo.remove('$taskId|$ymd');
    final restoredDone = restoreDone != null || stored != null;
    if (restoreDone != null) {
      updated = updated.copyWith(
        doneDates: restoreDone.doneDates,
        status: restoreDone.status,
        completedAt: restoreDone.completedAt,
      );
    } else if (stored != null) {
      updated = updated.copyWith(
        doneDates: _withDoneDate(updated, true, dayOnly),
        status: stored.status,
        completedAt: stored.completedAt,
      );
    }
    if (hadSkip) {
      // U-2（v3.3.5 审计）：窗口内撤销跳过同步收缩/清除显式 `pausedUntil`
      // （与 _clearSkipFor 共用同一真源）；后续编辑改规则重铺也以新窗口终点为界，
      // 不会把刚撤销的尾部日期再次跳过去（与 P3-3 联动）。
      updated = _alignExplicitPauseWindowToSkips(src, updated, dayOnly);
    }
    _tasks[i] = updated;
    // U-4（v3.3.6 审计）：未过期显式窗口内的「撤销跳过」在 `_tasks` 更新后登记到
    // 显式撤销集合（放在 _alignExplicitPauseWindowToSkips 之后，尾部撤销使窗口
    // 终点收缩到该日之前就位的日期之后/当日时按最新窗口口径核对），供后续规则
    // 往返重铺继续保留该空洞（PROBE-F5）。
    final recordedUnskip =
        hadSkip ? _recordExplicitWindowUnskip(taskId, dayOnly) : false;
    // P2-2（v3.0.4 审计）：同 skipOccurrence，仅今日变更才撤当前调度。
    // P3-4′：还原为「已完成」的日子要按完成态重排（当天不再响重复提醒），
    // 否则撤销跳过后任务显示已完成、提醒却照响。
    if (updated.isRepeating) {
      if (restoredDone) {
        _rescheduleRepeatOnCompletion(updated, cancelCurrent: isToday);
      } else {
        if (isToday) _cancelRemindersFor(updated.id);
        _scheduleRemindersFor(updated);
      }
    }
    notifyListeners();
    if (recordedUnskip) {
      await _savePauseExplicitUnskips(
          await SharedPreferences.getInstance());
    }
    if (forceUnskipPersistFailForTest) {
      forceUnskipPersistFailForTest = false;
      return false;
    }
    return _persist();
  }

  /// T2-5（v2.9.2 功能增强）：把重复任务从今天（含）暂停到 [until]（含）。
  ///
  /// 实现：把 `[today, until]` 内该任务的**全部循环日**一次性写入 [Task.skipDates]
  /// ——skipDates「当天不出现、不打卡、不影响统计」的既有语义即暂停语义，
  /// 到期后 [Task.repeatsOn] 自然恢复 true，无需任何定时恢复逻辑；
  /// Android 侧 `MidnightResetReceiver.isRecurrenceToday` 同样读 skipDates，两侧一致。
  ///
  /// P1-4（v2.9.9 审计）：同时把窗口终点写入 [Task.pausedUntil]（显式暂停字段）。
  /// 此前「暂停态」纯靠 skipDates 派生且要求「今天本身是循环日」，weekly /
  /// monthly / interval 的暂停在非循环日看不到角标、恢复入口不可达；显式字段
  /// 让暂停窗口在任何一天都可见、可恢复（[Task.pausedUntilDate]）。
  ///
  /// - P3-4（v2.9.9 审计）：补 `repeatEnded` 守卫——已结束重复的任务不再空写
  ///   skipDates / 撤挂重排 / 弹「已暂停」提示（UI 已挡，此处兜底程序入口）；
  /// - P3-3（v2.9.9 审计）：[until] 晚于 [Task.repeatUntil] 时**夹到 repeatUntil**
  ///   （skipDates 本就只写真实循环日、天然不越界，但展示终点此前会夸大到
  ///   用户选择的日期）；夹取后早于今天 → 整体无操作；
  /// - 非重复任务 / [until] 早于今天 → 无操作（防御：UI 入口已限重复任务）；
  /// - 写入前过 [Task.pruneHistory] 滚动窗口，与 [skipOccurrence] 同口径；
  /// - 写入后撤挂 + 重排提醒（首个落点顺延到暂停区间之后）。
  ///
  /// 返回实际生效的暂停终点（date-only）与落盘结果；整体无操作时 [until] 为
  /// null——调用方据此决定是否弹「已暂停至 M/d」提示（此前用用户选择的日期，
  /// 可能与实际不符）。
  ///
  /// P2-2（v3.0.7 审计）：旧实现 fire-and-forget `_persist()`，DB 异常时
  /// 「已暂停至 M/d」横幅照弹、重启回退且零反馈。现返回具名记录
  /// `(until, saved, alreadySkipped, unchanged)`：until 非空 + saved=false 时调用方先弹写入
  /// 失败提示（内存暂停已生效、全量写自愈，仍给横幅与撤销入口，与完成族同口径）；
  /// `until == null && alreadySkipped == true` 表示「窗口内有循环日但早已全部处于
  /// 跳过状态、本次零新增跳过」，供详情页给出对应文案。
  ///
  /// U-1（v3.3.4 审计）：`unchanged` 表示本次为纯 no-op（未改 `skipDates` 与
  /// `pausedUntil`，零落盘）。其中 `unchanged == true && until != null` 专指
  /// **已暂停任务重设回同一终点**（显式窗口保持生效，until 为当前窗口终点），
  /// 详情页据此提示「已暂停至 M月d日（未改变）」且不弹撤销横幅；而
  /// `unchanged == true && until == null` 仍按 `alreadySkipped` / 无循环日文案分支。
  ///
  /// P3-4（v3.3.6 审计）：`cancelledUntil != null` 专指「今天已完成且原暂停窗口延伸
  /// 到未来（`oldWindowEnd > today`），本次重选『今天』把未来窗口整段取消」——
  /// 详情页据此弹「已取消暂停（原至 M月d日）」撤销横幅并挂快照回滚，替代旧实现
  /// 落入 `eff == null` 误报「今天已完成，无需暂停」且无撤销（PROBE-G1）。
  Future<
      ({
        DateTime? until,
        bool saved,
        bool alreadySkipped,
        bool unchanged,
        DateTime? cancelledUntil,
      })> pauseRepeatsUntil(String taskId, DateTime until) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) {
      return (
        until: null,
        saved: false,
        alreadySkipped: false,
        unchanged: false,
        cancelledUntil: null,
      );
    }
    final src = _tasks[i];
    if (!src.isRepeating || src.repeatEnded) {
      // P3-4：已结束重复不空写
      return (
        until: null,
        saved: true,
        alreadySkipped: false,
        unchanged: false,
        cancelledUntil: null,
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final todayKey = _ymd(today);
    var untilD = DateTime(until.year, until.month, until.day);
    // P3-3：重复结束日早于所选终点 → 以结束日为准（含当日）。
    final u = src.repeatUntil == null
        ? null
        : _parseYmdSafe(src.repeatUntil!);
    if (u != null && u.isBefore(untilD)) untilD = u;
    if (untilD.isBefore(today)) {
      return (
        until: null,
        saved: true,
        alreadySkipped: false,
        unchanged: false,
        cancelledUntil: null,
      );
    }

    final set = <String>{...src.skipDates};
    // P3-1（v3.3.5 审计）：「窗口后紧邻的连续被跳过循环日」既可能是 ≤v3.3.3 缩窗
    // 遗留的存量残留，也可能是用户刚手动跳过的未来日。一次性迁移（`load()` 首启）
    // 完成后（[_windowResidualMigrated] 已由 load 同步缓存），本函数不得再凭该
    // 指纹删 oldWindowEnd / untilD 之外的键。这里同步读实例镜像、不 await prefs，
    // 保持本函数「同步改内存并通知、异步落盘」的既有调用契约。
    final windowResidualMigrated = _windowResidualMigrated;
    // P3-2‴（v3.3.1 审计）：今天已完成时**不写今天**的跳过——语义上「今天
    // 做完了，从明天起暂停」。有效窗口从明天起算。
    final todayDone = src.isDoneOn(today);

    // P2-1（v3.3.7 审计）：v3.3.7 的「恢复待收口残留键自动删除」已废止——备份里
    // 窗口外的跳过键既可能是 ≤v3.3.5 旧残留，也可能是用户手动跳过（两者 JSON 完全
    // 同形，无 appVersion 的老备份无法区分）。现一律视为用户数据保留，恢复时只在
    // 结果摘要提示（与 v3.3.6 基线口径一致）；如用户确认非手动跳过，可在详情页
    // 点「恢复」（多余窗口外键回落为可见派生态后可再次恢复）或逐日撤销跳过清理。

    // 1) P3-2（v3.3.3 审计）：重设（缩短）显式暂停窗口时，清掉「旧显式窗口内、
    //    新窗口外」(untilD, oldExplicitEnd] 的循环日跳过键并作废对应撤销凭据。
    //    旧实现只在 `set` 上做并集、从不删旧键，然后把 `pausedUntil` 改写为更早的
    //    终点 → 12/28–12/30 在窗口外仍被静默跳过；且窗口过期后旧 `pausedUntilDate`
    //    直接返回 null，连「恢复循环」入口都消失（ Probe A ）。
    //    注：只针对显式 `pausedUntil` 窗口做缩短清理（手动单独跳过的未来日不由
    //    本函数代管，与 resumeRepeats 清显式窗口的边界保持一致）。
    // 旧窗口终点取 [Task.pausedUntilDate]（仅在显式 `pausedUntil` 字段非空时）：
    // 既覆盖未过期窗口（显式终点），也覆盖「显式窗口已过期但 skipDates 仍有残留」
    // 的存量态（回落推导出的残留循环日终点）——用户重设暂停窗口时一并清干净，
    // 不会出现新 pausedUntil=+2 但 +3..+5 仍静默跳过的不一致。pausedUntil 为 null
    // 时视为纯手动跳过场景，不代管清理。
    final oldWindowEnd =
        src.pausedUntil == null ? null : src.pausedUntilDate;
    if (oldWindowEnd != null && oldWindowEnd.isAfter(untilD)) {
      for (var d = addCalendarDays(untilD, 1);
          !d.isAfter(oldWindowEnd);
          d = addCalendarDays(d, 1)) {
        if (src.occursOnIgnoringSkip(d)) {
          final k = _ymd(d);
          if (set.remove(k)) {
            _skippedCompletionUndo.remove('$taskId|$k');
          }
        }
      }
      // P3-2（v3.3.5 审计）：存量残留态（`pausedUntil=+2 / skip=+0..+5`）再缩短到
      // +1 时，旧实现只删 (untilD, oldWindowEnd] = {+2}，把连续段在 +2 处打断成空洞，
      // 结果界面「已暂停至 +1」而 +2 出现、+3..+5 又静默跳过，且指纹断裂连冷启动
      // 自愈也救不回（PROBE-C1）。迁移未完成时额外用旧态 `src` 截断 `oldWindowEnd`
      // 之后紧邻的连续残留段并作废凭据；迁移完成后窗口外键属于手动跳过，不越界删。
      if (!windowResidualMigrated) {
        final trailing = _trailingWindowResidualKeys(
            src, oldWindowEnd, src.skipDates);
        for (final k in trailing) {
          if (set.remove(k)) {
            _skippedCompletionUndo.remove('$taskId|$k');
          }
        }
      }
    }

    // 2) 写入新窗口循环日，并统计「真正新增」的跳过键（U-2）。
    var windowCycleDays = 0;
    var newlyAdded = false;
    final windowWrittenKeys = <String>[];
    for (var d = todayDone ? addCalendarDays(today, 1) : today;
        !d.isAfter(untilD);
        d = addCalendarDays(d, 1)) {
      // 用「忽略跳过」的纯日历判定：已被单独跳过的日子补写无害（集合去重）。
      if (src.occursOnIgnoringSkip(d)) {
        windowCycleDays++;
        final k = _ymd(d);
        if (!src.skipDates.contains(k)) newlyAdded = true;
        set.add(k);
        windowWrittenKeys.add(k);
      }
    }

    // 3) P3-4（v3.3.3 审计）：todayDone 的「清今日残留 skip」必须放在任何
    //    no-op 早退**之前**。v3.3.2 的 U-2 早退插在清理之前，导致 legacy / 导入
    //    带入的「今天已完成 + 今天仍在 skipDates」脏数据在点「暂停直到今天」时
    //    原样残留，详情页同屏出现「今天已完成」与「已跳过至今天，点按恢复」。
    if (todayDone && set.remove(todayKey)) {
      _dropSkipUndoFor(taskId, today);
    }

    // P3-1（v3.3.4 审计）：「延长显式暂停窗口吸收残留」。
    // ≤v3.3.3 缩窗遗留的存量态可能是 `pausedUntil=+2 / skipDates=+0..+5`（restoreFromJson
    // 保真恢复、或运行中导入写入时不经 load() 自愈）：此时从 +2 延长到 +3，
    // (oldWindowEnd, untilD] = (+2, +3] 的循环日全部早已在 skipDates（延长段零新增跳过，
    // 说明是旧窗口残留而非本次新决定跳过的日期），若不清除 untilD 之后的连续残留段，
    // `pausedUntil` 会推进到 +3 而 +4/+5 仍在窗口外静默跳过。
    // 这里在「延长段含循环日且全部已在 skipDates」时，截断紧接 untilD 之后的连续
    // 被跳过循环日段（[_trailingWindowResidualKeys]），孤立的手动跳过不受影响。
    //
    // P3-1（v3.3.5 审计）：延长吸收同样只在一次性迁移完成前启用。迁移完成后若照常
    // 启用，用户暂停到 +2 后手动跳过紧邻的 +3/+4，再把窗口延长到 +3（延长段零新增，
    // 因为 +3 已被手动跳过）时会把窗口外的 +4 手动跳过一并静默删掉（PROBE-B1）。
    if (!windowResidualMigrated &&
        oldWindowEnd != null &&
        untilD.isAfter(oldWindowEnd)) {
      var extCycleDays = 0;
      var extNewlyAdded = false;
      for (var d = addCalendarDays(oldWindowEnd, 1);
          !d.isAfter(untilD);
          d = addCalendarDays(d, 1)) {
        if (src.occursOnIgnoringSkip(d)) {
          extCycleDays++;
          if (!src.skipDates.contains(_ymd(d))) extNewlyAdded = true;
        }
      }
      if (extCycleDays > 0 && !extNewlyAdded) {
        final drop = _trailingWindowResidualKeys(src, untilD, set);
        if (drop.isNotEmpty) {
          for (final k in drop) {
            set.remove(k);
            _skippedCompletionUndo.remove('$taskId|$k');
          }
        }
      }
    }

    // U-2（v3.3.3 审计）：区分「新增跳过」与「早已跳过」。
    // v3.3.2 的 `anySkippedCycleDay` 只看是否命中循环日，不区分该日是否早已在
    // skipDates 里——手动跳过今天后再「暂停直到今天」会把 `pausedUntil` 写成今天，
    // 横幅改报「已暂停至…」，实际没有新增任何一天被跳过。
    // 显式窗口继续生效的条件：新窗口含循环日，且（有新增跳过，或原本就有未过期的
    // 显式暂停窗口、本次只是调整终点，如 +5 → +2 的缩短）。
    final keepWindow =
        windowCycleDays > 0 && (newlyAdded || oldWindowEnd != null);
    final nextPausedUntil = keepWindow ? _ymd(untilD) : null;

    // P3-4（v3.3.6 审计）：今天已完成且原显式/推导窗口延伸到未来时重选今天 →
    // 上面分支 1 已把 `(today, oldWindowEnd]` 的未来窗口键清掉、步骤 2 因 `untilD == today`
    // 不再写任何键，窗口实际被取消。旧实现只返回 `until: null`，详情页据此只弹
    // 「今天已完成，无需暂停」且无撤销，掩盖了「未来暂停被清空」的真实变更（PROBE-G1）。
    final cancelledTodayWindow = todayDone &&
        untilD.isAtSameMomentAs(today) &&
        oldWindowEnd != null &&
        oldWindowEnd.isAfter(today);
    final cancelledUntil = cancelledTodayWindow ? oldWindowEnd : null;

    final skipChanged =
        set.length != src.skipDates.length || !set.containsAll(src.skipDates);
    if (!cancelledTodayWindow &&
        !skipChanged &&
        src.pausedUntil == nextPausedUntil) {
      // 纯 no-op（零落盘）：不写 pausedUntil、不动 skipDates。
      // U-1（v3.3.4 审计）：旧实现一律返回 `until: null`，把「已暂停到 +5 又重选 +5」
      // 也压成 until=null / alreadySkipped=false，详情页据此误报「所选范围内没有
      // 需要暂停的循环日」（窗口里明明有 6 个循环日且正处于暂停态）。
      // 现补 `unchanged: true` 并在 keepWindow 时返回当前生效终点 untilD，供详情页
      // 区分「同终点重设（未改变）」与「无循环日 / 早已跳过」。
      return (
        until: keepWindow ? untilD : null,
        saved: true,
        alreadySkipped: !keepWindow && windowCycleDays > 0,
        unchanged: true,
        cancelledUntil: null,
      );
    }

    final skip2 = set.toList()..sort();
    _tasks[i] = src.copyWith(
      skipDates: Task.pruneHistory(skip2, now) ?? skip2,
      pausedUntil: nextPausedUntil, // P1-4：显式暂停窗口（展示 + 判定真源）
    );
    // U-4（v3.3.6 审计）：本次显式重设写回的窗口键视为用户重新明确要暂停的日期，
    // 对应显式撤销记录失效；窗口被取消（nextPausedUntil == null）则清空整任务记录。
    // （P3-1（v3.3.7 审计）：若调用方随后挂撤销横幅，已通过
    // pauseExplicitUnskipsSnapshotFor / restorePauseExplicitUnskipsSnapshot
    // 在撤销时写回本处移除的记录。）
    final unskipCleared = nextPausedUntil == null
        ? _pauseExplicitUnskips.remove(taskId) != null
        : _forgetExplicitUnskips(taskId, windowWrittenKeys);

    if (_tasks[i].isRepeating) {
      _cancelRemindersFor(_tasks[i].id);
      _scheduleRemindersFor(_tasks[i]);
    }
    notifyListeners();
    if (unskipCleared) {
      await _savePauseExplicitUnskips(
          await SharedPreferences.getInstance());
    }
    final saved = await _persist();
    // keepWindow == false 但落盘了清理（如 P3-4 清掉今日残留 / 取消暂停）时，until 仍返回
    // null，由调用方按 alreadySkipped / cancelledUntil 区分提示。
    return (
      until: keepWindow ? untilD : null,
      saved: saved,
      alreadySkipped: !keepWindow && !cancelledTodayWindow && windowCycleDays > 0,
      unchanged: false,
      cancelledUntil: cancelledUntil,
    );
  }

  /// T2-5 配套：恢复重复——清除暂停窗口内的跳过日（P2-5，v2.9.9 审计）。
  ///
  /// P2-5：旧实现「清今天及以后的**全部**跳过日」，会把与暂停无关的单独跳过
  /// （如「提前跳过下周一」）一并清掉，与「恢复循环」语义不符。现只清
  /// `[今天, 暂停终点]` 窗口内的键（终点 = [Task.pausedUntilDate]，无窗口则幂等
  /// 无操作）；窗口外的孤立未来跳过与过去的历史跳过记录（统计口径）不受影响。
  /// 恢复同时清除 [Task.pausedUntil] 显式窗口字段。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（任务不存在 / 非重复 = false；
  /// 无生效暂停窗口 = true 幂等无操作）。
  Future<bool> resumeRepeats(String taskId) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    final src = _tasks[i];
    if (!src.isRepeating) return true;
    final end = src.pausedUntilDate;
    if (end == null) return true; // 无生效暂停窗口，幂等
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final endKey = _ymd(end);
    final remaining = src.skipDates
        .where((s) => s.compareTo(_ymd(today)) < 0 || s.compareTo(endKey) > 0)
        .toList();
    if (remaining.length == src.skipDates.length) {
      // P2-3（v3.0.0 审计）：窗口内无循环日键 ≠ 无暂停窗口——「每周一任务在
      // 周三暂停到周四」这类窗口不含循环日时，暂停侧不会新增 skipDates 键，
      // 旧判据把「有窗口」当「无窗口」在此提前 return：pausedUntil 清不掉、
      // 角标不消失，UI 却弹「已恢复」谎报成功。早退分支也必须清窗口字段并
      // 重排提醒（skipDates 无变化，只动 pausedUntil）。
      _tasks[i] = src.copyWith(pausedUntil: null);
      if (_tasks[i].isRepeating) {
        _cancelRemindersFor(_tasks[i].id);
        _scheduleRemindersFor(_tasks[i]);
      }
      notifyListeners();
      // U-4（v3.3.6 审计）：显式窗口已清除，同步剪除该任务的窗口内显式撤销记录
      // （prune 助手按 pausedUntil == null 自动剔除）。
      final prefs = await SharedPreferences.getInstance();
      await _savePauseExplicitUnskips(prefs);
      return _persist();
    }
    // P3-1″（v3.3.0 审计）：恢复循环会把窗口内的跳过日直接清掉（不再「撤销
    // 跳过」），这些日子的跳过撤销凭据随之过期，一并作废——否则之后手动跳过
    // 同一天再撤销，会把暂停前那次旧完成态复活。
    for (final s in src.skipDates) {
      if (!remaining.contains(s)) {
        _skippedCompletionUndo.remove('$taskId|$s');
      }
    }
    _tasks[i] = src.copyWith(
      skipDates: Task.pruneHistory(remaining, now) ?? remaining,
      pausedUntil: null, // P1-4：窗口字段一并清除
    );
    if (_tasks[i].isRepeating) {
      _cancelRemindersFor(_tasks[i].id);
      _scheduleRemindersFor(_tasks[i]);
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await _savePauseExplicitUnskips(prefs);
    return _persist();
  }

  /// 结束重复：把 [Task.repeatUntil] 设为昨天，从今天起不再循环（保留历史任务不删）。
  /// 结束当天即停止出现 / 提醒 / 午夜重置。
  ///
  /// F-5：同时清空 [Task.dueDate]。重复任务的 dueDate 只是录入侧「创建当天 23:59」
  /// 的占位（不是真实截止日），保留它会让这条已退场的任务立刻以 `d < 0` 掉进
  /// 「逾期」分区**永久残留**——用户点「结束重复」的本意是干净退场，
  /// 结果每天在逾期列表里看到一个陈旧条目，必须再手动完成或删除。
  ///
  /// F-3（v2.8.5 审计）：[markDone]=true 时（弹窗「结束并标记完成」动作），
  /// 结束的同时把任务置为已完成并计入今天的完成历史——任务直接落「已完成」分区，
  /// 而不是因 dueDate 被清空而落进「今天」分区还要用户再手动完成一次。
  /// 默认 false（「结束并保留待办」：任务留在「今天」分区由用户处置）。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（任务不存在 = false）。
  Future<bool> endRepeat(String taskId, {bool markDone = false}) async {
    final i = _tasks.indexWhere((t) => t.id == taskId);
    if (i == -1) return false;
    // P3-2（v3.2.1 审计）：日历日回退——DST 地区「昨天」会错位到今天，
    // 导致「结束重复」后今天仍出现该循环。
    final yesterday = addCalendarDays(DateTime.now(), -1);
    final now = DateTime.now();
    final src = _tasks[i];
    // P3-3（v3.3.2 审计）：暂停窗口写入的 skipDates 键必须随暂停字段一并清除。
    // 旧实现只清 `pausedUntil`（P3-11），暂停窗口写入的 `[今天, 窗口终点]` 跳过键
    // 原样残留：暂停到 12/25 → 结束重复 → 重新开启重复后 12/21–12/25 依然被静默
    // 跳过，详情页退回推导态「已跳过至 12/25」，旧暂停原样复活。清理口径与
    // [resumeRepeats] 完全一致：只清窗口内键（保留过去历史与窗口外孤立跳过），
    // 并作废这些键对应的跳过撤销凭据。
    final windowEnd = src.pausedUntilDate;
    var ended = src.copyWith(
      repeatUntil: _ymd(yesterday),
      dueDate: null,
      // P3-11（v3.0.0 审计）：结束重复时清暂停窗口字段——旧实现保留
      // pausedUntil，日后重开重复（编辑改回无结束日期）会把旧暂停「复活」，
      // 任务莫名不再出现且带着过期角标。
      pausedUntil: null,
      status: markDone ? TaskStatus.done : null,
      completedAt: markDone ? now : null,
      doneDates: markDone ? _withDoneDate(src, true, now) : null,
    );
    if (windowEnd != null) {
      final todayKey = _ymd(DateTime(now.year, now.month, now.day));
      final endKey = _ymd(windowEnd);
      final kept = ended.skipDates
          .where((s) => s.compareTo(todayKey) < 0 || s.compareTo(endKey) > 0)
          .toList();
      if (kept.length != ended.skipDates.length) {
        for (final s in ended.skipDates) {
          if (!kept.contains(s)) {
            _skippedCompletionUndo.remove('$taskId|$s');
          }
        }
        ended = ended.copyWith(
          skipDates: Task.pruneHistory(kept, now) ?? kept,
        );
      }
    }
    if (markDone) {
      // P3-2‴（v3.3.1 审计）：结束并标记完成同样是「完成」写入口，必须与
      // 完成/跳过互斥同口径——旧实现只写 doneDates / status / completedAt，
      // 不调 [_clearSkipFor]：今天已被「跳过一次」时同日双态并存（完成后
      // 该日仍留在 skipDates）。清掉当天跳过的同时作废对应的跳过撤销凭据。
      ended = _clearSkipFor(ended, now);
      _dropSkipUndoFor(taskId, now);
    }
    _tasks[i] = ended;
    _cancelRemindersFor(_tasks[i].id);
    notifyListeners();
    // P3-2（v3.3.7 审计）：`endRepeat` 清了 `pausedUntil` 并结束循环后，窗口辅助状态
    // 必须当次剪枝落 prefs，不再滞留陈旧记录等下次 `load()` 才清。
    final auxPrefs = await SharedPreferences.getInstance();
    if (auxPrefs.containsKey(_kRestoreWindowResidualPending)) {
      await auxPrefs.remove(_kRestoreWindowResidualPending);
    }
    await _savePauseExplicitUnskips(auxPrefs);
    return _persist();
  }

  /// 仅此一次改期：跳过 [origDay]（默认今天）这一次 occurrence，并创建一条一次性副本任务，
  /// 截止时间设为 [newDay]（其余字段沿用原任务）。实现上即现有 [addTask]，无需新概念。
  ///
  /// P2-1：返回**新建的一次性副本**（记录体的 [copy]）；调用方凭副本 id 精确撤销。
  ///
  /// P3-2（v3.0.8 审计）：返回值从 `Task?`（null 四义压成一个值）改为**具名记录**：
  /// - [copy]：新建的一次性副本（其余分支为 null）；
  /// - [coveredByLoop]：目标日本身是循环日、由原循环覆盖，无需副本（仅跳过原日）；
  /// - [copyFailed]：副本 [addTask] 落盘失败已回滚内存——旧实现里这种 null 被
  ///   调用方按唯一的 null 语义显示成「该日本就是循环日，由原循环覆盖，无需另建
  ///   副本」：用户被告知「任务已在新日期、只是无需副本」，实际是「原日被跳过、
  ///   目标日没有任何任务」——一次 occurrence 凭空消失，且提示把失败伪装成预期
  ///   行为（用户不会有「失败」感知，也就不会去点撤销）；
  /// - [noop]：同日改期（整体无操作，P3-3，v2.9.1 审计）；
  /// - [missing]：源任务不存在。
  /// - [attachmentsDropped]：副本已建但附件实体复制失败，副本不带附件（P2-2）。
  /// - [rollbackFailed]：副本写盘失败后的回滚链最终未能落盘（P3-5，v3.2.3）——
  ///   内存中原日期已恢复，但库里可能仍为跳过，UI 必须如实提示「重启后检查」。
  /// - [unskipSaved]（P3-D，v3.2.4 审计）：回滚链里 `unskipOccurrence` 自身的
  ///   落盘结果。只有它与最终全量写**都失败**时，「原日期可能仍为跳过」才成立；
  ///   若 unskip 已成功、仅全量写失败，UI 应提示「写入异常、重启后确认数据」，
  ///   不能让用户为不存在的 skipDates 做无谓检查。无需回滚时恒 true。
  ///
  /// P2-2（v3.0.7 审计）：随 [addTask] 一并异步化——落盘失败时副本回滚内存
  /// （[copyFailed]），调用方如实提示，不再把失败演成「预期行为」。
  ///
  /// P2-2（v3.2.0 审计）：副本换了 id，附件目录却仍属于原任务。旧实现
  /// `copyWith` 默认继承 attachments 元数据，副本必然出现「有引用无文件」，
  /// 还会把悬空引用带进备份。现先清空引用建副本，成功后再把实体复制到新
  /// 目录并写回元数据（失败则副本保持无附件，并由 [attachmentsDropped] 告知 UI）。
  /// 同时重置专注累计 / 置顶，并按日历日平移 startDate，避免派生字段污染。
  ///
  /// F-2（v2.8.5 审计）：当 [newDay] **本身就是该任务的循环日**（且 ≠ [origDay]）时，
  /// 该日的 occurrence 已由原循环覆盖——此时**不再另建副本**、仅跳过 [origDay]
  /// （[coveredByLoop]）。此前 daily 任务「移到下一天」会把副本落到明天，而明天同时
  /// 是循环日：目标日循环提醒 + 副本一次性提醒双响，且循环任务完成后副本仍以未完成
  /// 姿态挂着（「改期」变「复制」）。目标日若已被用户显式跳过（在 skipDates 里），
  /// 仍照常建副本。
      Future<
      ({
        Task? copy,
        bool coveredByLoop,
        bool copyFailed,
        bool noop,
        bool missing,
        bool attachmentsDropped,
        bool rollbackFailed,
        bool unskipSaved,
        RescheduleCompletionSnapshot? doneUndo
      })> rescheduleOnceOccurrence(
    String taskId,
    DateTime newDay, {
    DateTime? origDay,
  }) async {
    final src = byId(taskId);
    if (src == null) {
      return (copy: null, coveredByLoop: false, copyFailed: false, noop: false, missing: true, attachmentsDropped: false, rollbackFailed: false, unskipSaved: true, doneUndo: null);
    }
    final orig = origDay ?? DateTime.now();
    final origDay0 = DateTime(orig.year, orig.month, orig.day);
    final target = DateTime(newDay.year, newDay.month, newDay.day);
    // 0) P3-3（v2.9.1 审计）：目标日 == 原日时**什么都不做**。
    // 「仅此一次改期」的日期选择器 firstDate 即今天，用户很容易把今天选回今天。
    // 旧实现会让 coveredByLoop 因「两日相同」恒为 false，接着 skip 掉今天、再新建一条
    // dueDate = 今天的一次性副本——同一天出现两条任务，且副本的提醒时刻（原重复的
    // repeatMinute）多半已过，静默不响。返回 noop 由调用方给出「无需改期」反馈。
    if (target.isAtSameMomentAs(origDay0)) {
      return (copy: null, coveredByLoop: false, copyFailed: false, noop: true, missing: false, attachmentsDropped: false, rollbackFailed: false, unskipSaved: true, doneUndo: null);
    }
    // 1) 防撞（F-2）：目标日是循环日 → 仅 skip 本次，交由原循环覆盖。
    final coveredByLoop = src.repeatsOn(target);
    // 2) 把原 occurrence 当天加入 skipDates，避免原任务当天仍出现/提醒。
    // N-P3-9（v3.2.1 审计）：先记住「这一天此前是否已被跳过」——下面副本落盘
    // 失败时要回滚本次跳过，但用户早前手动跳过的这一天不该被顺手取消。
    final wasSkipped = src.skipDates.contains(Task.ymdKey(origDay0));
    // N2-P3-5（v3.2.2 审计）：skipOccurrence 还会清掉当天的完成态（_clearDoneFor），
    // 而 unskipOccurrence 只撤 skipDates。副本写盘失败时若不同时恢复完成态，
    // 「已勾完的今天」会永久变回未完成。这里先留快照，失败分支一并还原。
    // 与 [Task.isDoneOn] / skipOccurrence 的留底判据同源（含 v2.9.0 前
    // `done && completedAt 同日` 的历史形态，doneDates 为空也要快照）。
    final restoredStatus = src.status;
    final restoredCompletedAt = src.completedAt;
    final restoredDoneDates = src.doneDates.toList();
    final doneWasCleared = src.isDoneOn(origDay0);
    // P3-2（v3.3.2 审计）：成功路径作废通用跳过撤销凭据后，改期自己的 10 秒撤销
    // 需要凭本快照还原原日完成态（仅随返回值交给调用方的撤销闭包）。
    final RescheduleCompletionSnapshot? doneUndo = doneWasCleared
        ? (
            status: restoredStatus,
            completedAt: restoredCompletedAt,
            doneDates: restoredDoneDates,
          )
        : null;
    await skipOccurrence(taskId, day: origDay0);
    if (coveredByLoop) {
      // P3-1″（v3.3.1 审计）：改期成功即「跳过原日」成为终态，本次跳过留下的
      // 完成态撤销凭据随之过期——旧实现未作废，之后任何 `unskipOccurrence`
      // 都会把已不在原日生效的完成态复活（同一次完成被原日与副本各算一遍）。
      // P3-2（v3.3.2 审计）：被清掉的完成态改由返回值 [doneUndo] 承载，供撤销
      // 闭包显式回传；通用 `unskipOccurrence` 不传该参数仍不复活旧完成。
      _dropSkipUndoFor(taskId, origDay0);
      // P3-2（v3.0.8 审计）：coveredByLoop 必须如实带出（此前误回 none 常量、
      // 该位恒 false，UI 把「由原循环覆盖」误读成「已建副本」）。
      return (copy: null, coveredByLoop: true, copyFailed: false, noop: false, missing: false, attachmentsDropped: false, rollbackFailed: false, unskipSaved: true, doneUndo: doneUndo);
    }
    // 3) 创建一次性副本（repeat=none），dueDate 指向改期后的日期，其余沿用。
    // F-4：副本的提醒时刻必须优先取「该重复原本的提醒时刻」[Task.repeatMinute]，
    // 回退才用 dueDate。此前只取 `src.dueDate`，而重复任务的 dueDate 被录入侧钉成
    // 「创建当天 23:59」→「把今天 7 点这件事挪到明天」实际得到「明天 23:59 提醒」。
    final hhmm = src.repeatMinute;
    // N-P2-2（v3.2.1 审计）：副本的起止时间不能再按「occurrence 日 → 目标日」
    // 的日差平移 startDate。旧实现锚在 origDay0（默认今天），而 startDate 是
    // **任务创建时**写入的，两者只有「创建日 == 今天」时才对齐：
    //   · 11/20 建的「每天 14:00–15:00」在 11/28 改到 11/29 → 副本 start 仍是
    //     11/21 14:00，一生下来就是跨天区间（探针 A）；
    //   · repeatMinute 默认 07:00 早于开始时刻 14:00 → 副本 start 14:00 > due 07:00，
    //     `hasInvalidTimeRange` 为真，任务行出现「起 14:00 · 07:00」（探针 B）。
    // 现在的锚点是**原截止日**：保持原任务「开始日 − 截止日」的日差（同日任务 = 0，
    // 跨天区间为负），把开始时刻落到目标日（或目标日前若干日）的同一时分；随后若
    // 提醒时刻（repeatMinute）不晚于开始时刻，用原区间时长把截止对齐到区间末端。
    final srcStart = src.startDate;
    final srcDue = src.dueDate;
    // N2-P3-2（v3.2.2 审计）：无截止日的重复任务（弹层允许只填开始时间）不能
    // 把 origDay0 当锚——startDate 是**创建时**写入的，与 occurrence 日无关，
    // 旧算出的偏移让「8 天前 14:00 开始、07:00 重复」的任务改到明天后得到
    // 「11/22 14:00 → 11/30 07:00」的 8 天巨型区间（探针 B）。与有截止日
    // 时的「按原区间日差整体平移」不同，这里没有区间可保，开始时刻直接落在
    // 目标日同一时分，区间最多由下面的兜底 span 决定。
    final srcDueDay = srcDue != null
        ? dateOnlyOf(srcDue)
        : (srcStart != null ? dateOnlyOf(srcStart) : target);
    DateTime? newStart;
    if (srcStart != null) {
      final startOffset = calendarDaysBetween(srcDueDay, dateOnlyOf(srcStart));
      final startDay = addCalendarDays(target, startOffset);
      newStart = DateTime(startDay.year, startDay.month, startDay.day,
          srcStart.hour, srcStart.minute);
    }
    var newDue = DateTime(
      target.year,
      target.month,
      target.day,
      hhmm != null ? hhmm ~/ 60 : (srcDue?.hour ?? 9),
      hhmm != null ? hhmm % 60 : (srcDue?.minute ?? 0),
    );
    if (newStart != null && !newDue.isAfter(newStart)) {
      // 截止早于（或等于）开始时刻：把截止拉到区间末端，块长度取原「开始 → 截止」
      // 的时长（无有效原区间时退回 1 小时），保证副本不携带非法区间。
      final startRef = srcStart ?? newStart;
      final span = (srcDue != null && srcDue.isAfter(startRef))
          ? srcDue.difference(startRef)
          : const Duration(hours: 1);
      newDue = newStart.add(span);
    }
    final copy = src.copyWith(
      id: '', // addTask 会分配新 id
      repeat: RepeatType.none,
      repeatWeekdays: const [],
      // F-10：一次性副本不再残留 repeatInterval=2 脏字段（repeat 已为 none，
      // 该字段无意义，保留会让「改回重复」时莫名其妙地变成「每 2 天」）。
      repeatInterval: 1,
      repeatMinute: null,
      repeatAnchor: null,
      skipDates: const [],
      repeatUntil: null,
      // F-9：月内规则一并清空——副本已是一次性任务，残留的
      // monthlyWeekday/monthlyWeekIndex 会让「改回每月」时沿用旧规则。
      monthlyWeekday: null,
      monthlyWeekIndex: null,
      monthlyFromEnd: 0,
      dueDate: newDue,
      status: TaskStatus.todo,
      completedAt: null,
      // P2-2（v2.8.6 审计）：副本必须清空 occurrence 级完成历史。此前 copyWith
      // 默认沿用原任务的 doneDates → 「每天喝水」改期后副本带着 [9/1, 9/2]，
      // 与原任务完全一致，completionDayCounts 把同样的完成记录算两遍
      // （热力图 / 周报 / streak 系统性虚增，且用户无法自察）。
      // 一次性任务的完成历史由 completedAt 表达，这里清空不影响统计口径。
      doneDates: const [],
      // P2-2（v3.2.0 审计）：附件元数据先不继承——实体文件仍在原 id 目录下，
      // 换 id 后不复制必然悬空。下面 addTask 成功后再复制实体并写回引用。
      attachments: const [],
      // 同样不继承原任务的派生 / 状态字段：专注累计属于原 occurrence 的历史，
      // 置顶是用户对原任务的排序偏好，一次性副本都不该带走。
      focusSecTotal: 0,
      pinned: false,
      // 时间段任务的开始时间按「原截止日 → 目标日」的日差整体平移（见上方 N-P2-2）。
      startDate: newStart,
    );
    final created = forceRescheduleCopyFailForTest ? null : await addTask(copy);
    // P3-2（v3.0.8 审计）：副本落盘失败（addTask 已回滚内存返回 null）单独成义。
    if (created == null) {
      // N-P3-9（v3.2.1 审计）：失败必须**回滚本次跳过**。旧实现只把 copyFailed
      // 交给 UI 说「请重试」，而界面上没有可点的重试；10 秒撤销消失后，用户只能
      // 去未来 30 天预览里找到「已跳过」并手动取消——原 occurrence 静默消失。
      // 回滚后世界回到操作前，重试不会叠加跳过；撤销横幅仍在时的 unskip 幂等。
      var rollbackFailed = false;
      // P3-D：无需回滚（原本已跳过）时没有 unskip 写盘动作，视为已保存。
      var unskipSaved = true;
      if (!wasSkipped) {
        // P3-5（v3.2.3 审计）：unskipOccurrence 返回 Future<bool>，旧实现直接丢弃。
        // 副本失败常与数据库异常同源，unskip 写盘也可能失败：内存已恢复、库里
        // 仍是跳过，重启后原日期再次消失。这里消费结果，并在下面无条件补一次
        // 全量写自愈。
        final unskipOk = await unskipOccurrence(taskId, day: origDay0);
        unskipSaved = unskipOk;
        if (!unskipOk) {
          // 先留痕；是否对用户报险取决于下面的全量写能否自愈——全量替换会
          // 覆盖 skipDates，成功时库与内存重新一致，无需让用户做无谓的重启检查。
          AppLog.d('[TaskProvider] 回滚时取消跳过落盘失败，尝试全量写自愈');
        }
      }
      if (doneWasCleared) {
        _restoreOccurrenceCompletion(
          taskId,
          origDay0,
          status: restoredStatus,
          completedAt: restoredCompletedAt,
          doneDates: restoredDoneDates,
        );
      }
      if (!wasSkipped || doneWasCleared) {
        // 无论 unskip 单条写是否成功，都再做一次全量写：全量替换天然覆盖
        // skipDates / status / completedAt / doneDates 三处，避免内存与库分叉。
        if (forceRollbackPersistFailForTest) {
          forceRollbackPersistFailForTest = false;
          rollbackFailed = true;
        } else if (!await _persist()) {
          rollbackFailed = true;
        }
      }
      return (copy: null, coveredByLoop: false, copyFailed: true, noop: false, missing: false, attachmentsDropped: false, rollbackFailed: rollbackFailed, unskipSaved: unskipSaved, doneUndo: null);
    }
    var attachmentsDropped = false;
    if (src.attachments.isNotEmpty) {
      try {
        final copied = await AttachmentService.copyTaskAttachments(
            src.id, created.id, src.attachments);
        // 写回元数据失败时内存已生效，如实置位（全量写自愈），不谎报附件保留成功。
        if (!await updateTask(created.copyWith(attachments: copied))) {
          attachmentsDropped = true;
        }
      } catch (_) {
        // 复制失败时副本仍无附件引用——宁可少带附件，也不留打不开的悬空引用。
        attachmentsDropped = true;
      }
    }
    // P3-1″（v3.3.1 审计）：副本已成功落盘（或无需副本的 coveredByLoop 已返回）
    // → 本次改期成立，`skipOccurrence` 留下的完成态撤销凭据随之作废。旧实现
    // 成功路径从不清凭据：`markOccurrenceDone(今天) → 改期 → unskipOccurrence(今天)`
    // 会把今天的旧完成态复活，而副本已存在（完成被算两遍）。
    // 失败回滚分支（上方）仍保留凭据，由 unskipOccurrence / _restoreOccurrenceCompletion 使用。
    // P3-2（v3.3.2 审计）：成功路径仍作废通用凭据（防后续任意 unskip 复活旧完成），
    // 原日完成态由返回值 [doneUndo] 交给本次改期的 10 秒撤销显式还原。
    _dropSkipUndoFor(taskId, origDay0);
    return (copy: created, coveredByLoop: false, copyFailed: false, noop: false, missing: false, attachmentsDropped: attachmentsDropped, rollbackFailed: false, unskipSaved: true, doneUndo: doneUndo);
  }

  int _idSeq = 8;

  /// 外部来源的 id（如 iCal UID 里的 `<数字>@youtiao`）能否安全复用。
  ///
  /// 安全（P2-A）：早期实现是「非空且不冲突就照单全收」，带来两个隐患——
  /// ① 外部 .ics 传入超大 id 时不推进 `_idSeq`，后续新建任务会再次拿到同一 id；
  /// ② 传入与既有任务相同的 id 会把真实任务内容整体改写。
  /// 这里收紧为：纯数字 + 数值落在当前自增序列已覆盖区间（`< _idSeq`）+ 无同 id 任务。
  bool _canReuseExternalId(String id) {
    if (id.isEmpty) return false;
    final n = int.tryParse(id);
    if (n == null || n <= 0 || n >= _idSeq) return false;
    return byId(id) == null;
  }

  /// 新建任务：插入到列表头部，自动分配唯一 id；有截止时间或每日提醒则调度。
  /// 返回创建后的 [Task]（含已分配 id），便于调用方把暂存附件目录提升为正式目录
  /// （见 [new_task_sheet] 的附件保存流程）。
  ///
  /// P2-2（v3.0.7 审计）：返回 `Future<Task?>`——null = 落盘失败且**已回滚内存**
  /// （任务撤出列表、撤掉本次调度）。旧实现 fire-and-forget `_persist()` 后无条件
  /// 返回 Task：DB 异常时列表立刻出现、重启即丢且零提示（新建是最高频写入口）。
  /// 回滚口径与习惯侧 `addHabit` 失败一致（v3.0.6 审计）：调用方停留输入层并
  /// 如实提示，暂存附件不提升、由弹层 dispose 清理，重试不会造出重复任务。
  /// 注：自增序列号已被本次消费，不回退（id 只增不减，避免与已分配 id 碰撞）。
  Future<Task?> addTask(Task task) async {
    // P0-3：若调用方传入了可安全复用的 id（如 iCal 导入的 youtiao UID），
    // 则保留该 id，使「从有条导出再导回」能稳定去重；否则用自增序列分配新 id。
    // 安全（P2-A）：见 [_canReuseExternalId]——不再无条件信任外部 id。
    final useId =
        _canReuseExternalId(task.id) ? task.id : (_idSeq++).toString();
    var newTask = task.copyWith(
      id: useId,
      // A1：落库时统一计算拼音首字母，保证所有新建入口（NL 快速录入等）都自动覆盖。
      // A4（v3.1.1 功能增强）：全拼同点位落库（全拼搜索的数据源）。
      pinyinInitials: Task.computePinyinInitials(task.title),
      pinyinFull: Task.computePinyinFull(task.title),
    );
    // 落点到对应分区的末尾：取该分区现有最大 order + 1，避免新建任务跳到手动排序的区顶。
    final section = _sectionNameOf(newTask);
    double maxOrder = 0;
    for (final t in _tasks) {
      if (_sectionNameOf(t) == section && t.order > maxOrder) maxOrder = t.order;
    }
    newTask = newTask.copyWith(order: maxOrder + 1);
    _tasks.insert(0, newTask);
    _scheduleRemindersFor(newTask);
    notifyListeners();
    final ok = await _persist();
    if (!ok) {
      // P2-2（v3.0.7 审计）：落盘失败回滚内存（见方法注释）——列表不出现
      // 「重启即丢」的幽灵任务，调用方拿到 null 后停留输入层。
      _tasks.removeWhere((t) => t.id == useId);
      _cancelRemindersFor(useId);
      notifyListeners();
      return null;
    }
    return newTask;
  }

  /// P3-1（v3.0.7 审计）：把当前内存态整体写库一次（通知「完成未保存」回执的
  /// 「重试」action 专用）。[_doComplete] 落盘失败时内存完成态已生效、仅缺持久化，
  /// 而 `setStatus` 的幂等早退分支不会再写盘（v3.0.5 固化口径：幂等早退 = true、
  /// 无写入 ≠ 失败），直接重调 setStatus 会拿到假成功，故暴露显式重试入口。
  Future<bool> persistNow() => _persist();

  /// P0-3：iCal / CSV 导入幂等去重。
  /// [incoming] 为解析出的任务（其 id 已由解析层设为 youtiao UID 前缀，或无 UID 留空）；
  /// [uids] 为与 [incoming] 平行的原始 UID 列表（用于判断是否为 youtiao 来源）。
  /// [overwrite]=true 时对已存在任务以新内容覆盖更新（仍不新增）；[fingerprint]=true
  /// 时对「无 UID 的第三方 .ics / CSV」按「标题 + 截止日期」指纹去重（默认关闭，
  /// 避免同名任务被误合并）。
  /// [statuses]/[priorities]/[categories]/[completedAts] 为与 [incoming] 平行的
  /// 「源是否显式提供」元信息（P2-2，v3.0.0 审计；CSV 来自 [CsvImportRowMeta]，
  /// iCal 侧按块内是否携带对应属性填写）：null = 未提供，覆盖时保留原值。
  /// 返回 {added, skipped, overwritten} 计数，供调用方展示导入报告。
  ///
  /// P3-4（v3.0.0 审计）：移除 `skipExisting` 死参数——该参数自 v2.9.2 引入起
  /// 从未被函数体读取（overwrite=false 的默认路径本就是「命中即跳过」），留着
  /// 只会误导调用方以为另有语义。
  /// M3 / P3-6（v3.0.8 审计）：改 async 且返回值补 `saved`（落盘结果）。旧实现
  /// 同步返回、结尾 `notifyListeners(); _persist();` 不 await 不看结果：调用方
  /// （export_sheet）无条件报「导入完成：新增 N」——DB 异常 / 磁盘满 / 只读安全
  /// 模式下 UI 报成功、重启后导入条目全部蒸发（覆盖更新分支的改动同样丢失）。
  /// 与 v3.0.7 为约 20 个写入口补齐的「落盘如实回报」口径对齐；无实际写入时
  /// saved=true（无操作即成功）。
  Future<({int added, int skipped, int overwritten, bool saved})> importDedup(
    List<Task> incoming,
    List<String?> uids, {
    bool overwrite = false,
    bool fingerprint = false,
    List<TaskStatus?> statuses = const [],
    List<Priority?> priorities = const [],
    List<Category?> categories = const [],
    List<DateTime?> completedAts = const [],
  }) async {
    var added = 0, skipped = 0, overwritten = 0;
    T? pick<T>(List<T?> list, int i) => i < list.length ? list[i] : null;
    // P2-2（v3.0.1 审计）：新建导入路径同样应用「源显式提供」的状态 / 完成时间
    // ——v3.0.0 的 meta 管道只接了覆盖分支，新建分支用的 8 列草稿
    // （task_import_service 只把 parsedStatus/completedAt 写进 meta）不带
    // status/completedAt，空库 / 换机迁移后「已完成」全部静默变回待办、完成
    // 时间全部丢失，与弹层「可导入列：…状态、完成时间」的白纸承诺矛盾。
    // 口径与覆盖分支一致：源显式 done → 写 completedAt（源未提供时保留草稿值，
    // 草稿恒 null）；源显式 todo → 完成时间清空；源未提供 → 草稿原样。
    Task applySrcMeta(Task t, int i) {
      final st = pick(statuses, i);
      if (st == null) return t;
      if (st == TaskStatus.done) {
        // P3-1（v3.3.3 审计）：新建导入写「已完成」与覆盖分支（_applyTaskUpdate）
        // 同口径——补 completedAt（源未给时取 now，避免 status=done 但
        // isDoneOn=false）、清完成日落点的同日 skip、重复任务把完成日落进
        // doneDates（否则午夜重置后这次完成从完成统计 / 热力图 / streak 消失）。
        final doneAt = pick(completedAts, i) ?? t.completedAt ?? DateTime.now();
        var next = t.copyWith(status: TaskStatus.done, completedAt: doneAt);
        final doneDay = _dateOnly(doneAt);
        next = _clearSkipFor(next, doneDay);
        if (next.isRepeating) {
          next = next.copyWith(doneDates: _withDoneDate(next, true, doneDay));
        }
        return next;
      }
      return t.copyWith(status: st, completedAt: null);
    }
    // P2-4（v2.9.9 审计）：新增行先收集、最后一次性插入落库——旧实现逐行
    // addTask，每行各自 notifyListeners + _persist + 提醒重排（N 倍写放大），
    // 且中途异常时已写入的行无法回滚（半写入）。
    final toAdd = <Task>[];
    // P2-7（v3.0.0 审计）：全库指纹索引只建一次（O(n)），旧实现每条 incoming
    // 对全库线性扫描并重复计算指纹（O(n×m)），数千行大表导入会秒级冻结 UI。
    final Map<String, Task>? fpIndex = fingerprint
        ? <String, Task>{
            for (final t in _tasks) _fingerprintKey(t): t,
          }
        : null;
    // U2-2（v3.0.0 审计）：批内指纹判重——旧实现只查库不含本批 toAdd，
    // 同一文件内两行完全相同会双双导入（「跳过重复」承诺在批内不成立）。
    // 跳过模式：后者丢弃计 skipped；覆盖模式：后者替换前者（后行为准）。
    final batchFp = <String, int>{};
    void addToBatch(Task t) {
      // P3-3（v3.3.3 审计）：新建导入规范化——丢弃「今天及未来」在当前规则下
      // 非循环日的跳过键（来源 EXDATE / 手改 CSV 带入的脏键），避免日后改规则时复活。
      final cleaned = _pruneNonCycleFutureSkips(t, t.skipDates);
      final norm = cleaned.length != t.skipDates.length
          ? t.copyWith(skipDates: cleaned)
          : t;
      if (fpIndex != null) {
        final key = _fingerprintKey(norm);
        final idx = batchFp[key];
        if (idx != null) {
          if (overwrite) {
            toAdd[idx] = norm;
          } else {
            skipped++;
          }
          return;
        }
        batchFp[key] = toAdd.length;
      }
      toAdd.add(norm);
      added++;
    }

    // P3-1（v3.3.8 审计）：覆盖分支走 _applyTaskUpdate 可能剪枝显式撤销记录，
    // 先留辅助状态快照，统一落盘时后置写 prefs / 失败回滚。
    final auxSnapshot = _snapshotPauseExplicitUnskipsAux();
    for (var i = 0; i < incoming.length; i++) {
      final task = incoming[i];
      final uid = i < uids.length ? uids[i] : null;
      // 判定是否已存在：
      //  1) youtiao UID（task.id 非空即解析层写入的数字 id）→ byId 直查；
      //  2) 指纹去重开启且非 youtiao 来源 → 标题 + 截止日期匹配。
      Task? existing;
      if (task.id.isNotEmpty) {
        final byUid = byId(task.id);
        if (byUid == null) {
          // 无同 id 任务 → 走新增分支（_addTasksBulk 内部还会再校验 id 是否可复用）。
        } else if (_fingerprintKey(byUid) == _fingerprintKey(task)) {
          existing = byUid; // id + 指纹双一致 → 确实是从「有条」导出过的同一条任务
        } else {
          // 安全（P2-A）：id 撞上了用户已有的**另一条**真实任务（第三方 .ics 可枚举出
          // 小整数 id），但内容指纹不一致。此时绝不能按「覆盖」把真实任务改写掉——
          // 丢弃可疑 id，作为一条全新任务导入。
          // P2-2（v3.0.1 审计）：同属「新建导入」，meta 状态 / 完成时间一并应用。
          addToBatch(applySrcMeta(task, i).copyWith(id: ''));
          continue;
        }
      }
      if (existing == null &&
          fingerprint &&
          (uid == null || !uid.endsWith('@youtiao'))) {
        existing = fpIndex![_fingerprintKey(task)];
      }
      if (existing == null) {
        // P2-2（v3.0.1 审计）：新建导入应用 meta 状态 / 完成时间（见 applySrcMeta）。
        addToBatch(applySrcMeta(task, i));
      } else if (overwrite) {
        // P2-20：覆盖更新必须允许写入来源方的完成态，否则「外部日历已标记完成」
        // 的任务导回后仍显示未完成（updateTask 会强制回填旧 status/completedAt）。
        // P2-1（v2.9.9 审计）：覆盖前先做「来源为空保留原值」的字段级合并——
        // iCal 来源没有子任务 / 附件 / 标签 / 备注等本 App 独有字段，直接以
        // 来源方为准会把原任务这些数据整体清空。
        // P3-5（v3.0.1 审计）：合并基准取**当前**库内对象——fpIndex / existing
        // 命中的可能是本批次早前行覆盖写入前的旧快照（二者均不随
        // _applyTaskUpdate 刷新），以旧对象为基准会吞掉前一行刚写入的字段。
        final current = byId(existing.id) ?? existing;
        final merged = _mergeOverwriteFields(current, task,
            srcPriority: pick(priorities, i),
            srcCategory: pick(categories, i));
        // P2-2（v3.0.0 审计）：状态只在来源**显式提供**时改写——CSV / iCal
        // 草稿恒产出 status=todo（源无状态列 / 无 STATUS 行），旧实现经
        // allowStatusChange:true 把已完成任务重置为 todo。未提供时回填
        // 旧完成态（completedAt 一并）。
        final srcStatus = pick(statuses, i);
        final mergedFinal = srcStatus == null
            ? merged.copyWith(
                status: current.status, completedAt: current.completedAt)
            : merged.copyWith(
                status: srcStatus,
                completedAt: srcStatus == TaskStatus.done
                    ? (pick(completedAts, i) ??
                        task.completedAt ??
                        current.completedAt)
                    : null,
              );
        final updated = mergedFinal.copyWith(id: current.id);
        if (_applyTaskUpdate(updated, allowStatusChange: true)) {
          overwritten++;
          // P3-5（v3.0.1 审计）：指纹索引同步刷新——覆盖可能改写标题 / 截止，
          // 摘除旧键、新键指向合并后对象，批内后续行命中的是最新状态而非
          // 陈旧快照（同一文件两行命中同一库中任务时不再以前一行的前置态合并）。
          if (fpIndex != null) {
            fpIndex.remove(_fingerprintKey(existing));
            fpIndex[_fingerprintKey(updated)] = updated;
          }
        }
      } else {
        skipped++;
      }
    }
    if (toAdd.isNotEmpty) _addTasksBulk(toAdd);
    // 安全（P2-A）：导入可能带入外部 id，重算自增起点，杜绝后续新建任务 id 碰撞。
    _recomputeIdSeq();
    // 覆盖更新走的是 `_applyTaskUpdate`（不落库），此处统一补一次持久化 + 通知。
    if (toAdd.isNotEmpty || overwritten > 0) {
      notifyListeners();
      final ok =
          await _persistWithPauseAux(auxSnapshot); // M3 / P3-6（v3.0.8 审计）：消费落盘结果
      return (added: added, skipped: skipped, overwritten: overwritten, saved: ok);
    }
    return (added: added, skipped: skipped, overwritten: overwritten, saved: true);
  }

  /// P2-4（v2.9.9 审计）：批量插入（幂等导入路径专用）。与 [addTask] 逐条等价
  /// （外部 id 复用校验、拼音首字母、分区 order 排到末尾、逐条挂提醒），但
  /// **只在最后落库 / 通知一次**，消除逐行 addTask 的 N 倍写放大与半写入窗口。
  /// U3-6（v3.0.8 审计）：返回实际插入的实例列表（模板套用整批回滚需要按
  /// id 撤销）；既有调用方忽略返回值不受影响。
  List<Task> _addTasksBulk(List<Task> tasks) {
    if (tasks.isEmpty) return const <Task>[];
    // P2-7（v3.0.0 审计）：各分区 maxOrder 预取一次（O(n)）——旧实现每条
    // 新增行都对全库 + 已备列表线性扫两遍求最大 order（O(n²)），数千行大表
    // 落库阶段同样会卡 UI。滚动更新语义与旧实现逐条 max+1 完全等价。
    final maxOrderBySection = <String, double>{};
    for (final x in _tasks) {
      final s = _sectionNameOf(x);
      if (x.order > (maxOrderBySection[s] ?? 0)) maxOrderBySection[s] = x.order;
    }
    final prepared = <Task>[];
    for (final t in tasks) {
      // P0-3 / 安全（P2-A）：与 addTask 同款 id 复用校验。
      final useId =
          _canReuseExternalId(t.id) ? t.id : (_idSeq++).toString();
      // A1：落库时统一计算拼音首字母，保证所有新建入口都自动覆盖。
      // A4（v3.1.1 功能增强）：全拼同点位落库。
      var nt = t.copyWith(
        id: useId,
        pinyinInitials: Task.computePinyinInitials(t.title),
        pinyinFull: Task.computePinyinFull(t.title),
      );
      // 落点到对应分区的末尾：取该分区现有最大 order + 1（含本批已排好的行）。
      final section = _sectionNameOf(nt);
      final maxOrder = maxOrderBySection[section] ?? 0;
      nt = nt.copyWith(order: maxOrder + 1);
      maxOrderBySection[section] = maxOrder + 1;
      prepared.add(nt);
    }
    // addTask 逐条 insert(0)：后插入的在最上。insertAll(0, reversed) 保持同序。
    _tasks.insertAll(0, prepared.reversed);
    for (final t in prepared) {
      _scheduleRemindersFor(t);
    }
    return prepared;
  }

  /// U3-6（v3.0.8 审计）：模板批量套用的公开入口——一次性插入全部条目 +
  /// **单次**落盘（对照逐条 [addTask] 的「N 次串行全表写」：每条都完整
  /// replaceTasks 一遍，模板 7 项 = 大库 7 次全表写，点套用明显卡顿）。
  ///
  /// 语义为**整批原子**：落盘失败时把本批全部插入的条目从内存移除、撤销
  /// 其提醒，返回 false——调用方（applyTemplateItems）据此提示「套用失败」，
  /// 不再出现「部分失败只体现为 n < M、UI 仍显示新增 N 条」的失实反馈。
  ///
  /// 失败回滚不回收 `_idSeq`（跳号无害，`_recomputeIdSeq` 会在下次校准）。
  Future<bool> addTasksForTemplateApply(List<Task> drafts) async {
    if (drafts.isEmpty) return true;
    final prepared = _addTasksBulk(drafts);
    _recomputeIdSeq();
    notifyListeners();
    final ok = await _persist();
    if (ok) return true;
    // 整批回滚：新分配的 id（_idSeq 递增）不可能与既有任务冲突，按 id 移除。
    final ids = prepared.map((t) => t.id).toSet();
    _tasks.removeWhere((t) => ids.contains(t.id));
    for (final id in ids) {
      _cancelRemindersFor(id);
    }
    _recomputeIdSeq();
    notifyListeners();
    return false;
  }

  /// P2-1（v2.9.9 审计）：覆盖更新前的字段级合并——iCal 等外部来源没有子任务 /
  /// 附件 / 标签 / 备注等本 App 独有字段，旧实现「以来源方为准」会把原任务的
  /// 这些数据整体清空。规则：来源**为空 / 缺省**的字段保留原值；来源**显式
  /// 携带**的字段以来源为准（真正的「覆盖」）。status / completedAt 由
  /// [importDedup] 按「源是否显式提供状态」处理（P2-2，v3.0.0 审计），不在
  /// 此列。
  ///
  /// P2-2 / P3-1（v3.0.0 审计）：
  /// - priority / category 由调用方以可空 [srcPriority] / [srcCategory] 传入
  ///   （null = 源未提供 → 保留原值）——旧实现草稿恒产出默认值（CSV→medium/
  ///   life、iCal→medium/work），覆盖会把既有任务的「高/工作」重置为默认；
  /// - 月度规则四字段**整套**采纳，判据为「源本身是否为 monthly」——旧实现
  ///   只合并 monthlyDay 且把 1 当缺省（显式「每月 1 号」被吞），
  ///   monthlyFromEnd / monthlyWeekday / monthlyWeekIndex 则从未合并
  ///   （「每月最后一天」任务被月规则 iCal 覆盖后重置为「每月 N 号」）。
  ///   源非 monthly（解析缺省 / 其它规则）→ 整套保留原值。
  static Task _mergeOverwriteFields(
    Task old,
    Task src, {
    Priority? srcPriority,
    Category? srcCategory,
  }) {
    final srcMonthly = src.repeat == RepeatType.monthly;
    return src.copyWith(
      note: src.note.isEmpty ? old.note : src.note,
      tags: src.tags.isEmpty ? old.tags : src.tags,
      subtasks: src.subtasks.isEmpty ? old.subtasks : src.subtasks,
      attachments:
          src.attachments.isEmpty ? old.attachments : src.attachments,
      skipDates: src.skipDates.isEmpty ? old.skipDates : src.skipDates,
      doneDates: src.doneDates.isEmpty ? old.doneDates : src.doneDates,
      // P3-1（v3.0.1 审计）：显式暂停窗口补进字段保护清单——CSV / iCal 草稿
      // 不携带该字段（恒 null），旧行为经 copyWith 基底把暂停中任务的显式
      // 窗口清成 null（窗口含循环日时降级为回退推导展示，不含时暂停直接
      // 消失）。与 skipDates 同族处理：源为空保留原值。
      pausedUntil: src.pausedUntil ?? old.pausedUntil,
      startDate: src.startDate ?? old.startDate,
      estimateMinutes: src.estimateMinutes ?? old.estimateMinutes,
      priority: srcPriority ?? old.priority,
      category: srcCategory ?? old.category,
      // 提醒偏移：来源无提醒段时为 0（=「未提供」），保留原值；显式「准时」
      // 由 VALARM TRIGGER=PT0S 表达（offset=0 且确有提醒段——该场景极罕见，
      // 宁可保留旧提醒也不误清）。
      reminderOffsetMin: src.reminderOffsetMin == 0
          ? old.reminderOffsetMin
          : src.reminderOffsetMin,
      // 重复规则：来源未携带（none / 无 weekdays / 无 until）时保留原值，
      // 避免外部日历不写 RRULE 把循环任务降级成一次性。
      repeat:
          src.repeat == RepeatType.none ? old.repeat : src.repeat,
      repeatWeekdays: src.repeatWeekdays.isEmpty
          ? old.repeatWeekdays
          : src.repeatWeekdays,
      repeatUntil:
          src.repeatUntil == null ? old.repeatUntil : src.repeatUntil,
      repeatMinute: src.repeatMinute ?? old.repeatMinute,
      repeatAnchor: src.repeatAnchor ?? old.repeatAnchor,
      monthlyDay: srcMonthly ? src.monthlyDay : old.monthlyDay,
      monthlyWeekday:
          srcMonthly ? src.monthlyWeekday : old.monthlyWeekday,
      monthlyWeekIndex:
          srcMonthly ? src.monthlyWeekIndex : old.monthlyWeekIndex,
      monthlyFromEnd:
          srcMonthly ? src.monthlyFromEnd : old.monthlyFromEnd,
    );
  }

  /// 任务指纹：标题 + 截止日期（date-only）。用于第三方 .ics / 无 UID 的 CSV 去重。
  /// P3-2（v2.9.9 审计）：标题先做「trim + 小写 + 内部空白折叠」归一——旧键
  /// 大小写敏感、内部空格差异都判为不同任务，同一张表换个大小写重导即整表翻倍。
  /// 无截止统一记 `none`：同「标题 + 无截止」的任务互相命中，属「标题+截止」
  /// 口径的定义性行为（发布文案与导入弹窗均已说明）。
  static String _fingerprintKey(Task t) {
    final d = t.dueDate;
    final day = d == null ? 'none' : '${d.year}-${d.month}-${d.day}';
    final title = t.title.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    return '$title@$day';
  }

  /// 更新已有任务：以调用方传入的 [updated]（已携带全部可编辑字段）为基础落库，
  /// 仅强制保留内部派生/不可编辑字段（id / status / completedAt / focusSecTotal / order）
  /// 自 [old] 取，避免丢失 tags / subtasks / reminderOffsetMin 等新字段
  /// （曾于 v1.9.4 / v2.3.3 / v2.3.4 / v2.5.0 多次踩坑）。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（任务不存在 = false）。旧实现
  /// fire-and-forget：DB 异常时界面显示已生效、重启全部回退且零提示——
  /// 编辑是任务详情页保存的唯一出口，属最高频写入口之一。按任务侧既定口径
  /// 不做内存回滚（UI 显示即内存态，全量写自愈），由调用方弹写入失败提示。
  Future<bool> updateTask(Task updated) async {
    // P3-1（v3.3.8 审计）：改前留辅助状态快照；先落任务库，成功后再落剪枝后的
    // 显式撤销记录，失败回滚快照（旧实现 `await _flush…` 因 dirty 已被同步清掉而恒空转）。
    final auxSnapshot = _snapshotPauseExplicitUnskipsAux();
    final ok = _applyTaskUpdate(updated);
    if (!ok) return false;
    notifyListeners();
    return _persistWithPauseAux(auxSnapshot);
  }

  /// P2-4：把一次任务更新应用到内存列表（重算拼音 / 重排提醒），但**不** notify、
  /// **不**落库——供批量路径（[batchUpdate] / [undoBatchEdit]）循环复用后统一
  /// 落库一次，消除逐条 `_persist()` 的 N 倍写放大（全量差量写 SQLite + 小组件刷新）。
  /// 返回是否命中（未命中 = 任务不存在，调用方可据此决定是否需要通知/落库）。
  bool _applyTaskUpdate(Task updated, {bool allowStatusChange = false}) {
    final i = _tasks.indexWhere((t) => t.id == updated.id);
    if (i == -1) return false;
    final old = _tasks[i];
    // A1：标题变化时重算拼音首字母（标题不变则沿用旧值）。
    // A4（v3.1.1 功能增强）：全拼同口径——两串是同一标题的两个派生视图，
    // 必须同算同存，否则「改名后全拼还是旧标题」会造成搜索错位。
    final titleChanged = updated.title != old.title;
    final pin = titleChanged
        ? Task.computePinyinInitials(updated.title)
        : old.pinyinInitials;
    final pyf = titleChanged
        ? Task.computePinyinFull(updated.title)
        : old.pinyinFull;
    // F2 兜底：切换到「每隔 N 天」却没带锚点时补为今天。
    // 编辑弹层里把「每天/每周/工作日」改成「每隔 N 天」时，原任务没有 repeatAnchor，
    // 而 Task.copyWith 对 repeatAnchor 用 _kKeep 哨兵，显式传 null 是**真写入 null**；
    // 锚点为 null 时 Task.repeatsOn 对任何一天都返回 false → 任务从此不循环、不提醒。
    final anchored = (updated.repeat == RepeatType.interval &&
            updated.repeatAnchor == null)
        ? updated.copyWith(repeatAnchor: _dateOnly(DateTime.now()))
        : updated;
    // P3-11（v3.0.0 审计）：重复 → 不重复的编辑要清暂停窗口字段——旧实现
    // 保留 pausedUntil，非重复任务误显「已暂停至 M/d」角标（pausedUntilDate
    // 的显式分支不作 isRepeating 判定），且日后重开重复会「复活」旧暂停。
    // skipDates 保留（历史跳过是统计口径，清掉会破坏完成/跳过记录）。
    final declamped =
        (old.isRepeating && anchored.repeat == RepeatType.none)
            ? anchored.copyWith(pausedUntil: null)
            : anchored;
    var next = declamped.copyWith(
      id: old.id,
      // P2-20：默认强制保留旧完成态（避免 UI 层误改），但「备份/日历覆盖更新」
      // 这类显式导入场景需要允许写入来源方的完成态，否则外部日历标记完成的任务
      // 覆盖导回后仍显示未完成。
      status: allowStatusChange ? anchored.status : old.status,
      completedAt:
          allowStatusChange ? anchored.completedAt : old.completedAt,
      focusSecTotal: old.focusSecTotal,
      order: old.order,
      pinyinInitials: pin,
      pinyinFull: pyf,
    );
    // P3-1（v3.3.2 审计）：导入覆盖（allowStatusChange，CSV / iCal「覆盖更新」）
    // 是「完成」写入口的漏网分支——旧实现只写 status / completedAt，不调
    // [_clearSkipFor]、不作废跳过撤销凭据：今天已跳过的每日任务被 CSV「状态=已完成」
    // 覆盖后 `isDoneOn(today)=true` 且 `skipDates` 仍含今天（同日双态并存），
    // `repeatsOn(today)=false`。现在按完成落点日（completedAt，缺省 = 今天）
    // 清同日跳过并作废对应凭据；来源只给「状态=已完成」而无完成时间时补齐
    // completedAt（否则 status=done 但 `isDoneOn(today)=false`，列表显示已完成、
    // 日历 / 统计按未完成算）。
    if (allowStatusChange && next.status == TaskStatus.done) {
      final doneAt = next.completedAt ?? DateTime.now();
      if (next.completedAt == null) next = next.copyWith(completedAt: doneAt);
      final doneDay = _dateOnly(doneAt);
      next = _clearSkipFor(next, doneDay);
      _dropSkipUndoFor(old.id, doneDay);
      // P3-1（v3.3.3 审计）：重复任务的完成必须同步落进 doneDates（与
      // markOccurrenceDone 同口径）——doneDates 才是重复任务完成历史的真源。
      // 旧实现只写 completedAt：当天靠 isDoneOn 的「done && completedAt 同日」
      // 历史判据显示完成，午夜重置把 status/completedAt 复位后，这次完成从
      // completionDayCounts / completionEventDays（周报 / 月报 / 热力图 /
      // 连续天数 / 成就）彻底消失。一次性任务无 occurrence 历史，维持 completedAt。
      if (next.isRepeating) {
        next = next.copyWith(doneDates: _withDoneDate(next, true, doneDay));
      }
    }
    // P3-3（v3.3.3 审计）：重复规则变化时按 `old`（编辑前规则）清理「今天及未来」
    // 本就不是循环日的存量脏键（防止改规则覆盖该日后复活为真跳过）并作废对应撤销
    // 凭据；导入覆盖按合并后规则规范化。常规编辑（规则未变且非导入覆盖）不触碰
    // skipDates；过去的历史跳过键一律保留。
    final cleanedSkips = _repeatRuleChanged(old, next)
        ? _pruneNonCycleFutureSkips(old, next.skipDates)
        : (allowStatusChange
            ? _pruneNonCycleFutureSkips(next, next.skipDates)
            : next.skipDates);
    if (cleanedSkips.length != next.skipDates.length) {
      final keptSet = cleanedSkips.toSet();
      for (final s in next.skipDates) {
        if (!keptSet.contains(s)) {
          _skippedCompletionUndo.remove('${next.id}|$s');
        }
      }
      next = next.copyWith(skipDates: cleanedSkips);
    }
    // P3-2（v3.3.4 审计）/ P3-3、P3-4（v3.3.5 审计）：暂停进行中修改重复规则时，
    // 重铺未过期显式暂停窗口内的 skipDates，并同时满足三条不变式：
    // 1) 名副其实（v3.3.4 P3-2）：窗口内新规则循环日进入跳过态（修复「每周一暂停
    //    → 改每天后其余日照常出现却仍报已暂停至 X」），旧窗口非新循环日键移除；
    // 2) 尊重窗口内显式撤销/完成（P3-3，v3.3.5）：`old` 规则下本是循环日、但编辑前
    //    `old.skipDates` 已不含它的日子（用户「撤销跳过」或标记完成留下的空洞），
    //    重铺不得重新塞回；已完成日（`next.isDoneOn`）同样不写 skip（守完成/跳过
    //    互斥）。对窗口尾部的撤销，U-2 已先把 `pausedUntil` 收缩到 +4 等最后跳过日，
    //    尾部撤销日本身就在新窗口之外、天然不被触碰；
    // 3) 字段与旧窗口尾残留收口（P3-4，v3.3.5）：同次编辑缩短 `repeatUntil` 时把
    //    `pausedUntil` 夹紧到有效窗口终点 `pd.end`（= min(pausedUntil, repeatUntil)），
    //    并清除旧显式窗口在 `(pd.end, oldWindowEnd]` 段内的旧循环日键——旧实现把
    //    `d > pd.end` 的键一律当「窗口外」保留，导致 repeatUntil=+4 时 +5..+10 旧
    //    窗口键残留、`pausedUntil=+10` 越界（PROBE-D3）。
    // 窗口外（`> oldWindowEnd`）孤立手动跳过与过去历史跳过始终不动；若重铺后窗口
    // 内已无任何循环日跳过键（如夹紧后窗口不含新规则循环日），则清空 `pausedUntil`，
    // 不保留空窗口角标。
    if (_repeatRuleChanged(old, next) &&
        next.isRepeating &&
        !next.repeatEnded &&
        next.pausedUntil != null) {
      final pd = next.pauseDisplay;
      if (pd != null && !pd.derived) {
        final now2 = DateTime.now();
        final today2 = DateTime(now2.year, now2.month, now2.day);
        final todayDone2 = next.isDoneOn(today2);
        final startDay = todayDone2 ? addCalendarDays(today2, 1) : today2;
        final winEnd = pd.end;
        final oldPd = old.pauseDisplay;
        final parsedOldPu =
            old.pausedUntil == null ? null : _parseYmdSafe(old.pausedUntil!);
        final oldWindowEnd = (oldPd != null && !oldPd.derived)
            ? oldPd.end
            : (parsedOldPu ?? winEnd);

        final rebuilt = <String>{};
        for (final s in next.skipDates) {
          final d = _parseYmdSafe(s);
          if (d == null) continue;
          final inNewWindow = !d.isBefore(today2) && !d.isAfter(winEnd);
          final inOldWindowTail = winEnd.isBefore(oldWindowEnd) &&
              d.isAfter(winEnd) &&
              !d.isAfter(oldWindowEnd) &&
              old.occursOnIgnoringSkip(d);
          if (inNewWindow || inOldWindowTail) continue;
          rebuilt.add(s);
        }
        var windowSkippedCycleDays = 0;
        // U-4（v3.3.6 审计）：窗口内曾被用户「撤销跳过」的日期集合（持久化于 prefs）。
        // 旧重铺只看 `old.occursOnIgnoringSkip(d)`：中间改成不含该日的规则（如周二改成
        // 每周一）后，`old.skipDates` 自然不含周二，再改回 daily 时 `!old.occursOn...`
        // 成立便把周二重新铺回跳过（PROBE-F5）。现在优先尊重该集合中的显式撤销日。
        final explicitUnskips =
            _pauseExplicitUnskips[next.id] ?? const <String>{};
        for (var d = startDay;
            !d.isAfter(winEnd);
            d = addCalendarDays(d, 1)) {
          final k = _ymd(d);
          final shouldSkip = next.occursOnIgnoringSkip(d) &&
              !next.isDoneOn(d) &&
              !explicitUnskips.contains(k) &&
              (!old.occursOnIgnoringSkip(d) || old.skipDates.contains(k));
          if (shouldSkip) {
            rebuilt.add(k);
            windowSkippedCycleDays++;
          }
        }
        for (final s in next.skipDates) {
          if (!rebuilt.contains(s)) {
            _skippedCompletionUndo.remove('${next.id}|$s');
          }
        }
        final list2 = rebuilt.toList()..sort();
        next = next.copyWith(
          skipDates: list2,
          pausedUntil:
              windowSkippedCycleDays > 0 ? _ymd(winEnd) : null,
        );
      }
    }
    _tasks[i] = next;
    // U-4（v3.3.6 审计）：按更新后的窗口元数据剪除失效的显式撤销记录（如暂停窗口
    // 被取消、缩窗越过该日、非循环日等），并在有变化时持久化（`updateTask` 随后会
    // `await _flushExplicitUnskipsIfDirty()` 确保当次落盘；P3-2（v3.3.7 审计）复核）。
    // 恢复自动收口键（`_kRestoreWindowResidualPending`）自 P2-1（v3.3.7 审计）起已废弃，
    // 在 `load()` / `restoreFromJson()` 入口统一清除，此处无需再维护。
    final prunedUnskips = _prunePauseExplicitUnskipsMap();
    var unskipMapChanged = prunedUnskips.length != _pauseExplicitUnskips.length;
    if (!unskipMapChanged) {
      for (final e in prunedUnskips.entries) {
        final prev = _pauseExplicitUnskips[e.key];
        if (prev == null ||
            prev.length != e.value.length ||
            !prev.containsAll(e.value)) {
          unskipMapChanged = true;
          break;
        }
      }
    }
    if (unskipMapChanged) {
      _pauseExplicitUnskips = prunedUnskips;
      _pauseExplicitUnskipsDirty = true;
      // P3-1（v3.3.8 审计）：旧实现在此 `unawaited(_flushExplicitUnskipsIfDirty())`，
      // 辅助状态先于任务库落盘（DB 失败时撤销空洞永久丢失）。现只改内存并置 dirty，
      // 由调用方在 `_persist()` 成功后 `await _flushExplicitUnskipsIfDirty()`
      // （统一走 `_persistWithPauseAux`），失败时回滚到改前快照。
    }
    // 截止时间或重复设置发生变化时，先取消旧调度再统一重排，避免状态不一致。
    // P1-1：判定必须覆盖「一切会影响提醒触发时刻/是否触发」的字段——
    // - reminderOffsetMin：一次性提醒时刻 = due.subtract(offset)（notification_service L405）；
    // - monthlyDay / monthlyWeekday / monthlyWeekIndex / monthlyFromEnd：
    //   monthly 的「每月几号 / 第几个周几 / 倒数第 N 天」由它们决定（OS 周期闹钟，
    //   不重排则旧规则的闹钟继续按旧日期每月响，新规则永远不响）；
    // - repeatUntil / skipDates：interval 下次 occurrence 的边界（不重排则结束日期
    //   之后仍可能弹、已设置的跳过日不生效）。
    // 旧判定只比 dueDate/repeat/repeatMinute/repeatInterval/repeatWeekdays/repeatAnchor，
    // 「只改提前量 / 只改每月几号 / 只设结束日期」时 remindersChanged=false，旧提醒继续响。
    // P2-2（v3.1.9 审计）：把 title 从「重排提醒的字段族」里拆出来单独判定——
    // 复用上方已算好的 `titleChanged`（updated.title != old.title；anchored 由
    // updated 派生且不改 title，两者等价）。标题只影响通知**文案**，不影响触发
    // 时刻；而 `_cancelRemindersFor` 会连带撤销已排的「稍后提醒」（snooze 段），
    // `_scheduleRemindersFor` 又不重建它。拆开后可以只在 title 变化时保留
    // snooze 并按新标题重排（见下方）。
    final scheduleChanged = old.dueDate != anchored.dueDate ||
        old.repeat != anchored.repeat ||
        old.repeatMinute != anchored.repeatMinute ||
        old.repeatInterval != anchored.repeatInterval ||
        !_listEq(old.repeatWeekdays, anchored.repeatWeekdays) ||
        old.repeatAnchor != anchored.repeatAnchor ||
        old.reminderOffsetMin != anchored.reminderOffsetMin ||
        old.monthlyDay != anchored.monthlyDay ||
        old.monthlyWeekday != anchored.monthlyWeekday ||
        old.monthlyWeekIndex != anchored.monthlyWeekIndex ||
        old.monthlyFromEnd != anchored.monthlyFromEnd ||
        old.repeatUntil != anchored.repeatUntil ||
        // P3-1 / P3-3（v3.3.3 审计）：这里必须比对 `next`（完成/跳过互斥清理与
        // 规则变化清理 skip 之后的最终态）而非 `anchored`（清理前的中间变量）——
        // 否则 `status` 未变但 `doneDates` 被补写、或 `skipDates` 被互斥/规则清理
        // 改动时，remindersChanged 漏判 → 提醒落点不重排。
        !_listEq(old.skipDates, next.skipDates) ||
        // P3-3（v3.0.5 审计）：导入覆盖改写 doneDates（来源完成历史与本库不一致
        // 且 status 恰好未变）时，旧判定两个都不命中 → 不立即重排，重复提醒
        // 落点陈旧 ≤15 分钟（靠 _repeatContentSig 守护自愈）。落点计算依赖
        // isDoneOn 过滤（notification_service），doneDates 与 skipDates 同在
        // 「一切会影响提醒触发时刻/是否触发」的字段族，补入同口径比对。常规
        // 编辑路径 copyWith 不触碰 doneDates（恒等），本判定不会引入额外重排。
        !_listEq(old.doneDates, next.doneDates);
    // P3-3（v3.1.8 审计）：标题变化也要重排提醒。旧判定不含 title，改名后
    // 已排的一次性 / 重复提醒仍烘焙旧标题到点弹出（重复任务签名的 title
    // 段也要靠这次重排才会重算），用户按通知里的旧标题找不到任务，且标题
    // 含敏感信息时改名后仍会在锁屏显示旧内容。
    final remindersChanged = scheduleChanged || titleChanged;
    if (remindersChanged) {
      // P2-2（v3.1.9 审计）：只有「仅标题变化」才保留 snooze；改期 / 改重复
      // 规则时用户已重新定义提醒，撤销 snooze 是预期行为。
      final keepSnooze = titleChanged && !scheduleChanged;
      _cancelRemindersFor(updated.id, keepSnooze: keepSnooze);
      _scheduleRemindersFor(_tasks[i]);
      if (keepSnooze) {
        // 保留的 snooze 通知里烘焙的仍是旧标题，按原落点用新标题重排一次。
        unawaited(
            NotificationService.instance.rebuildPendingSnooze(_tasks[i]));
      }
    }
    // P3-1（v3.0.4 审计）：**导入覆盖翻转完成态时对账提醒**（完成族的第 6 个
    // 写入者）。importDedup 覆盖分支（allowStatusChange: true）可以改写已有任务
    // 的完成态（CSV / Excel / iCal 带状态列），但 remindersChanged 判定不含
    // status——todo→done 的一次性截止提醒不撤（到点对已完成任务弹提醒，一次性
    // 任务永不自愈）；done→todo 的提醒不重挂（需重启 App 才恢复）。此处与完成族
    // 五入口同口径：重复任务走「先撤后挂」，非重复走取消 / 恢复截止提醒。
    // allowStatusChange 为 false 的常规编辑路径 status 恒等于 old.status，不触发；
    // 与 remindersChanged 同时命中时完成族撤挂幂等重入（多一次 IPC，可接受）。
    final statusChanged = allowStatusChange && anchored.status != old.status;
    if (statusChanged) {
      if (_tasks[i].isRepeating) {
        _rescheduleRepeatOnCompletion(_tasks[i]);
      } else {
        _reconcileDeadlineOnCompletion(_tasks[i]);
      }
    }
    return true;
  }

  /// P0-1：批量编辑。对 [ids] 命中的任务逐一应用 [transform] 后落库。
  /// 复用 [updateTask] 而非直接改内存，确保提醒重排 / 拼音重算 / 持久化等既有
  /// 逻辑一致生效（避免走捷径导致「改了期但提醒没重挂」这类经典回归）。
  /// 批量 transform 是否真的改了这条任务（N2-P2-1 / N2-P3-7，v3.2.2 审计）。
  ///
  /// `copyWith` 即使无字段变化也会造新实例，故按序列化结果比较。批量编辑弹层的
  /// 确认计数（预演）与 [batchUpdateAs] 的实际计数必须共用本判据，否则会出现
  /// 「将更新 2 项 → 实际 0 项」或「全为重复任务 + 改优先级却整批早退」。
  static bool batchTransformChanged(Task original, Task next) =>
      !identical(next, original) &&
      jsonEncode(next.toJson()) != jsonEncode(original.toJson());

  /// 返回实际更新的条数；未命中的 id 静默跳过。
  /// P0-1：对 [ids] 批量施加 [transform]，返回实际更新条数。
  ///
  /// ⚠️ **不能用于修改完成态**。`updateTask` 会强制保留任务原有的 `status`、
  /// `completedAt`、`focusSecTotal`、`order`，因此 transform 里传 `status: done`
  /// 会被**静默丢弃**（返回条数照常，看起来成功实则无效）。
  /// 要改完成态请逐条调用 [toggleDone] / [setStatus]——它们还会顺带重排重复提醒。
  ///
  /// U1-2（v2.9.5 审计）：返回本次编辑的 `batchId`，供 [undoBatchEdit] **定向**撤销。
  /// 此前 [batchUpdate] 覆写单一缓冲（`List<Task> _lastEditBatch`），于是
  /// 「批量编辑 A → 10 秒内顺延 B → 点当前可见的那条横幅」会还原 B（缓冲里最后写入的），
  /// 而横幅文案说的是 A —— 用户看到「撤销」却撤销了别的操作。
  /// 改法：每次操作分配自增 [batchId]，快照进 `_editUndoLog`；撤销时按 id 取回对应快照。
  Future<int> batchUpdate(List<String> ids, Task Function(Task) transform) async =>
      (await batchUpdateAs(ids, transform)).$2;

  /// P0-1 / U1-2（v2.9.5 审计）：[batchUpdate] 的**定向**版本。
  ///
  /// 返回 `(batchId, 实际更新条数, saved)`。调用方应把 [batchId] 传给撤销横幅的
  /// [undoBatchEdit]，而不是依赖「最近一次」——见 [batchUpdate] 的 U1-2 说明。
  /// P2-2（v3.0.7 审计）：[saved] = 本次批量落盘是否成功；无实际变更时恒 true。
  Future<(int, int, bool)> batchUpdateAs(
      List<String> ids, Task Function(Task) transform,
      {Set<String>? excludeIds, bool skipRepeatingIds = false}) async {
    if (ids.isEmpty) return (0, 0, true);
    // P2-3（v3.2.0 审计）：[excludeIds] 由调用方按「本次操作是否真的会生效」算出
    // （批量改期跳过重复任务 / 一键顺延跳过重复与无截止任务）。旧实现把跳过的
    // id 也算进「已更新 N 条」，界面肯定文案与落库结果不符。
    final excluded = <String>{
      if (excludeIds != null) ...excludeIds,
      if (skipRepeatingIds)
        ...ids.map(byId).whereType<Task>().where((t) => t.isRepeating).map((t) => t.id),
    };
    // 先快照再逐条更新：更新会改动 _tasks，边遍历边改不安全。
    final targets =
        ids.where((id) => !excluded.contains(id)).map(byId).whereType<Task>().toList();
    // F1：批量编辑一次性改写 N 条且无快照，历史上「+N 天数输错 / 分类选错」不可逆。
    // 这里外套一份「改前快照」，供 [undoBatchEdit] 一键还原。
    // 撤销按 id 定位（见 [undoBatchEdit]），无需记录索引——中间有插删时索引会错位。
    final snapshot = targets.map((t) => t.copyWith()).toList();
    final auxSnapshot = _snapshotPauseExplicitUnskipsAux();
    final batchId = _nextBatchId++;
    var changed = 0;
    for (final t in targets) {
      // P2-4：循环内只改内存（拼音/提醒重排照常逐条生效），循环后统一落库一次。
      final next = transform(t);
      // P2-3（v3.2.0 审计）：transform 未产生任何字段变化 = 本条无事可做
      // （如无截止日期任务的「顺延」）。_applyTaskUpdate 只判 id 是否命中，
      // 旧实现会把这种 no-op 计进「已更新 N 条」并给出肯定文案。
      // N2-P3-7（v3.2.2 审计）：判据抽成 [batchTransformChanged]，批量编辑弹层
      // 的「将更新 N 项」预演与这里的实际计数共用同一口径。
      if (!batchTransformChanged(t, next)) continue;
      if (_applyTaskUpdate(next)) changed++;
    }
    var saved = true;
    if (changed > 0) {
      // U1-2：只登记**确实改了内容**的那些（无变更则无可撤销之物）。
      _editUndoLog[batchId] = snapshot;
      _trimUndoLog(_editUndoLog);
      notifyListeners();
      // P2-2（v3.0.7 审计）：透传落盘结果——旧实现 fire-and-forget，
      // DB 异常时「已更新 N 条任务」横幅照弹、重启回退且零反馈。
      // P3-1（v3.3.8 审计）：先落任务库，成功后再落辅助状态，失败回滚快照。
      saved = await _persistWithPauseAux(auxSnapshot);
    }
    return (batchId, changed, saved);
  }

  // ===== 批量编辑（改前快照 + 撤销）=====
  // 与删除撤销缓冲相互独立，互不覆盖。

  /// U1-2（v2.9.5 审计）：**定向**批量编辑撤销缓冲（`batchId` → 改前快照）。
  ///
  /// 此前只有单一 `_lastEditBatch` 槽位，后一次 `batchUpdate` 直接覆盖前一次，
  /// 而 SnackBar 是**队列**展示的（U2-4 修复后不再主动 hide）——于是多条撤销横幅
  /// 同时在队列里时，点任意一条的「撤销」都只还原**最后一次**编辑，横幅所指与实际
  /// 动作不一致。改为按操作 id 存储：每条横幅闭包持有自己那次操作的 id。
  ///
  /// 上限 [_kUndoLogMax] 条：超过即淘汰最旧的（10 秒窗口外的撤销机会本就过期，
  /// 留着只是内存）。淘汰是 FIFO，`_nextBatchId` 单调递增故无需重排。
  final Map<int, List<Task>> _editUndoLog = {};

  /// 删除撤销的定向缓冲（结构同上，但值是「任务 + 邻居锚点」）。
  final Map<int, _DeleteUndoEntry> _deleteUndoLog = {};

  /// P3-6（v3.1.0 审计）：合并撤销的定向缓冲（batchId → 归档集合还原信息）。
  /// 任务部分的快照在 [_editUndoLog]（由 batchUpdateAs 登记共用 batchId）。
  final Map<int, _MergeUndoEntry> _mergeUndoLog = {};

  /// 自增操作 id（删除 / 批量编辑共用一个序列，两套缓冲本身相互独立）。
  int _nextBatchId = 1;

  /// 撤销缓冲的条数上限（FIFO 淘汰）。
  static const int _kUndoLogMax = 16;

  /// 淘汰最旧的撤销记录，保持内存有界。
  void _trimUndoLog(Map<int, Object> log) {
    while (log.length > _kUndoLogMax) {
      final oldest = log.keys.reduce((a, b) => a < b ? a : b);
      log.remove(oldest);
    }
  }

  /// 撤销一次批量编辑：[batchId] 为 null / 0 时表示「撤销最近一次」
  /// （兼容既有测试与未升级的调用点）。
  ///
  /// P1-1(v2.7.6)：必须逐条应用完整更新链路而非直接改内存——批量顺延「+N 天」后撤销时，
  /// 截止日期会回滚，唯有重排链路会触发 `_cancelRemindersFor/_scheduleRemindersFor`
  /// 重排提醒，否则系统里残留的提醒仍指向顺延后的新日期（截止日期与通知错位）。
  ///
  /// P1-2(v2.7.6)：按 id 定位而非索引——快照记录的是 batchUpdate 执行时的列表位置，
  /// 之后若用户新增/删除/排序过任务，按旧索引写回会覆盖到无辜任务（数据错乱）。
  /// 这里用 `indexWhere(id)` 找当前位置；找不到说明任务已被删除，跳过（不复活）。
  ///
  /// P2-4：撤销循环内只改内存（逐条走 [_applyTaskUpdate]，提醒重排 / 拼音重算
  /// 照常生效），循环结束后统一 notify + 落库一次，消除 N 条 × 全量持久化的写放大。
  ///
  /// U1-2（v2.9.5 审计）：按 [batchId] 定向取回快照——点哪条横幅的「撤销」，
  /// 就撤销那次操作，而不是「最近一次」。
  ///
  /// P2-2（v2.9.6 审计）：返回是否真正生效——缓冲被清（恢复备份 / 淘汰）或
  /// 快照任务已全部不存在时 applied=false，由 `showUndoSnackBar` 提示
  /// 「撤销已失效」，不再静默 no-op（横幅承诺了「可撤销」，点了没反应比失败更糟）。
  /// P2-2（v3.0.7 审计）：追加 [saved]（落盘结果）——旧实现丢弃 `_persist()`
  /// 结果，落盘失败时内存撤销已生效、DB 未更新，调用方却只拿到 `true`
  /// （与 restoreTaskSnapshot 的「存在语义」同款错位）。applied=true +
  /// saved=false 时调用方应弹「写入失败」并仍按成功返回（全量写自愈），
  /// 与 [taskUndoAction] 三分支口径对齐。
  Future<({bool applied, bool saved})> undoBatchEdit([int? batchId]) async {
    final log = _editUndoLog;
    if (log.isEmpty) return (applied: false, saved: false);
    final id = (batchId == null || batchId == 0)
        ? log.keys.reduce((a, b) => a > b ? a : b)
        : batchId;
    final batch = log.remove(id);
    if (batch == null || batch.isEmpty) return (applied: false, saved: false);
    final auxSnapshot = _snapshotPauseExplicitUnskipsAux();
    var changed = false;
    for (final orig in batch) {
      if (byId(orig.id) == null) continue; // 任务已不在列表（被删除），不允许复活
      // _applyTaskUpdate 会强制保留 status/completedAt/focusSecTotal/order
      // （批量编辑本就不改这些字段），并复用提醒重排 / 拼音重算等既有逻辑。
      if (_applyTaskUpdate(orig)) changed = true;
    }
    if (!changed) return (applied: false, saved: false);
    notifyListeners();
    // P2-2（v3.0.7 审计）：透传落盘结果——applied=true + saved=false 时内存
    // 撤销已生效（全量写自愈），调用方弹「写入失败」而非「撤销已失效」。
    // P3-1（v3.3.8 审计）：辅助状态改为任务落盘成功后再写、失败回滚。
    final saved = await _persistWithPauseAux(auxSnapshot);
    return (applied: true, saved: saved);
  }

  /// P0-2：把 [ids] 任务的截止日期整体改到 [targetDay]（date-only，保留原时刻）。
  /// 语义是「改期」而非「加天数」——过期多久都拉到同一天，重复任务的重锚点不受影响，
  /// 提醒由 [updateTask] 统一重排。无截止日期的任务原样保留。返回实际更新条数。
  ///
  /// P2-2（v3.0.7 审计）：随 [batchUpdateAs] 异步化并透传落盘结果。
  Future<int> postponeTo(List<String> ids, DateTime targetDay) async =>
      (await postponeToAs(ids, targetDay)).$2;

  /// P0-2 / U1-2（v2.9.5 审计）：[postponeTo] 的**定向**版本，返回
  /// `(batchId, 条数, saved)`（末位为落盘结果，P2-2 v3.0.7 审计新增）。
  /// 顺延与批量编辑共用 [_editUndoLog]，故同样可被精确撤销。
  ///
  /// N-P2-1（v3.2.1 审计）：改期语义统一走 [Task.shiftedToDay]——旧实现只改
  /// dueDate，14:00–15:00 的时间段任务会被顺延成「昨天 14:00 → 明天 15:00」的
  /// 跨天区间（与 v3.2.0 P2-1 的日历拖拽完全同构，只是换了入口）。平移真源现在
  /// 只有一处：日历拖拽 / 批量改期 / 逾期顺延共用同一方法。
  Future<(int, int, bool)> postponeToAs(
          List<String> ids, DateTime targetDay) async =>
      batchUpdateAs(ids, (t) => t.shiftedToDay(targetDay),
          skipRepeatingIds: true);

  // ===== 删除（移入回收站，带撤销）=====
  // 用批量撤销缓冲，使「单个删除」与「多选批量删除」共用同一套撤销逻辑。
  //
  // U1-2（v2.9.5 审计）：[_lastBatch] / [_lastBatchAnchors] 这一对「单槽位」
  // 已被 [_deleteUndoLog]（`batchId` → [_DeleteUndoEntry]）取代。保留单槽位
  // 会让「删 A → 10 秒内删 B → 点当前那条横幅的撤销」恢复 B 而非 A
  // （横幅文案写的是 A）。改为按操作 id 存放，每条横幅闭包持有自己那次的 id。

  /// 批量删除指定 id 的任务：从任务列表移除，移入回收站（记录删除时间），
  /// 并取消其全部本地提醒。返回 `(batchId, 被删任务列表)`（按原始索引升序），
  /// `batchId` 供撤销横幅闭包定向恢复。
  ///
  /// U1-2（v2.9.5 审计）：原无返回值的 `_removeMany` 包装已无调用点，删除
  /// （analyze 曾报 unused_element）。
  ///
  /// P2-2（v3.0.7 审计）：异步化并透传落盘结果。落盘失败时**回滚内存**
  /// （按原索引插回任务、撤掉回收站副本、重挂提醒、注销本次撤销缓冲）并返回
  /// `(0, [])`——旧实现丢弃 `_persist()` 结果：列表已移除、DB 里还在，
  /// 重启「复活」且零提示（task_detail 删除后直接 pop，连横幅都没有）。
  /// 回滚口径与习惯侧 `deleteHabit` 失败分支一致（v3.0.6 审计 P3-2）：
  /// 「界面所见 = 库内实际」，调用方据 null/0 提示「删除未生效，请重试」。
  /// 注：自增 batchId 已被本次消费，不回退（只增不减）。
  Future<(int, List<Task>)> _removeManyAs(List<String> ids) async {
    // 收集待删任务的原始索引与对象（升序）
    final toRemove = <int, Task>{};
    for (final id in ids) {
      final i = _tasks.indexWhere((t) => t.id == id);
      if (i != -1) toRemove[i] = _tasks[i];
    }
    if (toRemove.isEmpty) return (0, const <Task>[]);

    final sortedIdx = toRemove.keys.toList()..sort(); // 升序
    // F-05：删除前先记锚点——取「左右两侧第一个不被本次删除波及」的任务 id，
    // 这样多个相邻任务同时被删时，锚点仍指向撤销后依然存在的任务。
    final anchors = <({String? prevId, String? nextId})>[];
    for (final i in sortedIdx) {
      String? prevId;
      for (var p = i - 1; p >= 0; p--) {
        if (!toRemove.containsKey(p)) {
          prevId = _tasks[p].id;
          break;
        }
      }
      String? nextId;
      for (var n = i + 1; n < _tasks.length; n++) {
        if (!toRemove.containsKey(n)) {
          nextId = _tasks[n].id;
          break;
        }
      }
      anchors.add((prevId: prevId, nextId: nextId));
    }
    // 按索引降序删除，保证删除时索引依然有效
    for (final i in sortedIdx.reversed) {
      final r = _tasks.removeAt(i);
      _cancelRemindersFor(r.id);
      _trash.insert(0, r.copyWith(deletedAt: DateTime.now()));
    }
    final batch = sortedIdx.map((i) => toRemove[i]!).toList(); // 升序
    // U1-2：登记到定向缓冲——本次删除的横幅闭包持有这个 batchId，
    // 点它的「撤销」只会撤销本次（哪怕期间又删了别的）。
    final batchId = _nextBatchId++;
    _deleteUndoLog[batchId] = _DeleteUndoEntry(batch, anchors);
    _trimUndoLog(_deleteUndoLog);
    notifyListeners();
    final ok = await _persist();
    if (!ok) {
      // P2-2（v3.0.7 审计）：落盘失败回滚内存（见方法注释）——回收站副本撤掉；
      // 提醒重挂；撤销缓冲注销（没有真删除，就无可撤销之物）。
      // L26（v3.0.8 审计）：插回位置按 **id + 锚点重新定位**，不再用 await 前的
      // 陈旧索引——等待落盘期间列表可能已变动（快速连点删除/新建等），按原索引
      // 升序插回会错位（不丢数据，仅顺序乱）。与习惯侧 v3.0.7 同口径
      // （setCheckInValue 回滚按 habitId + dateKey 定位）。锚点取删除时记下的
      // 「左右第一个不受本次删除波及」的任务 id，批内按原索引升序逐个插回，
      // 相对顺序与删除前一致。
      for (var k = 0; k < batch.length; k++) {
        final r = batch[k];
        if (_tasks.indexWhere((t) => t.id == r.id) != -1) continue; // 防御：已在
        final a = anchors[k];
        final nextIdx = a.nextId == null
            ? -1
            : _tasks.indexWhere((t) => t.id == a.nextId);
        final int at;
        if (nextIdx != -1) {
          at = nextIdx; // 插回右邻（仍存在）之前
        } else {
          final prevIdx = a.prevId == null
              ? -1
              : _tasks.indexWhere((t) => t.id == a.prevId);
          at = prevIdx == -1 ? 0 : prevIdx + 1; // 否则插回左邻之后 / 队首
        }
        _tasks.insert(at.clamp(0, _tasks.length), r);
      }
      _trash.removeWhere((t) => batch.any((b) => b.id == t.id));
      for (final r in batch) {
        _scheduleRemindersFor(r);
      }
      _deleteUndoLog.remove(batchId);
      notifyListeners();
      return (0, const <Task>[]);
    }
    _syncTrashExpireNotice(); // P1-12：新入回收站后重排过期预告
    // P3-1″（v3.3.1 审计）：作废凭据改到**落盘成功之后**。旧实现位于删除循环内
    // （`_persist()` 之前）：写库失败回滚时任务已插回活动列表，凭据却已丢失，
    // 之后「撤销跳过」无法还原当天完成态。落盘成功前的 await 期间任务不在
    // `_tasks` 中（unskipOccurrence 返回 false），凭据不会被误用。
    for (final r in batch) {
      _dropSkipUndoForTask(r.id);
    }
    return (batchId, batch);
  }

  /// P2-22 / U1-2（v2.9.5 审计）：从**所有**待撤销的删除缓冲中移除指定任务。
  ///
  /// 此前只动单一 `_lastBatch` 槽位；改为定向缓冲后必须遍历 [_deleteUndoLog]，
  /// 否则「删除后 10 秒内就彻底删除该任务」再点撤销，会把一个**物理上已不存在**
  /// 的任务复活到列表里（其附件目录已被 [AttachmentService.removeDir] 删掉）。
  /// 条目内的任务与锚点是一一对应的，删任一方都必须同步。
  void _dropFromUndoBuffer(String id) {
    _deleteUndoLog.removeWhere((_, e) {
      final k = e.tasks.indexWhere((t) => t.id == id);
      if (k == -1) return false;
      e.tasks.removeAt(k);
      if (k < e.anchors.length) e.anchors.removeAt(k);
      return e.tasks.isEmpty;
    });
  }

  /// 删除指定 id 的任务：从任务列表移除，并移入回收站（记录删除时间）。
  /// 返回被删除的任务（用于撤销 / 提示）。
  ///
  /// U1-2：需要定向撤销时请改用 [deleteTaskAs]（拿到 `batchId`）。
  ///
  /// P2-2（v3.0.7 审计）：返回 `Future<Task?>`——null = 没删到（id 不存在）
  /// **或**落盘失败（provider 已回滚内存，任务仍在列表）。旧实现
  /// fire-and-forget 后直接 pop，删除失败零反馈。调用方（task_detail）据此
  /// 停留并提示「删除未生效，请重试」，与习惯侧 `deleteHabit` 失败口径一致。
  Future<Task?> deleteTask(String id) async {
    final r = await deleteTaskAs(id);
    return r.$2;
  }

  /// [deleteTask] 的定向版本：返回 `(batchId, 被删任务)`。
  /// `batchId == 0` 表示没删到任何东西（id 不存在或落盘失败已回滚），
  /// 此时第二个元素为 null。
  Future<(int, Task?)> deleteTaskAs(String id) async {
    final r = await _removeManyAs([id]);
    return (r.$1, r.$2.isEmpty ? null : r.$2.first);
  }

  /// 多选批量删除：一次删除多个任务（移入回收站，可整体撤销）。
  ///
  /// U1-2：需要定向撤销时请改用 [deleteTasksAs]。
  ///
  /// P2-2（v3.0.7 审计）：返回是否删到且落盘成功（false 时已回滚内存）。
  Future<bool> deleteTasks(List<String> ids) async {
    final r = await deleteTasksAs(ids);
    return r.$1 != 0;
  }

  /// [deleteTasks] 的定向版本：返回 `(batchId, 被删任务列表)`。
  /// 落盘失败（已回滚）时为 `(0, [])`。
  Future<(int, List<Task>)> deleteTasksAs(List<String> ids) async =>
      _removeManyAs(ids);

  /// 撤销一次删除（支持批量）：从回收站取回，按**邻居锚点**归位，恢复其本地提醒。
  ///
  /// F-05 修复：不再用删除瞬间的下标（列表早已变动，陈旧下标会插错位置），改为
  /// 按记下的前后邻居 id 定位：
  ///  1) 前邻仍存在 → 插到它后面（最接近「原位」）；
  ///  2) 否则后邻仍存在 → 插到它前面；
  ///  3) 两端都不在了（邻居也被删并已彻底清除等）→ 落到所属**分区末尾**，
  ///     比按陈旧下标乱插安全得多。
  /// 归位后对该分区重算 [Task.order]，使手动排序重新连续（旧 order 会与邻居重叠）。
  ///
  /// U1-2（v2.9.5 审计）：[batchId] 为 null / 0 时取「最近一次」（兼容既有调用点）；
  /// 传入具体 id 则**只撤销那次删除**——点哪条横幅的「撤销」就还原哪一次操作。
  ///
  /// P2-2（v2.9.6 审计）：返回是否真正生效——缓冲为空 / 快照已被
  /// [_dropFromUndoBuffer] 作废（彻底删除、清空回收站）时返回 false，
  /// 由 `showUndoSnackBar` 提示「撤销已失效」，不再静默 no-op。
  ///
  /// P2-2（v3.0.7 审计）：返回具名记录 `(applied, saved)`（同 [undoBatchEdit]）——
  /// 旧实现丢弃 `_persist()` 结果，落盘失败时任务已回到列表（内存撤销生效）、
  /// DB 未更新，调用方却只拿到 `true`。applied=true + saved=false 时调用方
  /// 弹「写入失败」并仍按成功返回（全量写自愈），不误报「撤销已失效」。
  Future<({bool applied, bool saved})> undoDelete([int? batchId]) async {
    final log = _deleteUndoLog;
    if (log.isEmpty) return (applied: false, saved: false);
    final id = (batchId == null || batchId == 0)
        ? log.keys.reduce((a, b) => a > b ? a : b)
        : batchId;
    final entry = log.remove(id);
    if (entry == null || entry.tasks.isEmpty) return (applied: false, saved: false);
    final batch = entry.tasks;
    final anchors = entry.anchors;
    for (var k = 0; k < batch.length; k++) {
      final r = batch[k];
      final anchor = k < anchors.length
          ? anchors[k]
          : (prevId: null, nextId: null);
      _trash.removeWhere((t) => t.id == r.id);
      final at = _resolveUndoIndex(r, anchor);
      _tasks.insert(at, r);
      _scheduleRemindersFor(r);
      _renumberSection(_sectionNameOf(r));
    }
    // N-P3-10（v3.2.1 审计）：按原始列表显式结算今日三件名额（见方法注释）。
    _settleMitAfterRestore(batch.map((t) => t.id));
    notifyListeners();
    final saved = await _persist(); // P2-2（v3.0.7 审计）：透传落盘结果
    _syncTrashExpireNotice(); // P1-12：撤销删除后重排
    return (applied: true, saved: saved);
  }

  /// F-05：按邻居锚点解析撤销插入位置（见 [undoDelete] 的三档兜底）。
  int _resolveUndoIndex(Task r, ({String? prevId, String? nextId}) anchor) {
    final prevId = anchor.prevId;
    if (prevId != null) {
      final i = _tasks.indexWhere((t) => t.id == prevId);
      if (i != -1) return i + 1;
    }
    final nextId = anchor.nextId;
    if (nextId != null) {
      final i = _tasks.indexWhere((t) => t.id == nextId);
      if (i != -1) return i;
    }
    // 两端锚点都失效：落所属分区末尾（分区内最后一个任务的后面）；
    // 分区里一个任务都没有时插到列表末尾。
    final section = _sectionNameOf(r);
    for (var i = _tasks.length - 1; i >= 0; i--) {
      if (_sectionNameOf(_tasks[i]) == section) return i + 1;
    }
    return _tasks.length;
  }

  /// F-05：把某分区内任务的 [Task.order] 按当前显示顺序重算为 1,2,3…，
  /// 供撤销归位 / 外部批量改动后消除 order 空洞与重复，保证手动排序语义稳定。
  void _renumberSection(String section) {
    final list = homeTasks[section];
    if (list == null || list.isEmpty) return;
    for (var i = 0; i < list.length; i++) {
      final idx = _tasks.indexWhere((x) => x.id == list[i].id);
      if (idx != -1) {
        _tasks[idx] = _tasks[idx].copyWith(order: (i + 1).toDouble());
      }
    }
  }

  /// 从回收站恢复任务到任务列表（清除 deletedAt，放回顶部），并恢复其本地提醒。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（不在回收站 = false）。旧实现
  /// fire-and-forget：DB 异常时列表已恢复、重启又回回收站且零反馈。
  ///
  /// P3-3（v3.1.0 审计）：顺序从「插回 → 挂提醒 → 落盘」改为「插回 → 落盘 →
  /// 成功后才挂提醒」——旧顺序在写库失败时系统闹钟已挂出，重启后任务回到
  /// 回收站，而对一个「已删除」的任务的一次性截止提醒仍会准点弹出。与
  /// P3-5（v3.0.8 审计）「破坏性/副作用操作移到落盘确认之后」的纪律对齐；
  /// 失败分支根本不触碰通知（内存保留恢复态与 UI 一致，重启自回回收站），
  /// 无需幂等撤销已挂提醒。
  Future<bool> restoreFromTrash(String id) async {
    final i = _trash.indexWhere((t) => t.id == id);
    if (i == -1) return false;
    final t = _trash.removeAt(i);
    // P3-5（v3.1.3 审计）：从回收站恢复的旧任务（v3.1.2 前创建、索引为空）
    // 就地补算拼音，全拼搜索当次即可命中，不必等下一次冷启动的 load() heal。
    final restored = (_tryHealPinyin(t) ?? t).copyWith(deletedAt: null);
    _tasks.insert(0, restored);
    // N-P3-10（v3.2.1 审计）：恢复后结算今日三件名额（同 undoDelete 口径）。
    _settleMitAfterRestore([restored.id]);
    notifyListeners();
    final ok = await _persist();
    if (ok) {
      _scheduleRemindersFor(restored); // P3-3：先落盘、成功后再挂提醒
    }
    _syncTrashExpireNotice(); // P1-12：恢复后重排
    return ok;
  }

  /// P2-1：把一条**活动列表**中的任务直接移除（不进回收站）。
  ///
  /// 与 [permanentDelete] 的区别很关键——后者只作用于**回收站**（`_trash`），
  /// 对活动列表里的任务是彻底的 no-op。此前 occurrence_sheet 的「移到下一天」撤销
  /// 就是误用了 `permanentDelete(copy.id)`：副本仍在活动列表里，「撤销」形同虚设。
  ///
  /// 本方法用于清掉「系统自动生成、用户从未要求保留」的一次性副本——
  /// 放进回收站反而会让用户困惑。附件目录一并清理，避免孤立文件。
  /// 幂等：id 不存在时什么都不做。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（id 不存在 = true 幂等无操作）。
  /// 不内存回滚（与删除族不同）：本方法的调用方是「移到下一天」等复合撤销
  /// 闭包，按 `byId(copy.id) == null` 判内存移除是否生效（见
  /// [consumeUndoWrite]），回滚反而会破坏该判据。
  Future<bool> discardTask(String id) async {
    final before = _tasks.length;
    _tasks.removeWhere((t) => t.id == id);
    if (_tasks.length == before) return true; // 不存在，幂等
    _cancelRemindersFor(id);
    // P3-1″（v3.3.0 审计）：任务移除 → 跳过撤销凭据一并作废。
    _dropSkipUndoForTask(id);
    // 与 permanentDelete 同口径：作废删除撤销缓冲中的对应项，避免「先撤销移除、
    // 再点删除撤销」把已清理附件的任务复活成「文件不存在」。
    _dropFromUndoBuffer(id);
    notifyListeners();
    final ok = await _persist();
    // P3-5（v3.0.8 审计）：附件目录清理移到落盘成功之后——旧实现先删文件再
    // 落盘，「移到下一天」的副本清理失败时副本重启后回到列表、附件已丢。
    if (ok) AttachmentService.removeDir(id);
    return ok;
  }

  /// 在回收站中彻底删除某任务（不可恢复），并取消其本地提醒。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（不在回收站 = false）。旧实现
  /// fire-and-forget：DB 异常时回收站条目已消失、重启又回来且零反馈。
  ///
  /// U3-4（v3.0.8 审计）：补回收站成员守卫——文档自述「不在回收站 = false」，
  /// 但旧实现无论 id 是否在 `_trash` 都会撤提醒 + 删附件目录 + 落盘：一旦有
  /// 入口误传**活动任务** id，会静默删掉活动任务的附件。当前 UI 只传回收站
  /// id，未爆发；此守卫让「文档与实现一致」不再依赖调用方的自觉。
  ///
  /// P3-5（v3.0.8 审计）：附件目录清理移到落盘成功之后——旧实现先删文件再
  /// 落盘，失败时内存里条目已消失、库里还在，重启后条目「复活」但附件已物理
  /// 删除，详情页全部「文件不存在」（半删除态）。
  Future<bool> permanentDelete(String id) async {
    if (!_trash.any((t) => t.id == id)) return false;
    _trash.removeWhere((t) => t.id == id);
    _dropSkipUndoForTask(id); // P3-1″（v3.3.0 审计）：彻底删除后凭据作废
    _pruneMitIds([id]); // P3-1（v3.1.3 审计）：不可撤销的删除清掉悬空 MIT id
    _cancelRemindersFor(id);
    // P2-22：彻底删除后必须作废删除撤销缓冲中的对应项。此前 permanentDelete /
    // clearTrash 物理删除了附件却不清撤销缓冲，撤销窗口内先彻底删除再点撤销 →
    // 任务复活但附件已删，详情页附件全部「文件不存在」。
    _dropFromUndoBuffer(id);
    notifyListeners();
    final ok = await _persist();
    _syncTrashExpireNotice(); // P1-12：彻底删除后重排
    if (ok) AttachmentService.removeDir(id);
    return ok;
  }

  /// 清空回收站（全部彻底删除），并取消其中所有任务的本地提醒。
  ///
  /// P2-2（v3.0.7 审计）：返回落盘是否成功（回收站已空 = true 幂等无操作）。
  ///
  /// P3-5（v3.0.8 审计）：附件目录清理移到落盘成功之后（同 [permanentDelete]）。
  Future<bool> clearTrash() async {
    if (_trash.isEmpty) return true;
    final ids = _trash.map((t) => t.id).toList();
    for (final id in ids) {
      _cancelRemindersFor(id);
      _dropSkipUndoForTask(id); // P3-1″（v3.3.0 审计）：清空回收站 → 凭据作废
    }
    _trash.clear();
    _pruneMitIds(ids); // P3-1（v3.1.3 审计）：同上，清空回收站清掉悬空 MIT id
    // P2-22：清空回收站后同样作废删除撤销缓冲（附件已物理删除，不允许复活）。
    // U1-2：改为清空整张定向缓冲（不再只是「最近一次」那一条）。
    if (_deleteUndoLog.isNotEmpty) _deleteUndoLog.clear();
    notifyListeners();
    final ok = await _persist();
    NotificationService.instance.cancelTrashExpireNotice(); // P1-12：清空回收站即取消预告
    if (ok) {
      for (final id in ids) {
        // P0-1：清理附件目录。
        AttachmentService.removeDir(id);
      }
    }
    return ok;
  }

  /// 完整备份数据（任务 + 偏好 + 可选回收站），用于「备份与恢复」导出。
  /// [includeTrash] 为 true 时一并将回收站任务写入备份。
  Map<String, dynamic> backupData({bool includeTrash = true}) {
    final ver = AppVersion.current;
    return {
      'version': 3,
      'app': '有条',
      // U-1（v3.3.7 审计）：写入当前应用版本（PackageInfo / pubspec asset 单一真源），
      // 激活 backup_summary 的「应用版本：X」行；纯本地字段，不联网。
      if (ver.isNotEmpty) 'appVersion': ver,
      'tasks': _tasks.map((t) => t.toJson()).toList(),
      'trash': includeTrash
          ? _trash.map((t) => t.toJson()).toList()
          : <Map<String, dynamic>>[],
      'notifications_enabled': _notificationsEnabled,
      'sound_enabled': _soundEnabled,
    };
  }

  /// 备份 JSON 字符串（带缩进，便于人工查看与分段恢复）。
  String backupJson([bool includeTrash = true]) =>
      const JsonEncoder.withIndent('  ').convert(backupData(includeTrash: includeTrash));

  /// 从备份 JSON 字符串恢复：覆盖全部任务与偏好，并重排通知。
  /// [includeTrash] 为 true 且备份含回收站时，用备份的回收站覆盖当前回收站。
  ///
  /// P3-10（v2.9.4 审计）：返回值改为 [RestoreBlobsStats]（原 `Future<void>`）。
  /// 此前 [AttachmentService.restoreBlobs] 已经把「超单文件 / 非法名 / 体积
  /// 截断」逐项统计好（v2.9.3 的 P2-9 就建了 `summary()` 文案），但本方法
  /// 直接把返回值**丢弃**——于是「附件部分失败」时用户看到的是一句干净的
  /// 「已从备份恢复」，毫不知情有几张附件没回来。附件元数据（文件名、大小）
  /// 随任务 JSON 恢复了，用户点开却是「文件不存在」，属静默数据缺失。
  /// 现在把统计透出，由 [backup_sheet] 追加到恢复结果提示里。
  ///
  /// [rescheduleReminders] 控制「任务截止/重复提醒」的重排责任，默认 true
  /// （本方法内部 cancelAll + 重排）。传 false 表示调用方会用**恢复后的新偏好**
  /// 自己重排一次（见 `backup_sheet`：先 applyAppPrefs → provider.load()，
  /// load() 内部已重排），从而避免本方法用旧 DND/时区排一次再被立刻覆盖。
  /// ⚠️ 传 false 时调用方**必须**保证最终有一次重排，否则任务提醒会全部漏挂。
  Future<RestoreBlobsStats> restoreFromJson(String raw,
      {bool includeTrash = true,
      bool rescheduleReminders = true,
      bool applyLegacyToggles = true}) async {
    final data = jsonDecode(raw) as Map<String, dynamic>;
    // 结构预校验（P2-2）：`tasks` 必须是显式列表，无论 app 标记如何。
    // 旧逻辑 `app != '有条' && tasks is! List` 会放行「带『有条』标记但 tasks 缺失/
    // 非列表」的损坏/截断备份（list 兜底为 []），恢复时把现有任务+回收站**全清**，
    // 清空数据仅靠 UI 二次确认兜底——纵深防线单薄。现在校验层直接拒绝；
    // 「清空恢复」只允许 `tasks: []` 显式空数组这一条有意路径。
    if (data['tasks'] is! List) {
      throw Exception('不是「有条」的备份文件（缺少任务列表）');
    }
    // 干跑解析：任一任务字段非法（如未知 priority / category）先在此抛错，
    // 此时尚未清空内存态，用户数据不被破坏（修复前会留下空列表吓人）。
    final list = (data['tasks'] as List?) ?? [];
    final parsed = list
        .map((e) => Task.fromJson(e as Map<String, dynamic>))
        .toList();
    final trashParsed = <Task>[];
    if (includeTrash) {
      final trashList = (data['trash'] as List?) ?? [];
      trashParsed.addAll(
          trashList.map((e) => Task.fromJson(e as Map<String, dynamic>)));
    }
    // 全部解析通过后，才真正覆盖内存态并落库。
    // P2-3（v2.9.6 审计）：整体重载前**清空撤销缓冲**——批量编辑 / 删除的
    // 撤销横幅闭包持有的是恢复**前**的快照，恢复覆盖 `_tasks`/`_trash` 后再点
    // 残留横幅：走删除缓冲会把恢复前已删的任务 `insert` 回列表（凭空复活不属于
    // 恢复集的任务）；走编辑缓冲会按 id 命中恢复后的同 id 任务并回写成恢复前
    // 状态，静默污染恢复结果。横幅本身 10 秒即过期，清掉缓冲不会损失任何
    // 合法撤销机会。
    _editUndoLog.clear();
    _deleteUndoLog.clear();
    _mergeUndoLog.clear(); // P3-6（v3.1.0 审计）：合并撤销同上作废
    // P3-1″（v3.3.0 审计）：整库覆盖恢复 → 跳过撤销凭据全部作废。
    _skippedCompletionUndo.clear();
    // P1-2：恢复后统一按标题重算拼音首字母（旧版备份 pinyinInitials 多为空串，
    // 直接采用会导致恢复后拼音搜索静默失效），保证搜索始终可用。
    // A4（v3.1.1 功能增强）：全拼同口径重算——旧备份无 pinyinFull 时一并补齐，
    // 「首次恢复即完成回填」，之后编辑无需再判空补算。
    _tasks
      ..clear()
      ..addAll(parsed
          .map((t) => t.copyWith(
                pinyinInitials: Task.computePinyinInitials(t.title),
                pinyinFull: Task.computePinyinFull(t.title),
              ))
          .toList());
    // F-8（v2.8.5 审计）：覆盖恢复同样自愈 interval 缺锚点（下方 _persist 落库，
    // 与 load() 的自愈口径一致）。
    _healRepeatAnchors();
    if (includeTrash) {
      _trash
        ..clear()
        ..addAll(trashParsed);
    }
    // N7（v3.0.9 审计）：user_templates 段恢复**下沉进本体**——此前仅
    // backup_sheet 两个 UI 入口消费：恢复路径与生产者（_writeAutoBackup /
    // _doBackup）接线不对称，未来新增恢复入口（脚本 / 新 UI）会静默丢模板
    // （与 H1 同型的「生产者→消费者」缺口）。合并语义（只覆盖同 id）见
    // [UserTemplateStore.restoreAllFromBackup]；统计先落局部，返回前并入
    // [RestoreBlobsStats]，由调用方并入 failures 提示。
    final tplRaw = data['user_templates'];
    var tplRestored = 0;
    var tplTotal = 0;
    if (tplRaw is List) {
      final tpl = await UserTemplateStore.restoreAllFromBackup(tplRaw);
      tplRestored = tpl.restored;
      tplTotal = tpl.total;
    }
    // P2-3（v3.1.5 审计）：顶层 `notifications_enabled` / `sound_enabled` 是
    // 老格式里「随备份迁移的开关」。恢复确认框的「同时恢复设置」被关闭时，
    // 用户已明确表示不要恢复设置——旧实现仍无条件应用这两个键，备份里通知
    // 是关的就会让本机全部提醒（任务截止 / 简报 / 习惯打卡 / 回收站预告）
    // 静默失效，结果页只字未提；反之用户本机刻意关掉也会被突然打开。
    // [applyLegacyToggles] 由调用方按「是否同时恢复设置」传入。
    if (applyLegacyToggles) {
      if (data['notifications_enabled'] is bool) {
        _notificationsEnabled = data['notifications_enabled'];
      }
      if (data['sound_enabled'] is bool) _soundEnabled = data['sound_enabled'];
      // P2-6（v3.1.8 审计）：恢复设置时同步声音单一真源。
      NotificationService.soundEnabled = _soundEnabled;
    }
    // cancelAll 与开关无关：任务提醒本来就要按恢复后的任务集重排。
    NotificationService.instance.enabled = _notificationsEnabled;
    NotificationService.instance.cancelAll();
    // P3-10（v2.9.4 审计）：任务提醒的重排责任需要一个**显式**开关，不能靠
    // 「调用方待会儿会不会 load()」这种隐式契约来推断（一旦 applyAppPrefs 抛错
    // 走不到 load()，任务提醒就会彻底漏排——比冗余严重得多）。
    //
    // 原实现是无条件 `if (_notificationsEnabled) _rescheduleAllActive()`，
    // 早于偏好写入，于是产生两个问题：
    //   ① 冗余：两个恢复调用点随后都会走 applyAppPrefs → provider.load()，
    //      而 load() 内部（见 load 尾部）已再 _rescheduleAllActive() 一次，
    //      本轮结果被立刻覆盖；
    //   ② 错时窗口：本轮是用**旧 DND 时段 / 旧时区 override** 排出来的，
    //      新 DND 要等 load() 生效，中间存在一次可能提前/推迟响的窗口。
    // 调用方传入 rescheduleReminders: false 表示「我已排好/即将用新偏好重排」。
    // 默认 true：所有既有调用点（含单测）行为逐位不变。
    if (_notificationsEnabled && rescheduleReminders) _rescheduleAllActive();
    _recomputeIdSeq();

    // P2-1（v3.3.7 审计）：备份恢复保持任务字段逐字段保真，且**不再**登记「首次调整
    // 窗口时自动删除窗口外键」的待收口记录——复审 PROBE-1/2/3 实证连 v3.3.7 自己产出的
    // 健康备份（含手动连跳 / 空洞尾巴形态）都会被该指纹误判并静默删键。现改为「只提示
    // 不自动删」：统计疑似条数写进返回统计交 UI 告知用户，窗口外跳过一律按用户数据保留。
    final suspectedScan = _scanSuspectedWindowResidualTasks(parsed);
    // U-4（v3.3.6 审计）：整库覆盖恢复使会话前窗口内显式撤销来源失效，按与
    // `_skippedCompletionUndo.clear()` 同口径清空，避免旧库撤销空洞污染新恢复任务。
    _pauseExplicitUnskips = <String, Set<String>>{};
    // U-2（v3.3.6 审计）：同步持久化的迁移标记到实例镜像，消除「未 load 新实例默认
    // false ≠ 本机已迁移完成 true」的状态漂移。
    await AppVersion.resolve();
    final restorePrefs = await SharedPreferences.getInstance();
    _windowResidualMigrated =
        restorePrefs.getBool(_kPauseWindowResidualHealed) ?? false;
    // 清除 v3.3.7 遗留的自动收口记录（若存在），确保本次恢复不受旧记录影响。
    if (restorePrefs.containsKey(_kRestoreWindowResidualPending)) {
      await restorePrefs.remove(_kRestoreWindowResidualPending);
    }
    await _savePauseExplicitUnskips(restorePrefs);

    notifyListeners();
    // P3-6（v3.0.8 审计）：消费落盘结果并写进返回统计——旧实现丢弃，
    // 备份恢复可报「已恢复」而任务未落库（习惯侧已于 v3.0.6 消费 bool，
    // 任务侧这里是不对称的漏网口）。
    final ok = await _persist();
    // P0-1：还原附件二进制。备份里随任务 JSON 携带 base64 内联文件（key=attachments），
    // 在此统一写回 `attachments/<taskId>/`，保证手动恢复与自动备份还原都覆盖附件。
    // P3-10（v2.9.4 审计）：消费统计并作为返回值透出（原先直接丢弃）。
    final blobStats =
        await AttachmentService.restoreBlobs(data['attachments'] as Map<String, dynamic>?);
    blobStats.persisted = ok; // P3-6（v3.0.8 审计）：透出任务落盘结果
    // N7（v3.0.9 审计）：透出 user_templates 段恢复统计（total==0 = 备份
    // 无该段 / 老备份，调用方不提示）。
    blobStats.templatesRestored = tplRestored;
    blobStats.templatesTotal = tplTotal;
    // P2-1（v3.3.7 审计）：透出疑似旧版暂停窗口外残留条数（仅提示，不自动删）。
    blobStats.suspectedPauseResidualTasks = suspectedScan.count;
    // U-1（v3.3.8 审计）：透出首条命中任务 id，供恢复结果提示「查看」直达详情。
    blobStats.suspectedPauseResidualTaskId = suspectedScan.firstId;
    // F-11：覆盖恢复后回收本机旧附件。
    // 备份只带回「备份内存在的」附件字节，本机原有、备份中并不存在的任务附件目录
    // 会就此变成孤儿并持续占用私有空间（换机 / 用旧备份覆盖时尤其明显）。
    // 这里复用设置页「清理无主文件」的同一套计划器，按**恢复后**的任务元数据判定
    // 无主目录（同 id 取并集 → 绝不误删真实附件），一次性回收，省去用户手动再来一遍。
    try {
      await AttachmentService.deleteOrphans([..._tasks, ..._trash]);
    } catch (e) {
      // 清理失败不影响恢复结果（用户仍可在设置里手动清理）。
      AppLog.d('[恢复] 附件孤儿清理失败（忽略）：$e');
    }
    return blobStats;
  }

  /// P0-1：收集备份所需的附件二进制（base64 内联），随任务一起加密打包。
  /// [includeTrash] 为 true 时一并纳入回收站任务的附件。
  Future<Map<String, dynamic>> collectAttachmentBlobs(bool includeTrash) async {
    final tasks = <Task>[..._tasks];
    if (includeTrash) tasks.addAll(_trash);
    return AttachmentService.collectBlobs(tasks);
  }

  /// P3-4（v3.1.5 审计）：手动备份只取**附件路径清单**（不读字节），
  /// 真正的读取 / base64 / 预算 / 编码 / 加密交给
  /// [buildSnapshotBodyOffMainThread] 在后台 isolate 完成——与自动快照同源。
  Future<({List<AttachmentBlobSource> sources, int skipped})>
      planAttachmentBlobs(bool includeTrash) {
    final tasks = <Task>[..._tasks];
    if (includeTrash) tasks.addAll(_trash);
    return AttachmentService.planBlobSources(tasks);
  }

  /// P2-6（v2.9.1 审计）：任务表（CSV / Excel）的**单一口径**列定义。
  ///
  /// 此前 CSV 与 Excel 各写一份「8 列」结构，且都缺备注、标签、子任务、开始时间、
  /// 重复规则 / 提醒时刻、累计专注——用户把可读副本当归档 / 迁移副本用时**不可逆丢数据**
  /// （含标签与每周重复的任务导出后这些信息静默消失），且两处列定义随时可能漂移。
  /// 现在列与取值都收在这里，CSV 与 Excel 只负责各自的转义 / 写盘。
  static const List<String> taskTableHeaders = <String>[
    '标题',
    '优先级',
    '分类',
    '截止时间',
    '状态',
    '完成时间',
    '是否已删除',
    '开始时间',
    '备注',
    '标签',
    '子任务',
    '重复规则',
    '提醒',
    // T1-1：预计时长列（未设预估时留空）。
    '预计时长(分钟)',
    '累计专注(分钟)',
    // P1-10：附件清单列（开启「包含附件清单」时填充，否则整列为空）。
    '附件',
  ];

  /// 任务表的**原始（未转义）**一行取值，顺序与 [taskTableHeaders] 严格一致。
  /// [includeAttachments] 为 false 时「附件」列给出空串（保持列数对齐）。
  ///
  /// P3-3（v2.9.5 审计）：本方法委托 [taskTableCells]（真源）并逐项 `toString()`，
  /// 供 CSV 等纯文本格式使用。数值列在 CSV 里仍是文本（CSV 没有类型系统），
  /// Excel 路径请直接用 [taskTableCells]，否则「预计时长 / 累计专注」又会变回
  /// 文本单元格（不能求和 / 排序）。
  static List<String> taskTableValues(
    Task t, {
    required bool deleted,
    bool includeAttachments = false,
  }) =>
      taskTableCells(t, deleted: deleted, includeAttachments: includeAttachments)
          .map((v) => v.toString())
          .toList();

  /// P3-3（v2.9.5 审计）：任务表一行**单元格值**（Excel 路径的真源）。
  ///
  /// 与 [taskTableValues] 的唯一区别：数值列回传 **int** 而非字符串——Excel 侧
  /// `_set` 据此写入 [IntCellValue]，「预计时长(分钟)」「累计专注(分钟)」才能
  /// 求和 / 排序 / 透视（P3-6 修好了专注/习惯/打卡三表，任务表是最后一个漏网点）。
  /// 无值仍回传空串（保持列数对齐，与 CSV 逐字节一致）。
  static List<Object> taskTableCells(
    Task t, {
    required bool deleted,
    bool includeAttachments = false,
  }) {
    final due = t.dueDate == null ? '' : _fmt(t.dueDate!);
    final completed = t.completedAt == null ? '' : _fmt(t.completedAt!);
    // 备注 / 标题可能含换行：归一为空格，避免单个逻辑行在表格里被拆成多行。
    final note = t.note.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    return <Object>[
      t.title,
      _prioLabel(t.priority),
      _catLabel(t.category),
      due,
      t.done ? '已完成' : '未完成',
      completed,
      deleted ? '是' : '否',
      t.startDate == null ? '' : _fmt(t.startDate!),
      note,
      // P2-2（v2.9.9 审计）：标签分隔符从空格改为「、」——导入解析按
      // `[,，、;；/|]` 切分，空格分隔的多标签导回会被并成一个长标签，
      // 往返即丢。「、」在解析分隔符集合内，且与中文标签习惯一致。
      t.tags.where((e) => e.isNotEmpty).join('、'),
      t.subtaskTotal == 0 ? '' : '${t.subtaskDone}/${t.subtaskTotal}',
      t.repeatSummary,
      _reminderLabel(t),
      // T1-1：预计时长（无预估留空，保持列数对齐）。P3-3：int 直写。
      // hasEstimate 契约保证 estimateMinutes 非空且 >0，此处 `!` 安全
      // （否则 int? 会与 `<Object>` 列表字面量类型不匹配，analyze 报错）。
      t.hasEstimate ? t.estimateMinutes! : '',
      t.focusSecTotal > 0 ? (t.focusSecTotal / 60).round() : '',
      includeAttachments ? _attachmentSummary(t, true) : '',
    ];
  }

  /// 提醒列文案：重复任务给出每个循环日的提醒时刻；一次性任务给出相对截止的提前量。
  static String _reminderLabel(Task t) {
    if (t.isRepeating) {
      final m = t.repeatMinute;
      return m == null ? '' : _fmtMinute(m);
    }
    if (t.dueDate == null) return '';
    return t.reminderOffsetMin > 0 ? '提前 ${t.reminderOffsetMin} 分钟' : '准时';
  }

  /// 导出可读 CSV（列见 [taskTableHeaders]，含备注 / 标签 / 子任务 / 提醒 / 专注等）。
  /// [includeTrash] 为 true 时，回收站任务也一并列出（「是否已删除」列标记为「是」）。
  ///
  /// P2-5（v2.9.1 审计）：UTF-8 BOM 由调用方（导出弹层）在拼装整份文件时补在最前
  /// ——见 export_sheet 的 CSV 分支（此处只负责单表内容，不重复插 BOM）。
  String exportCsv({bool includeTrash = false, bool includeAttachments = false}) {
    final buf = StringBuffer();
    // 表头保持不带引号的朴素写法（与习惯 / 专注表的表头一致，也便于人眼与外部脚本读），
    // 数据行则统一加引号并过 [csvCell] 转义。
    buf.writeln(taskTableHeaders.join(','));
    void writeRow(Task t, bool deleted) {
      final cells = taskTableValues(t,
          deleted: deleted, includeAttachments: includeAttachments);
      buf.writeln(cells.map((v) => '"${csvCell(v)}"').join(','));
    }

    for (final t in _tasks) {
      writeRow(t, false);
    }
    if (includeTrash) {
      for (final t in _trash) {
        writeRow(t, true);
      }
    }
    return buf.toString();
  }

  /// 导出可读 Markdown 清单（未完成 / 已完成两组；可选回收站）。
  /// [includeTrash] 为 true 且回收站非空时，追加「回收站」分组。
  String exportMarkdown({bool includeTrash = false, bool includeAttachments = false}) {
    final buf = StringBuffer();
    buf.writeln('# 有条 任务导出');
    buf.writeln('');
    buf.writeln('> 导出时间：${_fmt(DateTime.now())}');
    // P3-10（v2.9.6 审计）：明确「MD 是可读摘要、CSV/Excel 才是完整字段」——
    // 任务 MD 缺标签 / 子任务 / 开始时间 / 提醒 / 是否已删除等列（它们在
    // [taskTableHeaders] 真源里），此前无任何说明，用户会把 MD 当迁移副本用
    // 而不可逆丢字段。
    buf.writeln('> 说明：Markdown 为**可读摘要**（不含标签、子任务、开始时间、'
        '提醒等完整字段）；归档 / 迁移请用 CSV 或 Excel 导出。');
    buf.writeln('');
    buf.writeln('## 未完成（${_tasks.where((e) => !e.done).length}）');
    for (final t in _tasks.where((e) => !e.done)) {
      final due = t.dueDate == null ? '' : ' ｜ 截止 ${_fmt(t.dueDate!)}';
      final rep = t.repeatFull.isNotEmpty ? ' ｜ ${t.repeatFull}' : '';
      // T1-1：MD 副本也带上预计时长（与 CSV/Excel 的「预计时长」列同口径）。
      final est = t.hasEstimate ? ' ｜ 预计 ${_mdDuration(t.estimateMinutes!)}' : '';
      // P1-10：开启「包含附件清单」时，任务行后追加附件摘要。
      final att = _attachmentSummary(t, includeAttachments);
      buf.writeln('- [ ] ${_mdText(t.title)} ｜ ${_prioLabel(t.priority)} / ${_catLabel(t.category)}$due$rep$est${att.isNotEmpty ? ' ｜ $att' : ''}');
    }
    buf.writeln('');
    buf.writeln('## 已完成（${_tasks.where((e) => e.done).length}）');
    for (final t in _tasks.where((e) => e.done)) {
      final c = t.completedAt == null ? '' : ' ｜ 完成于 ${_fmt(t.completedAt!)}';
      final rep = t.repeatFull.isNotEmpty ? ' ｜ ${t.repeatFull}' : '';
      final est = t.hasEstimate ? ' ｜ 预计 ${_mdDuration(t.estimateMinutes!)}' : '';
      final att = _attachmentSummary(t, includeAttachments);
      buf.writeln('- [x] ${_mdText(t.title)} ｜ ${_prioLabel(t.priority)} / ${_catLabel(t.category)}$c$rep$est${att.isNotEmpty ? ' ｜ $att' : ''}');
    }
    if (includeTrash && _trash.isNotEmpty) {
      buf.writeln('');
      buf.writeln('## 回收站（${_trash.length}）');
      for (final t in _trash) {
        final d = t.deletedAt == null ? '' : ' ｜ 删除于 ${_fmt(t.deletedAt!)}';
        final att = _attachmentSummary(t, includeAttachments);
        buf.writeln('- [x] ${_mdText(t.title)} ｜ ${_prioLabel(t.priority)} / ${_catLabel(t.category)}$d${att.isNotEmpty ? ' ｜ $att' : ''}');
      }
    }
    return buf.toString();
  }

  static String _fmt(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} '
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  static String _fmtMinute(int m) =>
      '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';

  /// T1-1：分钟数 → MD 里的可读时长（与解析器 [TaskParser.formatDuration] 同款文案）。
  static String _mdDuration(int mins) {
    if (mins < 60) return '$mins 分钟';
    final h = mins ~/ 60;
    final m = mins % 60;
    return m == 0 ? '$h 小时' : '$h 小时 $m 分';
  }
  static String _prioLabel(Priority p) =>
      p == Priority.high ? '高' : p == Priority.medium ? '中' : '低';
  static String _catLabel(Category c) =>
      c == Category.work ? '工作' : c == Category.life ? '生活' : '学习';

  /// P3-10（v2.9.1 审计）：Markdown 导出**不再**复用 [csvCell]。
  ///
  /// csvCell 的职责是防「以 `=` `+` `-` `@` 开头的单元格被 Excel 当公式执行」，
  /// 而 Markdown 没有公式执行面：套用它会给 `=` 开头的标题硬加 `'` 前缀、把引号
  /// 变成 `""`，污染「可读副本」。MD 侧只做换行归一（否则一条任务会被拆成多行、
  /// 破坏清单结构）。
  static String _mdText(String s) => s.replaceAll(RegExp(r'[\r\n]+'), ' ');

  /// P1-10：从任务附件派生「附件：a.jpg(1.2MB), b.m4a(34KB)」摘要文本。
  /// [enabled] 为 false 或任务无附件时返回空串；超长截断省略，避免单元格过大。
  static String _attachmentSummary(Task t, bool enabled) {
    if (!enabled || t.attachments.isEmpty) return '';
    final parts = t.attachments
        .map((ref) => '${ref.fileName}(${ref.sizeLabel})')
        .toList();
    var s = '附件：${parts.join(', ')}';
    if (s.length > 200) s = '${s.substring(0, 197)}…';
    return s;
  }

  /// 新建任务时按 dueDate 调度本地通知
  Future<void> scheduleFor(Task task) async {
    await NotificationService.instance.scheduleForTask(task);
  }

  /// 重复任务当前是否仍应（重新）挂重复提醒。
  ///
  /// **唯一权威判据是 [Task.repeatUntil]（重复是否已结束）**，与 [Task.dueDate]
  /// 是否设置 / 是否已过**完全无关**。
  ///
  /// F-1（P1）：历史上这里对非 interval 类型要求 `dueDate != null &&
  /// !_dateHasPassed(dueDate)`，而录入侧会把重复任务的 dueDate 钉成「创建当天
  /// 23:59」——创建次日该门槛恒为 false。于是「本次跳过 / 撤销跳过 / 编辑保存 /
  /// 通知总开关关→开 / 覆盖恢复」这些「先取消、再按门槛重挂」的常规操作，
  /// 取消之后就再也挂不回来：系统里的周期闹钟被取消且不再注册，任务卡片仍显示
  /// 「每天」，却永久静默不响，且没有任何自愈机制（跨天守护原先只补 interval）。
  /// P1-2 当年已为 interval 修过同一问题（注释写明「旧门槛会让无 dueDate 的
  /// interval 首轮后永久丢失」），此处把该修法推广到**全部**重复类型。
  ///
  /// F3 的 [repeatUntil] 前置判断保留：`repeatUntil` 为 date-only「含当日」，
  /// [_dateHasPassed] 以「今天 00:00」为界，故「结束日 = 今天」仍算有效、
  /// 「结束日 = 昨天」（即 endRepeat 的写法）才算结束。
  ///
  /// 暴露为 `@visibleForTesting` 便于回归测试直接钉死这条门槛
  /// （F-1 的复现路径正是「dueDate 已过 + 各类常规操作后仍必须重挂」）。
  @visibleForTesting
  static bool shouldScheduleRepeatReminder(Task t) {
    if (!t.isRepeating || t.repeatMinute == null) return false;
    final u = t.repeatUntil;
    if (u != null) {
      final until = DateTime.tryParse(u);
      if (until != null && _dateHasPassed(until)) return false;
    }
    return true;
  }

  /// 为单个任务调度其全部本地提醒（截止提醒 + 重复提醒）。
  /// 重复提醒只在「重复未结束」时才调度（见 [shouldScheduleRepeatReminder]）。
  ///
  /// F-1（v2.8.5 审计）：两类提醒**互斥**——重复任务的提醒只由
  /// [NotificationService.scheduleRepeatReminder] 负责（结束由 repeatUntil 表达），
  /// 不再因其残留的 dueDate 额外挂一条用户不可见、改不了的一次性「截止提醒」
  /// （此前同一任务会在循环提醒之外再多挂一条同标题通知，到 dueDate 当天双响）。
  void _scheduleRemindersFor(Task t) {
    if (shouldScheduleDeadlineReminder(t)) {
      NotificationService.instance.scheduleForTask(t, playSound: _soundEnabled);
    }
    if (shouldScheduleRepeatReminder(t)) {
      NotificationService.instance.scheduleRepeatReminder(t, playSound: _soundEnabled);
    }
  }

  /// F-1（v2.8.5 审计）：是否应挂「一次性截止提醒」。
  ///
  /// 唯一判据：有 dueDate 且**非重复任务**。重复任务即便带 dueDate 也返回 false
  /// ——其提醒由 [shouldScheduleRepeatReminder] 的重复链路负责，二者互斥。
  /// 暴露为 `@visibleForTesting` 便于回归测试钉死「重复任务不得产生截止提醒」。
  @visibleForTesting
  static bool shouldScheduleDeadlineReminder(Task t) =>
      t.dueDate != null && !t.isRepeating;

  /// 取消单个任务的全部本地提醒（截止提醒 + 重复提醒）。
  ///
  /// [keepSnooze]：是否保留已排的「稍后提醒」（P2-2，v3.1.9 审计）。仅**标题
  /// 变化**时传 true —— 改名与提醒时刻无关，旧实现一并 `cancel` 掉 snooze 段
  /// 且没有重建入口，用户会被静默取消掉自己刚点的「稍后提醒」。取消后仍由
  /// 调用方用 [NotificationService.rebuildPendingSnooze] 按新标题重排。
  ///
  /// [keepRepeatSlots]（P3-1，v3.2.8 审计）：是否保留已下发的 0..7 号重复提醒
  /// 槽位。occurrence-only 的撤销（对未来循环日标记完成 → 10 秒内撤销）此前
  /// 只保住了 snooze 段，`cancelRepeatReminder` 仍无条件撤掉全部槽位——包括
  /// **今天已经展示**的那条提醒；展示通知不会因重排重建，于是「在预览里点了
  /// 明天、又撤销」会静默丢掉今天还没处理的提醒。与 [markOccurrenceDone] 的
  /// `cancelCurrent: false` 同口径：不撤当前调度，只按新状态重排。
  void _cancelRemindersFor(String id,
      {bool keepSnooze = false, bool keepRepeatSlots = false}) {
    NotificationService.instance.cancel(id, keepSnooze: keepSnooze);
    if (!keepRepeatSlots) {
      NotificationService.instance.cancelRepeatReminder(id);
    }
  }

  /// 重复任务完成态变更后（setStatus / toggleDone /
  /// restoreTaskSnapshotPersisted / markOccurrenceDone / unmarkOccurrenceDone
  /// 五入口共用）重排其重复提醒。
  ///
  /// [cancelCurrent]（P2-2，v3.0.4 审计）：是否先撤该任务**当前**的全部调度。
  /// 「整体完成态切换」（setStatus / toggleDone——今日 occurrence 必受影响）
  /// 与导入覆盖对账（P3-1）保持默认 true；**occurrence 级入口**
  /// （markOccurrenceDone / unmarkOccurrenceDone / skipOccurrence /
  /// unskipOccurrence 的未来日操作）传 false——「在预览里标记 3 天后完成」
  /// 语义上不涉及今天，旧实现的无条件撤会把今日展示中的提醒、今日挂起的
  /// 「稍后提醒」（snooze 撤得掉、不重建，静默丢失）与今日「已完成 ✓」确认条
  /// 一并撤掉。不撤时仅重挂：`_repeatContentSig` 含 doneDates/skipDates，
  /// 未来日变更会令签名变化 → 落点重算真实下发，不会被 armed 缓存挡住。
  ///
  /// P2-2（v3.0.3 审计）完成族收口：**先撤后挂**（与 [skipOccurrence] 同款）。
  /// 旧实现只 `scheduleRepeatReminder` 重排，留下三重缺口——
  /// ① 今天已响的展示通知不撤：插件 `zonedSchedule` 同 id 只更新系统闹钟与
  ///    调度缓存、不撤已展示通知，而重排只取消「尾部多余槽位」（0 号槽恰在
  ///    新列表范围内）→ 通知栏残留「提醒 + 已完成 ✓」两条矛盾通知，残留提醒
  ///    的「稍后提醒」还可对已完成任务再排提醒；
  /// ② 已挂的 snooze（独立段）完全不受重排管辖——snooze 挂起后完成，10 分钟后
  ///    已完成的任务照常弹提醒（与习惯侧 P2-7 v2.9.5 修复场景完全同构）；
  /// ③ repeatUntil 已过（[shouldScheduleRepeatReminder] = false）时什么都不做，
  ///    旧闹钟与展示通知全部残留。
  /// 现统一先 `_cancelRemindersFor`（[NotificationService.cancel] 含 snooze 段 +
  /// [NotificationService.cancelRepeatReminder] 撤 0..7 槽并作废落点签名缓存）
  /// 再按新状态重挂。入口守卫另见 `snoozeTaskReminder`（done / repeatEnded 早退）
  /// 与 main._doSnooze（done 覆盖式如实回报）。
  void _rescheduleRepeatOnCompletion(Task t, {bool cancelCurrent = true}) {
    if (cancelCurrent) {
      _cancelRemindersFor(t.id); // P2-2（v3.0.3 审计）：先撤展示槽位 + snooze 段
    }
    // P1-2：门槛统一收口到 [shouldScheduleRepeatReminder]（interval 不再受 dueDate 限制）。
    if (shouldScheduleRepeatReminder(t)) {
      NotificationService.instance.scheduleRepeatReminder(t, playSound: _soundEnabled);
    }
  }

  /// 非重复任务完成态变更后：取消 / 恢复其一次性「截止时间提醒」。
  /// - 完成（含提前完成）：取消已调度的截止提醒，避免到期后仍弹出。
  /// - 取消完成：若截止时间未过，恢复调度。
  /// 重复任务不在此处理——F-1（v2.8.5 审计）起重复任务的提醒**只**由
  /// [shouldScheduleRepeatReminder] 的重复链路负责（与其截止提醒互斥），
  /// 当天完成由 [scheduleRepeatReminder] 内部依据 done/completedAt 跳过今日落点，
  /// 故直接跳过。
  void _reconcileDeadlineOnCompletion(Task t) {
    if (t.isRepeating) return;
    if (t.done) {
      NotificationService.instance.cancel(t.id);
    } else if (t.dueDate != null && t.dueDate!.isAfter(DateTime.now())) {
      NotificationService.instance.scheduleForTask(t, playSound: _soundEnabled);
    }
  }

  /// 统一重排所有活动任务的提醒：未完成且未过期的截止提醒 + 未过期的重复提醒。
  /// 用于开关/声音变化、启动时刷新。
  void _rescheduleAllActive() {
    final now = DateTime.now();
    for (final t in _tasks) {
      // F-1（v2.8.5 审计）：调度互斥——重复任务不再挂一次性截止提醒；
      // 存量用户的系统里可能仍挂着升级前的「双响」截止闹钟，这里顺手幂等取消。
      if (t.isRepeating && t.dueDate != null) {
        NotificationService.instance.cancel(t.id);
      }
      if (!t.done &&
          !t.isRepeating &&
          t.dueDate != null &&
          t.dueDate!.isAfter(now)) {
        NotificationService.instance.scheduleForTask(t, playSound: _soundEnabled);
      }
      // P1-2：门槛统一收口到 [shouldScheduleRepeatReminder]——interval 重复提醒
      // 不再因 dueDate 缺失 / 已过而漏挂（否则首轮后永久丢失）。
      if (shouldScheduleRepeatReminder(t)) {
        NotificationService.instance.scheduleRepeatReminder(t, playSound: _soundEnabled);
      }
    }
  }

  /// P2-3（v2.8.6 审计）：设置页修改「提醒时区」后的公开重排入口。
  /// 时区变化会平移全部已挂落点，必须整体重排；习惯打卡提醒不在本 Provider
  /// 管辖内，经 [onGuardTick] 回调（main.dart 注入的 habit.scheduleAllReminders）补挂。
  void rescheduleAllNotifications() {
    if (!_notificationsEnabled) return;
    _rescheduleAllActive();
    onGuardTick?.call();
  }

  /// 列表内容是否相等（[List] 默认 == 比较引用，重复星期 / 跳过日期需按内容比较）。
  /// P1-1：泛型化——除 repeatWeekdays(List<int>) 外，skipDates(List<String>) 也按内容比较。
  static bool _listEq<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// 判断日期是否已完全过去（以「今天 00:00」为界，与 dueDate 的 23:59 语义一致）。
  static bool _dateHasPassed(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return DateTime(d.year, d.month, d.day).isBefore(today);
  }
}

/// U1-2（v2.9.5 审计）：一次删除操作的撤销凭据。
///
/// [tasks] 与 [anchors] 严格一一对应（同下标），删任一方都要同步删另一方
/// （见 [TaskProvider._dropFromUndoBuffer]）。以**可变列表**持有是因为
/// 「删除后 10 秒内又彻底删除其中某条」需要就地剔除。
class _DeleteUndoEntry {
  final List<Task> tasks;
  final List<({String? prevId, String? nextId})> anchors;
  _DeleteUndoEntry(this.tasks, this.anchors);
}

/// P3-6（v3.1.0 审计）：标签合并撤销的归档集合还原信息。
/// 任务部分的改前快照由 batchUpdateAs 登记进 [_editUndoLog]，与 [_mergeUndoLog]
/// 共用同一个 batchId；撤销时两侧一起还原。
class _MergeUndoEntry {
  final String source;
  final String target;

  /// 合并时 source 是否处于归档态（true = 撤销时把归档态还给 source）。
  final bool sourceWasArchived;
  const _MergeUndoEntry({
    required this.source,
    required this.target,
    required this.sourceWasArchived,
  });
}

/// 自动备份快照的轻量描述（供「备份与恢复」面板列出与还原）。
class AutoBackupEntry {
  final DateTime date; // 快照对应的本地日期（YYYY-MM-DD）
  final File file; // 快照文件（App 私有文档目录 backup/auto/ 下）
  /// L-08：该快照是否为加密信封（.enc.json）。还原时需先解密。
  final bool encrypted;
  /// A1（v3.1.1 功能增强）：是否为「恢复前快照」（backup/pre-restore/ 下、
  /// 时间戳文件名）。面板以此区分标签；还原流程与普通快照完全一致。
  final bool preRestore;
  /// P3-2（v3.1.2 审计）：该快照生成时附件是否因体积超限被剥离（文件名带
  /// .noattach 标记）。回滚点不含附件字节——回滚后任务仍挂着已不存在的附件
  /// 引用，面板必须如实标注，不得让人误以为「有回滚点就万事大吉」。
  final bool attachmentsStripped;
  const AutoBackupEntry({
    required this.date,
    required this.file,
    this.encrypted = false,
    this.preRestore = false,
    this.attachmentsStripped = false,
  });

  /// 友好展示：M月D日（恢复前快照附 HH:mm，便于区分同日多次恢复的回滚点）。
  String get label {
    final base = '${date.month}月${date.day}日';
    return preRestore
        ? '$base ${date.hour.toString().padLeft(2, '0')}:'
            '${date.minute.toString().padLeft(2, '0')} 恢复前'
        : base;
  }

  /// 副标题：明确标注加密状态（L-08 的知情权部分）与附件剥离事实（P3-2）。
  String get statusLabel {
    final enc = encrypted ? '已加密' : '明文';
    return attachmentsStripped ? '$enc · 不含附件' : enc;
  }
}

/// 监听 App 生命周期：回到前台（resumed）时补一次每日重置检查，
/// 覆盖「App 后台挂了一夜、系统节流了周期守护」的边界。
class _LifecycleObserver extends WidgetsBindingObserver {
  final TaskProvider _provider;
  _LifecycleObserver(this._provider);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_provider.checkDailyReset());
      // P3-3（v3.1.4 审计）：覆盖「后台挂了一夜、跨天回调被系统节流」的
      // 边界。与 onDayChanged 共用互斥 + 同日早退，不会重复写快照。
      unawaited(_provider.triggerAutoBackup());
    }
  }
}

/// P3-7（v3.1.4 审计）：主 isolate 交给后台 isolate 的「快照原料」。
/// 全部是纯 JSON / 字符串 / 数字，跨 isolate 传递无需任何插件状态。
typedef SnapshotAssembly = ({
  Map<String, dynamic> payload,
  List<AttachmentBlobSource> sources,
  int preSkipped,
  bool tplCollectFailed,
});

/// P3-7（v3.1.4 审计）：后台组装结果。`oversize=true` 时 `body` 为空串，
/// 调用方按既有语义跳过本日快照（绝不写「取得回来」无望的废文件）。
/// P3-4（v3.1.5 审计）：附带附件收集统计（`__skipped` 的解析结果）——
/// 手动备份把它拼进结果提示，后台化后不必再回主线程重算一遍。
typedef SnapshotBodyResult = ({
  String body,
  bool stripped,
  int estimatedBytes,
  bool oversize,
  CollectBlobsStats attachStats,
});

/// P3-7（v3.1.4 审计）：快照重活的**同步单一真源**，设计上只在后台
/// isolate 内执行（顶层函数，闭包不捕获 ChangeNotifier / Timer / Stream）。
///
/// 覆盖报告点名的三处主 isolate 阻塞：① 附件逐文件 readAsBytes + base64；
/// ② [DataIo.trimForExport] / [DataIo.estimateJsonBytes] 对整份载荷的扫描；
/// ③ indent JSON 与 AES-GCM / PBKDF2。输出结构与 v3.1.3 逐字段一致
/// （`attachments.__skipped` 统计、剥离标记、加密信封均不变），因此
/// BackupValidator / restoreBlobs 的既有契约不受影响。
@visibleForTesting
SnapshotBodyResult buildSnapshotBodySync(
  Map<String, dynamic> basePayload,
  List<AttachmentBlobSource> sources,
  int preSkipped,
  bool encryptOn,
  String? pass,
  int budget,
) {
  final payload = Map<String, dynamic>.from(basePayload);
  payload['attachments'] = AttachmentService.collectBlobsFromSourcesSync(
      sources,
      preSkipped: preSkipped);
  // P3-4（v3.1.5 审计）：统计在剥离**之前**读出——trimForExport 会把整个
  // attachments 段删掉，事后无从得知跳过了几个附件。
  final attachStats = readCollectStats(
      payload['attachments'] as Map<String, dynamic>);
  final (trimmed, stripped) = DataIo.trimForExport(payload);
  final estimatedBytes = DataIo.estimateJsonBytes(trimmed);
  if (estimatedBytes > budget) {
    return (
      body: '',
      stripped: stripped,
      estimatedBytes: estimatedBytes,
      oversize: true,
      attachStats: attachStats,
    );
  }
  return (
    body: encodeSnapshotSync(trimmed, encryptOn, pass),
    stripped: stripped,
    estimatedBytes: estimatedBytes,
    oversize: false,
    attachStats: attachStats,
  );
}

/// P3-5（v3.1.5 审计）：统计「回退主 isolate 组装」的次数，用于设置页如实
/// 提示「本次快照在主线程完成」。只在真的发生回退时自增（测试据其断言）。
int buildSnapshotMainIsolateFallbacks = 0;

/// P3-7（v3.1.4 审计）：把 [buildSnapshotBodySync] 移到后台 isolate。
///
/// P3-5（v3.1.5 审计）：旧实现 `catch (e)` 兜住**所有**异常后同步重跑，
/// 「加密已开但读不出口令」的业务异常也在其列——于是每次冷启动 / resumed /
/// 跨天都先把全部附件读一遍、base64、trim，再在 isolate 里抛错，回主线程
/// 重跑一遍才最终失败。现在只有「isolate 消息不可传递 / 无法启动」才回退；
/// 业务异常（如 [BackupEncryptException]）直接上抛，不重跑任何重活。
Future<SnapshotBodyResult> buildSnapshotBodyOffMainThread(
  Map<String, dynamic> basePayload,
  List<AttachmentBlobSource> sources,
  int preSkipped,
  bool encryptOn,
  String? pass,
  int budget,
) async {
  try {
    return await Isolate.run(() => buildSnapshotBodySync(
        basePayload, sources, preSkipped, encryptOn, pass, budget));
  } catch (e) {
    if (!_isIsolateTransferError(e)) rethrow;
    buildSnapshotMainIsolateFallbacks++;
    AppLog.d('[TaskProvider] 后台组装不可用（isolate 传递失败），回退主 isolate：$e');
    return buildSnapshotBodySync(
        basePayload, sources, preSkipped, encryptOn, pass, budget);
  }
}

/// 仅这些异常代表「isolate 通道不可用」，只有它们允许回退同步执行。
bool _isIsolateTransferError(Object e) =>
    e is ArgumentError || e is RemoteError || e is IsolateSpawnException;

/// P3-4（v3.1.5 审计）：手动备份路径的「明文 → 密文」也移出主 isolate。
///
/// 手动导出的大包（数十 MB 明文）在 PBKDF2（35 万轮）+ AES-GCM 下是纯 CPU
/// 长任务，旧实现直接在 UI isolate 执行，进度层动画会整段停住。这里与
/// [buildSnapshotBodyOffMainThread] 同一条降级口径：业务异常上抛，只有
/// isolate 通道不可用时才回主线程补跑。
Future<String> encryptPlainOffMainThread(String plain, String pass) async {
  try {
    return await Isolate.run(
        () => buildBackupPayload(plain, encryptOn: true, pass: pass));
  } catch (e) {
    if (!_isIsolateTransferError(e)) rethrow;
    buildSnapshotMainIsolateFallbacks++;
    AppLog.d('[TaskProvider] 后台加密不可用（isolate 传递失败），回退主 isolate：$e');
    return buildBackupPayload(plain, encryptOn: true, pass: pass);
  }
}

/// P3-2（v3.1.8 审计）：加密快照读回校验的解密 + JSON 解析移出主 isolate。
/// PBKDF2-HMAC-SHA256 35 万轮 + base64 解码 + AES-GCM 在数 MB 快照上是纯 CPU
/// 长任务，放在设置页 `onSwitchChanged` 的 await 链上会让界面冻结数秒。
///
/// 与 [encryptPlainOffMainThread] 不同，这里把「口令错 / 文件损坏」等业务失败
/// 在 isolate 内翻译成结构化结果返回（而非抛错），避免 Isolate.run 把它们包成
/// RemoteError 后被误判为「通道不可用」而在主 isolate 重跑一次 PBKDF2。
/// 只有 isolate 真的启动/传递失败时才回退到主线程补跑。
Future<Map<String, dynamic>?> decodeEncryptedSnapshotOffMainThread(
    String raw, String pass) async {
  try {
    final r = await Isolate.run(() => _decodeEncryptedSnapshotSync(raw, pass));
    return r.decoded;
  } catch (e) {
    if (!_isIsolateTransferError(e)) return null;
    buildSnapshotMainIsolateFallbacks++;
    AppLog.d('[TaskProvider] 后台校验解密不可用（isolate 传递失败），回退主 isolate：$e');
    return _decodeEncryptedSnapshotSync(raw, pass).decoded;
  }
}

/// [decodeEncryptedSnapshotOffMainThread] 在 isolate 内执行的纯函数。
/// 返回 `(ok, decoded)`：业务失败（口令错 / 文件损坏 / 结构非法）统一吞掉，
/// 只由 `decoded == null` 表达，不跨越 isolate 边界抛异常。
({bool ok, Map<String, dynamic>? decoded}) _decodeEncryptedSnapshotSync(
    String raw, String pass) {
  try {
    final decoded = jsonDecode(decryptEnvelope(raw, pass));
    return (
      ok: true,
      decoded: decoded is Map<String, dynamic> ? decoded : null,
    );
  } catch (_) {
    return (ok: false, decoded: null);
  }
}

/// P3-3（v3.1.3 审计）：快照序列化的**单一真源**（同步、无实例状态）。
///
/// 顶层函数而非实例方法：`Isolate.run` 的闭包若捕获 `TaskProvider`（内含
/// ChangeNotifier / Stream / Timer 等不可跨 isolate 的对象）会直接抛
/// `Illegal argument in isolate message`。这里只接收纯 JSON 结构的 payload
/// 与两个标量，隔离边界干净。
String encodeSnapshotSync(
    Map<String, dynamic> payload, bool encryptOn, String? pass) {
  final plain = const JsonEncoder.withIndent('  ').convert(payload);
  return buildBackupPayload(plain, encryptOn: encryptOn, pass: pass);
}

/// P3-3（v3.1.3 审计）：把 indent JSON + 加密移出 UI isolate。
///
/// 大库（数万条任务 / 内联附件）时 `JsonEncoder.withIndent` 与 PBKDF2 都是
/// 纯 CPU 同步活，放在主 isolate 会让「不可取消的恢复进度层」出得来却冻住。
/// isolate 传递失败（如某段携带了不可传递对象）时回退到同步编码：宁可这一
/// 次动画卡，也绝不丢掉回滚点 / 当日快照。
Future<String> encodeSnapshotOffMainThread(
    Map<String, dynamic> payload, bool encryptOn, String? pass) async {
  try {
    return await Isolate.run(
        () => encodeSnapshotSync(payload, encryptOn, pass));
  } catch (e) {
    AppLog.d('[TaskProvider] 后台编码快照失败，回退主 isolate：$e');
    return encodeSnapshotSync(payload, encryptOn, pass);
  }
}
