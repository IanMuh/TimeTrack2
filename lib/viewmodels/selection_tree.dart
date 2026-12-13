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

/// 分类根节点键前缀。
const String selectionCategoryPrefix = 'cat:';

/// 事项叶节点键前缀。
const String selectionActivityPrefix = 'act:';

/// 「无事项」根节点键（未被任何条目覆盖的时段）。
///
/// 与 [selectionUnassignedKey]（有记录但未分配分类）是**两个不同概念**：
/// 这里是"完全没有记录的时间"，在饼图/柱图里作为一整块参与占比，用户可在
/// 图表上单独隐藏它。
const String selectionUncoveredKey = 'uncovered';

/// 分类根节点键。
String selectionCategoryKey(String categoryId) => '$selectionCategoryPrefix$categoryId';

/// 事项叶节点键。
String selectionActivityKey(String activityId) =>
    '$selectionActivityPrefix$activityId';

/// 键 → 分类 id（`cat:<id>`）；不是分类键时返回 null。
///
/// 与 [selectionCategoryKey] 成对使用：调用方不要自己按前缀长度 `substring`
/// 反解，否则键格式一变就会静默截出错 id。
String? selectionCategoryIdOf(String key) => key.startsWith(selectionCategoryPrefix)
    ? key.substring(selectionCategoryPrefix.length)
    : null;

/// 键 → 事项 id（`act:<id>`）；不是事项键时返回 null。
String? selectionActivityIdOf(String key) => key.startsWith(selectionActivityPrefix)
    ? key.substring(selectionActivityPrefix.length)
    : null;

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
  ///
  /// 仅用于叶节点（事项行）累加：`children` 原样复用、不递归合并，因此对
  /// 已挂子节点的根节点调用会出现「根时长增长、子行不变」的口径不一致。
  SelectionNode plus(Duration d) => SelectionNode(
        key: key,
        label: label,
        color: color,
        duration: duration + d,
        activityId: activityId,
        children: children,
      );
}
