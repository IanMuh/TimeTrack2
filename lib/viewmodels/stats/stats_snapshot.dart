/// 统计聚合结果（纯类型）：指定范围 + 选择树选中集 + 有效时刻的不可变视图。
///
/// 缓存/失效语义由 `statsProvider` + family 键取代。
library;

import 'stats_models.dart';

/// 列表按元素顺序比较。
///
/// **本地实现而非 Flutter 的 listEquals**：本文件（与 stats_models.dart）声明
/// "纯类型、零 Flutter 依赖"，且被 data 层 repository 引用——引入 foundation
/// 会把 Flutter 依赖带进数据层，也会影响在纯 Dart 测试中复用这些类型。
bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 集合按元素比较（Set 的顺序不参与语义）。
bool _setEquals<T>(Set<T> a, Set<T> b) =>
    a.length == b.length && a.containsAll(b);

/// 堆叠柱图单段（一个事项在一天内的时长）。
class StatsBarSegment {
  const StatsBarSegment({
    required this.label,
    required this.color,
    required this.duration,
    this.isOthers = false,
    this.isUncovered = false,
  });

  final String label;
  final int color;
  final Duration duration;

  /// true = 超出 top N 后合成的「其他」段（不是真实事项）。
  ///
  /// UI 必须按此标记判断，不能比较 [label] 文案：文案随语言变化，且用户
  /// 真的可能有一个叫「其他」的事项。
  final bool isOthers;

  /// true = 「无事项」段（这段时长没有任何条目覆盖）。
  ///
  /// 与 [isOthers] 一样按标记而非文案判定——它可以在图表上单独隐藏。
  final bool isUncovered;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StatsBarSegment &&
          label == other.label &&
          color == other.color &&
          duration == other.duration &&
          isOthers == other.isOthers &&
          isUncovered == other.isUncovered;

  @override
  int get hashCode =>
      Object.hash(label, color, duration, isOthers, isUncovered);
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

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StatsBarDay &&
          day == other.day &&
          total == other.total &&
          _listEquals(segments, other.segments);

  @override
  int get hashCode =>
      Object.hash(day, total, Object.hashAll(segments));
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
    this.uncoveredDuration = Duration.zero,
  });

  final DateTime start;
  final DateTime end;

  /// 占比图分组行（混合粒度：选中事项单独成组，未单独选中的归入其分类）。
  final List<StatsGroupRow> rows;

  /// 按日堆叠柱图数据（日升序，仅含有内容的日）。
  final List<StatsBarDay> barDays;

  /// 范围内全部条目裁剪后的总时长。
  final Duration totalDuration;

  /// 范围内**没有任何条目覆盖**的时长（含范围首尾空白，已按未到来的
  /// 时间裁剪）。它与 [totalDuration] 互补：两者之和 = 已过去的时间窗口。
  ///
  /// 树/饼图/柱图把这段作为「无事项」一块参与占比；**页头总计仍是
  /// [totalDuration]**（用户要的是"记录了多久"，不是"范围有多长"）。
  final Duration uncoveredDuration;

  /// 计算时范围内是否存在运行中条目（endAt == null）——存在时该快照
  /// 时间敏感（随时钟增长），调用方须传 effectiveNow 重算。
  final bool containsRunningEntry;

  /// 计算时生效的选择树选中集合（空集 = 全选语义下的默认分组）。
  final Set<String> selectedNodes;

  /// 计算时是否计入自动条目。
  final bool includeAuto;

  /// **值相等（r 修复）**：快照是 UI/缓存的值对象。缺 `==` 时 `statsProvider`
  /// 重算出的数值相同实例也不同——`FutureProvider` 的相等性去重与依赖
  /// `select` 的 widget 优化都失效（每次重算都全量重建）。
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StatsSnapshot &&
          start == other.start &&
          end == other.end &&
          totalDuration == other.totalDuration &&
          uncoveredDuration == other.uncoveredDuration &&
          containsRunningEntry == other.containsRunningEntry &&
          includeAuto == other.includeAuto &&
          _listEquals(rows, other.rows) &&
          _listEquals(barDays, other.barDays) &&
          _setEquals(selectedNodes, other.selectedNodes);

  @override
  int get hashCode => Object.hash(
        start,
        end,
        totalDuration,
        uncoveredDuration,
        containsRunningEntry,
        includeAuto,
        Object.hashAll(rows),
        Object.hashAll(barDays),
        Object.hashAllUnordered(selectedNodes),
      );
}
