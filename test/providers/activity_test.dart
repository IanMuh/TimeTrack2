/// PR4-b 第一步：活动写路径的通知从 `ChangeNotifier` 迁移到 `activityProvider`。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/providers/stores.dart';
import 'package:timetrack2/utils/result.dart';
import 'package:timetrack2/viewmodels/activity.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';

import '../support/provider_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('activityProvider 跟随 activity_create 指令与直接写路径递增', () async {
    final container = createTestContainer();
    final store = await pumpAppStore(container);
    final revisionBefore = store.dataRevision.value;

    expect(container.read(activityProvider), 0);

    final result = await store.dispatcher.dispatch(
      CommandInvocation(name: 'activity_create', args: ['阅读']),
    );
    expect(result, isA<CommandSuccess>());
    expect(container.read(activityProvider), 1);
    expect(store.dataRevision.value, revisionBefore + 1);

    final created = await container
        .read(activityProvider.notifier)
        .createActivity(name: '运动', color: 0xFF00FF00);
    expect(created, isA<AppSuccess<Activity>>());
    // **不能只数通知次数**：即使 createActivity 忽略传入的 name/color、或
    // onChanged 在未落库时被触发，计数照样递增。断言写入内容 + 回查仓储。
    final activity = created.requireValue();
    expect(activity.name, '运动');
    expect(activity.color, 0xFF00FF00);
    final persisted = await store.activities.activities();
    expect(
      persisted.requireValue().map((a) => a.name),
      contains('运动'),
      reason: '新建活动必须真的落库',
    );
    expect(container.read(activityProvider), 2);
  });

  test('撤销恢复也推进 activityProvider（applier onApplied 回调）', () async {
    final container = createTestContainer();
    final store = await pumpAppStore(container);
    // 先触发 build，让 onChanged 挂上（之后写入才能被捕捉）。
    expect(container.read(activityProvider), 0);

    await store.dispatcher.dispatch(
      CommandInvocation(name: 'activity_create', args: ['阅读']),
    );
    expect(container.read(activityProvider), 1);

    final revisionBeforeUndo = store.dataRevision.value;
    final undone = await store.undo.undo();
    expect(undone.isSuccess, isTrue);
    // **计数掩盖不了"applier 空转"**：核对软删真的落库（不变式 9）。
    expect(store.dataRevision.value, revisionBeforeUndo + 1,
        reason: '撤销也是数据变更来源，须 bump 修订号');
    final all = await store.activities.activities(includeDeleted: true);
    expect(
      all.requireValue().where((a) => a.name == '阅读' && a.isDeleted),
      isNotEmpty,
      reason: '撤销新建 = 软删该行（含墓碑可见）',
    );
    final visible = await store.activities.activities();
    expect(
      visible.requireValue().where((a) => a.name == '阅读'),
      isEmpty,
      reason: '软删后默认查询不再返回',
    );
    expect(container.read(activityProvider), 2);
  });
}

