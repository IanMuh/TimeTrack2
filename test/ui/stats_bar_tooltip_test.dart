import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/pages/stats_widgets.dart';
import 'package:timetrack2/viewmodels/stats/stats_snapshot.dart';

/// 柱图按段 tooltip 的文案逻辑（fl_chart 的 tooltip 是 canvas 绘制，
/// widget 测试读不到文字，故对纯函数做断言）。
void main() {
  final day = StatsBarDay(
    day: DateTime(2026, 12, 2),
    total: const Duration(hours: 4, minutes: 30),
    segments: const [
      StatsBarSegment(
        label: '学习',
        color: 0xff3b82f6,
        duration: Duration(hours: 3, minutes: 30),
      ),
      StatsBarSegment(
        label: '休息',
        color: 0xff10b981,
        duration: Duration(hours: 1),
      ),
    ],
  );

  test('只显示被悬浮那一段（事项 + 中文时长），不含当日总量', () {
    expect(statsBarSegmentTooltip(day, 0), '学习\n3小时30分钟');
    expect(statsBarSegmentTooltip(day, 1), '休息\n1小时');
  });

  test('整小时不带"0分钟"，零时长按分钟表述', () {
    expect(statsBarSegmentTooltip(day, 1), contains('1小时'));
    expect(statsBarSegmentTooltip(day, 1), isNot(contains('0分钟')));

    // 零时长段：真的显示 0 分钟（此前用例名承诺了但没断言）。
    final zero = StatsBarDay(
      day: DateTime(2026, 12, 2),
      total: Duration.zero,
      segments: const [
        StatsBarSegment(label: '空', color: 0xff3b82f6, duration: Duration.zero),
      ],
    );
    expect(statsBarSegmentTooltip(zero, 0), '空\n0分钟');
  });

  test('不足 1 分钟不显示成 0（与真实的零时长区分）', () {
    final short = StatsBarDay(
      day: DateTime(2026, 12, 2),
      total: const Duration(seconds: 45),
      segments: const [
        StatsBarSegment(
          label: '碎片',
          color: 0xff3b82f6,
          duration: Duration(seconds: 45),
        ),
      ],
    );
    expect(statsBarSegmentTooltip(short, 0), '碎片\n<1分钟');
  });

  test('单位由调用方注入（英文 h/m）', () {
    expect(
      statsBarSegmentTooltip(day, 0, hourUnit: 'h', minuteUnit: 'm'),
      '学习\n3h30m',
    );
  });

  test('越界段索引返回空串（不抛 RangeError）', () {
    expect(statsBarSegmentTooltip(day, 5), '');
    expect(statsBarSegmentTooltip(day, -1), '');
  });
}
