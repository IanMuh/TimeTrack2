import '../viewmodels/profile_settings.dart';
import '../viewmodels/time_entry.dart';

/// 单日指标口径（统一计算：今日页指标 / 计时页焦点统计共用——批次 3 收口）。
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
  // 负值钳到 0：负 Duration 的 inHours/remainder 向零截断会得到 `-1:-5`。
  final safe = d.isNegative ? Duration.zero : d;
  final h = safe.inHours;
  final m = safe.inMinutes.remainder(60);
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

/// 一条常驻指标的求值结果。
///
/// [resolved] = false 表示目标（分类/活动）已不存在——卡片显示占位而非消失：
/// 用户显式配置的指标不能因为数据被删就静默不见（跨设备同步后目标 id
/// 不存在是常见情形）。
class MetricValue {
  const MetricValue({
    required this.metric,
    required this.resolved,
    this.duration = Duration.zero,
    this.count = 0,
  });

  final PinnedMetric metric;
  final bool resolved;
  final Duration duration;

  /// 仅 `activityCount` 有意义。
  final int count;
}

/// 计算常驻指标（纯函数；**不受分类筛选影响**，始终按全天口径）。
///
/// 分类指标的归属查询由调用方注入 [categoryIdsOfActivity]（活动 id → 其全部
/// 分类 id，含主/副分类），分类自身的层级范围由 [descendantsOf] 给出
/// （分类 id → 其全部子孙分类 id，不含自身）。分类/活动是否仍存在由
/// [knownCategoryIds] / [knownActivityIds] 判定——已删除的配置显示占位。
List<MetricValue> computePinnedMetrics(
  List<TimeEntry> entries, {
  required DateTime dayStart,
  required DateTime now,
  required List<PinnedMetric> pinned,
  required Set<String> Function(String activityId) categoryIdsOfActivity,
  required Set<String> Function(String categoryId) descendantsOf,
  required Set<String> knownCategoryIds,
  required Set<String> knownActivityIds,
  String? unassignedActivityId,
}) {
  // 单次遍历先把每条记录的时长按活动聚合，避免每个指标重复扫描条目。
  // 与 computeDayMetrics 同口径：**[dayStart, dayEnd) 双向裁剪**——跨夜条目
  // 只计当日部分，运行中条目看历史日时不会按"到现在"虚增（7bb5889）。
  final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
  final durations = <String, Duration>{};
  var total = Duration.zero;
  var rest = Duration.zero;
  for (final e in entries) {
    final start = e.startAt.isBefore(dayStart) ? dayStart : e.startAt;
    var end = e.endAt ?? now;
    if (end.isAfter(dayEnd)) end = dayEnd;
    final d = end.isAfter(start) ? end.difference(start) : Duration.zero;
    if (d == Duration.zero) continue;
    total += d;
    durations[e.activityId] = (durations[e.activityId] ?? Duration.zero) + d;
    if (e.activityId == unassignedActivityId) rest += d;
  }

  /// 分类指标的范围（分类自身 + 全部子孙）；目标不存在时返回 null。
  Set<String>? scopeOf(String? categoryId) {
    if (categoryId == null || !knownCategoryIds.contains(categoryId)) {
      return null;
    }
    return {categoryId, ...descendantsOf(categoryId)};
  }

  final out = <MetricValue>[];
  for (final metric in pinned) {
    switch (metric.kind) {
      case MetricKind.activityCount:
        out.add(
          MetricValue(
            metric: metric,
            resolved: true,
            count: durations.length,
          ),
        );
      case MetricKind.totalDuration:
        out.add(MetricValue(metric: metric, resolved: true, duration: total));
      case MetricKind.restDuration:
        out.add(MetricValue(metric: metric, resolved: true, duration: rest));
      case MetricKind.activityDuration:
        final id = metric.targetId;
        // 存在性按"活动仍在库中"判定：仍在库但当日无记录 = 0（正常），
        // 已删除 = 未解析（显示占位）。
        final exists = id != null && knownActivityIds.contains(id);
        out.add(
          MetricValue(
            metric: metric,
            resolved: exists,
            duration: exists ? (durations[id] ?? Duration.zero) : Duration.zero,
          ),
        );
      case MetricKind.categoryDuration:
        final scope = scopeOf(metric.targetId);
        if (scope == null) {
          out.add(
            MetricValue(
              metric: metric,
              resolved: false,
              duration: Duration.zero,
            ),
          );
          continue;
        }
        var sum = Duration.zero;
        for (final entry in durations.entries) {
          // 活动命中该分类范围内任一分类（含子孙）即计入。
          if (categoryIdsOfActivity(entry.key).any(scope.contains)) {
            sum += entry.value;
          }
        }
        out.add(MetricValue(metric: metric, resolved: true, duration: sum));
    }
  }
  return out;
}
