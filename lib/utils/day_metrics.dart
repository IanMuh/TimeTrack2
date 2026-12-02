import '../viewmodels/time_entry.dart';

/// 单日指标口径（统一计算：今日页 4 指标 / 计时页焦点统计共用——批次 3 收口）。
///
/// 口径定义（与 StatsStore 的范围裁剪语义一致）：
/// - 条目时长：跨 0 点起点钳制到当日零点、运行中截至 [now]；
/// - 总时长 = 当日全部条目时长之和（含未分配）；
/// - 会话数 = 当日条目数（运行中计 1 条）；
/// - 专注 = 非未分配活动条目时长；休息 = 未分配活动条目时长；
/// - 未分配判定由调用方传入 [unassignedActivityId]（单例 id）。
class DayMetrics {
  const DayMetrics({
    required this.total,
    required this.sessions,
    required this.focus,
    required this.rest,
  });

  final Duration total;
  final int sessions;
  final Duration focus;
  final Duration rest;
}

/// H:MM 短格式（今日累计/卡片角标共用，如 10:42）。
String formatHm(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  return '$h:${m.toString().padLeft(2, '0')}';
}

/// 时间轴行内时长：不足 1 分钟显示秒（`12s`），否则退回 [formatHm]。
///
/// 快速连续切换活动会产生大量 1–2 秒条目，按分钟显示会全部塌成 `0:00`
/// 并在起止时刻栏显示成同一分钟——行与行之间无法区分。
String formatEntryDuration(Duration d) {
  if (d.inSeconds < 60) return '${d.inSeconds}s';
  return formatHm(d);
}

/// 计算单日指标（纯函数：数据快照 + 日边界 + 未分配 id）。
///
/// **[dayStart, dayEnd) 双向裁剪**：条目跨到次日（12-01 22:00 → 12-02 03:00）
/// 时当日只计到 24:00；运行中条目看历史日时也只计到当日 24:00，不能按
/// "到现在"算（否则一条隔天未结束的条目会让历史日的总时长凭空多出十几
/// 小时）。[dayEnd] 为 null 时按"只看 [dayStart] 起、不设上界"处理——仅
/// 兼容不需要日界的调用方，页面统计应显式传当日 24:00。
DayMetrics computeDayMetrics(
  List<TimeEntry> entries, {
  required DateTime dayStart,
  DateTime? dayEnd,
  required DateTime now,
  String? unassignedActivityId,
}) {
  var total = Duration.zero;
  var focus = Duration.zero;
  var rest = Duration.zero;
  for (final e in entries) {
    final start = e.startAt.isBefore(dayStart) ? dayStart : e.startAt;
    var end = e.endAt ?? now;
    if (dayEnd != null && end.isAfter(dayEnd)) end = dayEnd;
    final d = end.isAfter(start) ? end.difference(start) : Duration.zero;
    total += d;
    if (e.activityId == unassignedActivityId) {
      rest += d;
    } else {
      focus += d;
    }
  }
  return DayMetrics(
    total: total,
    sessions: entries.length,
    focus: focus,
    rest: rest,
  );
}
