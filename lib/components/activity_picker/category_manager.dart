import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../viewmodels/activity.dart';
import '../../viewmodels/activity_category.dart';
import '../activity_color_dot.dart';
import 'activity_picker.dart';
import 'activity_picker_forms.dart';

/// 分类管理弹窗：宽屏为“文件夹树 + 全部事项”双栏，窄屏为单栏文件夹树。
///
/// 交互约定（用户 2026-10-25 要求）：
/// - 宽屏左侧是文件夹树，分类下用紧凑文件行展示直属事项；右侧展示全部事项卡片；
/// - 窄屏只保留文件夹树，每层文件夹下直接放 64px 事项卡片；
/// - 分类以文件夹图标 + 层级缩进呈现，点击分类直接编辑；
/// - 事项卡片只保留活动色点、名称、主分类路径和移除键；
/// - 拖动反馈卡与源卡完全同宽同高，避免拖起来突然变大；
/// - 不显示拖动手柄：宽屏整卡直接拖动；窄屏长按整卡拖动，普通上下滑动仍滚动列表；
/// - 文件夹内的事项可直接“移出分类”（回到未分类），不删除活动本身。
///
/// 数据仍是快照；[reload] 由调用方从 store 重新装配，写入成功后刷新，
/// 保证分类路径、计数和分组立即一致。
Future<void> showActivityCategoryManagerDialog(
  BuildContext context, {
  required ActivityPickerModel model,
  required ActivityPickerEvents events,
  required Future<ActivityPickerModel> Function() reload,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => ActivityCategoryManagerDialog(
      model: model,
      events: events,
      reload: reload,
    ),
  );
}

class ActivityCategoryManagerDialog extends StatefulWidget {
  const ActivityCategoryManagerDialog({
    super.key,
    required this.model,
    required this.events,
    required this.reload,
  });

  final ActivityPickerModel model;
  final ActivityPickerEvents events;
  final Future<ActivityPickerModel> Function() reload;

  @override
  State<ActivityCategoryManagerDialog> createState() =>
      _ActivityCategoryManagerDialogState();
}

class _ActivityCategoryManagerDialogState
    extends State<ActivityCategoryManagerDialog> {
  late ActivityPickerModel _model = widget.model;
  bool _busy = false;
  final Set<String> _collapsedFolders = <String>{};

  String _folderKey(ActivityCategory? category) =>
      category?.id ?? '__unassigned__';

  bool _isCollapsed(ActivityCategory? category) =>
      _collapsedFolders.contains(_folderKey(category));

  bool _hasContents(ActivityCategory? category) {
    if (_activitiesIn(category?.id).isNotEmpty) return true;
    if (category == null) return false;
    return _model.categories.any((item) => item.parentId == category.id);
  }

  void _toggleFolder(ActivityCategory? category) {
    final key = _folderKey(category);
    setState(() {
      if (!_collapsedFolders.remove(key)) _collapsedFolders.add(key);
    });
  }

  /// 分类树先序展开：根分类 → 子分类，子分类按路径排序并带层级。
  List<_FolderNode> get _folderNodes {
    final byId = {
      for (final category in _model.categories) category.id: category,
    };
    final children = <String?, List<ActivityCategory>>{};
    for (final category in _model.categories) {
      final parentId =
          category.parentId != null && byId.containsKey(category.parentId)
          ? category.parentId
          : null;
      children.putIfAbsent(parentId, () => []).add(category);
    }
    for (final list in children.values) {
      list.sort((a, b) => a.name.compareTo(b.name));
    }

    final nodes = <_FolderNode>[];
    final path = <String>{};
    void walk(String? parentId, int depth) {
      for (final category in children[parentId] ?? const <ActivityCategory>[]) {
        if (!path.add(category.id)) continue;
        nodes.add(_FolderNode(category, depth));
        if (!_isCollapsed(category)) {
          walk(category.id, depth + 1);
        }
        path.remove(category.id);
      }
    }

    walk(null, 0);
    return nodes;
  }

  String _categoryPath(ActivityCategory category) {
    // 模型自带名字链（根 → 自身）；缺失时退回自身名。
    final chain = _model.categoryNameChain[category.id];
    if (chain != null && chain.isNotEmpty) return chain.join(' / ');
    return category.name;
  }

  Future<void> _reload() async {
    final model = await widget.reload();
    if (!mounted) return;
    setState(() => _model = model);
  }

  Future<void> _editCategory(ActivityCategory category) async {
    final ok = await showEditCategoryForm(
      context,
      category,
      _model,
      widget.events,
    );
    if (ok == true && mounted) await _reload();
  }

  Future<void> _createCategory() async {
    final ok = await showNewCategoryForm(context, _model, widget.events);
    if (ok == true && mounted) await _reload();
  }

  Future<void> _assign(Activity activity, String? categoryId) async {
    final callback = widget.events.onEditActivityCategories;
    if (callback == null || _busy || activity.isUnassigned) return;

    final currentPrimary = _model.primaryCategoryIdByActivity[activity.id];
    final current =
        _model.categoryIdsByActivity[activity.id] ?? const <String>{};
    final secondary = categoryId == null
        ? const <String>[]
        : current
              .where((id) => id != categoryId && id != currentPrimary)
              .toList(growable: false);

    setState(() => _busy = true);
    // **try/finally 保证 _busy 复位**：callback 或 widget.reload() 抛异常时
    // 原先 _busy 永久为 true，外层 AbsorbPointer 会锁死整个弹窗（用户只剩
    // "取消"可用），且没有任何错误反馈。
    var ok = false;
    ActivityPickerModel? model;
    try {
      ok = await callback(activity.id, categoryId, secondary);
      if (ok) model = await widget.reload();
    } catch (e) {
      debugPrint('CategoryManager: 分配分类失败 ${e.runtimeType}');
      ok = false;
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          if (model != null) _model = model;
        });
      }
    }
    if (!mounted) return;
    if (!ok) {
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.errorTitle)));
    }
  }

  List<Activity> _activitiesIn(String? categoryId) {
    final list = _model.activities.where((activity) {
      if (activity.isUnassigned) return false;
      return _model.primaryCategoryIdByActivity[activity.id] == categoryId;
    }).toList()..sort((a, b) => a.name.compareTo(b.name));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final media = MediaQuery.sizeOf(context);
    final width = math.min(760.0, media.width - 48);
    final height = math.max(280.0, math.min(560.0, media.height - 200));
    final wide = width >= 600;

    return AlertDialog(
      insetPadding: const EdgeInsets.all(24),
      title: Text(l10n.settingsCategories),
      contentPadding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
      content: SizedBox(
        width: width,
        height: height,
        child: AbsorbPointer(
          absorbing: _busy,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                wide
                    ? l10n.categoryManagerHint
                    : l10n.categoryManagerMobileHint,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Expanded(child: wide ? _wideBody(l10n) : _narrowBody(l10n)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton.icon(
          onPressed: _createCategory,
          icon: const Icon(Icons.add_rounded, size: 18),
          label: Text(l10n.newCategory),
        ),
      ],
    );
  }

  Widget _wideBody(AppLocalizations l10n) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(flex: 4, child: _folderPane(l10n)),
        const VerticalDivider(width: 25),
        Expanded(flex: 5, child: _activityPane(l10n)),
      ],
    );
  }

  Widget _narrowBody(AppLocalizations l10n) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return ListView(
          primary: false,
          padding: EdgeInsets.zero,
          children: [
            _folderSection(null, 0, constraints.maxWidth, l10n, cards: true),
            for (final node in _folderNodes)
              _folderSection(
                node.category,
                node.depth,
                constraints.maxWidth,
                l10n,
                cards: true,
              ),
          ],
        );
      },
    );
  }

  Widget _folderPane(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.categoryManagerCategories,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              return ListView(
                key: const ValueKey('category-manager-folder-scroll'),
                primary: false,
                padding: EdgeInsets.zero,
                children: [
                  _folderSection(
                    null,
                    0,
                    constraints.maxWidth,
                    l10n,
                    cards: false,
                  ),
                  for (final node in _folderNodes)
                    _folderSection(
                      node.category,
                      node.depth,
                      constraints.maxWidth,
                      l10n,
                      cards: false,
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _activityPane(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.categoryManagerActivities,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        Expanded(child: _allActivitiesGrid(l10n)),
      ],
    );
  }

  Widget _allActivitiesGrid(AppLocalizations l10n) {
    final activities =
        _model.activities.where((activity) => !activity.isUnassigned).toList()
          ..sort((a, b) => a.name.compareTo(b.name));
    if (activities.isEmpty) {
      return Center(
        child: Text(
          l10n.categoryManagerNoActivities,
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        const columns = 2;
        const gap = 8.0;
        final cardWidth =
            (constraints.maxWidth - gap * (columns - 1)) / columns;
        return GridView.builder(
          primary: false,
          padding: EdgeInsets.zero,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisExtent: 64,
            crossAxisSpacing: gap,
            mainAxisSpacing: gap,
          ),
          itemCount: activities.length,
          itemBuilder: (context, index) {
            return _draggableCard(
              activities[index],
              cardWidth,
              l10n,
              mobile: false,
              showRemove: false,
            );
          },
        );
      },
    );
  }

  Widget _fileRow(
    Activity activity,
    AppLocalizations l10n, {
    required double width,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final row = Padding(
      key: ValueKey('category-manager-folder-activity-${activity.id}'),
      padding: const EdgeInsets.only(bottom: 4),
      child: _fileRowContent(activity, l10n),
    );
    if (widget.events.onEditActivityCategories == null) return row;
    return Draggable<Activity>(
      key: ValueKey('category-manager-folder-drag-${activity.id}'),
      data: activity,
      feedback: SizedBox(
        width: width,
        child: Material(
          elevation: 4,
          color: scheme.surface,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: _fileRowContent(activity, l10n, showRemove: false),
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.35, child: row),
      child: row,
    );
  }

  Widget _fileRowContent(
    Activity activity,
    AppLocalizations l10n, {
    bool showRemove = true,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final remove = showRemove ? _removeActivityButton(activity, l10n) : null;
    return Row(
      children: [
        ActivityColorDot(Color(activity.color), size: 6),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            activity.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: scheme.onSurface),
          ),
        ),
        if (remove != null) ...[const SizedBox(width: 2), remove],
      ],
    );
  }

  /// 一个文件夹 + 直属事项。宽屏用紧凑文件行，窄屏用可拖动卡片网格。
  Widget _folderSection(
    ActivityCategory? category,
    int depth,
    double width,
    AppLocalizations l10n, {
    required bool cards,
  }) {
    final left = depth * 14.0;
    final contentWidth = math.max(96.0, width - left - 22);
    const columns = 2;
    final cardWidth = (contentWidth - (columns - 1) * 8) / columns;
    final activities = _activitiesIn(category?.id);
    final collapsed = _isCollapsed(category);

    return Padding(
      padding: EdgeInsets.only(left: left, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _folderRow(category, l10n),
          if (activities.isNotEmpty && !collapsed)
            Padding(
              padding: EdgeInsets.only(
                left: 22,
                top: cards ? 6 : 4,
                bottom: cards ? 8 : 3,
              ),
              child: cards
                  ? Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final activity in activities)
                          _draggableCard(
                            activity,
                            cardWidth,
                            l10n,
                            mobile: true,
                            showRemove: true,
                          ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final activity in activities)
                          _fileRow(activity, l10n, width: contentWidth),
                      ],
                    ),
            ),
        ],
      ),
    );
  }

  Widget _folderRow(ActivityCategory? category, AppLocalizations l10n) {
    final scheme = Theme.of(context).colorScheme;
    final count = _primaryCount(category?.id);
    final collapsed = _isCollapsed(category);
    final canCollapse = _hasContents(category);
    final collapseKey = ValueKey(
      'category-manager-collapse-${category?.id ?? 'unassigned'}',
    );
    final key = ValueKey(
      category == null
          ? 'category-manager-unassigned'
          : 'category-manager-category-${category.id}',
    );

    return DragTarget<Activity>(
      onWillAcceptWithDetails: (details) => !details.data.isUnassigned,
      onAcceptWithDetails: (details) => _assign(details.data, category?.id),
      builder: (context, candidates, _) {
        final active = candidates.isNotEmpty;
        return Material(
          color: active
              ? scheme.primaryContainer.withValues(alpha: 0.45)
              : scheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            key: key,
            onTap: category == null ? null : () => _editCategory(category),
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: active ? scheme.primary : scheme.outlineVariant,
                ),
              ),
              child: Row(
                children: [
                  if (canCollapse)
                    SizedBox(
                      width: 22,
                      height: 22,
                      child: IconButton(
                        key: collapseKey,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        style: IconButton.styleFrom(
                          minimumSize: Size.zero,
                          fixedSize: const Size(22, 22),
                          padding: EdgeInsets.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        tooltip: collapsed
                            ? l10n.categoryManagerExpand
                            : l10n.categoryManagerCollapse,
                        onPressed: () => _toggleFolder(category),
                        icon: Icon(
                          collapsed
                              ? Icons.chevron_right_rounded
                              : Icons.expand_more_rounded,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  Icon(
                    category == null
                        ? Icons.folder_off_outlined
                        : active
                        ? Icons.folder_open_rounded
                        : Icons.folder_rounded,
                    size: 18,
                    color: category == null
                        ? scheme.outline
                        : Color(category.color),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      category?.name ?? l10n.uncategorized,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// 拖动反馈卡强制使用与源卡相同的宽高，避免拖起来突然放大。
  ///
  /// 不渲染拖动手柄：[mobile] 为真时整卡用 [LongPressDraggable]，普通上下滑动
  /// 仍交给列表滚动；宽屏用 [Draggable]，整卡直接拖起。
  Widget _draggableCard(
    Activity activity,
    double width,
    AppLocalizations l10n, {
    required bool mobile,
    required bool showRemove,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final canDrag = widget.events.onEditActivityCategories != null;
    final feedback = SizedBox(
      key: ValueKey('category-manager-activity-feedback-${activity.id}'),
      width: width,
      height: 64,
      child: Material(
        elevation: 6,
        borderRadius: BorderRadius.circular(10),
        color: scheme.surface,
        child: _activityTile(activity, l10n),
      ),
    );
    final card = SizedBox(
      width: width,
      height: 64,
      child: _activityTile(
        activity,
        l10n,
        trailing: showRemove ? _removeActivityButton(activity, l10n) : null,
      ),
    );
    if (!canDrag) return card;

    final key = ValueKey('category-manager-activity-${activity.id}');
    final childWhenDragging = Opacity(opacity: 0.35, child: card);
    Offset anchor(
      Draggable<Object> draggable,
      BuildContext context,
      Offset position,
    ) => Offset(width / 2, 32);
    if (mobile) {
      return LongPressDraggable<Activity>(
        key: key,
        data: activity,
        feedback: feedback,
        dragAnchorStrategy: anchor,
        childWhenDragging: childWhenDragging,
        child: card,
      );
    }
    return Draggable<Activity>(
      key: key,
      data: activity,
      feedback: feedback,
      dragAnchorStrategy: anchor,
      childWhenDragging: childWhenDragging,
      child: card,
    );
  }

  Widget? _removeActivityButton(Activity activity, AppLocalizations l10n) {
    if (_model.primaryCategoryIdByActivity[activity.id] == null) return null;
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      key: ValueKey('category-manager-remove-activity-${activity.id}'),
      width: 24,
      height: 24,
      child: IconButton(
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(),
        style: IconButton.styleFrom(
          minimumSize: Size.zero,
          fixedSize: const Size(24, 24),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        iconSize: 16,
        tooltip: l10n.categoryManagerRemoveActivity,
        onPressed: () => _assign(activity, null),
        icon: Icon(Icons.close_rounded, color: scheme.error),
      ),
    );
  }

  Widget _activityTile(
    Activity activity,
    AppLocalizations l10n, {
    Widget? trailing,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final categoryId = _model.primaryCategoryIdByActivity[activity.id];
    ActivityCategory? category;
    if (categoryId != null) {
      for (final candidate in _model.categories) {
        if (candidate.id == categoryId) {
          category = candidate;
          break;
        }
      }
    }
    final path = category == null
        ? l10n.uncategorized
        : _categoryPath(category);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              ActivityColorDot(Color(activity.color), size: 8),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  activity.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (trailing != null) ...[const SizedBox(width: 2), trailing],
            ],
          ),
          const SizedBox(height: 3),
          Row(
            children: [
              Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(
                  color: category == null
                      ? scheme.outline
                      : Color(category.color),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  int _primaryCount(String? categoryId) {
    return _model.primaryCategoryIdByActivity.values
        .where((id) => id == categoryId)
        .length;
  }
}

class _FolderNode {
  const _FolderNode(this.category, this.depth);

  final ActivityCategory category;
  final int depth;
}
