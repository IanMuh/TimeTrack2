/// 后台自动记录 store（模块 3c③，2c' 新功能落位）。
///
/// 职责：
/// - **规则 CRUD**：saveRule/deleteRule（syncEnabled 语义沿用——false 仅
///   本地不推送）；规则变更 → dataRevision bump；
/// - **纯 Dart 匹配器**：进程名（精确/`*` 通配）+ 窗口标题（包含/正则）→
///   命中 [TrackingRuleMatchKind] 规则 → 自动 switch（经 TimerStore 写路径，
///   isAuto=true 透传）；
/// - **ForegroundDetector 抽象**：`{processName, windowTitle}`——平台实现
///   （Windows FFI 轮询 / Android usage_stats）归阶段 4，此处注入 fake 驱动；
/// - **tick 轮询**：TimerStore 时钟 tick 驱动，限频（防每 tick 重复命中同一
///   活动）；命中后记录 lastMatchedRule 供 UI 展示。
///
/// 匹配优先级：同进程命中多条规则时取**最先**——规则列表顺序 =
/// activeRules 按 updatedAt 升序（后修改的规则优先级更低；无独立插入序
/// 字段——注释如实描述，勿按"插入序"解读）。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../data/repositories/tracking_rule_repository.dart';
import '../utils/result.dart';
import '../viewmodels/foreground_detector.dart';
import '../viewmodels/tracking_rule.dart';
import 'clock_store.dart';
import 'data_revision.dart';
import 'timer_store.dart';

// 前台检测器契约已下沉 viewmodels（api 平台实现与本 store 共同依赖——
// 防 api→stores 反向依赖）；re-export 保持既有导入方兼容。
export '../viewmodels/foreground_detector.dart' show ForegroundDetector;

/// 后台自动记录 store。
class TrackingStore {
  /// 状态变更回调（唯一订阅槽，由 provider 挂载）。
  void Function()? onChanged;
  TrackingStore({
    required this.rules,
    required this.timer,
    required this.dataRevision,
    required this.clock,
    ForegroundDetector? detector,
    this.pollInterval = const Duration(seconds: 5),
    DateTime Function()? now,
    this.trackingEnabled,
  })  : detector = detector ?? NoopForegroundDetector(),
        _now = now ?? DateTime.now {
    clock.addChangeListener(_onTick);
  }

  final TrackingRuleRepository rules;
  final TimerStore timer;
  final DataRevision dataRevision;
  final ClockStore clock;
  final ForegroundDetector detector;

  /// 轮询间隔（节流：tick 每秒但仅间隔达标才检测）。
  final Duration pollInterval;

  /// 后台记录总开关读取（ProfileSettings.backgroundTrackingEnabled；
  /// null = 不拦截——测试/无配置场景）。轮询前置闸门：总开关关闭时不检测。
  final bool Function()? trackingEnabled;
  final DateTime Function() _now;

  /// 会话级暂停（批次 6 托盘「暂停/恢复记录」落点）：true 时 poll 前置闸门
  /// 拦截——后台自动检测挂起，不影响当前计时条目，也不改动持久化的
  /// [trackingEnabled] 总开关（重启后恢复原设置状态）。内存态。
  bool _sessionPaused = false;
  bool get sessionPaused => _sessionPaused;

  /// 设置会话级暂停（托盘菜单切换；幂等——同值不重复通知）。
  void setSessionPaused(bool paused) {
    if (_sessionPaused == paused) return;
    _sessionPaused = paused;
    onChanged?.call();
  }

  bool _disposed = false;
  DateTime _lastPoll = DateTime.fromMillisecondsSinceEpoch(0);
  String? _lastMatchedActivityId;
  String? _lastMatchNote;
  List<TrackingRule> _ruleList = const [];

  /// 当前未删规则列表（设置页渲染；[reloadRules] 后更新，CRUD 自动刷新）。
  /// 命名避开同文件的仓储字段 [rules]（TrackingRuleRepository）。
  List<TrackingRule> get ruleList => _ruleList;

  /// 重载规则列表（设置页进入/外部变更后调用）。
  Future<void> reloadRules() async {
    if (_disposed) return;
    final result = await rules.activeRules();
    if (_disposed) return;
    if (result.isSuccess) {
      _ruleList = result.requireValue();
      onChanged?.call();
    }
  }

  /// 最近一次自动命中切换的活动 id（UI 展示）。
  String? get lastMatchedActivityId => _lastMatchedActivityId;

  /// 最近一次自动命中的规则模式（UI 展示"由 X 自动记录"）。
  String? get lastMatchNote => _lastMatchNote;

  void _onTick() {
    if (_disposed) return;
    final now = _now();
    if (now.difference(_lastPoll) < pollInterval) return; // 限频
    if (_polling) return; // 防重入：上一轮 poll 未完成时不重复进入
    _lastPoll = now;
    // fire-and-forget：显式吞纳异常防未处理异步异常（时钟监听器传播）。
    unawaited(poll().catchError((Object e) {
      // poll 内部已有 AppResult 收敛；此兜底防仓储契约外异常逃逸。
      // 不重置 _lastPoll（调用前已置 now）——重试自然受 pollInterval 节流
      //（防持久性错误下每 tick 高频无效调用）；debugPrint 暴露异常便于排障。
      debugPrint('TrackingStore: poll 异常 ${e.runtimeType}: $e');
    }));
  }

  bool _polling = false;

  /// 检测前台并自动切换（供 tick 驱动与手动调用；fake 测试直接调）。
  Future<void> poll() async {
    if (_disposed) return;
    // 总开关闸门（批次 4）：设置页关闭后台记录时不产生自动切换。
    final enabledGate = trackingEnabled;
    if (enabledGate != null && !enabledGate()) return;
    // 会话级暂停闸门（批次 6 托盘「暂停记录」）：挂起时不产生自动切换。
    if (_sessionPaused) return;
    // 手动会话保持（批次 5c 切换防冲突）：用户手动切换/停止后，自动记录
    // 不抢占——auto 不覆盖手动选择。
    if (timer.manualSessionHold) return;
    if (_polling) return; // 重入保护（手动调用与 tick 并发时只执行一轮）
    _polling = true;
    try {
      final process = detector.processName; // 可空（title 规则不依赖进程）
      final title = detector.windowTitle;
      final rulesResult = await rules.activeRules();
      if (_disposed) return; // await 期间可能已 dispose（与其他 await 复查一致）
      if (rulesResult case AppFailure<List<TrackingRule>> _) {
        return; // 规则加载失败：保持现状（下一轮重试）
      }
      final matched = _match(process, title, rulesResult.requireValue());
      if (matched == null) return;
      final current = await timer.entries.runningEntry();
      if (_disposed) return; // await 期间可能已 dispose
      if (current != null && current.activityId == matched.activityId) {
        return; // 已在该活动：不重复切换
      }
      final result = await timer.switchToActivity(matched.activityId, isAuto: true);
      if (_disposed) return; // await 期间可能已 dispose
      if (result.isSuccess) {
        _lastMatchedActivityId = matched.activityId;
        _lastMatchNote = matched.pattern;
        onChanged?.call();
      }
    } catch (e) {
      // 手动调用与 tick 驱动**统一收敛**：detector（FFI/usage_stats 实现最易
      // 抛）、timer.switchToActivity 的契约外异常此前只有 _onTick 侧用
      // catchError 兜底，手动调 poll() 会原样外抛。
      debugPrint('TrackingStore: poll 异常 ${e.runtimeType}: $e');
    } finally {
      _polling = false;
    }
  }

  /// 纯 Dart 匹配器（可独立单测）：
  /// - process 类：进程名精确或 `*` 段通配匹配；
  /// - title 类：窗口标题正则匹配（pattern 即标题正则，**不要求进程名
  ///   命中**——标题规则按窗口标题归活动，区分同应用内不同文档/页面）；
  /// - 同进程命中多条取**最先**（规则列表顺序 = activeRules updatedAt 序）。
  static TrackingRule? _match(
    String? process,
    String? title,
    List<TrackingRule> candidates,
  ) {
    for (final rule in candidates) {
      if (!rule.enabled) continue; // 停用规则不参与匹配（区别于软删）
      if (rule.matchKind == TrackingRuleMatchKind.unknown) continue;
      if (rule.matchKind == TrackingRuleMatchKind.process) {
        // 进程缺失时 process 类规则跳过（防 `*` 全通配误命中空进程）。
        if (process == null || process.isEmpty) continue;
        if (_processMatches(process, rule.pattern)) return rule;
        continue;
      }
      // title 类：仅标题正则匹配。
      final windowTitle = title;
      if (windowTitle == null || windowTitle.isEmpty) continue;
      try {
        if (rule.pattern.isEmpty) continue; // 空正则会匹配一切标题：跳过
        if (RegExp(rule.pattern).hasMatch(windowTitle)) {
          return rule;
        }
      } on FormatException {
        continue; // 非法正则规则：跳过（不因单条规则崩溃）
      }
    }
    return null;
  }

  static bool _processMatches(String process, String pattern) {
    if (pattern == '*') return true; // 全通配
    // **忽略大小写（r 修复）**：Windows/Android 进程名大小写不受用户控制
    // （平台层取到的是 `Code.exe`），用户手写 `code.exe` 原先会静默不命中。
    // 两侧统一转小写后比较。
    final p = process.toLowerCase();
    final pat = pattern.toLowerCase();
    if (pat.contains('*')) {
      // 段通配：`code*.exe` → 前缀 code + 后缀 .exe 同时校验（`*` 前后段，
      // 防 `code-not-exe.txt` 误命中）。
      // **单 `*` 约束**：仅支持一个通配符（多星号/前导星号如 `*code*.exe`
      // 语义未定义，按首个 `*` 拆分会静默失效——产品语义即单段通配，
      // 多 `*` 规则建议在 UI 校验阶段拒绝）。
      final star = pat.indexOf('*');
      final prefix = pat.substring(0, star);
      final suffix = pat.substring(star + 1);
      return p.startsWith(prefix) && (suffix.isEmpty || p.endsWith(suffix));
    }
    return p == pat; // 精确
  }

  // ---------------------------------------------------------------------------
  // 规则 CRUD
  // ---------------------------------------------------------------------------

  /// 保存规则（新建/更新；updatedAt 由仓储推进）。
  Future<AppResult<TrackingRule>> saveRule(TrackingRule rule) async {
    final result = await rules.saveRule(rule);
    if (result.isSuccess) {
      dataRevision.bump(); // 数据已变更：即使 dispose 后仍须递增（同步依赖）
      if (_disposed) return result; // await 期间可能已 dispose：跳过通知
      await reloadRules();
      if (_disposed) return result;
      onChanged?.call();
    }
    return result;
  }

  /// 删除规则（软删）。
  Future<AppResult<void>> deleteRule(TrackingRule rule) async {
    final result = await rules.deleteRule(rule);
    if (result.isSuccess) {
      dataRevision.bump();
      if (_disposed) return result; // await 期间可能已 dispose：跳过通知
      await reloadRules();
      if (_disposed) return result;
      onChanged?.call();
    }
    return result;
  }

  void dispose() {
    _disposed = true;
    clock.removeChangeListener(_onTick);
  }
}

/// 无平台实现时的空检测器（阶段 4 前自动记录不动作；公开类供 UI 判定
/// "检测器是否已接平台层"——批次 6 FFI 接入后装配真实实现）。
class NoopForegroundDetector implements ForegroundDetector {
  /// 状态变更回调（唯一订阅槽，由 provider 挂载）。
  @override
  String? get processName => null;
  @override
  String? get windowTitle => null;
}




