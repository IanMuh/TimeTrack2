import 'dart:ui' show PointerDeviceKind;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/l10n/app_localizations.dart';
import 'package:timetrack2/pages/stats_widgets.dart';
import 'package:timetrack2/viewmodels/stats/stats_snapshot.dart';

/// 柱图悬浮反馈：只给命中段加描边，**不改动其他段的颜色**。
///
/// 压暗其他段的做法曾导致深色主题下颜色整体发灰（橙变土黄），读者误以为
/// 数据变了——故此处专门断言"未命中段颜色与常态完全一致"。
///
/// fl_chart 的 hover 依赖真实 pointer 路由，必须用 `createGesture` +
/// `moveTo` 驱动（`tapAt` 不触发 hit test 的 stack 分支）。
void main() {
  StatsBarDay day() => StatsBarDay(
        day: DateTime(2026, 12, 2),
        total: const Duration(minutes: 270),
        segments: const [
          StatsBarSegment(
            label: '学习',
            color: 0xff3b82f6,
            duration: Duration(minutes: 210),
          ),
          StatsBarSegment(
            label: '休息',
            color: 0xff10b981,
            duration: Duration(minutes: 60),
          ),
        ],
      );

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(width: 900, child: StDailyBarChart(days: [day()])),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 坐标：柱在**绘图区**（扣掉左侧 42px 轴标签）的中心，y 按 24h 满格折算。
  ///
  /// 不能用整个控件中点 + 魔法偏移：绘图区左侧被 y 轴占掉 42px，按整控件
  /// 中点算出的 x 只落在柱边缘 1px 上，轴宽/柱宽一微调就会脱靶。
  Offset pointFor(WidgetTester tester, int minutes) {
    final rect = tester.getRect(find.byType(BarChart));
    final bottom = rect.bottom - 26;
    final usableH = bottom - rect.top;
    final barCenterX = rect.left + 42 + (rect.width - 42) / 2;
    return Offset(
      barCenterX,
      bottom - usableH * (minutes / (24 * 60)),
    );
  }

  testWidgets('悬浮学习段 → 该段加描边，其余段颜色不变', (tester) async {
    await pump(tester);
    // 先记录常态颜色（未悬浮时）。
    final before = tester
        .widget<BarChart>(find.byType(BarChart))
        .data
        .barGroups
        .first
        .barRods
        .first
        .rodStackItems;

    final p = pointFor(tester, 100); // 学习段 (0–210)
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: p);
    await gesture.moveTo(p);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final stacks = tester
        .widget<BarChart>(find.byType(BarChart))
        .data
        .barGroups
        .first
        .barRods
        .first
        .rodStackItems;
    expect(stacks[0].borderSide.width, greaterThan(0), reason: '命中段有描边');
    // 关键回归：颜色一个都不能变（此前压暗其余段，深色下发灰）。
    for (var i = 0; i < stacks.length; i++) {
      expect(stacks[i].color, before[i].color, reason: '第 $i 段颜色不应变化');
    }

    await gesture.removePointer();
    await tester.pumpAndSettle();
  });

  testWidgets('悬浮休息段 → 高亮切换到该段', (tester) async {
    await pump(tester);
    final p = pointFor(tester, 250); // 休息段 (210–270)

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: p);
    await gesture.moveTo(p);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final chart = tester.widget<BarChart>(find.byType(BarChart));
    final stacks = chart.data.barGroups.first.barRods.first.rodStackItems;
    expect(stacks[1].borderSide.width, greaterThan(0));
    expect(stacks[0].borderSide.width, 0, reason: '未命中段不加描边');

    await gesture.removePointer();
    await tester.pumpAndSettle();
  });

  testWidgets('悬浮标签出现在指针左右侧，不在柱顶上方', (tester) async {
    await pump(tester);
    final p = pointFor(tester, 100);

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: p);
    await gesture.moveTo(p);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // 标签必须真的渲染出来：`学习` 在图例里也有，用时长文案定位标签。
    final label = find.textContaining('3小时30分钟');
    expect(label, findsOneWidget, reason: '悬浮标签应渲染');
    final labelRect = tester.getRect(label);
    expect(
      labelRect.contains(p),
      isFalse,
      reason: '标签不应覆盖指针位置',
    );
    // 垂直方向应接近指针（±60），而不是跑到柱顶（约 y=40）。
    expect((labelRect.center.dy - p.dy).abs(), lessThan(60));

    await gesture.removePointer();
    await tester.pumpAndSettle();
  });

  testWidgets('移出后恢复常态：无描边', (tester) async {
    await pump(tester);
    final p = pointFor(tester, 100);

    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: p);
    await gesture.moveTo(p);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.removePointer();
    await tester.pumpAndSettle();

    final chart = tester.widget<BarChart>(find.byType(BarChart));
    final stacks = chart.data.barGroups.first.barRods.first.rodStackItems;
    for (final s in stacks) {
      expect(s.borderSide.width, 0);
    }
  });
}
