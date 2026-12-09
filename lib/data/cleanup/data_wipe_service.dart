/// 数据全清服务（批次 4 设置页"清除全部数据"，契约 §4.5 备份与导出分区）。
///
/// 语义（危险操作，UI 层负责强制备份提示——本层不做交互决策）：
/// - **物理删除全部 6 张业务表行**（含未删行与墓碑）：activities /
///   time_entries / activity_categories / activity_category_links /
///   tracking_rules / action_logs；
/// - **重置配置**：profile_settings 单例行删除（下次读取回退默认值）；
/// - **保留设备标识**：`app_metadata.device_id` 是本机身份（非用户数据，
///   清除后重新生成会让云端出现"新设备"，破坏同步游标连续性）；
/// - **同步对端清除**：sync_peers（LAN 配对关系随数据一并作废）；
/// - 单事务执行：任一步失败整体回滚（不清一半）。
///
/// **本操作只清本地，不删除云端数据**（2026-12 语义确认）。由此产生两个必须
/// 处理的后果，否则"清除"会被下一次同步撤销：
/// 1. **不复位同步游标**：游标推进到清除时刻（含各 userId 分区），下次同步
///    只拉取清除之后远端新增的行——远端旧行（只是本地删掉，云端仍在）不会
///    被全量回灌。反之若删除游标，`syncNow` 会判定"从未同步"走全量拉取，
///    把云端整库（含 profile_settings 单例）原样写回，等于撤销清除。
/// 2. **墓碑物理删除不破坏"删除永远赢"的代价**：未推送的删除确实随墓碑一并
///    消失、不会传播到远端。这是"只清本地"语义的固有取舍——由游标推进兜住
///    "删除被撤销"这一更严重后果，产品文案须提示用户本操作不清理云端。
///
/// 游标推进**只前进不后退**：已有游标更晚时保持原值（多设备时钟偏差下不得
/// 把游标拉回，否则会重放开增量窗口）。
///
/// 清除后由编排层（设置页）驱动各 store reload + dataRevision bump。
library;

import 'package:drift/drift.dart' show Value;

import '../database/app_database.dart' hide ProfileSettings;
import '../repositories/repository_mappings.dart';
import '../../utils/result.dart';
import '../../constants/storage_keys.dart' show AppMetadataKeys;

class DataWipeService with RepositoryMappings {
  DataWipeService({required this.database, this.now});

  final AppDatabase database;

  /// 时钟注入（测试固定时间用；null 取系统时钟）。
  final DateTime Function()? now;

  DateTime _clock() => (now ?? DateTime.now)();

  /// 同步游标/目标键的前缀集合（含 `lastSyncAt:<userId>` 分区形态）。
  static bool _isSyncCursorKey(String key) =>
      key == AppMetadataKeys.lastSyncAt ||
      key.startsWith('${AppMetadataKeys.lastSyncAt}:');

  static bool _isSyncTargetKey(String key) =>
      key == AppMetadataKeys.lastSyncTarget ||
      key.startsWith('${AppMetadataKeys.lastSyncTarget}:');

  /// 执行全清，返回删除的总行数（展示用）。
  Future<AppResult<int>> wipeAll() async {
    try {
      var deleted = 0;
      // 游标高水位取"清除时刻"：本地数据全空，语义上等于"我已处理到此刻"。
      final cursor = utcString(_clock());
      await database.transaction(() async {
        // 先读 app_metadata：识别需要保留/推进的同步状态键。
        final metaRows = await database.select(database.appMetadata).get();

        // 6 张业务表全删（物理）。
        deleted += await database.delete(database.timeEntries).go();
        deleted += await database.delete(database.activityCategoryLinks).go();
        deleted += await database.delete(database.activityCategories).go();
        deleted += await database.delete(database.trackingRules).go();
        deleted += await database.delete(database.actionLogs).go();
        deleted += await database.delete(database.activities).go();
        // 配置重置 + 对端清除。
        deleted += await database.delete(database.profileSettings).go();
        deleted += await database.delete(database.syncPeers).go();

        // app_metadata：**显式白名单**（而非"除 device_id 全删"）。
        //
        // 黑名单式"只保留 device_id"会把用户偏好一并清掉——`close_to_tray_mode`
        // （关窗托盘模式）、`ignored_update_version`、`last_checked_manifest_version`、
        // `deleted_retention_days` 都不是业务数据，清掉属意外行为；而且今后新增
        // 任何键（含未来的凭证类键）都会被静默删除。改为按语义分三类处理：
        //  - 保留：设备标识 + 用户偏好（非业务数据）；
        //  - 推进：同步游标（防下次同步全量回灌，见类文档）；
        //  - 保留：同步目标（反映最近成功同步去向）；
        //  - 清除：清理水位（数据已空，水位无意义）。
        const keepKeys = {
          AppMetadataKeys.deviceId,
          AppMetadataKeys.closeToTrayMode,
          AppMetadataKeys.ignoredUpdateVersion,
          AppMetadataKeys.lastCheckedManifestVersion,
          AppMetadataKeys.deletedRetentionDays,
        };
        for (final row in metaRows) {
          if (keepKeys.contains(row.key)) continue;
          if (_isSyncCursorKey(row.key)) {
            // 只前进不后退：已有游标更晚时保留原值。
            final existing = DateTime.tryParse(row.value);
            if (existing != null && existing.isUtc && existing.isAfter(_clock())) {
              continue;
            }
            await (database.update(database.appMetadata)
                  ..where((t) => t.key.equals(row.key)))
                .write(AppMetadataCompanion(value: Value(cursor)));
            continue;
          }
          if (_isSyncTargetKey(row.key)) {
            // 目标（supabase/lan）保留：反映最近一次成功同步去向。
            continue;
          }
          deleted += await (database.delete(database.appMetadata)
                ..where((t) => t.key.equals(row.key)))
              .go();
        }
        // 游标键若一条都不存在（从未同步），补写全局游标——否则 next sync
        // 仍会判定"从未同步"走全量拉取。
        if (!metaRows.any((r) => _isSyncCursorKey(r.key))) {
          await database.into(database.appMetadata).insertOnConflictUpdate(
            AppMetadataCompanion.insert(
              key: AppMetadataKeys.lastSyncAt,
              value: cursor,
            ),
          );
        }
      });
      return AppSuccess(deleted);
    } catch (e) {
      return AppFailure('清除数据失败：$e');
    }
  }
}
