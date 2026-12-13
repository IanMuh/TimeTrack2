/// 时刻显示格式化（批次 4）：按用户偏好（ProfileSettings.use24HourFormat）
/// 输出 12/24 小时制时刻。所有用户可见的"几点几分"显示统一经此收敛，
/// 保证设置变更后跨页一致（不变式 7）。
library;

/// 格式化时刻。
///
/// - 24 小时制：`09:05` / `23:59`；
/// - 12 小时制：`09:05 AM` / `11:59 PM`（12 点制下 0 点 = 12 AM、
///   12 点 = 12 PM，与美国习惯一致）。
///
/// 数字恒两位补零（tabular figures 由调用方样式保证——契约 §8 实时数字
/// 稳定不跳动）。
String formatClock(int hour, int minute, {required bool use24}) {
  // **范围守卫（r 修复）**：本函数是跨页统一出口，越界入参会静默产出
  // `24:00`、`09:60` 甚至 12 小时制下 `12:00 AM`(hour=24) 这类错误文本。
  // debug 期 assert 暴露调用方错误；release 下 assert 被剥离，故同时做
  // 运行期 clamp，保证生产环境也不会产出非法文本。
  assert(hour >= 0 && hour <= 23, 'hour 必须在 0..23（传入 $hour）');
  assert(minute >= 0 && minute <= 59, 'minute 必须在 0..59（传入 $minute）');
  final h = hour.clamp(0, 23);
  final m = minute.clamp(0, 59);
  final mm = m.toString().padLeft(2, '0');
  if (use24) {
    return '${h.toString().padLeft(2, '0')}:$mm';
  }
  final suffix = h < 12 ? 'AM' : 'PM';
  final h12 = h % 12 == 0 ? 12 : h % 12;
  return '${h12.toString().padLeft(2, '0')}:$mm $suffix';
}

/// 从 [DateTime] 取时刻文本（等价 [formatClock] 的 DateTime 便捷形式）。
String formatClockOf(DateTime time, {required bool use24}) {
  return formatClock(time.hour, time.minute, use24: use24);
}

/// 带秒的时刻（`09:05:03` / `09:05:03 AM`）。
///
/// 秒级条目（快速连续切换活动产生的 1–2 秒段）若只显示到分钟，起止时刻会
/// 双双塌成同一分钟（`07:31–07:31`），时间轴上无法分辨先后。**仅在条目
/// 时长不足 1 分钟时使用**，其余保持分钟粒度以免噪音。
String formatClockWithSeconds(DateTime time, {required bool use24}) {
  final ss = time.second.toString().padLeft(2, '0');
  if (use24) {
    return '${time.hour.toString().padLeft(2, '0')}:'
        '${time.minute.toString().padLeft(2, '0')}:$ss';
  }
  final suffix = time.hour < 12 ? 'AM' : 'PM';
  final h12 = time.hour % 12 == 0 ? 12 : time.hour % 12;
  return '${h12.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}:$ss $suffix';
}

/// 把 [text] 解析为分钟数（0..1439）；解析失败返回 null。
///
/// 接受 `HH:mm`（24 小时制，TimePicker 返回值由调用方拆分，此函数兜底
/// 手输场景）。
int? parseClockToMinutes(String text) {
  final match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(text.trim());
  if (match == null) return null;
  final hour = int.parse(match.group(1)!);
  final minute = int.parse(match.group(2)!);
  if (hour > 23 || minute > 59) return null;
  return hour * 60 + minute;
}
