/// 统计聚合仓储：范围切片（SQL 过滤条目 + 当前活动/分类组装）+ 选择树聚合。
///
/// 设计（改版：分类与事项混合粒度）：
/// - [slicesForRange]：范围内时间条目经 SQL 查询（entriesForRange 已按
///   `[startAt, endAt)` 过滤未删行），活动/分类/links 各一次全量查询后
///   内存组装切片——统计只拉范围条目，聚合成本可控；
/// - [buildSelectionTree]：范围切片 → 「分类根节点 → 直属事项」树（带时长）；
/// - [aggregate]：**纯函数**，按选中集合切组（选中事项单独成组，其余归入所属分类）。
///
/// 主分类语义（沿用老项目）：活动可有多个分类 link（isPrimary 唯一主 +
/// 若干 secondary 按 sortOrder），主分类 = isPrimary 的 link 对应分类；
/// 无主链接时取排序后第一个 link。
library;

import '../../constants/app_constants.dart';
import '../../utils/result.dart';
import '../../viewmodels/activity.dart';
import '../../viewmodels/activity_category.dart';
import '../../viewmodels/selection_tree.dart';
import '../../viewmodels/stats/stats_models.dart';
import '../../viewmodels/stats/stats_snapshot.dart';
import '../../viewmodels/time_entry.dart';
import 'activity_repository.dart';
import 'category_repository.dart';
import 'time_entry_repository.dart';

/// 无主分类的归并兜底文案（展示层经 ARB 覆写；此处为纯类型兜底）。
const String unassignedCategoryLabel = '未分类';

/// 活动名缺失兜底（展示层经 ARB 覆写；此处为纯类型兜底）。
const String unknownActivityLabelFallback = '未知事项';

/// 统计聚合仓储。
class StatsRepository {
  StatsRepository({
    required this.activities,
    required this.categories,
    required this.entries,
  });

  final ActivityRepository activities;
  final CategoryRepository categories;
  final TimeEntryRepository entries;

  /// 加载 [start, end) 范围内的统计切片（未删条目经 SQL 过滤）。
  ///
  /// [effectiveNow]：运行中条目（endAt == null）的裁剪终点，默认取当前时刻。
  /// 返回记录含 [hasRunningEntry]：**纳入结果**的条目中是否存在运行中条目。
  ///
  /// [includeAuto] = true 时自动记录条目计入统计。选中集过滤由
  /// [selectSlices] / [aggregate] 负责，查询层不做分类过滤。
  Future<AppResult<({List<StatsEntrySlice> slices, bool hasRunningEntry})>>
      slicesForRange({
    required DateTime start,
    required DateTime end,
    DateTime? effectiveNow,
    bool includeAuto = false,
  }) async {
    if (!start.isBefore(end)) {
      return const AppSuccess((slices: [], hasRunningEntry: false));
    }
    final now = effectiveNow ?? DateTime.now();
    final List<TimeEntry> rangeEntries;
    try {
      rangeEntries = await entries.entriesForRange(start, end);
    } catch (e) {
      return AppFailure('加载统计条目失败：$e');
    }
    if (rangeEntries.isEmpty) {
      return const AppSuccess((slices: [], hasRunningEntry: false));
    }
    final activityResult = await activities.activities();
    if (activityResult case AppFailure<List<Activity>> failure) {
      return AppFailure('加载统计活动失败：${failure.message}');
    }
    final categoryResult = await categories.categories();
    if (categoryResult case AppFailure<List<ActivityCategory>> failure) {
      return AppFailure('加载统计分类失败：${failure.message}');
    }
    final linkResult = await categories.links();
    if (linkResult case AppFailure<List<ActivityCategoryLink>> failure) {
      return AppFailure('加载统计分类关联失败：${failure.message}');
    }

    final activityById = {
      for (final a in activityResult.requireValue()) a.id: a,
    };
    final categoryById = {
      for (final c in categoryResult.requireValue()) c.id: c,
    };
    // 每条目按 activityId 分组的活跃链接，排序：isPrimary 优先 + sortOrder asc。
    final linksByActivity = <String, List<ActivityCategoryLink>>{};
    for (final link in linkResult.requireValue()) {
      if (link.isDeleted || !categoryById.containsKey(link.categoryId)) {
        continue;
      }
      linksByActivity
          .putIfAbsent(link.activityId, () => [])
          .add(link);
    }
    for (final links in linksByActivity.values) {
      links.sort((a, b) {
        final primaryCompare =
            (b.isPrimary ? 1 : 0).compareTo(a.isPrimary ? 1 : 0);
        if (primaryCompare != 0) return primaryCompare;
        return a.sortOrder.compareTo(b.sortOrder);
      });
    }

    final slices = <StatsEntrySlice>[];
    var hasRunningEntry = false;
    for (final entry in rangeEntries) {
      if (!includeAuto && entry.isAuto) {
        continue;
      }
      final links = linksByActivity[entry.activityId] ?? const [];
      if (entry.endAt == null) {
        hasRunningEntry = true;
      }
      final clippedStart = entry.startAt.isAfter(start) ? entry.startAt : start;
      final effectiveEnd = entry.endAt ?? now;
      final clippedEnd = effectiveEnd.isBefore(end) ? effectiveEnd : end;
      if (!clippedEnd.isAfter(clippedStart)) {
        continue;
      }
      final activity = activityById[entry.activityId];
      final primaryCategory =
          links.isEmpty ? null : categoryById[links.first.categoryId];
      slices.add(
        StatsEntrySlice(
          activityId: entry.activityId,
          activityLabel: activity?.name ?? entry.activityNameSnapshot.trim(),
          activityColor: activity?.color ??
              entry.activityColorSnapshot ??
              AppConstants.defaultActivityColor,
          primaryCategoryId: primaryCategory?.id,
          primaryCategoryLabel: primaryCategory?.name,
          primaryCategoryColor: primaryCategory?.color,
          linkedCategoryIds: {for (final link in links) link.categoryId},
          categoryAncestorIds: primaryCategory == null
              ? const []
              : _ancestorChain(primaryCategory.id, categoryById),
          startAt: clippedStart,
          duration: clippedEnd.difference(clippedStart),
        ),
      );
    }
    return AppSuccess((slices: slices, hasRunningEntry: hasRunningEntry));
  }

  /// 当前未删分类的 id → 模型 映射（建选择树解析分类名/色用）。
  Future<AppResult<Map<String, ActivityCategory>>> categoryMap() async {
    final result = await categories.categories();
    if (result case AppFailure<List<ActivityCategory>> failure) {
      return AppFailure('加载分类失败：${failure.message}');
    }
    return AppSuccess({for (final c in result.requireValue()) c.id: c});
  }

  /// 范围切片 → 「分类根节点 → 直属事项」选择树（按根时长降序，未分配置底）。
  ///
  /// 归并口径：每个切片按**根分类**（祖先链首元素）挂到根节点，同时按活动
  /// 挂到该根的直属事项；无主分类归入 [selectionUnassignedKey]。
  /// [unassignedLabel] 由调用方从 ARB 注入（纯函数不读本地化）。
  List<SelectionNode> buildSelectionTree(
    List<StatsEntrySlice> slices, {
    Map<String, ActivityCategory> categoryById = const {},
    String unassignedLabel = unassignedCategoryLabel,
    String unknownActivityLabel = unknownActivityLabelFallback,
  }) {
    // 根键 → (根元信息, 事项键 → 节点)
    final rootMeta = <String, ({String label, int? color})>{};
    final rootTotals = <String, Duration>{};
    final activitiesByRoot = <String, Map<String, SelectionNode>>{};

    for (final slice in slices) {
      if (slice.duration <= Duration.zero) continue;
      final rootId = slice.rootCategoryId;
      final rootKey =
          rootId == null ? selectionUnassignedKey : selectionCategoryKey(rootId);
      if (!rootMeta.containsKey(rootKey)) {
        final category = rootId == null ? null : categoryById[rootId];
        rootMeta[rootKey] = (
          label: category?.name ?? unassignedLabel,
          color: rootId == null
              ? AppConstants.defaultActivityColor
              : (category?.color ?? AppConstants.defaultActivityColor),
        );
      }
      final actKey = selectionActivityKey(slice.activityId);
      final leaf = SelectionNode(
        key: actKey,
        label: slice.activityLabel.trim().isEmpty
            ? unknownActivityLabel
            : slice.activityLabel.trim(),
        color: slice.activityColor,
        duration: slice.duration,
        activityId: slice.activityId,
      );
      final inner = activitiesByRoot.putIfAbsent(rootKey, () => {});
      final current = inner[actKey];
      inner[actKey] = current == null ? leaf : current.plus(slice.duration);
      rootTotals[rootKey] = (rootTotals[rootKey] ?? Duration.zero) + slice.duration;
    }

    final nodes = <SelectionNode>[];
    for (final entry in rootMeta.entries) {
      final children = activitiesByRoot[entry.key]!.values.toList()
        ..sort((a, b) {
          final byDuration = b.duration.compareTo(a.duration);
          // 等时长用 key 兜底：Map 迭代序不应成为可见顺序。
          return byDuration != 0 ? byDuration : a.key.compareTo(b.key);
        });
      nodes.add(
        SelectionNode(
          key: entry.key,
          label: entry.value.label,
          color: entry.value.color,
          duration: rootTotals[entry.key] ?? Duration.zero,
          children: children,
        ),
      );
    }
    // 根按时长降序；未分配固定置底（自反性：同一节点比较返回 0）。
    nodes.sort((a, b) {
      final aUnassigned = a.key == selectionUnassignedKey;
      final bUnassigned = b.key == selectionUnassignedKey;
      if (aUnassigned != bUnassigned) return aUnassigned ? 1 : -1;
      final byDuration = b.duration.compareTo(a.duration);
      return byDuration != 0 ? byDuration : a.key.compareTo(b.key);
    });
    return nodes;
  }

  /// 按选中集合聚合（纯函数，无 IO）。
  ///
  /// 混合粒度规则：
  /// - 事项键（`act:<id>`）被选中 → 该事项单独成组；
  /// - 否则若其根分类键（`cat:<id>` / `unassigned`）被选中 → 归入该分类组；
  /// - 两者都未选中 → 不计入。
  ///
  /// **空集 = 全未选中 = 结果为空**（不是"全选"）：页面首次渲染传的是
  /// 树的全选集合，用户点「清空」后传空集，必须真的什么都不显示。
  List<StatsGroupRow> aggregate(
    List<StatsEntrySlice> slices, {
    required Set<String> selectedNodes,
    Map<String, ActivityCategory> categoryById = const {},
    String unassignedLabel = unassignedCategoryLabel,
    String unknownActivityLabel = unknownActivityLabelFallback,
  }) {
    final totals = <String, Duration>{};
    final counts = <String, int>{};
    final labels = <String, String>{};
    final colors = <String, int>{};
    if (selectedNodes.isEmpty) return const [];

    for (final slice in slices) {
      if (slice.duration <= Duration.zero) continue;
      final key = _selectedGroupKey(slice, selectedNodes);
      if (key == null) continue;
      final actKey = selectionActivityKey(slice.activityId);
      final rootId = slice.rootCategoryId;
      totals[key] = (totals[key] ?? Duration.zero) + slice.duration;
      counts[key] = (counts[key] ?? 0) + 1;
      labels.putIfAbsent(
        key,
        () => key == actKey
            ? (slice.activityLabel.trim().isEmpty
                ? unknownActivityLabel
                : slice.activityLabel.trim())
            : (rootId == null
                ? unassignedLabel
                : (categoryById[rootId]?.name ?? unassignedLabel)),
      );
      colors.putIfAbsent(
        key,
        () => key == actKey
            ? slice.activityColor
            : (rootId == null
                ? AppConstants.defaultActivityColor
                : (categoryById[rootId]?.color ??
                    AppConstants.defaultActivityColor)),
      );
    }

    final rows = [
      for (final entry in totals.entries)
        StatsGroupRow(
          id: entry.key,
          label: labels[entry.key] ?? '',
          totalDuration: entry.value,
          count: counts[entry.key] ?? 0,
          color: colors[entry.key] ?? AppConstants.defaultActivityColor,
        ),
    ];
    // 稳定排序：时长降序 + label 升序（相同数据行序确定，便于测试复现）。
    rows.sort((a, b) {
      final byDuration = b.totalDuration.compareTo(a.totalDuration);
      if (byDuration != 0) return byDuration;
      return a.label.compareTo(b.label);
    });
    return rows;
  }

  /// 范围切片 → 按日堆叠柱图数据（纯函数，无 IO）。
  ///
  /// 口径：
  /// - **按切片实际占据的时间分摊到各日**：切片可能跨午夜（运行中条目尚未
  ///   滚转、外部导入的长时间段等），整段记到起始日会让前一天虚高、后一天
  ///   缺失。此处按 `[startAt, startAt+duration)` 与每日边界求交后分别累加；
  /// - **范围内每一天都产出**（含零时长的空日）：周/月视图里"某天没记录"
  ///   本身是信息，省略该日会让人误以为少了一天、也让柱间距不均匀；
  /// - 段按**活动**拆（不同事项不同色），全范围时长 top [topActivities] 之外
  ///   合并为一段 [othersLabel]；
  /// - 日升序；日内段按时长降序，「其他」固定置底。
  List<StatsBarDay> buildBarDays(
    List<StatsEntrySlice> slices, {
    DateTime? rangeStart,
    DateTime? rangeEnd,
    int topActivities = 8,
    String othersLabel = '其他',
    String unknownActivityLabel = unknownActivityLabelFallback,
    int othersColor = 0xffa1a1aa,
  }) {
    // 全范围每活动累计（决定 top N）与元信息。
    final activityTotals = <String, Duration>{};
    final activityLabels = <String, String>{};
    final activityColors = <String, int>{};
    for (final slice in slices) {
      if (slice.duration <= Duration.zero) continue;
      activityTotals[slice.activityId] =
          (activityTotals[slice.activityId] ?? Duration.zero) + slice.duration;
      activityLabels[slice.activityId] = slice.activityLabel.trim().isEmpty
          ? unknownActivityLabel
          : slice.activityLabel.trim();
      activityColors[slice.activityId] = slice.activityColor;
    }
    final ranked = activityTotals.keys.toList()
      ..sort((a, b) {
        final byDuration =
            activityTotals[b]!.compareTo(activityTotals[a]!);
        return byDuration != 0 ? byDuration : a.compareTo(b);
      });
    final topIds = ranked.take(topActivities).toSet();

    // 日 → 活动 id → 时长
    final byDay = <DateTime, Map<String, Duration>>{};
    for (final slice in slices) {
      if (slice.duration <= Duration.zero) continue;
      final end = slice.startAt.add(slice.duration);
      var cursor = slice.startAt;
      while (cursor.isBefore(end)) {
        // 下一本地零点（DST 安全：用日历日 +1 而非固定 24h）。
        final dayEnd =
            DateTime(cursor.year, cursor.month, cursor.day + 1);
        final segmentEnd = end.isBefore(dayEnd) ? end : dayEnd;
        final span = segmentEnd.difference(cursor);
        if (span > Duration.zero) {
          final day = DateTime(cursor.year, cursor.month, cursor.day);
          final inner = byDay.putIfAbsent(day, () => {});
          inner[slice.activityId] =
              (inner[slice.activityId] ?? Duration.zero) + span;
        }
        cursor = segmentEnd;
      }
    }

    // 范围边界：未传则退化为"有数据的日"（供只关心分布、不要求补齐的调用方）。
    //
    // 终点是**半开区间右界**：`rangeEnd` 非零点（自定义区间 15:00）时当天
    // 仍有部分时段要统计，故向上取整到次日零点；只看日期的调用方传 00:00
    // 时取整结果不变。
    final dayKeys = <DateTime>{...byDay.keys};
    final start = rangeStart == null
        ? null
        : DateTime(rangeStart.year, rangeStart.month, rangeStart.day);
    final endExclusive = rangeEnd == null
        ? null
        : DateTime(rangeEnd.year, rangeEnd.month, rangeEnd.day)
            .add(rangeEnd.hour == 0 &&
                    rangeEnd.minute == 0 &&
                    rangeEnd.second == 0 &&
                    rangeEnd.millisecond == 0 &&
                    rangeEnd.microsecond == 0
                ? Duration.zero
                : const Duration(days: 1));
    if (start != null && endExclusive != null) {
      var cursor = start;
      while (cursor.isBefore(endExclusive)) {
        dayKeys.add(cursor);
        cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
      }
    }

    final days = dayKeys.toList()..sort();
    return [
      for (final day in days) _barDayOf(
        day,
        byDay[day] ?? const {},
        topIds: topIds,
        activityLabels: activityLabels,
        activityColors: activityColors,
        othersLabel: othersLabel,
        unknownActivityLabel: unknownActivityLabel,
        othersColor: othersColor,
      ),
    ];
  }

  static StatsBarDay _barDayOf(
    DateTime day,
    Map<String, Duration> perActivity, {
    required Set<String> topIds,
    required Map<String, String> activityLabels,
    required Map<String, int> activityColors,
    required String othersLabel,
    required String unknownActivityLabel,
    required int othersColor,
  }) {
    final segments = <StatsBarSegment>[];
    var others = Duration.zero;
    var total = Duration.zero;
    final entries = perActivity.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    for (final entry in entries) {
      total += entry.value;
      if (topIds.contains(entry.key)) {
        segments.add(
          StatsBarSegment(
            label: activityLabels[entry.key] ?? unknownActivityLabel,
            color: activityColors[entry.key] ??
                AppConstants.defaultActivityColor,
            duration: entry.value,
          ),
        );
      } else {
        others += entry.value;
      }
    }
    // 日内段按时长降序（上面已按此序插入），「其他」固定置底并打上标记。
    if (others > Duration.zero) {
      segments.add(
        StatsBarSegment(
          label: othersLabel,
          color: othersColor,
          duration: others,
          isOthers: true,
        ),
      );
    }
    return StatsBarDay(
      day: day,
      segments: List<StatsBarSegment>.unmodifiable(segments),
      total: total,
    );
  }

  /// 按选中集合筛出**参与统计**的切片（柱图/总计/明细与分组同口径）。
  ///
  /// 命中条件：事项键被选中，或该条目所属根分类键被选中。空集 = 全未选中
  /// → 返回空。与 [aggregate] 共用 [_selectedGroupKey] 判定，保证
  /// "图上有的都在合计里"。
  List<StatsEntrySlice> selectSlices(
    List<StatsEntrySlice> slices,
    Set<String> selectedNodes,
  ) {
    if (selectedNodes.isEmpty) return const [];
    return [
      for (final slice in slices)
        if (slice.duration > Duration.zero &&
            _selectedGroupKey(slice, selectedNodes) != null)
          slice,
    ];
  }

  /// 切片的归属组键：事项键优先，否则根分类键；两者都未选中返回 null。
  ///
  /// 这是 `aggregate` 与 `selectSlices` 的唯一判定入口——口径扩展只改这一处。
  static String? _selectedGroupKey(
    StatsEntrySlice slice,
    Set<String> selectedNodes,
  ) {
    final actKey = selectionActivityKey(slice.activityId);
    if (selectedNodes.contains(actKey)) return actKey;
    final rootId = slice.rootCategoryId;
    final rootKey =
        rootId == null ? selectionUnassignedKey : selectionCategoryKey(rootId);
    return selectedNodes.contains(rootKey) ? rootKey : null;
  }

  /// 主分类祖先链（根 → … → 自身，含自身）：沿 parentId 向上，visited 防环、
  /// 悬空父（已删/不存在）即停。
  static List<String> _ancestorChain(
    String categoryId,
    Map<String, ActivityCategory> categoryById,
  ) {
    final chain = <String>[];
    final visited = <String>{};
    String? current = categoryId;
    while (current != null &&
        categoryById.containsKey(current) &&
        visited.add(current)) {
      chain.insert(0, current);
      current = categoryById[current]!.parentId;
    }
    return chain;
  }
}
