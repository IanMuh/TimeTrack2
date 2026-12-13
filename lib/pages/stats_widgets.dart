import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../components/activity_color_dot.dart';
import '../components/tnum_text.dart' show formatDuration;
import '../l10n/app_localizations.dart';
import '../viewmodels/stats/stats_snapshot.dart';

/// 统计页子件（图表卡 / 明细行）。

/// 占比条（弹性宽度）。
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

/// 每日分布柱状图（fl_chart 堆叠柱：一天一柱，柱内按事项分段着色）。
///
/// 设计要点：
/// - **按事项堆叠**：每段的颜色取自事项色快照，一天的时间去向一眼可见；
/// - **图例**：卡片底部 Wrap 色点 + 事项名（与环图同一视觉语言）；
/// - **y 轴固定 0–24 时**：一天最多 24 小时，用满格刻度才能直观读出"还差多少"；
///   自适应上界（如 19h 数据→22h 轴）会让读者误以为那是当天总量；
/// - **按段悬浮**：指针落在哪一段就只显示那一段的事项与时长，不弹全量清单；
/// - **x 轴标签自适应抽稀**：实测 `M/d` 宽度，槽宽不足时按步长隔天显示。
class StDailyBarChart extends StatefulWidget {
  const StDailyBarChart({
    super.key,
    required this.days,
    this.legendLimit = 8,
  });

  final List<StatsBarDay> days;

  /// 图例最多显示几个事项（其余归入「其他」段）。
  final int legendLimit;

  @override
  State<StDailyBarChart> createState() => _StDailyBarChartState();
}

class _StDailyBarChartState extends State<StDailyBarChart> {
  /// 悬浮命中的 (日索引, 段索引)；null = 未悬浮。
  ///
  /// 段索引用于高亮与 tooltip 内容；日索引只用于高亮时定位到具体那根柱
  /// （fl_chart 的 `getTooltipItem` 拿不到 `touchedStackItemIndex`，故由
  /// `touchCallback` 记录）。
  (int, int)? _hovered;

  /// 最近一次指针的本地坐标（用于把标签放在指针左右侧）。
  Offset? _hoverPos;

  /// y 轴满格 24 小时（分钟）。
  static const double _dayMinutes = 24 * 60;

  /// y 轴标签占宽：fl_chart 的 touchLocation 原点在绘图区，需补回这段偏移。
  static const double _axisReservedSize = 42;

  List<StatsBarDay> get _days => widget.days;
  int get _legendLimit => widget.legendLimit;

  @override
  void didUpdateWidget(StDailyBarChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换范围/改选中集后天数与分段数都会变，旧 (日, 段) 可能越界：
    // 直接复位，等下一次指针事件重新命中。
    final hovered = _hovered;
    if (hovered == null) return;
    final dayIndex = hovered.$1;
    final segmentIndex = hovered.$2;
    final valid = dayIndex >= 0 &&
        dayIndex < widget.days.length &&
        segmentIndex >= 0 &&
        segmentIndex < widget.days[dayIndex].segments.length;
    if (!valid) {
      _hovered = null;
      _hoverPos = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final grid = dark ? const Color(0x33ffffff) : const Color(0x22000000);
    final label = dark ? const Color(0x99ffffff) : const Color(0x99000000);
    final l10n = AppLocalizations.of(context)!;
    final days = _days;

    if (days.isEmpty) {
      return SizedBox(
        height: 240,
        child: Center(
          child: Text(
            l10n.stEmpty,
            style: TextStyle(fontSize: 12, color: label),
          ),
        ),
      );
    }

    // 图例：全范围累计 top N 事项（按出现顺序取首次），「其他」不单列。
    final legend = <(String, int)>[];
    final seen = <String>{};
    for (final day in days) {
      for (final seg in day.segments) {
        if (seg.isOthers) continue;
        if (seen.add(seg.label)) legend.add((seg.label, seg.color));
        if (legend.length >= _legendLimit) break;
      }
      if (legend.length >= _legendLimit) break;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 240,
          child: LayoutBuilder(
            builder: (context, constraints) {
              // 柱宽按可用宽均分（扣除 y 轴 42 + 两侧留白），夹在 4–28。
              final slot =
                  (constraints.maxWidth - 42 - 16) / math.max(days.length, 1);
              final barWidth = (slot * 0.62).clamp(4.0, 28.0);
              final labelStep = _labelStep(
                context,
                slotWidth: slot,
                hasMultipleDays: days.length > 1,
              );
              final chart = BarChart(
                BarChartData(
                  alignment: BarChartAlignment.spaceAround,
                  // 固定 24h 满格：轴跨度恒定，柱高可直接读出"用了多少/还剩多少"。
                  minY: 0,
                  maxY: _dayMinutes,
                  gridData: FlGridData(
                    show: true,
                    drawVerticalLine: false,
                    // 每 4 小时一条，读刻度不用心算。
                    horizontalInterval: 4 * 60,
                    getDrawingHorizontalLine: (v) =>
                        FlLine(color: grid, strokeWidth: 1),
                  ),
                  // fl_chart 的网格遍历是 (minY, maxY) **开区间**，0h 与 24h
                  // 这两条边界线永远不会被画出来。用 extraLines 显式补上，
                  // 让满格轴有上下封口。
                  extraLinesData: ExtraLinesData(
                    horizontalLines: [
                      HorizontalLine(
                        y: 0,
                        color: grid,
                        strokeWidth: 1,
                      ),
                      HorizontalLine(
                        y: _dayMinutes,
                        color: grid,
                        strokeWidth: 1,
                      ),
                    ],
                  ),
                  barTouchData: BarTouchData(
                    touchCallback: _onTouch,
                    // 关闭内置 tooltip：它只能画在柱顶上方（TooltipDirection
                    // 只有 top/bottom/auto），会挡住相邻的柱段。改由本组件用
                    // Stack 在指针**左右侧**画标签。
                    touchTooltipData: BarTouchTooltipData(
                      getTooltipItem: (g, gi, r, ri) => null,
                    ),
                  ),
                  titlesData: FlTitlesData(
                    leftTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 42,
                        interval: 4 * 60,
                        getTitlesWidget: (v, meta) => SideTitleWidget(
                          meta: meta,
                          child: Text(
                            _hourLabel(v),
                            style: TextStyle(fontSize: 10, color: label),
                          ),
                        ),
                      ),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 26,
                        getTitlesWidget: (i, meta) {
                          final index = i.toInt();
                          if (index < 0 || index >= days.length) {
                            return const SizedBox.shrink();
                          }
                          // 抽稀：非步长整数倍的日期不画标签，避免多日范围重叠。
                          if (days.length > 1 && index % labelStep != 0) {
                            return const SizedBox.shrink();
                          }
                          return SideTitleWidget(
                            meta: meta,
                            child: Text(
                              // 用**当前 locale**（硬编码 'zh' 会让英文环境下
                              // 日期格式仍是中文习惯）。
                              DateFormat(
                                'M/d',
                                Localizations.localeOf(context).toLanguageTag(),
                              ).format(days[index].day),
                              style: TextStyle(fontSize: 10, color: label),
                            ),
                          );
                        },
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
                    for (var i = 0; i < days.length; i++)
                      BarChartGroupData(
                        x: i,
                        barRods: [
                          _rod(
                            days[i],
                            barWidth,
                            // 只对命中那一日传入段索引，其余日照常绘制。
                            hoveredSegment: _hovered?.$1 == i ? _hovered!.$2 : null,
                          ),
                        ],
                      ),
                  ],
                ),
              );
              return Stack(
                clipBehavior: Clip.none,
                children: [
                  chart,
                  if (_hovered != null) _hoverLabel(context, constraints, dark),
                ],
              );            },
          ),
        ),
        if (legend.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            children: [
              for (final item in legend)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ActivityColorDot(Color(item.$2), size: 8, ringWidth: 0),
                    const SizedBox(width: 5),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 104),
                      child: Text(
                        item.$1,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// 悬浮/点按：记录命中的 (日索引, 段索引)；移出或抬指即清空。
  ///
  /// 两件事都由这一处状态驱动：
  /// - **高亮**：命中的段提亮描边、其余段变淡（自绘，见 [_rod]）；
  /// - **tooltip 内容**：只显示该段。
  ///
  /// fl_chart 的 `getTooltipItem` 回调拿不到 `touchedStackItemIndex`，
  /// 只能从这里记录。显示/隐藏本身由内置 handler 负责，不要手动传
  /// `showingTooltipIndicators`（会被覆盖）。
  void _onTouch(FlTouchEvent event, BarTouchResponse? response) {
    final spot = response?.spot;
    final next = (event.isInterestedForInteractions &&
            spot != null &&
            spot.touchedStackItemIndex >= 0)
        ? (spot.touchedBarGroupIndex, spot.touchedStackItemIndex)
        : null;
    final nextPos = response?.touchLocation;
    // 位置也要跟着更新：同一段内鼠标移动时命中的段没变，但标签需要跟着指针走。
    final moved = next != null &&
        nextPos != null &&
        (nextPos - (_hoverPos ?? Offset.zero)).distanceSquared > 1;
    if (next != _hovered || moved) {
      final previous = _hovered;
      setState(() {
        _hovered = next;
        // **仅在同一段内复用旧位置（r 修复）**：`nextPos` 为空时若直接置 null
        // 会让标签退回居中并抖动；但若命中的段**变了**，复用旧坐标会把标签
        // 停在上一段位置（比居中更误导）。故：段未变才沿用旧位置。
        if (next == null) {
          _hoverPos = null;
        } else if (nextPos != null) {
          _hoverPos = nextPos;
        } else if (next != previous) {
          _hoverPos = null; // 跨段且无新坐标：居中
        }
      });
    }
  }

  /// 悬浮标签：画在指针左右侧（不画在柱顶上方，避免挡住相邻柱段）。
  ///
  /// 优先右侧、空间不足翻到左侧；垂直居中并夹在容器内。标签只有两三行
  /// 短文本，用固定宽度估算即可，无需精确测量。
  Widget _hoverLabel(
    BuildContext context,
    BoxConstraints constraints,
    bool dark,
  ) {
    final hovered = _hovered!;
    if (hovered.$1 < 0 || hovered.$1 >= _days.length) {
      return const SizedBox.shrink();
    }
    final day = _days[hovered.$1];
    if (hovered.$2 < 0 || hovered.$2 >= day.segments.length) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    final pos = _hoverPos;
    const labelWidth = 150.0;
    const labelHeight = 46.0;
    const gap = 14.0;
    final maxLeft = math.max(0.0, constraints.maxWidth - labelWidth);
    // fl_chart 的 touchLocation 以**绘图区**左上角为原点，不含左侧轴标签
    // （reservedSize 42）；补回来才是 Stack 内的真实 x。
    final anchorX = (pos?.dx ?? constraints.maxWidth / 2) + _axisReservedSize;
    // 右侧放得下就放右侧，否则翻到左侧。
    final toRight = anchorX + gap + labelWidth <= constraints.maxWidth;
    final left = (toRight ? anchorX + gap : anchorX - gap - labelWidth)
        .clamp(0.0, maxLeft)
        .toDouble();
    final anchorY = pos?.dy ?? labelHeight;
    final top = (anchorY - labelHeight / 2)
        .clamp(0.0, math.max(0.0, 240 - labelHeight))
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
            statsBarSegmentTooltip(
              day,
              hovered.$2,
              hourUnit: l10n.unitHour,
              minuteUnit: l10n.unitMinute,
            ),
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

  /// 单日柱：按段累计 fromY/toY，顶部圆角靠 [BarChartRodData.borderRadius]。
  ///
  /// [hoveredSegment] 非空且属于本日时，只给该段加描边作为悬浮反馈。
  ///
  /// ⚠️ **不要压暗其余段**：深色主题下降低 alpha 会让颜色整体发暗发灰
  /// （橙色变土黄、绿色变墨绿），读者会误以为数据变了。悬浮反馈只做
  /// 局部描边，不改动任何既有颜色。
  BarChartRodData _rod(
    StatsBarDay day,
    double width, {
    int? hoveredSegment,
  }) {
    if (day.segments.isEmpty) {
      return BarChartRodData(
        toY: 0,
        width: width,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
        color: const Color(0xff4f46e5),
      );
    }
    final stacks = <BarChartRodStackItem>[];
    var cursor = 0.0;
    for (var i = 0; i < day.segments.length; i++) {
      final seg = day.segments[i];
      final next = cursor + seg.duration.inMinutes.toDouble();
      final isHovered = hoveredSegment == i;
      stacks.add(
        BarChartRodStackItem(
          // **上限夹取（r 修复）**：单日分段合计若超过 1440 分钟（时间段
          // 重叠/跨日未切分/数据异常），超出部分会被 fl_chart 静默裁掉，
          // 柱高与 tooltip 展示的时长不一致（满格却显示 26 小时）。
          cursor > _dayMinutes ? _dayMinutes : cursor,
          next > _dayMinutes ? _dayMinutes : next,
          Color(seg.color),
          borderSide: isHovered
              ? BorderSide(
                  color: Colors.white.withValues(alpha: 0.9),
                  width: 1.5,
                )
              : BorderSide.none,
        ),
      );
      cursor = next;
    }
    return BarChartRodData(
      // **toY 同步夹取（r 修复）**：只夹 rodStackItems 时，rod 本体仍按未夹取
      // 的 cursor 绘制到 maxY 之外（顶部圆角落到绘图区外）。与栈项口径一致。
      toY: cursor > _dayMinutes ? _dayMinutes : cursor,
      width: width,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
      // rodStackItems 会在 rod 底色上逐段裁剪绘制；底色取末段色，
      // 避免极短柱（段高不足 1px）露出无关的紫色底。
      color: Color(day.segments.last.color),
      rodStackItems: stacks,
    );
  }

  /// y 轴刻度：整点小时（0h / 4h / … / 24h）。
  static String _hourLabel(double minutes) {
    final h = (minutes / 60).round();
    return '${h}h';
  }

  /// x 轴标签步长：实测 `M/d` 宽度 + 间距后，槽宽能放几个就隔几个。
  ///
  /// 单日范围恒为 1；实测宽度随字号/缩放变化，故每次布局用当前
  /// textScaler 量一次，而不是按天数写死上限。
  static int _labelStep(
    BuildContext context, {
    required double slotWidth,
    required bool hasMultipleDays,
  }) {
    if (!hasMultipleDays || slotWidth <= 0) return 1;
    final painter = TextPainter(
      text: const TextSpan(
        text: '00/00',
        style: TextStyle(fontSize: 10),
      ),
      textDirection: ui.TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final needed = painter.width + 8;
    painter.dispose();
    final step = (needed / slotWidth).ceil();
    return step < 1 ? 1 : step;
  }
}

/// 单段 tooltip 文案：只显示该段的事项与时长（不含当日总量）。
///
/// 悬浮某段时读者只关心"这一段是什么、多久"，弹全量清单反而挡住图。
/// 做成顶层纯函数便于单测——fl_chart 的 tooltip 是 canvas 绘制，
/// widget 测试读不到文字。
String statsBarSegmentTooltip(
  StatsBarDay day,
  int segmentIndex, {
  String hourUnit = '小时',
  String minuteUnit = '分钟',
}) {
  if (segmentIndex < 0 || segmentIndex >= day.segments.length) return '';
  final seg = day.segments[segmentIndex];
  return '${seg.label}\n'
      '${formatDuration(seg.duration, hourUnit: hourUnit, minuteUnit: minuteUnit)}';
}
