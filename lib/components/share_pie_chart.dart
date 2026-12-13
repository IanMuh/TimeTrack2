import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import 'tnum_text.dart';

/// 占比环形图（Top N + 其他）——无业务状态，切片由调用方计算注入。
///
/// 统计页与今日页共用同一图形语言（环 + 色点图例 + 百分比），避免两处各写
/// 一份导致样式漂移。
///
/// 切片内嵌占比标签的显隐**按可用空间实测判定**（不写死阈值）：
/// 对占比 p 的切片，扫过角 θ = 360°·p，环带中线半径 r 处的弦长为
/// `2r·sin(θ/2)`；只有当弦长 ≥ 文字实测宽 + 余量、且环带厚度 ≥ 行高时
/// 才绘制标签。这样环变大、切片变多、窗口变窄都会自动适应，不会挤压重叠。
///
/// 空心环半径按**可用空间**等比计算。[height] 传 null 时填满父级给定的
/// 高度（放在 `Expanded` 里用），否则按固定高度布局。
class SharePieChart extends StatefulWidget {
  const SharePieChart({
    super.key,
    required this.slices, // (label, color, duration)
    required this.hourUnit,
    required this.minuteUnit,
    this.height = 240,
  });

  final List<(String, Color, Duration)> slices;

  /// 时长单位词（由调用方从 ARB 注入，保证中英一致）。
  final String hourUnit;
  final String minuteUnit;

  /// 固定高度；null = 填满父级（父级需给出确定高度）。
  final double? height;

  @override
  State<SharePieChart> createState() => _SharePieChartState();
}

class _SharePieChartState extends State<SharePieChart> {
  List<(String, Color, Duration)> get slices => widget.slices;
  double? get height => widget.height;

  /// 悬浮命中的切片索引；null = 未悬浮。
  int? _hoveredIndex;

  /// 指针最近位置（用于把标签放在环的左右侧）。
  Offset? _hoverPos;

  @override
  void didUpdateWidget(SharePieChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切片变短（换范围/改选中集）后旧索引可能越界：直接复位，
    // 等下一次指针事件重新命中，避免 RangeError 与错挂高亮。
    final index = _hoveredIndex;
    if (index != null && index >= widget.slices.length) {
      _hoveredIndex = null;
      _hoverPos = null;
    }
  }

  /// 环带厚度占外径的比例。
  static const double _ringRatio = 0.26;

  /// 外径占可用短边的比例。
  static const double _outerRatio = 0.94;

  /// 标签与弦长/环厚之间要求的最小余量（px）。
  static const double _labelGap = 6;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 占比按毫秒算：不足 1 分钟的切片在分钟取整后会变成 0，整片消失。
    final total = slices.fold<int>(0, (m, s) => m + s.$3.inMilliseconds);
    // 空数据（范围内没记录 / 全未勾选）不换布局：环照画成空环、图例照占位，
    // 页面骨架与有数据时完全一致，只差环里没有色块。
    final legendColor =
        dark ? const Color(0x99ffffff) : const Color(0x99000000);

    // 图例条目：色点 + 名称 + 占比。窄容器下 Wrap 自动换行成网格。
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
              Expanded(child: _donut(context, slices, total, dark: dark)),
              const SizedBox(width: 12),
              Flexible(child: SingleChildScrollView(child: legend)),
            ],
          );
        }
        return Column(
          children: [
            Expanded(child: _donut(context, slices, total, dark: dark)),
            const SizedBox(height: 6),
            legend,
          ],
        );
      },
    );

    if (height == null) return body;
    return SizedBox(height: height, child: body);
  }

  /// 空心环：外径取容器短边的 94%，环厚占外径 26%。切片标题按实测空间显隐。
  Widget _donut(
    BuildContext context,
    List<(String, Color, Duration)> slices,
    int total, {
    required bool dark,
  }) {
    return LayoutBuilder(
      builder: (context, c) {
        final h = c.maxHeight.isFinite ? c.maxHeight : 240.0;
        final w = c.maxWidth.isFinite ? c.maxWidth : 240.0;
        final available = math.min(w, h);
        final outer = available / 2 * _outerRatio;
        final radius = outer * _ringRatio;
        final centerSpace = outer - radius;

        // 逐片算扫角，供标签按弦长判定是否放得下。
        final sections = <PieChartSectionData>[
          for (var i = 0; i < slices.length; i++)
            _section(
              context,
              slices[i],
              index: i,
              ratio: slices[i].$3.inMilliseconds / total,
              radius: radius,
              centerRadius: centerSpace,
              sweepDegrees: 360.0 * slices[i].$3.inMilliseconds / total,
            ),
        ];

        // 空数据：PieChart 无 section 时画不出任何东西，改用同尺寸的描边
        // 圆环占位——位置与半径和有数据时一致，页面不会"塌"成一句提示。
        if (sections.isEmpty) {
          return Center(
            child: Container(
              width: outer * 2,
              height: outer * 2,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  width: radius,
                  color: dark
                      ? const Color(0x1fffffff)
                      : const Color(0x14000000),
                ),
              ),
            ),
          );
        }

        final chart = PieChart(
          PieChartData(
            sectionsSpace: 2,
            centerSpaceRadius: centerSpace,
            sections: sections,
            pieTouchData: PieTouchData(touchCallback: _onTouch),
          ),
        );
        // 标签浮在环的左右侧（同柱图），不遮住圆心与相邻切片。
        return Stack(
          clipBehavior: Clip.none,
          children: [
            chart,
            if (_hoveredIndex != null && _hoveredIndex! < slices.length)
              _hoverLabel(context, c, dark),
          ],
        );
      },
    );
  }

  /// 标签字号候选：从大到小试，取第一个放得下的；全部放不下则不显示。
  static const List<double> _labelFontSizes = [11, 9.5, 8];

  PieChartSectionData _section(
    BuildContext context,
    (String, Color, Duration) s, {
    required int index,
    required double ratio,
    required double radius,
    required double centerRadius,
    required double sweepDegrees,
  }) {
    final text = '${(ratio * 100).toStringAsFixed(0)}%';
    final fontSize = _fittingFontSize(
      context,
      text: text,
      innerRadius: centerRadius,
      outerRadius: centerRadius + radius,
      sweepDegrees: sweepDegrees,
    );
    final fits = fontSize != null;
    final isHovered = _hoveredIndex == index;
    // 悬浮时该片外扩一点 + 加描边，其余片保持原样（不改颜色，避免像数据变了）。
    return PieChartSectionData(
      value: s.$3.inMilliseconds.toDouble(),
      color: s.$2,
      radius: isHovered ? radius + 4 : radius,
      showTitle: fits,
      title: fits ? text : '',
      titlePositionPercentageOffset: 0.5,
      borderSide: isHovered
          ? BorderSide(color: Colors.white.withValues(alpha: 0.9), width: 1.5)
          : BorderSide.none,
      titleStyle: TextStyle(
        fontSize: fontSize ?? _labelFontSizes.first,
        fontWeight: FontWeight.w600,
        color: _readableOn(s.$2),
      ),
    );
  }

  /// 悬浮/移出：记录命中切片与指针位置。
  void _onTouch(FlTouchEvent event, PieTouchResponse? response) {
    final section = response?.touchedSection;
    final next = (event.isInterestedForInteractions &&
            section != null &&
            section.touchedSectionIndex >= 0)
        ? section.touchedSectionIndex
        : null;
    final nextPos = response?.touchLocation;
    final moved = next != null &&
        nextPos != null &&
        (nextPos - (_hoverPos ?? Offset.zero)).distanceSquared > 1;
    if (next != _hoveredIndex || moved) {
      setState(() {
        _hoveredIndex = next;
        _hoverPos = next == null ? null : nextPos;
      });
    }
  }

  /// 悬浮标签：画在环的左右侧（同柱图交互）。
  Widget _hoverLabel(BuildContext context, BoxConstraints c, bool dark) {
    final index = _hoveredIndex;
    if (index == null || index < 0 || index >= slices.length) {
      return const SizedBox.shrink();
    }
    final s = slices[index];
    final total = slices.fold<int>(0, (m, x) => m + x.$3.inMilliseconds);
    final pct = total == 0
        ? '0%'
        : '${(s.$3.inMilliseconds / total * 100).toStringAsFixed(1)}%';
    final pos = _hoverPos;
    const labelWidth = 132.0;
    const labelHeight = 46.0;
    const gap = 10.0;
    final maxLeft = math.max(0.0, c.maxWidth - labelWidth);
    final anchorX = pos?.dx ?? c.maxWidth / 2;
    final toRight = anchorX + gap + labelWidth <= c.maxWidth;
    final left = (toRight ? anchorX + gap : anchorX - gap - labelWidth)
        .clamp(0.0, maxLeft)
        .toDouble();
    final maxTop = math.max(0.0, (c.maxHeight.isFinite ? c.maxHeight : 240) - labelHeight);
    final top = ((pos?.dy ?? labelHeight) - labelHeight / 2)
        .clamp(0.0, maxTop)
        .toDouble();

    return Positioned(
      left: left,
      top: top,
      child: IgnorePointer(
        child: Container(
          width: labelWidth,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: dark ? const Color(0xf227272a) : const Color(0xf2f4f4f5),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: (dark ? Colors.white : Colors.black)
                  .withValues(alpha: 0.08),
            ),
          ),
          child: Text(
            '${s.$1}\n${formatDuration(s.$3, hourUnit: widget.hourUnit, minuteUnit: widget.minuteUnit)}'
            ' · $pct',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.45,
              fontWeight: FontWeight.w500,
              color: dark ? const Color(0xffe4e4e7) : const Color(0xff27272a),
            ),
          ),
        ),
      ),
    );
  }

  /// 选出能放进扇形内的最大字号；都不行返回 null（不画标签）。
  ///
  /// 判定用环带的**正交两条件**（文字水平放置，故按切向/径向分解）：
  /// - 径向：文字行高 ≤ 环厚（薄环上任何字都压不住边界）；
  /// - 切向：文字实测宽 ≤ 该扇区在中线半径处的弦长。
  ///
  /// 弦长 `2·rMid·sin(θ/2)` **仅在半圆内成立**；θ ≥ π 时可用宽度是直径
  /// `2·rMid`（单切片 360° 时 sin(π)=0 会算出 0，必须夹住）。
  /// 文字宽由 TextPainter 实测（"9%" 与 "100%" 宽度差近一倍，估算必错）。
  static double? _fittingFontSize(
    BuildContext context, {
    required String text,
    required double innerRadius,
    required double outerRadius,
    required double sweepDegrees,
  }) {
    final thickness = outerRadius - innerRadius;
    if (sweepDegrees <= 0 || thickness <= 0) return null;
    final midRadius = (innerRadius + outerRadius) / 2;
    final sweepRad = sweepDegrees * math.pi / 180;
    final chord = sweepRad >= math.pi
        ? 2 * midRadius
        : 2 * midRadius * math.sin(sweepRad / 2);

    for (final fontSize in _labelFontSizes) {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(fontSize: fontSize, fontWeight: FontWeight.w600),
        ),
        textDirection: TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final w = painter.width;
      final h = painter.height;
      painter.dispose();
      if (h + _labelGap / 2 <= thickness &&
          w + _labelGap <= chord) {
        return fontSize;
      }
    }
    return null;
  }

  /// 按背景色亮度选黑/白文字（浅色切片上用深字，深色切片上用白字）。
  static Color _readableOn(Color background) {
    return background.computeLuminance() > 0.55
        ? const Color(0xff111827)
        : Colors.white;
  }
}
