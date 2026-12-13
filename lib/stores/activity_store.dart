/// 活动 store（批次 5a）：活动写路径的 undo 收口。
///
/// 背景：活动此前由页面直连 [ActivityRepository]（无撤销记录、不递增
/// dataRevision）；批次 5a 以 `activity_create` 指令收口**新建**路径——
/// 一条指令 = 一条撤销记录（§5.3），undo=软删新活动 / redo=复活
///（原挂账名"ActivityCreateApplier"职责落位于 [ActivityChangeApplier]）。
///
/// undo 语义与 TimerStore/CategoryStore 一致：快照权威、恢复推进
/// updatedAt 参与同步传播、冲突预检（[ActivityChangeApplier.validate]）
/// 拒绝恢复已被并发改动的状态。
library;

import '../data/repositories/activity_repository.dart';
import '../utils/result.dart';
import '../viewmodels/activity.dart';
import 'data_revision.dart';
import 'undo_store.dart';

/// 一次活动状态恢复的复合操作（3a 契约：一条 undo 记录一个 change）。
class ActivityStateChange {
  ActivityStateChange(List<({Activity entry, bool softDelete})> ops)
      // **不可变（r 修复）**：同一实例被 before/after 共享（见 createActivity），
      // 原先直接暴露可变 List，外部持有并修改会静默改变写库目标。
      : ops = List.unmodifiable(ops);

  /// 每项 entry 为**恢复目标状态**；softDelete=false 写该状态（推进
  /// updatedAt），true 软删该行。
  final List<({Activity entry, bool softDelete})> ops;
}

/// 活动恢复写库契约（3a [UndoApplier] 实现）：单事务恢复，updatedAt 推进
/// 到 now（恢复作为新修改参与 LWW 传播）。
class ActivityChangeApplier implements UndoApplier {
  ActivityChangeApplier(this._activities);

  final ActivityRepository _activities;

  /// 冲突预检（不写库）：按 [expected] 校验当前库状态——softDelete=false
  /// （预期当前未删）行必须存在且未删；softDelete=true（预期当前软删）行
  /// 必须存在且已删。任一不符 = 恢复前状态被并发改动，拒绝恢复。
  @override
  Future<AppResult<void>> validate(Object? expected) async {
    if (expected case ActivityStateChange change) {
      for (final op in change.ops) {
        // activityById 不滤软删行（含墓碑返回），可区分两种失败态。
        final current = await _activities.activityById(op.entry.id);
        if (op.softDelete) {
          // **文案中性化 + 区分行不存在（r 修复）**：同一 applier 在 redo 时
          // 复用（UndoStore 会拼成"重做被拒绝：…"）；且 current == null
          // （行已被物理删除）与"未软删"是不同原因，混为一谈会误导排障。
          if (current == null) {
            return const AppFailure('活动已被物理删除，无法恢复删除态');
          }
          if (!current.isDeleted) {
            return const AppFailure('活动当前未处于软删态，无法恢复');
          }
        } else {
          if (current == null) {
            return const AppFailure('活动已被删除，无法恢复');
          }
          if (current.isDeleted) {
            return const AppFailure('活动当前已软删，无法恢复');
          }
        }
      }
      return const AppSuccess(null);
    }
    return const AppFailure('未知恢复目标类型');
  }

  @override
  Future<AppResult<void>> apply(Object? target) async {
    if (target case ActivityStateChange change) {
      final result =
          await _activities.restoreActivityStatesForUndo(change.ops);
      if (result.isSuccess) {
        onApplied?.call();
      }
      return result;
    }
    return const AppFailure('未知恢复目标类型');
  }

  /// 恢复写库成功后的回调（store 注入：bump dataRevision + notify）。
  void Function()? onApplied;
}

/// 活动写路径（`activity_create` 指令落点）。
///
/// 说明：本类不继承 `ChangeNotifier`——它只有在新建/恢复
/// 成功后发通知这一种用途，而所有派生数据靠 `DataRevision.bump()` 失效；
/// 通知改由 `providers/stores.dart` 的 `activityProvider`（`Notifier<int>`）
/// 承接：构造时注入 [onChanged]，状态变化走 provider 的 `state++`。
class ActivityStore {
  ActivityStore({
    required this.activities,
    required this.undo,
    required this.dataRevision,
  }) : _applier = ActivityChangeApplier(activities) {
    _applier.onApplied = () {
      // 恢复也是数据变更来源：bump 使 picker/统计等派生缓存失效
      //（不变式 9）。
      dataRevision.bump();
      onChanged?.call();
    };
  }

  final ActivityRepository activities;
  final UndoStore undo;
  final DataRevision dataRevision;

  final ActivityChangeApplier _applier;

  /// 写成功后的通知钩子（provider 装配时注入；未接入时仅 bump 修订号）。
  void Function()? onChanged;

  /// 新建活动（`activity_create` 指令落点）：undo=软删 / redo=复活。
  ///
  /// 分类关联不在此收口（picker 提交后仍经 CategoryStore.setActivityCategories，
  /// 挂账不变——关联的指令通道化随批次后续评估）。
  Future<AppResult<Activity>> createActivity({
    required String name,
    required int color,
    bool isOneOff = false,
  }) async {
    final result = await activities.createActivity(
      name: name,
      color: color,
      isOneOff: isOneOff,
    );
    if (result case AppFailure<Activity> failure) {
      return failure;
    }
    final created = result.requireValue();
    undo.record(
      label: '新建活动',
      changes: [
        UndoChange(
          // before 自包含"软删该行"指令：undo 删除新建活动、redo 复活
          // ——恢复目标完整承载在 change 内（3a 契约）。
          before: ActivityStateChange([(entry: created, softDelete: true)]),
          after: ActivityStateChange([(entry: created, softDelete: false)]),
          applier: _applier,
        ),
      ],
    );
    _afterWrite();
    return result;
  }

  void _afterWrite() {
    dataRevision.bump();
    onChanged?.call();
  }
}
