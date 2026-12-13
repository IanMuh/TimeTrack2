/// 数据查询 provider（Riverpod 迁移 B2）。
///
/// 只读查询即 provider：页面 watch 查询结果，不再自持仓储副本。
/// 失效规则：
/// - 一切写路径（本地操作/指令/undo 恢复/云/LAN/文件导入/清库）统一 bump
///   [dataRevisionProvider]，本文件所有查询 watch 修订号兜底失效——全局
///   粒度，与迁移前三查询 store 监听修订号的语义一致（B3 设想的精准
///   `ref.invalidate` 未实施，按修订号全局失效并非退化）；
/// - 时钟 tick 不驱动查询：运行中条目的"当前时长"由时长叶子 widget watch
///   `clockTickProvider` 计算，查询结果本身不随时间变化。
library;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/repositories/action_log_repository.dart';
import '../data/repositories/activity_repository.dart';
import '../data/repositories/category_repository.dart';
import '../data/repositories/settings_repository.dart';
import '../data/repositories/stats_repository.dart';
import '../data/repositories/time_entry_repository.dart';
import '../utils/date_time_ext.dart';
import '../utils/result.dart';
import '../viewmodels/action_log.dart';
import '../viewmodels/activity.dart';
import '../viewmodels/selection_tree.dart';
import '../viewmodels/stats/stats_models.dart';
import '../viewmodels/stats/stats_snapshot.dart';
import '../viewmodels/time_entry.dart';
import 'foundation.dart';
import 'infrastructure.dart';

/// 查询失败（把仓储 [AppFailure] 转成 provider 的 error 态，供 UI 重试）。
class DataQueryException implements Exception {
  const DataQueryException(this.message);

  final String message;

  @override
  String toString() => 'DataQueryException: $message';
}

/// 取成功值，失败抛 [DataQueryException]（AsyncValue.error 可被 UI 捕获）。
T requireValue<T>(AppResult<T> result) {
  return switch (result) {
    AppSuccess<T>(:final value) => value,
    AppFailure<T>(:final message) => throw DataQueryException(message),
  };
}

// ---------------------------------------------------------------------------
// 仓储 provider：数据访问的唯一入口（页面与 store 均经此获取）。
// ---------------------------------------------------------------------------

final activityRepositoryProvider = Provider<ActivityRepository>((ref) {
  return ActivityRepository(database: ref.watch(appDatabaseProvider));
});

final settingsRepositoryProvider = Provider<SettingsRepository>((ref) {
  return SettingsRepository(database: ref.watch(appDatabaseProvider));
});

final categoryRepositoryProvider = Provider<CategoryRepository>((ref) {
  return CategoryRepository(database: ref.watch(appDatabaseProvider));
});

final timeEntryRepositoryProvider = Provider<TimeEntryRepository>((ref) {
  return TimeEntryRepository(
    database: ref.watch(appDatabaseProvider),
    activityRepository: ref.watch(activityRepositoryProvider),
    settingsRepository: ref.watch(settingsRepositoryProvider),
  );
});

final statsRepositoryProvider = Provider<StatsRepository>((ref) {
  return StatsRepository(
    activities: ref.watch(activityRepositoryProvider),
    categories: ref.watch(categoryRepositoryProvider),
    entries: ref.watch(timeEntryRepositoryProvider),
  );
});

final actionLogRepositoryProvider = Provider<ActionLogRepository>((ref) {
  return ActionLogRepository(database: ref.watch(appDatabaseProvider));
});

// ---------------------------------------------------------------------------
// 查询
// ---------------------------------------------------------------------------

/// [day] 当天（本地日界）未删条目，startAt 升序。
///
/// 键为"当日零点"：跨午夜后 [currentDayProvider] 变化 → 页面换键自动取新日
/// 数据（不再出现页面停留在昨日、store 已滚到新日的双源问题）。
///
/// **键契约（r 修复）**：family 键必须是**当日零点**——若调用方传
/// `DateTime.now()`，同一自然日会命中不同缓存项（重复查询 + autoDispose
/// 频繁建销），页面在 build 中取 now 还会每次重建换键造成无限重复查询。
/// 当前调用方（`currentDayProvider` / `DateTime(y, m, d - 1)`）都传零点。
/// 断言只在 debug 生效（release 下键仍是调用方原值——provider 体内无法改键），
/// 用于尽早暴露新增调用点传原始 now 的错误。
final dayEntriesProvider =
    FutureProvider.family<List<TimeEntry>, DateTime>((ref, day) async {
  // 数据变更（写路径/同步/undo）统一经修订号失效；查询本身不随时间变化。
  ref.watch(dataRevisionProvider);
  // **与"按日历归一后的同一时刻"比较（r 修复）**：不能用"各字段 == 0"——
  // 在午夜 00:00 触发 DST 跳变的时区（America/Santiago 等），当日本地零点
  // 不存在，`DateTime(y,m,d)` 实际解析为 01:00，逐字段判 0 会对**合法**
  // 调用方误报 AssertionError（页面掉进错误态）。
  assert(
    day == DateTime(day.year, day.month, day.day),
    'dayEntriesProvider 的键必须是当日零点（传入 ${day.toIso8601String()}）'
    '——否则同一自然日会命中不同缓存项',
  );
  final start = DateTime(day.year, day.month, day.day);
  // DST 安全：固定 24h add 在切换日偏移一小时，用日历日 +1。
  final end = DateTime(start.year, start.month, start.day + 1);
  final result =
      await ref.watch(timeEntryRepositoryProvider).entriesForRange(start, end);
  return result;
}, isAutoDispose: true);

/// [range] 范围（起点含、终点不含）未删条目，用于时间线/统计明细。
final rangeEntriesProvider = FutureProvider.family<List<TimeEntry>,
    (DateTime, DateTime)>((ref, range) async {
  ref.watch(dataRevisionProvider);
  final result = await ref
      .watch(timeEntryRepositoryProvider)
      .entriesForRange(range.$1, range.$2);
  return result;
}, isAutoDispose: true);

/// 当前有效活动（未删，含收藏排序）——活动增删改由修订号驱动刷新。
final activitiesProvider = FutureProvider<List<Activity>>((ref) async {
  ref.watch(dataRevisionProvider);
  final result = await ref.watch(activityRepositoryProvider).activities();
  return switch (result) {
    AppSuccess<List<Activity>>(:final value) => value,
    AppFailure<List<Activity>>(:final message) => throw DataQueryException(message),
  };
});

/// 唯一未分配活动的 id（null = 尚未 seed）。
///
/// **失败抛 [DataQueryException] 而非静默返回 null**：原实现把 `AppFailure`
/// 一律映射为 null，与"尚未 seed"在类型上不可区分。现在失败进入 AsyncError。
///
/// **调用方注意（如实声明）**：现有三个消费点（timer_page / today_page /
/// timeline_page）都只读 `AsyncValue.value`，而 `.value` 在 error 态（无
/// previous data 时）返回 null —— 也就是说**数据库故障在 UI 上仍表现为
/// "没有未分配活动"**。要真正让用户感知故障，需把这些消费点改为显式处理
/// `hasError`（或改用错误视图）。此处先保证 provider 层不再把失败伪装成
/// 正常空值，便于后续消费点接入错误态。
final unassignedActivityIdProvider = FutureProvider<String?>((ref) async {
  ref.watch(dataRevisionProvider);
  return requireValue(
    await ref.watch(activityRepositoryProvider).unassignedActivity(),
  ).id;
});

/// 最近 [limit] 条操作日志（时间倒序）。
///
/// 时间线日志视图用：此前页面用 `_logsLoaded` 永久守卫导致打开一次后永不
/// 刷新，改为 provider 后随修订号失效（写操作会 bump）。
final actionLogsProvider =
    FutureProvider.family<List<ActionLog>, int>((ref, limit) async {
  ref.watch(dataRevisionProvider);
  final result = await ref.watch(actionLogRepositoryProvider).logs(limit: limit);
  return switch (result) {
    AppSuccess<List<ActionLog>>(:final value) => value,
    AppFailure<List<ActionLog>>(:final message) => throw DataQueryException(message),
  };
}, isAutoDispose: true);

/// 当天零点（页面传入 [dayEntriesProvider] 前统一归一）。
DateTime dayStartOf(DateTime anyMoment) => anyMoment.startOfDay;

// ---------------------------------------------------------------------------
// 统计（B3：StatsStore 缓存语义由 provider + family 键取代）
// ---------------------------------------------------------------------------

/// 统计查询键：范围 × 选择树选中集 × 过滤参数 × 有效时刻。
///
/// [selectedNodes] 是「分类与事项」树的选中节点键集合
/// （`cat:<分类id>` / `act:<活动id>` / `unassigned`）。空集 = 全未选中
/// → 聚合结果为空（页面首帧传树的全选集合；点「清空」后传空集）。
/// 选中粒度即分组粒度——这是混合粒度聚合的唯一输入。
///
/// [othersLabel] / [unassignedLabel] / [unknownActivityLabel] 由页面从 ARB
/// 注入（纯类型不读本地化）；缺省为中文兜底。三者参与 [==]/[hashCode]：
/// 切换语言后标签变化必须换键重算，否则图表里会留着上一语言的文案。
///
/// [effectiveNow] 仅用于测试注入确定性时刻（键稳定可断言）；页面调用方
/// **不传**——运行中条目的裁剪终点由仓储在执行时取当前时刻（缺省 = now），
/// 重算时机由修订号/参数变更驱动。
class StatsQuery {
  StatsQuery({
    required this.start,
    required this.end,
    required this.includeAuto,
    Set<String>? selectedNodes,
    this.othersLabel = '其他',
    this.unassignedLabel = '未分类',
    this.unknownActivityLabel = '未知事项',
    this.uncoveredLabel = '无事项',
    this.effectiveNow,
    this.includeUncovered = true,
  }) : selectedNodes = (selectedNodes == null || selectedNodes.isEmpty)
            ? const <String>{}
            : Set<String>.unmodifiable(selectedNodes);

  final DateTime start;
  final DateTime end;
  final bool includeAuto;
  final Set<String> selectedNodes;
  final String othersLabel;
  final String unassignedLabel;
  final String unknownActivityLabel;
  final String uncoveredLabel;
  final DateTime? effectiveNow;

  /// 图表是否包含「无事项」段（用户可在图表上单独隐藏）。
  ///
  /// 只影响柱图与环图的分段/占比；树上的「无事项」节点与页头总计恒不受影响。
  final bool includeUncovered;

  @override
  bool operator ==(Object other) =>
      other is StatsQuery &&
      other.start == start &&
      other.end == end &&
      other.includeAuto == includeAuto &&
      other.effectiveNow == effectiveNow &&
      other.othersLabel == othersLabel &&
      other.unassignedLabel == unassignedLabel &&
      other.unknownActivityLabel == unknownActivityLabel &&
      other.uncoveredLabel == uncoveredLabel &&
      other.includeUncovered == includeUncovered &&
      setEquals(other.selectedNodes, selectedNodes);

  @override
  int get hashCode => Object.hash(
        start,
        end,
        includeAuto,
        effectiveNow,
        othersLabel,
        unassignedLabel,
        unknownActivityLabel,
        uncoveredLabel,
        includeUncovered,
        Object.hashAllUnordered(selectedNodes),
      );
}

/// 选择树查询键：范围 × 是否计入自动条目。
///
/// 选择树只依赖「哪些条目在范围内」，与选中集合无关——独立成 provider，
/// 勾选节点时树不需要重建（时长不变），只有聚合结果换键。
class StatsTreeQuery {
  StatsTreeQuery({
    required this.start,
    required this.end,
    required this.includeAuto,
    this.unassignedLabel = '未分类',
    this.unknownActivityLabel = '未知事项',
    this.uncoveredLabel = '无事项',
    this.effectiveNow,
    this.includeEmpty = true,
  });

  final DateTime start;
  final DateTime end;
  final bool includeAuto;
  final String unassignedLabel;
  final String unknownActivityLabel;
  final String uncoveredLabel;
  final DateTime? effectiveNow;

  /// true（默认）= 列出库中全部分类与事项（范围内无记录的显示 0）；
  /// false = 只列范围内有记录的节点。
  final bool includeEmpty;

  @override
  bool operator ==(Object other) =>
      other is StatsTreeQuery &&
      other.start == start &&
      other.end == end &&
      other.includeAuto == includeAuto &&
      other.unassignedLabel == unassignedLabel &&
      other.unknownActivityLabel == unknownActivityLabel &&
      other.uncoveredLabel == uncoveredLabel &&
      other.effectiveNow == effectiveNow &&
      other.includeEmpty == includeEmpty;

  @override
  int get hashCode => Object.hash(
        start,
        end,
        includeAuto,
        unassignedLabel,
        unknownActivityLabel,
        uncoveredLabel,
        effectiveNow,
        includeEmpty,
      );
}

/// 「分类与事项」选择树：范围切片 → 根分类 → 直属事项（带时长）。
///
/// 与 [statsProvider] 共用同一个 `slicesForRange`，保证树上的时长与图上
/// 分片/柱段同一口径。
///
/// 树默认列出**库里全部分类与事项**（范围内无记录的显示 0）——与今日页
/// 一致，用户先看到完整结构再筛选；[StatsTreeQuery.includeEmpty] 可收敛
/// 回「只列范围内有记录的节点」。
///
/// 树上额外挂一个「无事项」根节点（[selectionUncoveredKey]），代表范围内
/// 没有任何条目覆盖的时段——它是完整时间口径的一部分，不可在树里隐藏。
final statsTreeProvider = FutureProvider.family<List<SelectionNode>,
    StatsTreeQuery>((ref, query) async {
  ref.watch(dataRevisionProvider);
  final repo = ref.watch(statsRepositoryProvider);
  // 与 statsProvider 同一时钟口径（见该 provider 内注释）。
  final now = query.effectiveNow ?? ref.watch(nowProvider)?.call() ?? DateTime.now();
  final sliceResult = await repo.slicesForRange(
    start: query.start,
    end: query.end,
    effectiveNow: now,
    includeAuto: query.includeAuto,
  );
  final range = requireValue(sliceResult);
  final categoryById = requireValue(await repo.categoryMap());
  if (!query.includeEmpty) {
    return repo.buildSelectionTree(
      range.slices,
      categoryById: categoryById,
      unassignedLabel: query.unassignedLabel,
      unknownActivityLabel: query.unknownActivityLabel,
      uncovered: range.uncovered,
      uncoveredLabel: query.uncoveredLabel,
    );
  }
  // 全量模式：额外加载全部分类/事项/主分类归属用于补齐无记录节点。
  final categories = requireValue(await repo.categories.categories());
  final activities = requireValue(await repo.activities.activities());
  final links = requireValue(await repo.categories.links());
  final primaryByActivity = <String, String?>{};
  for (final link in links) {
    if (link.isDeleted || !categoryById.containsKey(link.categoryId)) continue;
    // 主分类优先（与仓储 _primaryOf 同语义）：首个有效链接兜底。
    if (link.isPrimary) {
      primaryByActivity[link.activityId] = link.categoryId;
    } else {
      primaryByActivity.putIfAbsent(link.activityId, () => link.categoryId);
    }
  }
  return repo.buildSelectionTree(
    range.slices,
    categoryById: categoryById,
    unassignedLabel: query.unassignedLabel,
    unknownActivityLabel: query.unknownActivityLabel,
    uncovered: range.uncovered,
    uncoveredLabel: query.uncoveredLabel,
    includeEmpty: true,
    categories: categories,
    activities: activities,
    primaryCategoryByActivity: primaryByActivity,
  );
}, isAutoDispose: true);

/// 统计聚合：范围/选中集/过滤参数变化即新 family 键；写路径 bump 修订号失效。
///
/// 输出三份同口径视图（都由同一批切片算出，数字不会互相打架）：
/// - [StatsSnapshot.rows]：占比图分组行（混合粒度）；
/// - [StatsSnapshot.barDays]：按日事项堆叠柱图数据；
/// - [StatsSnapshot.totalDuration]：页头总计。
///
/// 「无事项」段受 [StatsQuery.includeUncovered] 控制（图表可单独隐藏），
/// 但它始终参与 [StatsSnapshot.uncoveredDuration]，树节点不受开关影响。
final statsProvider = FutureProvider.family<StatsSnapshot, StatsQuery>(
  (ref, query) async {
    ref.watch(dataRevisionProvider);
    final repo = ref.watch(statsRepositoryProvider);
    // 时钟必须走注入点（测试固定时钟；生产为系统时钟）。直接 `DateTime.now()`
    // 会让"尚未到来的日期"在注入时钟下被当成已过去，柱图凭空补出灰色空档。
    final now = query.effectiveNow ?? ref.watch(nowProvider)?.call() ?? DateTime.now();
    final sliceResult = await repo.slicesForRange(
      start: query.start,
      end: query.end,
      effectiveNow: now,
      includeAuto: query.includeAuto,
    );
    final range = requireValue(sliceResult);
    // 选择树/聚合都在仓储纯函数里做（分类映射仅此处需要一次查询）。
    final categoryById = requireValue(await repo.categoryMap());
    // 选中集之外的条目不计入任何输出（总计/柱图/分组同口径）。
    final selected = repo.selectSlices(range.slices, query.selectedNodes);
    // 「无事项」是树上的一个根节点：勾了才算进统计（清空全选时不显示）。
    // 图表开关（includeUncovered）只决定柱图/环图是否画它，不影响总计。
    final uncoveredSelected =
        query.selectedNodes.contains(selectionUncoveredKey);
    final uncoveredForCharts =
        query.includeUncovered && uncoveredSelected ? range.uncovered : Duration.zero;
    final rows = repo.aggregate(
      selected,
      selectedNodes: query.selectedNodes,
      categoryById: categoryById,
      unassignedLabel: query.unassignedLabel,
      unknownActivityLabel: query.unknownActivityLabel,
      uncovered: uncoveredForCharts,
      uncoveredLabel: query.uncoveredLabel,
    );
    // 传入范围边界：范围内每一天都产出（含空日），柱间距均匀、不丢天。
    final barDays = repo.buildBarDays(
      selected,
      rangeStart: query.start,
      rangeEnd: query.end,
      effectiveEnd: now,
      othersLabel: query.othersLabel,
      unknownActivityLabel: query.unknownActivityLabel,
      includeUncovered: uncoveredForCharts > Duration.zero,
      uncoveredLabel: query.uncoveredLabel,
    );
    var total = Duration.zero;
    for (final slice in selected) {
      total += slice.duration;
    }
    // 总计包含「无事项」（勾选时）——它是完整时间口径的一部分，不可隐藏。
    if (uncoveredSelected) total += range.uncovered;    return StatsSnapshot(
      start: query.start,
      end: query.end,
      rows: List<StatsGroupRow>.unmodifiable(rows),
      barDays: List<StatsBarDay>.unmodifiable(barDays),
      totalDuration: total,
      uncoveredDuration: uncoveredSelected ? range.uncovered : Duration.zero,
      containsRunningEntry: range.hasRunningEntry,
      selectedNodes: query.selectedNodes,
      includeAuto: query.includeAuto,
    );
  },
  isAutoDispose: true,
);
