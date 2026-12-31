import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:todolist/services/calendar_date.dart';
import 'package:todolist/services/local_database.dart';
import 'package:todolist/state/onboarding_provider.dart';

/// 开启 [LocalDatabase] 的纯内存后端（仅测试用）。本项目仅声明 Android/iOS/macOS
/// 平台（无 windows/linux 目录），宿主 `flutter test` 没有可用的 sqflite 平台实现，
/// 直接 openDatabase 会报 "databaseFactory not initialized"，进而让 TaskProvider /
/// FocusProvider 的 `_persist()` 崩溃、拖垮既有 48 个用例。
///
/// 用纯 Dart 的内存 Map 模拟存储，既不依赖原生 sqlite3，也能验证整表读写与「旧版
/// SP → SQLite」迁移逻辑；生产代码永不开启该开关，依旧使用真 SQLite。
///
/// 注意：本函数须由测试文件**显式调用**（如 _installMocks / main 开头），不能靠
/// 顶层副作用——否则会被 Dart 树摇（tree-shake）掉而失效。
void useMemoryDatabase() {
  LocalDatabase.testUseMemory = true;
}

/// 测试用：构造「已看过引导」的 [OnboardingProvider]，使 [MyApp] 直进主页而非引导页。
/// 会注入内存版 SharedPreferences 并把 onboarding_seen 标为 true。
Future<OnboardingProvider> prepareSeenOnboarding() async {
  SharedPreferencesStorePlatform.instance = InMemorySharedPreferencesStore.empty();
  final p = OnboardingProvider();
  await p.complete();
  return p;
}

/// P2-1（v3.3.7 补充复审 2026-12-31）：DatePicker 初始显示月与 [target] 相差的月数
/// （正数 = 需向后翻几个月，负数 = 需向前翻几个月，0 = 同月）。
///
/// 详情页「暂停直到…」的 `initialDate` 是 `addCalendarDays(DateTime.now(), 1)`：
/// 月末最后一天时「明天」在下个月，Material `DatePickerDialog` 初始打开的是
/// **明天所在月**而不是今天所在月——任何直接用 `find.text('${today.day}')` 点选
/// 「今天」的用例在月末都会选中下个月同日（或下月无该日号时抛 `No element`）。
/// 所有需要导航到指定日期的用例统一走下方的 [pickDateInOpenDialog]。
int datePickerMonthsToNavigate(DateTime target, {DateTime? initialDate}) {
  final init = initialDate ?? addCalendarDays(DateTime.now(), 1);
  final firstOfDisplayed = DateTime(init.year, init.month, 1);
  return (target.year - firstOfDisplayed.year) * 12 +
      (target.month - firstOfDisplayed.month);
}

/// 在已打开的 [DatePickerDialog] 中按月份箭头导航到 [target] 所在年月（支持向前/向后
/// 翻页）再点选该日，最后点「确定」。初始显示月默认取详情页同口径 `now + 1 天` 所在月。
Future<void> pickDateInOpenDialog(
  WidgetTester tester,
  DateTime target, {
  DateTime? initialDate,
}) async {
  expect(find.byType(DatePickerDialog), findsOneWidget,
      reason: '调用 pickDateInOpenDialog 前必须先打开 DatePickerDialog');
  final monthsAhead = datePickerMonthsToNavigate(target, initialDate: initialDate);
  if (monthsAhead != 0) {
    final icon = monthsAhead > 0 ? Icons.chevron_right : Icons.chevron_left;
    final btn = find.descendant(
      of: find.byType(DatePickerDialog),
      matching: find.byIcon(icon),
    );
    expect(btn, findsOneWidget);
    for (var i = 0; i < monthsAhead.abs(); i++) {
      await tester.tap(btn);
      await tester.pumpAndSettle();
    }
  }
  final dayCell = find.descendant(
    of: find.byType(DatePickerDialog),
    matching: find.text('${target.day}'),
  );
  expect(dayCell, findsWidgets);
  await tester.tap(dayCell.first);
  await tester.pump();
  await tester.tap(
    find
        .descendant(
          of: find.byType(DatePickerDialog),
          matching: find.byType(TextButton),
        )
        .last,
  );
  await tester.pumpAndSettle();
}

