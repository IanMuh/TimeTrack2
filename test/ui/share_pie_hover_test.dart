import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/components/share_pie_chart.dart';

/// 饼图悬浮：命中切片外扩 + 描边，其余片颜色不变；标签浮在环左右侧。
void main() {
  final slices = <(String, Color, Duration)>[
    ('学习', const Color(0xff3b82f6), const Duration(hours: 3)),
    ('休息', const Color(0xff10b981), const Duration(hours: 1)),
  ];

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 400,
              height: 300,
              child: SharePieChart(
                slices: slices,
                hourUnit: '小时',
                minuteUnit: '分钟',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 环上某角度处的一点（半径取环带中线）。
  Offset pointOnRing(WidgetTester tester, double degrees) {
    final rect = tester.getRect(find.byType(PieChart));
    final center = rect.center;
    final outer = (rect.shortestSide / 2) * 0.94;
    final mid = outer * (1 - 0.26 / 2);
    final rad = degrees * 3.1415926535897932 / 180;
    return Offset(
      center.dx + mid * math.cos(rad),
      center.dy + mid * math.sin(rad),
    );
  }

  testWidgets('悬浮学习片 → 该片外扩描边，休息片保持不变', (tester) async {
    await pump(tester);
    final before = tester.widget<PieChart>(find.byType(PieChart)).data.sections;
    final baseRadius = before[0].radius;

    // 学习占 75% → 从 0° 起扫 270°，中心约 135°。
    final p = pointOnRing(tester, 135);
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: p);
    await gesture.moveTo(p);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final after = tester.widget<PieChart>(find.byType(PieChart)).data.sections;
    expect(after[0].radius, greaterThan(baseRadius), reason: '命中片外扩');
    expect(after[0].borderSide.width, greaterThan(0), reason: '命中片有描边');
    expect(after[1].borderSide.width, 0, reason: '未命中片不加描边');
    // 颜色一律不变（避免像数据变了）。
    for (var i = 0; i < after.length; i++) {
      expect(after[i].color, before[i].color);
    }

    await gesture.removePointer();
    await tester.pumpAndSettle();
  });

  testWidgets('移出后恢复', (tester) async {
    await pump(tester);
    final before = tester.widget<PieChart>(find.byType(PieChart)).data.sections;
    final p = pointOnRing(tester, 135);

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: p);
    await gesture.moveTo(p);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.removePointer();
    await tester.pumpAndSettle();

    final after = tester.widget<PieChart>(find.byType(PieChart)).data.sections;
    for (var i = 0; i < after.length; i++) {
      expect(after[i].radius, before[i].radius);
      expect(after[i].borderSide.width, 0);
    }
  });
}
