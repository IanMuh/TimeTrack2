import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/viewmodels/activity.dart';
import 'package:timetrack2/viewmodels/activity_category.dart';
import 'package:timetrack2/viewmodels/profile_settings.dart';
import 'package:timetrack2/viewmodels/time_entry.dart';

void main() {
  group('Activity', () {
    final base = Activity(
      id: 'a1',
      userId: 'u1',
      name: '工作',
      color: 0xff2563eb,
      isFavorite: true,
      updatedAt: DateTime.utc(2026, 8, 10, 4),
    );

    test('非必填字段缺失回退默认值（提供必填 updated_at）', () {
      final restored = Activity.fromMap({
        'id': 'x',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(restored.id, 'x');
      expect(restored.name, '');
      expect(restored.color, Activity.defaultColor);
      expect(restored.isFavorite, isFalse);
      expect(restored.deletedAt, isNull);
      expect(restored.isUnassigned, isFalse);
      expect(restored.isOneOff, isFalse);
    });

    test('非法类型容错：值类型错误时回退默认，不抛异常', () {
      final restored = Activity.fromMap({
        'id': 'x',
        'user_id': 123, // 数字 userId
        'name': 456, // 数字 name
        'color': 'red', // 字符串 color
        'is_favorite': '1', // 字符串布尔
        'updated_at': '2026-08-10T04:00:00Z',
        'deleted_at': '', // 非法软删时间
      });
      expect(restored.userId, isNull);
      expect(restored.name, '');
      expect(restored.color, Activity.defaultColor);
      expect(restored.isFavorite, isFalse);
      expect(restored.deletedAt, isNull);
      expect(restored.updatedAt.isAtSameMomentAs(DateTime.utc(2026, 8, 10, 4)),
          isTrue);
    });

    test('updated_at 缺失/非法 → FormatException（不伪造时间戳）', () {
      expect(() => Activity.fromMap({'id': 'x'}), throwsFormatException);
      expect(
        () => Activity.fromMap({'id': 'x', 'updated_at': 'not-a-date'}),
        throwsFormatException,
      );
      expect(
        () => Activity.fromMap({'id': 'x', 'updated_at': 12345}),
        throwsFormatException,
      );
    });

    test('id 含前后空白 → FormatException（不 trim 归一，防外键身份分裂）', () {
      // 外键侧（TimeEntry.activityId 等）走 readString 不 trim——若这里把
      // ' a1 ' 归一成 'a1'，同一包体会被拆成两个身份（关联悬空 + 重复活动）。
      // UUID 不含前后空白，这类输入只可能是脏数据，直接拒绝。
      const fields = {'updated_at': '2026-08-10T00:00:00.000000Z'};
      expect(
        () => Activity.fromMap({...fields, 'id': ' a1 '}),
        throwsFormatException,
      );
      expect(
        () => Activity.fromMap({...fields, 'id': '   '}),
        throwsFormatException,
      );
      // 正常 UUID 形态不受影响。
      expect(Activity.fromMap({...fields, 'id': 'a1'}).id, 'a1');
      // 构造器分支同样拒绝（fromMap 之外的旁路）。
      expect(
        () => Activity(
          id: ' a1 ',
          name: 'x',
          color: 0,
          isFavorite: false,
          updatedAt: DateTime.utc(2026),
        ),
        throwsArgumentError,
      );
    });

    test('clearUserId 可将 userId 置空', () {
      expect(base.copyWith(clearUserId: true).userId, isNull);
      expect(base.copyWith(userId: 'u2').userId, 'u2');
      expect(base.copyWith(userId: 'u2').copyWith(clearUserId: true).userId,
          isNull);
    });

    test('空 id 构造拒绝（debug 断言 AssertionError，release 硬校验 ArgumentError）', () {
      expect(
        () => Activity(
          id: '',
          name: 'x',
          color: 0,
          isFavorite: false,
          updatedAt: DateTime.utc(2026, 8, 10, 4),
        ),
        throwsA(anyOf(isA<AssertionError>(), isA<ArgumentError>())),
      );
    });

    test('is_unassigned / is_one_off 正例解析与 round-trip 保真', () {
      final restored = Activity.fromMap({
        'id': 'u1',
        'updated_at': '2026-08-10T04:00:00Z',
        'is_unassigned': 1,
        'is_one_off': 'true', // 字符串布尔同样识别
      });
      expect(restored.isUnassigned, isTrue);
      expect(restored.isOneOff, isTrue);
      // round-trip 保真（toMap → fromMap 保持标记）
      final back = Activity.fromMap(restored.toMap());
      expect(back.isUnassigned, isTrue);
      expect(back.isOneOff, isTrue);
    });

    test('round-trip：toMap → fromMap 保真', () {
      final deleted = base.copyWith(
        deletedAt: DateTime.utc(2026, 8, 11, 4),
      );
      final restored = Activity.fromMap(deleted.toMap());
      expect(restored.id, base.id);
      expect(restored.userId, base.userId, reason: 'user_id 序列化必须保真');
      expect(restored.name, base.name);
      expect(restored.color, base.color);
      expect(restored.isFavorite, base.isFavorite);
      // 时刻保真（忽略 UTC/本地表示差异）
      expect(restored.updatedAt.isAtSameMomentAs(base.updatedAt), isTrue);
      expect(restored.deletedAt!.isAtSameMomentAs(deleted.deletedAt!), isTrue);
      expect(restored.updatedAt.toUtc(), base.updatedAt.toUtc());
    });

    test('copyWith：clearDeletedAt 可恢复删除状态', () {
      final deleted = base.copyWith(deletedAt: DateTime.utc(2026, 8, 11));
      expect(deleted.isDeleted, isTrue);
      final restored = deleted.copyWith(clearDeletedAt: true);
      expect(restored.isDeleted, isFalse);
    });

    test('等值比较以 id 为准', () {
      expect(base, Activity.fromMap(base.toMap()));
      // 同一 id 视为同一实体（字段差异不影响相等性）
      expect(base == base.copyWith(name: '改名'), isTrue);
      // 不同 id 视为不同实体
      expect(
        base == Activity(
          id: 'other',
          name: '工作',
          color: 0xff2563eb,
          isFavorite: true,
          updatedAt: DateTime.utc(2026, 8, 10, 4),
        ),
        isFalse,
      );
    });
  });

  group('TimeEntry', () {
    final t1 = DateTime.utc(2026, 8, 10, 4, 0);
    final entry = TimeEntry(
      id: 'e1',
      userId: 'u1',
      activityId: 'a1',
      activityNameSnapshot: '工作',
      activityColorSnapshot: 0xff2563eb,
      startAt: t1,
      endAt: t1.add(const Duration(hours: 2)),
      note: '周会',
      deviceId: 'dev-1',
      updatedAt: t1,
    );

    test('缺键容错：activity_id 缺省为空串，不抛异常', () {
      final restored = TimeEntry.fromMap({
        'id': 'e',
        'start_at': '2026-08-10T04:00:00Z',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(restored.activityId, '');
      expect(restored.activityNameSnapshot, '');
      expect(restored.activityColorSnapshot, isNull);
      expect(restored.note, '');
      expect(restored.deviceId, 'unknown');
      expect(restored.endAt, isNull);
      expect(restored.isRunning, isTrue);
      // is_auto 缺键 → 回退 false（旧数据/旧 bundle 无此字段）。
      expect(restored.isAuto, isFalse, reason: 'is_auto 缺键容错回退 false');
    });

    test('is_auto 解析与 round-trip 保真（自动记录标记）', () {
      // 正例：true 解析 + round-trip 保真
      final auto = entry.copyWith(isAuto: true);
      final restored = TimeEntry.fromMap(auto.toMap());
      expect(restored.isAuto, isTrue, reason: 'is_auto=true 保真');
      // 数字 0/1 形态兼容（存储格式统一 0/1 数字与 true/false，readBool 兼容）
      final numeric = TimeEntry.fromMap({
        'id': 'e',
        'start_at': '2026-08-10T04:00:00Z',
        'updated_at': '2026-08-10T04:00:00Z',
        'is_auto': 1,
      });
      expect(numeric.isAuto, isTrue, reason: 'is_auto=1（数字）识别为 true');
      // 手动条目（缺省/显式 false）仍为 false
      final manual = entry.copyWith(isAuto: false);
      expect(TimeEntry.fromMap(manual.toMap()).isAuto, isFalse);
    });

    test('round-trip 保真（含快照与删除状态）', () {
      final withDeleted = entry.copyWith(
        deletedAt: DateTime.utc(2026, 8, 11, 4),
      );
      final restored = TimeEntry.fromMap(withDeleted.toMap());
      expect(restored.id, 'e1');
      expect(restored.userId, 'u1');
      expect(restored.activityId, 'a1');
      expect(restored.activityNameSnapshot, '工作');
      expect(restored.activityColorSnapshot, 0xff2563eb);
      expect(restored.startAt.isAtSameMomentAs(t1), isTrue);
      expect(
        restored.endAt!.isAtSameMomentAs(t1.add(const Duration(hours: 2))),
        isTrue,
      );
      expect(restored.note, '周会');
      expect(restored.deviceId, 'dev-1');
      expect(
        restored.updatedAt.isAtSameMomentAs(t1),
        isTrue,
        reason: 'LWW 冲突判定关键字段必须保真',
      );
      expect(restored.deletedAt!.isAtSameMomentAs(withDeleted.deletedAt!), isTrue);
      expect(restored.isRunning, isFalse);
    });

    test('isRunning / durationUntil / durationInWindow', () {
      final running = entry.copyWith(clearEndAt: true);
      expect(running.isRunning, isTrue);
      final now = t1.add(const Duration(minutes: 30));
      expect(running.durationUntil(now), const Duration(minutes: 30));

      // 窗口裁剪：仅统计窗口内时长
      final windowStart = t1.add(const Duration(minutes: 30));
      final windowEnd = t1.add(const Duration(minutes: 90));
      expect(
        entry.durationInWindow(
          windowStart: windowStart,
          windowEnd: windowEnd,
          now: now,
        ),
        const Duration(minutes: 60),
      );
    });

    test('overlaps 半开区间 + 运行中视为无限', () {
      final other = TimeEntry(
        id: 'e2',
        activityId: 'a2',
        startAt: t1.add(const Duration(minutes: 90)),
        endAt: t1.add(const Duration(hours: 3)),
        deviceId: 'dev-1',
        updatedAt: t1,
      );
      expect(entry.overlaps(other), isTrue);
      expect(other.overlaps(entry), isTrue);

      // 首尾相接（endAt == 另一条 startAt）不重叠
      final adjacent = TimeEntry(
        id: 'e3',
        activityId: 'a2',
        startAt: t1.add(const Duration(hours: 2)),
        endAt: t1.add(const Duration(hours: 3)),
        deviceId: 'dev-1',
        updatedAt: t1,
      );
      expect(entry.overlaps(adjacent), isFalse);

      // 运行中条目与之后任何条目重叠
      final running = entry.copyWith(clearEndAt: true);
      expect(running.overlaps(adjacent), isTrue);
      // 双运行条目互相重叠
      final otherRunning = adjacent.copyWith(clearEndAt: true);
      expect(running.overlaps(otherRunning), isTrue);
      // 反向边界：运行中条目与在其 startAt 之前已结束的历史条目不重叠（+∞ 语义不误读为"与一切重叠"）
      final history = TimeEntry(
        id: 'e4',
        activityId: 'a2',
        startAt: t1.subtract(const Duration(hours: 2)),
        endAt: t1.subtract(const Duration(hours: 1)),
        deviceId: 'dev-1',
        updatedAt: t1,
      );
      expect(running.overlaps(history), isFalse);
      // durationUntil：now 早于 startAt → Duration.zero
      expect(
        running.durationUntil(t1.subtract(const Duration(hours: 1))),
        Duration.zero,
      );
    });

    test('start_at 缺失/无时区偏移/非法 → FormatException（不伪造时间戳）', () {
      expect(
        () => TimeEntry.fromMap({'id': 'e', 'activity_id': 'a1'}),
        throwsFormatException,
      );
      expect(
        () => TimeEntry.fromMap({'id': 'e', 'start_at': 'not-a-date'}),
        throwsFormatException,
      );
      expect(
        () => TimeEntry.fromMap({'id': 'e', 'start_at': 12345}),
        throwsFormatException,
      );
      // 无时区偏移的时间串视为非法（跨设备解释不一致）
      expect(
        () => TimeEntry.fromMap({'id': 'e', 'start_at': '2026-08-10T04:00:00'}),
        throwsFormatException,
      );
    });

    test('end_at 早于 start_at → FormatException（脏数据严格拒绝）', () {
      expect(
        () => TimeEntry.fromMap({
          'id': 'e',
          'start_at': '2026-08-10T04:00:00Z',
          'end_at': '2026-08-10T02:00:00Z',
          'updated_at': '2026-08-10T04:00:00Z',
        }),
        throwsFormatException,
      );
      // 直接构造：debug 下断言 AssertionError，release 下构造体硬校验 ArgumentError
      expect(
        () => TimeEntry(
          id: 'e',
          activityId: 'a1',
          startAt: DateTime.utc(2026, 8, 10, 4),
          endAt: DateTime.utc(2026, 8, 10, 2),
          deviceId: 'dev',
          updatedAt: DateTime.utc(2026, 8, 10, 4),
        ),
        throwsA(anyOf(isA<AssertionError>(), isA<ArgumentError>())),
      );
      // end_at == start_at 允许（零长段不视为脏数据）
      final same = TimeEntry.fromMap({
        'id': 'e',
        'start_at': '2026-08-10T04:00:00Z',
        'end_at': '2026-08-10T04:00:00Z',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(same.endAt, isNotNull);
    });

    test('updated_at 缺失或非法 → FormatException（LWW 冲突判定关键字段）', () {
      final base = {
        'id': 'e',
        'start_at': '2026-08-10T04:00:00Z',
      };
      expect(() => TimeEntry.fromMap(base), throwsFormatException);
      expect(
        () => TimeEntry.fromMap({...base, 'updated_at': 'not-a-date'}),
        throwsFormatException,
      );
      expect(
        () => TimeEntry.fromMap({...base, 'updated_at': 12345}),
        throwsFormatException,
      );
    });

    test('非法类型容错：非关键字段类型错误回退默认，不抛异常', () {
      final restored = TimeEntry.fromMap({
        'id': 'e',
        'user_id': 123,
        'activity_id': 456,
        'activity_name': 789,
        'note': 999,
        'start_at': '2026-08-10T04:00:00Z',
        'updated_at': '2026-08-10T04:00:00Z',
        'end_at': null, // 缺失/null → 运行中
      });
      expect(restored.userId, isNull);
      expect(restored.activityId, '');
      expect(restored.activityNameSnapshot, '');
      expect(restored.note, '');
      expect(restored.endAt, isNull);
      expect(restored.isRunning, isTrue);
    });

    test('end_at 非 null 但非法（空串/无偏移/损坏）→ FormatException，不静默当运行中', () {
      final base = {
        'id': 'e',
        'start_at': '2026-08-10T04:00:00Z',
        'updated_at': '2026-08-10T04:00:00Z',
      };
      // 空串 / 无时区偏移 / 非法字符串 → 抛错（已结束条目不应被误判为运行中）
      expect(() => TimeEntry.fromMap({...base, 'end_at': ''}),
          throwsFormatException);
      expect(
        () => TimeEntry.fromMap({...base, 'end_at': '2026-08-10T05:00:00'}),
        throwsFormatException,
        reason: '无时区偏移的 end_at 非法',
      );
      expect(
        () => TimeEntry.fromMap({...base, 'end_at': 'not-a-date'}),
        throwsFormatException,
      );
    });

    test('时间窗边界：运行中裁剪 / now 早于 startAt / 反向窗口 / 窗口全外', () {
      final running = entry.copyWith(clearEndAt: true);
      final now = t1.add(const Duration(hours: 1));

      // 运行中条目：窗口内只统计到 now（t1+1h）为止 → [t1+30m, t1+60m] = 30 分钟
      expect(
        running.durationInWindow(
          windowStart: t1.add(const Duration(minutes: 30)),
          windowEnd: t1.add(const Duration(minutes: 90)),
          now: now,
        ),
        const Duration(minutes: 30),
      );

      // 窗口完全在条目开始之前结束 → 0
      expect(
        entry.durationInWindow(
          windowStart: t1.subtract(const Duration(hours: 2)),
          windowEnd: t1.subtract(const Duration(hours: 1)),
          now: now,
        ),
        Duration.zero,
      );

      // 反向/零长窗口 → 0
      expect(
        entry.durationInWindow(
          windowStart: t1.add(const Duration(hours: 1)),
          windowEnd: t1,
          now: now,
        ),
        Duration.zero,
      );
      expect(
        entry.durationInWindow(
          windowStart: t1,
          windowEnd: t1,
          now: now,
        ),
        Duration.zero,
      );

      // 窗口完全在条目之后 → 0
      expect(
        entry.durationInWindow(
          windowStart: t1.add(const Duration(hours: 5)),
          windowEnd: t1.add(const Duration(hours: 6)),
          now: now,
        ),
        Duration.zero,
      );

      // 窗口完全覆盖条目 → 全时长
      expect(
        entry.durationInWindow(
          windowStart: t1.subtract(const Duration(hours: 1)),
          windowEnd: t1.add(const Duration(hours: 3)),
          now: now,
        ),
        const Duration(hours: 2),
      );

      // 运行中条目：now 晚于 windowEnd → 裁剪到 windowEnd
      final lateNow = t1.add(const Duration(hours: 3));
      expect(
        running.durationInWindow(
          windowStart: t1.add(const Duration(minutes: 30)),
          windowEnd: t1.add(const Duration(hours: 2)),
          now: lateNow,
        ),
        const Duration(minutes: 90),
      );
      // 运行中条目：now 早于 windowStart → 0
      expect(
        running.durationInWindow(
          windowStart: t1.add(const Duration(minutes: 30)),
          windowEnd: t1.add(const Duration(hours: 2)),
          now: t1.add(const Duration(minutes: 10)),
        ),
        Duration.zero,
      );
    });

    test('等值语义：同 id 相等、异 id 不等、hashCode 一致', () {
      expect(entry, TimeEntry.fromMap(entry.toMap()));
      expect(entry.hashCode, TimeEntry.fromMap(entry.toMap()).hashCode);
      final renamed = entry.copyWith(activityNameSnapshot: '改名');
      expect(entry == renamed, isTrue, reason: '同 id 视为同一实体（字段差异不影响）');
      final otherId = entry.copyWith(id: 'other');
      expect(entry == otherId, isFalse);
    });

    test('durationUntil：now 早于 startAt 时运行中条目返回 Duration.zero', () {
      // 已结束条目：now 无关，返回完整时长
      expect(entry.durationUntil(t1.subtract(const Duration(hours: 1))),
          const Duration(hours: 2));
      // 运行中条目：now 早于 startAt → 0
      final running = entry.copyWith(clearEndAt: true);
      expect(
        running.durationUntil(t1.subtract(const Duration(hours: 1))),
        Duration.zero,
      );
    });

    test('clearUserId 可将 userId 置空', () {
      expect(entry.copyWith(clearUserId: true).userId, isNull);
      expect(entry.copyWith(userId: 'u2').userId, 'u2');
    });
  });

  group('ActivityCategory（层级）', () {
    test('parentId 缺键容错：缺省为 null（顶级）', () {
      final restored = ActivityCategory.fromMap({
        'id': 'c1',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(restored.parentId, isNull);
      expect(restored.name, '');
      expect(restored.deletedAt, isNull);
    });

    test('updated_at 缺失/非法 → FormatException（不伪造时间戳）', () {
      expect(() => ActivityCategory.fromMap({'id': 'c1'}), throwsFormatException);
      expect(
        () => ActivityCategory.fromMap({
          'id': 'c1',
          'updated_at': 'not-a-date',
        }),
        throwsFormatException,
      );
      expect(
        () => ActivityCategory.fromMap({'id': 'c1', 'updated_at': 12345}),
        throwsFormatException,
      );
    });

    test('自引用防御：parentId == id 抛错（debug 断言 + fromMap 校验）', () {
      // fromMap 显式校验
      expect(
        () => ActivityCategory.fromMap({
          'id': 'c1',
          'parent_id': 'c1',
          'updated_at': '2026-08-10T04:00:00Z',
        }),
        throwsFormatException,
      );
      // 直接构造：debug 下断言 AssertionError，release 下构造体硬校验 ArgumentError
      expect(
        () => ActivityCategory(
          id: 'c1',
          name: 'x',
          color: 0,
          updatedAt: DateTime.utc(2026, 8, 10, 4),
          parentId: 'c1',
        ),
        throwsA(anyOf(isA<AssertionError>(), isA<ArgumentError>())),
      );
      // copyWith 旁路：无 assert，直接抛 ArgumentError
      final category = ActivityCategory(
        id: 'c1',
        name: 'x',
        color: 0,
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      expect(
        () => category.copyWith(id: 'c1', parentId: 'c1'),
        throwsArgumentError,
      );
    });

    test('空白 parentId 归一化为 null（顶级）', () {
      final fromWhitespace = ActivityCategory.fromMap({
        'id': 'c1',
        'parent_id': '   ',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(fromWhitespace.parentId, isNull);
      final fromEmpty = ActivityCategory.fromMap({
        'id': 'c1',
        'parent_id': '',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(fromEmpty.parentId, isNull);
    });

    test('id 归一化：trim 参与自引用检测、纯空白 id 抛错、round-trip 身份一致', () {
      // id 带周围空白且 parent_id 指向 trim 后同值 → 自引用抛错（归一化后判定）
      expect(
        () => ActivityCategory.fromMap({
          'id': ' c1 ',
          'parent_id': 'c1',
          'updated_at': '2026-08-10T04:00:00Z',
        }),
        throwsFormatException,
      );
      // 纯空白 id → 抛错
      expect(
        () => ActivityCategory.fromMap({
          'id': '   ',
          'updated_at': '2026-08-10T04:00:00Z',
        }),
        throwsFormatException,
      );
      // round-trip 身份一致：toMap 写路径同样 trim
      final category = ActivityCategory.fromMap({
        'id': ' c1 ',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(category.id, 'c1');
      final roundTrip = ActivityCategory.fromMap(category.toMap());
      expect(roundTrip.id, 'c1');
      expect(category.toMap()['id'], 'c1');
      // 直接构造带空白 id → 构造器归一化（内存对象身份与存储主键一致）
      final direct = ActivityCategory(
        id: ' c2 ',
        name: 'x',
        color: 0,
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      expect(direct.id, 'c2');
      // 构造器归一化后自引用判定同样生效（id 与 parentId 归一化一致）
      expect(
        () => ActivityCategory(
          id: ' c3 ',
          name: 'x',
          color: 0,
          updatedAt: DateTime.utc(2026, 8, 10, 4),
          parentId: 'c3',
        ),
        throwsA(anyOf(isA<AssertionError>(), isA<ArgumentError>())),
      );
      // 空白 parentId 同样归一化后参与自引用判定（绕过检测的旁路被封死）
      expect(
        () => ActivityCategory(
          id: 'c4',
          name: 'x',
          color: 0,
          updatedAt: DateTime.utc(2026, 8, 10, 4),
          parentId: ' c4 ',
        ),
        throwsA(anyOf(isA<AssertionError>(), isA<ArgumentError>())),
      );
      // 空白 parentId 归一化为 null（顶级）
      final parentless = ActivityCategory(
        id: 'c5',
        name: 'x',
        color: 0,
        updatedAt: DateTime.utc(2026, 8, 10, 4),
        parentId: '   ',
      );
      expect(parentless.parentId, isNull);
    });

    test('parentId round-trip 保真', () {
      final category = ActivityCategory(
        id: 'c2',
        userId: 'u1',
        name: '项目A',
        color: 0xff0f766e,
        parentId: 'c1',
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      final restored = ActivityCategory.fromMap(category.toMap());
      expect(restored.parentId, 'c1');
      expect(restored.id, 'c2');
    });

    test('copyWith clearParentId 可升为顶级', () {
      final child = ActivityCategory.fromMap({
        'id': 'c',
        'parent_id': 'p',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(child.copyWith(clearParentId: true).parentId, isNull);
    });

    test('非法类型容错 + clearUserId', () {
      final restored = ActivityCategory.fromMap({
        'id': 'c1',
        'user_id': 123,
        'name': 456,
        'color': 'red',
        'parent_id': 789,
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(restored.userId, isNull);
      expect(restored.name, '');
      expect(restored.color, ActivityCategory.defaultColor);
      expect(restored.parentId, isNull);
      expect(restored.copyWith(clearUserId: true).userId, isNull);
      expect(
        restored.copyWith(userId: 'u2').copyWith(clearUserId: true).userId,
        isNull,
      );
    });
  });

  group('ActivityCategoryLink', () {
    test('缺键容错 + isPrimary/sortOrder 默认值', () {
      final restored = ActivityCategoryLink.fromMap({
        'id': 'l1',
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(restored.activityId, '');
      expect(restored.categoryId, '');
      expect(restored.isPrimary, isFalse);
      expect(restored.sortOrder, 0);
    });

    test('updated_at 缺失/非法 → FormatException', () {
      expect(
        () => ActivityCategoryLink.fromMap({'id': 'l1'}),
        throwsFormatException,
      );
      expect(
        () => ActivityCategoryLink.fromMap({
          'id': 'l1',
          'updated_at': 'not-a-date',
        }),
        throwsFormatException,
      );
    });

    test('round-trip 保真', () {
      final link = ActivityCategoryLink(
        id: 'l1',
        userId: 'u1',
        activityId: 'a1',
        categoryId: 'c1',
        isPrimary: true,
        sortOrder: 0,
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      final restored = ActivityCategoryLink.fromMap(link.toMap());
      expect(restored.id, 'l1');
      expect(restored.userId, 'u1');
      expect(restored.activityId, 'a1');
      expect(restored.categoryId, 'c1');
      expect(restored.isPrimary, isTrue);
      expect(restored.sortOrder, 0);
      expect(
        restored.updatedAt.isAtSameMomentAs(DateTime.utc(2026, 8, 10, 4)),
        isTrue,
        reason: 'LWW 冲突判定关键字段必须保真',
      );
    });
  });

  group('ProfileSettings', () {
    test('defaults 使用默认提醒参数', () {
      final defaults = ProfileSettings.defaults();
      expect(defaults.reminderMinutes, 45);
      expect(defaults.reminderIntervalMinutes, 10);
      expect(defaults.reminderMethod, ReminderMethod.dialog);
      expect(defaults.reminderTimeOfDayMinutes, 540);
      expect(defaults.mergeNeighborThresholdMinutes, 1);
      expect(defaults.timezone, isNotEmpty);
    });

    test('缺键容错：全部缺失回退默认（提供必填 updated_at）', () {
      final restored = ProfileSettings.fromMap({
        'updated_at': '2026-08-10T04:00:00Z',
      });
      expect(restored.reminderMinutes, 45);
      expect(restored.reminderIntervalMinutes, 10);
      expect(restored.reminderMethod, ReminderMethod.dialog);
      expect(restored.reminderTimeOfDayMinutes, 540);
      expect(restored.mergeNeighborThresholdMinutes, 1);
    });

    test('updated_at 缺失 → FormatException', () {
      expect(() => ProfileSettings.fromMap(const {}), throwsFormatException);
    });

    test('损坏数值容错：钳制到合法范围', () {
      final restored = ProfileSettings.fromMap({
        'updated_at': '2026-08-10T04:00:00Z',
        'reminder_minutes': -5, // 钳制到 1
        'reminder_interval_minutes': 0, // 钳制到 1
        'reminder_time_of_day_minutes': 9999, // 钳制到 23*60+59
        'merge_neighbor_threshold_minutes': -3, // 钳制到 0
      });
      expect(restored.reminderMinutes, 1);
      expect(restored.reminderIntervalMinutes, 1);
      expect(restored.reminderTimeOfDayMinutes, 23 * 60 + 59);
      expect(restored.mergeNeighborThresholdMinutes, 0);
    });

    test('值相等语义：逐字段比较（供变更检测）', () {
      final settings = ProfileSettings(
        userId: 'u1',
        reminderMinutes: 30,
        reminderIntervalMinutes: 15,
        reminderMethod: ReminderMethod.banner,
        reminderTimeOfDayMinutes: 600,
        mergeNeighborThresholdMinutes: 3,
        timezone: 'CST',
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      // 字段全同视为相等
      expect(settings, settings.copyWith(reminderMinutes: 30));
      expect(settings.hashCode, settings.copyWith(reminderMinutes: 30).hashCode);
      // 任一参与 ==/hashCode 的字段不同都应视为不相等
      expect(settings == settings.copyWith(reminderMinutes: 60), isFalse);
      expect(settings == settings.copyWith(reminderIntervalMinutes: 30), isFalse);
      expect(settings == settings.copyWith(reminderMethod: ReminderMethod.silent),
          isFalse);
      expect(settings == settings.copyWith(reminderTimeOfDayMinutes: 700), isFalse);
      expect(settings == settings.copyWith(mergeNeighborThresholdMinutes: 5),
          isFalse);
      expect(settings == settings.copyWith(timezone: 'UTC'), isFalse);
      expect(
        settings == settings.copyWith(updatedAt: DateTime.utc(2026, 8, 11, 4)),
        isFalse,
      );
      // 可空字段 userId：null vs 'u2'
      expect(settings == settings.copyWith(userId: 'u2'), isFalse);
      expect(settings == settings.copyWith(clearUserId: true), isFalse);
    });

    test('copyWith 钳制：release 下同样保证数值不变量', () {
      final settings = ProfileSettings(
        timezone: 'CST',
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      final clamped = settings.copyWith(
        reminderMinutes: 0, // 钳制到 1
        reminderIntervalMinutes: 99999, // 钳制到 maxReminderMinutes
        reminderTimeOfDayMinutes: -10, // 钳制到 0
        mergeNeighborThresholdMinutes: -3, // 钳制到 0
      );
      expect(clamped.reminderMinutes, 1);
      expect(clamped.reminderIntervalMinutes, ProfileSettings.maxReminderMinutes);
      expect(clamped.reminderTimeOfDayMinutes, 0);
      expect(clamped.mergeNeighborThresholdMinutes, 0);
    });

    test('timezone 空串/空白回退当前时区（防损坏数据持久化空值）', () {
      final expected = DateTime.now().timeZoneName;
      final fromEmpty = ProfileSettings.fromMap({
        'updated_at': '2026-08-10T04:00:00Z',
        'timezone': '',
      });
      expect(fromEmpty.timezone, expected);
      final fromWhitespace = ProfileSettings.fromMap({
        'updated_at': '2026-08-10T04:00:00Z',
        'timezone': '   ',
      });
      expect(fromWhitespace.timezone, expected);
      final copied = fromEmpty.copyWith(timezone: '');
      expect(copied.timezone, expected);
      // 直接构造空 timezone：debug 下断言 AssertionError，release 下构造体硬校验 ArgumentError
      expect(
        () => ProfileSettings(
          timezone: '',
          updatedAt: DateTime.utc(2026, 8, 10, 4),
        ),
        throwsA(anyOf(isA<AssertionError>(), isA<ArgumentError>())),
      );
    });

    test('clearUserId 可将 userId 置空', () {
      final settings = ProfileSettings(
        userId: 'u1',
        timezone: 'CST',
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      expect(settings.copyWith(clearUserId: true).userId, isNull);
      expect(settings.copyWith(userId: 'u2').userId, 'u2');
      expect(
        settings.copyWith(userId: 'u2').copyWith(clearUserId: true).userId,
        isNull,
      );
    });

    test('round-trip 保真 + ReminderMethod 存储值', () {
      final settings = ProfileSettings(
        userId: 'u1',
        reminderMinutes: 30,
        reminderIntervalMinutes: 15,
        reminderMethod: ReminderMethod.banner,
        reminderTimeOfDayMinutes: 600,
        mergeNeighborThresholdMinutes: 3,
        timezone: 'CST',
        updatedAt: DateTime.utc(2026, 8, 10, 4),
      );
      final map = settings.toMap();
      expect(map['reminder_method'], 'banner');
      final restored = ProfileSettings.fromMap(map);
      expect(restored.userId, 'u1');
      expect(restored.reminderMinutes, 30);
      expect(restored.reminderIntervalMinutes, 15);
      expect(restored.reminderMethod, ReminderMethod.banner);
      expect(restored.reminderTimeOfDayMinutes, 600);
      expect(restored.mergeNeighborThresholdMinutes, 3);
      expect(restored.timezone, 'CST');
      expect(
        restored.updatedAt.isAtSameMomentAs(DateTime.utc(2026, 8, 10, 4)),
        isTrue,
        reason: 'LWW 冲突判定关键字段必须保真',
      );
      // 未知/缺失/空串存储值回退 dialog
      expect(ReminderMethod.fromStorageValue('unknown'), ReminderMethod.dialog);
      expect(ReminderMethod.fromStorageValue(null), ReminderMethod.dialog);
      expect(ReminderMethod.fromStorageValue(''), ReminderMethod.dialog);
      expect(ReminderMethod.fromStorageValue(123), ReminderMethod.dialog,
          reason: '非字符串值也容错回退');
    });
  });
  group('TimeEntry.copyWith 互斥组合（release 下同样抛错）', () {
    final t0 = DateTime(2026, 8, 10, 9);
    final t1 = DateTime(2026, 8, 10, 10);
    TimeEntry base() => TimeEntry(
          id: 'e1',
          activityId: 'a1',
          activityNameSnapshot: 'A',
          startAt: t0,
          note: '',
          deviceId: 'd',
          updatedAt: t0,
        );

    test('clear 标志与对应值同时给出 → ArgumentError（不静默丢弃）', () {
      expect(() => base().copyWith(clearEndAt: true, endAt: t1),
          throwsArgumentError);
      expect(() => base().copyWith(clearUserId: true, userId: 'u2'),
          throwsArgumentError);
      expect(() => base().copyWith(
          clearActivityColorSnapshot: true, activityColorSnapshot: 1),
          throwsArgumentError);
      expect(() => base().copyWith(clearDeletedAt: true, deletedAt: t1),
          throwsArgumentError);
    });

    test('仅 clear 标志（无值）→ 正常清空', () {
      final withEnd = base().copyWith(endAt: t1);
      expect(withEnd.endAt, t1);
      expect(withEnd.copyWith(clearEndAt: true).endAt, isNull);
    });
  });
}
