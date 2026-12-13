/// 计时核心 store（模块 3b）：时间条目全部写路径的单一入口。
///
/// 职责：
/// - **统一写路径**：switch/stop/add/split/merge/delete 全部经仓储执行；
/// - **undo/redo 包装**：每次操作记录快照 diff（undo 恢复操作前、redo 恢复
///   操作后），由 [UndoStore] 统一两阶段校验/应用；
/// - **dataRevision 递增**：写成功后 bump（不变式 9，UI 派生缓存失效）；
/// - **ActionLog**：仓储写路径内部已记（switch/stop/manual/split/merge/delete）；
/// - **isAuto 透传**：TrackingStore（模块 3c）自动记录命中后经
///   [switchToActivity]/[addEntry] 透传 isAuto=true（2c' 新功能落位）。
///
/// undo 恢复语义（与数据层设计一致）：
/// - **快照权威**（非 LWW）：恢复的是操作时快照状态，不比较远端更新；
///   冲突校验由 [TimerChangeApplier.validate] 完成（当前行存在且未删）；
/// - **updatedAt 推进到 now**：恢复作为一次新修改参与同步传播；
/// - 软删行（null 快照的旧行）经 [TimeEntryRepository.entryByIdIncludingDeleted]
///   读取软删态作为 after 快照。
///
/// 各操作 undo 记录（before=恢复操作前 / after=恢复操作后）：
/// | 操作 | before | after | undo | redo |
/// |---|---|---|---|---|
/// | add（新建） | null | 新条目 | 软删新条目 | 恢复新条目 |
/// | update（编辑） | 旧行全集复活+新段软删 | 新段全集复活+旧行软删 | 对称换血复原旧时段 | 对称换血重放新时段 |
/// | split | 原条目 | 原条目软删 | 恢复原条目 | 软删原条目 |
/// | merge | 原条目+邻居 | 原条目软删 | 恢复二者 | 软删原条目 |
/// | delete | 原条目 | 原条目软删 | 恢复 | 软删 |
/// | switch/stop | 旧运行条目 | 无动作 | 旧运行恢复未结束态 | 保持现状 |
///
/// 注：switch/stop 的 after 为空操作（[TimerEntryChange] 空 ops）——redo 保持
/// 新运行条目现状；跨条目的完整时间线重放不在本地 undo 语义内（冲突校验
/// 会让时序不一致的恢复被拒）。
library;

import '../data/repositories/time_entry_repository.dart';
import '../utils/result.dart';
import '../viewmodels/time_entry.dart';
import 'clock_store.dart';
import 'data_revision.dart';
import 'undo_store.dart';

/// 一次时间条目恢复的复合操作（3a 契约：一条 undo 记录一个 change，恢复
/// 目标在 change 内自包含——[UndoStore] 不感知领域结构）。
class TimerEntryChange {
  const TimerEntryChange(this.ops);

  /// 恢复操作：每项 entry 为**恢复目标状态**；softDelete=false 写该状态
  ///（推进 updatedAt），true 软删该行（deletedAt = 推进后的 updatedAt）。
  final List<({TimeEntry entry, bool softDelete})> ops;
}

/// 时间条目恢复写库契约（3a [UndoApplier] 实现）：单事务恢复，updatedAt
/// 推进到 now（恢复作为新修改参与 LWW 传播）。
class TimerChangeApplier implements UndoApplier {
  TimerChangeApplier(this._entries);

  final TimeEntryRepository _entries;

  /// 恢复写库成功后的回调：供 store 递增 dataRevision 并刷新缓存
  ///（恢复也是数据变更来源，UI 派生缓存须失效——3b 要点）。store 构造后
  /// 注入（构造器初始化列表无法引用实例方法）。
  void Function()? onApplied;

  /// 写互斥透传（store 注入）：undo/redo 的恢复写库必须与业务写路径
  /// （switch/add/split/...）共用同一把锁。
  ///
  /// 根因（审查 high）：恢复路径直接调 `restoreEntriesForUndo`，绕过了
  /// `TimerStore._tryBeginWrite/_writing`。并发场景（用户点撤销同时触发手动
  /// 切换/后台 tracking 自动 switch）会出现恢复写库与业务写交错、
  /// `_runningEntry` 缓存与库不一致、单运行不变式被破坏。
  bool Function()? tryBeginWrite;
  void Function()? endWrite;

  /// 冲突预检（不写库）：按 [expected]（恢复前预期状态）校验当前库状态——
  /// undo 时 expected=after、redo 时 expected=before：
  /// - op.softDelete=false（预期当前为未删态）：行必须存在且未软删；
  /// - op.softDelete=true（预期当前为软删态）：行必须存在且已软删。
  /// 任一不符 = 恢复前状态已被并发操作改动（他人删除/恢复），拒绝恢复
  ///（防撤销掉别人的修改）；行已物理删除 = 恢复目标已不存在，拒绝。
  @override
  Future<AppResult<void>> validate(Object? expected) async {
    // 未知类型（含 null）：拒绝而非放行——与 apply 的未知类型失败一致，
    // 防后续扩展/调用方缺陷时绕过冲突预检。
    if (expected case TimerEntryChange change) {
      for (final op in change.ops) {
        final current = await _entries.entryByIdIncludingDeleted(op.entry.id);
        if (op.softDelete) {
          if (current == null || !current.isDeleted) {
            return const AppFailure('条目当前未处于软删态，无法撤销删除');
          }
        } else {
          if (current == null) {
            return const AppFailure('条目已被删除，无法恢复');
          }
          if (current.isDeleted) {
            return const AppFailure('条目当前已软删，无法恢复');
          }
        }
      }
      return const AppSuccess(null);
    }
    return const AppFailure('未知恢复目标类型');
  }

  @override
  Future<AppResult<void>> apply(Object? target) async {
    if (target case TimerEntryChange change) {
      // 与业务写路径共用写锁：恢复期间拒绝并发的 switch/add/split（返回
      // "操作进行中"而非交错写入），恢复本身也不与在途业务写并行。
      final begin = tryBeginWrite;
      if (begin != null && !begin()) {
        return const AppFailure('操作进行中，请稍后再试（恢复与计时写入冲突）');
      }
      try {
        final result = await _entries.restoreEntriesForUndo(change.ops);
        if (result.isSuccess) {
          onApplied?.call(); // 恢复写库成功：bump dataRevision + 刷新缓存
        }
        return result;
      } finally {
        endWrite?.call();
      }
    }
    return const AppFailure('未知恢复目标类型');
  }
}

/// 计时 store。
class TimerStore {
  TimerStore({
    required this.entries,
    required this.undo,
    required this.clock,
    required this.dataRevision,
  }) : _applier = TimerChangeApplier(entries) {
    // 恢复写库成功 → bump + 刷新运行条目缓存（恢复也是数据变更来源，
    // 且可能改变运行条目——如 switch undo 恢复旧运行）。refresh 为 async，
    // 可能在 dispose 后恢复执行，须防护。
    _applier.onApplied = () {
      if (_disposed) {
        // 恢复写库已成功（DB 实际变更）——dispose 后仍须递增 revision
        //（派生缓存/同步逻辑依赖），仅跳过 notify/refresh。
        dataRevision.bump();
        return;
      }
      _afterWrite();
      refresh();
    };
    // 恢复写库与业务写路径共用同一把写锁（防 undo 期间并发 switch/add/split
    // 交错写入、破坏单运行不变式）。
    //
    // **只用 `_writing` 做互斥，不检查 `_disposed`**：undo 可能在 dispose 前
    // 已发起（恢复链随后完成是合法语义——onApplied 的 _disposed 分支专门
    // 支持"仅 bump、不 notify"），若复用 `_tryBeginWrite` 会把这种恢复
    // 误判为"操作进行中"而拒绝。
    _applier.tryBeginWrite = _tryBeginRestoreWrite;
    _applier.endWrite = _endWrite;
    // 时钟 tick：仅运行中才需刷新时长展示（无运行条目时每怠秒通知会让
    // 壳层计时条/计时页空转重建——B3 性能收敛）。
    clock.addChangeListener(_onClockTick);
  }

  final TimeEntryRepository entries;
  final UndoStore undo;
  final ClockStore clock;
  final DataRevision dataRevision;

  final TimerChangeApplier _applier;

  final List<void Function()> _changeListeners = [];

  /// 变更监听（最小观察者表）。
  /// 计时快照与 timerChangeProvider 各自挂一条，生命周期由 provider 管；
  /// 同引用重复挂载幂等（单槽天然幂等，观察者表须显式去重）。
  void addChangeListener(void Function() listener) {
    if (_changeListeners.contains(listener)) return;
    _changeListeners.add(listener);
  }

  void removeChangeListener(void Function() listener) {
    _changeListeners.remove(listener);
  }

  void _notifyChanged() {
    for (final listener in List<void Function()>.of(_changeListeners)) {
      listener();
    }
  }

  /// 时钟 tick：仅运行中通知——空闲时无需秒级重建计时条（B3 性能收敛）。
  void _onClockTick() {
    if (_disposed || _runningEntry == null) return;
    _notifyChanged();
  }

  /// 已 dispose：恢复写库回调（async refresh）可能在 dispose 后才恢复执行，
  /// 需防护"used after disposed"（回调由 undo 异步链驱动，时序不受控）。
  bool _disposed = false;

  /// 写路径互斥（模块门禁 high）：全部写方法为多次 await 的异步流程，并发
  /// 触发（后台 tracking 命中 switch 与用户手动切换同时、指令连发）会读到
  /// 同一 beforeRunning、各自构造 undo 快照——undo 一次恢复旧运行未结束态
  /// 而新切换仍存在，破坏"单运行条目"不变式。进行中拒绝后续写（与
  /// SyncStore 同步互斥一致）。
  bool _writing = false;

  TimeEntry? _runningEntry;
  TimeEntry? _lastAction;

  /// 当前运行条目（缓存；写路径与 tick 后刷新）。
  TimeEntry? get runningEntry => _runningEntry;

  /// 最近一次操作产物（切换/停止/补记/切割/合并的条目；删除为 null）。
  TimeEntry? get lastAction => _lastAction;

  /// 手动会话保持（批次 5c 切换防冲突）：用户**手动**切换/停止后置真，
  /// 自动记录（TrackingStore）在此标志为真时不得抢占——auto 不覆盖手动
  /// 选择。手动停止同样保护（"未在记录"也是用户的主动选择）。自动切换
  /// 不触碰本标志（它只在标志为假时才被允许发生）；内存态，重启即复位。
  bool _manualHold = false;

  /// 是否处于手动会话保持（供 TrackingStore 前置闸门读取）。
  bool get manualSessionHold => _manualHold;

  /// 解除手动会话保持（批次 6b：后台分区提供可见的恢复入口——否则用户
  /// 手动点过一次活动后自动切换永久失效且无感知，误判功能损坏）。
  void clearManualSessionHold() {
    if (!_manualHold) return;
    _manualHold = false;
    _notifyChanged();
  }

  // ---------------------------------------------------------------------------
  // 查询
  // ---------------------------------------------------------------------------

  /// 刷新运行条目缓存（时钟 tick 或外部数据变更后调用）。
  Future<void> refresh() async {
    if (_disposed) return; // dispose 后静默跳过（防 async 恢复执行崩溃）
    // **代际校验（r 修复）**：原实现 await 之后直接覆盖 `_runningEntry`。
    // 慢查询与写路径（switch/stop 中同步设置 `_runningEntry = after`）或另一路
    // refresh 并发时，旧值可能在写路径之后落地，把缓存覆盖回切换前状态。
    // 而 `_onClockTick` 只在 `_runningEntry != null` 时通知且不重查库——一旦被
    // 覆盖成 null，计时 tick 永久静默、UI 计时冻结。
    // 本路刷新占据最新代际：之后发起的 refresh / 写路径会再次递增，
    // 使本路的过期结果被丢弃。
    final generation = ++_refreshGeneration;
    final running = await entries.runningEntry();
    if (_disposed) return; // await 期间可能已 dispose
    if (generation != _refreshGeneration) return; // 期间有更新的刷新/写路径：丢弃本结果
    _runningEntry = running;
    _notifyChanged();
  }

  /// 刷新代际：写路径与每次 refresh 发起时递增，用于丢弃过期的异步结果。
  int _refreshGeneration = 0;

  /// 让在途 refresh 的结果失效（写路径已同步设好缓存后调用）。
  void _invalidateInflightRefresh() => _refreshGeneration++;

  // ---------------------------------------------------------------------------
  // 写路径（全部经 undo + dataRevision + ActionLog）
  // ---------------------------------------------------------------------------

  /// 切换到 [activityId]（可带 --at= 时刻；[isAuto] 透传自动记录）。
  Future<AppResult<TimeEntry>> switchToActivity(
    String activityId, {
    DateTime? at,
    bool isAuto = false,
  }) async {
    if (!_tryBeginWrite()) return const AppFailure('操作进行中，请稍后再试');
    try {
      final beforeRunning = await entries.runningEntry();
      final result = await entries.switchToActivity(
        activityId,
        at: at,
        isAuto: isAuto,
      );
      if (result case AppFailure<TimeEntry> failure) {
        return failure;
      }
      final after = result.requireValue();
      // 采集操作后旧运行实际状态（已结束 endAt）——undo after 快照需可校验。
      TimeEntry? oldRunningAfter;
      if (beforeRunning != null) {
        oldRunningAfter =
            await entries.entryByIdIncludingDeleted(beforeRunning.id);
      }
      _lastAction = after;
      _runningEntry = after; // 写路径同步刷新运行条目缓存（时钟 tick 不触发 refresh）
      _invalidateInflightRefresh(); // 让在途 refresh 的旧结果失效
      if (!isAuto) {
        _manualHold = true; // 手动选择：自动记录让位（切换防冲突，批次 5c）
      }
      _recordSwitchOrStop('切换', beforeRunning, after, oldRunningAfter);
      _afterWrite();
      return result;
    } finally {
      _endWrite();
    }
  }

  /// 停止当前活动（切到未分配）。
  Future<AppResult<TimeEntry>> stopRunning({DateTime? at}) async {
    if (!_tryBeginWrite()) return const AppFailure('操作进行中，请稍后再试');
    final previousHold = _manualHold;
    // 写库是否已确认成功：仅在此前回滚保持态。写成功后的快照读取若抛错，
    // 保持态必须保留（用户已明确停止，自动记录不得立刻重新拉起）。
    var writeCommitted = false;
    try {
      // 手动/自动停止都进入保持态：停止是显式意图（"未在记录"同样受保护，
      // 防自动记录在用户刚停止后立即重新拉起——批次 5c 切换防冲突）。
      _manualHold = true;
      final beforeRunning = await entries.runningEntry();
      final result = await entries.stopRunning(at: at);
      if (result case AppFailure<TimeEntry> failure) {
        // **失败回滚保持态（r 修复）**：原实现无条件置位且不回滚——停止失败
        // 后 `manualSessionHold` 恒真，自动记录被永久阻断且用户毫无感知
        //（正是批次 6b 要解决的"误判功能损坏"）。
        _manualHold = previousHold;
        return failure;
      }
      writeCommitted = true;
      // 采集操作后旧运行实际状态（已结束 endAt）——undo after 快照需可校验。
      TimeEntry? oldRunningAfter;
      if (beforeRunning != null) {
        oldRunningAfter =
            await entries.entryByIdIncludingDeleted(beforeRunning.id);
      }
      _lastAction = result.requireValue();
      _runningEntry = result.requireValue(); // stop 后新运行（未分配）条目
      _invalidateInflightRefresh(); // 让在途 refresh 的旧结果失效
      _recordSwitchOrStop('停止', beforeRunning, result.requireValue(), oldRunningAfter);
      _afterWrite();
      return result;
    } on Object {
      // **异常路径回滚，但仅在写库未确认成功时（r 修复）**：
      // - 写库前抛错（runningEntry/stopRunning 失败）→ 保持态须回滚，否则
      //   自动记录被永久阻断；
      // - 写库已成功、仅后续快照读取抛错 → **不得回滚**（用户已明确停止，
      //   回滚会让自动记录立刻重新拉起，正是 5c 保持态要防的冲突）。
      if (!writeCommitted) _manualHold = previousHold;
      rethrow;
    } finally {
      _endWrite();
    }
  }

  /// 补记时间段。
  Future<AppResult<TimeEntry>> addEntry({
    required String activityId,
    required DateTime startAt,
    required DateTime endAt,
    required String note,
    bool isAuto = false,
  }) async {
    if (!_tryBeginWrite()) return const AppFailure('操作进行中，请稍后再试');
    try {
      final result = await entries.createManualEntry(
        activityId: activityId,
        startAt: startAt,
        endAt: endAt,
        note: note,
        isAuto: isAuto,
      );
      if (result case AppFailure<TimeEntry> failure) {
        return failure;
      }
      final after = result.requireValue();
      _lastAction = after;
      undo.record(
        label: '补记',
        changes: [
          UndoChange(
            // before 自包含"软删该行"指令（非字面 null）：undo 软删新条目、
            // redo 恢复——change 的恢复目标完整承载在 change 内（3a 契约）。
            before: TimerEntryChange([(entry: after, softDelete: true)]),
            after: TimerEntryChange([(entry: after, softDelete: false)]),
            applier: _applier,
          ),
        ],
      );
      _afterWrite();
      return result;
    } finally {
      _endWrite();
    }
  }

  /// 切割时间段。
  Future<AppResult<List<TimeEntry>>> splitEntry({
    required String entryId,
    required DateTime splitAt,
  }) async {
    if (!_tryBeginWrite()) return const AppFailure('操作进行中，请稍后再试');
    try {
      final before = await entries.entryByIdIncludingDeleted(entryId);
      final result = await entries.splitEntry(entryId: entryId, splitAt: splitAt);
      if (result case AppFailure<List<TimeEntry>> failure) {
        return failure;
      }
      _lastAction = result.requireValue().first;
      final parts = result.requireValue();
      if (before != null) {
        undo.record(
          label: '切割',
          changes: [
            UndoChange(
              // before=原条目完整时段（undo 恢复覆盖首段）+ 切分第二段软删
              //（新 id 段残留会与恢复的完整条目重叠，须一并清除）；
              // after=操作后状态（原条目切分态 + 第二段）——redo 恢复切分后
              // 状态，且 validate 可校验（非空 after 防冲突预检绕过）。
              before: TimerEntryChange([
                (entry: before, softDelete: false),
                for (final part in parts)
                  if (part.id != before.id) (entry: part, softDelete: true),
              ]),
              after: TimerEntryChange([
                for (final part in parts) (entry: part, softDelete: false),
              ]),
              applier: _applier,
            ),
          ],
        );
      }
      _afterWrite();
      return result;
    } finally {
      _endWrite();
    }
  }

  /// 与相邻条目合并（[mergePrevious] = true 向左、false 向右合并）。
  Future<AppResult<TimeEntry?>> mergeWithNeighbor({
    required String entryId,
    required bool mergePrevious,
  }) async {
    if (!_tryBeginWrite()) return const AppFailure('操作进行中，请稍后再试');
    try {
      final before = await entries.entryByIdIncludingDeleted(entryId);
      final neighbor = await entries.neighborForMerge(
        entryId: entryId,
        mergePrevious: mergePrevious,
      );
      if (neighbor case AppFailure<TimeEntry?> failure) {
        return failure;
      }
      final result = await entries.mergeEntryWithNeighbor(
        entryId: entryId,
        mergePrevious: mergePrevious,
      );
      if (result case AppFailure failure) {
        return AppFailure<TimeEntry?>(failure.message);
      }
      final merged = result.requireValue();
      if (merged == null || before == null) {
        _afterWrite();
        return const AppSuccess(null); // 无合并对象/原条目缺失：无 undo 记录
      }
      _lastAction = merged.entry;
      // 合并不涉及运行条目（merge 仅已结束条目，仓储已拒绝运行中）——
      // 运行态缓存保持不变（若有运行计时，不得因合并其他条目被清空）。
      final neighborValue = neighbor.requireValue();
      undo.record(
        label: '合并',
        changes: [
          UndoChange(
            // before=原条目+邻居（undo 恢复二者，覆盖 merged）+ 合并产物
            // 跨日派生段软删（新 id 段残留会与恢复条目重叠，须一并清除）；
            // after=操作后状态（**合并产物全部入库行**——首段+跨日派生段，
            // 与 before 清理逻辑对称；只含首段会致 redo 恢复截断/数据丢失）
            // + 邻居软删。
            before: TimerEntryChange([
              (entry: before, softDelete: false),
              if (neighborValue != null) (entry: neighborValue, softDelete: false),
              for (final row in merged.savedRows)
                if (row.id != before.id && row.id != neighborValue?.id)
                  (entry: row, softDelete: true),
            ]),
            after: TimerEntryChange([
              for (final row in merged.savedRows) (entry: row, softDelete: false),
              if (neighborValue != null) (entry: neighborValue, softDelete: true),
            ]),
            applier: _applier,
          ),
        ],
      );
      _afterWrite();
      return AppSuccess(merged.entry);
    } finally {
      _endWrite();
    }
  }

  /// 编辑时间条目字段（批次 5a entry_update 指令落点）：活动/起止/备注
  /// 部分更新。一条撤销记录（替代旧"delete + add 两条指令两条撤销"）。
  ///
  /// undo 语义 = **对称换血**（仓储按段模型返回新旧两套行，见
  /// [TimeEntryRepository.updateEntryFields]）：停用集 = 被编辑行自身；
  /// undo 复活它 + 软删全部新段；redo 反向。首段命中原 id 时新旧共享
  /// 同一 id——以目标态一侧为准去重（同一 id 双 op 会按应用序互相覆盖）。
  ///
  /// 返回值取新段首行（id 与被编辑行一致），保持单实体调用契约。
  ///
  /// 注：清 end 复活运行态（clearEnd）不在此暴露——多运行不变式风险，
  /// 仓储能力保留给未来显式场景。
  Future<AppResult<TimeEntry>> updateEntry({
    required String entryId,
    String? activityId,
    DateTime? startAt,
    DateTime? endAt,
    String? note,
  }) async {
    if (!_tryBeginWrite()) return const AppFailure('操作进行中，请稍后再试');
    try {
      final before = await entries.entryByIdIncludingDeleted(entryId);
      if (before == null || before.isDeleted) {
        return const AppFailure('条目不存在或已删除，无法编辑');
      }
      final result = await entries.updateEntryFields(
        entry: before,
        activityId: activityId,
        startAt: startAt,
        endAt: endAt,
        note: note,
      );
      if (result
          case AppFailure<({List<TimeEntry> saved, List<TimeEntry> deactivated})>
              failure) {
        // 失败原因透传（记录类型 ≠ 返回类型，重新包一层 TimeEntry 结果）。
        return AppFailure<TimeEntry>(failure.message);
      }
      final outcome = result.requireValue();
      final savedRows = outcome.saved;
      _lastAction = savedRows.first;
      undo.record(
        label: '编辑',
        changes: [
          UndoChange(
            // undo 目标态 = 旧行全集复活（主侧胜出共享 id）；redo 反向。
            before: TimerEntryChange(_mergeUpdateOps(
              outcome.deactivated,
              softDelete: false,
              secondary: savedRows,
              secondarySoftDelete: true,
            )),
            after: TimerEntryChange(_mergeUpdateOps(
              savedRows,
              softDelete: false,
              secondary: outcome.deactivated,
              secondarySoftDelete: true,
            )),
            applier: _applier,
          ),
        ],
      );
      // 运行条目被补 end 后不再是运行态——时钟 tick 只 notify 不重查，
      // 缓存须主动刷新防"已结束仍显示计时"。refresh 内部含 notify。
      await refresh();
      _afterWrite();
      return AppSuccess(savedRows.first);
    } finally {
      _endWrite();
    }
  }

  /// 按条目 id 去重合并两组恢复 op：[primary] 的目标态覆盖 [secondary]
  /// （编辑换血中同 id 只能有一个终态——防同 id 双 op 按应用序互相覆盖）。
  static List<({TimeEntry entry, bool softDelete})> _mergeUpdateOps(
    Iterable<TimeEntry> primary, {
    required bool softDelete,
    required Iterable<TimeEntry> secondary,
    required bool secondarySoftDelete,
  }) {
    final byId = <String, ({TimeEntry entry, bool softDelete})>{
      for (final e in secondary) e.id: (entry: e, softDelete: secondarySoftDelete),
      for (final e in primary) e.id: (entry: e, softDelete: softDelete),
    };
    return byId.values.toList();
  }

  /// 删除时间段。
  Future<AppResult<void>> deleteEntry(String entryId) async {
    if (!_tryBeginWrite()) return const AppFailure('操作进行中，请稍后再试');
    try {
      final before = await entries.entryByIdIncludingDeleted(entryId);
      if (before == null) {
        return const AppFailure('条目不存在，无法删除');
      }
      // 已软删条目再次删除：与 split/merge 校验语义一致拒绝（防误删后撤销
      // 复活早已删除条目——模块门禁 medium）。
      if (before.isDeleted) {
        return const AppFailure('条目已删除，无法重复删除');
      }
      final result = await entries.deleteEntry(before);
      if (result case AppFailure<void> failure) {
        return failure;
      }
      _lastAction = null; // 删除：lastAction 置空（契约：删除为 null）
      undo.record(
        label: '删除',
        changes: [
          UndoChange(
            before: TimerEntryChange([(entry: before, softDelete: false)]),
            after: TimerEntryChange([(entry: before, softDelete: true)]),
            applier: _applier,
          ),
        ],
      );
      // **删除运行中条目：同步纠正缓存 + 等刷新确认（r 修复）**。原实现只
      // 做 fire-and-forget refresh：`_afterWrite()` 的 notify 先于查询落地，
      // 监听方此刻读 `runningEntry` 仍拿到已软删的旧行，`_onClockTick` 也继续
      // 按旧缓存通知（正是要消除的"UI 显示正在记录已删除条目"）。
      // 与 `updateEntry` 的 `await refresh()` 风格一致。
      if (_runningEntry?.id == entryId) _runningEntry = null;
      _invalidateInflightRefresh();
      await refresh();
      _afterWrite();
      return result;
    } finally {
      _endWrite();
    }
  }

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  /// switch/stop 共用 undo 记录：
  /// - before（undo 恢复）：旧运行条目恢复未结束态 + **新运行条目软删**
  ///   （回到切换前状态——只有旧运行在运行，不残留新条目双运行）；
  /// - after（redo 恢复操作后状态）：旧运行已结束态 + 新运行恢复运行——
  ///   非空 after 让 validate 可校验（防冲突预检绕过）。
  /// 旧运行条目为 null（无切换前运行）时无撤销意义（无操作）。
  void _recordSwitchOrStop(
    String label,
    TimeEntry? beforeRunning,
    TimeEntry? after,
    TimeEntry? oldRunningAfter,
  ) {
    if (beforeRunning == null) {
      return;
    }
    undo.record(
      label: label,
      changes: [
        UndoChange(
          before: TimerEntryChange([
            (entry: beforeRunning, softDelete: false),
            // after 与 before 同条目（stop 已停在未分配上触发合并）时不软删。
            if (after != null && after.id != beforeRunning.id)
              (entry: after, softDelete: true),
          ]),
          after: TimerEntryChange([
            // 旧运行操作后已结束态（redo 写回结束）。
            if (oldRunningAfter != null)
              (entry: oldRunningAfter, softDelete: false),
            // 新运行条目（redo 恢复运行态）。
            if (after != null && after.id != beforeRunning.id)
              (entry: after, softDelete: false),
          ]),
          applier: _applier,
        ),
      ],
    );
  }

  /// 写互斥抢占（await 前同步置位——防并发写读同一 beforeRunning 构造
  /// 冲突 undo 快照、破坏单运行不变式）。失败 = 已有写在进行中。
  bool _tryBeginWrite() {
    if (_writing || _disposed) return false;
    _writing = true;
    return true;
  }

  /// 恢复路径的写锁：只判互斥，不判 disposed（见构造中的说明）。
  bool _tryBeginRestoreWrite() {
    if (_writing) return false;
    _writing = true;
    return true;
  }

  void _endWrite() {
    _writing = false;
  }

  void _afterWrite() {
    dataRevision.bump();
    if (_disposed) return; // await 写路径后可能已 dispose：跳过通知
    _notifyChanged();
  }

  /// 容器释放时标记（dispose 只置位，无 ChangeNotifier 生命周期）。
  void dispose() {
    _disposed = true;
    clock.removeChangeListener(_onClockTick);
    _changeListeners.clear();
  }
}

