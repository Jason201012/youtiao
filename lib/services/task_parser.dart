/// 自然语言录入解析器。
///
/// 把一行中文文本（如「明天下午3点 交周报 !高 #工作」）解析为结构化的任务字段。
/// 纯 Dart 实现，**不依赖 Flutter**，因此可以在单元测试里直接跑、也便于注入时间基准。
///
/// 设计原则：
/// 1. **减法式解析**——先把能识别的片段从原串中「挖掉」，剩下的文字即任务标题。
/// 2. **边界优先**——`#标签`、`!优先级` 这类有明确前缀的先匹配，避免被日期正则抢走字符。
/// 3. **宁可漏判不可误判**——单个 `!`、裸写的「工作」都不解析，防止误伤正常文案。
library;

import 'package:todolist/models/task.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:lunar/lunar.dart';

/// 被识别出来的片段类型（供 UI 渲染 chip / 高亮）。
///
/// [duration] / [location] 为 P1-5 新增：注意 `quick_entry_sheet.dart` 里
/// 对 [TokenKind] 的 switch **没有 default**，新增枚举值必须同步补 case。
enum TokenKind { date, time, priority, category, tag, repeat, reminder, duration, location }

/// 一个被识别的片段：记录它在原串中的位置与语义。
class ParseSegment {
  /// 片段语义类型
  final TokenKind kind;

  /// 在原始输入中的起始下标（含）
  final int start;

  /// 在原始输入中的结束下标（不含）
  final int end;

  /// 原文
  final String raw;

  /// 供 UI 展示的规范化文案（如「明天 15:00」「高优先级」）
  final String label;

  const ParseSegment({
    required this.kind,
    required this.start,
    required this.end,
    required this.raw,
    required this.label,
  });
}

/// 解析结果：既可直接读字段，也可用 [toTask] 转成可入库的 [Task]。
class ParsedTask {
  /// 剔除所有识别片段后剩余的纯标题
  final String title;

  /// 截止时间（日期 + 时间合并后的结果），未识别则为 null
  final DateTime? dueDate;

  /// 优先级，未识别则为 null（入库时回落到 [Priority.medium]）
  final Priority? priority;

  /// 分类，未识别则为 null（入库时回落到 [Category.work]）
  final Category? category;

  /// 自定义标签
  final List<String> tags;

  /// 重复规则
  final RepeatType repeat;

  /// 每周重复的星期集合（1=周一 … 7=周日）
  final List<int> repeatWeekdays;

  /// 每隔 N 天
  final int repeatInterval;

  /// 重复提醒时刻（自 00:00 起的分钟数）
  final int? repeatMinute;

  /// 每月重复的「日」(1-31)；仅 [repeat]==monthly 且 [monthlyWeekday]==null 时有意义。
  final int monthlyDay;

  /// 每月第几个周几（1..7）与「第几」(1..5，5=最后)；仅 [repeat]==monthly 且不为 null 时有意义。
  final int? monthlyWeekday;
  final int? monthlyWeekIndex;

  /// 每月倒数第 N 天（P1-9）：0 = 未启用，1 = 最后一天，2/3 = 倒数第 2/3 天。
  final int monthlyFromEnd;

  /// 提醒提前量（分钟）：一次性截止提醒在到期前该分钟数触发。null=未识别。
  final int? reminderOffsetMin;

  /// 区间起点（如「周五~周日」中的周五）。仅识别到区间时有意义（P1-5）。
  ///
  /// 复用 [Task.startDate] 承载，不新增模型字段。
  final DateTime? startDate;

  /// 地点（`@公司`）。P1-5 新增，当前落到备注，不新增模型字段。
  final String? location;

  /// 预估时长（分钟，如「45分钟」）。P1-5 新增，当前落到备注，不新增模型字段。
  final int? estimateMinutes;

  /// 全部识别片段，按在原串中的位置升序
  final List<ParseSegment> segments;

  /// 解析时的时间基准（用于「每隔 N 天」的锚点日）。为空则按调用 [toTask] 的当下算。
  final DateTime? anchorBase;

  const ParsedTask({
    required this.title,
    this.dueDate,
    this.priority,
    this.category,
    this.tags = const [],
    this.repeat = RepeatType.none,
    this.repeatWeekdays = const [],
    this.repeatInterval = 1, // F-10：与 Task 默认一致（每 1 天）
    this.repeatMinute,
    this.monthlyDay = 1,
    this.monthlyWeekday,
    this.monthlyWeekIndex,
    this.monthlyFromEnd = 0,
    this.reminderOffsetMin,
    this.startDate,
    this.location,
    this.estimateMinutes,
    this.segments = const [],
    this.anchorBase,
  });

  /// 是否识别出了任何结构化信息（没有的话 UI 就不必展示「已识别」区）
  bool get hasStructuredInfo => segments.isNotEmpty;

  /// 标题是否可用（空标题不允许创建任务）
  bool get isValid => title.isNotEmpty;

  /// 由「地点」合成的备注正文（P1-5）。
  ///
  /// T1-1（v2.9.2 功能增强）：**不再**把预估时长拼进备注。预估此前没有模型字段可落，
  /// 只能塞进备注文本充当「临时载体」；现在 [Task.estimateMinutes] 已是一等字段，
  /// 继续拼备注会让同一信息在详情页出现两次（备注里的「预计45分钟」+ 结构化行）。
  /// 地点仍留在备注：它同样没有独立字段，且属自由文本语义。
  String get composedNote {
    final parts = <String>[];
    if (location != null && location!.isNotEmpty) parts.add('@$location');
    return parts.join(' · ');
  }

  /// 转成可入库的任务。[id] 留空由 TaskProvider 生成。
  Task toTask() {
    final anchor = anchorBase ?? DateTime.now();
    return Task(
      id: '',
      title: title,
      priority: priority ?? Priority.medium,
      category: category ?? Category.work,
      dueDate: dueDate,
      startDate: startDate,
      note: composedNote,
      repeat: repeat,
      repeatWeekdays: repeat == RepeatType.weekly
          ? (repeatWeekdays.isNotEmpty ? repeatWeekdays : [DateTime.monday])
          : const [],
      repeatInterval: repeatInterval,
      repeatMinute: repeatMinute,
      monthlyDay: monthlyDay,
      monthlyWeekday: monthlyWeekday,
      monthlyWeekIndex: monthlyWeekIndex,
      monthlyFromEnd: monthlyFromEnd,
      reminderOffsetMin: reminderOffsetMin ?? 0,
      // T1-1：预估时长落库为结构化字段（此前被拼进备注后即丢失，见 composedNote 注释）。
      estimateMinutes: (estimateMinutes != null && estimateMinutes! > 0)
          ? estimateMinutes
          : null,
      repeatAnchor:
          repeat == RepeatType.interval ? DateTime(anchor.year, anchor.month, anchor.day) : null,
      tags: tags,
    );
  }
}

/// 中文/阿拉伯数字 → 星期序号（1=周一 … 7=周日）
const Map<String, int> _weekdayMap = {
  '一': 1, '二': 2, '三': 3, '四': 4, '五': 5, '六': 6, '日': 7, '天': 7, '七': 7,
  '1': 1, '2': 2, '3': 3, '4': 4, '5': 5, '6': 6, '7': 7,
};

/// 小写中文数字 → 数值（供「倒数第N天」的中文写法使用，P1-9）
const Map<String, int> _cnSmallNum = {'一': 1, '二': 2, '三': 3};

/// 无显式时间时，截止时刻默认落在早上 9 点（仅对一次性任务 / 已给日期的场景生效）。
const int _defaultHour = 9;

/// 单个日期词的正则片段。
///
/// 提取为常量是为了让「区间」匹配能复用同一套日期词（P1-5）：
/// 内部捕获组序号 1..6 被 [_resolveDate] 依赖，用 `(?:...)` 包裹做整体匹配时
/// 序号保持不变，因此原函数无需改动。
const String _dateWord = r'大后天|后天|明天|明日|今天|今日'
    r'|下下(?:周|星期|礼拜)[一二三四五六日天]'
    r'|下(?:周|星期|礼拜)[一二三四五六日天]'
    r'|(?:本|这)(?:周|星期|礼拜)[一二三四五六日天]'
    r'|(?:周|星期|礼拜)[一二三四五六日天]'
    r'|(\d{1,2})月(\d{1,2})[日号]'
    r'|(\d{1,2})[/](\d{1,2})'
    r'|(\d+)天后'
    r'|(\d+)周后';

class TaskParser {
  /// 解析入口。[now] 用于注入「当前时间」，便于单元测试；生产环境留空即可。
  static ParsedTask parse(String input, {DateTime? now}) {
    final base = now ?? DateTime.now();
    final src = input;
    if (src.trim().isEmpty) {
      return const ParsedTask(title: '');
    }

    // 字符占用表：被识别走的字符会被标记，最后拼标题时跳过
    final used = List<bool>.filled(src.length, false);
    final segments = <ParseSegment>[];

    Priority? priority;
    Category? category;
    final tags = <String>[];
    RepeatType repeat = RepeatType.none;
    var repeatWeekdays = <int>[];
    var repeatInterval = 2;
    var monthlyDay = 1;
    int? monthlyWeekday;
    int? monthlyWeekIndex;
    var monthlyFromEnd = 0;
    int? reminderOffsetMin;
    DateTime? datePart;
    DateTime? startDatePart;
    String? location;
    int? estimateMinutes;
    int? hour;
    int? minute;

    /// 检查区间是否完全空闲
    bool free(int s, int e) {
      for (var i = s; i < e; i++) {
        if (used[i]) return false;
      }
      return true;
    }

    /// 占用区间并记录片段
    void mark(int s, int e, TokenKind kind, String label) {
      for (var i = s; i < e; i++) {
        used[i] = true;
      }
      segments.add(ParseSegment(
        kind: kind,
        start: s,
        end: e,
        raw: src.substring(s, e),
        label: label,
      ));
    }

    // ── 1. 标签 / 分类：`#xxx` 前缀边界最明确，优先吃掉 ──────────────
    for (final m in RegExp(r'[#＃]([^\s#＃!！]+)').allMatches(src)) {
      if (!free(m.start, m.end)) continue;
      final word = m.group(1)!;
      final cat = _matchCategory(word);
      if (cat != null && category == null) {
        category = cat;
        mark(m.start, m.end, TokenKind.category, '分类·$word');
      } else {
        if (!tags.contains(word)) tags.add(word);
        mark(m.start, m.end, TokenKind.tag, '#$word');
      }
    }

    // ── 1.5 地点：`@公司`（P1-5）—— 落到备注，不新增模型字段 ────────
    // 与 `#标签` 同属显式前缀，紧随标签之后处理。
    for (final m in RegExp(r'[@＠]([^\s@＠#＃!！]+)').allMatches(src)) {
      if (location != null) break;
      if (!free(m.start, m.end)) continue;
      final word = m.group(1)!;
      if (word.isEmpty) continue;
      location = word;
      mark(m.start, m.end, TokenKind.location, '地点·$word');
    }

    // ── 2. 优先级：只认「!+明确词」或多个感叹号，单个裸 `!` 不解析 ────
    final priRe = RegExp(r'[!！](高|急|紧急|重要|中|普通|低|缓)|[!！]{2,3}');
    for (final m in priRe.allMatches(src)) {
      if (priority != null) break;
      if (!free(m.start, m.end)) continue;
      final word = m.group(1);
      if (word != null) {
        priority = _priorityOfWord(word);
      } else {
        // `!!!` → 高，`!!` → 中
        priority = (m.end - m.start) >= 3 ? Priority.high : Priority.medium;
      }
      mark(m.start, m.end, TokenKind.priority, '${_priorityLabel(priority)}优先级');
    }

    // ── 3. 重复规则：必须排在日期前面（「每周一」不能被「周一」截胡）──
    final repeatRe = RegExp(
      r'每天|每日|每工作日|工作日每天|每隔(\d+)天|每周([一二三四五六日天1-7、，,和\s]*)',
    );
    for (final m in repeatRe.allMatches(src)) {
      if (repeat != RepeatType.none) break;
      if (!free(m.start, m.end)) continue;
      final raw = m.group(0)!;
      if (raw == '每天' || raw == '每日') {
        repeat = RepeatType.daily;
        mark(m.start, m.end, TokenKind.repeat, '每天');
      } else if (raw.contains('工作日')) {
        repeat = RepeatType.weekday;
        mark(m.start, m.end, TokenKind.repeat, '仅工作日');
      } else if (m.group(1) != null) {
        repeat = RepeatType.interval;
        repeatInterval = int.tryParse(m.group(1)!) ?? 2;
        if (repeatInterval < 1) repeatInterval = 1;
        // P2-5：上界兜底——异常大的间隔（如 999999 天）会把重复预警期推到极远、行为怪异。
        // 设合理上界（≤365，即最多「每 365 天」），配合下界 1 形成 [1,365] 安全区间。
        if (repeatInterval > 365) repeatInterval = 365;
        mark(m.start, m.end, TokenKind.repeat, '每隔$repeatInterval天');
      } else {
        // 「每周一三五」/「每周」
        final days = _parseWeekdayList(m.group(2) ?? '');
        repeat = RepeatType.weekly;
        repeatWeekdays = days.isNotEmpty ? days : [base.weekday];
        // 「每周」后面没跟星期时，正则会多吃掉尾随空格，这里收敛到实际内容
        final end = days.isEmpty ? m.start + 2 : m.end;
        mark(m.start, end, TokenKind.repeat, '每周${_weekdaysLabel(repeatWeekdays)}');
      }
    }

    // ── 3.5 每月重复（必须在日期前解析，避免与「N月N日」冲突）──
    if (repeat == RepeatType.none) {
      // 3.5.0 每月最后一天 / 月底 / 倒数第 N 天（P1-9）——语义最明确，最先判定。
      // 与「每月最后一个周日」不冲突：后者后面必跟周几，本分支要求「一天 / 月底 / 倒数第N天」。
      final mEnd = RegExp(r'每月(?:最后一天|月底|倒数第([1-3一二三])[天日])');
      final me = mEnd.firstMatch(src);
      if (me != null && free(me.start, me.end)) {
        final raw = me.group(1);
        final n = raw == null
            ? 1
            : (int.tryParse(raw) ?? _cnSmallNum[raw] ?? 1).clamp(1, 3);
        repeat = RepeatType.monthly;
        monthlyFromEnd = n;
        mark(me.start, me.end, TokenKind.repeat,
            n == 1 ? '每月最后一天' : '每月倒数第$n天');
      } else {
        // 每月最后一个周日 / 每月第2个周一
        final mNth = RegExp(r'每月(最后一个|最后|第([1-5])个)(?:周|星期|礼拜)([一二三四五六日天])');
        final mn = mNth.firstMatch(src);
        if (mn != null && free(mn.start, mn.end)) {
          final wd = _weekdayMap[mn.group(3)!]!;
          final idxRaw = mn.group(2);
          final idx = idxRaw != null ? int.parse(idxRaw) : 5; // 「最后」→ 5
          repeat = RepeatType.monthly;
          monthlyWeekday = wd;
          monthlyWeekIndex = idx;
          const names = ['一', '二', '三', '四', '五', '六', '日'];
          final w = names[(wd - 1).clamp(0, 6)];
          final idxLabel = idx == 5 ? '最后' : '第$idx个';
          mark(mn.start, mn.end, TokenKind.repeat, '每月$idxLabel周$w');
        } else {
          // 每月15号 / 每月15 / 每月（裸写默认 1 号）
          final mDay = RegExp(r'每月(\d{1,2})[日号]?');
          final md = mDay.firstMatch(src);
          if (md != null && free(md.start, md.end)) {
            final d = int.parse(md.group(1)!).clamp(1, 31);
            repeat = RepeatType.monthly;
            monthlyDay = d;
            mark(md.start, md.end, TokenKind.repeat, '每月${d}号');
          } else {
            final mBare = RegExp(r'每月');
            final mb = mBare.firstMatch(src);
            if (mb != null && free(mb.start, mb.end)) {
              repeat = RepeatType.monthly;
              monthlyDay = 1;
              mark(mb.start, mb.end, TokenKind.repeat, '每月1号');
            }
          }
        }
      }
    }

    // ── 3.9 日期区间：`周五~周日` / `明天到后天` / `3月1日-3月5日`（P1-5）──
    // 必须排在单日期之前，否则「周五」会先被日期规则吃掉。
    // 兜底：任一端解析不出就整体放弃，自动回退到普通日期解析。
    // 命中后 datePart 即被占用，步骤 4 的单日期规则会自动跳过（`datePart != null` 即 break）。
    // 必须用命名组：_dateWord 内部自带 6 个捕获组，会挤占后续编号，
    // 按位置取 group(2) 取到的是内层「月」而非第二个日期词。
    final rangeRe =
        RegExp('(?<from>$_dateWord)\\s*[~～\\-—至到]\\s*(?<to>$_dateWord)');
    final rm = rangeRe.firstMatch(src);
    if (rm != null && free(rm.start, rm.end)) {
      final fromRaw = rm.namedGroup('from')!;
      final toRaw = rm.namedGroup('to')!;
      final a = _resolveDateWord(fromRaw, base);
      final b = _resolveDateWord(toRaw, base);
      if (a != null && b != null) {
        DateTime? s;
        DateTime? e;
        // P3-3（v3.3.7 补充复审 2026-12-31）：旧实现对任何 `a > b` 都直接交换两端，
        // 导致「周日~周五」（跨周区间）被静默压成「本周五→本周日」与正序同结果。
        // 新口径：
        // - 两端均为星期类词且 `a.isAfter(b)`：用户写的是跨周区间，终点顺延 7 天
        //   （`周日~周五` → 本周日 → 下周五）；若混合前缀使顺延 7 天后仍倒置
        //   （如 `下周日~周一`），则放弃区间解析，绝不产出 start > due。
        // - 具体日期等非双星期组合倒序（如 `3月5日-3月1日`）：不静默交换，放弃区间
        //   解析并回落到下方第 4 步单日期路径。
        if (a.isBefore(b) || a.isAtSameMomentAs(b)) {
          s = a;
          e = b;
        } else if (_isWeekdayWord(fromRaw) && _isWeekdayWord(toRaw)) {
          final shifted = addCalendarDays(b, 7);
          if (!shifted.isBefore(a)) {
            s = a;
            e = shifted;
          }
        }
        if (s != null && e != null) {
          startDatePart = s;
          datePart = e;
          mark(rm.start, rm.end, TokenKind.date,
              '${_dateLabel(s, base)} → ${_dateLabel(e, base)}');
        } else {
          // P3-2（v3.3.8 审计）：旧实现放弃区间解析后不标记整段，步骤 4 的单日期
          // 规则只吃掉首词就 break，连接符与第二日期残留在标题（「3月5日-3月1日 出差」
          // → 标题「-3月1日 出差」）。现整段标记为已识别、按首日回落单日并给出
          // 「区间倒序未生效」提示（segment label 在快速录入里可见）。
          startDatePart = null;
          datePart = a;
          mark(rm.start, rm.end, TokenKind.date,
              '${_dateLabel(a, base)}（区间倒序未生效）');
        }
      }
    }

    // ── 4. 日期 ────────────────────────────────────────────────
    for (final m in RegExp(_dateWord).allMatches(src)) {
      if (datePart != null) break;
      if (!free(m.start, m.end)) continue;
      final d = _resolveDate(m, base);
      if (d == null) continue;
      datePart = d;
      mark(m.start, m.end, TokenKind.date, _dateLabel(d, base));
    }

    // ── 4.5 农历日期（离线转换，不联网）──
    if (datePart == null) {
      final lunarRe = RegExp(
        r'农历([正一二三四五六七八九十冬腊\d]{1,2})月([初一二三四五六七八九十\d]{1,3})(?:[日号])?',
      );
      final lm = lunarRe.firstMatch(src);
      if (lm != null && free(lm.start, lm.end)) {
        final lunarMonth = _cnToInt(lm.group(1)!);
        final dayRaw = lm.group(2)!;
        final lunarDay = _cnToInt(dayRaw.startsWith('初') ? dayRaw.substring(1) : dayRaw);
        DateTime? resolved;
        if (lunarMonth >= 1 && lunarMonth <= 12 && lunarDay >= 1 && lunarDay <= 30) {
          // 今年优先；若转出的阳历日期已过，则用明年（覆盖跨年农历，如腊月生日在年初）。
          for (final year in [base.year, base.year + 1]) {
            try {
              final solar = Lunar.fromYmd(year, lunarMonth, lunarDay).getSolar();
              final d = DateTime.parse(solar.toFullString().substring(0, 10));
              if (resolved == null || d.isAfter(base)) {
                resolved = d;
                if (d.isAfter(base)) break;
              }
            } catch (_) {
              // 非法农历日期（如小月 30 号、闰月不存在）忽略
            }
          }
        }
        if (resolved != null) {
          datePart = resolved;
          mark(lm.start, lm.end, TokenKind.date, _dateLabel(resolved, base));
        }
      }
    }

    // ── 5. 时间 ────────────────────────────────────────────────
    // P3-3（v3.3.8 审计）：① 增补口语高频「今晚 / 今夜 / 明晚」——旧实现既不在
    // 时段词也不在日期词里，「今晚12点」被解析成今天中午 12:00（偏 12 小时）、
    // 「明晚12点」同样落在今天；② 时段词与数字之间允许空白（`\s*`）——旧实现
    // 「晚上 12 点」退化为单时段词「晚上」= 20:00 且标题残留「12 点」。
    const meridiem =
        r'(?:上午|早上|早晨|凌晨|中午|下午|晚上|傍晚|夜里|今晚|今夜|明晚)';
    final timeRe = RegExp(
      '$meridiem?\\s*'
      r'(\d{1,2})[:：](\d{2})'
      '|$meridiem?\\s*'
      r'(\d{1,2})\s*[点时](半|\d{1,2}\s*分?)?'
      '|($meridiem)',
    );
    var timeDayOffset = 0;
    for (final m in timeRe.allMatches(src)) {
      if (hour != null) break;
      if (!free(m.start, m.end)) continue;
      final t = _resolveTime(m);
      if (t == null) continue;
      hour = t.$1;
      minute = t.$2;
      timeDayOffset = t.$3;
      mark(m.start, m.end, TokenKind.time,
          '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}');
    }

    // ── 5.5 提醒提前量：提前 N 分钟/小时/天，或「到期前 N ...」──
    // P2-3：健壮性收口——
    // 1) `int.parse` → `int.tryParse`：20 位以上超出 int64 的数字串原先会抛
    //    FormatException 且整条解析链无 try/catch，直接崩掉快速录入；
    // 2) 按单位收口上限（天 ≤365 / 小时 ≤8760 / 分钟 ≤525600，均为 1 年）：
    //    超大提前量使 due.subtract(...) 下溢到远古时间，提醒被调度层静默丢弃；
    //    收口后 label 也不再出现「提前 1234567 天」这类荒谬文案。
    final offRe = RegExp(r'(提前|到期前)(\d+)(分钟|分|小时|时|天)');
    final om = offRe.firstMatch(src);
    if (om != null && free(om.start, om.end)) {
      final unit = om.group(3)!;
      final n = int.tryParse(om.group(2)!);
      if (n != null) {
        final mins = switch (unit) {
          '天' => (n > 365 ? 365 : n) * 1440,
          '小时' || '时' => (n > 8760 ? 8760 : n) * 60,
          _ => n > 525600 ? 525600 : n,
        };
        reminderOffsetMin = mins;
        final label = mins >= 1440
            ? '提前${mins ~/ 1440}天'
            : mins >= 60
                ? '提前${mins ~/ 60}小时'
                : '提前${mins}分钟';
        mark(om.start, om.end, TokenKind.reminder, label);
      }
      // n == null（超出 int64）：放弃该 token，数字残段留作标题，不崩不误配。
    }

    // ── 5.6 预估时长：`45分钟` / `2小时30分` / `90min`（P1-5）────────
    // 排在时间规则之后：`3点30分` 已被时间吃掉，这里不会重复占用。
    // 刻意不认裸「N分」（与「3点30分」高度混淆），遵循宁漏勿错。
    final durRe = RegExp(
      r'(\d{1,4})\s*(?:小时|时)(?:\s*(\d{1,2})\s*分)?|(\d{1,4})\s*分钟|(\d{1,4})\s*min',
    );
    for (final m in durRe.allMatches(src)) {
      if (estimateMinutes != null) break;
      if (!free(m.start, m.end)) continue;
      final h = m.group(1);
      int mins;
      if (h != null) {
        mins = int.parse(h) * 60 + (int.tryParse(m.group(2) ?? '') ?? 0);
      } else {
        mins = int.tryParse(m.group(3) ?? m.group(4) ?? '') ?? 0;
      }
      // 兜底：超出 0 < n <= 30 天 视为误判，不占用字符
      if (mins <= 0 || mins > 30 * 24 * 60) continue;
      estimateMinutes = mins;
      mark(m.start, m.end, TokenKind.duration, '预计${formatDuration(mins)}');
    }

    // ── 6. 合并日期与时间 ──────────────────────────────────────
    DateTime? due;
    if (datePart != null || hour != null) {
      final day0 = datePart ?? DateTime(base.year, base.month, base.day);
      // P3-1（v3.3.7 补充复审 2026-12-31）：「晚上12点」语义是当夜 24:00（次日 00:00），
      // 在基准日期上加 1 天落在 00:00；无显式日期时即落在明天 00:00，且恒晚于 base，
      // 不会触发下方「已过顺延明天」二次加天。
      final day = timeDayOffset != 0 ? addCalendarDays(day0, timeDayOffset) : day0;
      final h = hour ?? _defaultHour;
      final mi = minute ?? 0;
      var candidate = DateTime(day.year, day.month, day.day, h, mi);
      // 只给了时间没给日期，且该时刻今天已过 → 顺延到明天
      if (datePart == null && candidate.isBefore(base)) {
        // P3-2（v3.2.1 审计）：日历日加法（DST 地区「明天」不会落回今天）。
        candidate = addCalendarDays(candidate, 1);
      }
      due = candidate;
    }
    // F-4/F-5：**不再**为「有重复规则但没写日期」的输入补一个「当天 23:59」的截止时间。
    // 旧约定把 dueDate 复用为「重复窗口」，制造了一串连带缺陷：创建次日即被判定为
    // 「已过期」（提醒门槛失灵 / 每日重置失效）、改期副本被钉在 23:59、结束后掉进
    // 「逾期」分区永久残留。重复规则本身（repeat / repeatMinute / repeatUntil）
    // 已足以表达「什么时候提醒、重复到哪天」，截止时间留给用户显式输入。

    // ── 7. 剩余文字即标题 ──────────────────────────────────────
    final buf = StringBuffer();
    for (var i = 0; i < src.length; i++) {
      if (!used[i]) buf.write(src[i]);
    }
    final title = buf.toString().replaceAll(RegExp(r'\s+'), ' ').trim();

    segments.sort((a, b) => a.start.compareTo(b.start));

    return ParsedTask(
      title: title,
      dueDate: due,
      priority: priority,
      category: category,
      tags: tags,
      repeat: repeat,
      repeatWeekdays: repeatWeekdays,
      repeatInterval: repeatInterval,
      // F-04 修复：解析到重复规则却没写时刻时，此前 repeatMinute 为 null，
      // 而调度层 `if (!task.isRepeating || task.repeatMinute == null) return false`
      // 会让重复提醒**完全不排**——任务出现在「重复」分区、今天 23:59 靠一次性
      // 截止提醒响一次，之后每天循环却永久哑火（用户以为设好了每日提醒）。
      // F-7（v2.8.5 审计）：**未写时刻**时的默认值统一取共享常量
      // [kDefaultRepeatMinute]（07:00），与编辑弹层（new_task_sheet）完全一致——
      // 此前这里补的是 9 点，同样输入「每天」两条创建路径响铃时刻不同。
      // 用户**写了时刻**（如「每天 8:30」）时仍严格采用解析到的时刻（回归钉死）。
      repeatMinute: repeat != RepeatType.none
          ? (hour != null ? hour * 60 + (minute ?? 0) : kDefaultRepeatMinute)
          : null,
      monthlyDay: monthlyDay,
      monthlyWeekday: monthlyWeekday,
      monthlyWeekIndex: monthlyWeekIndex,
      monthlyFromEnd: monthlyFromEnd,
      reminderOffsetMin: reminderOffsetMin,
      startDate: startDatePart,
      location: location,
      estimateMinutes: estimateMinutes,
      segments: segments,
      anchorBase: base,
    );
  }

  /// 分钟数 → 人类可读时长（`45分钟` / `2小时` / `2小时30分`）。
  static String formatDuration(int mins) {
    if (mins < 60) return '$mins分钟';
    final h = mins ~/ 60;
    final m = mins % 60;
    return m == 0 ? '$h小时' : '$h小时$m分';
  }

  // ── 私有工具 ────────────────────────────────────────────────

  static Category? _matchCategory(String word) {
    switch (word) {
      case '工作':
        return Category.work;
      case '生活':
        return Category.life;
      case '学习':
        return Category.study;
    }
    return null;
  }

  static Priority _priorityOfWord(String w) {
    switch (w) {
      case '高':
      case '急':
      case '紧急':
      case '重要':
        return Priority.high;
      case '低':
      case '缓':
        return Priority.low;
      default:
        return Priority.medium;
    }
  }

  static String _priorityLabel(Priority? p) {
    switch (p) {
      case Priority.high:
        return '高';
      case Priority.low:
        return '低';
      default:
        return '中';
    }
  }

  /// 解析「一三五」「1,3,5」这类星期列表
  /// 把农历月/日的中文（或阿拉伯）数字串转成整数；无法解析返回 0（调用方忽略）。
  /// 支持：正/一..九/十/冬/腊（月），初X（日），十一..十九、二十..二十九、三十，以及纯阿拉伯数字。
  static int _cnToInt(String s) {
    if (RegExp(r'^\d+$').hasMatch(s)) return int.tryParse(s) ?? 0;
    const d = {
      '正': 1, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5,
      '六': 6, '七': 7, '八': 8, '九': 9, '十': 10, '冬': 11, '腊': 12,
    };
    var total = 0;
    var section = 0;
    for (final ch in s.split('')) {
      final v = d[ch];
      if (v == null) return 0; // 含非法字符 → 解析失败
      if (v >= 11) {
        total += v; // 冬/腊 直接作为完整月份值
        section = 0;
      } else if (v == 10) {
        section = section == 0 ? 10 : section * 10;
        total += section;
        section = 0;
      } else {
        section = v;
      }
    }
    return total + section;
  }

  static List<int> _parseWeekdayList(String raw) {
    final out = <int>[];
    for (final ch in raw.split('')) {
      final v = _weekdayMap[ch];
      if (v != null && !out.contains(v)) out.add(v);
    }
    out.sort();
    return out;
  }

  static String _weekdaysLabel(List<int> days) {
    const names = ['一', '二', '三', '四', '五', '六', '日'];
    return days.map((d) => names[(d - 1).clamp(0, 6)]).join('');
  }

  /// 把日期正则的一次命中转换为具体日期（date-only）
  /// 把单个日期词（如「周五」「明天」「3月5日」）解析为日期。
  ///
  /// 复用 [_resolveDate]：用仅含该词的正则造一次匹配，因其内部捕获组序号
  /// 与 [_dateWord] 完全一致，原函数无需任何改动。
  /// 注意 `(?:...)` 非捕获组是必须的——否则 `^A|B$` 的交替会击穿首尾锚点。
  static DateTime? _resolveDateWord(String raw, DateTime base) {
    final m = RegExp('^(?:$_dateWord)\$').firstMatch(raw);
    if (m == null) return null;
    return _resolveDate(m, base);
  }

  static DateTime? _resolveDate(RegExpMatch m, DateTime base) {
    final raw = m.group(0)!;
    final today = DateTime(base.year, base.month, base.day);

    if (raw == '今天' || raw == '今日') return today;
    if (raw == '明天' || raw == '明日') return addCalendarDays(today, 1);
    if (raw == '后天') return addCalendarDays(today, 2);
    if (raw == '大后天') return addCalendarDays(today, 3);

    // N月N日
    if (m.group(1) != null && m.group(2) != null) {
      return _monthDay(int.parse(m.group(1)!), int.parse(m.group(2)!), base);
    }
    // N/N
    if (m.group(3) != null && m.group(4) != null) {
      return _monthDay(int.parse(m.group(3)!), int.parse(m.group(4)!), base);
    }
    // N天后
    if (m.group(5) != null) {
      // P2-4：用 tryParse 防非法整型；上限 3650 天（10 年）——超出会把任务推到
      // 几十年后无意义的远期；异常日期直接返回 null（任务不留日期，按需重输）。
      final n = int.tryParse(m.group(5)!);
      if (n == null || n < 0 || n > 3650) return null;
      return addCalendarDays(today, n);
    }
    // N周后
    if (m.group(6) != null) {
      // 同上：tryParse + 上限（约 520 周）。
      final n = int.tryParse(m.group(6)!);
      if (n == null || n < 0 || n > 520) return null;
      return addCalendarDays(today, n * 7);
    }

    // 星期类：取最后一个字判断目标星期
    final target = _weekdayMap[raw.substring(raw.length - 1)];
    if (target == null) return null;

    // 按中国习惯以周一为一周之首，「下周X」指的是下一个自然周，
    // 而不是「往后数 7 天」——今天若是周日，两者会差整整一周。
    final thisMonday = addCalendarDays(today, -(base.weekday - 1));
    if (raw.startsWith('下下')) {
      return addCalendarDays(thisMonday, 14 + target - 1);
    }
    if (raw.startsWith('下')) {
      return addCalendarDays(thisMonday, 7 + target - 1);
    }
    if (raw.startsWith('本') || raw.startsWith('这')) {
      return addCalendarDays(thisMonday, target - 1);
    }
    // 裸写「周三」：取最近的那一个（今天就是则算今天，已过则顺延到下周）
    return addCalendarDays(today, (target - base.weekday) % 7);
  }

  /// 星期类词（周X / 星期X / 礼拜X 及 下/下下/本/这 前缀），不含「今天/明天」等相对日词。
  static bool _isWeekdayWord(String raw) => RegExp(
        r'^(?:下下|下|本|这)?(?:周|星期|礼拜)[一二三四五六日天]$',
      ).hasMatch(raw);

  /// N月N日 → 具体日期；若该日期今年已过，顺延到明年
  static DateTime? _monthDay(int month, int day, DateTime base) {
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    var y = base.year;
    var d = DateTime(y, month, day);
    // 溢出校验（如 2月30日会被 Dart 归一化到 3月，视为无效）
    if (d.month != month || d.day != day) return null;
    final today = DateTime(base.year, base.month, base.day);
    if (d.isBefore(today)) {
      y += 1;
      d = DateTime(y, month, day);
    }
    // P3-2（v3.3.7 补充复审 2026-12-31）：进位到明年后同样要重新校验月/日——旧实现
    // 只在首次构造校验，导致闰年 2/29 之后输入「2月29日」时明年（非闰年）的
    // 2029-02-29 被 Dart 归一化成 2029-03-01 静默错记；宁漏勿错返回 null（原文留标题），
    // 与非闰年不解析的行为保持一致。普通月份此处恒为真，首次分支语义不变。
    if (d.month != month || d.day != day) return null;
    return d;
  }

  /// 把时间正则的一次命中转换为 (时, 分, 相对日期天数偏移)。
  /// 偏移仅对「晚上/傍晚/夜里 12 点」非零（=1，表示当夜午夜次日 00:00）。
  static (int, int, int)? _resolveTime(RegExpMatch m) {
    final raw = m.group(0)!;
    final prefix = _meridiemOf(raw);

    // 形式一：HH:mm
    if (m.group(1) != null && m.group(2) != null) {
      var h = int.parse(m.group(1)!);
      final mi = int.parse(m.group(2)!);
      if (h > 23 || mi > 59) return null;
      final shift = _meridiemDayOffset(h, prefix);
      h = _applyMeridiem(h, prefix);
      return (h, mi, shift);
    }
    // 形式二：N点[半|N分]
    if (m.group(3) != null) {
      var h = int.parse(m.group(3)!);
      if (h > 23) return null;
      var mi = 0;
      final tail = m.group(4);
      if (tail != null) {
        if (tail.contains('半')) {
          mi = 30;
        } else {
          mi = int.tryParse(tail.replaceAll(RegExp(r'[^\d]'), '')) ?? 0;
        }
      }
      if (mi > 59) return null;
      final shift = _meridiemDayOffset(h, prefix);
      h = _applyMeridiem(h, prefix);
      return (h, mi, shift);
    }
    // 形式三：只有「下午」「晚上」这类词，落到该时段的代表时刻
    if (m.group(5) != null) {
      switch (m.group(5)) {
        case '凌晨':
          return (6, 0, 0);
        case '早上':
        case '早晨':
        case '上午':
          return (9, 0, 0);
        case '中午':
          return (12, 0, 0);
        case '下午':
          return (15, 0, 0);
        case '傍晚':
          return (18, 0, 0);
        case '晚上':
        case '夜里':
        case '今晚':
        case '今夜':
          return (20, 0, 0);
        case '明晚':
          // 明晚（无数字）= 明天 20:00
          return (20, 0, 1);
      }
    }
    return null;
  }

  static String? _meridiemOf(String raw) {
    for (final w in const [
      '上午',
      '早上',
      '早晨',
      '凌晨',
      '中午',
      '下午',
      '晚上',
      '傍晚',
      '夜里',
      '今晚',
      '今夜',
      '明晚',
    ]) {
      if (raw.startsWith(w)) return w;
    }
    return null;
  }

  /// 「晚上/傍晚/夜里/今晚 12 点」对应的跨日偏移（当夜 24:00 = 次日 00:00）；
  /// 「明晚」整体指明天傍晚，12 点 → 后天 00:00（偏移 2）、其余时刻 → 明天（偏移 1）。
  static int _meridiemDayOffset(int h, String? prefix) {
    if (prefix == '明晚') return h == 12 ? 2 : 1;
    if (h != 12 || prefix == null) return 0;
    return (prefix == '晚上' ||
            prefix == '傍晚' ||
            prefix == '夜里' ||
            prefix == '今晚' ||
            prefix == '今夜')
        ? 1
        : 0;
  }

  /// 按「上午/下午」修正 12 小时制（返回当日 0–23 时刻；跨日部分见 [_meridiemDayOffset]）。
  static int _applyMeridiem(int h, String? prefix) {
    if (prefix == null) return h;
    switch (prefix) {
      case '晚上':
      case '傍晚':
      case '夜里':
      case '今晚':
      case '今夜':
      case '明晚':
        // P3-1（v3.3.7 补充复审 2026-12-31）：旧实现 `晚上12点` 走 `h < 12 ? h+12 : h`
        // 保持 12，导致晚上 12 点变成次日中午 12:00（偏差 12 小时）；现 12→0（午夜），
        // 并配合 `_meridiemDayOffset` 落到次日 00:00。
        return h == 12 ? 0 : (h < 12 ? h + 12 : h);
      case '下午':
        return h < 12 ? h + 12 : h;
      case '中午':
        return h == 12 ? 12 : (h < 12 ? h + 12 : h);
      case '凌晨':
        return h == 12 ? 0 : h;
      default: // 上午 / 早上 / 早晨
        // P3-1：旧实现 `h == 12 ? 0 : h` 把「上午12点」错算成午夜 00:00；应为中午 12。
        return h == 12 ? 12 : h;
    }
  }

  static String _dateLabel(DateTime d, DateTime base) {
    final today = DateTime(base.year, base.month, base.day);
    final diff = calendarDaysBetween(today, d);
    if (diff == 0) return '今天';
    if (diff == 1) return '明天';
    if (diff == 2) return '后天';
    const names = ['一', '二', '三', '四', '五', '六', '日'];
    if (diff > 2 && diff < 7) return '周${names[d.weekday - 1]}';
    return '${d.month}月${d.day}日';
  }
}
