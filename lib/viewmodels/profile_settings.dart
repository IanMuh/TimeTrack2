import 'dart:convert';

import '../utils/model_utils.dart';

/// 今日页常驻指标种类（用户显式配置，不随左侧筛选联动）。
///
/// 存储值为小写英文；`categoryDuration`/`activityDuration` 需配合
/// [PinnedMetric.targetId] 指向具体分类/活动。
enum MetricKind {
  /// 当日出现过的活动数（去重）。
  activityCount('activity_count'),

  /// 当日总时长（含未分配）。
  totalDuration('total_duration'),

  /// 当日未分配（无主分类）时长。
  restDuration('rest_duration'),

  /// 指定分类（含其子孙分类）下全部活动的时长。
  categoryDuration('category_duration'),

  /// 指定活动的时长。
  activityDuration('activity_duration');

  const MetricKind(this.storageValue);

  final String storageValue;

  /// 是否需要 [PinnedMetric.targetId]（分类/活动 id）。
  bool get needsTarget =>
      this == MetricKind.categoryDuration ||
      this == MetricKind.activityDuration;

  static MetricKind? fromStorageValue(Object? value) {
    final text = value is String ? value : null;
    for (final kind in values) {
      if (kind.storageValue == text) return kind;
    }
    return null; // 未知种类 = 脏数据，由调用方丢弃该项
  }
}

/// 一条常驻指标配置（今日页顶部指标卡的数据源）。
///
/// 与「左侧分类选择」完全解耦：用户配置什么就常驻显示什么，勾选树里的
/// 分类不会让指标卡增减（用户 2026-12-01 明确要求）。
class PinnedMetric {
  const PinnedMetric(this.kind, {this.targetId});

  final MetricKind kind;

  /// `categoryDuration`/`activityDuration` 指向的分类/活动 id；其余为 null。
  ///
  /// ⚠️ 该 id 是**本机库内的 UUID**：跨设备同步后在目标设备可能不存在，
  /// 此时卡片显示占位而非静默消失（见今日页 `_MetricValue.resolved`）。
  final String? targetId;

  /// 稳定键：同类但不同目标的指标可共存（如两个分类各一张卡）。
  String get key =>
      targetId == null ? kind.storageValue : '${kind.storageValue}:$targetId';

  Map<String, Object?> toJson() => {
        'kind': kind.storageValue,
        if (targetId != null) 'targetId': targetId,
      };

  /// 解析单条；脏数据（未知 kind / 需要目标却缺 targetId）返回 null。
  static PinnedMetric? fromJson(Object? value) {
    if (value is! Map) return null;
    final kind = MetricKind.fromStorageValue(value['kind']);
    if (kind == null) return null;
    final target = value['targetId'];
    final targetId = target is String && target.trim().isNotEmpty
        ? target.trim()
        : null;
    if (kind.needsTarget && targetId == null) return null;
    return PinnedMetric(kind, targetId: targetId);
  }

  /// 列表 → JSON 字符串（库内单列存储）。
  static String encodeList(List<PinnedMetric> metrics) {
    return jsonEncode([for (final m in metrics) m.toJson()]);
  }

  /// JSON 字符串 → 列表。任何解析失败/脏项都**逐项跳过**，不整表抛错
  /// （损坏数据不能导致设置读不出来）。
  static List<PinnedMetric> decodeList(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return const [];
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return const [];
    }
    if (decoded is! List) return const [];
    final out = <PinnedMetric>[];
    final seen = <String>{};
    for (final item in decoded) {
      final metric = fromJson(item);
      if (metric == null) continue;
      if (!seen.add(metric.key)) continue; // 去重：同键重复配置只留一条
      out.add(metric);
    }
    return out;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PinnedMetric && other.kind == kind && other.targetId == targetId;

  @override
  int get hashCode => Object.hash(kind, targetId);

  @override
  String toString() => 'PinnedMetric(${kind.storageValue}, $targetId)';
}

/// 提醒方式（持久化存储值为小写英文，见 [ReminderMethod.storageValue]）。
enum ReminderMethod {
  dialog('dialog'),
  banner('banner'),
  silent('silent');

  const ReminderMethod(this.storageValue);

  final String storageValue;

  static ReminderMethod fromStorageValue(Object? value) {
    final text = value is String ? value : null;
    return ReminderMethod.values.firstWhere(
      (method) => method.storageValue == text,
      orElse: () => ReminderMethod.dialog,
    );
  }
}

/// 主题模式（批次 4 持久化；存储值为小写英文）。
///
/// viewmodels 保持零 Flutter 依赖（不 import material 的 ThemeMode）——
/// UI 层负责 String ↔ ThemeMode 映射（app.dart/settings_page）。
enum ThemeModeSetting {
  light('light'),
  dark('dark'),
  system('system');

  const ThemeModeSetting(this.storageValue);

  final String storageValue;

  static ThemeModeSetting fromStorageValue(Object? value) {
    final text = value is String ? value : null;
    return ThemeModeSetting.values.firstWhere(
      (mode) => mode.storageValue == text,
      orElse: () => ThemeModeSetting.light, // 默认浅色（契约 §9.7）
    );
  }
}

/// 领域模型：配置文件（单例，纯类型，零 Flutter 依赖）。
///
/// 本地库中为 id=1 的单行；含提醒设置、"相邻未分配条目合并阈值"与
/// 通用偏好（主题/周始/时制/默认记录时长/快速提醒/后台记录总开关，批次 4）。
class ProfileSettings {
  ProfileSettings({
    this.userId,
    this.reminderMinutes = defaultReminderMinutes,
    this.reminderIntervalMinutes = defaultReminderIntervalMinutes,
    this.reminderMethod = ReminderMethod.dialog,
    this.reminderTimeOfDayMinutes = defaultReminderTimeOfDayMinutes,
    this.mergeNeighborThresholdMinutes = defaultMergeNeighborThresholdMinutes,
    this.themeMode = ThemeModeSetting.light,
    this.weekStartDay = defaultWeekStartDay,
    this.use24HourFormat = defaultUse24HourFormat,
    this.defaultRecordMinutes = defaultDefaultRecordMinutes,
    this.quickReminderEnabled = defaultQuickReminderEnabled,
    this.backgroundTrackingEnabled = defaultBackgroundTrackingEnabled,
    this.pinnedMetrics = defaultPinnedMetrics,
    required this.timezone,
    required this.updatedAt,
  })  : assert(reminderMinutes >= 1 && reminderMinutes <= maxReminderMinutes),
        assert(reminderIntervalMinutes >= 1 &&
            reminderIntervalMinutes <= maxReminderMinutes),
        assert(
          reminderTimeOfDayMinutes >= 0 &&
              reminderTimeOfDayMinutes <= maxTimeOfDayMinutes,
        ),
        assert(mergeNeighborThresholdMinutes >= 0 &&
            mergeNeighborThresholdMinutes <= maxMergeNeighborThresholdMinutes),
        // timezone 语义上非空（fromMap/copyWith 均有空白兜底，直接构造是唯一旁路）。
        // 与构造体硬校验条件一致（均按 trim 判空），debug/release 行为统一。
        assert(timezone.trim().isNotEmpty, 'timezone 不能为空') {
    // release 下 assert 被移除：直接构造空白 timezone 是绕过 fromMap/copyWith
    // 兜底的旁路，空白时区值会随 toMap 持久化污染数据。
    if (timezone.trim().isEmpty) {
      throw ArgumentError.value(timezone, 'timezone', 'timezone 不能为空');
    }
  }

  static const defaultReminderMinutes = 45;
  static const defaultReminderIntervalMinutes = 10;
  static const defaultReminderTimeOfDayMinutes = 540; // 9 * 60
  static const defaultMergeNeighborThresholdMinutes = 1;

  /// 每周起始日：ISO 数字（1=周一 … 7=周日）。UI 呈现周一/周六/周日三选。
  static const defaultWeekStartDay = 1;

  /// 时制：默认 24 小时制。
  static const defaultUse24HourFormat = true;

  /// 默认记录时长（分钟）：临时活动等快捷启动的默认时长。
  static const defaultDefaultRecordMinutes = 25;

  /// 快速提醒（到触发时刻提醒开始记录）默认开。
  static const defaultQuickReminderEnabled = true;

  /// 后台自动记录总开关：默认关（保守——用户显式开启，契约 §6.2 授权引导）。
  static const defaultBackgroundTrackingEnabled = false;

  /// 今日页常驻指标默认值：只放「活动数」一项（首次使用的合理默认）。
  static const List<PinnedMetric> defaultPinnedMetrics = [
    PinnedMetric(MetricKind.activityCount),
  ];

  /// 常驻指标数量上限：防止损坏/恶意数据把指标行撑爆（置于今日页顶部，
  /// 超过一屏只会换行堆叠，故给一个宽松但有界的上限）。
  static const maxPinnedMetrics = 20;

  /// 默认记录时长候选（设计稿：15/25/30/45/60）。
  static const defaultRecordMinutesChoices = [15, 25, 30, 45, 60];

  /// 提醒类分钟数的合理上界（24 小时）：防止极端大值导致异常调度结果。
  static const maxReminderMinutes = 24 * 60;

  /// 提醒时刻（分钟）上界：23:59。
  static const maxTimeOfDayMinutes = 23 * 60 + 59;

  /// 相邻未分配条目合并阈值（分钟）上界：24h——超出将近似合并所有相邻条目。
  static const maxMergeNeighborThresholdMinutes = 24 * 60;

  final String? userId;
  final int reminderMinutes;
  final int reminderIntervalMinutes;
  final ReminderMethod reminderMethod;
  final int reminderTimeOfDayMinutes;

  /// 相邻未分配条目合并判定阈值（分钟），见不变式 7。
  final int mergeNeighborThresholdMinutes;

  /// 主题模式（设备本地偏好的用户可见表达；随行同步——跨设备一致由 LWW 决定）。
  final ThemeModeSetting themeMode;

  /// 每周起始日（ISO：1=周一 … 7=周日）——统计页「本周」范围计算用。
  final int weekStartDay;

  /// 24 小时制（true）/12 小时制（false）——时间线/编辑器等时刻显示用。
  final bool use24HourFormat;

  /// 默认记录时长（分钟）。
  final int defaultRecordMinutes;

  /// 快速提醒开关（触发时刻提醒开始记录；false 时提醒分区的调度静默）。
  final bool quickReminderEnabled;

  /// 后台自动记录总开关（未授权/关闭时不产生自动条目）。
  final bool backgroundTrackingEnabled;

  /// 今日页常驻指标（用户显式配置，不随筛选联动；顺序即展示顺序）。
  final List<PinnedMetric> pinnedMetrics;

  /// 时区标识。注意：`DateTime.now().timeZoneName` 通常为缩写（如 CST），
  /// 非稳定 IANA 标识，跨设备/DST 还原能力有限——当前仅作展示与兼容用途，
  /// 一期不依赖它做跨时区调度；如需精确时区（IANA）留待二期随登录/多时区需求处理。
  final String timezone;
  final DateTime updatedAt;

  static ProfileSettings defaults() {
    // 单次取 now：timezone 与 updatedAt 来自同一时刻（避免跨午夜边界快照不一致）。
    final now = DateTime.now();
    return ProfileSettings(
      timezone: now.timeZoneName,
      updatedAt: now,
    );
  }

  /// 值相等语义：单例配置无稳定 id，逐字段比较（供变更检测/测试断言）。
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileSettings &&
          runtimeType == other.runtimeType &&
          userId == other.userId &&
          reminderMinutes == other.reminderMinutes &&
          reminderIntervalMinutes == other.reminderIntervalMinutes &&
          reminderMethod == other.reminderMethod &&
          reminderTimeOfDayMinutes == other.reminderTimeOfDayMinutes &&
          mergeNeighborThresholdMinutes ==
              other.mergeNeighborThresholdMinutes &&
          themeMode == other.themeMode &&
          weekStartDay == other.weekStartDay &&
          use24HourFormat == other.use24HourFormat &&
          defaultRecordMinutes == other.defaultRecordMinutes &&
          quickReminderEnabled == other.quickReminderEnabled &&
          backgroundTrackingEnabled == other.backgroundTrackingEnabled &&
          _samePinned(other.pinnedMetrics) &&
          timezone == other.timezone &&
          updatedAt == other.updatedAt;

  @override
  int get hashCode => Object.hash(
        userId,
        reminderMinutes,
        reminderIntervalMinutes,
        reminderMethod,
        reminderTimeOfDayMinutes,
        mergeNeighborThresholdMinutes,
        themeMode,
        weekStartDay,
        use24HourFormat,
        defaultRecordMinutes,
        quickReminderEnabled,
        backgroundTrackingEnabled,
        Object.hashAll(pinnedMetrics.map((m) => m.key)),
        timezone,
        updatedAt,
      );

  /// 复制并生成新实例。
  ///
  /// 注意：`copyWith` **不会自动推进 `updatedAt`**——LWW 合并以 updatedAt 决胜负，
  /// 修改业务字段后必须显式传入新的 updatedAt，否则修改会携带旧时间戳
  /// 在同步合并中被远端版本覆盖而丢失。
  ProfileSettings copyWith({
    String? userId,
    bool clearUserId = false,
    int? reminderMinutes,
    int? reminderIntervalMinutes,
    ReminderMethod? reminderMethod,
    int? reminderTimeOfDayMinutes,
    int? mergeNeighborThresholdMinutes,
    ThemeModeSetting? themeMode,
    int? weekStartDay,
    bool? use24HourFormat,
    int? defaultRecordMinutes,
    bool? quickReminderEnabled,
    bool? backgroundTrackingEnabled,
    List<PinnedMetric>? pinnedMetrics,
    String? timezone,
    DateTime? updatedAt,
  }) {
    return ProfileSettings(
      userId: clearUserId ? null : userId ?? this.userId,
      // copyWith 与 fromMap 使用同一钳制：release 下同样保证不变量
      // （构造器 assert 在 release 被移除，故此处必须兜底）。
      reminderMinutes: _clampMinMax(
        reminderMinutes ?? this.reminderMinutes,
        min: 1,
        max: maxReminderMinutes,
      ),
      reminderIntervalMinutes: _clampMinMax(
        reminderIntervalMinutes ?? this.reminderIntervalMinutes,
        min: 1,
        max: maxReminderMinutes,
      ),
      reminderMethod: reminderMethod ?? this.reminderMethod,
      reminderTimeOfDayMinutes:
          _clampTimeOfDay(reminderTimeOfDayMinutes ?? this.reminderTimeOfDayMinutes),
      mergeNeighborThresholdMinutes: _clampMinMax(
        mergeNeighborThresholdMinutes ?? this.mergeNeighborThresholdMinutes,
        min: 0,
        max: maxMergeNeighborThresholdMinutes,
      ),
      themeMode: themeMode ?? this.themeMode,
      weekStartDay: _clampMinMax(
        weekStartDay ?? this.weekStartDay,
        min: 1,
        max: 7,
      ),
      use24HourFormat: use24HourFormat ?? this.use24HourFormat,
      defaultRecordMinutes: _clampMinMax(
        defaultRecordMinutes ?? this.defaultRecordMinutes,
        min: 1,
        max: maxReminderMinutes,
      ),
      quickReminderEnabled: quickReminderEnabled ?? this.quickReminderEnabled,
      backgroundTrackingEnabled:
          backgroundTrackingEnabled ?? this.backgroundTrackingEnabled,
      // 复制为不可变列表：外部拿到的引用改不动内部状态（与其它 getter 一致）。
      pinnedMetrics: List.unmodifiable(
        (pinnedMetrics ?? this.pinnedMetrics)
            .take(maxPinnedMetrics)
            .toList(growable: false),
      ),
      // timezone 语义上应非空：空/空白串回退当前时区（防损坏数据持久化空值）。
      timezone: _nonEmptyOrFallback(timezone ?? this.timezone,
          fallback: DateTime.now().timeZoneName),
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, Object?> toMap() {
    return {
      'user_id': userId,
      'reminder_minutes': reminderMinutes,
      'reminder_interval_minutes': reminderIntervalMinutes,
      'reminder_method': reminderMethod.storageValue,
      'reminder_time_of_day_minutes': reminderTimeOfDayMinutes,
      'merge_neighbor_threshold_minutes': mergeNeighborThresholdMinutes,
      'theme_mode': themeMode.storageValue,
      'week_start_day': weekStartDay,
      'use_24_hour_format': use24HourFormat,
      'default_record_minutes': defaultRecordMinutes,
      'quick_reminder_enabled': quickReminderEnabled,
      'background_tracking_enabled': backgroundTrackingEnabled,
      'pinned_metrics': PinnedMetric.encodeList(pinnedMetrics),
      'timezone': timezone,
      'updated_at': updatedAt.toUtc().toIso8601String(),
    };
  }

  static ProfileSettings fromMap(Map<String, Object?> map) {
    return ProfileSettings(
      userId: readNullableString(map['user_id']),
      reminderMinutes: _clampMinMax(
        readInt(map['reminder_minutes'], fallback: defaultReminderMinutes),
        min: 1,
        max: maxReminderMinutes,
      ),
      reminderIntervalMinutes: _clampMinMax(
        readInt(map['reminder_interval_minutes'],
            fallback: defaultReminderIntervalMinutes),
        min: 1,
        max: maxReminderMinutes,
      ),
      reminderMethod: ReminderMethod.fromStorageValue(map['reminder_method']),
      reminderTimeOfDayMinutes: _clampTimeOfDay(readInt(
          map['reminder_time_of_day_minutes'],
          fallback: defaultReminderTimeOfDayMinutes)),
      mergeNeighborThresholdMinutes: _clampMinMax(
          readInt(map['merge_neighbor_threshold_minutes'],
              fallback: defaultMergeNeighborThresholdMinutes),
          min: 0,
          max: maxMergeNeighborThresholdMinutes),
      themeMode: ThemeModeSetting.fromStorageValue(map['theme_mode']),
      weekStartDay: _clampMinMax(
          readInt(map['week_start_day'], fallback: defaultWeekStartDay),
          min: 1,
          max: 7),
      // readBool 缺键恒回退 false，而 use_24_hour/quick_reminder 默认 true
      // ——缺键（旧版本互通文件/同步行）须显式走默认值分支。
      use24HourFormat: map['use_24_hour_format'] == null
          ? defaultUse24HourFormat
          : readBool(map['use_24_hour_format']),
      defaultRecordMinutes: _clampMinMax(
          readInt(map['default_record_minutes'],
              fallback: defaultDefaultRecordMinutes),
          min: 1,
          max: maxReminderMinutes),
      quickReminderEnabled: map['quick_reminder_enabled'] == null
          ? defaultQuickReminderEnabled
          : readBool(map['quick_reminder_enabled']),
      backgroundTrackingEnabled: map['background_tracking_enabled'] == null
          ? defaultBackgroundTrackingEnabled
          : readBool(map['background_tracking_enabled']),
      // 缺键（旧版本互通文件/同步行）回退空列表，而不是默认「活动数」——
      // 默认值是"首次使用"语义，旧数据应视为"用户还没配过"，前端再兜底。
      pinnedMetrics: map['pinned_metrics'] == null
          ? const []
          : PinnedMetric.decodeList(map['pinned_metrics']),
      timezone: _nonEmptyOrFallback(readString(map['timezone']),
          fallback: DateTime.now().timeZoneName),
      updatedAt: readDateTime(map['updated_at']),
    );
  }

  /// 返回 [value]（trim 后非空）否则 [fallback]；防空白时区值绕过兜底。
  static String _nonEmptyOrFallback(String value, {required String fallback}) {
    return value.trim().isEmpty ? fallback : value;
  }

  /// 常驻指标列表逐项比较（List 的 `==` 是引用比较，不能直接用）。
  bool _samePinned(List<PinnedMetric> other) {
    if (identical(pinnedMetrics, other)) return true;
    if (pinnedMetrics.length != other.length) return false;
    for (var i = 0; i < pinnedMetrics.length; i++) {
      if (pinnedMetrics[i] != other[i]) return false;
    }
    return true;
  }

  /// 将 [value] 钳制到 [min, max]。
  static int _clampMinMax(int value, {required int min, required int max}) {
    if (value < min) return min;
    if (value > max) return max;
    return value;
  }

  /// 将"分钟数"钳制到 [0, maxTimeOfDayMinutes]，防御损坏数据导致的越界提醒时间。
  static int _clampTimeOfDay(int value) {
    if (value < 0) return 0;
    if (value > maxTimeOfDayMinutes) return maxTimeOfDayMinutes;
    return value;
  }
}
