import 'package:flutter/material.dart';

import '../components/activity_color_dot.dart';
import '../components/controls.dart' show AppChip;
import '../components/tnum_text.dart';
import '../constants/layout.dart';
import '../l10n/app_localizations.dart';
import '../viewmodels/activity.dart';
import '../viewmodels/activity_category.dart';

/// 快捷活动区（紧凑双列列表）：搜索 + 分类筛选 + 56px 活动行。
///
/// 设计取舍见 `docs/UI重建方案.md` §3：
/// - 分类只写在活动卡片内，不再渲染独立分组头，避免与卡片内容重复；
/// - 一行承载 活动名（15）/ 分类路径（12）/ 今日时长（13 等宽）；
/// - 运行中：左侧 3px rose 指示条 + 淡色底；待确认：主色描边 + 行尾进度环；
/// - 列数按可用宽：≥ 1200 三列，其余宽度固定双列（移动端同样双列）。
class TimerQuickSection extends StatefulWidget {
  const TimerQuickSection({
    super.key,
    required this.l10n,
    required this.categoryFilterId,
    required this.rootCategories,
    required this.childrenByParent,
    required this.categoryById,
    required this.categoryPaths,
    required this.descendantsOf,
    required this.activities,
    required this.categoryIdsByActivity,
    required this.runningActivityId,
    required this.pendingActivityId,
    required this.todayByActivity,
    required this.onFilter,
    required this.onActivityTap,
    required this.onActivityDoubleTap,
    required this.onActivityEdit,
    required this.onCategoryEdit,
    required this.onTemporary,
    required this.onNewActivity,
  });

  final AppLocalizations l10n;
  final String? categoryFilterId;
  final List<ActivityCategory> rootCategories;
  final Map<String?, List<ActivityCategory>> childrenByParent;

  /// 分类全量索引；用于筛选分组与根分类回溯。
  final Map<String, ActivityCategory> categoryById;

  /// 分类 id → 完整路径名（根 → 自身，` / ` 连接）；活动行的副标题直接用它。
  final Map<String, String> categoryPaths;
  final Map<String, Set<String>> descendantsOf;
  final List<Activity> activities;
  final Map<String, Set<String>> categoryIdsByActivity;
  final String? runningActivityId;
  final String? pendingActivityId;
  final Map<String, Duration> todayByActivity;
  final ValueChanged<String?> onFilter;
  final ValueChanged<Activity> onActivityTap;
  final ValueChanged<Activity> onActivityDoubleTap;

  /// 长按活动卡片或点卡片编辑按钮：直接进入该活动的编辑表单。
  final ValueChanged<Activity> onActivityEdit;

  /// 快捷区“编辑分类”入口：打开分类管理弹窗。
  final VoidCallback onCategoryEdit;
  final VoidCallback onTemporary;
  final VoidCallback onNewActivity;

  @override
  State<TimerQuickSection> createState() => _TimerQuickSectionState();
}

class _TimerQuickSectionState extends State<TimerQuickSection> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool _inCategory(String activityId, String categoryId) {
    final set = widget.categoryIdsByActivity[activityId] ?? const {};
    final desc = widget.descendantsOf[categoryId] ?? const <String>{};
    return set.contains(categoryId) || set.any(desc.contains);
  }

  int _countFor(String categoryId) => widget.activities
      .where((a) => !a.isUnassigned && _inCategory(a.id, categoryId))
      .length;

  String _pathOf(String activityId) {
    final set = widget.categoryIdsByActivity[activityId] ?? const {};
    for (final c in set) {
      final path = widget.categoryPaths[c];
      if (path != null) return path;
    }
    return '';
  }

  /// 由 childrenByParent 反推 parentOf（用于从任意层级分类回溯根分类）。
  Map<String, String?> _parentOf() {
    final map = <String, String?>{};
    widget.childrenByParent.forEach((parent, children) {
      for (final c in children) {
        map[c.id] = parent;
      }
    });
    return map;
  }

  /// 已告警过的成环分类（**去重**：_rootOf 在 build 中调用，运行中页面按
  /// 1Hz 重建，不去重会每秒刷一条日志）。
  /// **实例字段而非 static**：static 会跨 State/跨测试用例共享（先渲染过的
  /// 用例会让后续用例不再打印，且集合只增不减）；State 在 1Hz 重建间保持，
  /// 实例字段同样达到去重效果且测试隔离。
  final Set<String> _warnedCycles = <String>{};

  /// 求分类链的根。
  ///
  /// **环检测（r 修复）**：原实现 guard 达到 64 次后静默把当前中间节点当根
  /// 返回——分类父子链成环（或数据层给出异常深链）时，该节点不在
  /// rootCategories 里，会以"未分类"呈现，问题被完全掩盖。改为用 visited
  /// 集合检测环，命中即返回 null（调用方降级为未分类并告警一次）。
  String? _rootOf(String categoryId, Map<String, String?> parentOf) {
    var current = categoryId;
    var parent = parentOf[current];
    final visited = <String>{current};
    while (parent != null) {
      if (!visited.add(parent)) {
        // 成环：无法确定根，降级为未分类（告警按分类去重，防 1Hz 刷屏）。
        if (_warnedCycles.add(categoryId)) {
          debugPrint(
            'TimerQuickSection: 分类父子链成环（$categoryId），降级为未分类',
          );
        }
        return null;
      }
      current = parent;
      parent = parentOf[current];
    }
    return current;
  }

  List<_Group> _group(List<Activity> visible) {
    final parentOf = _parentOf();
    final byRoot = <String, List<Activity>>{};
    for (final a in visible) {
      final categories = widget.categoryIdsByActivity[a.id] ?? const <String>{};
      String? root;
      for (final c in categories) {
        // 根分类的 ancestorChains 为空，不能再用链长度判断“是否已分类”；
        // 以分类索引为准，否则根分类下的活动会全部落进“未分类”组。
        if (widget.categoryById.containsKey(c)) {
          root = _rootOf(c, parentOf);
          break;
        }
      }
      byRoot.putIfAbsent(root ?? '', () => []).add(a);
    }
    final groups = <_Group>[];
    byRoot.forEach((rootId, items) {
      final category = widget.rootCategories
          .where((c) => c.id == rootId)
          .firstOrNull;
      items.sort(
        (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      );
      groups.add(
        _Group(
          label: category?.name ?? widget.l10n.uncategorized,
          color: category?.color,
          items: items,
        ),
      );
    });
    groups.sort((a, b) => a.label.compareTo(b.label));
    return groups;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final selected = widget.categoryFilterId;
    final query = _query.trim().toLowerCase();
    final visible = widget.activities.where((a) {
      if (selected != null &&
          (a.isUnassigned || !_inCategory(a.id, selected))) {
        return false;
      }
      if (query.isEmpty) return true;
      return a.name.toLowerCase().contains(query) ||
          _pathOf(a.id).toLowerCase().contains(query);
    }).toList();
    final groups = _group(visible);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(scheme),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final search = _searchField(scheme);
            final chips = _chips(scheme);
            if (constraints.maxWidth >= 900) {
              return Row(
                children: [
                  SizedBox(width: 260, child: search),
                  const SizedBox(width: 12),
                  Expanded(child: chips),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [search, const SizedBox(height: 8), chips],
            );
          },
        ),
        const SizedBox(height: 12),
        if (visible.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                widget.l10n.timerNoMatch,
                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
              ),
            ),
          )
        else
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = constraints.maxWidth >= 1200 ? 3 : 2;
              // 按“行”跨列填充：分类只作为卡片内的路径，列首不再重绘分类头。
              // 只按“整组”分桶会让单分类（如未分类）只占一列、宽屏右侧全空。
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < columns; i++) ...[
                    if (i > 0)
                      SizedBox(width: constraints.maxWidth < 640 ? 12 : 16),
                    Expanded(
                      child: Column(children: _columnItems(groups, i, columns)),
                    ),
                  ],
                ],
              );
            },
          ),
      ],
    );
  }

  Widget _header(ColorScheme scheme) {
    final showHint = MediaQuery.sizeOf(context).width >= AppBreakpoints.compact;
    return Row(
      children: [
        Text(
          widget.l10n.timerQuickSection,
          style: const TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w500,
            letterSpacing: -0.2,
          ),
        ),
        const SizedBox(width: 8),
        Text(
          '${widget.activities.length}',
          style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
        ),
        const Spacer(),
        if (showHint)
          Flexible(
            child: Text(
              widget.l10n.timerInteractionHint,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
              ),
            ),
          ),
        IconButton(
          tooltip: widget.l10n.editCategory,
          iconSize: 22,
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          padding: EdgeInsets.zero,
          onPressed: widget.onCategoryEdit,
          icon: const Icon(Icons.category_outlined),
        ),
      ],
    );
  }

  Widget _searchField(ColorScheme scheme) {
    return TextField(
      controller: _search,
      onChanged: (value) => setState(() => _query = value),
      style: const TextStyle(fontSize: 13),
      decoration: InputDecoration(
        hintText: widget.l10n.searchActivities,
        hintStyle: const TextStyle(fontSize: 13),
        prefixIcon: const Icon(Icons.search_rounded, size: 16),
        prefixIconConstraints: const BoxConstraints(minWidth: 32),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
  }

  Widget _chips(ColorScheme scheme) {
    final selected = widget.categoryFilterId;
    return SizedBox(
      height: 34,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          AppChip(
            label: widget.l10n.timerAll,
            count: widget.activities.length,
            selected: selected == null,
            onTap: () => widget.onFilter(null),
          ),
          const SizedBox(width: 8),
          for (final c in widget.rootCategories) ...[
            AppChip(
              label: c.name,
              dotColor: Color(c.color),
              count: _countFor(c.id),
              selected: selected == c.id,
              onTap: () => widget.onFilter(c.id),
            ),
            const SizedBox(width: 8),
          ],
          Container(width: 1, height: 20, color: scheme.outline),
          const SizedBox(width: 8),
          AppChip(
            label: widget.l10n.timerTemporaryActivity,
            onTap: widget.onTemporary,
          ),
          const SizedBox(width: 8),
          AppChip(
            label: widget.l10n.timerNewActivity,
            onTap: widget.onNewActivity,
          ),
        ],
      ),
    );
  }

  /// 把可见活动按条目数均分到各列；分类路径由卡片自身呈现，不再插入分组头。
  List<Widget> _columnItems(List<_Group> groups, int index, int columns) {
    final refs = <Activity>[];
    for (final g in groups) {
      refs.addAll(g.items);
    }
    final base = refs.length ~/ columns;
    final extra = refs.length % columns;
    final start = index * base + (index < extra ? index : extra);
    final count = base + (index < extra ? 1 : 0);
    return [
      for (final activity in refs.sublist(start, start + count)) _row(activity),
    ];
  }

  Widget _row(Activity a) {
    return _ActivityRow(
      activity: a,
      path: _pathOf(a.id),
      running: widget.runningActivityId == a.id,
      pending: widget.pendingActivityId == a.id,
      today: widget.todayByActivity[a.id] ?? Duration.zero,
      l10n: widget.l10n,
      onTap: () => widget.onActivityTap(a),
      onDoubleTap: () => widget.onActivityDoubleTap(a),
      onEdit: () => widget.onActivityEdit(a),
    );
  }
}

class _Group {
  _Group({required this.label, required this.items, this.color});

  final String label;
  final List<Activity> items;
  final int? color;
}

/// 活动行：桌面 56px 单行；移动端 64px，名称/路径+时长拆两行；运行/待确认
/// 各有视觉态。
class _ActivityRow extends StatefulWidget {
  const _ActivityRow({
    required this.activity,
    required this.path,
    required this.running,
    required this.pending,
    required this.today,
    required this.l10n,
    required this.onTap,
    required this.onDoubleTap,
    required this.onEdit,
  });

  final Activity activity;
  final String path;
  final bool running;
  final bool pending;
  final Duration today;
  final AppLocalizations l10n;
  final VoidCallback onTap;
  final VoidCallback onDoubleTap;
  final VoidCallback onEdit;

  @override
  State<_ActivityRow> createState() => _ActivityRowState();
}

class _ActivityRowState extends State<_ActivityRow> {
  static const Color _rose = Color(0xfff43f5e);
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 移动端单行信息过密：名称独占第一行，第二行放分类路径/待确认提示与
    // 今日时长；桌面端仍保持单行、时长右对齐的紧凑扫描节奏。
    final compact = MediaQuery.sizeOf(context).width < AppBreakpoints.compact;
    final accent = widget.running
        ? _rose
        : (widget.pending ? scheme.primary : null);
    final bg = widget.running
        ? _rose.withValues(alpha: 0.05)
        : (widget.pending
              ? scheme.primary.withValues(alpha: 0.05)
              : (_hover
                    ? scheme.surfaceContainerHighest.withValues(alpha: 0.5)
                    : Colors.transparent));
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      cursor: SystemMouseCursors.click,
      child: AnimatedContainer(
        key: ValueKey('timer-activity-row-${widget.activity.id}'),
        duration: const Duration(milliseconds: 120),
        height: compact ? 64 : 56,
        margin: const EdgeInsets.only(bottom: 4),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
        child: Row(
          children: [
            if (accent != null) Container(width: 3, color: accent),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onTap,
                onDoubleTap: widget.onDoubleTap,
                onLongPress: widget.onEdit,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      ActivityColorDot(
                        Color(widget.activity.color),
                        size: 10,
                        ringWidth: 0,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              widget.activity.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                                color: widget.running
                                    ? const Color(0xffe11d48)
                                    : scheme.onSurface,
                              ),
                            ),
                            if (compact) ...[
                              const SizedBox(height: 3),
                              _compactMeta(scheme),
                            ] else if (widget.pending) ...[
                              const SizedBox(height: 2),
                              Text(
                                widget.l10n.timerTapToConfirm,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w500,
                                  color: scheme.primary,
                                ),
                              ),
                            ] else if (widget.path.isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(
                                widget.path,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (!compact) ...[
                        const SizedBox(width: 12),
                        if (widget.pending)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Icon(
                              Icons.touch_app_rounded,
                              size: 14,
                              color: scheme.primary,
                            ),
                          ),
                        if (widget.running)
                          Container(
                            width: 6,
                            height: 6,
                            margin: const EdgeInsets.only(right: 6),
                            decoration: const BoxDecoration(
                              color: _rose,
                              shape: BoxShape.circle,
                            ),
                          ),
                        TnumText(
                          _hm(widget.today),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                            color: widget.running ? _rose : scheme.onSurface,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 4),
            SizedBox(
              width: 32,
              height: 32,
              child: IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                iconSize: 16,
                tooltip: widget.l10n.editActivity,
                onPressed: widget.onEdit,
                icon: const Icon(Icons.edit_outlined),
              ),
            ),
            const SizedBox(width: 6),
          ],
        ),
      ),
    );
  }

  /// 移动端第二行：分类路径（无分类显示“未分类”）/ 待确认提示 + 今日时长。
  Widget _compactMeta(ColorScheme scheme) {
    return Row(
      key: ValueKey('timer-activity-meta-${widget.activity.id}'),
      children: [
        if (widget.pending) ...[
          Icon(Icons.touch_app_rounded, size: 13, color: scheme.primary),
          const SizedBox(width: 4),
        ],
        Expanded(
          child: Text(
            widget.pending
                ? widget.l10n.timerTapToConfirm
                : (widget.path.isEmpty
                      ? widget.l10n.uncategorized
                      : widget.path),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: widget.pending ? 11 : 12,
              fontWeight: widget.pending ? FontWeight.w500 : FontWeight.w400,
              color: widget.pending ? scheme.primary : scheme.onSurfaceVariant,
            ),
          ),
        ),
        if (widget.running) ...[
          Container(
            width: 6,
            height: 6,
            margin: const EdgeInsets.only(right: 6),
            decoration: const BoxDecoration(
              color: _rose,
              shape: BoxShape.circle,
            ),
          ),
        ],
        TnumText(
          _hm(widget.today),
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.2,
            color: widget.running ? _rose : scheme.onSurface,
          ),
        ),
      ],
    );
  }

  static String _hm(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    return '$h:${m.toString().padLeft(2, '0')}';
  }
}
