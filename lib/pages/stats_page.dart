import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../components/controls.dart' show AppToggle;
import '../components/feedback.dart';
import '../components/page_frame.dart';
import '../components/share_pie_chart.dart';
import '../components/state_views.dart';
import '../components/tnum_text.dart';
import '../constants/layout.dart';
import '../l10n/app_localizations.dart';
import '../providers/data.dart';
import '../providers/engines.dart';
import '../stores/category_store.dart';
import '../stores/settings_store.dart';
import '../utils/day_metrics.dart' show formatHm;
import '../viewmodels/stats/stats_models.dart';
import '../viewmodels/stats/stats_snapshot.dart';
import '../viewmodels/time_entry.dart';
import 'stats_widgets.dart';

/// 统计页（契约 §4.4）：范围 5 预设 + 步进、维度 4 种、树形筛选、
/// 树聚合全屏宽、fl_chart 柱状+环形+每日明细、排除自动、AI 入口预留。
///
/// 批次 5b 已收口：分类筛选与"排除自动条目"经 compute 参数在仓储切片层
/// 生效（聚合行/环形图/明细同口径）；页内仅保留明细条目列表的等价过滤。
class StatsPage extends ConsumerStatefulWidget {
  const StatsPage({super.key});

  @override
  ConsumerState<StatsPage> createState() => _StatsPageState();
}

class _StatsPageState extends ConsumerState<StatsPage> {
  AppLocalizations get l10n => AppLocalizations.of(context)!;

  int _rangeIndex = 0; // 今天/昨天/本周/上周/自定义
  DateTime _customStart = _today();
  DateTime _customEnd = _today();
  StatsDimension _dimension = StatsDimension.categoryTree;
  bool _excludeAuto = false;
  final Set<String> _selectedCategories = {};
  final Set<String> _treeExpanded = {};

  /// 范围条目只读快照：build 期从 provider 同步（明细/按日聚合用）。
  List<TimeEntry> _entries = const [];

  /// 上一次成功算出的统计快照：family 换键后新键算完前用它占位，
  /// 避免改筛选/维度时整页闪 loading（见 build 内注释）。
  StatsSnapshot? _lastSnapshot;

  static DateTime _today() {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day);
  }

  /// 变更桥接：分类树/设置是普通服务对象，由 provider 变更计数驱动重建，
  /// build 里 watch 变更计数保证重建，方法体经 read 取当前快照。
  CategoryStore get _categories => ref.read(categoryStoreProvider);
  SettingsStore get _settings => ref.read(settingsStoreProvider);

  (DateTime, DateTime) get _range {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    // 周始随用户偏好（ISO：1=周一…7=周日；Dart % 恒非负，周日始=7 时
    // (weekday-7)%7 ∈ 0..6 正确回退）。默认周一。
    final weekStart = _settings.current?.weekStartDay ?? 1;
    final weekDay = (today.weekday - weekStart) % 7;
    switch (_rangeIndex) {
      case 0:
        return (today, today.add(const Duration(days: 1)));
      case 1:
        return (today.subtract(const Duration(days: 1)), today);
      case 2:
        return (
          today.subtract(Duration(days: weekDay)),
          today.add(const Duration(days: 1)),
        );
      case 3:
        return (
          today.subtract(Duration(days: weekDay + 7)),
          today.subtract(Duration(days: weekDay)),
        );
      default:
        final end = _customEnd.isBefore(_customStart)
            ? _customStart.add(const Duration(days: 1))
            : _customEnd.add(const Duration(days: 1));
        return (_customStart, end);
    }
  }

  // 范围条目/统计聚合由 provider 提供（无 store 缓存）；
  // 范围/维度/过滤参数变化 = family 换键；写操作 bump 修订号失效。
  // 分类关联过滤仍读 CategoryStore（B3 设置批次随分区迁移）。

  /// 页内过滤后的明细条目（排除自动 / 分类筛选生效——图表与明细用）。
  List<TimeEntry> get _filteredEntries {
    var list = _entries;
    if (_excludeAuto) list = list.where((e) => !e.isAuto).toList();
    if (_selectedCategories.isNotEmpty) {
      list = list.where((e) {
        for (final link in _categories.links) {
          if (link.activityId == e.activityId &&
              _selectedCategories.contains(link.categoryId)) {
            return true;
          }
        }
        return false;
      }).toList();
    }
    return list;
  }

  /// 按日聚合（明细/柱状图数据）。
  Map<DateTime, Duration> get _byDay {
    final now = DateTime.now();
    final map = <DateTime, Duration>{};
    for (final e in _filteredEntries) {
      final d = DateTime(e.startAt.year, e.startAt.month, e.startAt.day);
      map[d] = (map[d] ?? Duration.zero) + e.durationUntil(now);
    }
    return map;
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // 变更桥接：分类树/设置是普通服务对象，变更计数驱动重建
    // 变更计数驱动重建（筛选树/周起始日随库刷新）。
    ref.watch(categoryChangeProvider);
    ref.watch(settingsChangeProvider);
    // 范围条目 + 统计聚合均由 provider 提供（StatsStore 缓存已删）：
    // 范围/维度/过滤参数变化 = family 换键；写操作 bump 修订号失效。
    //
    // 查询不随秒驱动（迁移审查修复）：运行中条目的时长增长由仓储在执行时
    // 取当前时刻裁剪（effectiveNow 缺省 = now），重算时机仍是修订号/参数
    // 变更——与迁移前 StatsStore 的事件驱动语义一致。此前按 tick 换
    // effectiveNow 会让 family 键每秒变化：每秒 SQL 重查 + 新键无旧值导致
    // 整页 loading 闪烁 + 保活 offstage 分支空转。
    final (start, end) = _range;
    _entries = ref.watch(rangeEntriesProvider((start, end))).value ?? const [];
    final query = StatsQuery(
      start: start,
      end: end,
      dimension: _dimension,
      includeAuto: !_excludeAuto,
      categoryFilterIds: _selectedCategories,
    );
    final async = ref.watch(statsProvider(query));
    // 筛选/维度/范围变更 = family 换键 → 新键无缓存值，`async.value` 为 null。
    // 直接据此渲染会把整页闪成 loading（改一次筛选闪一次，点分类行下钻时
    // 行本身消失导致无法二次点击取消）。保留上一份快照在新键算完前继续渲染，
    // 只有首帧无任何快照时才显示 loading。
    final snapshot = async.value ?? _lastSnapshot;
    if (async.value != null) _lastSnapshot = async.value;
    final scheme = Theme.of(context).colorScheme;

    if (async.hasError && !async.hasValue) {
      return ErrorStateView(
        message: l10n.stEmpty,
        onRetry: () => ref.invalidate(statsProvider(query)),
      );
    }

    // 「排除自动」开关属工具栏级过滤，主从两栏都要显示——移出 _buildMainArea
    // 提到页头下，否则常驻筛选栏形态下它会被卷进右侧滚动区。
    return PageFrame(
      maxWidth: AppContentWidth.stats,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 断点按**视口**宽（方案 §5 的 ≥1200 语义），同时要求正文可用宽
          // 容得下「280 筛选 + 16 间距 + 正文最小 420」——壳层侧栏可拖到 360，
          // 只看视口会在拖宽后把正文挤到不可读；只看正文又会把 1280 窗口
          // （正文 1048）误判为窄档。
          final twoPane =
              MediaQuery.sizeOf(context).width >= AppBreakpoints.masterDetail &&
              constraints.maxWidth >=
                  AppLayout.filterPane + AppSpacing.lg + 420;
          final content = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildHeader(scheme, twoPane: twoPane),
              const SizedBox(height: 14),
              Expanded(
                child: twoPane
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // 筛选栏固定宽度、独立滚动，不随右侧内容滚走。
                          SizedBox(
                            width: AppLayout.filterPane,
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.only(bottom: 24),
                              child: _buildFilterCard(scheme),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.lg),
                          Expanded(
                            child: Align(
                              alignment: Alignment.topLeft,
                              // 右列单独收敛到 1120（方案 §5）：外层 PageFrame
                              // 仍 1440，超宽窗口下正文不再被拉到难读的行宽。
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: AppLayout.statsContent,
                                ),
                                child: _buildScrollBody(snapshot, scheme),
                              ),
                            ),
                          ),
                        ],
                      )
                    : _buildScrollBody(snapshot, scheme),
              ),
            ],
          );
          // 竖直方向铺满：两栏形态下左右各自滚动需要确定高度，否则 Row 内的
          // SingleChildScrollView 在 ListView/Column 祖先下拿到无约束高度。
          return SizedBox(
            height: constraints.maxHeight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xl,
                AppSpacing.xl,
                AppSpacing.xl,
                0,
              ),
              child: content,
            ),
          );
        },
      ),
    );
  }

  /// 右侧滚动内容（工具栏之后的全部：维度/开关/聚合行/图表/明细）。
  Widget _buildScrollBody(dynamic snapshot, ColorScheme scheme) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 40),
      children: [
        if (snapshot == null)
          const LoadingStateView()
        else if (snapshot.rows.isEmpty && _filteredEntries.isEmpty)
          EmptyStateView(
            icon: Icons.pie_chart_outline,
            title: l10n.stEmpty,
            message: l10n.stEmptyHint,
            actionLabel: l10n.todayStartRecording,
            onAction: () => context.go('/timer'),
          )
        else
          _buildMainArea(snapshot, scheme),
      ],
    );
  }

  /// 页头两行（方案 §5）：
  /// - 第一行：标题 + 范围 segmented + 日期步进 + AI 入口；
  /// - 第二行：总计（大字）+ 排除自动开关 + 筛选弹层入口（非两栏形态）。
  Widget _buildHeader(ColorScheme scheme, {required bool twoPane}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              l10n.navStats,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
              ),
            ),
            IconButton(
              tooltip: l10n.todayPrevDay,
              icon: const Icon(Icons.chevron_left_rounded),
              onPressed: () => _shift(-1),
            ),
            IconButton(
              tooltip: l10n.todayNextDay,
              icon: const Icon(Icons.chevron_right_rounded),
              onPressed: () => _shift(1),
            ),
            _segmented(
              options: [
                l10n.stRangeToday,
                l10n.stRangeYesterday,
                l10n.stRangeThisWeek,
                l10n.stRangeLastWeek,
                l10n.stRangeCustom,
              ],
              selected: _rangeIndex,
              onSelect: _selectRange,
            ),
            // AI 入口（二期预留：未配置点击引导，不报错——契约 §4.4）。
            OutlinedButton.icon(
              onPressed: _showAiGuide,
              icon: const Icon(Icons.auto_awesome_rounded, size: 14),
              label: Text(l10n.stAiButton),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: const Color(0xfff59e0b).withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                l10n.stAiPhase2,
                style: const TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: Color(0xffb45309),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        _buildSummaryRow(scheme, twoPane: twoPane),
      ],
    );
  }

  /// 非两栏形态的筛选入口：弹层呈现（方案 §5「否则折叠为筛选弹层」）。
  ///
  /// 两栏形态下返回空占位——筛选栏已常驻左侧，不需要二次入口。
  Widget _buildCompactFilterEntry(ColorScheme scheme, {required bool twoPane}) {
    if (twoPane) return const SizedBox.shrink();
    return OutlinedButton.icon(
      onPressed: () => _showFilterSheet(scheme),
      icon: const Icon(Icons.filter_alt_outlined, size: 15),
      label: Text(
        _selectedCategories.isEmpty
            ? l10n.stFilterTitle
            : l10n.stFilterSelected(_selectedCategories.length),
        style: const TextStyle(fontSize: 12.5),
      ),
    );
  }

  Future<void> _showFilterSheet(ColorScheme scheme) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.7,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              0,
              AppSpacing.lg,
              AppSpacing.lg,
            ),
            child: StatefulBuilder(
              // 弹层内勾选即时反映到筛选树；`mutate` 已同时调用页面 setState，
              // 故关闭弹层后页头「已选 N」也是最新值。
              builder: (context, setSheetState) => _buildFilterCard(
                scheme,
                onChanged: () => setSheetState(() {}),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 页头第二行：总计 + 排除自动 + 筛选入口（非两栏形态）。
  ///
  /// [twoPane] 由 build 统一判定后传入——入口的显示与否必须与筛选栏是否
  /// 常驻同源，否则「视口够宽但侧栏拖宽致正文不足」时会两处都没有筛选入口。
  Widget _buildSummaryRow(ColorScheme scheme, {required bool twoPane}) {
    final total = _rangeTotal;
    return Wrap(
      spacing: AppSpacing.lg,
      runSpacing: AppSpacing.sm,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.stTotal,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(width: AppSpacing.sm),
            // 总计 28px（方案 §5）：范围可用宽的综合读数，放页头而非聚合区。
            TnumText(
              formatHm(total),
              style: const TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.5,
              ),
            ),
          ],
        ),
        // 排除自动条目开关（compute 下沉后聚合行/图表/明细同口径，批次 5b）。
        AppToggle(
          value: _excludeAuto,
          onChanged: (v) => setState(() => _excludeAuto = v),
          label: l10n.stExcludeAuto,
        ),
        _buildCompactFilterEntry(scheme, twoPane: twoPane),
      ],
    );
  }

  /// 范围合计（按当前过滤口径）：页头总计与图表同源，避免两个数字打架。
  ///
  /// 用 `_filteredEntries` 而非快照 `totalDuration`——后者含被维度归并到
  /// 「其他」之外的口径差异，且加载中不可得；明细/柱图已按页内过滤计算。
  Duration get _rangeTotal =>
      _byDay.values.fold(Duration.zero, (sum, d) => sum + d);

  void _showAiGuide() {
    showAppConfirmationDialog(
      context,
      title: l10n.stAiGuideTitle,
      message: l10n.stAiGuideMessage,
      confirmLabel: l10n.stAiGoSettings,
      cancelLabel: l10n.stAiNotNow,
    ).then((go) {
      if (go == true && mounted) context.go('/settings/ai');
    });
  }

  void _selectRange(int i) {
    setState(() => _rangeIndex = i);
    if (i == 4) _pickCustom();
  }

  Future<void> _pickCustom() async {
    final s = await showDatePicker(
      context: context,
      initialDate: _customStart,
      firstDate: DateTime(2020),
      lastDate: DateTime.now().add(const Duration(days: 365)),
      helpText: l10n.stPickStart,
    );
    if (s == null || !mounted) return;
    final e = await showDatePicker(
      context: context,
      initialDate: _customEnd.isBefore(s) ? s : _customEnd,
      firstDate: s,
      lastDate: DateTime.now().add(const Duration(days: 365)),
      helpText: l10n.stPickEnd,
    );
    if (e == null || !mounted) return;
    setState(() {
      _customStart = s;
      _customEnd = e;
    });
  }

  void _shift(int days) {
    // 步进单位随范围：今天/昨天=1 天；周=7 天；自定义=1 天。
    final step = (_rangeIndex == 2 || _rangeIndex == 3) ? 7 : 1;
    setState(() {
      _customStart = _customStart.add(Duration(days: days * step));
      _customEnd = _customEnd.add(Duration(days: days * step));
      if (_rangeIndex <= 1) {
        // 今天/昨天切换为自定义窗口并平移（保持"任意日期查看"能力）。
        _rangeIndex = 4;
      }
    });
  }

  Widget _segmented({
    required List<String> options,
    required int selected,
    required ValueChanged<int> onSelect,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(8),
      ),
      // Wrap 而非 Row：en 文案下 4-5 个选项总宽超紧凑视口（范围段整组
      // 曾在 Wrap 里但单子件本身超宽）——超宽自动换行，选中态不变。
      child: Wrap(
        children: [
          for (var i = 0; i < options.length; i++)
            GestureDetector(
              onTap: () => onSelect(i),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: i == selected ? scheme.surface : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  options[i],
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: i == selected
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: i == selected
                        ? scheme.onSurface
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 分类筛选树卡片。[onChanged] 供弹层形态在勾选后刷新自身（setState 由
  /// 宿主提供）；两栏形态传 null，重建走页面自身 setState。
  Widget _buildFilterCard(ColorScheme scheme, {VoidCallback? onChanged}) {
    void mutate(VoidCallback action) {
      setState(action);
      onChanged?.call();
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: StFilterTree(
        l10n: l10n,
        roots: _categories.childrenByParent[null] ?? const [],
        childrenByParent: _categories.childrenByParent,
        selected: _selectedCategories,
        expanded: _treeExpanded,
        onToggleSelect: (id) => mutate(() {
          _selectedCategories.contains(id)
              ? _selectedCategories.remove(id)
              : _selectedCategories.add(id);
        }),
        onToggleExpand: (id) => mutate(() {
          _treeExpanded.contains(id)
              ? _treeExpanded.remove(id)
              : _treeExpanded.add(id);
        }),
        onAll: () => mutate(() {
          _selectedCategories.addAll(_categories.all.map((c) => c.id));
        }),
        onNone: () => mutate(() {
          _selectedCategories.clear();
        }),
      ),
    );
  }

  Widget _buildMainArea(dynamic snapshot, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 维度 tab（4 种）。
        _segmented(
          options: [
            l10n.stDimTree,
            l10n.stDimActivity,
            l10n.stDimBucket,
            l10n.stDimCross,
          ],
          selected: switch (_dimension) {
            StatsDimension.categoryTree => 0,
            StatsDimension.activity => 1,
            StatsDimension.durationBucket => 2,
            _ => 3,
          },
          onSelect: (i) {
            setState(() {
              _dimension = switch (i) {
                0 => StatsDimension.categoryTree,
                1 => StatsDimension.activity,
                2 => StatsDimension.durationBucket,
                _ => StatsDimension.primaryCategoryAndDurationBucket,
              };
            });
          },
        ),
        const SizedBox(height: 8),
        // 「排除自动」开关已提到页头 _buildSummaryRow（主从两栏都能看到，
        // 且不随右侧滚动区滚走）；此处只保留口径说明。
        Text(
          l10n.stExcludeAutoHint,
          style: TextStyle(
            fontSize: 10.5,
            color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
          ),
        ),
        const SizedBox(height: 14),
        // 聚合行（树维度含折叠；全宽行——契约"树统计覆盖全屏宽"）。
        ..._buildRows(snapshot, scheme),
        const SizedBox(height: 18),
        // 图表区：≥1024 柱图(flex 3) : 环图(flex 2) 并排、高 240；否则堆叠
        // （方案 §5）。断点用局部可用宽而非窗口宽——壳层侧栏可拖宽。
        LayoutBuilder(
          builder: (context, constraints) {
            final bar = _card(
              scheme,
              l10n.stDailyChart,
              StDailyBarChart(
                days: _byDay.keys.toList()..sort(),
                values: [
                  for (final d in (_byDay.keys.toList()..sort())) _byDay[d]!,
                ],
              ),
            );
            final pie = _card(
              scheme,
              l10n.stShareChart,
              SharePieChart(slices: _slices(snapshot)),
            );
            // 阈值对**图表区可用宽**判定（方案 §5「≥1024 并排」）：不扣除
            // 卡片内边距——1024 是可绘制区宽度的下限，低于它就堆叠。
            if (constraints.maxWidth < 1024) {
              return Column(children: [bar, const SizedBox(height: 14), pie]);
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: bar),
                const SizedBox(width: 14),
                Expanded(flex: 2, child: pie),
              ],
            );
          },
        ),
        const SizedBox(height: 14),
        _buildDailyDetail(scheme),
      ],
    );
  }

  List<Widget> _buildRows(dynamic snapshot, ColorScheme scheme) {
    // 批次 5b：过滤已下沉 compute，快照行即过滤后结果——不再页内补偿。
    final rows = (snapshot.rows as List<dynamic>).toList()
      ..sort((a, b) => b.totalDuration.compareTo(a.totalDuration));
    final collapsedAncestors = <String>{};
    final out = <Widget>[];
    for (final row in rows) {
      final hidden = row.ancestorIds.any(collapsedAncestors.contains);
      if (hidden) continue;
      final drillTarget = _drillTargetOf(row.id);
      out.add(
        StTreeRow(
          row: row,
          totalDuration: snapshot.totalDuration,
          collapsed: _treeExpanded.contains('row:${row.id}'),
          // 下钻只对分类行开放（方案 §5「行点击下钻/筛选，与左侧筛选树选中
          // 态同步」）。行 id 形如 `category:<id>` / `activity:<id>` /
          // `bucket:<label>` / `category:<id>:bucket:<label>`——只有纯分类行
          // 能映射到筛选树；活动/区间行传 null 保持 inert，不给假的可点反馈。
          onDrillDown:
              drillTarget == null ? null : () => _drillIntoCategory(drillTarget),
          selected:
              drillTarget != null &&
              _selectedCategories.contains(drillTarget),
          onToggle: () => setState(() {
            final key = 'row:${row.id}';
            _treeExpanded.contains(key)
                ? _treeExpanded.remove(key)
                : _treeExpanded.add(key);
            collapsedAncestors.clear();
            for (final r in rows) {
              if (_treeExpanded.contains('row:${r.id}')) {
                collapsedAncestors.add(r.id);
              }
            }
          }),
        ),
      );
      if (_treeExpanded.contains('row:${row.id}')) {
        collapsedAncestors.add(row.id);
      }
    }
    return out;
  }

  /// 行 id → 可下钻的分类 id（仅纯分类行，且排除 `category:none`）。
  ///
  /// `category:<id>:bucket:<label>` 是「分类 × 时长」交叉维度，一行对应分类
  /// 与区间的组合，下钻到该分类只缩小了分类轴、区间轴仍生效——语义含糊，
  /// 故不做（宁可不给，也不给半对的行为）。
  String? _drillTargetOf(String rowId) {
    if (!rowId.startsWith('category:')) return null;
    final rest = rowId.substring('category:'.length);
    if (rest.contains(':')) return null;
    if (rest == 'none') return null;
    // 分类已被删除时筛选目标无意义（筛选树里也不会有该节点）。
    if (!_categories.all.any((c) => c.id == rest)) return null;
    return rest;
  }

  /// 分类行点击：在筛选集中切换该分类（与左侧筛选树同一份状态，天然双向
  /// 同步——勾选/取消只改 `_selectedCategories`，两处读同一集合）。
  void _drillIntoCategory(String categoryId) {
    setState(() {
      _selectedCategories.contains(categoryId)
          ? _selectedCategories.remove(categoryId)
          : _selectedCategories.add(categoryId);
    });
  }

  /// 行过滤已下沉 compute（批次 5b）：快照行即按当前筛选/排除自动计算
  /// 的结果，页内不再做 category 前缀的行级补偿。

  /// 环形图切片（当前维度 top6 + 其他）。
  List<(String, Color, Duration)> _slices(dynamic snapshot) {
    final rows = (snapshot.rows as List<dynamic>).toList()
      ..sort((a, b) => b.totalDuration.compareTo(a.totalDuration));
    final top = rows.take(6).toList();
    var others = Duration.zero;
    for (final r in rows.skip(6)) {
      others += r.totalDuration as Duration;
    }
    return [
      for (final r in top)
        (r.label as String, Color(r.color as int), r.totalDuration as Duration),
      if (others > Duration.zero)
        (l10n.stLegendOther, const Color(0xffa1a1aa), others),
    ];
  }

  Widget _card(ColorScheme scheme, String title, Widget child) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }

  Widget _buildDailyDetail(ColorScheme scheme) {
    final days = _byDay.keys.toList()..sort();
    final total = _byDay.values.fold<int>(0, (m, d) => m + d.inMinutes);
    return _card(
      scheme,
      l10n.stDailyDetail,
      Column(
        children: [
          for (final d in days)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  TnumText(
                    '${d.month}/${d.day}',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ActivityColorBar2(
                      const Color(0xff4f46e5),
                      ratio: total == 0 ? 0.0 : _byDay[d]!.inMinutes / total,
                    ),
                  ),
                  const SizedBox(width: 10),
                  TnumText(
                    formatHm(_byDay[d]!),
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
