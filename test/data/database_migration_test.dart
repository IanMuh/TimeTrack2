import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:timetrack2/data/database/app_database.dart'
    hide TimeEntries, ProfileSettings;
import 'package:timetrack2/data/repositories/settings_repository.dart';
import 'package:timetrack2/viewmodels/profile_settings.dart';

/// schema v1 → v2 迁移冒烟（模块 2c'）：
/// v1 库（TimeEntries 无 is_auto 列、无 tracking_rules 表）升级后——
/// 旧数据保留、新列默认 false、新表可写。
///
/// 用裸 sqlite3 建 v1 结构（drift 未导出 schema 快照，手写 v1 表结构镜像
/// 阶段 0-1 的 drift 定义），再让 AppDatabase 打开触发 onUpgrade。
void main() {
  test('v1 → v2：is_auto 列补默认 false + tracking_rules 表创建', () async {
    final dir = Directory.systemTemp.createTempSync('timetrack-migrate');
    final file = File('${dir.path}/v1.sqlite');
    // **句柄释放（r8，r9 修正）**：裸 sqlite3 句柄须声明为可空并在 try 内
    // 赋值——若 open 本身抛错（Windows 临时文件/权限异常），try-finally 不
    // 进入、外层清理必须仍执行（可空句柄 finally 兜底关闭）。
    Database? db;
    try {
      db = sqlite3.open(file.path);
      db.execute('PRAGMA journal_mode = WAL');
      // **版本标注**：drift 以 `PRAGMA user_version` 判断迁移——裸建的 v1 库
      // 若不设 user_version=1，drift 视为全新库走 onCreate（表已存在会出错/
      // 迁移不触发），须显式标注版本以走 onUpgrade。
      db.execute('PRAGMA user_version = 1');
      // v1 表集合：beforeOpen 的 _ensureIndexes 引用 activities/time_entries/
      // activity_categories/activity_category_links/action_logs 五表——须建全，
      // 否则升级流程建索引时因缺表抛错（生产 v1 库恒有全部表，此处仅测试夹具）。
      db.execute('''
        CREATE TABLE activities (
          id TEXT PRIMARY KEY NOT NULL,
          user_id TEXT,
          name TEXT NOT NULL,
          color INTEGER NOT NULL,
          is_favorite INTEGER NOT NULL DEFAULT 1,
          updated_at TEXT NOT NULL,
          deleted_at TEXT,
          is_unassigned INTEGER NOT NULL DEFAULT 0,
          is_one_off INTEGER NOT NULL DEFAULT 0
        );
      ''');
      db.execute('''
        CREATE TABLE activity_categories (
          id TEXT PRIMARY KEY NOT NULL,
          user_id TEXT,
          name TEXT NOT NULL,
          color INTEGER NOT NULL,
          updated_at TEXT NOT NULL,
          deleted_at TEXT,
          parent_id TEXT
        );
      ''');
      db.execute('''
        CREATE TABLE activity_category_links (
          id TEXT PRIMARY KEY NOT NULL,
          user_id TEXT,
          activity_id TEXT NOT NULL,
          category_id TEXT NOT NULL,
          is_primary INTEGER NOT NULL DEFAULT 0,
          sort_order INTEGER NOT NULL DEFAULT 0,
          updated_at TEXT NOT NULL,
          deleted_at TEXT
        );
      ''');
      db.execute('''
        CREATE TABLE action_logs (
          id TEXT PRIMARY KEY NOT NULL,
          user_id TEXT,
          action_type TEXT NOT NULL,
          activity_id TEXT,
          entry_id TEXT,
          message TEXT NOT NULL DEFAULT '',
          occurred_at TEXT NOT NULL,
          device_id TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          deleted_at TEXT
        );
      ''');
      db.execute('''
        CREATE TABLE profile_settings (
          id INTEGER PRIMARY KEY NOT NULL DEFAULT 1,
          user_id TEXT,
          reminder_minutes INTEGER NOT NULL DEFAULT 45,
          reminder_interval_minutes INTEGER NOT NULL DEFAULT 10,
          reminder_method TEXT NOT NULL DEFAULT 'dialog',
          reminder_time_of_day_minutes INTEGER NOT NULL DEFAULT 540,
          merge_neighbor_threshold_minutes INTEGER NOT NULL DEFAULT 1,
          timezone TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
      ''');
      db.execute('''
        CREATE TABLE time_entries (
          id TEXT PRIMARY KEY NOT NULL,
          user_id TEXT,
          activity_id TEXT NOT NULL,
          activity_name TEXT NOT NULL DEFAULT '',
          activity_color INTEGER,
          start_at TEXT NOT NULL,
          end_at TEXT,
          note TEXT NOT NULL DEFAULT '',
          device_id TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          deleted_at TEXT
        );
      ''');
      db.execute('''
        INSERT INTO activities VALUES
          ('a1', NULL, '旧活动', 0, 1,
           '2026-08-12T00:00:00.000000Z', NULL, 0, 0);
      ''');
      db.execute('''
        INSERT INTO time_entries VALUES
          ('legacy-1', NULL, 'a1', '旧活动', NULL,
           '2026-08-12T01:00:00.000000Z', '2026-08-12T02:00:00.000000Z',
           '', 'devX', '2026-08-12T02:00:00.000000Z', NULL);
      ''');
      db.close(); // sqlite3 Database.close（非 drift 的 dispose）

      // AppDatabase 打开：schemaVersion=5 触发 onUpgrade（addColumn is_auto +
      // createTable tracking_rules + profile_settings 通用偏好列 + v4 列名修复
      // + v5 常驻指标列）。
      final appDb = AppDatabase(NativeDatabase(file));
      try {
        // **迁移后 schema 不变量（r1）**：仅"能读写"不足以证明迁移正确——
        // 显式校验结构（防手工 ALTER 列静默不生效/约束缺失类回归）。
        final version = (await appDb.customSelect('PRAGMA user_version')
                .getSingle())
            .data['user_version'];
        expect(version, 5, reason: '迁移后 user_version 必须为 5');
        final teCols = await appDb.customSelect(
                'PRAGMA table_info(time_entries)')
            .get();
        final isAuto = teCols.firstWhere((c) => c.data['name'] == 'is_auto');
        expect(isAuto.data['notnull'], 1,
            reason: 'is_auto 列 notnull=1（非空）');
        // SQLite 原样存 DDL 中的默认值字面量（手工 ALTER 写 `DEFAULT false`
        // → 报告 'false'；新库生成 DDL 写 `DEFAULT 0` → 报告 '0'）——两种
        // 均须为非空（非 null），断言"有默认值"而非绑定具体字面量。
        expect(isAuto.data['dflt_value'], isNotNull,
            reason: 'is_auto 列必须带默认值（旧行补默认 false）');
        final trCols = await appDb.customSelect(
                'PRAGMA table_info(tracking_rules)')
            .get();
        final syncEnabled =
            trCols.firstWhere((c) => c.data['name'] == 'sync_enabled');
        expect(syncEnabled.data['dflt_value'], '1',
            reason: 'tracking_rules.sync_enabled 默认 true（新建规则默认进云）');
        // **迁移后索引存在性（r2）**：@TableIndex 由 m.createTable 在建表时
        // 创建——若后续改为手工 CREATE TABLE 或 drift 生成行为变化导致索引
        // 缺失（同步引擎 rulesSince 的 user_id/updated_at 查询关键路径），
        // 列级断言无法发现。
        final trIndexes = await appDb
            .customSelect("SELECT name FROM sqlite_master WHERE type='index' "
                "AND tbl_name='tracking_rules'")
            .get();
        final indexNames = trIndexes.map((r) => r.data['name']).toSet();
        expect(indexNames, contains('idx_tracking_rules_sync'),
            reason: '迁移后 idx_tracking_rules_sync 索引存在（同步查询路径）');
        expect(indexNames, contains('idx_tracking_rules_activity'),
            reason: '迁移后 idx_tracking_rules_activity 索引存在');
        // **索引定义校验（r3）**：仅名称存在不足以防"同名但列错误"的回归——
        // 校验同步索引确实覆盖 (user_id, updated_at) 两列（列序一致），否则
        // rulesSince 查询路径实际未获得预期索引。
        final syncIndexCols = await appDb
            .customSelect("SELECT name FROM pragma_index_info("
                "'idx_tracking_rules_sync') ORDER BY seqno")
            .get();
        expect(syncIndexCols.map((r) => r.data['name']).toList(),
            ['user_id', 'updated_at'],
            reason: 'idx_tracking_rules_sync 必须覆盖 (user_id, updated_at)');
        // **v3 迁移不变量（批次 4）**：profile_settings 通用偏好 6 列 +
        // tracking_rules.enabled 列——列存在性与默认值校验。
        final psCols = await appDb.customSelect(
                'PRAGMA table_info(profile_settings)')
            .get();
        final psColNames = psCols.map((c) => c.data['name']).toSet();
        expect(psColNames, containsAll(<String>{
          'theme_mode',
          'week_start_day',
          'use24_hour_format',
          'default_record_minutes',
          'quick_reminder_enabled',
          'background_tracking_enabled',
        }), reason: 'v3 迁移必须补齐 profile_settings 通用偏好 6 列');
        expect(psColNames, isNot(contains('use_24_hour_format')),
            reason: 'v3 曾把列名写成 use_24_hour_format（drift 生成名为 '
                'use24_hour_format），v4 迁移必须不留错误列');
        // **v4 修复核心回归**：v3 列名错误时 SettingsStore.save 全部抛
        // "no column named use24_hour_format"，设置页（含暗色模式）静默失效。
        // 迁移后设置必须能真正落库并读回。
        final settingsRepo = SettingsRepository(database: appDb);
        final saved = await settingsRepo.save(
          ProfileSettings.defaults().copyWith(themeMode: ThemeModeSetting.dark),
        );
        expect(saved.isSuccess, isTrue,
            reason: '迁移后设置写入必须成功（v4 修复的设置页失效 bug）');
        final persisted = await settingsRepo.settings();
        expect(persisted.requireValue().themeMode, ThemeModeSetting.dark,
            reason: '暗色模式偏好落库后可读回');
        final enabledCol =
            trCols.firstWhere((c) => c.data['name'] == 'enabled');
        expect(enabledCol.data['dflt_value'], '1',
            reason: 'tracking_rules.enabled 默认 true（存量规则保持启用）');

        // 旧数据保留
        final rows = await (appDb.select(appDb.timeEntries)).get();
        expect(rows, hasLength(1), reason: '旧数据跨版本保留');
        expect(rows.single.id, 'legacy-1');
        expect(rows.single.isAuto, isFalse,
            reason: '旧行 is_auto 补默认 false（手动条目语义）');

        // tracking_rules 表可写（新表创建成功）
        await appDb.into(appDb.trackingRules).insert(
              TrackingRulesCompanion.insert(
                id: 'migrated-rule',
                userId: const Value(null),
                pattern: 'chrome.exe',
                matchKind: 'process',
                activityId: 'a1',
                syncEnabled: const Value(true),
                updatedAt: '2026-08-12T03:00:00.000000Z',
              ),
            );
        final rules = await (appDb.select(appDb.trackingRules)).get();
        expect(rules, hasLength(1), reason: '升级后 tracking_rules 表可用');
        expect(rules.single.pattern, 'chrome.exe');
      } finally {
        await appDb.close();
      }
    } finally {
      // **句柄兜底（r8）**：若建库步骤任一步抛错（DDL 笔误/SQLite 差异），
      // db.close() 未执行——此处兜底关闭（重复 close 幂等忽略），防 Windows
      // 句柄占用使下方 deleteSync 重试后仍残留临时文件。可空句柄：open 本身
      // 抛错时 db 为 null，跳过关闭但清理照常执行。
      try {
        db?.close();
      } catch (_) {
        // 已关闭/重复关闭忽略
      }
      // WAL 模式可能残留 -wal/-shm 句柄占用：显式删三类文件 + 有限次重试，
      // 防临时目录残留污染测试环境。
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  test('已 v2 存量库缺索引：重开时 _ensureIndexes 幂等补齐（r3 核心修复）', () async {
    // r3 修复的核心场景：上个 buggy 版本已升到 v2（user_version=2）的库——
    // onUpgrade 不再触发，若缺 tracking_rules 索引则**永远**缺（rulesSince 的
    // (user_id, updated_at) 查询持续全表扫描）。修复把索引移入 _ensureIndexes
    //（每次打开无条件幂等补齐），本用例锁定该行为。
    final dir = Directory.systemTemp.createTempSync('timetrack-migrate2');
    final file = File('${dir.path}/v2.sqlite');
    try {
      // 构造 v2 库：正常打开（含全部表/索引）后 DROP 同步索引模拟 buggy 状态。
      final seeded = AppDatabase(NativeDatabase(file));
      // **drift 惰性建库（r5）**：onCreate/beforeOpen 在首次执行语句时才触发
      // ——直接 close 不会建表（user_version 仍为 0），后续 DROP/断言落空。
      // 先执行 SELECT 1 强制触发建库生成 v2 schema。
      await seeded.customSelect('SELECT 1').get();
      await seeded.close();
      // **句柄异常保护（r8）**：raw 的查询/DDL/校验任一步抛错都须关闭句柄。
      final raw = sqlite3.open(file.path);
      try {
        // **版本显式断言（r8）**：把"SELECT 1 触发后 user_version 写回 2"的
        // 隐式假设固化为显式断言——若 drift 升级致 user_version 语义变化，
        // 重开会走 onCreate（表已存在抛错）而非 _ensureIndexes 补齐，用例
        // 报错而非真实覆盖 r3 修复场景。
        final v2 = raw.select('PRAGMA user_version').first['user_version'];
        expect(v2, 5, reason: '种子库必须为 v5（SELECT 1 触发建库生效）');
        // **前置断言（r6）**：DROP 前先确认索引确实存在——若 SELECT 1 未触发
        // 建库（user_version 仍 0），DROP 是空操作、afterDrop 恒空，自校验
        // 假通过且重开走 onCreate 而非 _ensureIndexes 补齐（正是要防的场景）。
        final beforeDrop = raw.select(
            "SELECT name FROM sqlite_master WHERE type='index' "
            "AND name = 'idx_tracking_rules_sync'");
        if (beforeDrop.isEmpty) {
          fail('建库后 idx_tracking_rules_sync 不存在——SELECT 1 未触发建库，用例空转');
        }
        raw.execute('DROP INDEX IF EXISTS idx_tracking_rules_sync');
        // **模拟状态自校验（r5）**：断言 buggy 状态真实生效——索引确实已删，
        // 否则用例空转（若重开仍走 onCreate 而非 _ensureIndexes 补齐则假通过）。
        final afterDrop = raw.select(
            "SELECT name FROM sqlite_master WHERE type='index' "
            "AND name = 'idx_tracking_rules_sync'");
        if (afterDrop.isNotEmpty) {
          fail('DROP 后 idx_tracking_rules_sync 仍存在——buggy 状态模拟失败');
        }
      } finally {
        // close 异常不掩盖原始断言失败（r9：与第一处 db.close 的防御式风格一致）。
        try {
          raw.close();
        } catch (_) {
          // 句柄状态异常时忽略（原始 TestFailure 优先）
        }
      }

      // 重新打开：_ensureIndexes 无条件补齐被删索引。
      final reopened = AppDatabase(NativeDatabase(file));
      try {
        final indexes = await reopened
            .customSelect("SELECT name FROM sqlite_master WHERE type='index' "
                "AND tbl_name='tracking_rules'")
            .get();
        final names = indexes.map((r) => r.data['name']).toSet();
        expect(names, contains('idx_tracking_rules_sync'),
            reason: '重开后 idx_tracking_rules_sync 被 _ensureIndexes 补齐');
        final syncIndexCols = await reopened
            .customSelect("SELECT name FROM pragma_index_info("
                "'idx_tracking_rules_sync') ORDER BY seqno")
            .get();
        expect(syncIndexCols.map((r) => r.data['name']).toList(),
            ['user_id', 'updated_at'],
            reason: '补齐的索引列定义正确（(user_id, updated_at)）');
      } finally {
        await reopened.close();
      }
    } finally {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  test('存量库旧列序同步索引：重开后被修正为 (updated_at, user_id)', () async {
    // 本次唯一新增的索引行为：已用旧列序 `(user_id, updated_at)` 建过的
    // idx_<table>_sync，在重开时被比对发现列序不符并重建。若不测，未来把
    // 列序比对删掉/改回 IF NOT EXISTS，测试不会失败。
    final dir = Directory.systemTemp.createTempSync('timetrack-idxorder');
    final file = File('${dir.path}/idxorder.sqlite');
    try {
      final seeded = AppDatabase(NativeDatabase(file));
      await seeded.customSelect('SELECT 1').get();
      await seeded.close();

      final raw = sqlite3.open(file.path);
      try {
        // 改回旧列序（模拟上一轮构建/已发布版本建过的索引）。
        raw.execute('DROP INDEX IF EXISTS idx_time_entries_sync');
        raw.execute(
          'CREATE INDEX idx_time_entries_sync '
          'ON time_entries (user_id, updated_at)',
        );
        final cols = raw
            .select(
              "SELECT name FROM pragma_index_info('idx_time_entries_sync') "
              'ORDER BY seqno',
            )
            .map((r) => r['name'] as String)
            .toList();
        expect(cols, ['user_id', 'updated_at'], reason: '前置：旧列序已建立');
      } finally {
        raw.close();
      }

      final reopened = AppDatabase(NativeDatabase(file));
      try {
        await reopened.customSelect('SELECT 1').get();
        final cols = await reopened
            .customSelect(
              "SELECT name FROM pragma_index_info('idx_time_entries_sync') "
              'ORDER BY seqno',
            )
            .get();
        expect(
          cols.map((r) => r.data['name']).toList(),
          ['updated_at', 'user_id'],
          reason: '重开后旧列序索引应被重建为 (updated_at, user_id)',
        );
      } finally {
        await reopened.close();
      }
    } finally {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  test('表达式索引（pragma_index_info.name 为 NULL）：重开不抛错且被重建', () async {
    // 本方法在 beforeOpen 中执行——表达式索引的 pragma_index_info.name 为
    // NULL，若用 `as String` 强转会抛 TypeError 使整库打不开。本用例锁定
    // `as String? ?? ''` 的兜底（改回 `as String` 时本用例失败）。
    final dir = Directory.systemTemp.createTempSync('timetrack-idxexpr');
    final file = File('${dir.path}/idxexpr.sqlite');
    try {
      final seeded = AppDatabase(NativeDatabase(file));
      await seeded.customSelect('SELECT 1').get();
      await seeded.close();

      final raw = sqlite3.open(file.path);
      try {
        raw.execute('DROP INDEX IF EXISTS idx_time_entries_sync');
        // 表达式索引：pragma_index_info.name 返回 NULL。
        raw.execute(
          'CREATE INDEX idx_time_entries_sync '
          'ON time_entries(lower(user_id))',
        );
      } finally {
        raw.close();
      }

      // 重开：不得抛错（NULL 强转会在此崩溃），且索引被重建为期望列序。
      final reopened = AppDatabase(NativeDatabase(file));
      try {
        await reopened.customSelect('SELECT 1').get();
        final cols = await reopened
            .customSelect(
              "SELECT name FROM pragma_index_info('idx_time_entries_sync') "
              'ORDER BY seqno',
            )
            .get();
        expect(
          cols.map((r) => r.data['name']).toList(),
          ['updated_at', 'user_id'],
          reason: '表达式索引被识别为列序不符并重建（不因 NULL 强转崩溃）',
        );
      } finally {
        await reopened.close();
      }
    } finally {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  test('列序已一致的同步索引：重开时零成本跳过（不被重建）', () async {
    // 本用例锁定"跳过路径"：把实现退回无条件 DROP+CREATE（上一轮那个 high）
    // 时，索引会被重建 → sqlite_master.sql 的书写形态被改写 → 断言失败。
    final dir = Directory.systemTemp.createTempSync('timetrack-idxskip');
    final file = File('${dir.path}/idxskip.sqlite');
    try {
      final seeded = AppDatabase(NativeDatabase(file));
      await seeded.customSelect('SELECT 1').get();
      await seeded.close();

      // 用"列序相同、书写无空格"的 DDL 手工建索引——ensureIndex 生成的是
      // 带空格的 '... (updated_at, user_id)'，故文本差异可判定是否重建。
      final raw = sqlite3.open(file.path);
      try {
        raw.execute('DROP INDEX IF EXISTS idx_time_entries_sync');
        raw.execute(
          'CREATE INDEX idx_time_entries_sync '
          'ON time_entries(updated_at,user_id)',
        );
      } finally {
        raw.close();
      }

      final reopened = AppDatabase(NativeDatabase(file));
      try {
        await reopened.customSelect('SELECT 1').get();
        final sql = (await reopened
                .customSelect(
                  "SELECT sql FROM sqlite_master WHERE type='index' "
                  "AND name='idx_time_entries_sync'",
                )
                .getSingle())
            .data['sql'] as String;
        expect(sql, contains('updated_at,user_id'),
            reason: '列序一致时不得重建（重建会改写 DDL 文本，等于每次启动全表建索引）');
      } finally {
        await reopened.close();
      }
    } finally {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  test('v3 迁移幂等：user_version 回退到 2 但列已存在时重开不抛 duplicate column',
      () async {
    // 本次修复的场景：v3 分支的 6 条手工 ALTER 原先没有存在性检查——一旦
    // 该分支在"列已加、schemaVersion 未提交"或手工修库后重跑，会因
    // `duplicate column name` 抛错使 beforeOpen 中断、**应用启动失败**。
    final dir = Directory.systemTemp.createTempSync('timetrack-migrate-v3idem');
    final file = File('${dir.path}/v3idem.sqlite');
    try {
      // 建一个完整的 v5 库（含全部列）。
      final seeded = AppDatabase(NativeDatabase(file));
      await seeded.customSelect('SELECT 1').get();
      await seeded.close();

      final raw = sqlite3.open(file.path);
      try {
        // **补齐 v3 分支要加的 6 列（含历史列名 use_24_hour_format）**：
        // v5 库里 v4 已把 use_24_hour_format 改名为 use24_hour_format，若只
        // 回退版本号，from<3 分支会**新增** use_24_hour_format（不是"列已
        // 存在"路径），测不到本次修复的场景。这里显式补回旧列名，使 6 列
        // 全部存在。
        raw.execute(
          "ALTER TABLE profile_settings ADD COLUMN use_24_hour_format "
          'BOOLEAN NOT NULL DEFAULT 1',
        );
        // 把版本回退到 2 —— 此时 onUpgrade 会重跑 from<3，而 6 列都已存在。
        raw.execute('PRAGMA user_version = 2');
        // 前置断言：确认 6 列确实都在（否则本用例退化为"部分新增"路径）。
        final before = raw
            .select("SELECT name FROM pragma_table_info('profile_settings')")
            .map((r) => r['name'] as String)
            .toSet();
        expect(
          before,
          containsAll([
            'theme_mode',
            'week_start_day',
            'use_24_hour_format',
            'default_record_minutes',
            'quick_reminder_enabled',
            'background_tracking_enabled',
          ]),
          reason: '前置条件：6 列必须都已存在（否则测不到幂等路径）',
        );
      } finally {
        raw.close();
      }

      // 重开：迁移必须幂等通过，且 user_version 推进到最新版本。
      final reopened = AppDatabase(NativeDatabase(file));
      try {
        await reopened.customSelect('SELECT 1').get();
        final version = (await reopened
                .customSelect('PRAGMA user_version')
                .get())
            .first
            .data['user_version'];
        expect(version, reopened.schemaVersion,
            reason: '幂等重跑后版本必须推进到最新（不因 duplicate column 中断）');
        // 列仍在（未被破坏）。
        final cols = await reopened
            .customSelect("SELECT name FROM pragma_table_info('profile_settings')")
            .get();
        final names = cols.map((r) => r.data['name']).toSet();
        expect(names, containsAll([
          'theme_mode',
          'week_start_day',
          'use24_hour_format',
          'default_record_minutes',
          'quick_reminder_enabled',
          'background_tracking_enabled',
        ]));
      } finally {
        await reopened.close();
      }
    } finally {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  test('v3 错误列名存量库：v4 迁移原地修复 use24_hour_format 且设置可写', () async {
    // **真实故障场景（用户反馈“无法使用暗色模式”）**：v3 迁移把
    // use24HourFormat 手写成 use_24_hour_format，已升级到 v3 的库因此每次
    // SettingsStore.save 都抛 "no column named use24_hour_format"——
    // profile_settings 连行都写不进去，设置页所有修改静默丢失。
    // 本用例把 v4 库人工倒回该 buggy 状态，重开触发 v4 修复：错误列名改回
    // drift 期望名、旧值保留、设置写入恢复。
    final dir = Directory.systemTemp.createTempSync('timetrack-migrate3');
    final file = File('${dir.path}/v3-broken.sqlite');
    try {
      final seeded = AppDatabase(NativeDatabase(file));
      // drift 惰性建库：SELECT 1 触发 onCreate（含全部表/索引）。
      await seeded.customSelect('SELECT 1').get();
      await seeded.close();

      final raw = sqlite3.open(file.path);
      try {
        final v = raw.select('PRAGMA user_version').first['user_version'];
        expect(v, 5, reason: '种子库必须为 v5（SELECT 1 触发建库生效）');
        // 人工倒回 buggy v3：正确列名 → v3 迁移写错的列名。
        raw.execute('ALTER TABLE profile_settings RENAME COLUMN '
            'use24_hour_format TO use_24_hour_format');
        raw.execute('PRAGMA user_version = 3');
        final broken = raw.select("SELECT 1 FROM pragma_table_info("
            "'profile_settings') WHERE name = 'use_24_hour_format'");
        expect(broken, isNotEmpty, reason: 'buggy v3 状态模拟必须生效（防空转）');
      } finally {
        try {
          raw.close();
        } catch (_) {
          // 句柄异常时忽略（原始断言优先）
        }
      }

      final reopened = AppDatabase(NativeDatabase(file));
      try {
        final cols = await reopened
            .customSelect('PRAGMA table_info(profile_settings)')
            .get();
        final names = cols.map((c) => c.data['name']).toSet();
        expect(names, contains('use24_hour_format'),
            reason: 'v4 迁移必须把错误列名改回 drift 生成名');
        expect(names, isNot(contains('use_24_hour_format')));
        final repo = SettingsRepository(database: reopened);
        final saved = await repo.save(
          ProfileSettings.defaults().copyWith(themeMode: ThemeModeSetting.dark),
        );
        expect(saved.isSuccess, isTrue,
            reason: '修复后设置写入成功（暗色模式可用）');
        final persisted = await repo.settings();
        expect(persisted.requireValue().themeMode, ThemeModeSetting.dark);
      } finally {
        await reopened.close();
      }
    } finally {
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });
}
