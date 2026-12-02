import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../components/activity_color_dot.dart';
import '../components/controls.dart' show AppChip;
import '../components/page_frame.dart';
import '../components/state_views.dart';
import '../components/tnum_text.dart';
import '../constants/layout.dart';
import '../l10n/app_localizations.dart';
import '../providers/data.dart';
import '../providers/engines.dart';
import '../providers/foundation.dart';
import '../stores/category_store.dart';
import '../stores/settings_store.dart';
import '../utils/time_format.dart';
import '../utils/day_metrics.dart';
import '../viewmodels/activity_category.dart';
import '../viewmodels/time_entry.dart';

/// 今日页（契约 §4.2）——任意日期查看 + 4 指标 + 分类分组聚合。
///
/// 口径（批次 3 与数据层统一前的暂定口径，代码注释即挂账单）：
/// - 总时长 = 当日条目时长（运行中截至 now，跨 0 点起点钳制到当日零点）；
/// - 专注 = 非"未分配"活动条目时长；休息 = "未分配"活动条目时长；
/// - 会话数 = 当日条目数（运行中计 1 条）；
/// - 分组按**当前归属**（活动的主分类，不变式 3：展示用快照、统计按当前归属）；
///   条目名/色展示用发生时刻快照。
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

  /// 当前筛选（主分类根 id 集合 + "__unassigned__" 伪选项；空 = 全部）。
  Set<String> _filters = {};
  final Set<String> _collapsed = {};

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

  // ---------------------------------------------------------------------------
  // 口径计算（暂定口径，挂账批次 3 数据层统一）
  // ---------------------------------------------------------------------------

  Duration _entryClamp(TimeEntry e, DateTime dayStart, DateTime now) {
    final start = e.startAt.isBefore(dayStart) ? dayStart : e.startAt;
    final end = e.endAt ?? now;
    return end.isAfter(start) ? end.difference(start) : Duration.zero;
  }

  /// 统一口径（lib/utils/day_metrics.dart，与计时页/统计一致）。
  ///
  /// 上界取 [dayStart] 的次日零点：跨夜条目只计当日部分，运行中条目看历史
  /// 日时不会按"到现在"虚增。
  DayMetrics _metrics(
    List<TimeEntry> entries,
    DateTime now,
    String? unassignedActivityId, {
    DateTime? dayStart,
  }) {
    final start = dayStart ?? _day;
    return computeDayMetrics(
      entries,
      dayStart: start,
      dayEnd: DateTime(start.year, start.month, start.day + 1),
      now: now,
      unassignedActivityId: unassignedActivityId,
    );
  }

  /// 变更桥接：分类树/设置是普通服务对象，由 provider 变更计数驱动重建，
  /// build 里 watch 变更计数保证重建，方法体经 read 取当前快照。
  CategoryStore get _categories => ref.read(categoryStoreProvider);
  SettingsStore get _settings => ref.read(settingsStoreProvider);

  String? _primaryOf(String activityId) {
    for (final link in _categories.links) {
      if (link.activityId == activityId) return link.categoryId;
    }
    return null;
  }

  String? _rootById(String? primary) {
    if (primary == null) return null;
    final chain = _categories.ancestorChains[primary] ?? const [];
    return chain.isEmpty ? null : chain.first;
  }

  String _groupLabel(String? rootId) {
    if (rootId == null) return l10n.unassignedActivity;
    final chain = _categories.ancestorChains[rootId] ?? const [];
    if (chain.length > 1) return chain.join(' / ');
    return _categories.categoryById[rootId]?.name ?? '';
  }

  int? _groupColor(String? rootId) =>
      rootId == null ? 0xffa1a1aa : _categories.categoryById[rootId]?.color;

  Duration _totalOfEntries(List<TimeEntry> entries, DateTime now) {
    var t = Duration.zero;
    for (final e in entries) {
      t += _entryClamp(e, _day, now);
    }
    return t;
  }

  bool _filterPass(TimeEntry e) {
    if (_filters.isEmpty) return true;
    final root = _rootById(_primaryOf(e.activityId));
    if (_filters.contains('__unassigned__') && root == null) return true;
    return root != null && _filters.contains(root);
  }

  /// 组内聚合行：按活动聚合（展示快照名/色；路径取当前归属）。
  List<GroupRowData> _rowsFor(List<TimeEntry> entries, DateTime now) {
    final map = <String, GroupRowData>{};
    for (final e in entries) {
      final cur = map[e.activityId];
      map[e.activityId] = GroupRowData(
        key: e.activityId,
        name: cur?.name ?? e.activityNameSnapshot,
        color: cur?.color ?? e.activityColorSnapshot,
        duration: (cur?.duration ?? Duration.zero) + _entryClamp(e, _day, now),
        count: (cur?.count ?? 0) + 1,
        path: cur?.path ?? _pathOf(e.activityId),
      );
    }
    return map.values.toList()
      ..sort((a, b) => b.duration.compareTo(a.duration));
  }

  String _pathOf(String activityId) {
    final primary = _primaryOf(activityId);
    if (primary == null) return '';
    final chain = _categories.ancestorChains[primary] ?? const [];
    return chain.length > 1 ? chain.join(' / ') : '';
  }

  List<({String? rootId, List<TimeEntry> entries})> _groups(
    List<TimeEntry> entries,
  ) {
    final map = <String?, List<TimeEntry>>{};
    for (final e in entries) {
      if (!_filterPass(e)) continue;
      map.putIfAbsent(_rootById(_primaryOf(e.activityId)), () => []).add(e);
    }
    final groups = map.entries
        .map((g) => (rootId: g.key, entries: g.value))
        .toList();
    groups.sort((a, b) {
      if (a.rootId == null) return 1;
      if (b.rootId == null) return -1;
      return _groupLabel(a.rootId).compareTo(_groupLabel(b.rootId));
    });
    return groups;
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
    // 未分配活动 id（专注/休息口径）；尚未加载时不阻塞主流程。
    final unassignedId = ref.watch(unassignedActivityIdProvider).value;
    // 运行中条目的时长随时间增长：仅当存在运行中条目时才订阅 1Hz tick
    //（空闲时不重建整页；旧 TodayStore 是全页 1Hz notify 的来源之一）。
    final hasRunning = entries.any((e) => e.endAt == null);
    final now = hasRunning ? ref.watch(clockTickProvider) : DateTime.now();
    final previousEntries = previousAsync.value;

    if (entries.isEmpty) {
      return PageFrame(
        maxWidth: AppContentWidth.today,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _TodayHeader(
              l10n: l10n,
              day: day,
              isToday: isToday,
              onPrev: () => _changeDay(day.subtract(const Duration(days: 1))),
              onNext: () => _changeDay(day.add(const Duration(days: 1))),
              onPick: _pickDate,
              onToday: _backToToday,
            ),
            Expanded(
              child: EmptyStateView(
                icon: Icons.event_available_outlined,
                title: isToday ? l10n.emptyDayEntries : l10n.todayEmptyDay,
                message: l10n.startRecordingHint,
                actionLabel: isToday ? l10n.todayStartRecording : null,
                onAction: isToday ? () => context.go('/timer') : null,
              ),
            ),
          ],
        ),
      );
    }
    final wide = MediaQuery.sizeOf(context).width >= AppBreakpoints.expanded;
    final metrics = _metrics(entries, now, unassignedId);
    final prevMetrics = previousEntries == null
        ? null
        : _metrics(previousEntries, now, unassignedId, dayStart: previousDay);

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _TodayHeader(
          l10n: l10n,
          day: day,
          isToday: isToday,
          onPrev: () => _changeDay(day.subtract(const Duration(days: 1))),
          onNext: () => _changeDay(day.add(const Duration(days: 1))),
          onPick: _pickDate,
          onToday: _backToToday,
        ),
        const SizedBox(height: 16),
        _MetricsRow(l10n: l10n, metrics: metrics, previous: prevMetrics),
        const SizedBox(height: 16),
        _FilterRow(
          l10n: l10n,
          rootCategories: _categories.childrenByParent[null] ?? const [],
          filters: _filters,
          onToggleRoot: (id) => setState(() {
            _filters.contains(id) ? _filters.remove(id) : _filters.add(id);
          }),
          onToggleUnassigned: () => setState(() {
            const key = '__unassigned__';
            _filters.contains(key) ? _filters.remove(key) : _filters.add(key);
          }),
          onClear: () => setState(() => _filters = {}),
        ),
        const SizedBox(height: 16),
        _buildGroups(entries, now, unassignedId),
      ],
    );

    if (!wide) {
      return PageFrame(maxWidth: AppContentWidth.today, child: content);
    }

    final previewEntries = entries.where(_filterPass).toList()
      ..sort((a, b) => a.startAt.compareTo(b.startAt));
    return PageFrame(
      maxWidth: AppContentWidth.today,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: content),
          const SizedBox(width: 20),
          SizedBox(
            width: 320,
            child: _TimelinePreview(
              l10n: l10n,
              entries: previewEntries,
              use24: _settings.current?.use24HourFormat ?? true,
              entryCount: previewEntries.length,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGroups(
    List<TimeEntry> entries,
    DateTime now,
    String? unassignedActivityId,
  ) {
    final groups = _groups(entries);
    final dayTotal = _metrics(entries, now, unassignedActivityId).total;
    return Column(
      children: [
        for (final group in groups)
          _GroupCard(
            l10n: l10n,
            label: _groupLabel(group.rootId),
            color: _groupColor(group.rootId),
            rows: _rowsFor(group.entries, now),
            collapsed: _collapsed.contains(group.rootId),
            total: _totalOfEntries(group.entries, now),
            dayTotal: dayTotal,
            onToggle: () => setState(() {
              final id = group.rootId;
              if (id == null) return;
              _collapsed.contains(id)
                  ? _collapsed.remove(id)
                  : _collapsed.add(id);
            }),
          ),
      ],
    );
  }
}

/// 今日页子件（页面装配数据的纯展示件）。

/// 组内聚合行数据（页面计算、卡片消费）。
class GroupRowData {
  const GroupRowData({
    required this.key,
    required this.name,
    required this.color,
    required this.duration,
    required this.count,
    required this.path,
  });

  final String key;
  final String name;
  final int? color;
  final Duration duration;
  final int count;
  final String path;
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
    Widget step(VoidCallback cb, IconData i, String tip, bool left) =>
        IconButton(
          tooltip: tip,
          visualDensity: compact
              ? VisualDensity.compact
              : VisualDensity.standard,
          icon: Icon(i, size: compact ? 20 : 24),
          onPressed: cb,
        );
    return Row(
      children: [
        step(onPrev, Icons.chevron_left_rounded, l10n.todayPrevDay, true),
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
        step(onPick, Icons.calendar_month_outlined, l10n.todayPickDate, false),
        step(onNext, Icons.chevron_right_rounded, l10n.todayNextDay, false),
        if (!isToday)
          if (!isToday)
            TextButton(onPressed: onToday, child: Text(l10n.todayBackToToday)),
        const Spacer(),
      ],
    );
  }
}

/// 4 指标卡（含前日对比）。
class _MetricsRow extends StatelessWidget {
  const _MetricsRow({
    required this.l10n,
    required this.metrics,
    required this.previous,
  });

  final AppLocalizations l10n;
  final DayMetrics metrics;
  final DayMetrics? previous;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = constraints.maxWidth >= 600 ? 4 : 2;
        final items = [
          (label: l10n.todayTotalDuration, value: metrics.total),
          (
            label: l10n.timerTodaySessions,
            value: Duration(seconds: metrics.sessions),
          ),
          (label: l10n.todayFocusDuration, value: metrics.focus),
          (label: l10n.todayRestDuration, value: metrics.rest),
        ];
        return GridView.count(
          crossAxisCount: columns,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 2.4,
          children: [
            for (final item in items)
              _MetricCard(
                l10n: l10n,
                label: item.label,
                duration: item.value,
                previous: switch (item.label) {
                  final l when l == l10n.todayTotalDuration => previous?.total,
                  final l when l == l10n.timerTodaySessions =>
                    previous == null
                        ? null
                        : Duration(seconds: previous!.sessions),
                  final l when l == l10n.todayFocusDuration => previous?.focus,
                  _ => previous?.rest,
                },
              ),
          ],
        );
      },
    );
  }
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({
    required this.l10n,
    required this.label,
    required this.duration,
    required this.previous,
  });

  final AppLocalizations l10n;
  final String label;
  final Duration duration;
  final Duration? previous;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isSessions = label == l10n.timerTodaySessions;
    final delta = previous == null ? null : duration - previous!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 2),
            TnumText(
              isSessions ? '${duration.inSeconds}' : formatHms(duration),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
            if (delta != null)
              Row(
                children: [
                  Icon(
                    delta >= Duration.zero
                        ? Icons.arrow_upward_rounded
                        : Icons.arrow_downward_rounded,
                    size: 12,
                    color: delta >= Duration.zero
                        ? const Color(0xff10b981)
                        : scheme.onSurfaceVariant,
                  ),
                  Text(
                    '${l10n.todayVsPrevious} ${formatHms(delta.abs())}',
                    style: TextStyle(
                      fontSize: 10,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

/// 顶部分类筛选多选行（根分类 + 未分类伪选项 + 清除）。
class _FilterRow extends StatelessWidget {
  const _FilterRow({
    required this.l10n,
    required this.rootCategories,
    required this.filters,
    required this.onToggleRoot,
    required this.onToggleUnassigned,
    required this.onClear,
  });

  final AppLocalizations l10n;
  final List<ActivityCategory> rootCategories;
  final Set<String> filters;
  final ValueChanged<String> onToggleRoot;
  final VoidCallback onToggleUnassigned;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 34,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: AppChip(
              label: l10n.todayClearFilters,
              selected: filters.isEmpty,
              onTap: onClear,
            ),
          ),
          for (final c in rootCategories)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: AppChip(
                label: c.name,
                dotColor: Color(c.color),
                selected: filters.contains(c.id),
                onTap: () => onToggleRoot(c.id),
              ),
            ),
          AppChip(
            label: l10n.unassignedActivity,
            dotColor: const Color(0xffa1a1aa),
            selected: filters.contains('__unassigned__'),
            onTap: onToggleUnassigned,
          ),
        ],
      ),
    );
  }
}

/// 分类分组卡：组头（折叠箭头 + 色点 + 名 + 小计 + 占比条）+ 组内聚合行。
class _GroupCard extends StatelessWidget {
  const _GroupCard({
    required this.l10n,
    required this.label,
    required this.color,
    required this.rows,
    required this.collapsed,
    required this.total,
    required this.dayTotal,
    required this.onToggle,
  });

  final AppLocalizations l10n;
  final String label;
  final int? color;
  final List<GroupRowData> rows;
  final bool collapsed;
  final Duration total;
  final Duration dayTotal;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dotColor = color == null ? const Color(0xffa1a1aa) : Color(color!);
    final ratio = dayTotal.inMilliseconds == 0
        ? 0.0
        : total.inMilliseconds / dayTotal.inMilliseconds;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: Column(
        children: [
          InkWell(
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Icon(
                    collapsed
                        ? Icons.keyboard_arrow_right_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  ActivityColorDot(dotColor, size: 10),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TnumText(
                    formatHms(total),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
          ActivityColorBar(dotColor, ratio: ratio, height: 4),
          const SizedBox(height: 6),
          if (!collapsed)
            for (final row in rows)
              _ActivityGroupRow(row: row, dayTotal: dayTotal),
        ],
      ),
    );
  }
}

class _ActivityGroupRow extends StatelessWidget {
  const _ActivityGroupRow({required this.row, required this.dayTotal});

  final GroupRowData row;
  final Duration dayTotal;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final ratio = row.duration == Duration.zero
        ? 0.0
        : row.duration.inMilliseconds / dayTotal.inMilliseconds;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          const SizedBox(width: 26),
          ActivityColorDot(
            row.color == null ? const Color(0xffa1a1aa) : Color(row.color!),
            size: 10,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  row.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
                if (row.path.isNotEmpty)
                  Text(
                    row.path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          SizedBox(
            width: 60,
            child: ActivityColorBar(
              row.color == null ? const Color(0xffa1a1aa) : Color(row.color!),
              ratio: ratio,
              height: 4,
            ),
          ),
          const SizedBox(width: 8),
          TnumText(
            formatHms(row.duration),
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}

/// 宽屏时间线预览（约 5 条 + 跳转）。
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

  /// 全量条数（筛选后；展示仅取前 5——文案 ARB 化，原为硬编码中文）。
  final int entryCount;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final preview = entries.take(5).toList();
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                l10n.todayPreviewTitle,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (entryCount > 5)
                Text(
                  l10n.todayPreviewCount(entryCount),
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          for (final e in preview) _PreviewRow(entry: e, use24: use24),
          const SizedBox(height: 6),
          TextButton.icon(
            onPressed: () => context.go('/timeline'),
            style: TextButton.styleFrom(padding: EdgeInsets.zero),
            icon: const Icon(Icons.arrow_forward_rounded, size: 14),
            label: Text(l10n.todayViewFullTimeline),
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
