import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/data/database/app_database.dart';
import 'package:timetrack2/data/repositories/action_log_repository.dart';
import 'package:timetrack2/data/repositories/activity_repository.dart';
import 'package:timetrack2/data/repositories/category_repository.dart';
import 'package:timetrack2/data/repositories/settings_repository.dart';
import 'package:timetrack2/data/repositories/time_entry_repository.dart';
import 'package:timetrack2/data/sync/sync_bundle.dart';
import 'package:timetrack2/data/sync/sync_bundle_codec.dart';
import 'package:timetrack2/data/sync/sync_bundle_repository.dart';
import 'package:timetrack2/viewmodels/activity.dart';
import 'package:timetrack2/viewmodels/time_entry.dart';

/// 测试环境：两个独立数据库模拟两台设备（LAN/文件互通的 LWW 合并双方）。
class Harness2 {
  Harness2() {
    _build();
  }

  late final AppDatabase db;
  late final ActivityRepository activities;
  late final CategoryRepository categories;
  late final SettingsRepository settings;
  late final ActionLogRepository actionLogs;
  late final TimeEntryRepository entries;
  late final SyncBundleRepository syncBundle;

  void _build() {
    db = AppDatabase(NativeDatabase.memory());
    activities = ActivityRepository(database: db);
    categories = CategoryRepository(database: db);
    settings = SettingsRepository(database: db);
    actionLogs = ActionLogRepository(database: db);
    entries = TimeEntryRepository(
      database: db,
      activityRepository: activities,
      settingsRepository: settings,
    );
    syncBundle = SyncBundleRepository(
      database: db,
      activities: activities,
      categories: categories,
      timeEntries: entries,
      actionLogs: actionLogs,
      settings: settings,
    );
  }

  Future<void> close() => db.close();
}

Future<Activity> seedActivity(Harness2 h, String name) async {
  return (await h.activities.createActivity(name: name, color: 0xff2563eb))
      .requireValue();
}

void main() {
  group('SyncBundleCodec', () {
    test('round-trip 保真（含软删行与快照字段）', () {
      final now = DateTime.utc(2026, 8, 11, 4);
      final bundle = SyncBundle(
        schemaVersion: 2,
        exportedAt: now,
        sourceDeviceId: 'dev-1',
        activities: [
          Activity(
            id: 'a1',
            name: '工作',
            color: 0xff2563eb,
            isFavorite: true,
            updatedAt: now,
            deletedAt: now, // 软删行包含在导出中
          ),
        ],
        timeEntries: [
          TimeEntry(
            id: 'e1',
            activityId: 'a1',
            activityNameSnapshot: '工作',
            activityColorSnapshot: 0xff2563eb,
            startAt: now,
            endAt: now.add(const Duration(hours: 1)),
            deviceId: 'dev-1',
            updatedAt: now,
          ),
        ],
      );
      final text = const SyncBundleCodec().encode(bundle);
      final decoded = const SyncBundleCodec().decode(text);
      expect(decoded.schemaVersion, 2);
      expect(decoded.sourceDeviceId, 'dev-1');
      expect(decoded.activities.single.name, '工作');
      expect(decoded.activities.single.isDeleted, isTrue,
          reason: '软删行必须随包传播');
      expect(decoded.timeEntries.single.activityNameSnapshot, '工作');
      expect(decoded.timeEntries.single.activityColorSnapshot, 0xff2563eb);
      expect(decoded.timeEntries.single.isDeleted, isFalse);
      expect(decoded.activities.single.deletedAt!.isAtSameMomentAs(now), isTrue);
      expect(
        decoded.exportedAt.isAtSameMomentAs(now),
        isTrue,
      );
    });

    test('schema_version 1..2 接受、其他拒绝（校验先于写库）', () {
      const codec = SyncBundleCodec();
      final valid = SyncBundle(
        schemaVersion: 1,
        exportedAt: DateTime.utc(2026),
        sourceDeviceId: 'd',
      );
      expect(codec.decode(codec.encode(valid)).schemaVersion, 1);

      // 版本 0 / 3 / 非数字
      for (final bad in [
        '{"schema_version": 0, "exported_at": "2026-01-01T00:00:00Z", "source_device_id": "d"}',
        '{"schema_version": 3, "exported_at": "2026-01-01T00:00:00Z", "source_device_id": "d"}',
        '{"schema_version": "x", "exported_at": "2026-01-01T00:00:00Z", "source_device_id": "d"}',
        '{"schema_version": 1.0, "exported_at": "2026-01-01T00:00:00Z", "source_device_id": "d"}', // double 拒绝（防 1.5→1 截断）
        '{"exported_at": "2026-01-01T00:00:00Z", "source_device_id": "d"}', // 缺 version
      ]) {
        expect(() => codec.decode(bad), throwsFormatException,
            reason: '$bad 应被拒绝');
      }
    });

    test('UTF-8 BOM / 纯空白输入：BOM 被剥离，空串给出明确错误', () {
      const codec = SyncBundleCodec();
      const body =
          '{"schema_version": 2, "exported_at": "2026-01-01T00:00:00Z", '
          '"source_device_id": "d"}';
      // Windows 编辑器/导出脚本常带 BOM：原实现会抛 "Unexpected character"。
      expect(codec.decode('\uFEFF$body').schemaVersion, 2,
          reason: 'BOM 应被剥离后正常解析');
      // 断言 message 含"为空"：仅 throwsFormatException 无法区分是否走了
      // 新增的空内容分支（jsonDecode 对纯空白本身也会抛 FormatException）。
      expect(
        () => codec.decode('   \n\t '),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('为空'))),
        reason: '纯空白给出明确的"内容为空"而非 JSON 解析错',
      );
      expect(
        () => codec.decode('\uFEFF   '),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('为空'))),
        reason: '剥离 BOM 后为空同样给出"内容为空"',
      );
    });

    test('encode 拒绝超出支持范围的 schemaVersion（与 decode 对称）', () {
      const codec = SyncBundleCodec();
      final bad = SyncBundle(
        schemaVersion: 3, // 超出 maxSchemaVersion
        exportedAt: DateTime.utc(2026),
        sourceDeviceId: 'd',
      );
      expect(() => codec.encode(bad), throwsArgumentError,
          reason: '导出成功但对方无法导入属静默失败，须前置拒绝');
    });

    test('顶层非对象 / 必填字段缺失 → FormatException', () {
      const codec = SyncBundleCodec();
      expect(() => codec.decode('[1,2,3]'), throwsFormatException);
      expect(
        () => codec.decode('{"schema_version": 2, "exported_at": "2026-01-01T00:00:00Z"}'),
        throwsFormatException, // 缺 source_device_id
      );
      expect(
        () => codec.decode('{"schema_version": 2, "source_device_id": "d"}'),
        throwsFormatException, // 缺 exported_at
      );
    });
  });

  group('SyncBundleRepository 悬挂引用回退', () {
    test('远端条目带快照但活动缺失 → 整包成功且回退未分配', () async {
      final h = Harness2();
      try {
        final now = DateTime(2026, 8, 11, 9); // 固定白天时刻（防跨零点切段偶发）
        final bundle = SyncBundle(
          schemaVersion: 2,
          exportedAt: now,
          sourceDeviceId: 'devX',
          timeEntries: [
            TimeEntry(
              id: 'orphan-entry',
              activityId: 'missing-activity', // 本地不存在
              activityNameSnapshot: '已删活动', // 带非空快照（旧逻辑漏洞场景）
              activityColorSnapshot: 0xff000000,
              startAt: now,
              endAt: now.add(const Duration(hours: 1)),
              deviceId: 'devX',
              updatedAt: now,
            ),
          ],
        );
        final result = await h.syncBundle.mergeBundle(bundle);
        expect(result.isSuccess, isTrue,
            reason: '带快照的悬挂引用不应使整包合并失败');

        final unassigned = (await h.activities.unassignedActivity()).requireValue();
        final entries = await h.entries.allEntries();
        expect(entries.single.activityId, unassigned.id,
            reason: '活动缺失的条目回退到未分配活动');
        expect(entries.single.activityNameSnapshot, unassigned.name,
            reason: '回退后快照刷新为未分配活动的名称');
        expect(entries.single.activityColorSnapshot, unassigned.color,
            reason: '回退后颜色快照刷新为未分配活动的颜色');
      } finally {
        await h.close();
      }
    });

    test('远端条目引用已软删活动 → 同样回退未分配且整包成功', () async {
      final h = Harness2();
      try {
        // 本地存在但已软删的活动
        final activity = await seedActivity(h, '已删活动');
        await h.activities.deleteActivity(activity);
        final now = DateTime(2026, 8, 11, 9);
        final bundle = SyncBundle(
          schemaVersion: 2,
          exportedAt: now,
          sourceDeviceId: 'devX',
          timeEntries: [
            TimeEntry(
              id: 'orphan-deleted',
              activityId: activity.id,
              activityNameSnapshot: '已删活动',
              activityColorSnapshot: 0xff000000,
              startAt: now,
              endAt: now.add(const Duration(hours: 1)),
              deviceId: 'devX',
              updatedAt: now,
            ),
          ],
        );
        final result = await h.syncBundle.mergeBundle(bundle);
        expect(result.isSuccess, isTrue,
            reason: '引用已软删活动的条目不应使整包合并失败');
        final unassigned = (await h.activities.unassignedActivity()).requireValue();
        final entries = await h.entries.allEntries();
        expect(entries.single.activityId, unassigned.id,
            reason: '已软删活动 → 回退未分配');
      } finally {
        await h.close();
      }
    });
  });

  group('SyncBundleRepository mergeBundle 防御', () {
    test('schema 版本非法 → 拒绝且不写库', () async {
      final h = Harness2();
      try {
        final result = await h.syncBundle.mergeBundle(SyncBundle(
          schemaVersion: 0,
          exportedAt: DateTime.now(),
          sourceDeviceId: 'd',
          activities: [
            Activity(
              id: 'x1',
              name: '不应写入',
              color: 0,
              isFavorite: false,
              updatedAt: DateTime.now(),
            ),
          ],
        ));
        expect(result.isSuccess, isFalse);
        expect(
          result.when(onSuccess: (_) => '', onFailure: (m) => m),
          contains('版本'),
        );
        final list = (await h.activities.activities()).requireValue();
        expect(list, isEmpty, reason: '非法 schema 不写任何数据');
      } finally {
        await h.close();
      }
    });
  });

  group('SyncBundleRepository merge（双设备 LWW）', () {
    late Harness2 deviceA;
    late Harness2 deviceB;

    setUp(() {
      deviceA = Harness2();
      deviceB = Harness2();
    });
    tearDown(() async {
      await deviceA.close();
      await deviceB.close();
    });

    test('B 合并 A 的包：新行落库、旧行不覆盖', () async {
      final a = await seedActivity(deviceA, 'A 的活动');
      // A 导出全量 → B 合并
      final bundleA = await deviceA.syncBundle.exportBundle(sourceDeviceId: 'devA');
      await deviceB.syncBundle.mergeBundle(bundleA);
      final bActivities = (await deviceB.activities.activities()).requireValue();
      expect(bActivities.map((x) => x.id), contains(a.id));

      // B 修改 A 的行（updatedAt 更旧）→ 不覆盖
      final older = a.copyWith(
        name: 'B 旧改',
        updatedAt: a.updatedAt.subtract(const Duration(hours: 1)),
      );
      await deviceB.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devB',
        activities: [older],
      ));
      final after = (await deviceB.activities.activities()).requireValue()
          .firstWhere((x) => x.id == a.id);
      expect(after.name, 'A 的活动', reason: '旧 updatedAt 不覆盖新值');

      // B 新改（updatedAt 更新）→ 覆盖
      final newer = a.copyWith(
        name: 'B 新改',
        updatedAt: a.updatedAt.add(const Duration(hours: 1)),
      );
      await deviceB.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devB',
        activities: [newer],
      ));
      final after2 = (await deviceB.activities.activities()).requireValue()
          .firstWhere((x) => x.id == a.id);
      expect(after2.name, 'B 新改');
    });

    test('LWW 平局收敛：updatedAt 相等时双端合并结果一致', () async {
      // 同一行、同一 updatedAt、不同内容 —— 粗粒度时钟下的并发编辑。
      // 若平局一律"本地胜"，A→B 与 B→A 会各留自己的值，双端永不收敛。
      final local = await seedActivity(deviceA, 'AAA');
      final sameTime = local.updatedAt;
      final remote = local.copyWith(name: 'ZZZ');

      // 方向 1：A 本地 AAA，合并远端 ZZZ。
      await deviceA.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devB',
        activities: [remote.copyWith(updatedAt: sameTime)],
      ));
      final afterA = (await deviceA.activities.activities()).requireValue()
          .firstWhere((x) => x.id == local.id);

      // 方向 2：B 本地 ZZZ，合并远端 AAA。
      await deviceB.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devB',
        activities: [local.copyWith(name: 'ZZZ', updatedAt: sameTime)],
      ));
      await deviceB.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devA',
        activities: [local.copyWith(updatedAt: sameTime)],
      ));
      final afterB = (await deviceB.activities.activities()).requireValue()
          .firstWhere((x) => x.id == local.id);

      expect(afterA.name, afterB.name,
          reason: '平局必须有确定性裁决，双端收敛到同一内容（当前为 $afterA / $afterB）');
    });

    test('LWW 平局且远端为墓碑：删除永远赢（本地存活行被删）', () async {
      final alive = await seedActivity(deviceA, '同刻删除');
      final tombstone = alive.copyWith(
        deletedAt: alive.updatedAt,
        updatedAt: alive.updatedAt,
      );
      await deviceA.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devB',
        activities: [tombstone],
      ));
      final visible = (await deviceA.activities.activities()).requireValue();
      expect(visible.map((x) => x.id), isNot(contains(alive.id)),
          reason: '平局时远端墓碑胜过本地存活行');
    });

    test('删除传播：A 软删的行合并到 B 后 B 也不可见', () async {
      final a = await seedActivity(deviceA, '待删');
      await deviceA.activities.deleteActivity(a);
      final bundleA = await deviceA.syncBundle.exportBundle(sourceDeviceId: 'devA');
      await deviceB.syncBundle.mergeBundle(bundleA);
      final bActivities = (await deviceB.activities.activities()).requireValue();
      expect(bActivities.map((x) => x.id), isNot(contains(a.id)),
          reason: '软删墓碑随 LWW 传播');
      final withDeleted =
          (await deviceB.activities.activities(includeDeleted: true)).requireValue();
      expect(withDeleted.map((x) => x.id), contains(a.id),
          reason: '墓碑行保留（含删导出可见）');

      // 墓碑 LWW 双向：B 本地存活行 updatedAt 更新 → A 旧墓碑不删除 B 的行
      final aliveInB = await seedActivity(deviceB, 'B 存活');
      final updatedInB = (await deviceB.activities.updateActivity(
        activity: aliveInB,
        name: 'B 存活(新)',
        color: 0xff123456,
      ))
          .requireValue();
      final oldTombstone = updatedInB.copyWith(
        deletedAt: updatedInB.updatedAt.subtract(const Duration(hours: 1)),
        updatedAt: updatedInB.updatedAt.subtract(const Duration(hours: 1)),
      );
      await deviceB.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devA',
        activities: [oldTombstone],
      ));
      final afterOldTombstone =
          (await deviceB.activities.activities()).requireValue();
      expect(afterOldTombstone.map((x) => x.id), contains(aliveInB.id),
          reason: '旧墓碑不覆盖本地更新的存活行');

      // 反向：B 本地行更旧 → A 新墓碑（updatedAt 更新）应删除
      await deviceB.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devA',
        activities: [oldTombstone.copyWith(
          deletedAt: aliveInB.updatedAt.add(const Duration(hours: 2)),
          updatedAt: aliveInB.updatedAt.add(const Duration(hours: 2)),
        )],
      ));
      final afterNewTombstone =
          (await deviceB.activities.activities()).requireValue();
      expect(afterNewTombstone.map((x) => x.id), isNot(contains(aliveInB.id)),
          reason: '更新的墓碑删除本地行');
    });

    test('跨日条目合并：按本地日切段 + 确定性段 id（重复合并不重复）', () async {
      final a = await seedActivity(deviceA, '跨日');
      // A 有 23:00→次日 01:00 跨日条目（导出时已拆成两段：23:00-24:00、00:00-01:00）
      await deviceA.entries.createManualEntry(
        activityId: a.id,
        startAt: DateTime(2026, 8, 11, 23, 0),
        endAt: DateTime(2026, 8, 12, 1, 0),
        note: '跨日',
      );
      final bundleA = await deviceA.syncBundle.exportBundle(sourceDeviceId: 'devA');
      await deviceB.syncBundle.mergeBundle(bundleA);

      final day1 = await deviceB.entries.entriesForDay(DateTime(2026, 8, 11));
      final day2 = await deviceB.entries.entriesForDay(DateTime(2026, 8, 12));
      expect(day1.length, 1);
      expect(day2.length, 1);
      expect(day1.single.endAt!.isAtSameMomentAs(DateTime(2026, 8, 12, 0, 0)), isTrue);
      expect(day2.single.startAt.isAtSameMomentAs(DateTime(2026, 8, 12, 0, 0)), isTrue);

      // A 端用父条目 id（首段）延长 endAt 并推进 updatedAt 后重新导出 → B 再合并：
      // 确定性段 id 使新段覆盖旧段而非叠加（段总数保持 2）。
      final parent = bundleA.timeEntries.first; // 首段保留父条目原 id
      final extended = parent.copyWith(
        endAt: DateTime(2026, 8, 12, 2, 0), // 延长到 02:00
        updatedAt: parent.updatedAt.add(const Duration(hours: 2)),
      );
      await deviceA.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devA',
        timeEntries: [extended],
      ));
      final bundleA2 = await deviceA.syncBundle.exportBundle(sourceDeviceId: 'devA');
      await deviceB.syncBundle.mergeBundle(bundleA2);
      final after = (await deviceB.entries.allEntries()).toList();
      // 新段覆盖旧段：8/11 一段、8/12 一段（00:00-02:00），共 2 段不叠加
      final day1b = after.where((e) => e.startAt.day == 11).toList();
      final day2b = after.where((e) => e.startAt.day == 12).toList();
      expect(day1b.length, 1, reason: '修改后 8/11 段不叠加');
      expect(day2b.length, 1, reason: '修改后 8/12 段不叠加（00:00-02:00 覆盖旧段）');
      expect(
        day2b.single.endAt!.isAtSameMomentAs(DateTime(2026, 8, 12, 2, 0)),
        isTrue,
      );
    });

    test('profile_settings 单例行 LWW 合并', () async {
      // A 保存设置并导出
      await deviceA.settings.save((await deviceA.settings.settings()).requireValue()
          .copyWith(reminderMinutes: 30));
      final bundleA = await deviceA.syncBundle.exportBundle(sourceDeviceId: 'devA');
      await deviceB.syncBundle.mergeBundle(bundleA);
      expect((await deviceB.settings.settings()).requireValue().reminderMinutes, 30);

      // B 本地更新的设置不被旧包覆盖
      await deviceB.settings.save((await deviceB.settings.settings()).requireValue()
          .copyWith(reminderMinutes: 50));
      await deviceB.syncBundle.mergeBundle(SyncBundle(
        schemaVersion: 2,
        exportedAt: DateTime.now(),
        sourceDeviceId: 'devA',
        profileSettings: (await deviceA.settings.settings()).requireValue()
            .copyWith(reminderMinutes: 30),
      ));
      expect((await deviceB.settings.settings()).requireValue().reminderMinutes, 50,
          reason: '本地更新的设置不被旧包覆盖');
    });

    test('merge 后归一化：运行条目唯一 + 未分配单例存在', () async {
      // A 有一运行条目；B 合并后应只有一个运行条目
      final a = await seedActivity(deviceA, '工作');
      await deviceA.entries.switchToActivity(a.id);
      // B 自己也有一个运行条目（不同设备同时计时）
      final bActivity = await seedActivity(deviceB, '工作B');
      await deviceB.entries.switchToActivity(bActivity.id);

      final bundleA = await deviceA.syncBundle.exportBundle(sourceDeviceId: 'devA');
      await deviceB.syncBundle.mergeBundle(bundleA);
      await deviceB.syncBundle.normalizeAfterMerge();

      final runningB = await deviceB.entries.runningEntry();
      expect(runningB, isNotNull, reason: '归一化后仍有运行条目');
      // 全部 running 行必须唯一（normalizeRunning 收敛，非仅 limit(1) 非空）
      final runningRows = await deviceB.entries.allEntries();
      final runningCount =
          runningRows.where((e) => e.isRunning && !e.isDeleted).length;
      expect(runningCount, 1, reason: '归一化后运行条目唯一');
      // 未分配单例已确保
      expect((await deviceB.activities.unassignedActivity()).requireValue().id,
          isNotEmpty);
    });
  });

  group('FileInteropService（临时文件端到端）', () {
    test('导出→导入到另一设备', () async {
      final h = Harness2();
      final h2 = Harness2();
      try {
        final activity = await seedActivity(h, '互通活动');
        await h.entries.createManualEntry(
          activityId: activity.id,
          startAt: DateTime(2026, 8, 11, 9),
          endAt: DateTime(2026, 8, 11, 10),
          note: '互通测试',
        );

        // 直接编码（file_selector 对话框无法在测试中触发）
        final bundle = await h.syncBundle.exportBundle(sourceDeviceId: 'devA');
        final text = const SyncBundleCodec().encode(bundle);

        final dir = await Directory.systemTemp.createTemp('interop');
        try {
          final file = File('${dir.path}/export.timetrack.json');
          await file.writeAsString(text);
          final imported = const SyncBundleCodec().decode(
            await file.readAsString(),
          );
          await h2.syncBundle.mergeBundle(imported);
          await h2.syncBundle.normalizeAfterMerge();

          final activities2 = (await h2.activities.activities()).requireValue();
          expect(activities2.map((x) => x.id), contains(activity.id));
          final entries2 = await h2.entries.entriesForDay(DateTime(2026, 8, 11));
          expect(entries2.single.note, '互通测试');
        } finally {
          await dir.delete(recursive: true);
        }
      } finally {
        await h.close();
        await h2.close();
      }
    });
  });
}
