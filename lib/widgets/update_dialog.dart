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
                Text('将升级到 v${info.version}',
                    style: TextStyle(fontSize: 12, color: Theme.of(ctx).hintColor)),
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
              // P3-E：无可用直链时直接走浏览器兜底，不进入必然失败的下载弹窗。
              if (noApkUrl) {
                UpdateDownloadDialog.openReleasePage(context, info);
                return;
              }
              // 应用内下载并安装，不再跳转到浏览器。
              UpdateDownloadDialog.show(context, info);
            },
            child: Text(noApkUrl ? '浏览器下载' : '立即更新'),
          ),
        ],
      ),
    );
  }
}
