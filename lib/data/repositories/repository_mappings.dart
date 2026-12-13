import 'package:drift/drift.dart';

import '../../viewmodels/action_log.dart';
import '../../viewmodels/activity.dart';
import '../../viewmodels/activity_category.dart';
import '../../viewmodels/profile_settings.dart';
import '../../viewmodels/time_entry.dart';
import '../../viewmodels/tracking_rule.dart';
import '../database/app_database.dart'
    hide ProfileSettings; // 表类与 viewmodels 模型重名，此处用模型。

/// 仓储共享基类：Row <-> 领域模型转换（单一转换点）、统一写路径。
///
/// 时间转换约定：库内列存 UTC ISO8601 字符串（字典序=时间序），
/// Row 字段即 String；转换到领域模型时用 viewmodels 的容错读取，
/// 写入时统一 `toUtc().toIso8601String()`。
mixin RepositoryMappings {
  // ---------------------------------------------------------------------------
  // Activity
  // ---------------------------------------------------------------------------

  /// ActivityRow -> Activity（读取时间字符串容错）。
  Activity activityFromRow(ActivityRow row) {
    return Activity(
      id: row.id,
      userId: row.userId,
      name: row.name,
      color: row.color,
      isFavorite: row.isFavorite,
      updatedAt: readUtc(row.updatedAt),
      deletedAt: readNullableUtc(row.deletedAt),
      isUnassigned: row.isUnassigned,
      isOneOff: row.isOneOff,
    );
  }

  /// Activity -> 插入/更新用 companion（写入统一 UTC ISO8601）。
  ActivitiesCompanion activityToCompanion(Activity activity) {
    return ActivitiesCompanion(
      id: Value(activity.id),
      userId: Value(activity.userId),
      name: Value(activity.name),
      color: Value(activity.color),
      isFavorite: Value(activity.isFavorite),
      updatedAt: Value(utcString(activity.updatedAt)),
      deletedAt: Value(activity.deletedAt == null ? null : utcString(activity.deletedAt!)),
      isUnassigned: Value(activity.isUnassigned),
      isOneOff: Value(activity.isOneOff),
    );
  }

  // ---------------------------------------------------------------------------
  // TimeEntry
  // ---------------------------------------------------------------------------

  /// TimeEntryRow -> TimeEntry。
  TimeEntry timeEntryFromRow(TimeEntryRow row) {
    return TimeEntry(
      id: row.id,
      userId: row.userId,
      activityId: row.activityId,
      activityNameSnapshot: row.activityName,
      activityColorSnapshot: row.activityColor,
      startAt: readUtc(row.startAt),
      endAt: readNullableUtc(row.endAt),
      note: row.note,
      deviceId: row.deviceId,
      updatedAt: readUtc(row.updatedAt),
      deletedAt: readNullableUtc(row.deletedAt),
      isAuto: row.isAuto,
    );
  }

  /// TimeEntry -> companion。
  TimeEntriesCompanion timeEntryToCompanion(TimeEntry entry) {
    return TimeEntriesCompanion(
      id: Value(entry.id),
      userId: Value(entry.userId),
      activityId: Value(entry.activityId),
      activityName: Value(entry.activityNameSnapshot),
      activityColor: Value(entry.activityColorSnapshot),
      startAt: Value(utcString(entry.startAt)),
      endAt: Value(entry.endAt == null ? null : utcString(entry.endAt!)),
      note: Value(entry.note),
      deviceId: Value(entry.deviceId),
      updatedAt: Value(utcString(entry.updatedAt)),
      deletedAt: Value(entry.deletedAt == null ? null : utcString(entry.deletedAt!)),
      isAuto: Value(entry.isAuto),
    );
  }

  // ---------------------------------------------------------------------------
  // ActivityCategory / Link
  // ---------------------------------------------------------------------------

  /// ActivityCategoryRow -> ActivityCategory。
  ActivityCategory categoryFromRow(ActivityCategoryRow row) {
    return ActivityCategory(
      id: row.id,
      userId: row.userId,
      name: row.name,
      color: row.color,
      updatedAt: readUtc(row.updatedAt),
      deletedAt: readNullableUtc(row.deletedAt),
      parentId: row.parentId,
    );
  }

  /// ActivityCategory -> companion。
  ActivityCategoriesCompanion categoryToCompanion(ActivityCategory category) {
    return ActivityCategoriesCompanion(
      id: Value(category.id),
      userId: Value(category.userId),
      name: Value(category.name),
      color: Value(category.color),
      updatedAt: Value(utcString(category.updatedAt)),
      deletedAt: Value(category.deletedAt == null ? null : utcString(category.deletedAt!)),
      parentId: Value(category.parentId),
    );
  }

  /// ActivityCategoryLinkRow -> ActivityCategoryLink。
  ActivityCategoryLink linkFromRow(ActivityCategoryLinkRow row) {
    return ActivityCategoryLink(
      id: row.id,
      userId: row.userId,
      activityId: row.activityId,
      categoryId: row.categoryId,
      isPrimary: row.isPrimary,
      sortOrder: row.sortOrder,
      updatedAt: readUtc(row.updatedAt),
      deletedAt: readNullableUtc(row.deletedAt),
    );
  }

  /// ActivityCategoryLink -> companion。
  ActivityCategoryLinksCompanion linkToCompanion(ActivityCategoryLink link) {
    return ActivityCategoryLinksCompanion(
      id: Value(link.id),
      userId: Value(link.userId),
      activityId: Value(link.activityId),
      categoryId: Value(link.categoryId),
      isPrimary: Value(link.isPrimary),
      sortOrder: Value(link.sortOrder),
      updatedAt: Value(utcString(link.updatedAt)),
      deletedAt: Value(link.deletedAt == null ? null : utcString(link.deletedAt!)),
    );
  }

  // ---------------------------------------------------------------------------
  // ProfileSettings / ActionLog
  // ---------------------------------------------------------------------------

  /// ProfileSettingsRow -> ProfileSettings。
  ///
  /// 防御库内损坏数据：timezone 空白/缺失回退当前时区（模型构造函数对空白
  /// 会抛错，读取路径不因一行脏数据崩溃）；**数值经 copyWith 钳制归一**
  ///（r 修复）——构造器对数值只有 assert（release 被移除），直接构造会让
  /// release 下库内越界脏数据（如 reminderMinutes=100000）无兜底进入下游
  /// 调度；copyWith 在 debug/release 均执行 clamp，与写入端同一钳制口径。
  ProfileSettings settingsFromRow(ProfileSettingsRow row) {
    final timezone = row.timezone.trim().isEmpty
        ? DateTime.now().timeZoneName
        : row.timezone;
    return ProfileSettings.defaults().copyWith(
      userId: row.userId,
      reminderMinutes: row.reminderMinutes,
      reminderIntervalMinutes: row.reminderIntervalMinutes,
      reminderMethod: ReminderMethod.fromStorageValue(row.reminderMethod),
      reminderTimeOfDayMinutes: row.reminderTimeOfDayMinutes,
      mergeNeighborThresholdMinutes: row.mergeNeighborThresholdMinutes,
      themeMode: ThemeModeSetting.fromStorageValue(row.themeMode),
      weekStartDay: row.weekStartDay,
      use24HourFormat: row.use24HourFormat,
      defaultRecordMinutes: row.defaultRecordMinutes,
      quickReminderEnabled: row.quickReminderEnabled,
      backgroundTrackingEnabled: row.backgroundTrackingEnabled,
      // 逐项容错解析：损坏的 JSON/未知 kind 只丢弃该项，不阻塞设置读取。
      pinnedMetrics: PinnedMetric.decodeList(row.pinnedMetrics),
      timezone: timezone,
      updatedAt: readUtc(row.updatedAt),
    );
  }

  /// ProfileSettings -> companion（id 恒 1 单例）。
  ProfileSettingsCompanion settingsToCompanion(ProfileSettings settings) {
    return ProfileSettingsCompanion(
      id: const Value(1),
      userId: Value(settings.userId),
      reminderMinutes: Value(settings.reminderMinutes),
      reminderIntervalMinutes: Value(settings.reminderIntervalMinutes),
      reminderMethod: Value(settings.reminderMethod.storageValue),
      reminderTimeOfDayMinutes: Value(settings.reminderTimeOfDayMinutes),
      mergeNeighborThresholdMinutes: Value(settings.mergeNeighborThresholdMinutes),
      themeMode: Value(settings.themeMode.storageValue),
      weekStartDay: Value(settings.weekStartDay),
      use24HourFormat: Value(settings.use24HourFormat),
      defaultRecordMinutes: Value(settings.defaultRecordMinutes),
      quickReminderEnabled: Value(settings.quickReminderEnabled),
      backgroundTrackingEnabled: Value(settings.backgroundTrackingEnabled),
      pinnedMetrics: Value(PinnedMetric.encodeList(settings.pinnedMetrics)),
      timezone: Value(settings.timezone),
      updatedAt: Value(utcString(settings.updatedAt)),
    );
  }

  /// ActionLogRow -> ActionLog。
  ActionLog actionLogFromRow(ActionLogRow row) {
    return ActionLog(
      id: row.id,
      userId: row.userId,
      actionType: ActionType.fromStorageValue(row.actionType),
      activityId: row.activityId,
      entryId: row.entryId,
      message: row.message,
      occurredAt: readUtc(row.occurredAt),
      deviceId: row.deviceId,
      updatedAt: readUtc(row.updatedAt),
      deletedAt: readNullableUtc(row.deletedAt),
    );
  }

  /// ActionLog -> companion。
  ActionLogsCompanion actionLogToCompanion(ActionLog log) {
    return ActionLogsCompanion(
      id: Value(log.id),
      userId: Value(log.userId),
      actionType: Value(log.actionType.storageValue),
      activityId: Value(log.activityId),
      entryId: Value(log.entryId),
      message: Value(log.message),
      occurredAt: Value(utcString(log.occurredAt)),
      deviceId: Value(log.deviceId),
      updatedAt: Value(utcString(log.updatedAt)),
      deletedAt: Value(log.deletedAt == null ? null : utcString(log.deletedAt!)),
    );
  }

  // ---------------------------------------------------------------------------
  // TrackingRule
  // ---------------------------------------------------------------------------

  /// TrackingRuleRow -> TrackingRule。
  TrackingRule trackingRuleFromRow(TrackingRuleRow row) {
    return TrackingRule(
      id: row.id,
      userId: row.userId,
      pattern: row.pattern,
      matchKind: TrackingRuleMatchKind.fromStorageValue(row.matchKind),
      activityId: row.activityId,
      syncEnabled: row.syncEnabled,
      enabled: row.enabled,
      updatedAt: readUtc(row.updatedAt),
      deletedAt: readNullableUtc(row.deletedAt),
    );
  }

  /// TrackingRule -> companion。
  TrackingRulesCompanion trackingRuleToCompanion(TrackingRule rule) {
    return TrackingRulesCompanion(
      id: Value(rule.id),
      userId: Value(rule.userId),
      pattern: Value(rule.pattern),
      matchKind: Value(rule.matchKind.storageValue),
      activityId: Value(rule.activityId),
      syncEnabled: Value(rule.syncEnabled),
      enabled: Value(rule.enabled),
      updatedAt: Value(utcString(rule.updatedAt)),
      deletedAt: Value(rule.deletedAt == null ? null : utcString(rule.deletedAt!)),
    );
  }

  // ---------------------------------------------------------------------------
  // 时间工具
  // ---------------------------------------------------------------------------

  /// 解析库内 UTC ISO8601 字符串为本地 DateTime（返回本地时刻）。
  ///
  /// 严格校验携带时区偏移（`parsed.isUtc`）：无偏移字符串（如
  /// `2026-08-10T04:00:00`）会被 Dart 按本地时间解释，`toLocal()` 原样返回后
  /// 再经 `utcString` 写回会漂移一个时区差，破坏"字典序=时间序"的跨日拆分/
  /// 重叠裁剪/LWW 比较——库内混入无偏移值视为数据损坏直接抛错。
  /// **偏移形态边界（已评估挂起）**：`+00:00`/`+08:00` 等非 Z 偏移文本解析后
  /// isUtc=true 可过校验（绝对时刻正确）；其文本与 Z 形式字典序不同（`+`
  /// 0x2B < `.` 0x2E < `Z` 0x5A），若与 Z 形式混存库内会破坏字典序=时间序。
  /// 实际不可达：写入端恒用 [utcString]（Z 形式），外部导入在入库存前已归一
  /// 为 Z；非 Z 文本仅来自第三方手工写库，测试锁定接受偏移输入为既有契约
  ///（见 time_mappings_test "readUtc 接受非零时区偏移"），此处保持不收紧。
  DateTime readUtc(String value) {
    // **trim（r 修复）**：与 [readNullableUtc] 口径对齐——同一份脏数据（带
    // 首尾空白的 ISO8601）在可空列能读、在非空列却抛 FormatException，
    // 会让"一颗脏行阻塞整轮同步"。
    final parsed = DateTime.tryParse(value.trim());
    if (parsed == null || !parsed.isUtc) {
      throw FormatException('库内时间字段非法（应为带偏移的 UTC ISO8601）：$value');
    }
    return parsed.toLocal();
  }

  /// 解析可空 UTC ISO8601 字符串；null/空白返回 null（与 [readUtc] 同校验）。
  DateTime? readNullableUtc(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    final parsed = DateTime.tryParse(value.trim());
    if (parsed == null || !parsed.isUtc) {
      throw FormatException('库内时间字段非法（应为带偏移的 UTC ISO8601）：$value');
    }
    return parsed.toLocal();
  }

  /// DateTime -> UTC ISO8601 字符串（写入统一格式，**固定 6 位微秒**）。
  ///
  /// 关键不变式："字典序 = 时间序"。Dart 的 `toIso8601String` 小数位宽度不固定
  /// （微秒为 0 时输出 3 位毫秒或省略，非 0 时输出 6 位），混存时 `'Z'(0x5A)`
  /// 会排在 `'.'`(0x2E) 之前导致字典序反转——跨日拆分/重叠裁剪/LWW 的 SQL
  /// 字符串比较都会错。统一补到 6 位微秒（`UTC 偏移恒为 Z`）保证字典序恒等于时间序。
  String utcString(DateTime value) {
    final utc = value.toUtc();
    final iso = utc.toIso8601String(); // 形如 ...T00:00:00.123Z / .123456Z / ...T00:00:00Z
    // 小数部分补到 6 位微秒：3 位（毫秒/整秒）补 3 个零，6 位原样。
    // 注：raw string 中 `$` 原样传给正则 = 结束锚点；写 `\$` 反而匹配字面 $（恒不命中）。
    final match = _utcFractionRe.firstMatch(iso);
    if (match == null) {
      // **无小数段兜底（r 修复）**：Dart 的 toIso8601String 在微秒、毫秒均为
      // 0 时会省略小数段（输出 `...T00:00:00Z`）。原实现直接抛 StateError，
      // 使整条写库/同步写入失败。补 `.000000` 既保持"字典序=时间序"不变式，
      // 又避免写路径硬失败。
      if (iso.endsWith('Z') && !iso.contains('.')) {
        return '${iso.substring(0, iso.length - 1)}.000000Z';
      }
      // 其余形态（格式真异常）：仍 fail-fast——静默返回原串会无声破坏
      // "字典序=时间序"（LWW/跨日拆分全错且无告警）。
      throw StateError('utcString 无法识别 toIso8601String 输出格式：$iso');
    }
    final micros = match.group(1)! + (match.group(2) ?? '000');
    return iso.replaceRange(match.start, match.end, '.${micros}Z');
  }
}

/// 匹配 ISO8601 小数秒段（复用，防每次写库新建 RegExp）。
final _utcFractionRe = RegExp(r'\.(\d{3})(\d{3})?Z$');


