import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../components/activity_color_dot.dart';
import '../components/controls.dart' show AppCheckbox;
import '../components/tnum_text.dart';
import '../l10n/app_localizations.dart';
import '../utils/day_metrics.dart' show formatHm;
import '../viewmodels/activity_category.dart';
import '../viewmodels/stats/stats_models.dart';

/// 统计页子件（对照 design/stats.html：筛选树卡 / 树聚合行 / 图表卡 / 明细表）。

/// 树形分类筛选行（递归缩进 + 展开 + 复选）。
class StFilterTree extends StatelessWidget {
  const StFilterTree({
    super.key,
    required this.l10n,
    required this.roots,
    required this.childrenByParent,
    required this.selected,
    required this.expanded,
    required this.onToggleSelect,
    required this.onToggleExpand,
    required this.onAll,
    required this.onNone,
  });

  final AppLocalizations l10n;
  final List<ActivityCategory> roots;
  final Map<String?, List<ActivityCategory>> childrenByParent;
  final Set<String> selected;
  final Set<String> expanded;
  final ValueChanged<String> onToggleSelect;
  final ValueChanged<String> onToggleExpand;
  final VoidCallback onAll;
  final VoidCallback onNone;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              l10n.stFilterTitle,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const Spacer(),
            TextButton(onPressed: onAll, child: Text(l10n.stFilterAll)),
            TextButton(onPressed: onNone, child: Text(l10n.stFilterNone)),
          ],
        ),
        ..._nodes(roots, 0, scheme),
      ],
    );
  }

  List<Widget> _nodes(
    List<ActivityCategory> list,
    int depth,
    ColorScheme scheme,
  ) {
    return [
      for (final c in list) ...[
        Row(
          children: [
            SizedBox(
              width: 16 + depth * 14.0,
              child: (childrenByParent[c.id] ?? const []).isEmpty
                  ? null
                  : InkWell(
                      onTap: () => onToggleExpand(c.id),
                      child: Icon(
                        expanded.contains(c.id)
                            ? Icons.keyboard_arrow_down_rounded
                            : Icons.keyboard_arrow_right_rounded,
                        size: 14,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
            ),
            AppCheckbox(
              checked: selected.contains(c.id),
              size: 16,
              onChanged: (_) => onToggleSelect(c.id),
            ),
            const SizedBox(width: 6),
            ActivityColorDot(Color(c.color), size: 8, ringWidth: 0),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                c.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          ],
        ),
        if (expanded.contains(c.id))
          ..._nodes(childrenByParent[c.id] ?? const [], depth + 1, scheme),
      ],
    ];
  }
}

/// 树聚合行（契约"树统计覆盖全屏宽"：紧凑档字段换行保层级）。
///
/// 下钻（方案 §5「行点击下钻/筛选，与左侧筛选树选中态同步」）：
/// [onDrillDown] 非空时整行可点——只对分类维度行传入（活动行/时长区间行
/// 没有对应的筛选目标，保持 inert，不做假的点击反馈）；[selected] 反映该行
/// 分类是否已在筛选集里，与左侧筛选树共用同一 `_selectedCategories`。
class StTreeRow extends StatelessWidget {
  const StTreeRow({
    super.key,
    required this.row,
    required this.totalDuration,
    required this.collapsed,
    required this.onToggle,
    this.onDrillDown,
    this.selected = false,
  });

  final StatsGroupRow row;
  final Duration totalDuration;
  final bool collapsed;
  final VoidCallback onToggle;
  final VoidCallback? onDrillDown;
  final bool selected;

  /// 行高（方案 §5：日明细/聚合行统一 40）。
  static const double rowHeight = 40;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final ratio = totalDuration.inMilliseconds == 0
        ? 0.0
        : row.totalDuration.inMilliseconds / totalDuration.inMilliseconds;
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 紧凑档（可用宽 <480）改两行：占比条不再固定 140px——单行固定
          // 部分（条+%+时长+条数）在 320 窗口必溢出；层级信息两行均保留
          //（契约 L113"紧凑档不得丢弃层级信息"）。
          LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 480;
              final indent = SizedBox(width: row.depth * 16.0);
              final label = Expanded(
                child: Text(
                  row.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: row.depth == 0 || selected
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: selected ? scheme.primary : null,
                  ),
                ),
              );
              final duration = TnumText(
                formatHm(row.totalDuration),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              );
              if (compact) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        indent,
                        Icon(
                          collapsed
                              ? Icons.keyboard_arrow_right_rounded
                              : Icons.keyboard_arrow_down_rounded,
                          size: 14,
                          color: scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        ActivityColorDot(
                          Color(row.color),
                          size: 8,
                          ringWidth: 0,
                        ),
                        const SizedBox(width: 8),
                        label,
                        const SizedBox(width: 12),
                        duration,
                      ],
                    ),
                    const SizedBox(height: 4),
                    Padding(
                      padding: EdgeInsets.only(left: row.depth * 16.0 + 18),
                      child: Row(
                        children: [
                          Expanded(
                            child: ActivityColorBar2(
                              Color(row.color),
                              ratio: ratio,
                            ),
                          ),
                          const SizedBox(width: 8),
                          TnumText(
                            '${(ratio * 100).toStringAsFixed(0)}%',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            l10n.stCountShort(row.count),
                            style: TextStyle(
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              }
              return Row(
                children: [
                  indent,
                  Icon(
                    collapsed
                        ? Icons.keyboard_arrow_right_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  ActivityColorDot(Color(row.color), size: 8, ringWidth: 0),
                  const SizedBox(width: 8),
                  label,
                  const SizedBox(width: 12),
                  // 占比条弹性（方案 §5）：不再固定 140px，按剩余宽度伸缩，
                  // 与「名称缩进 + 时长 + 次数」共享同一行宽。
                  Expanded(
                    flex: 2,
                    child: ActivityColorBar2(Color(row.color), ratio: ratio),
                  ),
                  const SizedBox(width: 8),
                  TnumText(
                    '${(ratio * 100).toStringAsFixed(0)}%',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 12),
                  duration,
                  const SizedBox(width: 10),
                  Text(
                    l10n.stCountShort(row.count),
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );

    final drillDown = onDrillDown;
    if (drillDown == null) {
      return Padding(
        // 紧凑档两行内容更高，用 minHeight 而非固定高，避免文字缩放时裁切。
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: content,
      );
    }
    return Material(
      color: selected
          ? scheme.primaryContainer.withValues(alpha: 0.35)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(6),
      child: InkWell(
        onTap: drillDown,
        borderRadius: BorderRadius.circular(6),
        // 运行时约束最小行高 40，紧凑档两行时自动撑高。
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: rowHeight - 8),
          child: content,
        ),
      ),
    );
  }
}

/// 占比条（与 components 版一致——stats 内联避免跨页依赖色值换算）。
class ActivityColorBar2 extends StatelessWidget {
  const ActivityColorBar2(
    this.color, {
    super.key,
    required this.ratio,
    this.height = 5,
  });

  final Color color;
  final double ratio;
  final double height;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: SizedBox(
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: scheme.surfaceContainerHighest),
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

/// 每日分布柱状图（fl_chart；深浅主题适配刻度/网格）。
class StDailyBarChart extends StatelessWidget {
  const StDailyBarChart({super.key, required this.days, required this.values});

  final List<DateTime> days;
  final List<Duration> values;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final grid = dark ? const Color(0x33ffffff) : const Color(0x22000000);
    final label = dark ? const Color(0x99ffffff) : const Color(0x99000000);
    final maxV = values.fold<double>(
      0,
      (m, v) => v.inMinutes > m ? v.inMinutes.toDouble() : m,
    );
    return SizedBox(
      height: 240,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 柱宽按可用宽均分（方案 §5）：扣除 y 轴 42 + 两侧留白后每组等分，
          // 夹在 4–28 之间——单日时不会出现一根 200px 宽的木桩，30 天时也
          // 不会细到看不见。
          final slot =
              (constraints.maxWidth - 42 - 16) / math.max(values.length, 1);
          final barWidth = (slot * 0.62).clamp(4.0, 28.0);
          return BarChart(
            BarChartData(
              alignment: BarChartAlignment.spaceAround,
              maxY: maxV <= 0 ? 60 : maxV * 1.15,
              gridData: FlGridData(
                show: true,
                drawVerticalLine: false,
                horizontalInterval: maxV <= 0 ? 30 : (maxV / 4),
                getDrawingHorizontalLine: (v) =>
                    FlLine(color: grid, strokeWidth: 1),
              ),
              titlesData: FlTitlesData(
                leftTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: 42,
                    getTitlesWidget: (v, meta) => SideTitleWidget(
                      meta: meta,
                      child: Text(
                        _hmLabel(v),
                        style: TextStyle(fontSize: 10, color: label),
                      ),
                    ),
                  ),
                ),
                bottomTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    getTitlesWidget: (i, meta) => SideTitleWidget(
                      meta: meta,
                      child: Text(
                        DateFormat(
                          'M/d',
                          'zh',
                        ).format(days[i.toInt().clamp(0, days.length - 1)]),
                        style: TextStyle(fontSize: 10, color: label),
                      ),
                    ),
                  ),
                ),
                topTitles: const AxisTitles(
                  sideTitles: SideTitles(showTitles: false),
                ),
                rightTitles: const AxisTitles(
                  sideTitles: SideTitles(showTitles: false),
                ),
              ),
              borderData: FlBorderData(show: false),
              barGroups: [
                for (var i = 0; i < values.length; i++)
                  BarChartGroupData(
                    x: i,
                    barRods: [
                      BarChartRodData(
                        toY: values[i].inMinutes.toDouble(),
                        width: barWidth,
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(4),
                        ),
                        color: const Color(0xff4f46e5),
                      ),
                    ],
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  static String _hmLabel(double minutes) {
    final h = minutes ~/ 60;
    return '${h}h';
  }
}

/// 占比环形图（top N + 其他）。
class StSharePieChart extends StatelessWidget {
  const StSharePieChart({
    super.key,
    required this.slices, // (label, color, duration)
  });

  final List<(String, Color, Duration)> slices;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final total = slices.fold<int>(0, (m, s) => m + s.$3.inMinutes);
    if (total == 0) return const SizedBox(height: 240);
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
                '${(s.$3.inMinutes / total * 100).toStringAsFixed(0)}%',
                style: TextStyle(fontSize: 11, color: legendColor),
              ),
            ],
          ),
      ],
    );
    // 宽图位（并排 flex 2 约 400px）走左右布局，窄图位（堆叠/紧凑档）走上环
    // 下例——LayoutBuilder 按实际可用宽判定，避免图例换行后把环压扁。
    return SizedBox(
      height: 240,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final sideBySide = constraints.maxWidth >= 340;
          final chart = PieChart(
            PieChartData(
              sectionsSpace: 2,
              centerSpaceRadius: sideBySide ? 48 : 40,
              sections: [
                for (final s in slices)
                  PieChartSectionData(
                    value: s.$3.inMinutes.toDouble(),
                    color: s.$2,
                    radius: 14,
                    title: '',
                  ),
              ],
            ),
          );
          if (!sideBySide) {
            return Column(
              children: [
                Expanded(child: chart),
                const SizedBox(height: 6),
                legend,
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: chart),
              const SizedBox(width: 12),
              Flexible(
                child: SingleChildScrollView(child: legend),
              ),
            ],
          );
        },
      ),
    );
  }
}
