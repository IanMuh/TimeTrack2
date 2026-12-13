import 'package:flutter/material.dart';

import '../components/activity_color_dot.dart';
import '../components/controls.dart' show AppCheckbox;
import '../components/tnum_text.dart';
import '../constants/theme_tokens.dart' show ActivityPalette;
import '../viewmodels/selection_tree.dart';

/// 「分类与事项」选择树（无业务状态，选中集合与回调由调用方注入）。
///
/// 今日页与统计页共用同一套交互语言：
/// - 根行为分类（展开/收起 + 复选），子行为该分类下的直属事项；
/// - 点根行 = 展开/收起（无子节点时切换选中）；点子行 = 切换选中；
/// - 每行右侧显示自身时长（子事项被单独选中时，根分类行仍是全量时长）。
class SelectionTree extends StatelessWidget {
  const SelectionTree({
    super.key,
    required this.title,
    required this.nodes,
    required this.selection,
    required this.collapsed,
    required this.onToggle,
    required this.onToggleExpand,
    required this.onAll,
    required this.onNone,
    required this.allLabel,
    required this.noneLabel,
    required this.hourUnit,
    required this.minuteUnit,
    this.fillHeight = false,
    this.maxHeight = 320,
    this.hint,
    this.toggleLabel,
    this.toggleValue = false,
    this.onToggleChanged,
  });

  final String title;
  final List<SelectionNode> nodes;
  final Set<String> selection;

  /// 折叠中的根节点键集合（不在集合里 = 展开）。
  final Set<String> collapsed;
  final ValueChanged<String> onToggle;
  final ValueChanged<String> onToggleExpand;
  final VoidCallback onAll;
  final VoidCallback onNone;
  final String allLabel;
  final String noneLabel;

  /// 时长单位词（由调用方从 ARB 注入，保证中英一致）。
  final String hourUnit;
  final String minuteUnit;

  /// true = 外层已定高，列表用 Expanded 吃满剩余高度（表头固定）；
  /// false = 高度不受限，列表区退回 [maxHeight] 上限的独立滚动区。
  ///
  /// 两者不能混用：无界高度里放 Expanded 会触发
  /// "non-zero flex but incoming height constraints are unbounded"。
  final bool fillHeight;
  final double maxHeight;

  /// 卡片底部提示文案（可空）。
  final String? hint;

  /// 可选的行内开关（如「仅显示有记录的」）：[toggleLabel] 非空时显示。
  ///
  /// 开关只影响**树上列什么**，不影响 [selection]——被隐藏的节点仍保留
  /// 勾选状态，切回来时不会丢。
  final String? toggleLabel;
  final bool toggleValue;
  final ValueChanged<bool>? onToggleChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final list = SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final node in nodes) ...[
            _SelectionRow(
              node: node,
              depth: 0,
              selected: selection.contains(node.key),
              expandable: node.children.isNotEmpty,
              expanded: !collapsed.contains(node.key),
              hourUnit: hourUnit,
              minuteUnit: minuteUnit,
              onToggle: () => onToggle(node.key),
              onToggleExpand: () => onToggleExpand(node.key),
            ),
            if (node.children.isNotEmpty && !collapsed.contains(node.key))
              for (final child in node.children)
                _SelectionRow(
                  node: child,
                  depth: 1,
                  selected: selection.contains(child.key),
                  expandable: false,
                  expanded: false,
                  hourUnit: hourUnit,
                  minuteUnit: minuteUnit,
                  onToggle: () => onToggle(child.key),
                  onToggleExpand: () {},
                ),
          ],
        ],
      ),
    );

    final hintText = hint;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: fillHeight ? MainAxisSize.max : MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                onPressed: onAll,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                child: Text(
                  allLabel,
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
              TextButton(
                onPressed: onNone,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                child: Text(
                  noneLabel,
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
            ],
          ),
          if (toggleLabel != null) ...[
            // 开关行放在标题下方、列表上方：不占表头按钮位的横向空间，
            // 窄卡（侧栏 360）也不会挤成两行。
            InkWell(
              onTap: onToggleChanged == null
                  ? null
                  : () => onToggleChanged!(!toggleValue),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                child: Row(
                  children: [
                    SizedBox(
                      width: 32,
                      height: 18,
                      child: FittedBox(
                        fit: BoxFit.contain,
                        child: Switch(
                          value: toggleValue,
                          onChanged: onToggleChanged,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      toggleLabel!,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 2),
          ],
          const SizedBox(height: 4),
          // 卡片底色由外层 Container 的不透明 BoxDecoration 绘制，会盖住
          // 上层 Scaffold Material 的 ink 层；行内的 InkWell 必须有一层自己的
          // （透明）Material 才能显示悬停/点击反馈。
          if (fillHeight)
            Expanded(
              child: Material(type: MaterialType.transparency, child: list),
            )
          else
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: Material(type: MaterialType.transparency, child: list),
            ),
          if (hintText != null) ...[
            const SizedBox(height: 6),
            Text(
              hintText,
              style: TextStyle(
                fontSize: 10.5,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _SelectionRow extends StatelessWidget {
  const _SelectionRow({
    required this.node,
    required this.depth,
    required this.selected,
    required this.expandable,
    required this.expanded,
    required this.hourUnit,
    required this.minuteUnit,
    required this.onToggle,
    required this.onToggleExpand,
  });

  final SelectionNode node;
  final int depth;
  final bool selected;
  final bool expandable;
  final bool expanded;
  final String hourUnit;
  final String minuteUnit;
  final VoidCallback onToggle;
  final VoidCallback onToggleExpand;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dot = node.color == null
        ? const Color(ActivityPalette.unassigned)
        : Color(node.color!);
    return InkWell(
      // 有子节点的行：点行 = 展开/收起（勾选走复选框）；叶子行点行 = 切换选中。
      onTap: expandable ? onToggleExpand : onToggle,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: EdgeInsets.fromLTRB(4 + depth * 16.0, 3, 4, 3),
        child: Row(
          children: [
            SizedBox(
              width: 16,
              child: expandable
                  ? InkWell(
                      onTap: onToggleExpand,
                      child: Icon(
                        expanded
                            ? Icons.keyboard_arrow_down_rounded
                            : Icons.keyboard_arrow_right_rounded,
                        size: 14,
                        color: scheme.onSurfaceVariant,
                      ),
                    )
                  : null,
            ),
            // 复选框只有 16px，而根行点行是展开/收起；套一层 32px 透明热区，
            // 让触屏/触控板勾选不至于点不中（也不至于滑到展开）。
            // **必须用 GestureDetector(opaque) 显式接管整块热区**：SizedBox 只
            // 扩大布局占位，命中测试仍会穿透到外层行 InkWell——点复选框旁的
            // 空白会触发展开/收起而非勾选，与注释意图正好相反。
            SizedBox(
              width: 32,
              height: 32,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onToggle,
                child: Center(
                  // 点击由外层 GestureDetector 统一接管；内层不传 onChanged
                  // （传了也是死代码，且一旦去掉 IgnorePointer 会双触发 toggle）。
                  child: IgnorePointer(
                    child: AppCheckbox(
                      checked: selected,
                      size: 16,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 7),
            ActivityColorDot(dot, size: 9, ringWidth: 0),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                node.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: depth == 0 ? 14 : 13,
                  fontWeight: depth == 0 ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            TnumText(
              formatDuration(
                node.duration,
                hourUnit: hourUnit,
                minuteUnit: minuteUnit,
              ),
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
