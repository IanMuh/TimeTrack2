import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/l10n/app_localizations.dart';
import 'package:timetrack2/pages/timeline_widgets.dart';
import 'package:timetrack2/utils/day_metrics.dart';
import 'package:timetrack2/utils/time_format.dart';
import 'package:timetrack2/viewmodels/time_entry.dart';

/// 概览条几何回归：24h 线性映射是否与声明一致。
///
/// 这些断言直接量渲染后的色块位置——"空白到底该不该出现在这里"只能靠
/// 坐标验证，靠肉眼看截图无法区分"数据真没记录"与"实现画错了"。
TimeEntry _entry({
  required String id,
  required DateTime start,
  DateTime? end,
  int color = 0xff10b981,
}) {
  return TimeEntry(
    id: id,
    activityId: 'a-$id',
    activityNameSnapshot: id,
    activityColorSnapshot: color,
    startAt: start,
    endAt: end,
    deviceId: 'd',
    updatedAt: start,
  );
}

Future<void> _pumpStrip(
  WidgetTester tester, {
  required List<TimeEntry> entries,
  required DateTime dayStart,
  required double width,
  String? unassignedId,
  DateTime? now,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SizedBox(
          width: width,
          child: TlOverviewStrip(
            entries: entries,
            unassignedActivityId: unassignedId,
            dayStart: dayStart,
            now: now ?? dayStart.add(const Duration(hours: 23)),
            onEntryTap: (_) {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  final day = DateTime(2026, 12, 1);
  const width = 1440.0;

  /// 测试表面宽度固定为 800（默认 test view），断言按比例换算。
  const surface = 800.0;
  double px(double minutes) => minutes / 1440 * surface;

  testWidgets('概览条：色块位置 = 当日分钟数（24h 线性映射）', (tester) async {
    // 06:00–12:00 = 第 360 分钟起、宽 360 分钟。
    await _pumpStrip(
      tester,
      entries: [
        _entry(
          id: 'e1',
          start: day.add(const Duration(hours: 6)),
          end: day.add(const Duration(hours: 12)),
        ),
      ],
      dayStart: day,
      width: width,
    );

    final strip = tester.getRect(find.byType(TlOverviewStrip));
    expect(strip.left, 0);
    expect(strip.width, closeTo(surface, 1));

    // 色块用 GestureDetector 定位。
    final block = tester.getRect(find.byType(GestureDetector).first);
    expect(block.left, closeTo(px(360), 1), reason: '06:00 应落在第 360 分钟');
    expect(block.width, closeTo(px(360), 1), reason: '6 小时应为 360 分钟宽');
  });

  testWidgets('概览条：首条之前的时段不画任何色块（那就是真的没记录）', (tester) async {
    // 14:56 才开始记录 → 左侧 896 分钟应是空的。
    final start = day.add(const Duration(hours: 14, minutes: 56));
    await _pumpStrip(
      tester,
      entries: [
        _entry(
          id: 'e1',
          start: start,
          end: start.add(const Duration(minutes: 11)),
          color: 0xffa1a1aa,
        ),
      ],
      dayStart: day,
      width: width,
    );

    final block = tester.getRect(find.byType(GestureDetector).first);
    expect(block.left, closeTo(px(896), 1), reason: '14:56 应落在第 896 分钟');
    // 首条之前没有任何 GestureDetector 色块。
    expect(find.byType(GestureDetector), findsOneWidget);
  });

  testWidgets('概览条：跨日条目裁到当日边界，不会溢出到左侧', (tester) async {
    // 条目从"前一天 22:00"跨到"当日 02:00"——当日应只画 00:00–02:00。
    await _pumpStrip(
      tester,
      entries: [
        _entry(
          id: 'overnight',
          start: day.subtract(const Duration(hours: 2)),
          end: day.add(const Duration(hours: 2)),
        ),
      ],
      dayStart: day,
      width: width,
    );

    final block = tester.getRect(find.byType(GestureDetector).first);
    expect(block.left, closeTo(0, 1), reason: '跨夜部分被钳到 0 点');
    expect(block.width, closeTo(px(120), 1), reason: '当日只占 00:00–02:00');
  });

  testWidgets('概览条：0 时长条目仍可见（最小 2px）', (tester) async {
    await _pumpStrip(
      tester,
      entries: [
        _entry(
          id: 'zero',
          start: day.add(const Duration(hours: 10)),
          end: day.add(const Duration(hours: 10)),
        ),
      ],
      dayStart: day,
      width: width,
    );

    final block = tester.getRect(find.byType(GestureDetector).first);
    expect(block.width, closeTo(2, 0.5), reason: '0 时长也要能点到');
    expect(block.left, closeTo(px(600), 1));
  });

  test('秒级条目：时长显示秒、起止时刻带秒', () {
    final start = DateTime(2026, 12, 1, 7, 31, 0, 970);
    final end = DateTime(2026, 12, 1, 7, 31, 2, 109);
    final d = end.difference(start);
    // 不足 1 分钟 → 秒级显示（否则 1.1 秒会塌成 0:00）。
    expect(d.inSeconds, 1);
    expect(formatEntryDuration(d), '1s');
    // 起止时刻带秒，否则两端都显示 07:31 无法分辨先后。
    expect(formatClockWithSeconds(start, use24: true), '07:31:00');
    expect(formatClockWithSeconds(end, use24: true), '07:31:02');
    // 满 1 分钟退回分钟粒度。
    expect(formatEntryDuration(const Duration(minutes: 1)), '0:01');
  });

}
