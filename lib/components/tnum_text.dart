import 'package:flutter/material.dart';

/// 等宽表格数字文本（契约 §8：实时计时数字须稳定不跳动）。
///
/// 通过 tabular figures 特性让每位数字等宽——秒级推进时不因字符宽度抖动。
/// 所有计时/时长/统计数字应使用本组件（或保证 style 含 tabularFigures）。
class TnumText extends StatelessWidget {
  const TnumText(
    this.text, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
  });

  final String text;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;

  @override
  Widget build(BuildContext context) {
    final merged = (style ?? const TextStyle()).merge(
      const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
    );
    return Text(
      text,
      style: merged,
      maxLines: maxLines,
      overflow: overflow,
    );
  }
}

/// 时长 → `HH:MM:SS`（秒级计时显示用；小时不截断，补零到两位）。
///
/// **负值钳到 0**：`Duration.inHours/remainder` 对负数向零截断，会产生
/// `-1:-5:00` 这类畸形文案；上游 `now.difference(startAt)` 在 startAt 为未来
/// 时刻（导入数据/系统时钟回拨）时会是负值。
String formatHms(Duration d) {
  final safe = d.isNegative ? Duration.zero : d;
  final h = safe.inHours;
  final m = safe.inMinutes.remainder(60);
  final s = safe.inSeconds.remainder(60);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${h.toString().padLeft(2, '0')}:${two(m)}:${two(s)}';
}

/// 时长 → 「X 小时 Y 分钟」/「X 小时」/「Y 分钟」（统计读数用）。
///
/// `HH:MM` 形状容易被误读成"某时刻"（如 `2:05` 既像两点五分也像两小时五分），
/// 统计类文案一律用带单位的表述，读起来没有歧义。
///
/// 单位词**必须**由调用方从 ARB 注入（英文为 `h`/`m`）：不给默认值，编译期
/// 就会漏传检查出来，避免英文 locale 下渲染成中文单位。
///
/// 非零但不足 1 分钟返回「<1{minuteUnit}」：直接截断成 0 会与真正的零时长
/// 混淆，而该事项在图表里仍有非零占比。
String formatDuration(
  Duration d, {
  required String hourUnit,
  required String minuteUnit,
}) {
  // 负值钳到 0（同 formatHms：负 Duration 会渲染成 `-1h-5m` 之类畸形文案）。
  final safe = d.isNegative ? Duration.zero : d;
  final h = safe.inHours;
  final m = safe.inMinutes.remainder(60);
  if (h == 0 && m == 0) {
    return safe > Duration.zero ? '<1$minuteUnit' : '0$minuteUnit';
  }
  if (h == 0) return '$m$minuteUnit';
  if (m == 0) return '$h$hourUnit';
  return '$h$hourUnit$m$minuteUnit';
}
