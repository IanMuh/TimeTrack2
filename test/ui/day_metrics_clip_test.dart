import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/utils/day_metrics.dart';
import 'package:timetrack2/viewmodels/time_entry.dart';

TimeEntry _e({
  required String id,
  required DateTime start,
  DateTime? end,
  String activityId = 'a1',
}) =>
    TimeEntry(
      id: id,
      activityId: activityId,
      activityNameSnapshot: activityId,
      startAt: start,
      endAt: end,
      deviceId: 'd',
      updatedAt: start,
    );

void main() {
  final day = DateTime(2026, 12, 1);

  test('computeDayMetrics：跨到次日的条目不应把次日部分计入当日', () {
    // 12-01 22:00 → 12-02 03:00（5 小时，当日只占 2 小时）。
    final m = computeDayMetrics(
      [
        _e(
          id: 'e1',
          start: day.add(const Duration(hours: 22)),
          end: day.add(const Duration(days: 1, hours: 3)),
        ),
      ],
      dayStart: day,
      dayEnd: day.add(const Duration(days: 1)),
      now: day.add(const Duration(days: 1, hours: 12)),
      unassignedActivityId: null,
    );
    expect(m.total, const Duration(hours: 2), reason: '12-01 只到 24:00');
  });

  test('computeDayMetrics：运行中条目看历史日时不应算到"现在"', () {
    // 12-01 22:00 起一直运行（未结束），此刻是 12-02 12:00——
    // 12-01 当日只应计 2 小时，不能按 durationUntil(now)=14 小时算。
    final m = computeDayMetrics(
      [_e(id: 'e1', start: day.add(const Duration(hours: 22)))],
      dayStart: day,
      dayEnd: day.add(const Duration(days: 1)),
      now: day.add(const Duration(days: 1, hours: 12)),
      unassignedActivityId: null,
    );
    expect(m.total, const Duration(hours: 2), reason: '当日上界 24:00 截断');
  });
}
