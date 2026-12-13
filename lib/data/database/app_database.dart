/// drift 单一 schema（阶段 1 建齐业务表 + 阶段 2 追加配置/同步元数据表）。
///
/// 设计要点（计划与不变式）：
/// - 时间一律 **UTC ISO8601 字符串**存储（`text()` 列；Dart 侧由仓储层
///   `viewmodels` 的 readDateTime + `toUtc().toIso8601String()` 转换），
///   字典序 = 时间序，与同步协议/文件互通格式一致；
/// - 软删统一 `deleted_at`（可空）替代布尔位，删除永远赢——**软删不变式
///   仅适用于业务表**（activities/activity_categories/activity_category_links/
///   time_entries/action_logs/tracking_rules）；app_metadata/sync_peers/
///   profile_settings 为配置/同步元数据表，无 deleted_at、不参与软删同步；
/// - 部分索引只索引未删行（`deleted_at is null`）；
/// - FK 不设 ON DELETE CASCADE：删除是 UPDATE（软删），物理级联会破坏
///   "删除永远赢"——递归级联在仓储层事务内手动完成（含分类层级）。
///
/// 注：drift 2.34 的列级 `TypeConverter.map` 在 analyzer 层无法把 `TextColumn`
/// 直接标注为 `Column<DateTime>`（返回类型仍是存储类型），且可空列有类型
/// 边界限制——故时间列用 `text()` 存 ISO8601，转换收敛在仓储层（单一转换点）。
library;

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
part 'app_database.g.dart';

/// 数据类：活动（事项）。
@DataClassName('ActivityRow')
class Activities extends Table {
  TextColumn get id => text()();
  TextColumn get userId => text().nullable()();
  TextColumn get name => text()();
  IntColumn get color => integer()();
  BoolColumn get isFavorite => boolean().withDefault(const Constant(true))();
  TextColumn get updatedAt => text()();
  TextColumn get deletedAt => text().nullable()();
  BoolColumn get isUnassigned => boolean().withDefault(const Constant(false))();
  BoolColumn get isOneOff => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// 数据类：时间条目。
@DataClassName('TimeEntryRow')
class TimeEntries extends Table {
  TextColumn get id => text()();
  TextColumn get userId => text().nullable()();
  TextColumn get activityId => text().references(Activities, #id)();
  TextColumn get activityName => text().withDefault(const Constant(''))();
  IntColumn get activityColor => integer().nullable()();
  TextColumn get startAt => text()();
  TextColumn get endAt => text().nullable()();
  TextColumn get note => text().withDefault(const Constant(''))();
  TextColumn get deviceId => text()();
  TextColumn get updatedAt => text()();
  TextColumn get deletedAt => text().nullable()();
  /// 自动生成标记（后台前台检测自动记录 vs 手动计时）：统计排除/批量清理/
  /// 防误编辑的判定依据；随行 LWW 同步（并入 time_entries 行）。
  BoolColumn get isAuto => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// 数据类：后台自动记录映射规则（进程/窗口标题模式 → 活动）。
///
/// - `sync_enabled`：**per-rule 同步开关**——true 的规则参与云同步（schema.sql
///   tracking_rules 表 + RLS + 引擎行级过滤），false 仅存本地（不进远端、
///   不被远端覆盖）；
/// - 软删统一 `deleted_at`（LWW 删除永远赢）；`user_id` 归属（同步表模式与
///   5 张业务表一致）。
@DataClassName('TrackingRuleRow')
@TableIndex(name: 'idx_tracking_rules_sync', columns: {#userId, #updatedAt})
@TableIndex(name: 'idx_tracking_rules_activity', columns: {#activityId})
class TrackingRules extends Table {
  TextColumn get id => text()();
  TextColumn get userId => text().nullable()();
  /// 匹配模式（进程名如 `chrome.exe` / 窗口标题模式）。
  TextColumn get pattern => text()();
  /// 匹配类型（process/title，存储值见 TrackingRuleMatchKind.storageValue）。
  TextColumn get matchKind => text()();
  /// 映射到的活动 id（必填：规则匹配到活动是映射的落点，无匹配活动的规则
  /// 无意义）。
  TextColumn get activityId => text().references(Activities, #id)();
  BoolColumn get syncEnabled => boolean().withDefault(const Constant(true))();
  /// 规则启停（批次 4 schema v3）：false = 规则保留但不参与匹配（区别于
  /// 软删——软删是删除语义，启停是临时停用）；随行 LWW 同步。
  BoolColumn get enabled => boolean().withDefault(const Constant(true))();
  TextColumn get updatedAt => text()();
  TextColumn get deletedAt => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 数据类：活动分类（parentId 自引用层级）。
@DataClassName('ActivityCategoryRow')
class ActivityCategories extends Table {
  TextColumn get id => text()();
  TextColumn get userId => text().nullable()();
  TextColumn get name => text()();
  IntColumn get color => integer()();
  TextColumn get updatedAt => text()();
  TextColumn get deletedAt => text().nullable()();
  TextColumn get parentId =>
      text().nullable().references(ActivityCategories, #id)();

  @override
  Set<Column> get primaryKey => {id};
}

/// 数据类：活动-分类关联。
@DataClassName('ActivityCategoryLinkRow')
class ActivityCategoryLinks extends Table {
  TextColumn get id => text()();
  TextColumn get userId => text().nullable()();
  TextColumn get activityId => text().references(Activities, #id)();
  TextColumn get categoryId =>
      text().references(ActivityCategories, #id)();
  BoolColumn get isPrimary =>
      boolean().withDefault(const Constant(false))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  TextColumn get updatedAt => text()();
  TextColumn get deletedAt => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 数据类：配置文件（单例，id 恒为 1）。
@DataClassName('ProfileSettingsRow')
class ProfileSettings extends Table {
  IntColumn get id => integer().withDefault(const Constant(1))();
  TextColumn get userId => text().nullable()();
  IntColumn get reminderMinutes =>
      integer().withDefault(const Constant(45))();
  IntColumn get reminderIntervalMinutes =>
      integer().withDefault(const Constant(10))();
  TextColumn get reminderMethod =>
      text().withDefault(const Constant('dialog'))();
  IntColumn get reminderTimeOfDayMinutes =>
      integer().withDefault(const Constant(540))();
  IntColumn get mergeNeighborThresholdMinutes =>
      integer().withDefault(const Constant(1))();
  // ---- 批次 4（schema v3）通用偏好列 ----
  /// 主题模式（ThemeModeSetting.storageValue：light/dark/system，默认浅色）。
  TextColumn get themeMode =>
      text().withDefault(const Constant('light'))();
  /// 每周起始日（ISO：1=周一 … 7=周日，默认周一）。
  IntColumn get weekStartDay => integer().withDefault(const Constant(1))();
  /// 24 小时制（默认 true）。
  BoolColumn get use24HourFormat =>
      boolean().withDefault(const Constant(true))();
  /// 默认记录时长（分钟，临时活动等快捷启动默认时长）。
  IntColumn get defaultRecordMinutes =>
      integer().withDefault(const Constant(25))();
  /// 快速提醒开关（触发时刻提醒开始记录）。
  BoolColumn get quickReminderEnabled =>
      boolean().withDefault(const Constant(true))();
  /// 后台自动记录总开关（默认关——用户显式开启）。
  BoolColumn get backgroundTrackingEnabled =>
      boolean().withDefault(const Constant(false))();
  // ---- schema v5：今日页常驻指标 ----
  /// 今日页常驻指标配置（JSON 数组 `[{kind, targetId?}]`，见 `PinnedMetric`）。
  /// 用户显式配置、不随筛选联动；空数组时前端兜底显示「活动数」。
  TextColumn get pinnedMetrics => text().withDefault(const Constant('[]'))();
  TextColumn get timezone => text()();
  TextColumn get updatedAt => text()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 数据类：操作日志。
@DataClassName('ActionLogRow')
class ActionLogs extends Table {
  TextColumn get id => text()();
  TextColumn get userId => text().nullable()();
  TextColumn get actionType => text()();
  TextColumn get activityId => text().nullable()();
  TextColumn get entryId => text().nullable()();
  TextColumn get message => text().withDefault(const Constant(''))();
  TextColumn get occurredAt => text()();
  TextColumn get deviceId => text()();
  TextColumn get updatedAt => text()();
  TextColumn get deletedAt => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 数据类：应用元数据（key-value；承载 device_id/同步游标/忽略版本等）。
@DataClassName('AppMetadataRow')
class AppMetadata extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

/// 数据类：同步对端（LAN/云）。
///
/// **已知风险（挂起，见待办）**：`token` 以明文 TEXT 落库。SQLite 文件可被
/// 备份导出（文件互通/调试工具）——LAN 配对 token 属短生命周期、仅同网段
/// 可用的凭证，风险等级低于云 JWT；但导出 `.timetrack.json` 时应确保不含
/// 此表（当前导出用 SyncBundle，只含 6 张业务表，已隔离）。
/// 彻底修复需 `flutter_secure_storage`（二期依赖，阶段 0 已锁定不含它），
/// 故本阶段不改表结构，改由导出路径隔离 + 此文档声明风险。
@DataClassName('SyncPeerRow')
class SyncPeers extends Table {
  TextColumn get id => text()();
  TextColumn get kind => text()();
  TextColumn get displayName => text()();
  TextColumn get baseUrl => text().nullable()();
  TextColumn get token => text()();
  TextColumn get updatedAt => text()();

  @override
  Set<Column> get primaryKey => {id};
}

@DriftDatabase(
  tables: [
    Activities,
    TimeEntries,
    ActivityCategories,
    ActivityCategoryLinks,
    ProfileSettings,
    ActionLogs,
    AppMetadata,
    SyncPeers,
    TrackingRules,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  /// 打开平台数据库（drift_flutter 自动处理 Windows/Android 原生初始化）。
  factory AppDatabase.open() => AppDatabase(driftDatabase(name: 'timetrack'));

  @override
  int get schemaVersion => 5;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        beforeOpen: (details) async {
          // 外键约束（软删体系下无 CASCADE，靠仓储事务内手动级联）。
          await customStatement('PRAGMA foreign_keys = ON');
          // 性能/可靠 PRAGMA：失败不阻塞启动（老项目语义）。
          await _tryPragma('PRAGMA journal_mode = WAL');
          await _tryPragma('PRAGMA synchronous = NORMAL');
          await _tryPragma('PRAGMA cache_size = -10000');
          await _tryPragma('PRAGMA temp_store = MEMORY');
          // 无条件补齐部分索引：beforeOpen 在 onCreate 之后执行（表已建），
          // `IF NOT EXISTS` 幂等，新建/已有库均生效，防索引与 schema 漂移。
          await _ensureIndexes();
        },
        onCreate: (m) async {
          await m.createAll();
        },
        onUpgrade: (m, from, to) async {
          // 模块 2c'：TimeEntries 加 is_auto 列 + 新增 tracking_rules 表。
          if (from < 2) {
            // 不用 drift 的 addColumn：其对带 CHECK 约束/默认值的列生成的
            // `ADD COLUMN ... CHECK (...)` 会被 SQLite 拒绝（ADD COLUMN 禁止
            // CHECK 约束），列静默不生效（旧行读取 is_auto 为 NULL 崩溃）。
            // 手工 ALTER（经本类 customStatement——迁移回调内可用，之前失败
            // 是夹具没设 user_version、迁移未触发所致）省略 CHECK（bool 亲和
            // 类型 0/1，drift 写入恒 0/1；CHECK 仅为生成层的保险约束，缺失
            // 不影响读写正确性）。
            await customStatement(
              'ALTER TABLE time_entries ADD COLUMN is_auto '
              'BOOLEAN NOT NULL DEFAULT false',
            );
            await m.createTable(trackingRules);
            // 迁移路径：tracking_rules 索引由 beforeOpen 的 [_ensureIndexes]
            // 无条件补齐（@TableIndex 仅 onCreate 的 createAll 建，m.createTable
            // 不建），此处不重复。
          }
          // 批次 4（schema v3）：ProfileSettings 通用偏好 6 列 +
          // TrackingRules 启停列。沿用 is_auto 的手工 ALTER 经验（模块 2c'：
          // drift addColumn 对带默认值/约束的列可能生成 SQLite 拒绝的 DDL，
          // 手工 ALTER 省略 CHECK 不影响读写正确性）。
          if (from < 3) {
            // **统一走幂等加列（r 修复）**：v4/v5 分支已用 pragma_table_info
            // 做存在性检查，v3 这 6 条没做——一旦该分支在"列已加、schemaVersion
            // 未提交"或用户手工修库/回滚后重跑，就会 `duplicate column name`
            // 抛错导致 beforeOpen 中断、**应用启动失败**。
            for (final (column, ddl) in const [
              ('theme_mode', "TEXT NOT NULL DEFAULT 'light'"),
              ('week_start_day', 'INTEGER NOT NULL DEFAULT 1'),
              ('use_24_hour_format', 'BOOLEAN NOT NULL DEFAULT 1'),
              ('default_record_minutes', 'INTEGER NOT NULL DEFAULT 25'),
              ('quick_reminder_enabled', 'BOOLEAN NOT NULL DEFAULT 1'),
              (
                'background_tracking_enabled',
                'BOOLEAN NOT NULL DEFAULT 0',
              ),
            ]) {
              await _addColumnIfMissing(
                table: 'profile_settings',
                column: column,
                ddl: ddl,
              );
            }
            // tracking_rules.enabled：v1 升级路径（from < 2）的
            // m.createTable 已按最新表定义建表（含 enabled），仅 v2 存量库
            // 需要补列——检查列存在性幂等执行（防 duplicate column）。
            await _addColumnIfMissing(
              table: 'tracking_rules',
              column: 'enabled',
              ddl: 'BOOLEAN NOT NULL DEFAULT 1',
            );
          }
          // 批次 4 修复（schema v4）：v3 迁移把 `use24HourFormat` 的列名手写成
          // `use_24_hour_format`，而 drift 生成的列名按驼峰拆分为
          // `use24_hour_format`——升级到 v3 的库因此**每次 SettingsStore.save
          // 都抛 "table profile_settings has no column named use24_hour_format"**，
          // 设置页（含暗色模式）的修改全部静默失败、profile_settings 连行都写
          // 不进去。v4 原地改名修复（保留旧列值），列名已正确的库幂等跳过。
          if (from < 4) {
            final legacyColumn = await customSelect(
              "SELECT 1 FROM pragma_table_info('profile_settings') "
              "WHERE name = 'use_24_hour_format'",
            ).get();
            final fixedColumn = await customSelect(
              "SELECT 1 FROM pragma_table_info('profile_settings') "
              "WHERE name = 'use24_hour_format'",
            ).get();
            if (legacyColumn.isNotEmpty && fixedColumn.isEmpty) {
              await customStatement(
                'ALTER TABLE profile_settings RENAME COLUMN '
                'use_24_hour_format TO use24_hour_format',
              );
            }
          }
          // schema v5：今日页常驻指标列。列名含下划线（drift 驼峰拆分规则
          // 为 pinned_metrics），与手写 DDL 一致；幂等检查防旧库重复升级。
          if (from < 5) {
            final hasPinned = await customSelect(
              "SELECT 1 FROM pragma_table_info('profile_settings') "
              "WHERE name = 'pinned_metrics'",
            ).get();
            if (hasPinned.isEmpty) {
              await customStatement(
                "ALTER TABLE profile_settings ADD COLUMN pinned_metrics "
                "TEXT NOT NULL DEFAULT '[]'",
              );
            }
          }
        },
      );

  /// 幂等加列：列已存在则跳过（防 `duplicate column name` 中断迁移、
  /// 导致 beforeOpen 抛错进而应用启动失败）。
  Future<void> _addColumnIfMissing({
    required String table,
    required String column,
    required String ddl,
  }) async {
    final exists = await customSelect(
      'SELECT 1 FROM pragma_table_info(?) WHERE name = ?',
      variables: [Variable(table), Variable(column)],
    ).get();
    if (exists.isEmpty) {
      await customStatement('ALTER TABLE $table ADD COLUMN $column $ddl');
    }
  }

  /// 执行 PRAGMA；失败静默忽略（部分 SQLite 构建不支持个别参数）。
  Future<void> _tryPragma(String statement) async {
    try {
      await customStatement(statement);
    } on Exception {
      // WAL/synchronous 等仅调优性能，不支持时保持默认即可。
    }
  }

  /// 确保索引就绪：部分索引只索引未删行（老项目性能索引思路）+ parent_id
  /// 全量索引（递归 CTE 需穿透已删节点，不能用部分索引）。
  Future<void> _ensureIndexes() async {
    // 部分索引以业务列开头（部分索引谓词已限定 deleted_at IS NULL，
    // 首列不再放 deleted_at——恒为常量属冗余开销）。
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_time_entries_active_start '
      'ON time_entries (start_at) WHERE deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_time_entries_active_end '
      'ON time_entries (end_at) WHERE deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_time_entries_running_active '
      'ON time_entries (start_at) WHERE end_at IS NULL AND deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_time_entries_activity_active '
      'ON time_entries (activity_id, start_at) WHERE deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_activities_active_sort '
      'ON activities (is_favorite, name) WHERE deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_activity_category_links_active_sort '
      'ON activity_category_links (activity_id, is_primary, sort_order) '
      'WHERE deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_activity_category_links_category_active '
      'ON activity_category_links (category_id) WHERE deleted_at IS NULL',
    );
    // 分类 parent_id 普通索引（递归 CTE 需穿透已删节点，不能用部分索引）。
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_activity_categories_parent '
      'ON activity_categories (parent_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_action_logs_active_occurred '
      'ON action_logs (occurred_at) WHERE deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_action_logs_activity_active '
      'ON action_logs (activity_id, occurred_at) WHERE deleted_at IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_action_logs_entry_active '
      'ON action_logs (entry_id, occurred_at) WHERE deleted_at IS NULL',
    );
    // tracking_rules 同步索引（每次打开无条件补齐）：@TableIndex 仅在 onCreate
    // 的 createAll() 建索引、迁移库 m.createTable 不建——放这里幂等补齐，覆盖
    // 新建库 / v1→v2 升级 / 已升级但缺索引的存量库三类路径；同步引擎
    // rulesSince 的 (user_id, updated_at) 查询与 activity_id 反查依赖。
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_tracking_rules_sync '
      'ON tracking_rules (user_id, updated_at)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_tracking_rules_activity '
      'ON tracking_rules (activity_id)',
    );
    // **同步增量索引（其余 5 张业务表）**：各仓储的 `xxxSince(since)` 都按
    // `updated_at >= ? ORDER BY updated_at` 查询且**包含墓碑行**（删除必须能
    // 传播），而上面的部分索引首列是 start_at / is_favorite / occurred_at 等、
    // 谓词为 `deleted_at IS NULL`——既用不上首列、也滤掉了墓碑，云同步每次
    // 拉取都会全表扫描并随数据量线性劣化。
    //
    // **列序用 `(updated_at, user_id)`**：这 5 张表的 `xxxSince` 只有
    // `updated_at >= ?` 范围谓词（本地没有 `WHERE user_id = ? AND ...`），
    // `user_id` 作前导列无法用于范围定位、也无法满足 ORDER BY；放次列作覆盖列
    // 即可。
    //
    // **与 tracking_rules 的差异（如实说明）**：`idx_tracking_rules_sync` 仍是
    // `(user_id, updated_at)`（由 @TableIndex 与下方 DDL 共同定义，已被
    // database_migration_test 的列序断言锁定为既有契约）。该索引同样无法完美
    // 服务 `rulesSince` 的 `updated_at >= ?` 查询，属已知的次优；改成
    // `(updated_at, user_id)` 需同步改 @TableIndex、DDL 与迁移测试三处，
    // 留待后续 schema 改造时一并处理。
    //
    // **表存在性保护**：旧版库在升级途中可能尚未建表（如 v1 库还没
    // sync_peers），对不存在的表 CREATE INDEX 会抛错并使 beforeOpen 失败。
    //
    // **只在列序不符时才重建（关键：本方法在 beforeOpen 中每次冷启动执行）**：
    // `CREATE INDEX IF NOT EXISTS` 按索引名判重，已用旧列序建过的库不会重建；
    // 但无条件 DROP+重建会让十万级的 time_entries/action_logs 每次启动都做
    // 一次全表建索引 + 等量 WAL 写入，启动延迟随数据量线性劣化。用
    // pragma_index_info 比对现有列序，仅不一致时重建。
    Future<void> ensureIndex(
      String table,
      String indexName,
      String columns,
    ) async {
      final tableExists = await customSelect(
        'SELECT 1 FROM sqlite_master WHERE type = ? AND name = ?',
        variables: [const Variable('table'), Variable(table)],
      ).get();
      if (tableExists.isEmpty) return;

      final indexExists = await customSelect(
        'SELECT 1 FROM sqlite_master WHERE type = ? AND name = ?',
        variables: [const Variable('index'), Variable(indexName)],
      ).get();
      if (indexExists.isNotEmpty) {
        // 比对现有列序（期望 'updated_at, user_id' 等）。
        // **两处健壮性（r 修复）**：
        // 1) 表达式索引时 pragma_index_info.name 为 NULL——直接 `as String`
        //    会抛 TypeError，而本方法在 beforeOpen 中，一旦抛错整个库打不开；
        //    用 `as String? ?? ''` 让"名字不符"走重建分支而不是崩溃。
        // 2) 比较前按逗号切分 + trim，消除对调用方空格格式的隐式耦合（若传
        //    'updated_at,user_id' 与 join(', ') 永不相等 → 每次冷启动都重建，
        //    正好把性能收益退回）。
        final existing = await customSelect(
          'SELECT name FROM pragma_index_info(?) ORDER BY seqno',
          variables: [Variable(indexName)],
        ).get();
        final existingColumns = existing
            .map((r) => (r.data['name'] as String?)?.trim() ?? '')
            .join(',');
        final expectedColumns =
            columns.split(',').map((c) => c.trim()).join(',');
        if (existingColumns == expectedColumns) return; // 已是最新形态：零成本跳过
        await customStatement('DROP INDEX IF EXISTS $indexName');
      }
      await customStatement(
        'CREATE INDEX IF NOT EXISTS $indexName ON $table ($columns)',
      );
    }

    for (final table in const [
      'time_entries',
      'activities',
      'activity_categories',
      'activity_category_links',
      'action_logs',
    ]) {
      await ensureIndex(
        table,
        'idx_${table}_sync',
        'updated_at, user_id',
      );
    }
    // sync_peers 按 kind 取最新（LAN 对端查询）。
    await ensureIndex(
      'sync_peers',
      'idx_sync_peers_kind_updated',
      'kind, updated_at',
    );
  }
}
