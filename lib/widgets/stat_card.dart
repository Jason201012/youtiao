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
        // P3-4（v3.2.6 审计）：v3.2.5 给数值加了 ellipsis 只是把「半截数字」
        // 换成「1…」——看板三张统计卡在 `Row + Expanded` 下每张约 1/3 宽，
        // 320–360dp、textScale 2.0 时数值可用宽度约 60–75dp，而 48px 的「100」
        // 需 85–90dp，KPI 的信息被省略号直接吃掉。现改为「只在放不下时对数值
        // 有限降字号」：`scaleDown` 放得下时逐像素等于原字号（不撤销系统字号），
        // 放不下才按比例缩小，数字永远完整可读且不会出现黄黑条纹；标签字号
        // 不受数值缩放影响。
        //
        // P3-3（v3.2.7 审计）：抽成 [KpiValueText]——今日核心四格此前仍是
        // `maxLines:1 + ellipsis`，同一轮修复只推广到统计卡。
        KpiValueText(value: value, color: valueColor),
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

  /// 网格消费者的格子高度下界（P2-1，v3.2.5 审计）。
  ///
  /// `GridView` 给子项的是**紧约束**：格子高度由 `childAspectRatio` 定死，
  /// 卡片自身的 `minHeight` 会被父约束压回格子高度。于是周报 / 月报的 2×2
  /// 指标卡在 textScale 2.0、320dp 下内容超出格子 41px，出现黄黑条纹。
  ///
  /// 这里把「格子高度」显式算出来交给 `SliverGridDelegate.mainAxisExtent`，
  /// 与 [StatCard] build 内的 `minHeight` 同源（同一公式，避免两处漂移）：
  /// - 默认字号：沿用旧宽高比 [baseAspect] 推出的格子高度，布局零变化；
  /// - 大字体：取「宽高比高度」与「minHeight」中的较大者，保证内容不被压扁。
  static double gridCellExtent(
    BuildContext context,
    double cellWidth, {
    double baseAspect = 1.7,
  }) {
    final scale = MediaQuery.of(context).textScaler.scale(1);
    final base = cellWidth / baseAspect;
    if (scale <= 1) return base;
    final need = 76 * scale + 24;
    return need > base ? need : base;
  }
}

/// KPI 数值文本（P3-3，v3.2.7 审计）：**「放不下才降字号」的唯一实现**。
///
/// 旧口径分裂成两套：[StatCard] 用 `FittedBox(scaleDown)`，今日核心四格用
/// `maxLines: 1 + ellipsis`——320dp × textScale 2.0 下「100/100」被截成
/// 「100/1…」，KPI 信息直接丢失。抽成共享组件后两处同源：
/// 放得下时逐像素等于用户字号（不撤销无障碍设置），只在放不下时按比例缩小，
/// 数字永远完整可读，也不会出现黄黑条纹。
class KpiValueText extends StatelessWidget {
  final String value;
  final Color color;
  final double fontSize;
  final FontWeight fontWeight;
  const KpiValueText({
    super.key,
    required this.value,
    required this.color,
    this.fontSize = 24,
    this.fontWeight = FontWeight.bold,
  });

  @override
  Widget build(BuildContext context) {
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Text(
        value,
        maxLines: 1,
        softWrap: false,
        style:
            TextStyle(fontSize: fontSize, fontWeight: fontWeight, color: color),
      ),
    );
  }
}

/// 2 列指标卡网格（周报 / 月报的 4 连指标）。
/// P2-1（v3.2.5 审计）：旧实现各处直接写 `GridView.count(childAspectRatio: 1.7)`，
/// 固定宽高比在 `GridView` 的紧约束下会压扁卡片内容（大字体溢出）。这里收成
/// 唯一实现：格子高度由 [StatCard.gridCellExtent] 计算，消费者只提供卡片列表。
class StatCardGrid extends StatelessWidget {
  final List<Widget> children;
  final double baseAspect;
  final double spacing;
  const StatCardGrid({
    super.key,
    required this.children,
    this.baseAspect = 1.7,
    this.spacing = 12,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (ctx, c) {
        // 单格宽度：总宽减去一列间距后对半分（与 crossAxisCount=2 一致）。
        final cellWidth = (c.maxWidth - spacing) / 2;
        final extent = StatCard.gridCellExtent(
          ctx,
          cellWidth < 0 ? 0 : cellWidth,
          baseAspect: baseAspect,
        );
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          itemCount: children.length,
          itemBuilder: (_, i) => children[i],
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisSpacing: spacing,
            crossAxisSpacing: spacing,
            // 大字体下 mainAxisExtent 优先于宽高比，避免紧约束压出 RenderFlex 溢出。
            mainAxisExtent: extent,
          ),
        );
      },
    );
  }
}
