import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../components/controls.dart' show AppToggle;
import '../components/feedback.dart';
import '../components/page_frame.dart';
import '../components/selection_tree.dart';
import '../components/share_pie_chart.dart';
import '../components/state_views.dart';
import '../components/tnum_text.dart';
import '../constants/layout.dart';
import '../l10n/app_localizations.dart';
import '../providers/data.dart';
import '../providers/engines.dart';
import '../stores/settings_store.dart';
import '../viewmodels/selection_tree.dart';
import '../viewmodels/stats/stats_snapshot.dart';
import 'stats_widgets.dart';

/// 统计页：范围 5 预设 + 步进、分类与事项选择树、堆叠柱图 + 占比环图、
/// 每日明细、排除自动。
///
/// 分组口径由左侧「分类与事项」选择树决定（与今日页同一套语义）：
/// 选中事项 → 该事项单独成片；只选中其分类 → 归入该分类。
/// 选中集合是 `statsProvider` 的 family 键，因此勾选即重算。
class StatsPage extends ConsumerStatefulWidget {
  const StatsPage({super.key});

  @override
  ConsumerState<StatsPage> createState() => _StatsPageState();
}

class _StatsPageState extends ConsumerState<StatsPage> {
  AppLocalizations get l10n => AppLocalizations.of(context)!;

  /// 统计范围预设：近 7 天（默认）/ 本周 / 上周 / 本月 / 自定义。
  ///
  /// 半年/全年这类长范围暂不提供：日堆叠柱图在 30 天以内还能逐日分辨，
  /// 再长柱宽会细到不可读，且统计口径应由后续的"按月汇总"形态承载。
  static const int _rangeLast7Days = 0;
  static const int _rangeThisWeek = 1;
  static const int _rangeLastWeek = 2;
  static const int _rangeThisMonth = 3;
  static const int _rangeCustom = 4;

  int _rangeIndex = _rangeLast7Days;
  DateTime _customStart = _today();
  DateTime _customEnd = _today();
  bool _excludeAuto = false;

  /// 选中节点键集合（`cat:` / `act:` / `unassigned`）；null = 未改过，
  /// 跟随当前树的全选（**空集不是「全选」**，是「全未选中」）。
  Set<String>? _selection;

  /// 折叠中的根节点键集合（空集 = 全部展开）。
  final Set<String> _treeCollapsed = {};

  /// 上一次成功算出的统计快照：family 换键后新键算完前用它占位，
  /// 避免改筛选时整页闪 loading。
  StatsSnapshot? _lastSnapshot;

  /// 上一次算出的选择树：换范围时新树算完前占位。
  List<SelectionNode> _lastTree = const [];

  /// 图表里是否隐藏「无事项」段（用户可选；树与总计不受影响）。
  bool _hideUncoveredInCharts = false;

  /// 选择树是否只显示范围内有记录的节点（默认 false = 列出全部分类与事项）。
  ///
  /// 与今日页同一套交互；只影响树上列什么，不影响 [_selection]——隐藏的
  /// 节点仍保持勾选，切回来时状态还在。
  bool _onlyRecorded = false;

  static DateTime _today() {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day);
  }

  SettingsStore get _settings => ref.read(settingsStoreProvider);

  /// 当前范围（半开区间 [start, end)）。
  ///
  /// 所有分支都按**日历**推算（`DateTime(y, m, d ± n)`），不用固定 24h 相加
  /// ——DST 切换日按日历日更不会偏移一小时。
  ///
  /// 「本周」「本月」的终点取**周期结束**而非"今天+1"：还没到的日期也要出现
  /// 在柱图上（空白柱），否则周视图会随星期几变短、月视图会缺后半段。
  (DateTime, DateTime) get _range {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    // 周始随用户偏好（ISO：1=周一…7=周日）。默认周一。
    final weekStart = _settings.current?.weekStartDay ?? 1;
    final weekDay = (today.weekday - weekStart) % 7;
    switch (_rangeIndex) {
      case _rangeLast7Days:
        // 含今天在内的最近 7 个自然日，终点是明天零点（含今天全部）。
        return (DateTime(today.year, today.month, today.day - 6),
            DateTime(today.year, today.month, today.day + 1));
      case _rangeThisWeek:
        // 本周起点 → 下周起点（整周 7 天，含尚未到来的日期）。
        return (
          DateTime(today.year, today.month, today.day - weekDay),
          DateTime(today.year, today.month, today.day - weekDay + 7),
        );
      case _rangeLastWeek:
        return (
          DateTime(today.year, today.month, today.day - weekDay - 7),
          DateTime(today.year, today.month, today.day - weekDay),
        );
      case _rangeThisMonth:
        // 本月 1 号 → 下月 1 号（不用 +30 天，月份长度各不相同）。
        return (DateTime(today.year, today.month, 1),
            DateTime(today.year, today.month + 1, 1));
      default:
        final end = _customEnd.isBefore(_customStart)
            ? DateTime(_customStart.year, _customStart.month, _customStart.day + 1)
            : DateTime(_customEnd.year, _customEnd.month, _customEnd.day + 1);
        return (_customStart, end);
    }
  }

  /// 默认全选 = 全部根节点键（按根分类成组）。
  Set<String> _defaultSelection(List<SelectionNode> tree) => {
        for (final n in tree) n.key,
      };

  /// 当前生效的选中集。
  ///
  /// 树换范围后整体替换，上一范围才有的 `cat:/act:` 键必须收敛掉——否则
  /// 页头「已选 N」会大于树上可见节点数，`StatsQuery` 的键里也会带无效项。
  /// 求交放在这里（而不是 setState 里）保证任何读路径都拿到收敛后的值。
  Set<String> _selectionOf(List<SelectionNode> tree) {
    final current = _selection;
    if (current == null) return _defaultSelection(tree);
    final keys = <String>{
      for (final node in tree) ...[
        node.key,
        for (final child in node.children) child.key,
      ],
    };
    if (current.every(keys.contains)) return current;
    return {
      for (final key in current)
        if (keys.contains(key)) key,
    };
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    ref.watch(categoryChangeProvider);
    ref.watch(settingsChangeProvider);
    final (start, end) = _range;
    // 选择树（树上时长）与聚合/图表同源：都来自 statsRepository 的
    // slicesForRange，只是树按范围算、聚合再按选中集切。
    final treeQuery = StatsTreeQuery(
      start: start,
      end: end,
      includeAuto: !_excludeAuto,
      unassignedLabel: l10n.unassignedActivity,
      unknownActivityLabel: l10n.stUnknownActivity,
      uncoveredLabel: l10n.todayUncovered,
      // 与今日页一致：默认列出全部分类与事项（无记录的显示 0）。
      includeEmpty: !_onlyRecorded,
    );
    final asyncTree = ref.watch(statsTreeProvider(treeQuery));
    final tree = asyncTree.value ?? _lastTree;
    if (asyncTree.value != null) _lastTree = asyncTree.value!;
    final selection = _selectionOf(tree);
    // 首帧树还没算出来：此时 selection 为空集，若直接按快照判空会先闪一下
    // 「开始记录吧」。把树加载态一路传到正文，由它决定显示 loading。
    final treeLoading = asyncTree.isLoading && asyncTree.value == null;
    final query = StatsQuery(
      start: start,
      end: end,
      includeAuto: !_excludeAuto,
      selectedNodes: selection,
      othersLabel: l10n.stLegendOther,
      unassignedLabel: l10n.unassignedActivity,
      unknownActivityLabel: l10n.stUnknownActivity,
      uncoveredLabel: l10n.todayUncovered,
      // 「隐藏无事项」只作用于图表（柱图 + 环图）；树的「无事项」节点与
      // 页头总计不受影响——用户可以只把灰色大块从占比里剔掉。
      includeUncovered: !_hideUncoveredInCharts,
    );
    final async = ref.watch(statsProvider(query));
    final snapshot = async.value ?? _lastSnapshot;
    if (async.value != null) _lastSnapshot = async.value;
    final scheme = Theme.of(context).colorScheme;

    if (async.hasError && !async.hasValue) {
      return ErrorStateView(
        // 错误态用加载失败文案（此前误用「开始记录吧」——那是空态引导语，
        // 出现在重试卡上会让人以为是数据为空而不是加载失败）。
        message: l10n.timerLoadFailed,
        onRetry: () => ref.invalidate(statsProvider(query)),
      );
    }

    return PageFrame(
      maxWidth: AppContentWidth.stats,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 断点按视口宽 + 正文可用宽双条件（方案 §5）。
          final twoPane =
              MediaQuery.sizeOf(context).width >= AppBreakpoints.masterDetail &&
              constraints.maxWidth >=
                  AppLayout.filterPane + AppSpacing.lg + 420;
          final content = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildHeader(
                snapshot,
                tree,
                scheme,
                twoPane: twoPane,
              ),
              const SizedBox(height: 14),
              Expanded(
                child: twoPane
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: AppLayout.filterPane,
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.only(bottom: 24),
                              child: _treeCard(tree, selection),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.lg),
                          Expanded(
                            child: Align(
                              alignment: Alignment.topLeft,
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: AppLayout.statsContent,
                                ),
                                child: _buildScrollBody(
                                  snapshot,
                                  tree,
                                  scheme,
                                  treeLoading: treeLoading,
                                ),
                              ),
                            ),
                          ),
                        ],
                      )
                    : _buildScrollBody(
                        snapshot,
                        tree,
                        scheme,
                        treeLoading: treeLoading,
                      ),
              ),
            ],
          );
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

  /// 右侧滚动内容。
  ///
  /// 两态：
  /// 0. 树/快照还没算出 → loading（不能先闪一张全 0 的图表）；
  /// 1. 其余一律走 [mainArea]——范围里没有记录、或一个节点都没勾选时也
  ///    照常渲染图表卡与每日明细（数字为 0、环为空环、柱高为 0），
  ///    页面骨架与有数据时完全一致。
  Widget _buildScrollBody(
    StatsSnapshot? snapshot,
    List<SelectionNode> tree,
    ColorScheme scheme, {
    required bool treeLoading,
  }) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 40),
      children: [
        if (treeLoading || snapshot == null)
          const LoadingStateView()
        else
          _buildMainArea(snapshot, scheme),
      ],
    );
  }

  /// 页头两行：标题 + 范围 segmented + 日期步进 + AI 入口；总计 + 排除自动 +
  /// 筛选入口（非两栏形态）。
  Widget _buildHeader(
    StatsSnapshot? snapshot,
    List<SelectionNode> tree,
    ColorScheme scheme, {
    required bool twoPane,
  }) {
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
                l10n.stRangeLast7Days,
                l10n.stRangeThisWeek,
                l10n.stRangeLastWeek,
                l10n.stRangeThisMonth,
                l10n.stRangeCustom,
              ],
              selected: _rangeIndex,
              onSelect: _selectRange,
            ),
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
        _buildSummaryRow(snapshot, tree, scheme, twoPane: twoPane),
      ],
    );
  }

  /// 非两栏形态的筛选入口：弹层呈现。
  Widget _buildCompactFilterEntry(
    List<SelectionNode> tree,
    ColorScheme scheme, {
    required bool twoPane,
  }) {
    if (twoPane) return const SizedBox.shrink();
    final selection = _selectionOf(tree);
    // 默认全选时「已选 N」恒等于根节点数，没有筛选信息量——显示入口标题；
    // 用户改过选中集后才是真正的筛选态。
    final isDefault = setEquals(selection, _defaultSelection(tree));
    return OutlinedButton.icon(
      onPressed: () => _showSelectionSheet(tree),
      icon: const Icon(Icons.filter_alt_outlined, size: 15),
      label: Text(
        isDefault
            ? l10n.stSelectionTitle
            : l10n.stFilterSelected(selection.length),
        style: const TextStyle(fontSize: 12.5),
      ),
    );
  }

  Future<void> _showSelectionSheet(List<SelectionNode> tree) {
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
              builder: (context, setSheetState) {
                final selection = _selectionOf(tree);
                return SelectionTree(
                  title: l10n.stSelectionTitle,
                  nodes: tree,
                  selection: selection,
                  collapsed: _treeCollapsed,
                  onToggle: (key) => _mutate(() {
                    final next = {...selection};
                    next.contains(key) ? next.remove(key) : next.add(key);
                    _selection = next;
                    setSheetState(() {});
                  }),
                  onToggleExpand: (key) => _mutate(() {
                    _treeCollapsed.contains(key)
                        ? _treeCollapsed.remove(key)
                        : _treeCollapsed.add(key);
                    setSheetState(() {});
                  }),
                  onAll: () => _mutate(() {
                    _selection = _defaultSelection(tree);
                    setSheetState(() {});
                  }),
                  onNone: () => _mutate(() {
                    _selection = const {};
                    setSheetState(() {});
                  }),
                  allLabel: l10n.stFilterAll,
                  noneLabel: l10n.stFilterNone,
                  hourUnit: l10n.unitHour,
                  minuteUnit: l10n.unitMinute,
                  hint: l10n.stSelectionHint,
                  toggleLabel: l10n.todayOnlyRecorded,
                  toggleValue: _onlyRecorded,
                  onToggleChanged: (v) => _mutate(() {
                    _onlyRecorded = v;
                    setSheetState(() {});
                  }),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// 页头第二行：总计 + 排除自动 + 筛选入口（非两栏形态）。
  Widget _buildSummaryRow(
    StatsSnapshot? snapshot,
    List<SelectionNode> tree,
    ColorScheme scheme, {
    required bool twoPane,
  }) {
    // 总计取快照 totalDuration（与图表同一口径），加载中回退 0。
    final total = snapshot?.totalDuration ?? Duration.zero;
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
            TnumText(
              formatDuration(
                total,
                hourUnit: l10n.unitHour,
                minuteUnit: l10n.unitMinute,
              ),
              style: const TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
              ),
            ),
          ],
        ),
        AppToggle(
          value: _excludeAuto,
          onChanged: (v) => setState(() => _excludeAuto = v),
          label: l10n.stExcludeAuto,
        ),
        // 「隐藏无事项」只影响图表占比：范围里没记录的时间占了大半时，
        // 柱图/环图会被灰色压平，用户可临时剔除只看到真实分布。
        AppToggle(
          value: _hideUncoveredInCharts,
          onChanged: (v) => setState(() => _hideUncoveredInCharts = v),
          label: l10n.stHideUncovered,
        ),
        _buildCompactFilterEntry(tree, scheme, twoPane: twoPane),
      ],
    );
  }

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
    if (i == _rangeCustom) _pickCustom();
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

  /// 日期步进：把当前范围整体平移一段，并切换为自定义窗口。
  ///
  /// 预设范围（近 7 天/本周/上周/本月）本身不支持"翻页"——它们锚定在
  /// 真实的周/月边界上。点箭头意味着"我想看更早/更晚的一段"，因此用当前
  /// 范围的**实际起止日**建一个等长的自定义窗口，再按原步长平移。
  void _shift(int direction) {
    final (start, end) = _range;
    // 半开区间 → 闭区间末日；步长按原范围语义（周=7 天，月=整月，其余=1 天）。
    final lastDay = DateTime(end.year, end.month, end.day - 1);

    DateTime newStart;
    DateTime newEnd;
    if (_rangeIndex == _rangeThisWeek || _rangeIndex == _rangeLastWeek) {
      newStart = DateTime(start.year, start.month, start.day + direction * 7);
      newEnd = DateTime(lastDay.year, lastDay.month, lastDay.day + direction * 7);
    } else if (_rangeIndex == _rangeThisMonth) {
      // 整月平移：保留"1 号 → 月末"结构，避免 1/31 +1 月溢出成 3/3。
      newStart = DateTime(start.year, start.month + direction, 1);
      newEnd = DateTime(newStart.year, newStart.month + 1, 0);
    } else {
      newStart = DateTime(start.year, start.month, start.day + direction);
      newEnd = DateTime(lastDay.year, lastDay.month, lastDay.day + direction);
    }

    setState(() {
      _customStart = newStart;
      _customEnd = newEnd;
      _rangeIndex = _rangeCustom;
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

  /// 左侧「分类与事项」选择树卡（两栏形态常驻）。
  Widget _treeCard(List<SelectionNode> tree, Set<String> selection) {
    return SelectionTree(
      title: l10n.stSelectionTitle,
      nodes: tree,
      selection: selection,
      collapsed: _treeCollapsed,
      onToggle: (key) => _mutate(() {
        final next = {...selection};
        next.contains(key) ? next.remove(key) : next.add(key);
        _selection = next;
      }),
      onToggleExpand: (key) => _mutate(() {
        _treeCollapsed.contains(key)
            ? _treeCollapsed.remove(key)
            : _treeCollapsed.add(key);
      }),
      onAll: () => _mutate(() => _selection = _defaultSelection(tree)),
      onNone: () => _mutate(() => _selection = const {}),
      allLabel: l10n.stFilterAll,
      noneLabel: l10n.stFilterNone,
      hourUnit: l10n.unitHour,
      minuteUnit: l10n.unitMinute,
      hint: l10n.stSelectionHint,
      toggleLabel: l10n.todayOnlyRecorded,
      toggleValue: _onlyRecorded,
      onToggleChanged: (v) => _mutate(() => _onlyRecorded = v),
    );
  }

  void _mutate(VoidCallback action) => setState(action);

  Widget _buildMainArea(StatsSnapshot snapshot, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 图表区：≥1024 柱图(flex 3) : 环图(flex 2) 并排、高 240；否则堆叠。
        LayoutBuilder(
          builder: (context, constraints) {
            final bar = _card(
              scheme,
              l10n.stDailyChart,
              StDailyBarChart(days: snapshot.barDays),
            );
            final pie = _card(
              scheme,
              l10n.stShareChart,
              SharePieChart(
                slices: _slices(snapshot),
                hourUnit: l10n.unitHour,
                minuteUnit: l10n.unitMinute,
              ),
            );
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
        _buildDailyDetail(snapshot, scheme),
      ],
    );
  }

  /// 环形图切片（当前分组行 top6 + 其他）。
  ///
  /// [StatsSnapshot.rows] 已是混合粒度的分组结果（选中事项单独成组、其余归
  /// 所属分类），不存在父子重复计数，直接取用即可。
  List<(String, Color, Duration)> _slices(StatsSnapshot snapshot) {
    final rows = snapshot.rows.toList()
      ..sort((a, b) => b.totalDuration.compareTo(a.totalDuration));
    final top = rows.take(6).toList();
    var others = Duration.zero;
    for (final r in rows.skip(6)) {
      others += r.totalDuration;
    }
    return [
      for (final r in top) (r.label, Color(r.color), r.totalDuration),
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

  /// 每日明细：按日汇总时长（不按分组细分，避免行数爆炸）。
  ///
  /// 数据直接取快照的 [StatsSnapshot.barDays]——它已按选中集过滤、按范围
  /// 裁剪（含运行中条目按 effectiveNow 截断）、按本地日归并，与柱图/总计
  /// 完全同源。页面不再自行遍历条目，避免两套口径打架。
  Widget _buildDailyDetail(StatsSnapshot snapshot, ColorScheme scheme) {
    final days = snapshot.barDays;
    final total = days.fold<int>(0, (m, d) => m + d.total.inMinutes);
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
                    '${d.day.month}/${d.day.day}',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ActivityColorBar2(
                      const Color(0xff4f46e5),
                      ratio: total == 0 ? 0.0 : d.total.inMinutes / total,
                    ),
                  ),
                  const SizedBox(width: 10),
                  TnumText(
                    formatDuration(
                      d.total,
                      hourUnit: l10n.unitHour,
                      minuteUnit: l10n.unitMinute,
                    ),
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
