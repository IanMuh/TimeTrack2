/// LAN 设备互通编排 store（批次 4 设置页设备互通分区）。
///
/// 职责（薄编排——协议/绑定/配对码语义在 api/lan 层）：
/// - **主机**：手动启动/停止（不变式 10：无任何自动开启路径）+ 绑定端口
///   展示 + 配对码生成（单次使用、TTL 见 LanSyncServer）；
/// - **客户端**：配对（health → pair → 自动同步一次）+ 手动同步 + 当前
///   lanClient 对端展示；
/// - 状态字段驱动 UI（运行中/端口/配对码/最近错误/进行中标志）。
///
/// 实例管理：LanSyncServer/LanSyncClient 的 deviceId 为构造期 final 注入，
/// 而设备 id 是惰性生成（app_metadata）——首次操作时以真实 id 重建实例
///（两者均无跨操作可变状态，重建无副作用）。
library;

import 'package:uuid/uuid.dart';

import '../api/lan/lan_sync_client.dart';
import '../api/lan/lan_sync_server.dart';
import '../constants/app_constants.dart';
import '../constants/storage_keys.dart' show AppMetadataKeys;
import '../data/database/app_database.dart' hide ProfileSettings;
import '../data/repositories/sync_peer_store.dart';
import '../data/sync/sync_bundle_repository.dart';
import '../utils/result.dart';
import 'data_revision.dart';

class LanStore {
  /// 状态变更回调（唯一订阅槽，由 provider 挂载）。
  void Function()? onChanged;
  LanStore({
    required this.bundleRepository,
    required this.peerStore,
    required this.database,
    required this.dataRevision,
    this.appVersion = '0.1.0',
    this.deviceName = 'TimeTrack',
  });

  final SyncBundleRepository bundleRepository;
  final SyncPeerStore peerStore;
  final AppDatabase database;
  final DataRevision dataRevision;
  final String appVersion;
  final String deviceName;

  LanSyncServer? _server;
  LanSyncClient? _client;
  String? _deviceId;

  String? _pairingCode;
  int? _hostPort;
  bool _hostBusy = false;
  bool _clientBusy = false;
  bool _disposed = false;
  String? _lastError;
  SyncPeer? _clientPeer;

  /// 对端读取失败文案（用于区分"本方法写入的错误"与 sync/pair 的错误）。
  static const _peerReadErrorMessage = '读取 LAN 配对信息失败';

  /// 当前主机实例（null = 从未启动过）。
  LanSyncServer? get server => _server;

  bool get hostRunning => _server?.isRunning ?? false;

  /// 绑定端口（运行中可用）。
  int? get hostPort => _hostPort;

  /// 最近一次生成的配对码（单次使用；主机停止后清空）。
  String? get pairingCode => _pairingCode;

  bool get hostBusy => _hostBusy;

  bool get clientBusy => _clientBusy;

  String? get lastError => _lastError;

  /// 当前已配对的 lanClient 对端（null = 未配对）。
  SyncPeer? get clientPeer => _clientPeer;

  /// 重载客户端对端状态（设置页进入时调用）。
  Future<void> reloadPeer() async {
    if (_disposed) return;
    final result = await peerStore.currentLanClientPeer();
    if (_disposed) return;
    if (result.isSuccess) {
      _clientPeer = result.requireValue();
      // **只清本方法写入的错误**（保留 syncClient/pairClient 的失败提示）。
      if (_lastError == _peerReadErrorMessage) _lastError = null;
      onChanged?.call();
      return;
    }
    // **失败不再静默（r 修复）**：原先忽略失败——设置页会显示"未配对"而
    // 实际是读取失败，难以排查。落 _lastError 并通知。
    // 注：不清 _clientPeer（保留内存中的旧对端；若 DB 已清空而后续同步失败，
    // 由 syncClient 的失败提示覆盖，不在此处假设"应该为空"）。
    _lastError = _peerReadErrorMessage;
    onChanged?.call();
  }

  /// 读取/生成设备标识（app_metadata.device_id；与 CommandDispatcher 同一
  /// 模式——清除数据保留该键，跨清除稳定）。
  ///
  /// **并发安全（r 修复）**：原实现是 select-then-insert 竞态——首次并发
  /// 调用（如 startHost 与 export 同时触发）都查不到行、各自生成 UUID，
  /// 后写覆盖先写，导致内存使用的 id 与库中最终值不一致（LAN 配对/条目
  /// device_id 分叉）。改为复用同一个在途 Future + 事务内 select/insert。
  Future<String> _requireDeviceId() {
    final existing = _deviceId;
    if (existing != null) return Future.value(existing);
    return _deviceIdFuture ??= _loadOrCreateDeviceId();
  }

  Future<String>? _deviceIdFuture;

  Future<String> _loadOrCreateDeviceId() async {
    try {
      return await database.transaction(() async {
        final query = database.select(database.appMetadata)
          ..where((t) => t.key.equals(AppMetadataKeys.deviceId));
        final row = await query.getSingleOrNull();
        if (row != null) {
          _deviceId = row.value;
          return row.value;
        }
        final id = const Uuid().v4();
        await database.into(database.appMetadata).insertOnConflictUpdate(
              AppMetadataCompanion.insert(
                key: AppMetadataKeys.deviceId,
                value: id,
              ),
            );
        _deviceId = id;
        return id;
      });
    } finally {
      // 无论成功失败都释放：下次调用重新尝试（失败不应永久缓存）。
      _deviceIdFuture = null;
    }
  }

  /// 以真实设备 id 确保主机实例存在（首次启动时重建——构造期无 id 可注入）。
  Future<LanSyncServer> _requireServer() async {
    final deviceId = await _requireDeviceId();
    final existing = _server;
    if (existing != null && existing.sourceDeviceId == deviceId) {
      return existing;
    }
    final created = LanSyncServer(
      bundleRepository: bundleRepository,
      peerStore: peerStore,
      sourceDeviceId: deviceId,
      appVersion: appVersion,
    );
    _server = created;
    return created;
  }

  /// 以真实设备 id 确保客户端实例存在。
  Future<LanSyncClient> _requireClient() async {
    final deviceId = await _requireDeviceId();
    final existing = _client;
    if (existing != null && existing.deviceId == deviceId) {
      return existing;
    }
    final created = LanSyncClient(
      bundleRepository: bundleRepository,
      peerStore: peerStore,
      deviceId: deviceId,
      deviceName: deviceName,
    );
    _client = created;
    return created;
  }

  /// 手动启动主机（不变式 10）。
  Future<void> startHost() async {
    if (_disposed || _hostBusy || hostRunning) return;
    _hostBusy = true;
    _lastError = null;
    onChanged?.call();
    try {
      final server = await _requireServer();
      if (_disposed) return;
      final result = await server.start();
      // **dispose 早于 start 完成：主动关闭已绑定的监听（r 修复）**。
      // 否则 dispose 里看到 isRunning==false 不会停止，随后这里直接 return，
      // 已成功绑定的 HttpServer 永远不会被关闭（进程内残留监听 + 端口占用）。
      if (_disposed) {
        await server.stop();
        return;
      }
      if (result case AppFailure<int> failure) {
        _lastError = failure.message;
        onChanged?.call();
        return;
      }
      final port = result.requireValue();
      // 配对码与设备身份绑定：本机 id 作为生成入参（冒用防护语义在 server 层）。
      _pairingCode = server.generatePairingCode(deviceId: server.sourceDeviceId);
      _hostPort = port;
      onChanged?.call();
    } catch (e) {
      // 契约外异常（_requireServer 的 DB 读取、server.start 内部错误）：
      // 必须落 _lastError，否则 UI 只看到 busy 结束而没有任何错误提示。
      _lastError = '启动主机失败：${e.runtimeType}';
      if (!_disposed) onChanged?.call();
    } finally {
      _hostBusy = false;
      if (!_disposed) onChanged?.call();
    }
  }

  /// 停止主机（清配对码与端口）。
  Future<void> stopHost() async {
    if (_disposed || _hostBusy) return;
    _hostBusy = true;
    onChanged?.call();
    try {
      await _server?.stop();
    } catch (e) {
      // stop 抛错不影响本地状态清理（server 已不可用，配对码/端口必须失效）。
      _lastError = '停止主机失败：${e.runtimeType}';
    } finally {
      // **状态清理放 finally（r 修复）**：异常路径同样要清 _pairingCode/
      // _hostPort，否则 UI 会继续展示已失效的配对码与端口。
      _pairingCode = null;
      _hostPort = null;
      _hostBusy = false;
      if (!_disposed) onChanged?.call();
    }
  }

  /// 客户端配对：`host[:port]` + 6 位配对码 → 健康检查 + 配对 + 自动同步。
  Future<void> pairClient({required String host, required String code}) async {
    if (_disposed || _clientBusy) return;
    _clientBusy = true;
    _lastError = null;
    onChanged?.call();
    try {
      final client = await _requireClient();
      if (_disposed) return;
      // host 可带 :port（默认端口见 AppConstants）。
      String hostPart = host.trim();
      var port = AppConstants.lanDefaultPort;
      final colon = hostPart.lastIndexOf(':');
      if (colon > 0 && colon < hostPart.length - 1) {
        final parsed = int.tryParse(hostPart.substring(colon + 1));
        if (parsed != null && parsed > 0 && parsed < 65536) {
          port = parsed;
          hostPart = hostPart.substring(0, colon);
        }
      }
      final result = await client.pair(
        host: hostPart,
        port: port,
        pairingCode: code.trim(),
      );
      if (_disposed) return;
      if (result case AppFailure<SyncPeer> failure) {
        _lastError = failure.message;
        onChanged?.call();
        return;
      }
      _clientPeer = result.requireValue();
      dataRevision.bump(); // LAN 同步后数据可能变化
      onChanged?.call();
    } finally {
      _clientBusy = false;
      if (!_disposed) onChanged?.call();
    }
  }

  /// 客户端手动同步一次。
  Future<void> syncClient() async {
    if (_disposed || _clientBusy) return;
    // **置忙必须在首个 await 之前（重入保护）**：下面的 reloadPeer 是 await，
    // 若在它之后才置忙，两次并发 syncClient（用户连点 / UI 与指令通道同时
    // 触发）都会通过守卫 → 各自 reloadPeer → 各自 syncNow（重复传输 +
    // LWW 冲突 + dataRevision 双 bump）。
    _clientBusy = true;
    _lastError = null;
    onChanged?.call();
    try {
      // **内存态为空时先回读 DB（r 修复）**：`_clientPeer` 是内存快照，store
      // 新建后（App 重启/设置页未先调 reloadPeer/reloadPeer 静默失败）即使 DB
      // 里已有 lanClient 对端也会误报"尚未配对"。
      if (_clientPeer == null) {
        await reloadPeer();
        if (_disposed) return;
      }
      if (_clientPeer == null) {
        // reloadPeer 已落的"读取失败"文案优先保留（真正原因不是"未配对"）。
        _lastError ??= '尚未配对 LAN 主机';
        onChanged?.call();
        return;
      }
      final client = await _requireClient();
      if (_disposed) return;
      final result = await client.syncNow();
      if (_disposed) return;
      if (result case AppFailure failure) {
        _lastError = failure.message;
        onChanged?.call();
        return;
      }
      dataRevision.bump();
      onChanged?.call();
    } finally {
      _clientBusy = false;
      if (!_disposed) onChanged?.call();
    }
  }

  void dispose() {
    _disposed = true;
    final running = _server;
    if (running != null && running.isRunning) {
      // fire-and-forget：dispose 不能 async，尽力停止监听。
      running.stop().catchError((Object e) {});
    }
  }
}





