/// 提醒 store（批次 5c，弹窗体系 §5.2）：ClockStore tick 驱动的两类提醒。
///
/// 触发规则（设置项见 ProfileSettings）：
/// - **运行阈值提醒**「仍在进行？」：非未分配的运行条目连续记录达到
///   `reminderMinutes` 阈值后触发，按 `reminderIntervalMinutes` 间隔重复，
///   直至用户「停止」（经指令通道 stop，与计时条同一写路径，计入手动
///   会话保持）或确认/稍后（顺延一个间隔）。切换条目后按新条目起点重新
///   计阈值；
/// - **触发时刻提醒**（快速提醒）：`quickReminderEnabled` 开启时，每日
///   `reminderTimeOfDayMinutes` 起当日**首个「未在记录」的 tick** 提醒
///   开始记录——到点时正在记录则顺延到停止后（当日仍至多一次；静音
///   方式同样消耗当日标记，视为已提醒）。
///
/// 载体由 `reminderMethod` 决定：dialog（对话框，模态）/ banner（常驻
/// 横幅，由壳层渲染）/ silent（不产生任何 UI）。同一时刻至多一条待处置
/// 提醒（运行阈值优先于快速提醒）；待处置期间不再叠加触发。
///
/// 本 store 不持有 BuildContext、不直接弹 UI：壳层监听 [active] 渲染
/// （对话框按请求 id 去重，横幅随 active 增删）。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import '../utils/date_time_ext.dart';
import '../viewmodels/commands/command_invocation.dart';
import '../viewmodels/profile_settings.dart' show ReminderMethod;
import '../viewmodels/time_entry.dart';
import 'clock_store.dart';
import 'settings_store.dart';
import 'timer_store.dart';

/// 一条待处置提醒（壳层渲染依据；[id] 为展示去重键）。
sealed class ReminderRequest {
  const ReminderRequest({required this.id});

  /// 展示去重键（同 id 不重复弹对话框）。
  final String id;

  /// 提醒载体（来自 ProfileSettings.reminderMethod 触发时刻快照）。
  ReminderMethod get method;
}

/// 运行阈值提醒「仍在进行？」。
class OngoingReminder extends ReminderRequest {
  const OngoingReminder({
    required this.entryId,
    required this.activityName,
    required this.activityColor,
    required this.elapsed,
    required this.method,
    required super.id,
  });

  final String entryId;
  final String activityName;
  final int? activityColor;
  final Duration elapsed;

  @override
  final ReminderMethod method;
}

/// 触发时刻提醒（到点提醒开始记录）。
class QuickStartReminder extends ReminderRequest {
  const QuickStartReminder({required this.method, required super.id});

  @override
  final ReminderMethod method;
}

/// 提醒 store。
class ReminderStore {
  ReminderStore({
    required this.clock,
    required this.settings,
    required this.timer,
    required this.isUnassignedActivity,
    required this.dispatch,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    clock.addChangeListener(_onClockTick);
  }

  final ClockStore clock;
  final SettingsStore settings;
  final TimerStore timer;

  /// 指令通道入口（铁律 7）：「停止」等数据写操作经 CommandDispatcher
  /// 分发（与计时条同一入口/反馈语义）。容器注入 `dispatcher.dispatch`，
  /// 测试注入记录型闭包。
  final Future<CommandResult> Function(CommandInvocation invocation) dispatch;

  /// 运行条目"未分配活动"判定（ActivityRepository.activityIdIsUnassigned，
  /// 容器装配注入——本 store 不直接依赖活动仓储）。
  final Future<bool> Function(String activityId) isUnassignedActivity;

  final DateTime Function() _now;

  /// 提醒状态变更通知（由 `reminderSnapshotProvider` 挂载，PR4-b）。
  void Function()? onChanged;

  bool _disposed = false;

  /// 当前待处置提醒；null = 无。
  ReminderRequest? _active;
  ReminderRequest? get active => _active;

  /// 停止写路径进行中的条目 id：stopOngoing 清状态与落库之间存在多次
  /// await，期间的 tick 不得对该条目重算阈值/重弹提醒（否则刚停止的
  /// 条目会立即再弹「仍在进行？」）。
  String? _stoppingEntryId;

  /// handleTick 重入防护（tick 每秒触发，判定含 await——重叠执行可能
  /// 各自置 _active 叠弹；与 TrackingStore._polling 同款闸门）。
  bool _ticking = false;

  /// 运行条目是否"未分配"判定缓存（activityId → 判定结果；防每 tick 查库，
  /// 与 app_shell 同款模式）。
  final Map<String, bool> _unassignedCache = {};

  // 运行阈值提醒状态（按运行条目 id 绑定）。
  String? _thresholdEntryId;
  DateTime? _thresholdNextAt;

  /// 快速提醒已触发的当日（dayStart 粒度；null = 今日未触发）。
  DateTime? _quickFiredDay;

  /// 容器释放时标记（dispose 只置位，无 ChangeNotifier 生命周期）。
  void dispose() {
    _disposed = true;
    clock.removeChangeListener(_onClockTick);
  }

  /// 时钟 tick 入口（异步判定收敛为 fire-and-forget，异常不逃逸出
  /// ClockStore 的监听器链——与 TrackingStore._onTick 同款防护）。
  void _onClockTick() {
    if (_disposed) return;
    unawaited(
      handleTick().catchError((Object e) {
        debugPrint('ReminderStore: tick 异常 ${e.runtimeType}: $e');
      }),
    );
  }

  /// 单次提醒检查（tick 驱动；测试可注入固定时刻后直调）。
  @visibleForTesting
  Future<void> handleTick() async {
    if (_disposed || _ticking) return;
    _ticking = true;
    try {
      // **失效校验（r 修复）**：`_active` 非空即 return 会让提醒残留——用户在
      // 计时条/指令通道停止或切到另一活动后，OngoingReminder 仍会继续渲染，
      // 且此后每次 tick 都在此提前返回、阈值状态不再推进。用户手动开始记录后
      // QuickStartReminder 同理残留。因此进入前先核对提醒是否仍与当前状态一致。
      final active = _active;
      if (active != null) {
        final runningId = timer.runningEntry?.id;
        final stale = switch (active) {
          OngoingReminder(:final entryId) => runningId != entryId,
          QuickStartReminder() => runningId != null,
        };
        if (stale) {
          _active = null; // 运行条目已停止/切换/已开始记录：提醒失效
          onChanged?.call();
        }
      }
      if (_active != null) return; // 待处置中：不叠加触发
      if (_stoppingEntryId != null) return; // 停止写路径进行中：不触发任何提醒
      final s = settings.current;
      if (s == null) return; // 设置未加载
      final now = _now();
      final recording = await _resolveRecording();
      if (_disposed) return;
      final method = s.reminderMethod;

      // ---- 1) 运行阈值提醒「仍在进行？」----
      if (recording) {
        // `_resolveRecording()` 内部有 await（缓存未命中时查库），返回后
        // runningEntry 可能已被写路径清空/替换——不能 `!` 解引用（会抛
        // Null check 被 tick 的 catchError 静默吞掉，提醒逻辑失效）。
        final running = timer.runningEntry;
        if (running == null) return;
        // await 期间时间推进：重新取时（否则 elapsed 与阈值判断用过期时间）。
        final nowAfter = _now();
        if (_thresholdEntryId != running.id || _thresholdNextAt == null) {
          // 新会话（切换/刚启动）：按该条目起点重计阈值。
          _thresholdEntryId = running.id;
          _thresholdNextAt =
              running.startAt.add(Duration(minutes: s.reminderMinutes));
        }
        if (!nowAfter.isBefore(_thresholdNextAt!)) {
          // 触发即顺延一个重复间隔（继续/稍后/关闭共用该节奏）。
          _thresholdNextAt =
              nowAfter.add(Duration(minutes: s.reminderIntervalMinutes));
          if (method != ReminderMethod.silent) {
            _active = OngoingReminder(
              entryId: running.id,
              activityName: running.activityNameSnapshot,
              activityColor: running.activityColorSnapshot,
              elapsed: nowAfter.difference(running.startAt),
              method: method,
              id: 'ongoing:${running.id}:${nowAfter.millisecondsSinceEpoch}',
            );
            onChanged?.call();
            return;
          }
        }
      } else {
        _thresholdEntryId = null;
        _thresholdNextAt = null;
      }

      // ---- 2) 触发时刻提醒（到点提醒开始记录）----
      if (s.quickReminderEnabled && !recording) {
        final dayStart = now.startOfDay;
        final trigger =
            dayStart.add(Duration(minutes: s.reminderTimeOfDayMinutes));
        if (!now.isBefore(trigger) && _quickFiredDay != dayStart) {
          _quickFiredDay = dayStart; // 静音方式同样消耗当日标记
          if (method != ReminderMethod.silent) {
            _active = QuickStartReminder(
                method: method, id: 'quick:${dayStart.toIso8601String()}');
            onChanged?.call();
          }
        }
      }
    } finally {
      _ticking = false;
    }
  }

  /// 当前是否"记录中"（存在非未分配的运行条目；未分配判定带缓存）。
  Future<bool> _resolveRecording() async {
    final TimeEntry? running = timer.runningEntry;
    if (running == null) return false;
    final activityId = running.activityId;
    if (!_unassignedCache.containsKey(activityId)) {
      _unassignedCache[activityId] =
          await isUnassignedActivity(activityId);
    }
    return !(_unassignedCache[activityId] ?? false);
  }

  /// 「继续」/「稍后提醒」/横幅「关闭」：清当前提醒并按重复间隔再约下一次。
  void acknowledgeOngoing() {
    if (_active is! OngoingReminder) return;
    final interval = Duration(
        minutes: settings.current?.reminderIntervalMinutes ?? 10);
    _thresholdNextAt = _now().add(interval);
    _active = null;
    onChanged?.call();
  }

  /// 「停止」：经指令通道结束当前运行（铁律 7，与计时条「停止」同一
  /// 入口），并清提醒与阈值状态。
  ///
  /// 状态先清再落库：写路径含多次 await，`_stoppingEntryId` 保证期间
  /// 的 tick 不对该条目重弹。dispatch 失败时条目仍在运行——状态已清，
  /// 下一 tick 按阈值节奏重新触发（新提醒 id，用户可重试）。
  Future<void> stopOngoing() async {
    if (_active is! OngoingReminder) return;
    final interval = Duration(
        minutes: settings.current?.reminderIntervalMinutes ?? 10);
    _stoppingEntryId = (_active! as OngoingReminder).entryId;
    _active = null;
    _thresholdEntryId = null;
    _thresholdNextAt = null;
    onChanged?.call();
    try {
      final result = await dispatch(CommandInvocation(name: 'stop'));
      // **必须处置返回值（r 修复）**：此前完全丢弃 CommandResult——用户看到
      // 提醒消失便以为已停止，实际可能停止失败且毫无反馈。
      result.fold(
        onSuccess: (_) {},
        onFailure: (failure) {
          debugPrint('ReminderStore: 提醒触发的停止失败：${failure.reason}');
          // 失败时条目仍在运行：按本间隔顺延一次（而非用
          // startAt+reminderMinutes 立即重弹）。
          _thresholdNextAt = _now().add(interval);
        },
      );
    } catch (e) {
      // dispatch 自身抛错（契约外）：同样顺延，避免立即重弹刷屏。
      debugPrint('ReminderStore: 提醒触发的停止异常：${e.runtimeType}');
      _thresholdNextAt = _now().add(interval);
    } finally {
      _stoppingEntryId = null;
    }
  }

  /// 快速提醒处置（开始记录跳转由壳层负责；此处仅清除待处置态）。
  void dismissQuick() {
    if (_active is! QuickStartReminder) return;
    _active = null;
    onChanged?.call();
  }
}



