import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../components/activity_color_dot.dart';
import '../components/page_frame.dart';
import '../components/selection_tree.dart';
import '../components/share_pie_chart.dart';
import '../components/state_views.dart';
import '../components/tnum_text.dart';
import '../constants/app_constants.dart';
import '../constants/layout.dart';
import '../constants/theme_tokens.dart' show ActivityPalette;
import '../l10n/app_localizations.dart';
import '../providers/data.dart';
import '../providers/engines.dart';
import '../providers/foundation.dart';
import '../stores/category_store.dart';
import '../stores/settings_store.dart';
import '../utils/day_metrics.dart';
import '../utils/result.dart';
import '../utils/time_format.dart';
import '../utils/uncovered_time.dart';
import '../viewmodels/activity_category.dart';
import '../viewmodels/profile_settings.dart';
import '../viewmodels/selection_tree.dart';
import '../viewmodels/time_entry.dart';

/// 今日页（契约 §4.2）——任意日期查看 + 活动数指标 + 分类选择 + 占比饼图。
///
/// 布局（用户 2026-12-01 定稿）：左右分块。
/// - 左栏：顶部指标卡行（活动数 + 每个已选项一张独立卡），下方左分类选择、
///   右占比饼图；
/// - 右栏：时间线预览（宽屏）。
///
/// 口径：
/// - 条目时长按当日裁剪（跨 0 点起点钳制到当日零点，运行中截至 now）；
/// - 分类归属按**当前归属**（活动的主分类的根祖先）；条目名/色展示用快照；
/// - 饼图与指标随左侧选择联动：对每条记录取**最具体的已选中节点**——活动
///   自身被选中则独立成片，否则并入其根分类片，都未选中则不计入。
///   即「选了子活动就把它从分类里剔出来单独显示，但仍在同一块中」。
/// - 仅支持根分类 + 活动两级切片：子分类（孙层）当前不单独成片，与页面
///   一贯的「按根分类归并」口径一致；要支持深层嵌套需另开需求。
class TodayPage extends ConsumerStatefulWidget {
  const TodayPage({super.key});

  @override
  ConsumerState<TodayPage> createState() => _TodayPageState();
}

class _TodayPageState extends ConsumerState<TodayPage> {
  AppLocalizations get l10n => AppLocalizations.of(context)!;

  /// null = 跟随“今天”：跨午夜后 [currentDayProvider] 翻日，页面与查询键
  /// 一起前移（旧实现把日期固定在 initState，午夜后页面停留昨日而 store
  /// 已滚到新日，两个事实源指向不同天）。
  DateTime? _selectedDay;

  /// 选择集（节点键：`cat:<rootId>` / `act:<activityId>` / `unassigned`）。
  /// null = 默认全选（当日出现过的全部根分类与未分配）；用户一旦切换即
  /// 落成显式集合，之后新增的分类不会自动进入选择。
  Set<String>? _selection;

  /// 收起过的根分类。树是每次 build 从数据重建的，用「不在集合 = 展开」
  /// 表达默认展开，避免依赖初始化时的快照。
  final Set<String> _collapsed = {};

  /// 树是否只显示当日有记录的节点（默认 false = 列出全部分类与事项）。
  ///
  /// 默认列全部让用户先看到结构再筛选；切到「仅有记录」后树回到只看当天
  /// 用到的节点。选中集不随开关变化——隐藏的节点仍保留在 [_selection] 里，
  /// 切回来时勾选状态还在。
  bool _onlyRecorded = false;

  /// 饼图是否隐藏「无事项」片（图表级开关；树上的该节点仍保留）。
  bool _hideUncoveredInChart = false;

  DateTime get _today => ref.watch(currentDayProvider);
  DateTime get _day => _selectedDay ?? _today;

  static DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  void _changeDay(DateTime date) {
    setState(() => _selectedDay = _dateOnly(date));
  }

  void _backToToday() {
    setState(() => _selectedDay = null);
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _day,
      firstDate: DateTime.now().subtract(const Duration(days: 365 * 3)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked != null && mounted) _changeDay(picked);
  }

  /// 变更桥接：分类树/设置是普通服务对象，由 provider 变更计数驱动重建，
  /// build 里 watch 变更计数保证重建，方法体经 read 取当前快照。
  CategoryStore get _categories => ref.read(categoryStoreProvider);
  SettingsStore get _settings => ref.read(settingsStoreProvider);

  // ---------------------------------------------------------------------------
  // 归类计算
  // ---------------------------------------------------------------------------

  /// 条目在 [dayStart, dayStart+1day) 窗口内的时长（双向裁剪）。
  ///
  /// 上界裁剪是 main 上 7bb5889 的修复语义：跨夜条目只计当日部分；运行中
  /// 条目看**历史日**时不能按"到现在"算（否则隔天未结束的一条会让历史日
  /// 总时长凭空多出十几小时）。此处与 computeDayMetrics(dayEnd:) 同口径。
  static Duration _entryClamp(TimeEntry e, DateTime dayStart, DateTime now) {
    final dayEnd = DateTime(dayStart.year, dayStart.month, dayStart.day + 1);
    final start = e.startAt.isBefore(dayStart) ? dayStart : e.startAt;
    var end = e.endAt ?? now;
    if (end.isAfter(dayEnd)) end = dayEnd;
    return end.isAfter(start) ? end.difference(start) : Duration.zero;
  }

  String? _primaryOf(String activityId) {
    for (final link in _categories.links) {
      if (link.activityId == activityId) return link.categoryId;
    }
    return null;
  }

  /// 分类 → 其根分类 id。
  ///
  /// **自身是根时返回自身**（[CategoryStore.ancestorChains] 对根分类是空链，
  /// 早先返回 null 会把"直接挂在根分类下的事项"误归到「未分配」——
  /// 树改成列出全部分类后该错误会让有记录的根分类显示为空、记录落到未分配）。
  String? _rootById(String? primary) {
    if (primary == null) return null;
    final chain = _categories.ancestorChains[primary] ?? const [];
    return chain.isEmpty ? primary : chain.first;
  }

  /// 一条记录归属的根节点键（无分类 → 未分配节点）。
  String _rootKeyOf(TimeEntry e) {
    final root = _rootById(_primaryOf(e.activityId));
    return root == null
        ? selectionUnassignedKey
        : selectionCategoryKey(root);
  }

  /// 当日分类树：根分类 → 当日活动。
  ///
  /// 默认列出**库里全部分类与事项**（无记录的显示 0）；[_onlyRecorded] 为真
  /// 时只保留当日有记录的节点。末尾恒挂「无事项」节点（当天未被条目覆盖的
  /// 时段），它不是一个真实分类，只用于让饼图分母包含完整时间。
  List<SelectionNode> _buildTree(List<TimeEntry> entries, DateTime now) {
    final roots = <String, Map<String, SelectionNode>>{};
    final rootTotals = <String, Duration>{};
    final unassignedActivities = <String, SelectionNode>{};
    var unassignedTotal = Duration.zero;
    for (final e in entries) {
      final d = _entryClamp(e, _day, now);
      final key = _rootKeyOf(e);
      // 统一用**节点键**（`act:<id>`）做 map 键：补齐循环也用这个键，
      // 用原始 activityId 会导致同一事项出现两行（有记录的一行 + 0 时长一行）。
      final actKey = selectionActivityKey(e.activityId);
      final node = SelectionNode(
        key: actKey,
        label: e.activityNameSnapshot,
        color: e.activityColorSnapshot,
        duration: d,
        activityId: e.activityId,
      );
      if (key == selectionUnassignedKey) {
        unassignedTotal += d;
        final cur = unassignedActivities[actKey];
        unassignedActivities[actKey] = cur == null ? node : cur.plus(d);
        continue;
      }
      final inner = roots.putIfAbsent(key, () => {});
      final cur = inner[actKey];
      inner[actKey] = cur == null ? node : cur.plus(d);
      rootTotals[key] = (rootTotals[key] ?? Duration.zero) + d;
    }

    if (!_onlyRecorded) {
      // 补齐全部分类（无记录的根也列出，时长 0）。
      for (final category in _categories.all) {
        final rootId = _rootIdOfCategory(category.id);
        final key = selectionCategoryKey(rootId);
        roots.putIfAbsent(key, () => {});
        rootTotals.putIfAbsent(key, () => Duration.zero);
      }
      // 补齐全部事项：按主分类挂到对应根（无主分类的略过，避免误导性地
      // 塞进"未分配"——未分配是"当天的事实记录"，不是活动归属）。
      for (final activity in ref.read(activitiesProvider).value ?? const []) {
        if (activity.isUnassigned) continue;
        final primary = _primaryOf(activity.id);
        if (primary == null) continue;
        final key = selectionCategoryKey(_rootIdOfCategory(primary));
        final inner = roots.putIfAbsent(key, () => {});
        inner.putIfAbsent(
          selectionActivityKey(activity.id),
          () => SelectionNode(
            key: selectionActivityKey(activity.id),
            label: activity.name,
            color: activity.color,
            duration: Duration.zero,
            activityId: activity.id,
          ),
        );
        rootTotals.putIfAbsent(key, () => Duration.zero);
      }
    }

    final out = <SelectionNode>[];
    for (final entry in roots.entries) {
      final children = entry.value.values.toList()
        ..sort((a, b) {
          final byDuration = b.duration.compareTo(a.duration);
          return byDuration != 0 ? byDuration : a.key.compareTo(b.key);
        });
      final id = selectionCategoryIdOf(entry.key) ?? entry.key;
      out.add(
        SelectionNode(
          key: entry.key,
          label: _categories.categoryById[id]?.name ?? '',
          color: _categories.categoryById[id]?.color,
          duration: rootTotals[entry.key] ?? Duration.zero,
          children: children,
        ),
      );
    }
    out.sort((a, b) {
      final byDuration = b.duration.compareTo(a.duration);
      return byDuration != 0 ? byDuration : a.key.compareTo(b.key);
    });
    // 未分配置底（与旧分组列表一致）。
    if (unassignedActivities.isNotEmpty) {
      final children = unassignedActivities.values.toList()
        ..sort((a, b) => b.duration.compareTo(a.duration));
      out.add(
        SelectionNode(
          key: selectionUnassignedKey,
          label: l10n.unassignedActivity,
          color: 0xffa1a1aa,
          duration: unassignedTotal,
          children: children,
        ),
      );
    }
    // 「无事项」：当天已过去部分里没有被任何条目覆盖的时长（含首尾空白）。
    final uncovered = _uncoveredOfDay(entries, now);
    if (uncovered > Duration.zero) {
      out.add(
        SelectionNode(
          key: selectionUncoveredKey,
          label: l10n.todayUncovered,
          color: AppConstants.uncoveredTimeColor,
          duration: uncovered,
        ),
      );
    }
    return out;
  }

  /// 某分类的根分类 id（沿 parentId 上溯；自身是根时返回自己）。
  String _rootIdOfCategory(String categoryId) {
    final chain = _categories.ancestorChains[categoryId] ?? const [];
    return chain.isEmpty ? categoryId : chain.first;
  }

  /// 当天未被条目覆盖的时长（裁到"今天 = now、过去 = 整天、未来 = 0"）。
  Duration _uncoveredOfDay(List<TimeEntry> entries, DateTime now) {
    final dayStart = DateTime(_day.year, _day.month, _day.day);
    final dayEnd = DateTime(_day.year, _day.month, _day.day + 1);
    final effectiveEnd = now.isBefore(dayStart)
        ? dayStart
        : (now.isBefore(dayEnd) ? now : dayEnd);
    return uncoveredDuration(
      [for (final e in entries) (e.startAt, e.endAt ?? now)],
      windowStart: dayStart,
      windowEnd: dayEnd,
      effectiveEnd: effectiveEnd,
    );
  }

  /// 默认全选 = 全部根节点键。
  Set<String> _defaultSelection(List<SelectionNode> tree) => {
    for (final n in tree) n.key,
  };

  /// 切片 + 活动数：一次遍历，口径完全一致（避免两个数字打架）。
  ///
  /// [dayStart] 显式传入而非取 `_day`：前日对比要用前一日的日边界裁剪，
  /// 否则跨零点条目会按今日零点算出错误时长（只影响活动数时的误差虽小，
  /// 但口径必须与"当日"同源）。
  ///
  /// 「无事项」节点被选中时补一片：当天已过去部分里未被条目覆盖的时长。
  /// 它让饼图分母 = 完整已过去时间，与树上该节点的时长严格同源。
  _SliceResult _slice(
    List<TimeEntry> entries,
    DateTime now,
    Set<String> selection, {
    DateTime? dayStart,
  }) {
    final clipStart = dayStart ?? _day;
    final sums = <String, Duration>{};
    final labels = <String, String>{};
    final colors = <String, int?>{};
    final activities = <String>{};
    for (final e in entries) {
      final d = _entryClamp(e, clipStart, now);
      // 跨日扩展的条目在本日无有效时长（如只在次日有交集）→ 不计入。
      if (d == Duration.zero) continue;
      final actKey = selectionActivityKey(e.activityId);
      final rootKey = _rootKeyOf(e);
      final String key;
      if (selection.contains(actKey)) {
        key = actKey;
      } else if (selection.contains(rootKey)) {
        key = rootKey;
      } else {
        continue;
      }
      sums[key] = (sums[key] ?? Duration.zero) + d;
      activities.add(e.activityId);
      if (!labels.containsKey(key)) {
        labels[key] = key == actKey
            ? e.activityNameSnapshot
            : key == selectionUnassignedKey
            ? l10n.unassignedActivity
            : _categories.categoryById[selectionCategoryIdOf(key)]?.name ?? '';
        colors[key] = key == actKey
            ? e.activityColorSnapshot
            : key == selectionUnassignedKey
            ? ActivityPalette.unassigned
            : _categories.categoryById[selectionCategoryIdOf(key)]?.color;
      }
    }
    // 「无事项」片：只有选中该节点时计入（默认全选包含它）。
    if (selection.contains(selectionUncoveredKey)) {
      final uncovered = _uncoveredOfDay(entries, now);
      if (uncovered > Duration.zero) {
        sums[selectionUncoveredKey] = uncovered;
        labels[selectionUncoveredKey] = l10n.todayUncovered;
        colors[selectionUncoveredKey] = AppConstants.uncoveredTimeColor;
      }
    }
    final sorted = sums.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    List<(String, Color, Duration)> build({required bool withUncovered}) {
      final filtered = withUncovered
          ? sorted
          : [
              for (final e in sorted)
                if (e.key != selectionUncoveredKey) e,
            ];
      final top = filtered.take(8).toList();
      var others = Duration.zero;
      for (final e in filtered.skip(8)) {
        others += e.value;
      }
      return [
        for (final e in top)
          (labels[e.key] ?? '', Color(colors[e.key] ?? 0xffa1a1aa), e.value),
        if (others > Duration.zero)
          (l10n.stLegendOther, const Color(0xffa1a1aa), others),
      ];
    }

    return _SliceResult(
      slices: build(withUncovered: true),
      slicesWithoutUncovered: build(withUncovered: false),
      activityCount: activities.length,
      durations: sums,
    );
  }

  // ---------------------------------------------------------------------------
  // 选择动作
  // ---------------------------------------------------------------------------

  void _toggle(List<SelectionNode> tree, String key) {
    setState(() {
      final current = _selection ?? _defaultSelection(tree);
      final next = {...current};
      next.contains(key) ? next.remove(key) : next.add(key);
      _selection = next;
    });
  }

  void _selectAll(List<SelectionNode> tree) {
    setState(() => _selection = _defaultSelection(tree));
  }

  void _clearSelection() {
    setState(() => _selection = {});
  }

  // ---------------------------------------------------------------------------
  // 常驻指标（用户显式配置，不随筛选联动）
  // ---------------------------------------------------------------------------

  /// 活动 id → 其全部分类 id（主 + 副），供「某分类时长」归并判定。
  Set<String> _categoryIdsOf(String activityId) {
    final out = <String>{};
    for (final link in _categories.links) {
      if (link.activityId == activityId) out.add(link.categoryId);
    }
    return out;
  }

  /// 库内仍存在的活动 id 集合（判定配置项是否已失效）。
  Set<String> _knownActivityIds() {
    final list = ref.read(activitiesProvider).value;
    if (list == null) return const {};
    return {for (final a in list) a.id};
  }

  /// 写入常驻指标列表（走 SettingsStore.save → LWW + undo + 同步）。
  Future<void> _savePinned(List<PinnedMetric> next) async {
    final current = _settings.current;
    if (current == null) return;
    final result = await _settings.save(
      current.copyWith(
        pinnedMetrics: next.take(ProfileSettings.maxPinnedMetrics).toList(),
      ),
    );
    if (!mounted) return;
    if (result case AppFailure<void> failure) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(failure.message)),
      );
    }
  }

  Future<void> _removeMetric(PinnedMetric metric) {
    final current = _settings.current?.pinnedMetrics ?? const <PinnedMetric>[];
    return _savePinned([
      for (final m in current)
        if (m.key != metric.key) m,
    ]);
  }

  /// 「＋ 添加指标」弹层：内置三项 + 分类树 + 活动列表。
  Future<void> _showAddMetricSheet(
    List<SelectionNode> tree,
    List<PinnedMetric> pinned,
  ) async {
    final current = pinned.isEmpty
        ? ProfileSettings.defaultPinnedMetrics
        : pinned;
    final taken = {for (final m in current) m.key};
    final picked = await showModalBottomSheet<PinnedMetric?>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.75,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              0,
              AppSpacing.lg,
              AppSpacing.lg,
            ),
            child: _AddMetricSheet(
              l10n: l10n,
              tree: tree,
              categories: _categories,
              knownActivityIds: _knownActivityIds(),
              takenKeys: taken,
            ),
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await _savePinned([...current, picked]);
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final day = _day;
    // 变更桥接：分类树/设置变更经 provider 计数触发重建。
    ref.watch(categoryChangeProvider);
    ref.watch(settingsChangeProvider);
    final isToday = day == _today;
    final entriesAsync = ref.watch(dayEntriesProvider(day));
    final previousDay = DateTime(day.year, day.month, day.day - 1);
    final previousAsync = ref.watch(dayEntriesProvider(previousDay));
    final entries = entriesAsync.value;
    if (entries == null) {
      if (entriesAsync.hasError) {
        return ErrorStateView(
          message: l10n.timerLoadFailed,
          onRetry: () => ref.invalidate(dayEntriesProvider(day)),
        );
      }
      return const LoadingStateView();
    }
    // 运行中条目的时长随时间增长：仅当存在运行中条目时才订阅 1Hz tick
    //（空闲时不重建整页）。
    final hasRunning = entries.any((e) => e.endAt == null);
    final now = hasRunning ? ref.watch(clockTickProvider) : DateTime.now();
    final previousEntries = previousAsync.value;

    final header = _TodayHeader(
      l10n: l10n,
      day: day,
      isToday: isToday,
      onPrev: () => _changeDay(day.subtract(const Duration(days: 1))),
      onNext: () => _changeDay(day.add(const Duration(days: 1))),
      onPick: _pickDate,
      onToday: _backToToday,
    );

    final unassignedId = ref.watch(unassignedActivityIdProvider).value;
    final tree = _buildTree(entries, now);
    final selection = _selection ?? _defaultSelection(tree);
    final result = _slice(entries, now, selection);

    // 常驻指标：用户配置的列表，**不随左侧筛选联动**（始终全天口径）。
    // 空配置时兜底显示「活动数」，避免老库升级后顶部一片空白。
    final pinned = _settings.current?.pinnedMetrics ?? const <PinnedMetric>[];
    final metrics = computePinnedMetrics(
      entries,
      dayStart: day,
      now: now,
      pinned: pinned.isEmpty ? ProfileSettings.defaultPinnedMetrics : pinned,
      categoryIdsOfActivity: _categoryIdsOf,
      descendantsOf: (id) => _categories.descendantsOf[id] ?? const {},
      knownCategoryIds: _categories.categoryById.keys.toSet(),
      knownActivityIds: _knownActivityIds(),
      unassignedActivityId: unassignedId,
    );
    final previousMetrics = previousEntries == null
        ? null
        : computePinnedMetrics(
            previousEntries,
            dayStart: previousDay,
            now: now,
            pinned: pinned.isEmpty ? ProfileSettings.defaultPinnedMetrics : pinned,
            categoryIdsOfActivity: _categoryIdsOf,
            descendantsOf: (id) => _categories.descendantsOf[id] ?? const {},
            knownCategoryIds: _categories.categoryById.keys.toSet(),
            knownActivityIds: _knownActivityIds(),
            unassignedActivityId: unassignedId,
          );

    final previewEntries = entries.where((e) {
      final actKey = selectionActivityKey(e.activityId);
      return selection.contains(actKey) || selection.contains(_rootKeyOf(e));
    }).toList()..sort((a, b) => a.startAt.compareTo(b.startAt));

    final indicators = _IndicatorRow(
      l10n: l10n,
      metrics: metrics,
      previous: previousMetrics,
      categoryOf: (id) => _categories.categoryById[id],
      activityNameOf: (id) {
        final list = ref.read(activitiesProvider).value;
        if (list == null) return null;
        for (final a in list) {
          if (a.id == id) return a.name;
        }
        return null;
      },
      onRemove: _removeMetric,
      onAdd: () => _showAddMetricSheet(tree, pinned),
    );
    final sliceArea = _SliceArea(
      l10n: l10n,
      tree: tree,
      selection: selection,
      collapsed: _collapsed,
      slices: result.slices,
      slicesWithoutUncovered: result.slicesWithoutUncovered,
      onToggle: (key) => _toggle(tree, key),
      onToggleExpand: (key) => setState(() {
        _collapsed.contains(key)
            ? _collapsed.remove(key)
            : _collapsed.add(key);
      }),
      onAll: () => _selectAll(tree),
      onNone: _clearSelection,
      onlyRecorded: _onlyRecorded,
      onOnlyRecordedChanged: (v) => setState(() => _onlyRecorded = v),
      hideUncoveredInChart: _hideUncoveredInChart,
      onHideUncoveredChanged: (v) =>
          setState(() => _hideUncoveredInChart = v),
    );
    final preview = _TimelinePreview(
      l10n: l10n,
      entries: previewEntries,
      use24: _settings.current?.use24HourFormat ?? true,
      entryCount: previewEntries.length,
    );

    return PageFrame(
      maxWidth: AppContentWidth.today,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          Expanded(
            child: LayoutBuilder(
              builder: (context, c) {
                // 分块全部按**可用宽**判定（侧栏可拖到 360，只看窗口宽会误判）。
                // 三档：
                // - ≥1180：主区 + 右侧时间线预览（独立卡片块，间距 20）；
                // - 820–1180：预览落到主区下方整宽（不与树/饼图抢横向空间）；
                // - <820：全部竖排（契约 §4.2 允许紧凑档省略预览）。
                final w = c.maxWidth;
                final wide = w >= 1180;
                final withPreview = w >= 820;

                final mainBlock = Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    indicators,
                    const SizedBox(height: AppSpacing.lg),
                    sliceArea,
                  ],
                );

                if (!withPreview) {
                  return SingleChildScrollView(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: mainBlock,
                  );
                }

                if (!wide) {
                  // 中档：主区块 + 预览块纵向堆叠（两个独立块）。
                  return SingleChildScrollView(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        mainBlock,
                        const SizedBox(height: AppSpacing.lg),
                        preview,
                      ],
                    ),
                  );
                }

                // 宽档：Row 两栏——主区吃剩余宽，预览固定 340 独立成块。
                // 两栏等高：预览卡被拉伸到主区高度，卡内列表自己滚动
                //（此前预览只有 5 行、高度随内容，下方留一大片空白）。
                return SizedBox(
                  height: c.maxHeight,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.only(bottom: 24),
                          child: mainBlock,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.xl),
                      SizedBox(
                        width: 340,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 24),
                          child: preview,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// 切片结果：百分比图数据 + 活动数 + 每个节点自身的时长。
class _SliceResult {
  const _SliceResult({
    required this.slices,
    required this.slicesWithoutUncovered,
    required this.activityCount,
    required this.durations,
  });

  final List<(String, Color, Duration)> slices;

  /// 同上但剔除「无事项」节点（饼图开关用；百分比重算，不改变其他片）。
  final List<(String, Color, Duration)> slicesWithoutUncovered;

  final int activityCount;

  /// 节点键 → 该节点**自身**切片时长（子活动被单独选中时已扣除）。
  final Map<String, Duration> durations;
}

/// 顶部指标卡行：用户配置的常驻指标 + 末尾「＋ 添加」入口（Wrap 换行）。
///
/// 数据源是 `ProfileSettings.pinnedMetrics`，与左侧分类选择**完全解耦**：
/// 勾掉树里的分类不会让卡片增减（用户 2026-12-01 明确要求）。
class _IndicatorRow extends StatelessWidget {
  const _IndicatorRow({
    required this.l10n,
    required this.metrics,
    required this.previous,
    required this.categoryOf,
    required this.activityNameOf,
    required this.onRemove,
    required this.onAdd,
  });

  final AppLocalizations l10n;
  final List<MetricValue> metrics;

  /// 前一日同口径结果（null = 尚未加载），用于「较前日」对比。
  final List<MetricValue>? previous;

  /// 分类/活动查询（页面从 store / provider 注入，本组件不持有状态）。
  final ActivityCategory? Function(String id) categoryOf;
  final String? Function(String id) activityNameOf;

  final ValueChanged<PinnedMetric> onRemove;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        for (var i = 0; i < metrics.length; i++)
          _MetricCard(
            label: _labelOf(metrics[i].metric),
            value: metrics[i].resolved ? _valueOf(metrics[i]) : '—',
            color: _colorOf(metrics[i].metric),
            trailing: _deltaOf(context, metrics[i], i),
            onRemove: () => onRemove(metrics[i].metric),
            removeTooltip: l10n.todayRemove,
          ),
        _AddMetricCard(l10n: l10n, onTap: onAdd),
      ],
    );
  }

  String _labelOf(PinnedMetric metric) {
    switch (metric.kind) {
      case MetricKind.activityCount:
        return l10n.todayMetricActivityCount;
      case MetricKind.totalDuration:
        return l10n.todayMetricTotal;
      case MetricKind.restDuration:
        return l10n.todayMetricRest;
      case MetricKind.categoryDuration:
        final c = _categoriesOf(metric.targetId);
        return c?.name ?? l10n.todayMetricUnresolved;
      case MetricKind.activityDuration:
        return _activityNameOf(metric.targetId) ?? l10n.todayMetricUnresolved;
    }
  }

  String _valueOf(MetricValue value) {
    if (value.metric.kind == MetricKind.activityCount) {
      return '${value.count}';
    }
    return formatHms(value.duration);
  }

  /// 指标卡色点：分类/活动指标用其自身色，内置指标无色点。
  int? _colorOf(PinnedMetric metric) {
    switch (metric.kind) {
      case MetricKind.categoryDuration:
        return _categoriesOf(metric.targetId)?.color;
      case MetricKind.activityDuration:
        return null; // 活动色随条目快照，卡片不取（避免未加载时错色）
      case MetricKind.activityCount:
      case MetricKind.totalDuration:
      case MetricKind.restDuration:
        return metric.kind == MetricKind.restDuration ? 0xffa1a1aa : null;
    }
  }

  /// 「较前日」：计数用整数差、时长用时长差；目标未解析或无前日数据时不显示。
  Widget? _deltaOf(BuildContext context, MetricValue value, int index) {
    final prev = previous;
    if (prev == null || index >= prev.length) return null;
    if (!value.resolved || !prev[index].resolved) return null;
    final prevValue = prev[index];
    if (prevValue.metric.key != value.metric.key) return null; // 配置已变
    final Widget content;
    if (value.metric.kind == MetricKind.activityCount) {
      final delta = value.count - prevValue.count;
      content = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            delta >= 0
                ? Icons.arrow_upward_rounded
                : Icons.arrow_downward_rounded,
            size: 12,
            color: delta >= 0
                ? const Color(0xff10b981)
                : Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          Text(
            '${l10n.todayVsPrevious} ${delta.abs()}',
            style: TextStyle(
              fontSize: 10,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    } else {
      final delta = value.duration - prevValue.duration;
      content = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            delta >= Duration.zero
                ? Icons.arrow_upward_rounded
                : Icons.arrow_downward_rounded,
            size: 12,
            color: delta >= Duration.zero
                ? const Color(0xff10b981)
                : Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          Text(
            '${l10n.todayVsPrevious} ${formatHms(delta.abs())}',
            style: TextStyle(
              fontSize: 10,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    }
    return content;
  }

  ActivityCategory? _categoriesOf(String? id) =>
      id == null ? null : categoryOf(id);

  String? _activityNameOf(String? id) =>
      id == null ? null : activityNameOf(id);
}

/// 添加指标弹层内容：内置三项 + 分类/活动列表。
///
/// 点击任一行即返回该 [PinnedMetric]（由调用方负责写库）；已添加的项置灰
/// 不可重复添加（同 kind+target 只允许一张卡）。
class _AddMetricSheet extends StatelessWidget {
  const _AddMetricSheet({
    required this.l10n,
    required this.tree,
    required this.categories,
    required this.knownActivityIds,
    required this.takenKeys,
  });

  final AppLocalizations l10n;

  /// 当日分类树（根分类 → 当日活动），作为可选项的主要来源。
  final List<SelectionNode> tree;
  final CategoryStore categories;
  final Set<String> knownActivityIds;
  final Set<String> takenKeys;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget option({
      required String label,
      required PinnedMetric metric,
      int? color,
      String? subtitle,
    }) {
      final taken = takenKeys.contains(metric.key);
      return ListTile(
        dense: true,
        enabled: !taken,
        leading: color == null
            ? Icon(Icons.speed_rounded, size: 16, color: scheme.onSurfaceVariant)
            : ActivityColorDot(Color(color), size: 10),
        title: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            color: taken ? scheme.onSurfaceVariant : scheme.onSurface,
          ),
        ),
        subtitle: subtitle == null
            ? null
            : Text(subtitle, style: const TextStyle(fontSize: 11)),
        trailing: taken
            ? Text(
                l10n.todayMetricAdded,
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              )
            : const Icon(Icons.add_rounded, size: 16),
        onTap: taken ? null : () => Navigator.of(context).pop(metric),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.todayAddMetric,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          l10n.todayAddMetricHint,
          style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        // 内置三项
        option(
          label: l10n.todayMetricActivityCount,
          metric: const PinnedMetric(MetricKind.activityCount),
        ),
        option(
          label: l10n.todayMetricTotal,
          metric: const PinnedMetric(MetricKind.totalDuration),
        ),
        option(
          label: l10n.todayMetricRest,
          metric: const PinnedMetric(MetricKind.restDuration),
          color: 0xffa1a1aa,
        ),
        const Divider(height: 20),
        Text(
          l10n.todayMetricCategories,
          style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
        ),
        // 全部分类（含子目录；按树序展平，带缩进路径）
        for (final category in categories.all)
          option(
            label: _pathOf(category),
            metric: PinnedMetric(
              MetricKind.categoryDuration,
              targetId: category.id,
            ),
            color: category.color,
            subtitle: l10n.todayMetricIncludesChildren,
          ),
        const Divider(height: 20),
        Text(
          l10n.todayMetricActivities,
          style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
        ),
        for (final node in tree)
          for (final child in node.children)
            option(
              label: '${node.label} / ${child.label}',
              metric: PinnedMetric(
                MetricKind.activityDuration,
                targetId: child.activityId,
              ),
              color: child.color,
            ),
        const SizedBox(height: 8),
      ],
    );
  }

  /// 分类的完整路径（如「工作 / 项目A」），单层分类只返回自身名。
  String _pathOf(ActivityCategory category) =>
      categories.categoryPaths[category.id] ?? category.name;
}

/// 「＋ 添加指标」卡片：虚线边框，与指标卡同尺寸。
class _AddMetricCard extends StatelessWidget {
  const _AddMetricCard({required this.l10n, required this.onTap});

  final AppLocalizations l10n;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: _MetricCard.cardWidth,
        height: _MetricCard.cardHeight,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: scheme.outline),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add_rounded, size: 20, color: scheme.onSurfaceVariant),
            const SizedBox(height: 4),
            Text(
              l10n.todayAddMetric,
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

/// 指标/已选项统一卡片：**固定尺寸**，保证指标卡与已选卡大小一致。
///
/// 两种内容共用一张卡（此前「活动数」用 Column、「已选」用 Row，宽高各由
/// 内容撑开，并排时一大一小）。三行结构固定：
/// 首行 = 色点(可选) + 标签 + 移除(可选)，次行 = 数值，末行 = 对比(可选)。
/// 高度固定 88、宽度固定 168：Wrap 换行后仍是对齐的网格。
class _MetricCard extends StatelessWidget {
  const _MetricCard({
    required this.label,
    required this.value,
    this.color,
    this.trailing,
    this.onRemove,
    this.removeTooltip,
  });

  final String label;
  final String value;

  /// 已选项的色点；指标卡为 null（不画点，但保留同宽占位使文字基线对齐）。
  final int? color;

  /// 第三行对比信息（活动数「较前日 +6」）。
  final Widget? trailing;

  final VoidCallback? onRemove;
  final String? removeTooltip;

  static const double cardWidth = 168;
  static const double cardHeight = 88;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: cardWidth,
      height: cardHeight,
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 首行固定高 20：有 ✕ 与无 ✕ 的卡片首行等高。
          SizedBox(
            height: 20,
            child: Row(
              children: [
                if (color != null) ...[
                  ActivityColorDot(Color(color!), size: 8),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (onRemove != null)
                  Tooltip(
                    message: removeTooltip ?? '',
                    child: InkWell(
                      onTap: onRemove,
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Icons.close_rounded,
                          size: 13,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 2),
          // 数值行占满剩余高度，两种卡数值基线一致。
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: TnumText(
                  value,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
              ),
            ),
          ),
          if (trailing != null)
            SizedBox(
              height: 14,
              child: Align(alignment: Alignment.centerLeft, child: trailing),
            ),
        ],
      ),
    );
  }
}

/// 下方切片区：左分类选择树、右饼图（窄档上下堆叠）。
class _SliceArea extends StatelessWidget {
  const _SliceArea({
    required this.l10n,
    required this.tree,
    required this.selection,
    required this.collapsed,
    required this.slices,
    required this.slicesWithoutUncovered,
    required this.onToggle,
    required this.onToggleExpand,
    required this.onAll,
    required this.onNone,
    required this.onlyRecorded,
    required this.onOnlyRecordedChanged,
    required this.hideUncoveredInChart,
    required this.onHideUncoveredChanged,
  });

  final AppLocalizations l10n;
  final List<SelectionNode> tree;
  final Set<String> selection;
  final Set<String> collapsed;
  final List<(String, Color, Duration)> slices;

  /// 剔除「无事项」片后的切片（饼图开关用；百分比重算）。
  final List<(String, Color, Duration)> slicesWithoutUncovered;

  final ValueChanged<String> onToggle;
  final ValueChanged<String> onToggleExpand;
  final VoidCallback onAll;
  final VoidCallback onNone;

  /// 「仅显示有记录的」开关（树默认列出全部分类与事项）。
  final bool onlyRecorded;
  final ValueChanged<bool> onOnlyRecordedChanged;

  /// 饼图是否隐藏「无事项」片（树与指标卡不受影响）。
  final bool hideUncoveredInChart;
  final ValueChanged<bool> onHideUncoveredChanged;

  /// 切片区块高：树与饼图统一定高，左右两块等高对齐（此前各自按内容
  /// 撑高，树 320 / 饼图 300，高度参差）。
  static const double blockHeight = 340;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        // 树卡与饼图卡都按 flex 分配（此前树固定 240、饼图吃剩余，窗口
        // 变宽时只有饼图长大）。低于 640 时上下堆叠并把高度交给内容。
        final side = c.maxWidth >= 640;
        Widget buildTree({required bool fill}) => SelectionTree(
              title: l10n.todaySelectionTitle,
              nodes: tree,
              selection: selection,
              collapsed: collapsed,
              onToggle: onToggle,
              onToggleExpand: onToggleExpand,
              onAll: onAll,
              onNone: onNone,
              allLabel: l10n.stFilterAll,
              noneLabel: l10n.stFilterNone,
              hourUnit: l10n.unitHour,
              minuteUnit: l10n.unitMinute,
              fillHeight: fill,
              toggleLabel: l10n.todayOnlyRecorded,
              toggleValue: onlyRecorded,
              onToggleChanged: onOnlyRecordedChanged,
            );
        final treeCard = SizedBox(
          height: side ? blockHeight : null,
          child: buildTree(fill: side),
        );
        // 饼图卡：标题右侧挂「隐藏无事项」开关（只影响这张图，不改树/指标）。
        // 页面侧已经算好两份切片（含/不含无事项），这里按开关取一份即可——
        // 不要在组件里按标签过滤：标签随语言变化，用户也可能把事项叫「无事项」。
        final visibleSlices = hideUncoveredInChart
            ? slicesWithoutUncovered
            : slices;
        final pieToggle = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.stHideUncovered,
              style: TextStyle(
                fontSize: 10.5,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            SizedBox(
              height: 22,
              width: 32,
              child: FittedBox(
                fit: BoxFit.contain,
                child: Switch(
                  value: hideUncoveredInChart,
                  onChanged: onHideUncoveredChanged,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ],
        );
        final pieCard = SizedBox(
          height: side ? blockHeight : null,
          child: _Card(
            title: l10n.todayShareChart,
            fillHeight: side,
            trailing: pieToggle,
            // 空数据也进同一个环：SharePieChart 无切片时画空环占位，
            // 卡片骨架、环位置与有数据时一致（不再退化成一句提示）。
            child: Center(
              child: SharePieChart(
                slices: visibleSlices,
                hourUnit: l10n.unitHour,
                minuteUnit: l10n.unitMinute,
              ),
            ),
          ),
        );
        if (!side) {
          return Column(
            children: [
              buildTree(fill: false),
              const SizedBox(height: AppSpacing.lg),
              _Card(
                title: l10n.todayShareChart,
                trailing: pieToggle,
                // 空数据同宽档：空环占位，保持卡片骨架一致。
                child: SharePieChart(
                  slices: visibleSlices,
                  hourUnit: l10n.unitHour,
                  minuteUnit: l10n.unitMinute,
                ),
              ),
            ],
          );
        }
        // 树 2 : 饼图 3——饼图区要放环形 + 图例，占比大一些才不挤。
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: 2, child: treeCard),
            const SizedBox(width: AppSpacing.lg),
            Expanded(flex: 3, child: pieCard),
          ],
        );
      },
    );
  }
}

/// 分类选择树卡（根分类 → 当日活动；默认全选）。
/// 通用卡（标题 + 内容），与统计页图表卡同一样式。
///
/// [fillHeight] = true 时内容区 Expanded 吃满剩余高度（卡片被外层定高时，
/// 图表才不会浮在上半部、下方留大片空白）；false 时按内容撑高——无界高度
/// 里放 Expanded 会直接抛 "unbounded height constraints"。
class _Card extends StatelessWidget {
  const _Card({
    required this.title,
    required this.child,
    this.fillHeight = false,
    this.trailing,
  });

  final String title;
  final Widget child;
  final bool fillHeight;

  /// 标题右侧的附加控件（如「隐藏无事项」开关）；null = 只有标题。
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final action = trailing;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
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
              ?action,
            ],
          ),
          const SizedBox(height: 10),
          if (fillHeight) Expanded(child: child) else child,
        ],
      ),
    );
  }
}

/// 顶部日期栏：步进 + 日历 + 回到今天。
class _TodayHeader extends StatelessWidget {
  const _TodayHeader({
    required this.l10n,
    required this.day,
    required this.isToday,
    required this.onPrev,
    required this.onNext,
    required this.onPick,
    required this.onToday,
  });

  final AppLocalizations l10n;
  final DateTime day;
  final bool isToday;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onPick;
  final VoidCallback onToday;

  @override
  Widget build(BuildContext context) {
    final label = DateFormat('M月d日 EEE', 'zh').format(day);
    final compact = MediaQuery.sizeOf(context).width < 600;
    Widget step(VoidCallback cb, IconData i, String tip) => IconButton(
      tooltip: tip,
      visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
      icon: Icon(i, size: compact ? 20 : 24),
      onPressed: cb,
    );
    return Row(
      children: [
        step(onPrev, Icons.chevron_left_rounded, l10n.todayPrevDay),
        Flexible(
          child: LayoutBuilder(
            builder: (context, c) => FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: c.maxWidth >= 200 ? 26 : 22,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.5,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        step(onPick, Icons.calendar_month_outlined, l10n.todayPickDate),
        step(onNext, Icons.chevron_right_rounded, l10n.todayNextDay),
        if (!isToday)
          TextButton(onPressed: onToday, child: Text(l10n.todayBackToToday)),
        const Spacer(),
      ],
    );
  }
}

/// 右侧时间线列表：当日全部条目，卡内自上而下贯穿，超出可独立滚动。
///
/// 不再截断前 5 条、也不再有「查看完整时间线」跳转——右侧这一栏本身就是
/// 完整列表，翻完为止；高度不够时卡内滚动，不把整页顶长。
class _TimelinePreview extends StatelessWidget {
  const _TimelinePreview({
    required this.l10n,
    required this.entries,
    required this.use24,
    required this.entryCount,
  });

  final AppLocalizations l10n;
  final List<TimeEntry> entries;

  /// 12 小时制偏好（预览时刻曾硬编码 24h，与其余页面口径不一致）。
  final bool use24;

  /// 全量条数（筛选中生效的条目）。
  final int entryCount;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Row(
              children: [
                Text(
                  l10n.todayPreviewTitle,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                // 条数恒显示（0 条也写出来）：空日与有记录时是同一张卡，
                // 只是列表为空，不再换成整块空态提示。
                Text(
                  l10n.todayPreviewCount(entryCount),
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          // 与左侧主区同高的滚动区：宽档时父级给出确定高度，列表填满并
          // 可滚动；中档/窄档高度不受限时按内容铺开（不滚动）。
          Flexible(
            child: LayoutBuilder(
              builder: (context, c) {
                return ListView.builder(
                  padding: const EdgeInsets.only(right: 6, bottom: 4),
                  shrinkWrap: !c.hasBoundedHeight,
                  physics: c.hasBoundedHeight
                      ? const ClampingScrollPhysics()
                      : const NeverScrollableScrollPhysics(),
                  itemCount: entries.length,
                  itemBuilder: (context, i) =>
                      _PreviewRow(entry: entries[i], use24: use24),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _PreviewRow extends StatelessWidget {
  const _PreviewRow({required this.entry, required this.use24});

  final TimeEntry entry;
  final bool use24;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final start = formatClockOf(entry.startAt, use24: use24);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          _PreviewTime(start: start, use24: use24),
          const SizedBox(width: 10),
          ActivityColorDot(
            entry.activityColorSnapshot == null
                ? const Color(0xffa1a1aa)
                : Color(entry.activityColorSnapshot!),
            size: 10,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              entry.activityNameSnapshot,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          if (entry.isAuto)
            Icon(
              Icons.auto_awesome_rounded,
              size: 12,
              color: const Color(0xff0ea5e9),
            ),
          const SizedBox(width: 6),
          TnumText(
            formatHms(entry.durationUntil(DateTime.now())),
            style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _PreviewTime extends StatelessWidget {
  const _PreviewTime({required this.start, required this.use24});

  final String start;
  final bool use24;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 12 时制 "09:05 AM" 8 字符在 40px 内折行——按格式放宽。
    return SizedBox(
      width: use24 ? 40 : 56,
      child: TnumText(
        start,
        style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
      ),
    );
  }
}
