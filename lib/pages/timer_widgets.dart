import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../components/activity_color_dot.dart';
import '../components/tnum_text.dart';
import '../constants/layout.dart';
import '../l10n/app_localizations.dart';

/// 计时页子件：缺口圆环焦点区 + 紧凑活动区。
///
/// 环：固定缺口的圆弧（缺口在正下方），白天模式蓝绿、夜间模式青绿；运行中
/// 一段高亮沿弧从左往右循环传递（由 1Hz tick 驱动的 1s 线性补间，无无限
/// AnimationController，测试可收敛），停止后高亮停在起始位置并压暗。
///
/// 暗色底上亮色本身已经很醒目：底弧要压暗、彗星核心要提亮并让柔光跟随彗星，
/// 否则整圈一起亮，沿弧传递的高光几乎看不出来（白天底弧在浅底上很淡，
/// 不需要这套补偿）。

/// 会话焦点区：任何宽度都是「环 + 右侧控制栏」横排。宽屏使用完整控制栏；
/// 窄屏左右各占一半，环在左半区居中，统计与操作在右半区居中，中间不加
/// 分隔线。正文很窄时圆环等比缩小，按钮空间不足会自动换行。
class TimerFocusSection extends StatelessWidget {
  const TimerFocusSection({
    super.key,
    required this.l10n,
    required this.recording,
    required this.runningName,
    required this.runningColor,
    required this.runningPath,
    required this.elapsed,
    required this.todayTotal,
    required this.todaySessions,
    required this.onStop,
    required this.onSwitch,
    required this.onStart,
  });

  final AppLocalizations l10n;
  final bool recording;
  final String? runningName;
  final int? runningColor;
  final String? runningPath;
  final Duration elapsed;
  final Duration todayTotal;
  final int todaySessions;
  final VoidCallback? onStop;
  final VoidCallback? onSwitch;
  final VoidCallback? onStart;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        // 桌面壳层断点（840）且内容宽足够才使用 262px 的完整控制栏；侧栏可
        // 拖宽后窗口 ≥840 但正文可能只剩 ~550px，520 = 196 环 + 40 间距 +
        // 262 控制栏 + 余量。其余情况仍横排，只是左右各占一半并使用紧凑控制栏。
        final wide =
            MediaQuery.sizeOf(context).width >= AppBreakpoints.expanded &&
            constraints.maxWidth >= 520;

        if (wide) {
          return Padding(
            key: const ValueKey('timer-focus-wide'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _ring(constraints.maxWidth >= 900 ? 236 : 196),
                const SizedBox(width: 40),
                SizedBox(width: 262, child: _controls(context, scheme)),
              ],
            ),
          );
        }

        // 移动端：环与控制栏左右并列，各占一半宽度；整行按较高一侧撑开，
        // 两半内部各自居中，中间不加分隔线。正文 < 520 时缩小圆环并启用
        // 紧凑统计/按钮。
        final compact = constraints.maxWidth < 520;
        final narrowRingSize = compact
            ? (constraints.maxWidth * 0.38).clamp(120.0, 168.0)
            : 196.0;
        return Padding(
          key: const ValueKey('timer-focus-narrow'),
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  key: const ValueKey('timer-focus-ring-section'),
                  child: Center(child: _ring(narrowRingSize)),
                ),
                Expanded(
                  key: const ValueKey('timer-focus-controls-section'),
                  child: Center(
                    child: compact
                        ? _compactControls(scheme)
                        : _controls(context, scheme),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _ring(double size) {
    return KeyedSubtree(
      key: const ValueKey('timer-session-ring'),
      child: _SessionRing(
        size: size,
        recording: recording,
        elapsed: elapsed,
        runningName: runningName,
        runningColor: runningColor,
        l10n: l10n,
      ),
    );
  }

  Widget _controls(BuildContext context, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _statsColumn(scheme),
        const SizedBox(height: 18),
        _buttons(scheme, alignment: MainAxisAlignment.start),
        if (recording) ...[const SizedBox(height: 10), _hint(scheme)],
      ],
    );
  }

  /// 宽屏控制栏：两行「标签 / 值」。
  Widget _statsColumn(ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _statLine(scheme, l10n.timerTodayTotal, _hm(todayTotal)),
        const SizedBox(height: 6),
        _statLine(scheme, l10n.timerTodaySessions, '$todaySessions'),
      ],
    );
  }

  Widget _statLine(
    ColorScheme scheme,
    String label,
    String value, {
    double labelSize = 13,
    double valueSize = 16,
    double gap = 10,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: labelSize, color: scheme.onSurfaceVariant),
        ),
        SizedBox(width: gap),
        TnumText(
          value,
          style: TextStyle(
            fontSize: valueSize,
            fontWeight: FontWeight.w600,
            color: scheme.onSurface,
          ),
        ),
      ],
    );
  }

  /// 窄屏控制栏：统计两行 + 紧凑按钮，整体在半区内居中。
  Widget _compactControls(ColorScheme scheme) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _statLine(
          scheme,
          l10n.timerTodayTotal,
          _hm(todayTotal),
          labelSize: 12,
          valueSize: 14,
          gap: 8,
        ),
        const SizedBox(height: 5),
        _statLine(
          scheme,
          l10n.timerTodaySessions,
          '$todaySessions',
          labelSize: 12,
          valueSize: 14,
          gap: 8,
        ),
        const SizedBox(height: 12),
        _compactButtons(scheme),
      ],
    );
  }

  Widget _compactButtons(ColorScheme scheme) {
    final buttons = <Widget>[
      if (recording) ...[
        OutlinedButton.icon(
          onPressed: onStop,
          style: OutlinedButton.styleFrom(
            foregroundColor: scheme.error,
            side: BorderSide(color: scheme.outlineVariant),
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: const TextStyle(fontSize: 13),
            shape: const StadiumBorder(),
          ),
          icon: const Icon(Icons.stop_rounded, size: 15),
          label: Text(l10n.stop),
        ),
        FilledButton.icon(
          onPressed: onSwitch,
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: const TextStyle(fontSize: 13),
            shape: const StadiumBorder(),
          ),
          icon: const Icon(Icons.swap_horiz_rounded, size: 15),
          label: Text(l10n.switchActivity),
        ),
      ] else
        FilledButton.icon(
          onPressed: onStart,
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 40),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: const TextStyle(fontSize: 13),
            shape: const StadiumBorder(),
          ),
          icon: const Icon(Icons.play_arrow_rounded, size: 18),
          label: Text(l10n.timerStartRecording),
        ),
    ];
    // 极窄/大字号下两个按钮放不进半区时自动换行，而不是溢出。
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: buttons,
    );
  }

  Widget _buttons(
    ColorScheme scheme, {
    MainAxisAlignment alignment = MainAxisAlignment.center,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: alignment,
      children: [
        if (recording) ...[
          OutlinedButton.icon(
            onPressed: onStop,
            style: OutlinedButton.styleFrom(
              foregroundColor: scheme.error,
              side: BorderSide(color: scheme.outlineVariant),
              minimumSize: const Size(92, 42),
              shape: const StadiumBorder(),
            ),
            icon: const Icon(Icons.stop_rounded, size: 17),
            label: Text(l10n.stop),
          ),
          const SizedBox(width: 12),
          FilledButton.icon(
            onPressed: onSwitch,
            style: FilledButton.styleFrom(
              minimumSize: const Size(116, 42),
              shape: const StadiumBorder(),
            ),
            icon: const Icon(Icons.swap_horiz_rounded, size: 17),
            label: Text(l10n.switchActivity),
          ),
        ] else
          FilledButton.icon(
            onPressed: onStart,
            style: FilledButton.styleFrom(
              minimumSize: const Size(140, 46),
              shape: const StadiumBorder(),
            ),
            icon: const Icon(Icons.play_arrow_rounded, size: 20),
            label: Text(l10n.timerStartRecording),
          ),
      ],
    );
  }

  Widget _hint(ColorScheme scheme, {TextAlign align = TextAlign.center}) {
    return Text(
      l10n.timerSwitchHint,
      textAlign: align,
      style: TextStyle(
        fontSize: 12,
        height: 1.5,
        color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
      ),
    );
  }

  /// H:MM（今日累计短格式，如 10:42）。
  static String _hm(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    return '$h:${m.toString().padLeft(2, '0')}';
  }
}

/// 缺口圆环 + 环内计时/会话信息。
class _SessionRing extends StatelessWidget {
  const _SessionRing({
    required this.size,
    required this.recording,
    required this.elapsed,
    required this.runningName,
    required this.runningColor,
    required this.l10n,
  });

  final double size;
  final bool recording;
  final Duration elapsed;
  final String? runningName;
  final int? runningColor;
  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final palette = dark
        ? const [_Palette.mint, _Palette.aqua]
        : const [_Palette.cyan, _Palette.emerald];
    final timeSize = size * 0.17;

    // 高亮沿弧传递：3s 一圈；由 1Hz tick 驱动的 1s 线性补间连续推进。
    final phase = recording ? (elapsed.inMilliseconds % 3000) / 3000.0 : 0.06;

    return Semantics(
      label: recording
          ? '${l10n.timerRunning} ${runningName ?? ''}'
          : l10n.notRecording,
      child: SizedBox(
        width: size,
        height: size,
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(end: phase),
          duration: Duration(milliseconds: recording ? 1000 : 300),
          curve: Curves.linear,
          builder: (context, animatedPhase, _) {
            return CustomPaint(
              painter: _RingPainter(
                phase: animatedPhase,
                running: recording,
                colors: palette,
                dark: dark,
              ),
              child: Center(
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: size * 0.16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: TnumText(
                          formatHms(elapsed),
                          style: TextStyle(
                            fontSize: timeSize,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -1.4,
                            height: 1.0,
                            color: recording
                                ? scheme.onSurface
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      SizedBox(height: size * 0.03),
                      Text(
                        recording
                            ? l10n.timerCurrentSession
                            : l10n.notRecording,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 0.6,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      AnimatedSwitcher(
                        duration: const Duration(milliseconds: 240),
                        child: recording && runningName != null
                            ? Padding(
                                key: const ValueKey('running'),
                                padding: EdgeInsets.only(top: size * 0.05),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    ActivityColorDot(
                                      runningColor == null
                                          ? palette.last
                                          : Color(runningColor!),
                                      size: 8,
                                      ringWidth: 0,
                                    ),
                                    const SizedBox(width: 6),
                                    Flexible(
                                      child: Text(
                                        runningName!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w500,
                                          color: scheme.onSurface,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(key: ValueKey('idle')),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 环配色：白天蓝绿、夜间青绿（低饱和高亮度，避免夜间刺眼）。
abstract final class _Palette {
  static const Color cyan = Color(0xff06b6d4);
  static const Color emerald = Color(0xff10b981);
  static const Color aqua = Color(0xff22d3ee);
  static const Color mint = Color(0xff34d399);
}

class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.phase,
    required this.running,
    required this.colors,
    required this.dark,
  });

  final double phase;
  final bool running;
  final List<Color> colors;
  final bool dark;

  /// 固定缺口：正下方 22% 周长。
  static const double _gap = 0.22 * 2 * math.pi;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.034;
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.shortestSide - stroke) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);

    // 缺口居中于正下方（90°）：从右下角起顺时针扫过，止于左下角。
    final start = math.pi / 2 + _gap / 2;
    final sweep = 2 * math.pi - _gap;

    // 底弧：两色低透明度渐变。暗色底要压得更暗，给高光留出亮度差。
    final baseAlpha = running ? (dark ? 0.20 : 0.38) : (dark ? 0.12 : 0.22);
    final base = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        transform: GradientRotation(start),
        colors: [
          colors[0].withValues(alpha: baseAlpha),
          colors[1].withValues(alpha: baseAlpha),
        ],
      ).createShader(rect);
    canvas.drawArc(rect, start, sweep, false, base);

    // 高潮：沿弧传递的彗星高亮（运行中才显著）。
    final waveAlpha = running ? 1.0 : 0.35;
    final angle = start + phase * sweep;
    // 暗色把高光核心向白色插值：用亮度差而不是同色相的透明度差来突出彗星。
    final comet = dark ? Color.lerp(colors[0], Colors.white, 0.35)! : colors[0];
    final wave = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        transform: GradientRotation(angle - math.pi),
        colors: [
          colors[1].withValues(alpha: 0),
          colors[1].withValues(alpha: 0.05 * waveAlpha),
          comet.withValues(alpha: 0.95 * waveAlpha),
          comet.withValues(alpha: 0.45 * waveAlpha),
          colors[1].withValues(alpha: 0),
        ],
        stops: const [0.0, 0.34, 0.47, 0.57, 0.74],
      ).createShader(rect);
    canvas.drawArc(rect, start, sweep, false, wave);

    if (running) {
      if (dark) {
        // 暗色：柔光跟着彗星走，避免整圈泛白把高光稀释掉。
        final span = sweep * 0.30;
        final glow = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke * 2.2
          ..strokeCap = StrokeCap.round
          ..color = comet.withValues(alpha: 0.28)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8);
        canvas.drawArc(rect, angle - span / 2, span, false, glow);
      } else {
        final glow = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke * 1.9
          ..strokeCap = StrokeCap.round
          ..color = colors[1].withValues(alpha: 0.16)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 9);
        canvas.drawArc(rect, start, sweep, false, glow);
      }
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.phase != phase ||
      old.running != running ||
      old.colors != colors ||
      old.dark != dark;
}
