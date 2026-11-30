import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/components/resizable_split_view.dart';

/// 可复用分隔线组件：拖拽/键盘/双击/上下限/双轴。
void main() {
  Widget buildSplit({
    Axis axis = Axis.horizontal,
    double initial = 220,
    double minStart = 180,
    double maxStart = 320,
    double minEnd = 300,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: ResizableSplitView(
          axis: axis,
          initialStartExtent: initial,
          minStartExtent: minStart,
          maxStartExtent: maxStart,
          minEndExtent: minEnd,
          semanticLabel: '调整侧栏宽度',
          handleKey: const ValueKey('split-handle'),
          start: Container(
            key: const ValueKey('split-start'),
            color: Colors.red,
          ),
          end: Container(key: const ValueKey('split-end'), color: Colors.blue),
        ),
      ),
    );
  }

  testWidgets('水平分栏：拖拽/键盘/双击复位，且受上下限约束', (tester) async {
    await tester.pumpWidget(buildSplit());
    final handle = find.byKey(const ValueKey('split-handle'));
    final start = find.byKey(const ValueKey('split-start'));

    expect(tester.getSize(start).width, 220);

    // 触摸拖拽先消耗 kDragSlopDefault（20px），80px 位移实际调整 60px。
    await tester.drag(handle, const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(tester.getSize(start).width, 280);

    // 右侧最小宽度 300 + 分隔线 9：最多只能到 320（组件上限）。
    await tester.drag(handle, const Offset(500, 0));
    await tester.pumpAndSettle();
    expect(tester.getSize(start).width, 320);

    await tester.drag(handle, const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(tester.getSize(start).width, 180);

    // 点击分隔线获得焦点，方向键微调 8px。
    await tester.tap(handle);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(tester.getSize(start).width, 188);

    // 双击回到初值。
    await tester.tap(handle);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(handle);
    await tester.pumpAndSettle();
    expect(tester.getSize(start).width, 220);
  });

  testWidgets('垂直分行：拖拽调整起始行高度', (tester) async {
    await tester.pumpWidget(
      buildSplit(
        axis: Axis.vertical,
        initial: 180,
        minStart: 120,
        maxStart: 280,
        minEnd: 120,
      ),
    );
    final handle = find.byKey(const ValueKey('split-handle'));
    final start = find.byKey(const ValueKey('split-start'));

    expect(tester.getSize(start).height, 180);
    await tester.drag(handle, const Offset(0, 70));
    await tester.pumpAndSettle();
    expect(tester.getSize(start).height, 230);
    expect(tester.takeException(), isNull);
  });

  group('分隔线高亮状态', () {
    /// 高亮用半透明主色背景表达；透明即“未激活”。
    /// 注意 [AnimatedContainer] 不暴露 color，取装饰里的颜色。
    Color? handleBackground(WidgetTester tester) {
      final container = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byKey(const ValueKey('split-handle')),
          matching: find.byType(AnimatedContainer),
        ),
      );
      return (container.decoration as BoxDecoration?)?.color;
    }

    testWidgets('鼠标拖拽结束后移开指针，不再残留悬浮高亮', (tester) async {
      await tester.pumpWidget(buildSplit());
      final handle = find.byKey(const ValueKey('split-handle'));
      final start = find.byKey(const ValueKey('split-start'));

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(5, 5));
      addTearDown(mouse.removePointer);
      await tester.pump();

      await mouse.moveTo(tester.getCenter(handle));
      await tester.pumpAndSettle();
      expect(
        handleBackground(tester),
        isNot(Colors.transparent),
        reason: '悬停时应高亮',
      );

      await mouse.down(tester.getCenter(handle));
      await tester.pump();
      // 第一次移动先越过拖拽阈值（起始位移会被 DragStartBehavior.start 丢弃），
      // 第二次移动才真正改变宽度。
      await mouse.moveBy(const Offset(20, 0));
      await tester.pump();
      await mouse.moveBy(const Offset(40, 0));
      await tester.pump();
      await mouse.up();
      await tester.pumpAndSettle();
      expect(tester.getSize(start).width, greaterThan(220), reason: '拖拽已调整宽度');

      // 指针移开后必须恢复透明：指针点击带来的焦点不应长期显示高亮。
      await mouse.moveTo(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(handleBackground(tester), Colors.transparent);
    });

    testWidgets('鼠标单击只聚焦不常亮；按方向键后才显示键盘焦点高亮', (tester) async {
      await tester.pumpWidget(buildSplit());
      final handle = find.byKey(const ValueKey('split-handle'));
      final start = find.byKey(const ValueKey('split-start'));

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(5, 5));
      addTearDown(mouse.removePointer);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(handle));
      await tester.pumpAndSettle();

      await mouse.down(tester.getCenter(handle));
      await mouse.up();
      await tester.pumpAndSettle();
      await mouse.moveTo(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(handleBackground(tester), Colors.transparent, reason: '单击后移开不应常亮');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(tester.getSize(start).width, 228, reason: '单击已聚焦，方向键可微调');
      expect(
        handleBackground(tester),
        isNot(Colors.transparent),
        reason: '键盘调整后应显示焦点高亮',
      );
    });
  });
}
