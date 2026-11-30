import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 可拖拽分隔线的双栏/双行布局（纯 UI，无业务状态）。
///
/// - [axis] 为 [Axis.horizontal] 时左右分栏，为 [Axis.vertical] 时上下分行；
/// - 起始侧（[start]）尺寸由分隔线拖拽调整，结束侧（[end]）占剩余空间；
/// - 支持鼠标拖拽、方向键微调（Shift 加速）、双击复位、悬停/焦点高亮；
/// - 由父级传入 [minStartExtent]/[maxStartExtent]/[minEndExtent] 约束，
///   窄窗口下自动收窄，避免内容被挤成负数。
///
/// 组件不持久化尺寸：需要跨重建保留时，用 [onStartExtentChanged] 把值存到
/// 父级字段，并在下次构建时作为 [initialStartExtent] 传回。
class ResizableSplitView extends StatefulWidget {
  const ResizableSplitView({
    super.key,
    required this.start,
    required this.end,
    this.axis = Axis.horizontal,
    this.initialStartExtent = 232,
    this.minStartExtent = 160,
    this.maxStartExtent = 360,
    this.minEndExtent = 0,
    this.dividerThickness = 9,
    this.semanticLabel,
    this.handleKey,
    this.onStartExtentChanged,
  }) : assert(minStartExtent >= 0),
       assert(maxStartExtent >= minStartExtent),
       assert(minEndExtent >= 0),
       assert(dividerThickness > 0);

  final Widget start;
  final Widget end;
  final Axis axis;
  final double initialStartExtent;
  final double minStartExtent;
  final double maxStartExtent;
  final double minEndExtent;
  final double dividerThickness;

  /// 分隔线无障碍标签（由调用方提供本地化文案）。
  final String? semanticLabel;

  /// 分隔线 key（测试/定位用；同一树中多个实例应传不同 key）。
  final Key? handleKey;

  /// 拖拽/键盘调整后的起始侧尺寸；用于父级跨重建保存。
  final ValueChanged<double>? onStartExtentChanged;

  @override
  State<ResizableSplitView> createState() => _ResizableSplitViewState();
}

class _ResizableSplitViewState extends State<ResizableSplitView> {
  late double _extent = widget.initialStartExtent;
  late final FocusNode _focusNode = FocusNode(
    debugLabel: 'resizable-split-handle',
  );
  bool _hover = false;
  bool _dragging = false;

  /// 焦点是否由鼠标按下获得。指针点击会主动聚焦（为了方向键微调），
  /// 但鼠标操作不应长期保留“悬浮/聚焦”高亮，否则拖完分隔线会一直亮着；
  /// 只有键盘/无障碍操作获得的焦点才持续高亮。
  bool _focusFromPointer = false;

  @override
  void didUpdateWidget(covariant ResizableSplitView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 父级保存的初值变化时同步（拖拽过程中不回写，避免打断手势）。
    if (!_dragging &&
        oldWidget.initialStartExtent != widget.initialStartExtent) {
      _extent = widget.initialStartExtent;
    }
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  double _maxFor(double total) {
    final available = total - widget.minEndExtent - widget.dividerThickness;
    return math.max(0, math.min(widget.maxStartExtent, available));
  }

  double _minFor(double total) {
    return math.max(0, math.min(widget.minStartExtent, _maxFor(total)));
  }

  double _effective(double total) =>
      _extent.clamp(_minFor(total), _maxFor(total));

  void _setExtent(double value, double total) {
    final next = value.clamp(_minFor(total), _maxFor(total));
    if ((next - _extent).abs() < 0.5) return;
    setState(() => _extent = next);
    widget.onStartExtentChanged?.call(next);
  }

  void _reset(double total) {
    _setExtent(widget.initialStartExtent, total);
  }

  KeyEventResult _onKeyEvent(KeyEvent event, double total) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final step = HardwareKeyboard.instance.isShiftPressed ? 24.0 : 8.0;
    final key = event.logicalKey;
    double? delta;
    if (widget.axis == Axis.horizontal) {
      if (key == LogicalKeyboardKey.arrowLeft) delta = -step;
      if (key == LogicalKeyboardKey.arrowRight) delta = step;
    } else {
      if (key == LogicalKeyboardKey.arrowUp) delta = -step;
      if (key == LogicalKeyboardKey.arrowDown) delta = step;
    }
    if (delta == null) return KeyEventResult.ignored;
    _focusNode.requestFocus();
    // 键盘开始调尺寸 → 焦点转为“键盘焦点”，高亮随之出现。
    if (_focusFromPointer) setState(() => _focusFromPointer = false);
    _setExtent(_effective(total) + delta, total);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final total = widget.axis == Axis.horizontal
            ? constraints.maxWidth
            : constraints.maxHeight;
        final maxStart = _maxFor(total);
        final minStart = _minFor(total);
        final extent = _effective(total);
        final horizontal = widget.axis == Axis.horizontal;
        final keyboardFocused = _focusNode.hasFocus && !_focusFromPointer;
        final active = _hover || _dragging || keyboardFocused;

        final handle = MouseRegion(
          cursor: horizontal
              ? SystemMouseCursors.resizeLeftRight
              : SystemMouseCursors.resizeUpDown,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: Listener(
            // 原始指针按下即聚焦：GestureDetector 的 onTapDown 要等双击判定，
            // 键盘微调会滞后；双击复位仍由 GestureDetector 处理。
            onPointerDown: (_) {
              if (!_focusFromPointer) {
                setState(() => _focusFromPointer = true);
              }
              _focusNode.requestFocus();
            },
            child: GestureDetector(
              key: widget.handleKey,
              behavior: HitTestBehavior.opaque,
              onHorizontalDragStart: horizontal
                  ? (_) => setState(() => _dragging = true)
                  : null,
              onHorizontalDragUpdate: horizontal
                  ? (details) =>
                        _setExtent(_effective(total) + details.delta.dx, total)
                  : null,
              onHorizontalDragEnd: horizontal
                  ? (_) => setState(() => _dragging = false)
                  : null,
              onHorizontalDragCancel: horizontal
                  ? () => setState(() => _dragging = false)
                  : null,
              onVerticalDragStart: horizontal
                  ? null
                  : (_) => setState(() => _dragging = true),
              onVerticalDragUpdate: horizontal
                  ? null
                  : (details) =>
                        _setExtent(_effective(total) + details.delta.dy, total),
              onVerticalDragEnd: horizontal
                  ? null
                  : (_) => setState(() => _dragging = false),
              onVerticalDragCancel: horizontal
                  ? null
                  : () => setState(() => _dragging = false),
              onDoubleTap: () => _reset(total),
              child: Focus(
                focusNode: _focusNode,
                onFocusChange: (hasFocus) => setState(() {
                  if (!hasFocus) _focusFromPointer = false;
                }),
                onKeyEvent: (_, event) => _onKeyEvent(event, total),
                child: Semantics(
                  label: widget.semanticLabel,
                  value: '${extent.round()}',
                  increasedValue: '${math.min(maxStart, extent + 8).round()}',
                  decreasedValue: '${math.max(minStart, extent - 8).round()}',
                  onIncrease: extent < maxStart
                      ? () => _setExtent(extent + 8, total)
                      : null,
                  onDecrease: extent > minStart
                      ? () => _setExtent(extent - 8, total)
                      : null,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    width: horizontal
                        ? widget.dividerThickness
                        : double.infinity,
                    height: horizontal
                        ? double.infinity
                        : widget.dividerThickness,
                    color: active
                        ? scheme.primary.withValues(alpha: 0.08)
                        : Colors.transparent,
                    alignment: Alignment.center,
                    child: Container(
                      width: horizontal ? 1 : double.infinity,
                      height: horizontal ? double.infinity : 1,
                      color: active
                          ? scheme.primary
                          : scheme.outlineVariant.withValues(alpha: 0.7),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        final children = <Widget>[
          SizedBox(
            width: horizontal ? extent : null,
            height: horizontal ? null : extent,
            child: widget.start,
          ),
          handle,
          Expanded(child: widget.end),
        ];

        return horizontal
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              );
      },
    );
  }
}
