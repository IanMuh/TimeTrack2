import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import 'tnum_text.dart';

/// 占比环形图（Top N + 其他）——无业务状态，切片由调用方计算注入。
///
/// 统计页与今日页共用同一图形语言（环 + 色点图例 + 百分比），避免两处各写
/// 一份导致样式漂移：统计页按当前统计维度切，今日页按分类选择树切。
///
/// 空心环半径按**可用空间**等比计算（此前 `radius`/`centerSpaceRadius` 写死，
/// 容器放大到 540×288 时环只占中间一小块，四周大片空白）。[height] 传 null
/// 时填满父级给定的高度（放在 `Expanded` 里用），否则按固定高度布局。
class SharePieChart extends StatelessWidget {
  const SharePieChart({
    super.key,
    required this.slices, // (label, color, duration)
    this.height = 240,
  });

  final List<(String, Color, Duration)> slices;

  /// 固定高度；null = 填满父级（父级需给出确定高度）。
  final double? height;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 占比按毫秒算：不足 1 分钟的切片在分钟取整后会变成 0，整片消失。
    final total = slices.fold<int>(0, (m, s) => m + s.$3.inMilliseconds);
    if (total == 0) return SizedBox(height: height ?? 240);
    final legendColor =
        dark ? const Color(0x99ffffff) : const Color(0x99000000);

    // 图例条目：色点 + 名称 + 占比。窄容器下 Wrap 自动换行成网格，不再用
    // 固定 180px 的竖排 Column 把环挤到一侧（方案 §5「图例换行网格」）。
    final legend = Wrap(
      spacing: 12,
      runSpacing: 6,
      children: [
        for (final s in slices)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: s.$2, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 96),
                child: Text(
                  s.$1,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
              const SizedBox(width: 4),
              TnumText(
                '${(s.$3.inMilliseconds / total * 100).toStringAsFixed(0)}%',
                style: TextStyle(fontSize: 11, color: legendColor),
              ),
            ],
          ),
      ],
    );

    // 宽图位走左右布局（环 + 右侧图例），窄图位走上环下例。判定用实际
    // 可用宽，避免图例换行后把环压扁。
    final body = LayoutBuilder(
      builder: (context, c) {
        if (c.maxWidth >= 340) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _donut(slices, total)),
              const SizedBox(width: 12),
              Flexible(child: SingleChildScrollView(child: legend)),
            ],
          );
        }
        return Column(
          children: [
            Expanded(child: _donut(slices, total)),
            const SizedBox(height: 6),
            legend,
          ],
        );
      },
    );

    if (height == null) return body;
    return SizedBox(height: height, child: body);
  }

  /// 空心环：外径取容器短边的 94%，环厚占外径 26%（约 1/4，视觉上与
  /// 旧版 14/62 的环厚比例一致，但随容器放大）。
  Widget _donut(List<(String, Color, Duration)> slices, int total) {
    return LayoutBuilder(
      builder: (context, c) {
        final h = c.maxHeight.isFinite ? c.maxHeight : 240.0;
        final w = c.maxWidth.isFinite ? c.maxWidth : 240.0;
        final available = math.min(w, h);
        final outer = available / 2 * 0.94;
        final radius = outer * 0.26;
        final centerSpace = outer - radius;
        return PieChart(
          PieChartData(
            sectionsSpace: 2,
            centerSpaceRadius: centerSpace,
            sections: [
              for (final s in slices)
                PieChartSectionData(
                  value: s.$3.inMilliseconds.toDouble(),
                  color: s.$2,
                  radius: radius,
                  title: '',
                ),
            ],
          ),
        );
      },
    );
  }
}
