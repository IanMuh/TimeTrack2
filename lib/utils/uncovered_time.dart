/// 「无事项」时段计算（纯函数，零 Flutter 依赖）。
///
/// 口径：一段时间窗口内**没有被任何时间条目覆盖**的部分都算「无事项」，
/// 包括窗口开头到首条之前、末条之后到窗口结束、以及条目之间的空隙。
///
/// 终点裁剪（重要）：[effectiveEnd] 之后的时间还没发生，不能算成"没有事项"
/// ——否则「本周」范围会把未来几天全算成空档。
library;

/// 一个未被覆盖的时间区间（半开区间 `[from, to)`）。
typedef UncoveredInterval = ({DateTime from, DateTime to});

/// 当日零点（用日历日推算，不用固定 24h——DST 切换日会偏移一小时）。
DateTime uncoveredDayStart(DateTime t) => DateTime(t.year, t.month, t.day);

/// [day] 这一天"已经发生"的终点：今天截到 [now]，过去整天，未来为零长度。
///
/// 返回值可能早于 [day]（未来日期），[uncoveredIntervals] 的窗口校验会自然
/// 得到空结果。
DateTime uncoveredDayEnd(DateTime day, DateTime now) {
  final start = uncoveredDayStart(day);
  final end = DateTime(start.year, start.month, start.day + 1);
  if (now.isBefore(start)) return start;
  return now.isBefore(end) ? now : end;
}

/// 合并 [intervals] 并返回 `[windowStart, windowEnd)` 内未覆盖的区间。
///
/// [intervals] 可以乱序、重叠；先夹到窗口内再线性合并。
/// [effectiveEnd] 非空时把窗口终点收窄到它（未来时间不计空档）。
List<UncoveredInterval> uncoveredIntervals(
  List<(DateTime, DateTime)> intervals, {
  required DateTime windowStart,
  required DateTime windowEnd,
  DateTime? effectiveEnd,
}) {
  var end = windowEnd;
  if (effectiveEnd != null && effectiveEnd.isBefore(end)) end = effectiveEnd;
  if (!windowStart.isBefore(end)) return const [];

  final clipped = <(DateTime, DateTime)>[];
  for (final (rawFrom, rawTo) in intervals) {
    final from = rawFrom.isBefore(windowStart) ? windowStart : rawFrom;
    final to = rawTo.isAfter(end) ? end : rawTo;
    if (to.isAfter(from)) clipped.add((from, to));
  }
  clipped.sort((a, b) => a.$1.compareTo(b.$1));

  final out = <UncoveredInterval>[];
  var cursor = windowStart;
  for (final (from, to) in clipped) {
    if (from.isAfter(cursor)) out.add((from: cursor, to: from));
    if (to.isAfter(cursor)) cursor = to;
    if (!cursor.isBefore(end)) break;
  }
  if (cursor.isBefore(end)) out.add((from: cursor, to: end));
  return out;
}

/// `[windowStart, windowEnd)` 内未被覆盖的总时长。
Duration uncoveredDuration(
  List<(DateTime, DateTime)> intervals, {
  required DateTime windowStart,
  required DateTime windowEnd,
  DateTime? effectiveEnd,
}) {
  var total = Duration.zero;
  for (final gap in uncoveredIntervals(
    intervals,
    windowStart: windowStart,
    windowEnd: windowEnd,
    effectiveEnd: effectiveEnd,
  )) {
    total += gap.to.difference(gap.from);
  }
  return total;
}
