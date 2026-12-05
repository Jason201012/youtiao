import 'package:flutter/material.dart';
import 'package:todolist/theme/tokens.dart';
import 'package:todolist/theme/app_theme.dart';

/// 统计卡：170.5×62，圆角 14，数值 24 Bold + 标签 12 Medium。
/// [onTap] 非空时可点击（如看板统计卡点击跳首页筛选）。
/// [subtitle] 可选：在同域两套「完成」口径并存时说明统计范围（U-1，v3.2.2）。
class StatCard extends StatelessWidget {
  final String value;
  final String label;
  final Color valueColor;
  final VoidCallback? onTap;
  final String? subtitle;
  const StatCard({
    super.key,
    required this.value,
    required this.label,
    required this.valueColor,
    this.onTap,
    this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    final ext = appColors(context);
    final child = Container(
      // U-1（v3.2.3 审计）：副标题此前只加在「今日完成」一张卡上，Column 自适应
      // 高度把该卡撑高约 12–14px，三卡顶边 / 底边都不齐。统一固定高度 + 预留
      // 副标题行；FittedBox 让 320dp / 大字体下内容整体缩小而不是溢出裁切。
      height: 76,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              value,
              maxLines: 1,
              style: TextStyle(
                  fontSize: 24, fontWeight: FontWeight.bold, color: valueColor),
            ),
            const SizedBox(height: 3),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w500, color: ext.meta),
            ),
            if (subtitle != null)
              Text(
                subtitle!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: ext.meta),
              ),
          ],
        ),
      ),
    );
    if (onTap == null) return child;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(AppColors.cardRadius),
      child: InkWell(
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
        onTap: onTap,
        child: child,
      ),
    );
  }
}
