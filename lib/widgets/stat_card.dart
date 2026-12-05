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
    // U-A（v3.2.4 审计）：固定 76 + FittedBox(scaleDown) 虽保证三卡等高，
    // 却把系统放大后的字体整体缩回默认观感，等于撤销无障碍设置。大字体时
    // 改用「随 textScale 线性增长的下界 + 原样文字」：同一公式保证三卡等高，
    // 24px 余量吸收不同字体度量差异，避免大字体下 RenderFlex 溢出。
    // 默认 scale 仍走原 76 固定高 + FittedBox，旧布局与 320dp 用例零变化。
    final scale = MediaQuery.of(context).textScaler.scale(1);
    final largeText = scale > 1;
    final column = Column(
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
    );
    final child = Container(
      constraints: largeText
          ? BoxConstraints(minHeight: 76 * scale + 24)
          : const BoxConstraints.tightFor(height: 76),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(AppColors.cardRadius),
      ),
      // 大字体不再缩放文字；默认 scale 保留 FittedBox 防止长标签溢出 76px。
      child: largeText
          ? column
          : FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: column,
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
