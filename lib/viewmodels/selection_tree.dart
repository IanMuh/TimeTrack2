/// 「分类 → 事项」选择树节点（纯类型，零 Flutter 依赖）。
///
/// 今日页与统计页共用同一套节点语义与键格式：
/// - 根节点（分类）：键 `cat:<分类id>`，[activityId] 为 null，[children] 为直属事项；
/// - 叶节点（事项）：键 `act:<活动id>`，[activityId] 非空；
/// - 无分类记录归入 `unassigned` 根节点。
///
/// 键格式是选中集合的唯一契约——数据层切片与页面筛选都按它判定粒度。
library;

/// 未分配根节点的键（无主分类的条目归入此节点）。
const String selectionUnassignedKey = 'unassigned';

/// 分类根节点键。
String selectionCategoryKey(String categoryId) => 'cat:$categoryId';

/// 事项叶节点键。
String selectionActivityKey(String activityId) => 'act:$activityId';

class SelectionNode {
  const SelectionNode({
    required this.key,
    required this.label,
    required this.color,
    required this.duration,
    this.activityId,
    this.children = const [],
  });

  final String key;
  final String label;
  final int? color;
  final Duration duration;

  /// 叶节点（事项）对应的活动 id；分类根节点为 null。
  final String? activityId;

  final List<SelectionNode> children;

  /// 累加同一节点的时长（建树时按记录逐条合并）。
  SelectionNode plus(Duration d) => SelectionNode(
        key: key,
        label: label,
        color: color,
        duration: duration + d,
        activityId: activityId,
        children: children,
      );
}
