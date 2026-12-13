import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../components/activity_picker/activity_picker.dart';
import '../components/entry_editor_dialog.dart';
import '../components/feedback.dart';
import '../components/page_frame.dart';
import '../components/state_views.dart';
import '../l10n/app_localizations.dart';
import '../providers/bootstrap.dart';
import '../providers/data.dart';
import '../providers/engines.dart';
import '../providers/foundation.dart';
import '../utils/day_metrics.dart';
import '../viewmodels/action_log.dart';
import '../viewmodels/activity.dart';
import '../viewmodels/commands/command_invocation.dart';
import '../viewmodels/time_entry.dart';
import 'timeline_widgets.dart';

/// 时间线页（契约 §4.3）：竖向时间轴主视图 + 24h 概览条 + 日志视图。
///
/// 动作全部经 [CommandDispatcher]（铁律 7）。编辑保存与"延伸到当前时刻"
/// 均走单条 entry_update 指令（一条撤销记录）；时间选项相对条目所在日还原，
/// 显式 --end 早于起点视为次日凌晨（跨零点延伸）。
/// **仍挂账**：
/// - add 指令的 start/end 仅支持当日时刻（跨日移动条目能力未收口）；
/// - "最长连续" 口径暂取单条最大时长（未接合并阈值设置）。
///
/// 布局（紧凑重排版）：整页是**一条** [CustomScrollView]，条目行固定
/// [kTlRowHeight] 高、`SliverFixedExtentList` 懒构建。此前"时间轴 + 比例条
/// + 条目明细表"三份全量渲染同一批数据，滚动距离是内容的两三倍。
class TimelinePage extends ConsumerStatefulWidget {
  const TimelinePage({super.key});

  @override
  ConsumerState<TimelinePage> createState() => _TimelinePageState();
}

class _TimelinePageState extends ConsumerState<TimelinePage> {
  /// 时制偏好（设置即时生效——设置保存会 bump 修订号，查询 provider 失效重建）。
  bool get _use24 =>
      ref.read(settingsStoreProvider).current?.use24HourFormat ?? true;
  AppLocalizations get l10n => AppLocalizations.of(context)!;

  static const _spans = [1, 3, 7]; // 今天/三天/本周（天）

  int _spanIndex = 0;
  bool _viewEntries = true; // 条目 / 日志

  /// 行密度（页面内视图状态，随壳保活常驻）。
  TlDensity _density = TlDensity.compact;

  /// 多日视图里被用户**展开**的非锚点日期（默认折叠）。
  ///
  /// 单一真源：默认态由"是否等于锚点日"决定，用户的显式操作只写在
  /// [_expandedDays] 里——不再维护 collpsed/expanded 两个互补集合
  /// （两集合可能同时含同一日期，导致折叠后永远展不开）。
  final Set<DateTime> _expandedDays = {};

  /// 锚点日被显式折叠时置位（默认展开）。
  bool _anchorCollapsed = false;

  /// 锚点日；[_followToday] 为真时 build 中跟随 [currentDayProvider] 前移
  /// （跨午夜不再停留昨日）。
  DateTime _anchor = _today();
  bool _followToday = true;

  /// 滚动控制器 + 最近测量到的条目区在滚动内容中的 y 偏移（首帧后测得，
  /// 用于"跳到现在"把固定行高换算成滚动偏移）。
  final _scroll = ScrollController();
  final _entriesOriginKey = GlobalKey();
  double? _entriesOrigin;
  bool _didAutoScroll = false;

  /// 每个日期的滚动位置（切日回来不回顶；壳保活下页面 state 常驻）。
  final Map<DateTime, double> _offsets = {};

  /// 待还原滚动位置的日期（切日后置位，由 [_scheduleAutoScroll] 的
  /// post-frame 回调在新内容完成布局后消费——直接 addPostFrameCallback
  /// 会在 setState 触发的重建之前跑，跳的是旧内容的高度）。
  DateTime? _pendingRestore;

  /// 每次 build 从 provider 同步的只读快照（指令送达/对话框里要用
  /// 同一份数据；不再是“缓存事实源”，失效由 provider 负责）。
  List<Activity> _activities = const [];
  List<ActionLog> _logs = const [];
  List<TimeEntry> _entries = const [];
  String? _unassignedId;

  /// 活动 id → 主分类路径（`工作·开发`）；未挂分类的活动不在表内。
  Map<String, String> _categoryLabels = const {};

  /// 编辑对话框打开时的初始活动 id（编辑态）：--activity 仅在用户显式
  /// 更换活动时传入的比对基准（防预填的首个活动被静默落库）。
  String? _editorInitialActivityId;

  static DateTime _today() {
    final n = DateTime.now();
    return DateTime(n.year, n.month, n.day);
  }

  (DateTime, DateTime) get _range =>
      (_anchor, _anchor.add(Duration(days: _spans[_spanIndex])));

  bool get _isFuture => _anchor.isAfter(_today());

  /// 只有"今天"能补记：`add` 指令只接受 HH:MM（锚定今日），历史/未来日期
  /// 上补记会把条目静默建到今天。这些日期仍显示空闲时长，但不可点击。
  bool get _canFillIdle => _anchor == _today();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 汇总（口径：范围条目裁剪；最长连续暂取单条最大——挂账批次 6）
  // ---------------------------------------------------------------------------

  /// 最长连续（暂取单条最大时长——挂账批次 6：应接合并阈值后的连续段）。
  ///
  /// 同样按 [_range] 双向裁剪：跨夜条目只计落入本范围的部分，运行中条目
  /// 在历史范围里只到范围终点，否则"最长连续"会被未结束条目撑成十几小时。
  Duration _longest(DateTime now) {
    var v = Duration.zero;
    for (final e in _entries) {
      final d = e.durationInWindow(
        windowStart: _range.$1,
        windowEnd: _range.$2,
        now: now,
      );
      if (d > v) v = d;
    }
    return v;
  }

  /// 范围指标：上下界都裁剪（[_range] 半开区间）。运行中条目在历史范围里
  /// 只计到范围终点，不按"到现在"虚增。
  DayMetrics _metricsAt(DateTime now) => computeDayMetrics(
    _entries,
    dayStart: _range.$1,
    dayEnd: _range.$2,
    now: now,
    unassignedActivityId: _unassignedId,
  );

  /// 「无事项」总时长，口径与时间轴上实际画出的空档行**完全一致**：
  /// 当天开头到首条之前、条目之间、末条到当前时刻（未来不计）。
  ///
  /// - 单日视图：整段连续算，左界 = 锚点日零点、右界 = min(锚点日 24:00, now)；
  /// - 多日视图：逐日分组算，每日只算自己那一天（隔夜断档不算——昨天
  ///   23:00 到今天 09:00 是隔夜，不是当天没有事项）。
  ///
  /// 与时间轴共用 [tlRowSpecs]：两处若各算一套就会出现"行上画着 8 小时
  /// 无事项、汇总显示 0"的矛盾。
  Duration _uncoveredTotal(DateTime now) {
    var total = Duration.zero;
    void accumulate(
      List<TimeEntry> list, {
      required DateTime windowStart,
      required DateTime windowEnd,
    }) {
      for (final spec in tlRowSpecs(
        list,
        now: now,
        density: TlDensity.compact,
        includeIdle: true,
        gapStart: windowStart,
        gapEnd: windowEnd,
      )) {
        final from = spec.idleFrom;
        final to = spec.idleTo;
        if (from != null && to != null) total += to.difference(from);
      }
    }

    if (_spanIndex == 0) {
      final dayEnd = DateTime(_anchor.year, _anchor.month, _anchor.day + 1);
      accumulate(
        [..._entries]..sort((a, b) => a.startAt.compareTo(b.startAt)),
        windowStart: _anchor,
        windowEnd: now.isBefore(dayEnd) ? now : dayEnd,
      );
      return total;
    }
    final byDay = <DateTime, List<TimeEntry>>{};
    for (final e in _entries) {
      final d = DateTime(e.startAt.year, e.startAt.month, e.startAt.day);
      byDay.putIfAbsent(d, () => []).add(e);
    }
    // 范围内每一天都要算（含没记录的日子——那些整天都是「无事项」）。
    var cursor = DateTime(_anchor.year, _anchor.month, _anchor.day);
    while (cursor.isBefore(_range.$2)) {
      final dayEnd = DateTime(cursor.year, cursor.month, cursor.day + 1);
      final end = now.isBefore(dayEnd) ? now : dayEnd;
      if (end.isAfter(cursor)) {
        accumulate(
          (byDay[cursor] ?? const <TimeEntry>[])
            ..sort((a, b) => a.startAt.compareTo(b.startAt)),
          windowStart: cursor,
          windowEnd: end,
        );
      }
      cursor = dayEnd;
    }
    return total;
  }

  /// 未分配条目在时间线上合并显示，故不参与主分类标注。
  Map<String, String> _buildCategoryLabels() {
    final store = ref.read(categoryStoreProvider);
    final byId = store.categoryById;
    final primary = <String, String>{};
    for (final link in store.links) {
      if (link.isDeleted) continue;
      if (link.isPrimary) primary[link.activityId] = link.categoryId;
    }
    final labels = <String, String>{};
    for (final entry in primary.entries) {
      final chain = store.ancestorChains[entry.value] ?? const <String>[];
      final names = <String>[
        for (final id in chain)
          if (byId[id] != null) byId[id]!.name,
        if (byId[entry.value] != null) byId[entry.value]!.name,
      ];
      if (names.isNotEmpty) labels[entry.key] = names.join('·');
    }
    return labels;
  }

  // ---------------------------------------------------------------------------
  // 指令通道动作
  // ---------------------------------------------------------------------------

  static String _hm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  Activity? _activityById(String? id) {
    if (id == null) return null;
    for (final a in _activities) {
      if (a.id == id) return a;
    }
    return null;
  }

  /// CommandResult 成败（fold 语义——CommandResult 无 isSuccess getter）。
  bool _ok(CommandResult r) =>
      r.fold(onSuccess: (_) => true, onFailure: (_) => false);

  Future<bool> _submitEntry(EntryEditDraft draft) async {
    // --end 三态：keepRunning = 不传（部分更新语义下运行条目保持无 end，
    // 防"编辑运行中条目保存即被结束"）；endIsNow = 特值 'now'（绝对当前
    // 时刻，跨天条目不受 HH:MM 按条目所在日还原影响）；其余 = HH:MM。
    final options = <String, String>{
      'start': _hm(draft.start),
      if (!draft.keepRunning) //
        'end': draft.endIsNow ? 'now' : _hm(draft.end!),
      // 无条件传（含空串 = 清空备注）——按非空省略会让"删光备注保存"失效。
      'note': draft.note,
    };
    if (draft.entryId != null) {
      // 编辑 = 单条 entry_update 指令（一条撤销记录，批次 5a 收口）。
      // --activity 仅在用户显式更换活动时传（与打开对话框时的初始选择
      // 比对）：条目原活动不在当前列表（已删/页面加载后新建）时对话框
      // 会预填首个活动，无条件传会把条目静默改挂——不传 = 部分更新语义
      // 下的"保持现有活动"。
      final target = _activityById(draft.activityId);
      final r = await ref
          .read(commandDispatcherProvider)
          .dispatch(
            CommandInvocation(
              name: 'entry_update',
              args: [draft.entryId!],
              options: {
                ...options,
                if (target != null && target.id != _editorInitialActivityId)
                  'activity': target.name,
              },
            ),
          );
      return _ok(r);
    }
    final targetNew =
        _activityById(draft.activityId) ?? _activities.firstOrNull;
    if (targetNew == null) return false;
    final r = await ref
        .read(commandDispatcherProvider)
        .dispatch(
          CommandInvocation(
            name: 'add',
            args: [targetNew.name],
            options: {
              ...options,
              // add 指令需要 HH:MM（不支持 now 特值）；新条目必在今日，HH:MM
              // 锚定无漂移。
              'end': _hm(draft.end ?? DateTime.now()),
            },
          ),
        );
    return _ok(r);
  }

  // ---------------------------------------------------------------------------
  // 编辑对话框（活动选择复用合并选择器）
  // ---------------------------------------------------------------------------

  Future<void> _openEditor({
    TimeEntry? entry,
    DateTime? initialStart,
    DateTime? initialEnd,
  }) async {
    if (_activities.isEmpty) {
      showAppSnackBar(context, message: l10n.tlNoActivity, isError: true);
      return;
    }
    var selected = entry == null
        ? _activities.firstWhere(
            (a) => a.id != _unassignedId,
            orElse: () => _activities.first,
          )
        : (_activityById(entry.activityId) ?? _activities.first);
    _editorInitialActivityId = entry == null ? null : selected.id;
    await showEntryEditorDialog(
      context,
      use24: _use24,
      entry: entry,
      currentActivityId: selected.id,
      currentActivityName: selected.name,
      currentActivityColor: selected.color,
      onPickActivity: () async {
        // 在编辑器之上打开合并选择器（选择即回填编辑器字段）。
        final picked = await _pickActivity();
        if (picked != null && mounted) {
          setState(() => selected = picked);
        }
      },
      existing: _entries,
      onSubmit: _submitEntry,
      initialStart: initialStart,
      initialEnd: initialEnd,
      onDelete: (id) async => _ok(
        await ref
            .read(commandDispatcherProvider)
            .dispatch(CommandInvocation(name: 'delete', args: [id])),
      ),
      onMerge: (id, direction) async => _ok(
        await ref
            .read(commandDispatcherProvider)
            .dispatch(
              CommandInvocation(
                name: 'merge',
                args: [id],
                options: {'direction': direction},
              ),
            ),
      ),
      onSplit: (id, at) async => _ok(
        await ref
            .read(commandDispatcherProvider)
            .dispatch(
              CommandInvocation(
                name: 'split',
                args: [id],
                options: {'at': _hm(at)},
              ),
            ),
      ),
      onExtendToNow: (id) async {
        // 延伸 = 单条 entry_update（--end=now 绝对语义，跨天遗留条目也
        // 精确结束在当前时刻；HH:MM 会按条目所在日还原，≥2 天前的条目
        // 会算错）。
        return _ok(
          await ref
              .read(commandDispatcherProvider)
              .dispatch(
                CommandInvocation(
                  name: 'entry_update',
                  args: [id],
                  options: const {'end': 'now'},
                ),
              ),
        );
      },
    );
  }

  Future<Activity?> _pickActivity() async {
    final category = ref.read(categoryStoreProvider);
    final primary = <String, String?>{};
    final all = <String, Set<String>>{};
    for (final link in category.links) {
      all.putIfAbsent(link.activityId, () => {}).add(link.categoryId);
      if (link.isPrimary) primary[link.activityId] = link.categoryId;
    }
    for (final a in _activities) {
      primary.putIfAbsent(a.id, () => null);
      all.putIfAbsent(a.id, () => {});
    }
    final model = ActivityPickerModel(
      activities: _activities,
      categories: category.all,
      descendantsOf: category.descendantsOf,
      childrenByParent: category.childrenByParent,
      categoryNameChain: category.categoryNameChains,
      primaryCategoryIdByActivity: primary,
      categoryIdsByActivity: all,
    );
    Activity? picked;
    final events = ActivityPickerEvents(onSelectActivity: (a) => picked = a);
    // 契约 §5.1：移动（<600）= 底部抽屉形态——桌面双栏弹窗左栏固定 232px，
    // 紧凑视口下活动列表只剩几十像素（与计时页同款分支）。
    if (MediaQuery.sizeOf(context).width >= 600) {
      await showActivityCategoryPickerDialog(
        context,
        model: model,
        events: events,
      );
    } else {
      await showActivityCategoryPickerSheet(
        context,
        model: model,
        events: events,
      );
    }
    return picked;
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // 跟随今天：跨午夜由 currentDayProvider 驱动翻日（旧实现锚点固定在
    // initState，午夜后与数据窗口错位）。
    final today = ref.watch(currentDayProvider);
    if (_followToday) _anchor = today;
    // 变更桥接：24 小时制等设置变更需重建时间轴；分类变更需重算主分类列。
    ref.watch(settingsChangeProvider);
    ref.watch(categoryChangeProvider);

    // 查询即 provider：切日/切跨度只改键，不手工 reload；写操作会 bump
    // 修订号 → provider 失效 → 本页重建。
    final range = _range;
    final entriesAsync = ref.watch(rangeEntriesProvider(range));
    _entries = entriesAsync.value ?? const [];
    _activities = ref.watch(activitiesProvider).value ?? _activities;
    _unassignedId = ref.watch(unassignedActivityIdProvider).value;
    _categoryLabels = _buildCategoryLabels();
    if (!_viewEntries) {
      _logs = ref.watch(actionLogsProvider(50)).value ?? const [];
    }

    if (!entriesAsync.hasValue) {
      if (entriesAsync.hasError) {
        return ErrorStateView(
          message: l10n.timerLoadFailed,
          onRetry: () => ref.invalidate(rangeEntriesProvider(range)),
        );
      }
      return const LoadingStateView();
    }

    // 运行中条目时长随时间增长：仅存在运行条目时订阅 1Hz tick。
    final hasRunning = _entries.any((e) => e.endAt == null);
    final now = hasRunning ? ref.watch(clockTickProvider) : DateTime.now();
    final m = _metricsAt(now);
    final width = MediaQuery.sizeOf(context).width;
    final metrics = TlRowMetrics.of(width, use24: _use24);

    final uncoveredTotal = _uncoveredTotal(now);
    final body = CustomScrollView(
      controller: _scroll,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
          sliver: SliverList.list(
            children: [
              _buildToolbar(),
              const SizedBox(height: 12),
              TlSummaryStrip(
                l10n: l10n,
                total: m.total,
                sessions: m.sessions,
                longest: _longest(now),
                // 「无事项」只在真有 ≥5 分钟空档时出现（0 是噪音；隔夜断档
                // 已按日截断，不会虚高）。
                idle: uncoveredTotal.inMinutes > 0 ? uncoveredTotal : null,
              ),
              if (_isFuture) ...[
                const SizedBox(height: 10),
                AppBanner(
                  type: AppBannerType.info,
                  title: l10n.tlFutureBanner,
                ),
              ],
              if (_viewEntries) ...[
                const SizedBox(height: 12),
                // 24h 概览条：一天形状的全局导航（多日跨度下无单日坐标，隐藏）。
                // 空日照画（只有底色与现在线）——与有记录时同一条、同位置。
                if (_spanIndex == 0)
                  TlOverviewStrip(
                    entries: _entries,
                    unassignedActivityId: _unassignedId,
                    dayStart: range.$1,
                    now: now,
                    onEntryTap: (e) => _openEditor(entry: e),
                  ),
                const SizedBox(height: 4),
              ],
            ],
          ),
        ),
        if (!_viewEntries)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 40),
            sliver: _buildLogsSliver(),
          )
        else
          // 无记录不再换成整块空态：条目区照常铺开（行数为 0），页头汇总、
          // 24h 概览条与时间轴骨架都与有记录时同一套结构。
          ..._buildEntrySlivers(metrics: metrics, now: now),
        const SliverToBoxAdapter(child: SizedBox(height: 40)),
      ],
    );

    _scheduleAutoScroll(now);

    return PageFrame(
      maxWidth: double.infinity,
      child: Stack(
        children: [
          body,
          if (_viewEntries && _entries.isNotEmpty && _spanIndex == 0)
            _buildNowButton(now),
        ],
      ),
    );
  }

  /// 首帧后测量条目区起点，并（仅一次）把视口定位到"现在 − 2 小时"。
  ///
  /// 行高固定，偏移 = 条目区起点 + 行号 × [kTlRowHeight]；不需要给每行
  /// 挂 key 再 `ensureVisible`（懒构建下目标行可能尚未创建）。
  ///
  /// 每次 build 都重测起点：切跨度/切视图会改变上方汇总带与横幅的高度，
  /// 缓存一次会得到过期偏移（"现在"按钮跳到错误位置）。
  void _scheduleAutoScroll(DateTime now) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = _entriesOriginKey.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached) {
        _entriesOrigin = null;
      } else {
        _entriesOrigin = box.localToGlobal(Offset.zero).dy + _scroll.offset;
      }
      // 切日还原优先于首帧自动定位。
      final restore = _pendingRestore;
      if (restore != null) {
        _pendingRestore = null;
        if (_scroll.hasClients) {
          _scroll.jumpTo(
            (_offsets[restore] ?? 0).clamp(
              0.0,
              _scroll.position.maxScrollExtent,
            ),
          );
        }
        return;
      }
      if (_didAutoScroll || _entries.isEmpty || _entriesOrigin == null) return;
      _didAutoScroll = true;
      _scrollToTime(now, animate: false);
    });
  }

  /// 滚动到 [time] 附近（该时刻之前 30 分钟处，留一点上下文）。
  ///
  /// 偏移用 [tlRowSpecs] 累加成**真实**行高之和（比例密度与空闲行都会改变
  /// 行位置，按固定 36px × 行号估算会跳偏）。仅在单日视图可用——多日视图
  /// 还有日头与分组间距，直接回顶更可靠。
  void _scrollToTime(DateTime time, {required bool animate}) {
    final origin = _entriesOrigin;
    if (origin == null || !_scroll.hasClients) return;

    double target = origin;
    if (_spanIndex == 0) {
      final sorted = [..._entries]
        ..sort((a, b) => a.startAt.compareTo(b.startAt));
      final specs = tlRowSpecs(
        sorted,
        now: DateTime.now(),
        density: _density,
        includeIdle: true,
        windowStart: _range.$1,
        windowEnd: _range.$2,
      );
      final pivot = time.subtract(const Duration(minutes: 30));
      var offset = 0.0;
      for (final spec in specs) {
        final entry = spec.entry;
        if (entry != null && !entry.startAt.isBefore(pivot)) break;
        offset += spec.height;
      }
      target += offset;
    }
    target = (target - 60).clamp(0.0, _scroll.position.maxScrollExtent);
    if (animate) {
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    } else {
      _scroll.jumpTo(target);
    }
  }

  Widget _buildNowButton(DateTime now) {
    return Positioned(
      right: 24,
      bottom: 24,
      child: FloatingActionButton.small(
        heroTag: 'timeline-now',
        tooltip: l10n.tlNow,
        onPressed: () => _scrollToTime(DateTime.now(), animate: true),
        child: const Icon(Icons.my_location_rounded, size: 18),
      ),
    );
  }

  /// 条目区 slivers：单日一个无头分组；多日按日期倒序分组（粘性日头）。
  List<Widget> _buildEntrySlivers({
    required TlRowMetrics metrics,
    required DateTime now,
  }) {
    final sorted = [..._entries]..sort((a, b) => a.startAt.compareTo(b.startAt));
    final sections = <Widget>[];

    if (_spanIndex == 0) {
      // 单日：无日头，条目区起点用零高度探针测量（跳到现在用）。
      sections.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          sliver: SliverToBoxAdapter(
            child: SizedBox(key: _entriesOriginKey, height: 0),
          ),
        ),
      );
      sections.add(
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          sliver: TlTimelineSection(
            entries: sorted,
            now: now,
            unassignedActivityId: _unassignedId,
            metrics: metrics,
            density: _density,
            windowStart: _range.$1,
            windowEnd: _range.$2,
            onEntryTap: (e) => _openEditor(entry: e),
            showIdle: true,
            // 仅今天可补记（add 指令锚定今日，见 [_canFillIdle]）。
            onIdleTap: _canFillIdle
                ? (start, end) =>
                      _openEditor(initialStart: start, initialEnd: end)
                : null,
            categoryLabelOf: (e) => _categoryLabels[e.activityId],
          ),
        ),
      );
      return sections;
    }

    final byDay = <DateTime, List<TimeEntry>>{};
    for (final e in sorted) {
      final d = DateTime(e.startAt.year, e.startAt.month, e.startAt.day);
      byDay.putIfAbsent(d, () => []).add(e);
    }
    // 默认只展开锚点日：切到"本周"不会一次铺开几百行。
    final anchorDay = DateTime(_anchor.year, _anchor.month, _anchor.day);
    // 组头覆盖：范围内**已有记录的日子** + **已经过去的空日子**（整天都是
    // 「无事项」，要能看见）。纯未来的空日子不列——那里没有已发生的时间。
    final elapsedDays = <DateTime>[];
    var cursor = DateTime(_anchor.year, _anchor.month, _anchor.day);
    while (cursor.isBefore(_range.$2)) {
      if (now.isAfter(cursor)) elapsedDays.add(cursor);
      cursor = DateTime(cursor.year, cursor.month, cursor.day + 1);
    }
    final daySet = <DateTime>{...byDay.keys, ...elapsedDays};
    // 范围内一条记录都没有且还没到今天时，仍保留锚点日的组头（0 条、
    // 可折叠）——空跨度的骨架与有记录时一致，不退化成整块空态。
    final days = daySet.isEmpty
        ? [anchorDay]
        : (daySet.toList()..sort((a, b) => b.compareTo(a)));
    for (final day in days) {
      final isAnchor = day == anchorDay;
      final collapsed = isAnchor
          ? _anchorCollapsed
          : !_expandedDays.contains(day);
      sections.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            24,
            day == days.first ? 12 : 8,
            24,
            day == days.last ? 40 : 0,
          ),
          sliver: TlTimelineSection(
            day: day,
            entries: byDay[day] ?? const [],
            now: now,
            unassignedActivityId: _unassignedId,
            metrics: metrics,
            density: _density,
            windowStart: _range.$1,
            windowEnd: _range.$2,
            collapsed: collapsed,
            onToggleCollapsed: () => setState(() {
              if (isAnchor) {
                _anchorCollapsed = !_anchorCollapsed;
              } else if (collapsed) {
                _expandedDays.add(day);
              } else {
                _expandedDays.remove(day);
              }
            }),
            onEntryTap: (e) => _openEditor(entry: e),
            showIdle: true,
            // 仅今天可补记（add 指令锚定今日，见 [_canFillIdle]）。
            onIdleTap: _canFillIdle
                ? (start, end) =>
                      _openEditor(initialStart: start, initialEnd: end)
                : null,
            categoryLabelOf: (e) => _categoryLabels[e.activityId],
          ),
        ),
      );
    }
    return sections;
  }

  Widget _buildToolbar() {
    return Wrap(
      spacing: 10,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          l10n.navTimeline,
          style: const TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.3,
          ),
        ),
        FilledButton.icon(
          onPressed: () => _openEditor(),
          icon: const Icon(Icons.add, size: 16),
          label: Text(l10n.tlAdd),
        ),
        IconButton(
          tooltip: l10n.todayPrevDay,
          icon: const Icon(Icons.chevron_left_rounded),
          onPressed: () => _shift(-1),
        ),
        IconButton(
          tooltip: l10n.todayPickDate,
          icon: const Icon(Icons.calendar_month_outlined, size: 18),
          onPressed: _pickDate,
        ),
        IconButton(
          tooltip: l10n.todayNextDay,
          icon: const Icon(Icons.chevron_right_rounded),
          onPressed: () => _shift(1),
        ),
        _segmented(
          options: [l10n.tlSpanToday, l10n.tlSpanThree, l10n.tlSpanWeek],
          selected: _spanIndex,
          onSelect: (i) {
            if (i == _spanIndex) return;
            // 跨度切换会改变内容高度与分组结构：位置缓存对新布局无意义，
            // 回顶更可预期（否则会停在旧跨度的偏移上）。
            _offsets.clear();
            _pendingRestore = _anchor;
            setState(() => _spanIndex = i);
          },
        ),
        _segmented(
          options: [l10n.tlViewEntries, l10n.tlViewLogs],
          selected: _viewEntries ? 0 : 1,
          onSelect: (i) => setState(() => _viewEntries = i == 0),
        ),
        // 密度：只在条目视图有意义（日志行高固定）。
        if (_viewEntries)
          _segmented(
            options: [l10n.tlDensityCompact, l10n.tlDensityProportional],
            selected: _density == TlDensity.compact ? 0 : 1,
            onSelect: (i) => setState(
              () => _density = i == 0
                  ? TlDensity.compact
                  : TlDensity.proportional,
            ),
          ),
      ],
    );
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
      child: Row(
        mainAxisSize: MainAxisSize.min,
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

  /// 切日：保存当前滚动位置，切换后由 [_scheduleAutoScroll] 在新内容
  /// 完成布局的帧上还原（壳保活下不回顶）。
  void _goToAnchor(DateTime day) {
    if (_scroll.hasClients) _offsets[_anchor] = _scroll.offset;
    _pendingRestore = day;
    setState(() {
      _followToday = false;
      _anchor = day;
    });
  }

  void _shift(int days) => _goToAnchor(_anchor.add(Duration(days: days)));

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _anchor,
      firstDate: DateTime.now().subtract(const Duration(days: 365 * 3)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (picked != null) {
      _goToAnchor(DateTime(picked.year, picked.month, picked.day));
    }
  }

  Widget _buildLogsSliver() {
    final scheme = Theme.of(context).colorScheme;
    if (_logs.isEmpty) {
      return SliverToBoxAdapter(
        child: EmptyStateView(
          icon: Icons.receipt_long_outlined,
          title: l10n.tlLogsEmpty,
        ),
      );
    }
    return SliverList.separated(
      itemCount: _logs.length,
      separatorBuilder: (_, _) =>
          Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
      itemBuilder: (context, i) {
        final log = _logs[i];
        return TlLogRow(
          typeLabel: _logLabel(log.actionType),
          typeColor: _logColor(log.actionType),
          occurredAt: log.occurredAt,
          message: log.message,
          deviceId: log.deviceId,
        );
      },
    );
  }

  String _logLabel(ActionType t) => switch (t) {
    ActionType.switch_ => l10n.logSwitch,
    ActionType.stop => l10n.logStop,
    ActionType.edit => l10n.logEdit,
    ActionType.delete => l10n.logDelete,
    ActionType.undo => l10n.logUndo,
    ActionType.redo => l10n.logRedo,
    ActionType.merge => l10n.logMerge,
    ActionType.manual => l10n.logManual,
    ActionType.split => l10n.logSplit,
    ActionType.activityDelete => l10n.logActivityDelete,
    ActionType.categoryCreate => l10n.logCategoryCreate,
    ActionType.categoryUpdate => l10n.logCategoryUpdate,
    ActionType.categoryDelete => l10n.logCategoryDelete,
    // 兜底：未显式映射的类型（含 unknown 保留桶）走本地化通用文案，
    // 不再输出枚举名（英文硬编码违反铁律 6）。
    _ => l10n.logUnknown,
  };

  Color _logColor(ActionType t) => switch (t) {
    ActionType.switch_ => const Color(0xff6366f1),
    ActionType.stop => const Color(0xfff43f5e),
    ActionType.edit => const Color(0xff0ea5e9),
    ActionType.delete => const Color(0xffdc2626),
    ActionType.undo => const Color(0xff8b5cf6),
    ActionType.redo => const Color(0xffa78bfa),
    ActionType.merge => const Color(0xfff59e0b),
    ActionType.manual => const Color(0xff10b981),
    ActionType.split => const Color(0xff14b8a6),
    _ => const Color(0xff71717a),
  };
}
