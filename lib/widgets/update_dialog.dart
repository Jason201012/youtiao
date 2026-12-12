import 'package:flutter/material.dart';
import 'package:material_symbols_icons/material_symbols_icons.dart';

import 'package:todolist/services/update_checker.dart';
import 'package:todolist/widgets/update_download_dialog.dart';

/// 发现新版本时的弹窗：展示版本与更新说明，提供「应用内更新」/「稍后」/「跳过此版本」。
class UpdateDialog {
  static Future<void> show(BuildContext context, UpdateInfo info) async {
    if (!context.mounted) return;

    final notes = (info.releaseNotes ?? '').trim();
    final displayNotes = notes.length > 600 ? '${notes.substring(0, 600)}…' : notes;
    // P3-E（v3.2.4 审计）：解析期已丢弃非法 / 缺失 apkUrl 时，不再提供
    // 必然失败的「立即更新」；主按钮直接切换为安全的浏览器下载兜底。
    final noApkUrl = info.apkUrl == null || info.apkUrl!.trim().isEmpty;

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Symbols.system_update_alt, size: 22),
            SizedBox(width: 8),
            Expanded(
              child: Text('发现新版本 v${info.version}',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 360),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (displayNotes.isNotEmpty) ...[
                  Text(displayNotes, style: const TextStyle(fontSize: 14)),
                  const SizedBox(height: 12),
                ],
                // U-2（v3.2.6 审计）：无可用直链时按钮已是「手动下载」，正文却仍
                // 承诺「将升级到 vX」，与随后「无法应用内更新」的说明互相矛盾。
                Text(
                  noApkUrl
                      ? '可前往发布页手动下载 v${info.version} 安装包'
                      : '将升级到 v${info.version}',
                  style: TextStyle(fontSize: 12, color: Theme.of(ctx).hintColor),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              UpdateChecker.setSkipVersion(info.version);
            },
            child: const Text('跳过此版本'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('稍后'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              // P3-E（v3.2.4 审计）：无可用直链时不提供「立即更新」，避免进入
              // 必然失败的下载弹窗。
              // P3-4（v3.2.5 审计）：旧实现此时直接外跳浏览器，用户只看到按钮
              // 变成「浏览器下载」，没有任何原因说明；发布说明声称的「独立前置
              // 状态」因此在正式路径不可达（只有测试直连能走到）。现改为进入
              // [UpdateDownloadDialog] 的前置状态页（标题「无法应用内更新」+
              // 未发起下载的说明），由用户在那里选择是否外跳。
              UpdateDownloadDialog.show(context, info);
            },
            // P3-4（v3.2.5 审计）：按钮文案改为「手动下载」——它现在先打开
            // 前置状态说明页（标题「无法应用内更新」），再由用户选择外跳，
            // 与页内「浏览器下载」按钮区分开，避免同名按钮连续点两次。
            child: Text(noApkUrl ? '手动下载' : '立即更新'),
          ),
        ],
      ),
    );
  }
}
