/// 统计聚合结果（纯类型）：指定范围 + 选择树选中集 + 有效时刻的不可变视图。
///
/// 缓存/失效语义由 `statsProvider` + family 键取代。
library;

import 'stats_models.dart';

/// 堆叠柱图单段（一个事项在一天内的时长）。
class StatsBarSegment {
  const StatsBarSegment({
    required this.label,
    required this.color,
    required this.duration,
    this.isOthers = false,
  });

  final String label;
  final int color;
  final Duration duration;

  /// true = 超出 top N 后合成的「其他」段（不是真实事项）。
  ///
  /// UI 必须按此标记判断，不能比较 [label] 文案：文案随语言变化，且用户
  /// 真的可能有一个叫「其他」的事项。
  final bool isOthers;
}

/// 堆叠柱图单日数据：当天各事项时长（已按贡献降序、超出 top N 合并为「其他」）。
class StatsBarDay {
  const StatsBarDay({
    required this.day,
    required this.segments,
    required this.total,
  });

  /// 当日零点（本地时区）。
  final DateTime day;
  final List<StatsBarSegment> segments;
  final Duration total;
}

class StatsSnapshot {
  const StatsSnapshot({
    required this.start,
    required this.end,
    required this.rows,
    required this.barDays,
    required this.totalDuration,
    required this.containsRunningEntry,
    required this.selectedNodes,
    this.includeAuto = false,
  });

  final DateTime start;
  final DateTime end;

  /// 占比图分组行（混合粒度：选中事项单独成组，未单独选中的归入其分类）。
  final List<StatsGroupRow> rows;

  /// 按日堆叠柱图数据（日升序，仅含有内容的日）。
  final List<StatsBarDay> barDays;

  /// 范围内全部条目裁剪后的总时长。
  final Duration totalDuration;

  /// 计算时范围内是否存在运行中条目（endAt == null）——存在时该快照
  /// 时间敏感（随时钟增长），调用方须传 effectiveNow 重算。
  final bool containsRunningEntry;

  /// 计算时生效的选择树选中集合（空集 = 全选语义下的默认分组）。
  final Set<String> selectedNodes;

  /// 计算时是否计入自动条目。
  final bool includeAuto;
}
