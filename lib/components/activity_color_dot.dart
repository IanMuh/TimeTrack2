import 'package:flutter/material.dart';

/// 活动色点（无业务状态：色值由调用方注入，从
/// `constants/theme_tokens.dart` 的 ActivityPalette 取）。
///
/// 大量用于列表/卡片/时间轴轨道：色点带一层主题表面色描边（ring），
/// 深浅色下从卡片底浮起。
class ActivityColorDot extends StatelessWidget {
  const ActivityColorDot(
    this.color, {
    super.key,
    this.size = 12,
    this.ringWidth = 2,
  })  : assert(size > 0, 'size 必须为正'),
        // **尺寸契约（r 修复）**：2*ringWidth >= size 时彩色本体被描边完全
        // 盖住（如 size:6 + ringWidth:2 只剩 2px、size:4 完全不可见）。
        assert(ringWidth >= 0, 'ringWidth 不能为负'),
        assert(
          ringWidth * 2 < size,
          'ringWidth*2 必须小于 size，否则色点被描边完全覆盖',
        );

  final Color color;
  final double size;
  final double ringWidth;

  @override
  Widget build(BuildContext context) {
    final ring = Theme.of(context).colorScheme.surface;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: ring, width: ringWidth),
      ),
    );
  }
}

/// 活动色占比条（统计/分组占比；ratio ∈ [0,1]）。
class ActivityColorBar extends StatelessWidget {
  const ActivityColorBar(
    this.color, {
    super.key,
    required this.ratio,
    this.height = 6,
  });

  final Color color;
  final double ratio;
  final double height;

  @override
  Widget build(BuildContext context) {
    final track = Theme.of(context).colorScheme.surfaceContainerHighest;
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: SizedBox(
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: track),
            Align(
              alignment: Alignment.centerLeft,
              child: FractionallySizedBox(
                widthFactor: ratio.clamp(0.0, 1.0),
                child: ColoredBox(color: color),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
