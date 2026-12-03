import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../components/activity_picker/activity_picker.dart';
import '../components/activity_picker/activity_picker_forms.dart';
import '../components/activity_picker/category_manager.dart';
import '../providers/bootstrap.dart';
import '../providers/data.dart';
import '../providers/engines.dart';
import '../viewmodels/activity.dart';
import '../viewmodels/commands/command_invocation.dart';

/// 打开计时页同款「活动-分类」选择器。
///
/// 计时页焦点卡与全局计时条必须共用同一份装配逻辑（模型、分类增删改、
/// 活动新建/编辑），否则两处入口的能力会漂移。调用方只负责选中后的动作
/// （计时页/壳层均经 `switch` 指令通道）。
Future<void> showTimerActivityPicker(
  BuildContext context,
  WidgetRef ref, {
  required ValueChanged<Activity> onSelect,
  String? currentActivityId,
}) async {
  final model = _buildPickerModel(ref);
  final events = _buildPickerEvents(ref, onSelect: onSelect);

  // 契约 §5.1：桌面双栏弹窗左栏固定 232px，紧凑视口改用底部抽屉。
  if (MediaQuery.sizeOf(context).width >= 600) {
    await showActivityCategoryPickerDialog(
      context,
      model: model,
      events: events,
      currentActivityId: currentActivityId,
    );
  } else {
    await showActivityCategoryPickerSheet(
      context,
      model: model,
      events: events,
      currentActivityId: currentActivityId,
    );
  }
}

/// 直接打开单个活动的编辑表单（长按活动卡片 / 卡片编辑按钮共用）。
///
/// 与选择器内的长按编辑不同，这里不经过“先选分类再选活动”的路径，适合用户
/// 已经定位到具体活动后直接改名称/颜色/分类。
Future<bool> showTimerActivityEditor(
  BuildContext context,
  WidgetRef ref,
  Activity activity,
) async {
  final model = _buildPickerModel(ref);
  final events = _buildPickerEvents(ref, onSelect: (_) {});
  final result = await showEditActivityForm(context, activity, model, events);
  return result ?? false;
}

/// 分类管理弹窗：分类可点击编辑，事项可拖到分类完成归类。
///
/// 分类仍属于“活动-分类”域，不新增独立设置页；入口只放在计时页快捷区，
/// 避免把分类编辑再藏回选择器长按手势。
Future<void> showTimerCategoryManager(
  BuildContext context,
  WidgetRef ref,
) async {
  final events = _buildPickerEvents(ref, onSelect: (_) {});
  await showActivityCategoryManagerDialog(
    context,
    model: _buildPickerModel(ref),
    events: events,
    reload: () async {
      // 写入后 CategoryStore 的 dataRevision 触发的 reload 是异步的；显式
      // await 一次，确保分类链接已刷新再重装配模型（否则移除键/归类路径
      // 会停留在旧快照，直到下一次无关重建才更新）。
      await ref.read(categoryStoreProvider).reload();
      return _buildPickerModel(ref);
    },
  );
}

ActivityPickerEvents _buildPickerEvents(
  WidgetRef ref, {
  required ValueChanged<Activity> onSelect,
}) {
  final categories = ref.read(categoryStoreProvider);
  return ActivityPickerEvents(
    onSelectActivity: onSelect,
    onCreateActivity: (draft) => _createActivity(ref, draft),
    onCreateCategory: (draft) async => (await categories.createCategory(
      name: draft.name,
      color: draft.color,
      parentId: draft.parentId,
    )).isSuccess,
    onEditCategory: (category) async => (await categories.updateCategory(
      name: category.name,
      color: category.color,
      parentId: category.parentId,
      clearParentId: category.parentId == null,
      category: category,
    )).isSuccess,
    onDeleteCategory: (category) async =>
        (await categories.deleteCategory(category.id)).isSuccess,
    onEditActivity: (activity) => _editActivity(ref, activity),
    onEditActivityCategories: (activityId, primaryCategoryId, secondaryIds) =>
        _applyLinks(ref, activityId, primaryCategoryId, secondaryIds),
  );
}

ActivityPickerModel _buildPickerModel(WidgetRef ref) {
  final category = ref.read(categoryStoreProvider);
  final activities = ref.read(activitiesProvider).value ?? const <Activity>[];
  final primary = <String, String?>{};
  final all = <String, Set<String>>{};
  for (final link in category.links) {
    all.putIfAbsent(link.activityId, () => {}).add(link.categoryId);
    if (link.isPrimary) primary[link.activityId] = link.categoryId;
  }
  // 无主分类键显式 null（"未分类"可辨识）。
  for (final activity in activities) {
    primary.putIfAbsent(activity.id, () => null);
    all.putIfAbsent(activity.id, () => {});
  }
  return ActivityPickerModel(
    activities: activities,
    categories: category.all,
    descendantsOf: category.descendantsOf,
    childrenByParent: category.childrenByParent,
    categoryNameChain: category.categoryNameChains,
    primaryCategoryIdByActivity: primary,
    categoryIdsByActivity: all,
  );
}

Future<bool> _createActivity(WidgetRef ref, ActivityDraft draft) async {
  // 经指令通道新建（activity_create，单条撤销记录）；从结果载荷取回
  // 新活动实体以继续分类关联。
  final result = await ref
      .read(commandDispatcherProvider)
      .dispatch(
        CommandInvocation(
          name: 'activity_create',
          args: [draft.name],
          options: {
            'color': draft.color.toString(),
            if (draft.oneOff) 'one_off': 'true',
          },
        ),
      );
  final created = _payloadOf(result);
  if (created is! Activity) return false;
  return _applyLinks(
    ref,
    created.id,
    draft.mainCategoryId,
    draft.secondaryCategoryIds,
  );
}

Future<bool> _editActivity(WidgetRef ref, Activity activity) async {
  final result = await ref
      .read(activityRepositoryProvider)
      .updateActivity(
        activity: activity,
        name: activity.name,
        color: activity.color,
      );
  return result.isSuccess;
}

Future<bool> _applyLinks(
  WidgetRef ref,
  String activityId,
  String? mainCategoryId,
  List<String> secondaryIds,
) async {
  final result = await ref
      .read(categoryStoreProvider)
      .setActivityCategories(
        activityId: activityId,
        primaryCategoryId: mainCategoryId,
        secondaryCategoryIds: secondaryIds,
      );
  return result.isSuccess;
}

/// CommandResult 载荷提取（成功返回 data；失败/空载返回 null）。
Object? _payloadOf(CommandResult result) => switch (result) {
  final CommandSuccess success => success.data,
  final CommandFailure _ => null,
};
