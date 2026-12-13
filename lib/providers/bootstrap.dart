import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/update/update_downloader.dart';
import '../api/update/update_manifest_service.dart';
import '../api/update/update_verifier.dart';
import '../data/update/windows_installer.dart';
import '../data/cleanup/cleanup_service.dart';
import '../data/interop/file_interop_service.dart';
import '../utils/result.dart';
import '../data/sync/sync_bundle_repository.dart';
import '../data/repositories/sync_peer_store.dart';
import '../api/supabase/sync_status_store.dart';
import '../data/repositories/tracking_rule_repository.dart';
import '../stores/command_dispatcher.dart';
import '../stores/lan_store.dart';
import '../stores/reminder_store.dart';
import '../stores/sync_store.dart';
import '../stores/tracking_store.dart';
import '../stores/update_store.dart';
import 'data.dart';
import 'engines.dart';
import 'foundation.dart';
import 'infrastructure.dart';
import 'services.dart';
import 'stores.dart';

/// 后台引擎与服务的装配（容器持有唯一实例；生产与测试共用同一张图）。
///
/// 依赖方向：本文件读仓储/基础服务/领域 store 的 provider 直接构造引擎，
/// 释放责任经 `ref.onDispose` 落到容器；页面不再触碰任何装配类。

/// 追踪规则仓储（`TrackingStore` 轮询用）。
final trackingRuleRepositoryProvider = Provider<TrackingRuleRepository>(
  (ref) => TrackingRuleRepository(database: ref.watch(appDatabaseProvider)),
);

/// 同步状态表读写。
final syncStatusStoreProvider = Provider<SyncStatusStore>(
  (ref) => SyncStatusStore(database: ref.watch(appDatabaseProvider)),
);

/// 保留期清理（同步成功后/启动时限频执行）。
final cleanupServiceProvider = Provider<CleanupService>(
  (ref) => CleanupService(database: ref.watch(appDatabaseProvider)),
);

/// 同步包仓库（云同步 / LAN 互通 / 文件导出导入共用）。
final syncBundleRepositoryProvider = Provider<SyncBundleRepository>((ref) {
  return SyncBundleRepository(
    database: ref.watch(appDatabaseProvider),
    activities: ref.watch(activityRepositoryProvider),
    categories: ref.watch(categoryRepositoryProvider),
    timeEntries: ref.watch(timeEntryRepositoryProvider),
    actionLogs: ref.watch(actionLogRepositoryProvider),
    settings: ref.watch(settingsRepositoryProvider),
  );
});

/// 文件互通（`.timetrack.json` 导入导出）。
final fileInteropServiceProvider = Provider<FileInteropService>(
  (ref) => FileInteropService(
    syncBundleRepository: ref.watch(syncBundleRepositoryProvider),
  ),
);

/// 云同步引擎（服务端 backend 可被测试覆盖为 Noop）。
final syncStoreProvider = Provider<SyncStore>((ref) {
  final store = SyncStore(
    backend: ref.watch(syncBackendProvider),
    syncStatus: ref.watch(syncStatusStoreProvider),
    cleanup: ref.watch(cleanupServiceProvider),
    dataRevision: ref.watch(dataRevisionStoreProvider),
  );
  ref.onDispose(store.dispose);
  return store;
});

/// 更新清单服务。
final updateManifestServiceProvider = Provider<UpdateManifestService>(
  (ref) => UpdateManifestService(
    database: ref.watch(appDatabaseProvider),
    currentVersion: ref.watch(currentVersionProvider),
    manifestUrl: ref.watch(updateManifestUrlProvider),
  ),
);

/// 更新验证器（含下载器）。拆成独立 provider 以便注入与释放：
/// `UpdateDownloader` 持有自建 IOClient(HttpClient)，不 close 会泄漏连接池。
final updateVerifierProvider = Provider<UpdateVerifier>((ref) {
  final downloader = UpdateDownloader();
  ref.onDispose(downloader.close);
  return UpdateVerifier(downloader: downloader);
});

/// 应用更新引擎。
final updateStoreProvider = Provider<UpdateStore>((ref) {
  final store = UpdateStore(
    manifestService: ref.watch(updateManifestServiceProvider),
    verifier: ref.watch(updateVerifierProvider),
    windowsInstaller:
        ref.watch(windowsInstallerProvider) ?? _defaultWindowsInstaller(),
    database: ref.watch(appDatabaseProvider),
  );
  ref.onDispose(store.dispose);
  return store;
});

/// Windows 默认安装器占位（目录注入留待阶段 5 挂账；非 Windows 返回 null）。
///
/// **路径来源必须是稳定且可写的位置**：`Directory.current` 是进程工作目录，
/// 会被 IDE/快捷方式/`cd` 改变，甚至可能不可写；`Directory.systemTemp` 会被
/// OS 清理且任何本机用户可写——更新场景下写入这两个位置会导致用户数据丢失
/// 或被替换为篡改内容。
/// 改为从可执行文件位置推导程序目录，数据目录优先用 LOCALAPPDATA。
WindowsInstaller? _defaultWindowsInstaller() {
  if (!Platform.isWindows) return null;
  final exe = Platform.resolvedExecutable;
  final programDir = File(exe).parent.path;
  final localAppData = Platform.environment['LOCALAPPDATA'];
  final dataDir = localAppData != null && localAppData.isNotEmpty
      ? '$localAppData${Platform.pathSeparator}timetrack2'
      : '$programDir${Platform.pathSeparator}data';
  return WindowsInstaller(programDir: programDir, dataDir: dataDir);
}

/// LAN 设备互通引擎（主机手动启动）。
final lanStoreProvider = Provider<LanStore>((ref) {
  final store = LanStore(
    bundleRepository: ref.watch(syncBundleRepositoryProvider),
    peerStore: SyncPeerStore(database: ref.watch(appDatabaseProvider)),
    database: ref.watch(appDatabaseProvider),
    dataRevision: ref.watch(dataRevisionStoreProvider),
    appVersion: ref.watch(currentVersionProvider),
  );
  ref.onDispose(store.dispose);
  return store;
});

/// 前台应用追踪引擎（轮询规则 → 自动切换活动）。
final trackingStoreProvider = Provider<TrackingStore>((ref) {
  final settings = ref.watch(settingsStoreProvider);
  final store = TrackingStore(
    rules: ref.watch(trackingRuleRepositoryProvider),
    timer: ref.watch(domainStoresProvider).timer,
    dataRevision: ref.watch(dataRevisionStoreProvider),
    clock: ref.watch(clockStoreProvider),
    now: ref.watch(nowProvider),
    detector: ref.watch(foregroundDetectorProvider),
    pollInterval: const Duration(seconds: 5),
    trackingEnabled: () =>
        settings.current?.backgroundTrackingEnabled ?? false,
  );
  ref.onDispose(store.dispose);
  return store;
});

/// 命令分发器（铁律 7：UI/快捷键/深链/AI 统一入口）。
final commandDispatcherProvider = Provider<CommandDispatcher>((ref) {
  final domain = ref.watch(domainStoresProvider);
  return CommandDispatcher(
    undo: ref.watch(undoStoreProvider),
    timer: domain.timer,
    sync: ref.watch(syncStoreProvider),
    update: ref.watch(updateStoreProvider),
    category: domain.category,
    activity: domain.activity,
    tracking: ref.watch(trackingStoreProvider),
    activities: ref.watch(activityRepositoryProvider),
    fileInterop: ref.watch(fileInteropServiceProvider),
    database: ref.watch(appDatabaseProvider),
    dataRevision: ref.watch(dataRevisionStoreProvider),
    now: ref.watch(nowProvider),
  );
});

/// 提醒引擎（依赖指令通道，「停止」经 stop 指令分发）。
final reminderStoreProvider = Provider<ReminderStore>((ref) {
  final activityRepository = ref.watch(activityRepositoryProvider);
  final store = ReminderStore(
    clock: ref.watch(clockStoreProvider),
    settings: ref.watch(settingsStoreProvider),
    timer: ref.watch(domainStoresProvider).timer,
    isUnassignedActivity: activityRepository.activityIdIsUnassigned,
    dispatch: ref.watch(commandDispatcherProvider).dispatch,
    now: ref.watch(nowProvider),
  );
  ref.onDispose(store.dispose);
  return store;
});

/// 启动编排（seed → 跨日滚转/归一化 → 三 store 加载 → 静默更新/清理）。
///
/// 启动编排（seed/rollover/normalize/reload + 静默更新检查）；`main` 等待本 provider 完成后再挂载 UI，失败仍走
/// 现有启动错误页。`runStartupChecks = false` 时跳过网络/清理（测试）。
final startupProvider = FutureProvider<void>((ref) async {
  // **所有依赖在首个 await 之前一次性取定**：
  // 1) await 之后再 `ref.watch` 有风险——provider 在此期间被 dispose/
  //    invalidate（数据库或仓储变化）会抛异常；
  // 2) 在 FutureProvider 内 watch 各 store 会建立依赖，任一 store 重建都会让
  //    整段启动编排重跑——seedActivities / rollover / normalize 等有写入
  //    副作用的步骤会被重复执行。
  final activities = ref.watch(activityRepositoryProvider);
  final entries = ref.watch(timeEntryRepositoryProvider);
  final domain = ref.watch(domainStoresProvider);
  final runChecks = ref.watch(runStartupChecksProvider);
  final updateStore = runChecks ? ref.watch(updateStoreProvider) : null;
  final syncStore = runChecks ? ref.watch(syncStoreProvider) : null;

  await activities.seedActivities();
  await entries.rolloverRunningEntriesIfNeeded();
  await entries.normalizeStoredCrossDayEntries();
  await domain.category.reload();
  await domain.settings.reload();
  await domain.timer.refresh();
  if (!runChecks || updateStore == null || syncStore == null) return;
  unawaited(
    updateStore.check().catchError(
          (Object _) => const AppFailure<UpdateCheckResult>('启动更新检查失败'),
        ),
  );
  unawaited(
    syncStore.runCleanupIfDue().catchError(
          (Object _) => const AppFailure<void>('启动清理失败'),
        ),
  );
});




