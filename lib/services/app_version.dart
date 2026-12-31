import 'package:flutter/services.dart' show rootBundle;
import 'package:package_info_plus/package_info_plus.dart';

/// U-1（v3.3.7 审计）：应用版本号单一真源（不含 `+buildNumber`）。
///
/// 旧实现各生产者（`backupData()` / 自动快照 / 手动导出）都不写 `appVersion`，
/// 导致 `backup_summary.dart` 的「应用版本：X」永不显示；若在各处手写版本常量，
/// 又会重蹈 settings 页早期「常量停在旧版本」的漂移覆辙。
/// 这里与设置页 `_loadVersion` 同口径：优先 `PackageInfo`（真机 versionName），
/// 平台通道不可用（如 widget test）时读 asset 中的 `pubspec.yaml`（随 `_make_vXXX.py`
/// 字节级改号自动更新），最后退回编译期 `--dart-define=YOUTIAO_VERSION`。
/// 纯本地读取，不发起任何网络请求。
class AppVersion {
  AppVersion._();

  static String? _cached;
  static Future<String>? _inFlight;

  /// 已解析到的版本号（未解析成功前为 null）。
  static String? get cached => _cached;

  /// 同步读取当前已知版本（未解析时退回 `--dart-define`，可能为空串）。
  static String get current =>
      _cached ?? const String.fromEnvironment('YOUTIAO_VERSION');

  /// 异步解析并缓存版本号（幂等，并发调用共享同一 Future）。
  static Future<String> resolve() {
    final c = _cached;
    if (c != null && c.isNotEmpty) return Future<String>.value(c);
    return _inFlight ??= _resolve();
  }

  static Future<String> _resolve() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (info.version.isNotEmpty) {
        return _cached = info.version;
      }
    } catch (_) {
      // 平台通道不可用（测试环境）→ 走 asset 兜底。
    }
    try {
      final raw = await rootBundle.loadString('pubspec.yaml');
      final match =
          RegExp(r'^version:\s*([^\s+#]+)', multiLine: true).firstMatch(raw);
      if (match != null) {
        return _cached = match.group(1)!.split('+').first;
      }
    } catch (_) {
      // asset 缺失 → 最后一层兜底。
    }
    final fallback = current;
    return _cached = fallback.isEmpty ? '未知' : fallback;
  }
}
