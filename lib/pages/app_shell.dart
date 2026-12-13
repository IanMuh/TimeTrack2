import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../api/platform/android_tracking.dart' show AndroidTrackingBridge;
import '../components/feedback.dart';
import '../components/global_timer_bar.dart';
import '../components/resizable_split_view.dart';
import '../constants/layout.dart';
import '../constants/storage_keys.dart';
import '../l10n/app_localizations.dart';
import '../api/platform/tray_service.dart';
import '../providers/data.dart';
import '../providers/foundation.dart';
import '../providers/services.dart';
import '../providers/bootstrap.dart';
import '../providers/engines.dart';
import '../stores/reminder_store.dart';
import '../stores/update_store.dart' show UpdateState;
import '../viewmodels/activity.dart';
import '../viewmodels/commands/command_invocation.dart';
import '../viewmodels/profile_settings.dart' show ReminderMethod;
import 'timer_activity_picker.dart';

/// 应用壳（阶段 4 批次 1，契约 §3）：5 主页面导航 + 全局计时条 + 撤销/重做。
///
/// 布局（design/DESIGN_LANG.md 断点映射，Material 逻辑像素实现）：
/// - **宽屏 ≥ [wideBreakpoint]（840，对应 design min-[840px]）**：左侧默认
///   232px 侧向导航（品牌 TimeTrack + 5 项图标+文字 + 分隔线下的撤销/重做
///   按钮组 + 底部同步状态小字），侧栏与内容之间为可拖拽分隔线（200–360px），
///   右侧主内容列底部装配全局计时条；
/// - **< 840（中宽/紧凑）**：底部 NavigationBar 5 项（图标+文字）；计时条
///   叠置在底部导航**上方**（两层叠置，契约 §3.2）。
///
/// 跨页常驻：
/// - **全局计时条数据流**（契约 §3.3）：合并 timer/clock 两 store 监听——
///   timer 管"运行条目变了"，clock 管"秒级推进"；elapsed 用 `now` clamp 计算
///   （运行条目 endAt=null，durationUntil 已含负值归零）；
/// - **"未在记录"判定**：数据层 stop 语义 = 切到"未分配"活动（此后仍存在
///   运行条目），故按运行条目的 activityId 是否未分配活动区分记录中/未记录——
///   异步查一次、按 entry id 校验后缓存（不每帧查库）；
/// - **停止/切换动作**：均接线经 [CommandDispatcher] 指令通道分发
///   （铁律 7 统一通道），切换复用计时页同款活动选择器
///   （`showTimerActivityPicker`）；结果由**壳层统一弹 Snackbar**
///   （契约 §2.6/§3.5，各页不自造反馈语义）；
/// - **撤销/重做**（桌面常驻，契约 §3.4）：接 [UndoStore]（canUndo/canRedo/
///   lastUndoLabel/lastRedoLabel），tooltip 用 ARB undoWithLabel/redoWithLabel，
///   禁用时给中性提示（不可用原因语义批次 5 补全——含冲突校验原因与移动端
///   收纳菜单；快捷键 Ctrl+Z/Y 与输入框让位同属批次 5）。
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key, required this.navigationShell});
  final StatefulNavigationShell navigationShell;

  /// 宽屏断点：Material 逻辑像素 840（design min-[840px]）。
  static const double wideBreakpoint = AppBreakpoints.expanded;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell>
    with WidgetsBindingObserver {
  /// 未分配活动判定缓存：按运行条目所属 activityId 记录异步查询结果
  /// （防每帧查库）。
  String? _checkedActivityId;
  bool _entryIsUnassigned = false;

  /// 侧栏宽度（仅宽屏；拖拽后写入，用于宽窄切换/重建时保留本会话选择）。
  double _sideNavWidth = _SideNav.width;

  // ---------------------------------------------------------------------------
  // 批次 5c：弹窗体系（可疑条目 / 提醒 / 更新提示）
  // ---------------------------------------------------------------------------

  /// 本次会话启动时刻（clock 注入源）：运行条目起点早于它 = 跨上次会话
  /// 的可疑条目（§5.2 场景 3）。**必须在 initState 立即赋值**——若声明成
  /// 惰性 `= clock.now()`，首次访问发生在 timer 触发检查时，彼时本会话内
  /// 新切换的运行条目已存在，会被误判为"早于会话启动"而误弹对话框。
  late final DateTime _sessionStart;
  late final TrayService _tray;
  late final AndroidTrackingBridge _androidBridge;
  bool _suspiciousChecked = false;

  /// 已弹过对话框的提醒请求 id（对话框模态，防重复弹）。
  String? _shownReminderDialogId;

  /// 已提示过的"更新可用"版本（每会话每版本一次；忽略走持久化接口）。
  final Set<String> _updateSnackbarShownVersions = {};
  bool _forcedUpdateDialogShown = false;

  // ---- Windows 托盘（批次 6）----

  /// 关窗模式（`ask`/`minimize`/`exit`；启动异步加载，未加载前按 ask 兜底）。
  String _trayCloseMode = TrayCloseMode.ask;
  bool _closeDialogShownThisSession = false;

  /// Android 前台服务同步签名（_syncAndroidService 去重基准；
  /// `_kStopped` = 服务应处于停止态）。
  String? _lastAndroidSync;
  static const String _kStopped = '__stopped__';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _tray = ref.read(trayServiceProvider);
    _androidBridge = ref.read(androidTrackingBridgeProvider);
    _sessionStart = ref.read(clockStoreProvider).now();
    _wireTray();
    _wireAndroidTracking();
    // 可疑条目启动检测：启动编排已 await timer.refresh()，postFrame
    // 时 runningEntry 缓存可用；timer 监听兜底晚到场景（幂等，标志位去重）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_checkSuspiciousEntry());
      unawaited(_syncAndroidService());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // 托盘回调指向本 State：dispose 后必须摘除（服务随容器存活）。
    _tray.onCommand = null;
    _tray.onCloseToTray = null;
    _androidBridge.onPauseRequested = null;
    super.dispose();
  }

  /// Android 前台服务接线（批次 6b）：通知「暂停」动作 → 会话暂停翻转；
  /// 总开关/授权/命中活动变化 → 服务启停与常驻通知文案同步。
  void _wireAndroidTracking() {
    if (!AndroidTrackingBridge.isSupported) return;
    final bridge = _androidBridge;
    bridge.onPauseRequested = () {
      // 经指令通道（铁律 7）：通知动作与托盘同入口。
      unawaited(_dispatch(CommandInvocation(name: 'tracking_pause')));
      setState(() {});
      unawaited(_syncAndroidService());
    };
  }

  /// 依据 总开关+使用情况授权 决定前台服务启停，并同步通知文案
  /// （多状态：命中→活动名；未命中但已识别前台→「前台 包名（未匹配规则）」；
  /// 两者皆无 → native 显示「检测中…」）。
  ///
  /// 按全量签名去重：本方法由 timer 监听每秒触发——不去重会造成每秒
  /// 平台通道 + DB 查询 + startForegroundService 通知重建。
  Future<void> _syncAndroidService() async {
    if (!AndroidTrackingBridge.isSupported || !mounted) return;
    final enabled =
        ref.read(settingsStoreProvider).current?.backgroundTrackingEnabled ??
        false;
    final granted = await _androidBridge.isUsageGranted();
    if (!mounted) return;
    if (!(enabled && granted)) {
      if (_lastAndroidSync != _kStopped) {
        _lastAndroidSync = _kStopped;
        await _androidBridge.stopTrackingService();
      }
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    String content = '';
    final matchedId = ref.read(trackingStoreProvider).lastMatchedActivityId;
    if (matchedId != null) {
      final activity = await ref
          .read(activityRepositoryProvider)
          .activityById(matchedId);
      if (!mounted) return;
      content = activity?.name ?? '';
    }
    if (content.isEmpty) {
      // 状态可见性（用户反馈）：区分"检测在工作但无匹配规则"与"检测中…"。
      final detected = ref.read(foregroundDetectorProvider).processName;
      if (detected != null && detected.isNotEmpty) {
        content = l10n.bgNotifyForeground(detected);
      }
    }
    final paused = ref.read(trackingStoreProvider).sessionPaused;
    final signature =
        'on|$paused|$content|${l10n.bgNotifyTitleRecording}|$l10n.localeName';
    if (signature == _lastAndroidSync) return;
    _lastAndroidSync = signature;
    await _androidBridge.startTrackingService(
      paused: paused,
      // 铁律 6：通知可见文案 ARB 本地化后随 intent 下发，原生不硬编码。
      title: paused ? l10n.bgNotifyTitlePaused : l10n.bgNotifyTitleRecording,
      content: content,
      actionLabel: paused ? l10n.bgNotifyResume : l10n.bgNotifyPause,
      channelName: l10n.bgNotifyChannelName,
    );
  }

  /// 托盘事件接线（批次 6）：命令路由 + 关窗模式加载。
  void _wireTray() {
    final tray = _tray;
    tray.onCommand = (command) {
      switch (command) {
        case 'togglePause':
          // 经指令通道（铁律 7）：托盘菜单与通知动作同入口。
          unawaited(_dispatch(CommandInvocation(name: 'tracking_pause')));
          setState(() {}); // 计时条重建 → 推送新暂停态给托盘菜单/tooltip
        case 'show':
          // 唤起窗口由 native 完成；Dart 侧无需动作（保留分支防未来扩展）。
          break;
      }
    };
    tray.onCloseToTray = _onClosedToTray;
    unawaited(_loadTrayCloseMode());
  }

  Future<void> _loadTrayCloseMode() async {
    final mode = await ref.read(settingsStoreProvider).trayCloseMode();
    if (!mounted) return;
    setState(() => _trayCloseMode = mode);
    // 加载完成后立即推送一次托盘配置（非 Windows no-op）。
    _pushTrayStatus();
  }

  /// 关窗被拦截并隐藏到托盘后：ask 模式且本次会话未询问过 → 弹选择对话框
  /// （契约 §6.4"首次关窗弹选择对话框，可记住选择"）。
  Future<void> _onClosedToTray() async {
    if (_trayCloseMode != TrayCloseMode.ask || _closeDialogShownThisSession) {
      return;
    }
    if (!mounted) return;
    _closeDialogShownThisSession = true;
    await _showClosePreferenceDialog();
  }

  void _onTimerForSuspicious() {
    unawaited(_checkSuspiciousEntry());
    // 命中活动变化（自动切换/手动切换）→ 常驻通知文案同步（批次 6b）。
    unawaited(_syncAndroidService());
  }

  /// 应用生命周期（批次 6b Android）：从后台/系统设置回到前台时——
  /// - 补问通知权限（引导页跳系统设置期间弹窗无法展示，回前台补问）；
  /// - 刷新前台服务启停与通知文案（授权态可能已变）。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final bridge = _androidBridge;
    if (!AndroidTrackingBridge.isSupported) return;
    final enabled =
        ref.read(settingsStoreProvider).current?.backgroundTrackingEnabled ??
        false;
    if (!bridge.notificationPermissionAsked && enabled) {
      unawaited(bridge.requestNotificationPermission());
    }
    unawaited(_syncAndroidService());
  }

  /// 首次关窗选择对话框：最小化到托盘（默认）/ 直接退出 + 记住选择。
  Future<void> _showClosePreferenceDialog() async {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    var selected = TrayCloseMode.minimize; // 契约：默认最小化到托盘
    var remember = true;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          backgroundColor: Theme.of(dialogContext).colorScheme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Text(l10n.closeAppTitle, style: const TextStyle(fontSize: 15)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.closeAppContent),
              // RadioGroup（3.32+ 新 API）：组值/回调收敛到祖先，单钮只声明 value。
              RadioGroup<String>(
                groupValue: selected,
                onChanged: (v) =>
                    setDialogState(() => selected = v ?? selected),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RadioListTile<String>(
                      value: TrayCloseMode.minimize,
                      title: Text(l10n.minimizeToTray),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                    RadioListTile<String>(
                      value: TrayCloseMode.exit,
                      title: Text(l10n.exitApp),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                    ),
                  ],
                ),
              ),
              CheckboxListTile(
                value: remember,
                onChanged: (v) => setDialogState(() => remember = v ?? true),
                title: Text(l10n.trayCloseRemember),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.of(dialogContext).pop();
                if (remember) {
                  await ref
                      .read(settingsStoreProvider)
                      .setTrayCloseMode(selected);
                }
                if (!mounted) return;
                setState(() => _trayCloseMode = selected);
                _pushTrayStatus();
                // native WM_CLOSE 不再自行隐藏（ask 模式）——动作经通道落点：
                // 最小化 → hideToTray；退出 → exitApp（正常销毁路径清理托盘）。
                if (selected == TrayCloseMode.exit) {
                  unawaited(_tray.exitApp());
                } else {
                  await _tray.hideToTray();
                }
              },
              child: Text(l10n.ok),
            ),
          ],
        ),
      ),
    );
  }

  /// 推送托盘状态（模式 + 记录态 + 暂停态 + 本地化文案；服务内按全量签名
  /// 去重）。在计时条构建器中每秒调用——重复推送被 TrayService 拦截。
  void _pushTrayStatus() {
    final snap = ref.read(timerSnapshotProvider);
    final recording = snap.isRunning && !_entryIsUnassigned;
    final activity = recording ? (snap.activityName ?? '') : '';
    final l10n = AppLocalizations.of(context);
    unawaited(
      _tray.configure(
        mode: _trayCloseMode,
        recording: recording,
        paused: ref.read(trackingStoreProvider).sessionPaused,
        activity: activity,
        // 铁律 6：托盘可见文案 ARB 本地化后下发，原生不硬编码。
        tipRecording: l10n?.trayTipRecordingPrefix ?? 'Recording: ',
        tipPaused: l10n?.trayTipPaused ?? 'Auto tracking paused',
        tipIdle: l10n?.trayTipIdle ?? 'Not recording',
        menuShow: l10n?.trayMenuShow ?? 'Show main window',
        menuPause: l10n?.trayMenuPause ?? 'Pause tracking',
        menuResume: l10n?.trayMenuResume ?? 'Resume tracking',
        menuExit: l10n?.trayMenuExit ?? 'Exit',
      ),
    );
  }

  void _onReminderChanged() {
    if (!mounted) return;
    setState(() {}); // 横幅随 active 增删重建
    final active = ref.read(reminderStoreProvider).active;
    if (active == null || active.method != ReminderMethod.dialog) return;
    if (_shownReminderDialogId == active.id) return;
    // **"已展示"标记由 _showReminderDialog 的返回值决定（r 修复）**：
    // 类型分派收敛到展示方法的唯一一处（原 _reminderDialogHandled 与
    // _showReminderDialog 内部是两份并行真值源，新增子类型时易反向漂移）。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final shown = await _showReminderDialog(active);
      if (shown && mounted) {
        _shownReminderDialogId = active.id;
      }
    });
  }

  void _onUpdateChanged() {
    if (!mounted) return;
    final update = ref.read(updateStoreProvider);
    if (update.state != UpdateState.available) return;
    if (update.status.required) {
      // 强制更新：不可跳过对话框（唯一操作"立即更新"，无关闭）——每会话一次。
      if (_forcedUpdateDialogShown) return;
      _forcedUpdateDialogShown = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showForcedUpdateDialog();
      });
      return;
    }
    final version = update.status.latestVersion;
    if (_updateSnackbarShownVersions.add(version)) {
      // **延后到帧后（r 修复）**：本回调可能由 build/布局阶段的状态变更
      // 触发（如启动编排在首帧内写更新状态）——同步 showSnackBar 会在
      // ScaffoldMessenger 内部 setState 触发 "setState() called during build"。
      // 与上面的强制更新对话框口径一致。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _showUpdateAvailableSnackBar(version);
      });
    }
  }

  /// §5.2 场景 3：可疑条目（启动时发现跨会话的遗留运行条目）——须决策
  /// 对话框「保留当前 / 结束到现在」。
  ///
  /// 未分配运行段 = 未记录态的记时段，跨会话遗留是正常形态，不属可疑
  ///（否则每次以「停止」收尾的会话，下次启动都会误弹本对话框）。
  /// 未分配判定放在标志位之后：await 间隙 timer 变化触发的重入被去重。
  Future<void> _checkSuspiciousEntry() async {
    if (_suspiciousChecked || !mounted) return;
    final running = ref.read(timerSnapshotProvider);
    if (!running.isRunning) return; // 无运行条目：无需检测
    if (!running.startAt!.isBefore(_sessionStart)) return; // 本会话内开始
    _suspiciousChecked = true;
    if (await ref
        .read(activityRepositoryProvider)
        .activityIdIsUnassigned(running.activityId!)) {
      return;
    }
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        final l10n = AppLocalizations.of(dialogContext)!;
        return AlertDialog(
          backgroundColor: Theme.of(dialogContext).colorScheme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Row(
            children: [
              CircleAvatar(
                radius: 18,
                backgroundColor: const Color(0x14f59e0b),
                child: const Icon(
                  Icons.error_outline,
                  size: 20,
                  color: Color(0xffd97706),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.suspiciousTitle,
                      style: const TextStyle(fontSize: 15),
                    ),
                    Text(
                      l10n.suspiciousSubtitle,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(
                          dialogContext,
                        ).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          content: Text(l10n.suspiciousEntryContent(_hm(running.startAt!))),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(l10n.keepCurrent),
            ),
            FilledButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                // --end=now 绝对语义：跨天遗留条目精确结束在当前时刻
                //（HH:MM 会按条目所在日还原，≥2 天前的条目会算错）。
                unawaited(
                  _dispatch(
                    CommandInvocation(
                      name: 'entry_update',
                      args: [running.entryId!],
                      options: const {'end': 'now'},
                    ),
                  ),
                );
              },
              child: Text(l10n.endToNow),
            ),
          ],
        );
      },
    );
  }

  static String _hm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// 时长格式化（负值归零）：本方法服务于**提醒横幅与提醒对话框**。
  /// 计时条由 `GlobalTimerBar._formatElapsed` 单独钳零——**两处各自归零，
  /// 修改其一时勿删另一处**。设备时钟回拨/注入时钟回退时 difference 为负，
  /// 否则会渲染出 `-1:30` 之类畸形文案。
  String _formatElapsed(Duration d) {
    final safe = d.isNegative ? Duration.zero : d;
    final h = safe.inHours;
    final m = safe.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = safe.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  /// §5.2 场景 1/快速提醒：对话框载体（按请求类型装配按钮组）。
  /// 展示提醒对话框。返回是否真的展示（未知子类型返回 false，调用方
  /// 据此不写"已展示"标记）。
  Future<bool> _showReminderDialog(ReminderRequest request) async {
    if (!mounted) return false;
    final store = ref.read(reminderStoreProvider);
    if (request is OngoingReminder) {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          final l10n = AppLocalizations.of(dialogContext)!;
          return AlertDialog(
            backgroundColor: Theme.of(dialogContext).colorScheme.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            title: Row(
              children: [
                CircleAvatar(
                  radius: 18,
                  backgroundColor: const Color(0x14eef2ff),
                  child: const Icon(
                    Icons.timer_outlined,
                    size: 20,
                    color: Color(0xff4f46e5),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.stillDoingThis,
                        style: const TextStyle(fontSize: 15),
                      ),
                      Text(
                        l10n.remOngoingSubtitle,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(
                            dialogContext,
                          ).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            content: Text(
              l10n.remOngoingBody(
                request.activityName,
                _formatElapsed(request.elapsed),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  store.acknowledgeOngoing();
                },
                child: Text(l10n.remindLater),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(dialogContext).colorScheme.error,
                ),
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  unawaited(store.stopOngoing());
                },
                child: Text(l10n.stop),
              ),
              FilledButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  store.acknowledgeOngoing();
                },
                child: Text(l10n.continueLabel),
              ),
            ],
          );
        },
      );
      return true;
    }
    if (request is QuickStartReminder) {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          final l10n = AppLocalizations.of(dialogContext)!;
          return AlertDialog(
            backgroundColor: Theme.of(dialogContext).colorScheme.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            title: Row(
              children: [
                CircleAvatar(
                  radius: 18,
                  backgroundColor: const Color(0x14eef2ff),
                  child: const Icon(
                    Icons.notifications_active_outlined,
                    size: 20,
                    color: Color(0xff4f46e5),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    l10n.remQuickTitle,
                    style: const TextStyle(fontSize: 15),
                  ),
                ),
              ],
            ),
            content: Text(l10n.remQuickBody),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  store.dismissQuick();
                },
                child: Text(l10n.remDismiss),
              ),
              FilledButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  store.dismissQuick();
                  widget.navigationShell.goBranch(0, initialLocation: true);
                },
                child: Text(l10n.timerStartRecording),
              ),
            ],
          );
        },
      );
      return true;
    }
    // 未知提醒子类型：不展示，返回 false 让调用方不写"已展示"标记。
    debugPrint('AppShell: 未处理的提醒类型 ${request.runtimeType}，跳过展示');
    return false;
  }

  /// §5.2 场景 4：更新可用 Snackbar（查看 → 设置页；忽略 → 持久化忽略）。
  void _showUpdateAvailableSnackBar(String version) {
    final messenger = ScaffoldMessenger.of(context);
    final l10n = AppLocalizations.of(context)!;
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 10),
        backgroundColor: const Color(0xff18181b),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        content: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                color: const Color(0x33818cf8),
              ),
              child: const Icon(
                Icons.download_outlined,
                size: 16,
                color: Color(0xffa5b4fc),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.updateAvailablePrompt(version),
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                  Text(
                    l10n.updateAvailableSubtle,
                    style: const TextStyle(
                      color: Color(0xffa1a1aa),
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
            TextButton(
              onPressed: () {
                messenger.hideCurrentSnackBar();
                // 深链直达更新分区（路由化主从：/settings/update）。
                context.go('/settings/update');
              },
              child: Text(
                l10n.viewInSettings,
                style: const TextStyle(color: Color(0xffa5b4fc)),
              ),
            ),
            TextButton(
              onPressed: () {
                messenger.hideCurrentSnackBar();
                unawaited(ref.read(updateStoreProvider).ignoreCurrentVersion());
              },
              child: Text(
                l10n.updateIgnoreAction,
                style: const TextStyle(color: Color(0xffa1a1aa)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// §5.2 场景 5：强制更新对话框（不可跳过、无关闭、唯一操作）。
  Future<void> _showForcedUpdateDialog() async {
    if (!mounted) return;
    final update = ref.read(updateStoreProvider);
    final l10n = AppLocalizations.of(context)!;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => PopScope(
        canPop: false,
        child: AlertDialog(
          backgroundColor: Theme.of(dialogContext).colorScheme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Row(
            children: [
              CircleAvatar(
                radius: 18,
                // 错误色走主题（深/浅各自适配，与 colorScheme.error 一致）。
                backgroundColor: Theme.of(dialogContext)
                    .colorScheme
                    .error
                    .withValues(alpha: 0.08),
                child: Icon(
                  Icons.lock_outline,
                  size: 20,
                  color: Theme.of(dialogContext).colorScheme.error,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.forcedUpdateTitle,
                      style: const TextStyle(fontSize: 15),
                    ),
                    Text(
                      l10n.forcedUpdateSubtitle,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(dialogContext).colorScheme.error,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          content: Text(
            l10n.forcedUpdateBody(
              ref.read(currentVersionProvider),
              update.status.latestVersion,
            ),
          ),
          actions: [
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  unawaited(update.install());
                },
                child: Text(l10n.forcedUpdateAction),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 引擎状态经 provider 值快照订阅（替代旧 initState 里的 addListener）。
    // handler 体不变、仍读物理引擎；快照只在状态值真正变化时通知，避免
    // TimerStore 内部无关字段变更引起壳层重建。
    ref.listen(timerSnapshotProvider, (_, _) => _onTimerForSuspicious());
    ref.listen(reminderSnapshotProvider, (_, _) => _onReminderChanged());
    ref.listen(updateSnapshotProvider, (_, _) => _onUpdateChanged());
    // 设置变更 → Android 前台服务同步（取代原 settings.addListener 白名单）。
    ref.listen(
      settingsChangeProvider,
      (_, _) => unawaited(_syncAndroidService()),
    );
    final shell = widget.navigationShell;
    final l10n = AppLocalizations.of(context)!;
    final isWide = MediaQuery.sizeOf(context).width >= AppShell.wideBreakpoint;
    final content = Expanded(child: shell);
    final banner = Consumer(
      builder: (context, ref, _) {
        // 横幅时长实时显示需跟随时钟 tick 重绘（见 _buildReminderBanner）；
        // 无提醒时不订阅 1Hz，避免空闲秒级重建。
        final reminder = ref.watch(reminderSnapshotProvider);
        if (reminder.hasReminder) ref.watch(clockTickProvider);
        return _buildReminderBanner() ?? const SizedBox.shrink();
      },
    );
    return Shortcuts(
      shortcuts: const {
        // Ctrl+Z / Ctrl+Shift+Z（Ctrl+Y 亦作重做，Windows 习惯）。
        SingleActivator(LogicalKeyboardKey.keyZ, control: true): _UndoIntent(),
        SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true):
            _RedoIntent(),
        SingleActivator(LogicalKeyboardKey.keyY, control: true): _RedoIntent(),
      },
      child: Actions(
        actions: {
          _UndoIntent: CallbackAction<_UndoIntent>(
            onInvoke: (_) {
              if (!_textFieldHasFocus()) _dispatch(CommandInvocation(name: 'undo'));
              // 文本输入聚焦时吞掉按键但不动全局撤销栈：让 EditableText
              // 自己的 undo 处理；返回 null 表示「已处理」。
              return null;
            },
          ),
          _RedoIntent: CallbackAction<_RedoIntent>(
            onInvoke: (_) {
              if (!_textFieldHasFocus()) _dispatch(CommandInvocation(name: 'redo'));
              return null;
            },
          ),
        },
        // 只有这些 intent 被 shortcut 触发时才走上面；其余保持默认。
        child: Focus(
          // 需要 autofocus 才能让 Shortcuts 在无输入焦点时收到按键；
          // canRequestFocus:false 避免抢占页面内控件焦点。
          autofocus: false,
          child: Scaffold(
      body: isWide
          ? ResizableSplitView(
              key: const ValueKey('shell-resize-split'),
              handleKey: const ValueKey('shell-splitter-handle'),
              initialStartExtent: _sideNavWidth,
              minStartExtent: 200,
              maxStartExtent: 360,
              // 内容区至少保留 600px，避免侧栏拖宽后页面自身断点仍按窗口
              // 宽度走宽屏分支而挤爆；窗口不够宽时自动收窄可拖范围。
              minEndExtent: 600,
              semanticLabel: l10n.resizeSidebar,
              onStartExtentChanged: (value) => _sideNavWidth = value,
              start: _SideNav(shell: shell),
              end: Column(
                children: [
                  banner,
                  // 内容宽度由各页面用 PageFrame 自行声明（旧实现全壳
                  // 统一 max-w-5xl，宽屏时代计时/统计无法铺开）。
                  Expanded(child: shell),
                  _buildTimerBar(compact: false),
                ],
              ),
            )
          : Column(
              children: [
                banner,
                content,
                _buildTimerBar(compact: true),
                _buildBottomNav(shell),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// §5.2 场景 2 载体 A：常驻横幅（banner 方式的待处置提醒；amber 左边条）。
  /// 无待处置提醒或载体非 banner 时返回 null（不占布局）。
  Widget? _buildReminderBanner() {
    final active = ref.read(reminderStoreProvider).active;
    if (active == null || active.method != ReminderMethod.banner) return null;
    if (!mounted) return null;
    final l10n = AppLocalizations.of(context)!;
    final store = ref.read(reminderStoreProvider);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final bg = dark ? const Color(0x1af59e0b) : const Color(0xfffffbeb);
    final titleColor = dark ? const Color(0xfffef3c7) : const Color(0xff78350f);
    final subColor = dark ? const Color(0xbffcd34d) : const Color(0xffb45309);

    String title;
    String? subtitle;
    List<Widget> actions;
    if (active is OngoingReminder) {
      // 横幅常驻期间时长实时计算（触发时刻快照仅在该条目已不运行时兜底）；
      // 对话框载体无重绘时机，保持触发时刻快照。
      final running = ref.read(timerSnapshotProvider);
      final elapsed = running.entryId == active.entryId
          ? ref.read(clockStoreProvider).now().difference(running.startAt!)
          : active.elapsed;
      title = l10n.bannerOngoingTitle(_formatElapsed(elapsed));
      subtitle = l10n.bannerOngoingSub(active.activityName);
      actions = [
        TextButton(
          onPressed: store.acknowledgeOngoing,
          child: Text(
            l10n.remindLater,
            style: TextStyle(fontSize: 12, color: titleColor),
          ),
        ),
        TextButton(
          onPressed: store.acknowledgeOngoing,
          child: Text(
            l10n.close,
            style: TextStyle(fontSize: 12, color: titleColor),
          ),
        ),
      ];
    } else {
      title = l10n.remQuickTitle;
      actions = [
        TextButton(
          onPressed: () {
            store.dismissQuick();
            widget.navigationShell.goBranch(0, initialLocation: true);
          },
          child: Text(
            l10n.timerStartRecording,
            style: TextStyle(fontSize: 12, color: titleColor),
          ),
        ),
        TextButton(
          onPressed: store.dismissQuick,
          child: Text(
            l10n.close,
            style: TextStyle(fontSize: 12, color: titleColor),
          ),
        ),
      ];
    }
    return Container(
      margin: const EdgeInsets.fromLTRB(24, 12, 24, 0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border(
          left: BorderSide(color: const Color(0xfff59e0b), width: 4),
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_outlined,
            size: 16,
            color: Color(0xffd97706),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: titleColor,
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 11, color: subColor),
                  ),
              ],
            ),
          ),
          ...actions,
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 全局计时条（常驻底部）
  // ---------------------------------------------------------------------------

  /// 当前焦点是否落在文本输入上。
  ///
  /// 快捷键必须让位输入框：在备注/活动名里按 Ctrl+Z 应当是**文本撤销**，
  /// 而不是冒到全局把上一条时间记录撤了。`EditableText` 的 undo 走自己的
  /// `UndoHistory`，全局 Actions 一旦拦截就再也到不了它。
  ///
  /// 判据用「是否存在已聚焦的 EditableText」：`TextField` 内部的
  /// `EditableText` 用的是自建 FocusNode（与 `TextField.focusNode` 不是同一
  /// 实例），所以只比对传入的 focusNode 会漏判；这里递归整棵焦点范围内的
  /// 元素，用 `Focus.of(...).hasFocus` 判定真实聚焦态。
  ///
  /// 模态路由会把 `primaryFocus` 设为自己的 `FocusScope`，故从 primaryFocus
  /// 的 context 起向下扫描；同时向上查一层以覆盖非模态场景。
  bool _textFieldHasFocus() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    if (ctx.findAncestorWidgetOfExactType<EditableText>() != null) return true;

    var found = false;
    void visit(Element element) {
      if (found) return;
      if (element.widget is EditableText) {
        final focus = Focus.maybeOf(element);
        if (focus != null && focus.hasFocus) {
          found = true;
          return;
        }
      }
      element.visitChildElements(visit);
    }

    visit(ctx as Element);
    return found;
  }

  Widget _buildTimerBar({required bool compact}) {
    return Consumer(
      builder: (context, ref, _) {
        final snap = ref.watch(timerSnapshotProvider);
        // 撤销/重做状态：栈变化即重建本条（不额外订阅时钟）。
        final undo = ref.watch(undoStateProvider);
        final l10n = AppLocalizations.of(context)!;
        // 1Hz 仅在计时中订阅：空闲时秒级 tick 不重建壳层。
        final now = snap.isRunning ? ref.watch(clockTickProvider) : null;
        var recording = false;
        String? name;
        Color? color;
        var elapsed = Duration.zero;
        if (snap.isRunning) {
          _ensureUnassignedCheckQueued(snap.activityId!);
          if (!_entryIsUnassigned) {
            recording = true;
            name = snap.activityName;
            color = Color(snap.activityColor ?? Activity.defaultColor);
            // 时长此处不做归零：渲染侧 GlobalTimerBar._formatElapsed 已钳零，
            // 而本类提醒横幅经 _formatElapsed（同样已钳零）——归零下沉到
            // 格式化出口，避免多处重复且遗漏。
            elapsed = now!.difference(snap.startAt!);
          }
        }
        final canStop = recording;
        // 托盘状态推送（批次 6；服务内去重，秒级调用无通道流量）。
        _pushTrayStatus();
        return GlobalTimerBar(
          isRecording: recording,
          activityName: name,
          activityColor: color,
          elapsed: elapsed,
          compact: compact,
          onStop: canStop
              ? () => _dispatch(CommandInvocation(name: 'stop'))
              : null,
          onSwitch: canStop
              ? () => showTimerActivityPicker(
                  context,
                  ref,
                  currentActivityId: snap.activityId,
                  onSelect: (activity) => _dispatch(
                    CommandInvocation(name: 'switch', args: [activity.name]),
                  ),
                )
              : null,
          onOpenTimer: () => widget.navigationShell.goBranch(0),
          // 撤销/重做（UI 重建 PR-D：从侧栏底部移入本条，窄屏同样可用）。
          canUndo: undo.canUndo,
          canRedo: undo.canRedo,
          undoTooltip: undo.lastUndoLabel == null
              ? l10n.undoHint
              : l10n.undoWithLabel(undo.lastUndoLabel!),
          redoTooltip: undo.lastRedoLabel == null
              ? l10n.redoHint
              : l10n.redoWithLabel(undo.lastRedoLabel!),
          onUndo: () => _dispatch(CommandInvocation(name: 'undo')),
          onRedo: () => _dispatch(CommandInvocation(name: 'redo')),
        );
      },
    );
  }

  /// 运行条目所属活动变化时排队一次未分配判定（build 期只写字段 + 排微任务，
  /// 不直接 setState；查询完成后按需刷新，期间先按记录中呈现防闪烁）。
  ///
  /// 按 **activityId** 查（activityIdIsUnassigned 按活动表判定；同一活动
  /// 反复 switch 产生多条运行条目，复检同一 activityId 无意义）。
  void _ensureUnassignedCheckQueued(String activityId) {
    if (_checkedActivityId == activityId) return;
    _checkedActivityId = activityId;
    _entryIsUnassigned = false;
    Future.microtask(() async {
      final isUnassigned = await ref
          .read(activityRepositoryProvider)
          .activityIdIsUnassigned(activityId);
      if (!mounted || _checkedActivityId != activityId) return;
      setState(() => _entryIsUnassigned = isUnassigned);
    });
  }

  // ---------------------------------------------------------------------------
  // 指令分发 + 壳层统一反馈（契约 §2.6/§3.5）
  // ---------------------------------------------------------------------------

  Future<void> _dispatch(CommandInvocation invocation) async {
    final result = await ref
        .read(commandDispatcherProvider)
        .dispatch(invocation);
    if (!mounted) return;
    // 统一走轻提示（左下角、短时、半透明）：SnackBar 会压住底部计时条。
    // 文案拼装在 showCommandResultToast 内完成（切换/停止会带上具体活动名）。
    showCommandResultToast(context, result);
  }

  // ---------------------------------------------------------------------------
  // 底部导航（< 840）
  // ---------------------------------------------------------------------------

  Widget _buildBottomNav(StatefulNavigationShell shell) {
    final l10n = AppLocalizations.of(context)!;
    return NavigationBar(
      selectedIndex: shell.currentIndex,
      onDestinationSelected: (index) =>
          shell.goBranch(index, initialLocation: index == shell.currentIndex),
      destinations: [
        for (final spec in _navSpecs(l10n))
          NavigationDestination(
            icon: Icon(spec.icon),
            selectedIcon: Icon(spec.selectedIcon),
            label: spec.label,
          ),
      ],
    );
  }
}

/// 导航项规格（侧导航/底部导航共用；顺序 = 分支顺序）。
typedef _NavSpec = ({
  String path,
  String label,
  IconData icon,
  IconData selectedIcon,
});

List<_NavSpec> _navSpecs(AppLocalizations l10n) {
  return [
    (
      path: '/timer',
      label: l10n.navTimer,
      icon: Icons.timer_outlined,
      selectedIcon: Icons.timer,
    ),
    (
      path: '/today',
      label: l10n.navToday,
      icon: Icons.calendar_today_outlined,
      selectedIcon: Icons.calendar_today,
    ),
    (
      path: '/timeline',
      label: l10n.navTimeline,
      icon: Icons.view_timeline_outlined,
      selectedIcon: Icons.view_timeline,
    ),
    (
      path: '/stats',
      label: l10n.navStats,
      icon: Icons.pie_chart_outline,
      selectedIcon: Icons.pie_chart,
    ),
    (
      path: '/settings',
      label: l10n.navSettings,
      icon: Icons.settings_outlined,
      selectedIcon: Icons.settings,
    ),
  ];
}

/// 侧向导航（≥ 840，默认 232px，外框由可拖拽分隔线布局约束；品牌 + 导航 +
/// 同步状态）。撤销/重做不在侧栏——见底部全局计时条（UI 重建 PR-D）。
class _SideNav extends StatelessWidget {
  const _SideNav({required this.shell});
  final StatefulNavigationShell shell;

  /// 设计默认宽度；实际宽度由 [ResizableSplitView] 控制。
  static const double width = 232;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    final scheme = theme.colorScheme;
    final specs = _navSpecs(l10n);

    return Container(
      key: const ValueKey('shell-side-nav'),
      decoration: BoxDecoration(color: scheme.surface),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 品牌（design：h-16，TimeTrack 字样）。
          SizedBox(
            height: 64,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  l10n.appBrand,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.3,
                  ),
                ),
              ),
            ),
          ),
          // 5 个导航项。
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(
              children: [
                for (var i = 0; i < specs.length; i++)
                  _SideNavItem(
                    spec: specs[i],
                    selected: shell.currentIndex == i,
                    onTap: () => shell.goBranch(
                      i,
                      initialLocation: i == shell.currentIndex,
                    ),
                  ),
              ],
            ),
          ),
          const Spacer(),
          // 撤销/重做已移入底部全局计时条（UI 重建 PR-D）：那里窄屏/宽屏都
          // 可见，且与「刚做的操作」在同一视线内；侧栏底部只留同步状态。
          const Divider(),
          _SyncStatusText(),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

class _SideNavItem extends StatelessWidget {
  const _SideNavItem({
    required this.spec,
    required this.selected,
    required this.onTap,
  });

  final _NavSpec spec;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = selected ? scheme.primary : scheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        // 选中态：indigo-50 / indigo-500/10（design 高亮）。
        color: selected
            ? scheme.primary.withValues(alpha: 0.10)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Row(
              children: [
                Icon(
                  selected ? spec.selectedIcon : spec.icon,
                  size: 18,
                  color: foreground,
                ),
                const SizedBox(width: 10),
                Text(
                  spec.label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: foreground,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部同步状态小字（design：cloud 图标 + 状态；离线优先的可感知指示）。
class _SyncStatusText extends StatelessWidget {
  const _SyncStatusText();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Consumer(
      builder: (context, ref, _) {
        ref.watch(syncChangeProvider);
        final sync = ref.read(syncStoreProvider);
        final l10n = AppLocalizations.of(context)!;
        final String label;
        if (sync.syncing) {
          label = l10n.syncing;
        } else if (sync.lastError != null) {
          label = sync.lastError!;
        } else if (sync.userId != null) {
          label = l10n.syncStatusSynced;
        } else {
          label = l10n.syncStatusLocal;
        }
        final muted = scheme.onSurfaceVariant;
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: Row(
            children: [
              Icon(Icons.cloud_outlined, size: 13, color: muted),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(color: muted),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 撤销意图（Ctrl+Z）。
class _UndoIntent extends Intent {
  const _UndoIntent();
}

/// 重做意图（Ctrl+Shift+Z / Ctrl+Y）。
class _RedoIntent extends Intent {
  const _RedoIntent();
}
