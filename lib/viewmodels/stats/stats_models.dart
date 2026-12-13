/// 统计聚合类型（纯类型，零 Flutter 依赖）。
///
/// 统计口径由「分类与事项」选择树决定（与今日页同一套语义）：
/// 选中事项 → 该事项单独成组；只选中其所属分类 → 归入该分类组。
/// 因此聚合结果不是「一种维度贯穿全表」，而是混合粒度（见 [StatsGroupRow]）。
library;

/// 负时长归一化：release 下 [StatsEntrySlice] 的 assert 被移除，此处兜底——
/// 任何负时长统一归为 0，避免损坏数据被误计入。
Duration normalizeNonNegativeDuration(Duration duration) {
  return duration < Duration.zero ? Duration.zero : duration;
}

/// 统计分组行（占比图/明细的一行，混合粒度）。
///
/// [id] 即选择树节点键：`cat:<分类id>` / `act:<活动id>` / `unassigned`
/// （见 `viewmodels/selection_tree.dart` 的键约定）。
class StatsGroupRow {
  StatsGroupRow({
    required this.id,
    required this.label,
    required this.totalDuration,
    required this.count,
    required this.color,
  });

  final String id;

  /// 展示标签（分类名或事项名）。
  final String label;
  final Duration totalDuration;

  /// 归入该组的条目条数。
  final int count;
  final int color;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StatsGroupRow &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          // **比较全部展示字段（r 修复）**：只比 id 会让 label/totalDuration
          // 变化时被判定为"相等"——provider 的相等性去重与 select 优化会漏掉
          // 真实的数值更新（UI 不刷新）。
          label == other.label &&
          totalDuration == other.totalDuration &&
          count == other.count &&
          color == other.color;

  @override
  int get hashCode => Object.hash(id, label, totalDuration, count, color);

  StatsGroupRow copyWith({
    String? id,
    String? label,
    Duration? totalDuration,
    int? count,
    int? color,
  }) {
    return StatsGroupRow(
      id: id ?? this.id,
      label: label ?? this.label,
      totalDuration: totalDuration ?? this.totalDuration,
      count: count ?? this.count,
      color: color ?? this.color,
    );
  }
}

/// 统计计算输入：单条时间条目切出的片段。
///
/// 值相等：按全部字段比较（切片是统计聚合的输入单元，语义上应可判定"同一条"）。
class StatsEntrySlice {
  StatsEntrySlice({
    required this.activityId,
    required this.activityLabel,
    required this.activityColor,
    required this.primaryCategoryId,
    required this.primaryCategoryLabel,
    required this.primaryCategoryColor,
    Set<String> linkedCategoryIds = const {},
    List<String> categoryAncestorIds = const [],
    required this.startAt,
    required Duration duration,
  })  : assert(
          (primaryCategoryId == null &&
                  primaryCategoryLabel == null &&
                  primaryCategoryColor == null) ||
              (primaryCategoryId != null &&
                  primaryCategoryLabel != null &&
                  primaryCategoryColor != null),
          'primaryCategory 的 id/label/color 必须同时存在或同时为 null',
        ),
        assert(
          primaryCategoryId == null || categoryAncestorIds.isNotEmpty,
          '有主分类时 categoryAncestorIds 不能为空',
        ),
        assert(
          primaryCategoryId != null || categoryAncestorIds.isEmpty,
          '无主分类时 categoryAncestorIds 必须为空',
        ),
        assert(
          primaryCategoryId == null ||
              categoryAncestorIds.last == primaryCategoryId,
          '有主分类时 categoryAncestorIds 末尾必须是主分类自身（含自身约定）',
        ),
        assert(duration >= Duration.zero, 'duration 必须非负（debug 快速失败）'),
        linkedCategoryIds = Set.unmodifiable(linkedCategoryIds),
        categoryAncestorIds = List.unmodifiable(categoryAncestorIds),
        // 生产环境防御：负时长一律归一为 0（assert 在 release 被移除，此处兜底）。
        duration = normalizeNonNegativeDuration(duration);

  final String activityId;
  final String activityLabel;
  final int activityColor;
  final String? primaryCategoryId;
  final String? primaryCategoryLabel;
  final int? primaryCategoryColor;
  final Set<String> linkedCategoryIds;

  /// 主分类的祖先链 id，**含自身**（根 → … → 自身，如 `['root', 'c1']`）；
  /// 有主分类时非空（根分类传 `[自身id]`），无主分类时空。
  final List<String> categoryAncestorIds;

  /// 切片起点（已裁剪到统计范围）：按日堆叠柱图据此归日。
  final DateTime startAt;

  final Duration duration;

  /// 所属根分类 id（祖先链首元素）；无主分类为 null。
  String? get rootCategoryId =>
      categoryAncestorIds.isEmpty ? null : categoryAncestorIds.first;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StatsEntrySlice &&
          runtimeType == other.runtimeType &&
          activityId == other.activityId &&
          activityLabel == other.activityLabel &&
          activityColor == other.activityColor &&
          primaryCategoryId == other.primaryCategoryId &&
          primaryCategoryLabel == other.primaryCategoryLabel &&
          primaryCategoryColor == other.primaryCategoryColor &&
          _setEquals(linkedCategoryIds, other.linkedCategoryIds) &&
          _listEquals(categoryAncestorIds, other.categoryAncestorIds) &&
          startAt == other.startAt &&
          duration == other.duration;

  @override
  int get hashCode => Object.hash(
        activityId,
        activityLabel,
        activityColor,
        primaryCategoryId,
        primaryCategoryLabel,
        primaryCategoryColor,
        startAt,
        duration,
        Object.hashAllUnordered(linkedCategoryIds),
        Object.hashAll(categoryAncestorIds),
      );

  static bool _setEquals(Set<String> first, Set<String> second) {
    if (first.length != second.length) return false;
    return first.containsAll(second);
  }

  static bool _listEquals(List<String> first, List<String> second) {
    if (first.length != second.length) return false;
    for (var i = 0; i < first.length; i++) {
      if (first[i] != second[i]) return false;
    }
    return true;
  }
}
