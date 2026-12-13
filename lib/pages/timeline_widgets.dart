import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../components/activity_color_dot.dart';
import '../components/tnum_text.dart';
import '../constants/app_constants.dart';
import '../l10n/app_localizations.dart';
import '../utils/date_time_ext.dart' show formatDurationCompact;
import '../utils/time_format.dart';
import '../utils/day_metrics.dart' show formatEntryDuration, formatHm;
import '../utils/uncovered_time.dart';
import '../viewmodels/time_entry.dart';

/// 时间线页子件（对照 design/timeline.html，紧凑重排版）。
///
/// 单日主视图只有一条时间轴：每行固定高度、懒构建，时段 / 活动 / 备注 /
/// 主分类 / 时长 / 徽标横向铺开——不再另外渲染一份全量条目明细表
/// （此前同一批数据被渲染三遍，滚动距离是内容的 2–3 倍）。

/// 紧凑密度行高（固定，[SliverFixedExtentList] 依赖它跳过子项测量）。
const double kTlRowHeight = 36;

/// 比例密度行高上限（行高 = clamp(36, 时长映射, 72)——真实比例坐标会让
/// 4 小时条目变成十几屏高，这里只做"长短有轻重"的视觉暗示）。
const double kTlRowHeightMax = 72;

/// 空闲空隙行的显示阈值：更短的接缝（相邻条目差几十秒）不占行。
const int kTlIdleThresholdMinutes = 5;

/// 空闲行高度。
const double kTlIdleRowHeight = 24;

/// 概览条高度（压缩后的导航条）。
const double kTlStripHeight = 22;

/// 行密度。
enum TlDensity {
  /// 固定 36px（默认，一屏约 18–20 行）。
  compact,

  /// 行高随时长浮动 36–72px（长时段更"重"，扫一眼能看出时长分布）。
  proportional,
}

/// 汇总数字带（轻量一行：总时长 · 会话 · 最长连续 · 空闲）。
class TlSummaryStrip extends StatelessWidget {
  const TlSummaryStrip({
    super.key,
    required this.l10n,
    required this.total,
    required this.sessions,
    required this.longest,
    this.idle,
  });

  final AppLocalizations l10n;
  final Duration total;
  final int sessions;
  final Duration longest;

  /// 条目之间的空闲总时长（与时间轴上的空闲行同口径）。
  final Duration? idle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final idle = this.idle;
    final items = [
      (l10n.todayTotalDuration, formatHm(total)),
      (l10n.timerTodaySessions, '$sessions'),
      (l10n.tlLongest, formatHm(longest)),
      if (idle != null) (l10n.tlUncoveredSummary, formatHm(idle)),
    ];
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) ...[
              Text(' · ', style: TextStyle(color: scheme.outline)),
              const SizedBox(width: 2),
            ],
            Text(
              items[i].$1,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(width: 4),
            TnumText(
              items[i].$2,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 行内断点裁剪（整段列表算一次，避免每行 LayoutBuilder）。
class TlRowMetrics {
  const TlRowMetrics({
    required this.showEndTime,
    required this.showCategory,
    required this.timeColumnWidth,
    this.use24 = true,
  });

  /// 时段列显示 `06:58–08:02`（false = 只显示开始时刻）。
  final bool showEndTime;

  /// 显示主分类路径列（≥840）。
  final bool showCategory;

  final double timeColumnWidth;
  final bool use24;

  /// 秒级行（< 1 分钟）的时段列宽度。
  ///
  /// 秒级文本比分钟级长约 3 个字符（`09:05:03–09:05:04`），沿用分钟宽度会
  /// 被 ellipsis 截掉后半段——而截掉的正是"结束时刻"。整段列表若含秒级
  /// 条目就用这个更宽的列，保证同一列内各行对齐。
  double get secondTimeColumnWidth {
    if (showEndTime) return use24 ? 132.0 : 196.0;
    return use24 ? 62.0 : 80.0;
  }

  factory TlRowMetrics.of(double width, {required bool use24}) {
    final showEnd = width >= 600;
    // 12 时制 "09:05 AM–10:30 AM" 明显更宽，时段列随制式加宽。
    final timeWidth = showEnd ? (use24 ? 96.0 : 148.0) : (use24 ? 44.0 : 60.0);
    return TlRowMetrics(
      showEndTime: showEnd,
      showCategory: width >= 840,
      timeColumnWidth: timeWidth,
      use24: use24,
    );
  }

  /// 同一列宽但改用秒级宽度（列表内含秒级条目时整段统一）。
  TlRowMetrics withSecondPrecision() => TlRowMetrics(
    showEndTime: showEndTime,
    showCategory: showCategory,
    timeColumnWidth: secondTimeColumnWidth,
    use24: use24,
  );
}

/// 单条时间轴行：
/// 时段 | 色轨+色点 | 活动名 | 备注 | 主分类 | 时长 | 徽标。
///
/// 高度由 [height] 注入（紧凑固定 [kTlRowHeight]；比例密度按行高阶跃式
/// 拉高，见 [TlTimelineSection.rowHeightOf]）。内容本身单行不换行。
class TlTimelineRow extends StatelessWidget {
  const TlTimelineRow({
    super.key,
    required this.entry,
    required this.now,
    required this.unassigned,
    required this.metrics,
    required this.onTap,
    this.categoryLabel,
    this.height = kTlRowHeight,
    this.windowStart,
    this.windowEnd,
  });

  final TimeEntry entry;
  final DateTime now;

  /// 该条目是否属于"未分配"活动。
  final bool unassigned;

  final TlRowMetrics metrics;
  final VoidCallback onTap;

  /// 行高（紧凑 36 / 比例 36–72）。
  final double height;

  /// 时长裁剪窗口（与汇总同口径；null = 不裁剪）。
  final DateTime? windowStart;
  final DateTime? windowEnd;

  /// 主分类路径（如 `工作·开发`）；null = 该活动未挂分类或未加载。
  final String? categoryLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final dark = theme.brightness == Brightness.dark;
    final running = entry.isRunning;
    final color = unassigned
        ? const Color(0xffa1a1aa)
        : Color(entry.activityColorSnapshot ?? 0xff10b981);

    // 行内时长与汇总同口径：有窗口时按窗口裁剪（跨夜只计当日、历史范围的
    // 未结束条目只到范围终点），否则退回"到当前时刻"。
    final wStart = windowStart;
    final wEnd = windowEnd;
    final duration = wStart != null && wEnd != null
        ? entry.durationInWindow(windowStart: wStart, windowEnd: wEnd, now: now)
        : entry.durationUntil(now);

    final end = entry.endAt;
    // 秒级条目（< 1 分钟）起止时刻带秒，否则两端会塌成同一分钟。
    final secondLevel = duration.inSeconds < 60;
    String clock(DateTime t) => secondLevel
        ? formatClockWithSeconds(t, use24: metrics.use24)
        : formatClockOf(t, use24: metrics.use24);
    final span = metrics.showEndTime
        ? '${clock(entry.startAt)}–${end == null ? l10n.tlNow : clock(end)}'
        : clock(entry.startAt);

    return SizedBox(
      height: height,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              // 时段（定宽，右对齐贴着色轨）。
              SizedBox(
                width: metrics.timeColumnWidth,
                child: TnumText(
                  span,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // 色轨 + 节点：竖线贯穿整行高，行紧排即视觉连续（无需整层画布）。
              SizedBox(
                width: 12,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Positioned(
                      top: 0,
                      bottom: 0,
                      child: Container(
                        width: 1.5,
                        color: scheme.outlineVariant,
                      ),
                    ),
                    ActivityColorDot(color, size: 8, ringWidth: 2),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              // 活动名 + 备注（弹性分配，超长各自省略）。
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      flex: 3,
                      child: Text(
                        entry.activityNameSnapshot,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: dark ? _lighter(color) : scheme.onSurface,
                        ),
                      ),
                    ),
                    if (entry.note.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        flex: 2,
                        child: Text(
                          entry.note,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (metrics.showCategory && categoryLabel != null) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 140),
                  child: Text(
                    categoryLabel!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 8),
              // 时长（定宽右对齐，tabular 数字不抖动）。
              SizedBox(
                width: 44,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: TnumText(
                    formatEntryDuration(duration),
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
              // 徽标（图标级；含义由 tooltip 承载）。列宽按实际徽标数量算——
              // 定宽在"自动 + 运行中"叠加时溢出（实机回归抓到的 8px 溢出）。
              if (unassigned || entry.isAuto || running) ...[
                const SizedBox(width: 6),
                SizedBox(
                  width: 14 *
                      ((unassigned ? 1 : 0) +
                          (entry.isAuto ? 1 : 0) +
                          (running ? 1 : 0)),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (unassigned)
                        _RowBadge(
                          tooltip: l10n.unassignedActivity,
                          icon: Icons.call_merge_rounded,
                          color: const Color(0xff71717a),
                        ),
                      if (entry.isAuto)
                        _RowBadge(
                          tooltip: l10n.tlAuto,
                          icon: Icons.auto_awesome_rounded,
                          color: const Color(0xff0ea5e9),
                        ),
                      if (running)
                        _RowBadge(
                          tooltip: l10n.tlRunningTag,
                          color: const Color(0xff6366f1),
                          pulsing: true,
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// 活动名用色：深色底用亮阶，浅色底保持正文色（避免低对比度彩色文字）。
  static Color _lighter(Color c) => Color.fromARGB(
    255,
    (c.r * 255.0 * 1.35).round().clamp(0, 255),
    (c.g * 255.0 * 1.35).round().clamp(0, 255),
    (c.b * 255.0 * 1.35).round().clamp(0, 255),
  );
}

/// 行内徽标（图标 12px 或呼吸圆点；紧凑行放不下文字胶囊）。
class _RowBadge extends StatelessWidget {
  const _RowBadge({
    required this.tooltip,
    required this.color,
    this.icon,
    this.pulsing = false,
  });

  final String tooltip;
  final Color color;
  final IconData? icon;
  final bool pulsing;

  @override
  Widget build(BuildContext context) {
    final child = icon != null
        ? Icon(icon, size: 12, color: color)
        : TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.3, end: 1),
            duration: const Duration(milliseconds: 900),
            builder: (context, o, _) => Opacity(
              opacity: o,
              child: Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              ),
            ),
          );
    return Tooltip(
      message: tooltip,
      child: Padding(
        padding: const EdgeInsets.only(left: 2),
        child: SizedBox(width: 12, height: 12, child: Center(child: child)),
      ),
    );
  }
}

/// 时间轴一行的布局规格（渲染与滚动定位共用同一份计算）。
///
/// 空闲行与条目行高不同，比例密度下条目行还随时长变化——"跳到现在"若按
/// 固定 36px × 行号估算会跳错位置，所以布局只在这里算一次。
class TlRowSpec {
  const TlRowSpec.entry({required this.entry, required this.height})
    : idleFrom = null,
      idleTo = null;

  const TlRowSpec.idle({
    required this.idleFrom,
    required this.idleTo,
    this.height = kTlIdleRowHeight,
  }) : entry = null;

  final TimeEntry? entry;
  final DateTime? idleFrom;
  final DateTime? idleTo;
  final double height;

  bool get isIdle => entry == null;
}

/// 行内时长（按渲染范围裁剪）。
///
/// 直接用 `entry.durationUntil(now)` 会把跨夜条目算成 8 小时、把历史范围里
/// 的未结束条目算成"到现在"——行上显示的时长必须与汇总同口径。
Duration tlEntryDurationInWindow(
  TimeEntry entry, {
  required DateTime windowStart,
  required DateTime windowEnd,
  required DateTime now,
}) => entry.durationInWindow(
  windowStart: windowStart,
  windowEnd: windowEnd,
  now: now,
);

/// 比例密度行高：按时长在 [kTlRowHeight, kTlRowHeightMax] 间线性映射
/// （4 小时封顶）。**不做真实坐标定位**——真实比例会把 4 小时条目拉成
/// 十几屏、短条目挤成 2px 线（Clockify 能那么做是因为它共享网格）。
///
/// [windowStart]/[windowEnd] 非空时按时长裁剪口径取高，与行内显示一致。
double tlRowHeightFor(
  TimeEntry entry,
  DateTime now,
  TlDensity density, {
  DateTime? windowStart,
  DateTime? windowEnd,
}) {
  if (density == TlDensity.compact) return kTlRowHeight;
  final duration = windowStart != null && windowEnd != null
      ? tlEntryDurationInWindow(
          entry,
          windowStart: windowStart,
          windowEnd: windowEnd,
          now: now,
        )
      : entry.durationUntil(now);
  final minutes = duration.inMinutes.clamp(0, 240);
  return kTlRowHeight + (kTlRowHeightMax - kTlRowHeight) * (minutes / 240);
}

/// 计算一段条目（已按 startAt 升序）的行布局：条目行之间插入 ≥ 阈值 的
/// 「无事项」行。
///
/// 口径（用户 2026-12-13 定稿）：**没有被条目覆盖的时间都算「无事项」**，
/// 包括首个条目前的清晨与末条之后的时段。因此 [windowStart]/[windowEnd]
/// 同时决定空档的两端边界：
/// - 单日视图传当日 0 点 → 现在（未来时间不算）；历史日传整天；
/// - 多日视图的每个日分组传该日边界，跨日断档自然被日界截断
///   （昨天 23:00 到今天 09:00 是隔夜，不是当天空档）。
///
/// 未传窗口时退化为"只画条目之间的空隙"（不补首尾）。
///
/// [dayBoundary] 是历史兼容参数，等价于把左界钳到日界；新调用方直接传
/// [windowStart] 即可。
/// [gapStart]/[gapEnd] 是「无事项」行的**绘制边界**（通常为当日 0 点 →
/// 现在），与 [windowStart]/[windowEnd]（时长裁剪窗口）分开：
/// 多日视图里每段只铺自己那一天，右界还要钳到 `now`——未来时间还没发生。
List<TlRowSpec> tlRowSpecs(
  List<TimeEntry> entries, {
  required DateTime now,
  required TlDensity density,
  required bool includeIdle,
  DateTime? dayBoundary,
  DateTime? windowStart,
  DateTime? windowEnd,
  DateTime? gapStart,
  DateTime? gapEnd,
}) {
  final rows = <TlRowSpec>[];
  final rawLeft = gapStart ?? windowStart ?? dayBoundary;
  final rawRight = gapEnd ?? windowEnd;
  // 未来日期（右界早于左界）：没有"已过去但无记录"的时间——把边界置空，
  // 补空档的两处都因边界为 null 自然跳过，效果等同"只画条目"。
  final hasWindow = rawLeft == null ||
      rawRight == null ||
      rawLeft.isBefore(rawRight);
  final leftBound = hasWindow ? rawLeft : null;
  final rightBound = hasWindow ? rawRight : null;

  void addGap(DateTime from, DateTime to) {
    final gap = to.difference(from);
    if (gap.inMinutes >= kTlIdleThresholdMinutes) {
      rows.add(TlRowSpec.idle(idleFrom: from, idleTo: to));
    }
  }

  DateTime? prevEnd;
  for (final entry in entries) {
    if (includeIdle) {
      // 首个条目前：只有给了窗口左界才补（否则"清晨"未知，不臆造）。
      final from = prevEnd == null ? leftBound : _laterOf(prevEnd, leftBound);
      if (from != null && entry.startAt.isAfter(from)) {
        addGap(from, entry.startAt);
      }
    }
    rows.add(
      TlRowSpec.entry(
        entry: entry,
        height: tlRowHeightFor(
          entry,
          now,
          density,
          windowStart: windowStart,
          windowEnd: windowEnd,
        ),
      ),
    );
    // 运行中条目没有结束时刻：其后不可能有"空闲"（时间还在走）。
    prevEnd = entry.endAt;
  }
  // 末条之后到窗口右界：运行中条目的 prevEnd 为 null，自然不补。
  if (includeIdle && rightBound != null) {
    final from = prevEnd == null ? leftBound : _laterOf(prevEnd, leftBound);
    if (from != null && rightBound.isAfter(from)) {
      addGap(from, rightBound);
    }
  }
  return rows;
}

/// 两个时刻取较晚者（[a] 非空、[b] 为空时返回 [a]）。
DateTime _laterOf(DateTime a, DateTime? b) =>
    b != null && b.isAfter(a) ? b : a;

/// 时间轴区段（sliver 组）：可选粘性日头 + 懒构建行列表（含空闲行）。
///
/// 单个 [SliverMainAxisGroup] 内 pin 日头，滚动时日头贴顶——多日跨度下
/// 永远知道当前在哪一天。日头可点击折叠整日（多日视图默认只展开锚点日）。
class TlTimelineSection extends StatelessWidget {
  const TlTimelineSection({
    super.key,
    required this.entries,
    required this.now,
    required this.unassignedActivityId,
    required this.metrics,
    required this.onEntryTap,
    this.day,
    this.categoryLabelOf,
    this.density = TlDensity.compact,
    this.collapsed = false,
    this.onToggleCollapsed,
    this.showIdle = false,
    this.windowStart,
    this.windowEnd,
    this.onIdleTap,
  });

  final List<TimeEntry> entries;
  final DateTime now;
  final String? unassignedActivityId;
  final TlRowMetrics metrics;
  final ValueChanged<TimeEntry> onEntryTap;

  /// 分组日（null = 单日视图，不显示日头）。
  final DateTime? day;

  final String? Function(TimeEntry entry)? categoryLabelOf;

  final TlDensity density;

  /// 整日折叠（仅多日视图有意义）。
  final bool collapsed;
  final VoidCallback? onToggleCollapsed;

  /// 显示空闲行（只显示，不可补记）。
  final bool showIdle;

  /// 时长裁剪窗口（行内时长、日头小计、比例行高共用）。
  ///
  /// 跨夜条目只计落在窗口内的部分；历史范围里的未结束条目只到窗口终点。
  final DateTime? windowStart;
  final DateTime? windowEnd;

  /// 点空闲行=用该区间预填新增对话框。
  ///
  /// **仅当日视图传入**：`add` 指令只接受 HH:MM（锚定今日），在历史日期上
  /// 点补记会把条目静默建到今天——所以过去/未来日期只显示空闲时长。
  final void Function(DateTime start, DateTime end)? onIdleTap;

  @override
  Widget build(BuildContext context) {
    final day = this.day;
    final l10n = AppLocalizations.of(context)!;
    // 「无事项」行的边界与**时长裁剪窗口**分开算：
    // - 多日视图每段只铺自己那一天（否则整段范围的空档会重复画在每一天）；
    // - 右界钳到 now（未来时间还没发生，不能算成"没有事项"）。
    final DateTime gapStart;
    final DateTime gapEnd;
    if (day != null) {
      gapStart = DateTime(day.year, day.month, day.day);
      final dayEnd = DateTime(day.year, day.month, day.day + 1);
      gapEnd = now.isBefore(dayEnd) ? now : dayEnd;
    } else {
      final rawStart = windowStart;
      final rawEnd = windowEnd;
      gapStart = rawStart ?? now;
      // 单日视图：窗口终点与 now 取较早者（历史日 = 整天，今天 = 到现在）。
      var end = rawEnd ?? now;
      if (now.isBefore(end)) end = now;
      gapEnd = end;
    }
    final specs = collapsed
        ? const <TlRowSpec>[]
        : tlRowSpecs(
            entries,
            now: now,
            density: density,
            includeIdle: showIdle,
            dayBoundary: day,
            windowStart: windowStart,
            windowEnd: windowEnd,
            gapStart: gapStart,
            gapEnd: gapEnd,
          );
    // 段内含秒级条目时整段用更宽的时段列，避免秒级文本被 ellipsis 截掉
    // 结束时刻；不含则保持紧凑列宽。
    final hasShort = entries.any(
      (e) => _durationOf(e).inSeconds < 60,
    );
    final rowMetrics = hasShort ? metrics.withSecondPrecision() : metrics;
    // 行高一致（紧凑密度 + 无空闲行）时走定高列表——它不需要对子项做布局
    // 就能拿到主轴尺寸；混合高度只能让子项自定高（SliverList.builder）。
    final uniform =
        specs.isEmpty || specs.every((s) => s.height == specs.first.height);
    return SliverMainAxisGroup(
      slivers: [
        if (day != null)
          _DayHeaderSliver(
            day: day,
            entries: entries,
            now: now,
            windowStart: windowStart,
            windowEnd: windowEnd,
            collapsed: collapsed,
            onToggle: onToggleCollapsed,
          ),
        if (uniform)
          SliverFixedExtentList(
            itemExtent: specs.isEmpty ? kTlRowHeight : specs.first.height,
            delegate: SliverChildBuilderDelegate(
              (context, index) =>
                  _buildRow(context, specs[index], l10n, rowMetrics),
              childCount: specs.length,
            ),
          )
        else
          SliverList.builder(
            itemCount: specs.length,
            itemBuilder: (context, index) =>
                _buildRow(context, specs[index], l10n, rowMetrics),
          ),
      ],
    );
  }

  /// 条目在本段窗口内的时长（决定是否用秒级显示）。
  Duration _durationOf(TimeEntry e) {
    final wStart = windowStart;
    final wEnd = windowEnd;
    return wStart != null && wEnd != null
        ? e.durationInWindow(windowStart: wStart, windowEnd: wEnd, now: now)
        : e.durationUntil(now);
  }

  Widget _buildRow(
    BuildContext context,
    TlRowSpec spec,
    AppLocalizations l10n,
    TlRowMetrics rowMetrics,
  ) {
    final entry = spec.entry;
    if (entry == null) {
      final from = spec.idleFrom!;
      final to = spec.idleTo!;
      final onTap = onIdleTap;
      return _IdleRow(
        // 「无事项」而不是「空闲」：这段时间根本没有记录，不是"漏记的空闲"。
        label: l10n.tlUncoveredGap(formatDurationCompact(to.difference(from))),
        // 无补记入口时只显示时长（历史/未来日期）。
        fillLabel: onTap == null ? null : l10n.tlIdleFill,
        onFill: onTap == null ? null : () => onTap(from, to),
      );
    }
    return TlTimelineRow(
      key: ValueKey(entry.id),
      entry: entry,
      now: now,
      unassigned: entry.activityId == unassignedActivityId,
      metrics: rowMetrics,
      categoryLabel: categoryLabelOf?.call(entry),
      onTap: () => onEntryTap(entry),
      height: spec.height,
      windowStart: windowStart,
      windowEnd: windowEnd,
    );
  }
}

/// 无事项行（24px）：`━━ 无事项 15 分钟 ━━ ＋ 补记 ━━`。
///
/// 把"没有记录的时间"显式画出来：时间轴视觉连续、一眼看出漏记多少，
/// 点"补记"直接用该区间预填新增对话框。
///
/// **带底色与色条**（与饼图/柱图的「无事项」灰 `uncoveredTimeColor` 同一
/// 色系）：此前只有一条细分割线，扫视时间轴时这一段与条目行无法区分；
/// 现在整行铺一层淡灰底 + 左侧色条，形状上就是"一段时间"而不是"一条分隔线"。
class _IdleRow extends StatelessWidget {
  const _IdleRow({
    required this.label,
    required this.fillLabel,
    required this.onFill,
  });

  final String label;

  /// null = 不可补记（历史/未来日期只显示空闲时长）。
  final String? fillLabel;
  final VoidCallback? onFill;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    // 「无事项」色（与饼图/柱图同源）：深色主题下提亮一档，否则灰底在暗色
    // 卡片上几乎不可见。
    final uncovered = Color(AppConstants.uncoveredTimeColor);
    // 深色主题下淡灰底几乎不可见（暗底上 10% 白灰≈背景），提浓到 0.24；
    // 浅色主题保持 0.28——足够区分但不会抢过条目行。
    final rowTint = dark
        ? uncovered.withValues(alpha: 0.24)
        : uncovered.withValues(alpha: 0.28);
    final barColor = dark
        ? Color.lerp(uncovered, Colors.white, 0.35)!
        : uncovered;
    final textColor = dark ? const Color(0xffa1a1aa) : const Color(0xff52525b);

    final fill = fillLabel;
    final tap = onFill;
    return InkWell(
      onTap: tap,
      child: Container(
        height: kTlIdleRowHeight,
        // 整行淡灰底：让空档在时间轴上成为一段"可扫视的区域"而不是一条线。
        decoration: BoxDecoration(
          color: rowTint,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(
          children: [
            // 左侧色轨：贯穿整行高、与条目行的色轨同位同宽——空档在视觉上
            // 是时间轴的一段，而不是夹在行间的一条分隔线。
            Container(width: 3, color: barColor),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(fontSize: 10.5, color: textColor),
            ),
            if (fill != null) ...[
              const SizedBox(width: 8),
              Icon(Icons.add_rounded, size: 11, color: scheme.primary),
              Text(
                fill,
                style: TextStyle(fontSize: 10.5, color: scheme.primary),
              ),
            ],
            const SizedBox(width: 8),
            Expanded(
              child: Divider(
                height: 1,
                thickness: 1,
                color: barColor.withValues(alpha: dark ? 0.5 : 0.75),
              ),
            ),
            const SizedBox(width: 6),
          ],
        ),
      ),
    );
  }
}

/// 粘性日头：日期 · N 条 · 小计（可点折叠整日）。
class _DayHeaderSliver extends StatelessWidget {
  const _DayHeaderSliver({
    required this.day,
    required this.entries,
    required this.now,
    this.windowStart,
    this.windowEnd,
    this.collapsed = false,
    this.onToggle,
  });

  final DateTime day;
  final List<TimeEntry> entries;
  final DateTime now;
  final DateTime? windowStart;
  final DateTime? windowEnd;
  final bool collapsed;
  final VoidCallback? onToggle;

  static const double _height = 34;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final label = DateFormat.MMMEd(locale).format(day);
    // 小计按日裁剪：跨夜条目只计当日部分，未结束条目只到当日 24:00（或
    // 传入的窗口终点），与行内时长/汇总带同口径。
    final wStart = windowStart ?? day;
    final wEnd = windowEnd ?? DateTime(day.year, day.month, day.day + 1);
    var sum = Duration.zero;
    for (final e in entries) {
      sum += e.durationInWindow(
        windowStart: wStart,
        windowEnd: wEnd,
        now: now,
      );
    }
    final toggle = onToggle;
    return SliverPersistentHeader(
      pinned: true,
      delegate: _DayHeaderDelegate(
        height: _height,
        child: Material(
          color: scheme.surface,
          child: InkWell(
            // Key 供测试定位（sliver 本身不是 RenderBox，无法直接 tap）。
            key: ValueKey('tl-day-header-${day.toIso8601String()}'),
            onTap: toggle,
            child: SizedBox(
              height: _height,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    if (toggle != null) ...[
                      Icon(
                        collapsed
                            ? Icons.chevron_right_rounded
                            : Icons.expand_more_rounded,
                        size: 16,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 2),
                    ],
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      l10n.tlEntriesCount(entries.length),
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const Spacer(),
                    TnumText(
                      formatHm(sum),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DayHeaderDelegate extends SliverPersistentHeaderDelegate {
  _DayHeaderDelegate({required this.height, required this.child});

  final double height;
  final Widget child;

  @override
  double get minExtent => height;

  @override
  double get maxExtent => height;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => child;

  @override
  bool shouldRebuild(covariant _DayHeaderDelegate oldDelegate) =>
      oldDelegate.child != child || oldDelegate.height != height;
}

/// 概览条（原"比例条"tab 压缩版）：24h 比例色块 + 现在线，块可点开编辑。
///
/// 去掉了刻度文字 / 缩放 / 分段控件——它们只服务可视化，而可视化如今由
/// 唯一主视图（竖向时间轴）承担，此条仅做"一天形状"的全局导航。
class TlOverviewStrip extends StatelessWidget {
  const TlOverviewStrip({
    super.key,
    required this.entries,
    required this.unassignedActivityId,
    required this.dayStart,
    required this.now,
    required this.onEntryTap,
  });

  final List<TimeEntry> entries;
  final String? unassignedActivityId;

  /// 查看的日期（零点）——概览条是"该日 24h"坐标，不能用当前时钟推，
  /// 否则翻看历史日期时全部色块落到 0 点之前被钳成一条。
  final DateTime dayStart;

  final DateTime now;
  final ValueChanged<TimeEntry> onEntryTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final totalMin = 24 * 60.0;
    final isToday = DateTime(now.year, now.month, now.day) == dayStart;
    // 已过去的时间终点：未来时段还没发生，不能画成"无事项"（否则今天
    // 一眼看去下午全是灰块）。历史日为整天。
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
    final elapsedEnd = now.isBefore(dayStart)
        ? dayStart
        : (now.isBefore(dayEnd) ? now : dayEnd);
    // 「无事项」块色（与时间轴行/饼图/柱图同源）。
    //
    // 条底色是 surfaceContainerHighest 40%，与 uncoveredTimeColor 本身都
    // 是浅灰——直接叠上去几乎看不出差别（实机截图核对后确认）。故向
    // 中性深灰偏移一档：浅色主题落在 #b9b9c0 附近、深色主题用 #52525b。
    final uncovered = Color(AppConstants.uncoveredTimeColor);
    final uncoveredFill = dark
        ? Color.lerp(uncovered, const Color(0xff3f3f46), 0.45)!
        : Color.lerp(uncovered, const Color(0xff71717a), 0.35)!;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        double dxOf(DateTime t) {
          final m = t.difference(dayStart).inMinutes.clamp(0, 24 * 60);
          return m / totalMin * width;
        }

        // 未覆盖区间（条内按分钟坐标换算成色块）。阈值与时间轴行一致：
        // 更短的接缝不画，避免相邻条目之间出现一条条灰缝。
        final gaps = uncoveredIntervals(
          [for (final e in entries) (e.startAt, e.endAt ?? now)],
          windowStart: dayStart,
          windowEnd: dayEnd,
          effectiveEnd: elapsedEnd,
        );

        return SizedBox(
          height: kTlStripHeight,
          child: Stack(
            children: [
              Positioned.fill(
                child: Container(
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.4,
                    ),
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
              ),
              // 「无事项」块画在条目色块**之下**：条目块不透明且覆盖其上，
              // 两者不会互相遮挡；只在真正没有记录的时间段露出灰块。
              for (final gap in gaps)
                if (gap.to.difference(gap.from).inMinutes >=
                    kTlIdleThresholdMinutes)
                  Positioned(
                    left: dxOf(gap.from),
                    top: 3,
                    width: (dxOf(gap.to) - dxOf(gap.from)).clamp(2.0, width),
                    height: kTlStripHeight - 6,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: uncoveredFill,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
              for (final e in entries)
                () {
                  final left = dxOf(e.startAt);
                  final right = dxOf(e.endAt ?? now);
                  final w = (right - left).clamp(2.0, width);
                  final color = e.activityId == unassignedActivityId
                      ? const Color(0xffa1a1aa)
                      : Color(e.activityColorSnapshot ?? 0xff10b981);
                  return Positioned(
                    left: left,
                    top: 3,
                    width: w,
                    height: kTlStripHeight - 6,
                    child: GestureDetector(
                      onTap: () => onEntryTap(e),
                      child: Container(
                        decoration: BoxDecoration(
                          color: color,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                  );
                }(),
              // 现在线：仅当查看的是今天才有意义（历史/未来日不显示，
              // 否则会画在 0 点或 24 点边界上，读作"这一天结束了"）。
              if (isToday)
                Positioned(
                  left: (dxOf(now) - 0.75).clamp(0.0, width - 1.5),
                  top: 0,
                  bottom: 0,
                  child: Container(
                    width: 1.5,
                    color: const Color(0xfff43f5e),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// 日志视图行：类型徽标 + 时间 + 消息 + 设备名。
class TlLogRow extends StatelessWidget {
  const TlLogRow({
    super.key,
    required this.typeLabel,
    required this.typeColor,
    required this.occurredAt,
    required this.message,
    required this.deviceId,
  });

  final String typeLabel;
  final Color typeColor;
  final DateTime occurredAt;
  final String message;
  final String deviceId;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: typeColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              typeLabel,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: typeColor,
              ),
            ),
          ),
          const SizedBox(width: 10),
          TnumText(
            // 用当前 locale（硬编码 'zh' 会让英文环境仍是中文日期顺序）。
            DateFormat(
              'MM-dd HH:mm',
              Localizations.localeOf(context).toLanguageTag(),
            ).format(occurredAt),
            style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          const SizedBox(width: 8),
          // 设备名可能任意长：Flexible + ellipsis 防顶出行尾。
          Flexible(
            child: Text(
              deviceId,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}
