import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/viewmodels/profile_settings.dart';
import 'package:timetrack2/viewmodels/tracking_rule.dart';

/// ProfileSettings 批次 4 新增通用偏好字段（schema v3）：
/// 往返序列化 / 默认值 / copyWith 钳制 / 缺键容错（旧互通文件与同步行）。
void main() {
  group('ProfileSettings v3 通用偏好', () {
    test('默认值：浅色主题/周一起始/24 时制/25 分钟/快速提醒开/后台关', () {
      final s = ProfileSettings.defaults();
      expect(s.themeMode, ThemeModeSetting.light);
      expect(s.weekStartDay, 1);
      expect(s.use24HourFormat, isTrue);
      expect(s.defaultRecordMinutes, 25);
      expect(s.quickReminderEnabled, isTrue);
      expect(s.backgroundTrackingEnabled, isFalse);
    });

    test('toMap/fromMap 往返保留全部新字段', () {
      final now = DateTime.utc(2026, 8, 23, 8);
      final s = ProfileSettings(
        themeMode: ThemeModeSetting.system,
        weekStartDay: 7,
        use24HourFormat: false,
        defaultRecordMinutes: 45,
        quickReminderEnabled: false,
        backgroundTrackingEnabled: true,
        timezone: 'CST',
        updatedAt: now,
      );
      final restored = ProfileSettings.fromMap(s.toMap());
      expect(restored.themeMode, ThemeModeSetting.system);
      expect(restored.weekStartDay, 7);
      expect(restored.use24HourFormat, isFalse);
      expect(restored.defaultRecordMinutes, 45);
      expect(restored.quickReminderEnabled, isFalse);
      expect(restored.backgroundTrackingEnabled, isTrue);
    });

    test('fromMap 缺键容错（旧版本互通文件）：布尔默认 true 的字段不丢', () {
      // use_24_hour_format/quick_reminder_enabled 默认 true——readBool 缺键
      // 恒回退 false，缺键必须走显式默认值分支（丢失会静默翻转用户偏好）。
      final now = DateTime.utc(2026, 8, 23, 8).toIso8601String();
      final restored = ProfileSettings.fromMap({
        'timezone': 'CST',
        'updated_at': now,
      });
      expect(restored.use24HourFormat, isTrue);
      expect(restored.quickReminderEnabled, isTrue);
      expect(restored.backgroundTrackingEnabled, isFalse);
      expect(restored.themeMode, ThemeModeSetting.light);
      expect(restored.weekStartDay, 1);
      expect(restored.defaultRecordMinutes, 25);
    });

    test('fromMap 损坏数据钳制：weekStartDay 越界回退合法域', () {
      final now = DateTime.utc(2026, 8, 23, 8).toIso8601String();
      final restored = ProfileSettings.fromMap({
        'week_start_day': 99,
        'default_record_minutes': 0,
        'timezone': 'CST',
        'updated_at': now,
      });
      expect(restored.weekStartDay, 7);
      expect(restored.defaultRecordMinutes, 1);
    });

    test('copyWith 钳制（release 无 assert 兜底）+ 未知主题值回退浅色', () {
      final base = ProfileSettings.defaults();
      expect(base.copyWith(weekStartDay: 0).weekStartDay, 1);
      expect(ThemeModeSetting.fromStorageValue('neon'), ThemeModeSetting.light);
      expect(ThemeModeSetting.fromStorageValue(null), ThemeModeSetting.light);
      expect(ThemeModeSetting.fromStorageValue('dark'), ThemeModeSetting.dark);
    });
  });

  group('TrackingRule.enabled（schema v3）', () {
    test('默认 true + toMap/fromMap 往返 + 缺键回退 true', () {
      final rule = TrackingRule.fromMap(const {
        'id': 'r1',
        'pattern': 'code.exe',
        'match_kind': 'process',
        'activity_id': 'a1',
        'updated_at': '2026-08-23T08:00:00.000Z',
      });
      expect(rule.enabled, isTrue, reason: '缺键（旧互通文件）回退 true');
      final disabled = rule.copyWith(enabled: false);
      expect(disabled.enabled, isFalse);
      final restored = TrackingRule.fromMap(disabled.toMap());
      expect(restored.enabled, isFalse, reason: '显式 false 往返不丢');
      expect(disabled.id, rule.id, reason: '启停是字段级变更不改 id');
    });
  });

  group('常驻指标 pinnedMetrics（schema v5）', () {
    test('默认值 = 只含活动数一项', () {
      expect(
        ProfileSettings.defaultPinnedMetrics,
        [const PinnedMetric(MetricKind.activityCount)],
      );
    });

    test('PinnedMetric JSON 往返（含 targetId）', () {
      const metrics = [
        PinnedMetric(MetricKind.activityCount),
        PinnedMetric(MetricKind.categoryDuration, targetId: 'c1'),
        PinnedMetric(MetricKind.activityDuration, targetId: 'a1'),
      ];
      final encoded = PinnedMetric.encodeList(metrics);
      expect(PinnedMetric.decodeList(encoded), metrics);
    });

    test('key 区分同类不同目标', () {
      const a = PinnedMetric(MetricKind.categoryDuration, targetId: 'c1');
      const b = PinnedMetric(MetricKind.categoryDuration, targetId: 'c2');
      expect(a.key, isNot(b.key));
      expect(a == b, isFalse);
    });

    test('脏数据逐项跳过：未知 kind / 缺 targetId / 非 JSON / 重复键', () {
      expect(PinnedMetric.decodeList('not json'), isEmpty);
      expect(PinnedMetric.decodeList('{"a":1}'), isEmpty);
      expect(PinnedMetric.decodeList(null), isEmpty);
      expect(PinnedMetric.decodeList('[]'), isEmpty);

      final mixed = PinnedMetric.decodeList(
        '[{"kind":"unknown"},'
        '{"kind":"category_duration"},'
        '{"kind":"activity_count"},'
        '{"kind":"activity_count"}]',
      );
      // 只剩一条 activity_count（未知 kind 丢弃、缺 targetId 丢弃、重复去重）。
      expect(mixed, [const PinnedMetric(MetricKind.activityCount)]);
    });

    test('toMap/fromMap 往返；缺键回退空列表（不套默认值）', () {
      final settings = ProfileSettings.defaults().copyWith(
        pinnedMetrics: const [
          PinnedMetric(MetricKind.totalDuration),
          PinnedMetric(MetricKind.categoryDuration, targetId: 'c1'),
        ],
        updatedAt: DateTime.utc(2026, 12, 1),
      );
      final restored = ProfileSettings.fromMap(settings.toMap());
      expect(restored.pinnedMetrics, settings.pinnedMetrics);

      // 旧版本互通文件缺该键：视为「用户还没配过」，由前端兜底，而非硬塞默认。
      final legacy = Map<String, Object?>.from(settings.toMap())
        ..remove('pinned_metrics');
      expect(ProfileSettings.fromMap(legacy).pinnedMetrics, isEmpty);
    });

    test('copyWith 复制为不可变列表 + 受上限截断', () {
      final many = List.generate(
        ProfileSettings.maxPinnedMetrics + 5,
        (i) => PinnedMetric(
          MetricKind.categoryDuration,
          targetId: 'c$i',
        ),
      );
      final settings = ProfileSettings.defaults().copyWith(
        pinnedMetrics: many,
      );
      expect(settings.pinnedMetrics, hasLength(ProfileSettings.maxPinnedMetrics));
      expect(
        () => settings.pinnedMetrics.add(
          const PinnedMetric(MetricKind.activityCount),
        ),
        throwsUnsupportedError,
      );
    });

    test('== 逐项比较列表内容（不同实例同内容视为相等）', () {
      final a = ProfileSettings.defaults().copyWith(
        pinnedMetrics: const [
          PinnedMetric(MetricKind.activityDuration, targetId: 'a1'),
        ],
      );
      final b = a.copyWith();
      expect(a.pinnedMetrics, isNot(same(b.pinnedMetrics)));
      expect(a, b, reason: '内容相同即相等（updatedAt 相同）');
    });
  });
}
