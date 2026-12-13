import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/utils/day_metrics.dart';
import 'package:timetrack2/viewmodels/profile_settings.dart';
import 'package:timetrack2/viewmodels/time_entry.dart';

/// 常驻指标求值口径（`computePinnedMetrics`）。
///
/// 重点锁三条语义：
/// 1. **不随筛选联动**——纯函数只吃全量条目，没有筛选参数；
/// 2. **分类指标含子孙分类**（scope = 自身 + descendants）；
/// 3. **目标失效显示占位**（resolved=false），不静默消失。
///
/// **覆盖边界（如实声明）**：第 1 条在本文件**无法被真正验证**——
/// `computePinnedMetrics` 签名本就没有筛选参数，测试怎么写都恒真。真正需要
/// 防的回归在调用侧（今日页是否把「筛选后的条目」传给本函数），由
/// `test/ui/timer_today_test.dart` 的「常驻指标不随分类筛选变化」守护。
void main() {
  final day0 = DateTime(2026, 12, 1);

  TimeEntry entry({
    required String id,
    required String activityId,
    required DateTime start,
    required DateTime end,
    String name = 'act',
  }) {
    return TimeEntry(
      id: id,
      activityId: activityId,
      activityNameSnapshot: name,
      startAt: start,
      endAt: end,
      deviceId: 'test',
      updatedAt: end,
    );
  }

  /// 默认查询桩：categoryIdsOfActivity 由 Map 提供，descendantsOf 由 Map 提供。
  List<MetricValue> compute(
    List<TimeEntry> entries,
    List<PinnedMetric> pinned, {
    Map<String, Set<String>> activityCategories = const {},
    Map<String, Set<String>> descendants = const {},
    Set<String> knownCategories = const {},
    Set<String> knownActivities = const {},
    String? unassigned = 'unassigned',
  }) {
    return computePinnedMetrics(
      entries,
      dayStart: day0,
      now: day0.add(const Duration(hours: 23)),
      pinned: pinned,
      categoryIdsOfActivity: (id) => activityCategories[id] ?? const {},
      descendantsOf: (id) => descendants[id] ?? const {},
      knownCategoryIds: knownCategories,
      knownActivityIds: knownActivities,
      unassignedActivityId: unassigned,
    );
  }

  group('内置指标', () {
    test('activityCount 按活动去重（3 条记录分属 2 个活动 → 2）', () {
      final entries = [
        entry(
          id: 'e1',
          activityId: 'a1',
          start: day0.add(const Duration(hours: 8)),
          end: day0.add(const Duration(hours: 9)),
        ),
        entry(
          id: 'e2',
          activityId: 'a1',
          start: day0.add(const Duration(hours: 10)),
          end: day0.add(const Duration(hours: 11)),
        ),
        entry(
          id: 'e3',
          activityId: 'a2',
          start: day0.add(const Duration(hours: 12)),
          end: day0.add(const Duration(hours: 13)),
        ),
      ];
      final out = compute(entries, const [
        PinnedMetric(MetricKind.activityCount),
      ]);
      expect(out.single.resolved, isTrue);
      expect(out.single.count, 2);
    });

    test('totalDuration 累加全部条目（含未分配）', () {
      final entries = [
        entry(
          id: 'e1',
          activityId: 'a1',
          start: day0.add(const Duration(hours: 8)),
          end: day0.add(const Duration(hours: 9)),
        ),
        entry(
          id: 'e2',
          activityId: 'unassigned',
          start: day0.add(const Duration(hours: 9)),
          end: day0.add(const Duration(hours: 10)),
        ),
      ];
      final out = compute(entries, const [
        PinnedMetric(MetricKind.totalDuration),
        PinnedMetric(MetricKind.restDuration),
      ]);
      expect(out[0].duration, const Duration(hours: 2));
      expect(out[1].duration, const Duration(hours: 1));
    });

    test('跨零点条目按当日边界裁剪', () {
      final entries = [
        // 前一天 23:00 → 当天 01:00：当日只算 1 小时。
        entry(
          id: 'e1',
          activityId: 'a1',
          start: day0.subtract(const Duration(hours: 1)),
          end: day0.add(const Duration(hours: 1)),
        ),
      ];
      final out = compute(entries, const [
        PinnedMetric(MetricKind.totalDuration),
      ]);
      expect(out.single.duration, const Duration(hours: 1));
    });

    test('当日无有效时长的条目不计入活动数', () {
      final entries = [
        // 完全落在前一天（当日交集为 0）。
        entry(
          id: 'e1',
          activityId: 'a1',
          start: day0.subtract(const Duration(hours: 5)),
          end: day0.subtract(const Duration(hours: 3)),
        ),
      ];
      final out = compute(entries, const [
        PinnedMetric(MetricKind.activityCount),
      ]);
      expect(out.single.count, 0);
    });
  });

  group('分类/活动指标', () {
    test('categoryDuration 覆盖子孙分类下的活动', () {
      final entries = [
        entry(
          id: 'e1',
          activityId: 'a1',
          start: day0.add(const Duration(hours: 8)),
          end: day0.add(const Duration(hours: 10)),
        ),
        entry(
          id: 'e2',
          activityId: 'a2',
          start: day0.add(const Duration(hours: 10)),
          end: day0.add(const Duration(hours: 11)),
        ),
        // a3 属于完全无关的分类，不应计入。
        entry(
          id: 'e3',
          activityId: 'a3',
          start: day0.add(const Duration(hours: 11)),
          end: day0.add(const Duration(hours: 12)),
        ),
      ];
      final out = compute(
        entries,
        const [
          PinnedMetric(MetricKind.categoryDuration, targetId: 'root'),
        ],
        activityCategories: {
          'a1': {'root'},
          'a2': {'child'}, // 子分类下的活动
          'a3': {'other'},
        },
        descendants: {
          'root': {'child'},
        },
        knownCategories: {'root', 'child', 'other'},
        knownActivities: {'a1', 'a2', 'a3'},
      );
      expect(out.single.resolved, isTrue);
      expect(out.single.duration, const Duration(hours: 3));
    });

    test('activityDuration 只算该活动', () {
      final entries = [
        entry(
          id: 'e1',
          activityId: 'a1',
          start: day0.add(const Duration(hours: 8)),
          end: day0.add(const Duration(hours: 9)),
        ),
        entry(
          id: 'e2',
          activityId: 'a2',
          start: day0.add(const Duration(hours: 9)),
          end: day0.add(const Duration(hours: 12)),
        ),
      ];
      final out = compute(
        entries,
        const [
          PinnedMetric(MetricKind.activityDuration, targetId: 'a1'),
        ],
        knownActivities: {'a1', 'a2'},
      );
      expect(out.single.resolved, isTrue);
      expect(out.single.duration, const Duration(hours: 1));
    });

    test('目标已删除 → resolved=false（占位而非消失）', () {
      final out = compute(
        const [],
        const [
          PinnedMetric(MetricKind.categoryDuration, targetId: 'gone'),
          PinnedMetric(MetricKind.activityDuration, targetId: 'gone'),
        ],
        knownCategories: {'root'},
        knownActivities: {'a1'},
      );
      expect(out, hasLength(2));
      expect(out.every((m) => !m.resolved), isTrue);
    });

    test('目标仍在库但当日无记录 → resolved=true 且时长为 0', () {
      final out = compute(
        const [],
        const [
          PinnedMetric(MetricKind.activityDuration, targetId: 'a1'),
        ],
        knownActivities: {'a1'},
      );
      expect(out.single.resolved, isTrue);
      expect(out.single.duration, Duration.zero);
    });
  });

  group('多指标共存', () {
    test('返回顺序与配置顺序一致', () {
      final out = compute(
        const [],
        const [
          PinnedMetric(MetricKind.restDuration),
          PinnedMetric(MetricKind.activityCount),
          PinnedMetric(MetricKind.totalDuration),
        ],
        knownActivities: {'a1'},
      );
      expect(out.map((m) => m.metric.kind), [
        MetricKind.restDuration,
        MetricKind.activityCount,
        MetricKind.totalDuration,
      ]);
    });
  });
}
