import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/api/supabase/sync_backend.dart';
import 'package:timetrack2/app.dart';

import '../support/provider_harness.dart';
import 'package:timetrack2/components/tnum_text.dart';
import 'package:timetrack2/components/controls.dart' show AppCheckbox, AppChip;
import 'package:timetrack2/components/selection_tree.dart';
import 'package:timetrack2/components/share_pie_chart.dart';
import 'package:timetrack2/pages/timer_page.dart';
import 'package:timetrack2/pages/today_page.dart';
import 'package:timetrack2/utils/result.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';
import 'package:timetrack2/viewmodels/profile_settings.dart';

/// 计时页 / 今日页集成测试（内存库 + fake 后端 + 指令通道驱动真实数据）。
///
/// 范式对齐 test/stores/app_store_test.dart 与 app_shell_test.dart：
/// runStartupChecks=false；store 在测试体内 dispose（ClockStore 周期
/// Timer 必须测试体内取消——flutter_test 收尾检查早于 addTearDown）。
class _FakeBackend implements SyncBackend {
  @override
  bool get isConfigured => true;

  @override
  late final Stream<String?> authStateStream = Stream<String?>.multi(
    (controller) => controller.add(null),
    isBroadcast: true,
  );

  @override
  String? get currentUserId => null;

  @override
  Future<AppResult<void>> sendMagicLink(String email) async =>
      const AppSuccess(null);

  @override
  Future<AppResult<String>> verifyEmailOtp(String email, String token) async =>
      AppSuccess('user-1');

  @override
  Future<AppResult<SyncReport>> syncNow() async => const AppSuccess(
    SyncReport(
      target: SyncTarget.supabase,
      wasFullSync: false,
      pulledRows: 0,
      pushedRows: 0,
    ),
  );

  @override
  Future<AppResult<void>> signOut() async => const AppSuccess(null);
}

/// 套件时钟：真实**当日凌晨** 00:30——早于快速提醒触发时刻（09:00），
/// 防其模态在 pumpAndSettle 中弹出挡交互；又与 add 指令的 HH:MM 解析
/// （dispatcher 取真实今日）保持同一自然日，页面指标/明细日期一致。
final DateTime _harnessNow = () {
  final r = DateTime.now();
  return DateTime(r.year, r.month, r.day, 0, 30);
}();

Future<TestStore> _createStore() => pumpAppStore(
  createTestContainer(backend: _FakeBackend(), now: () => _harnessNow),
);

Future<void> _pumpApp(
  WidgetTester tester,
  TestStore store, {
  Size size = const Size(1280, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    TimeTrack2App(container: store.container, locale: const Locale('zh')),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('计时页：未运行态焦点卡 + 快捷区分类行 + 三态正常', (tester) async {
    final store = await _createStore();
    await _pumpApp(tester, store);
    expect(tester.takeException(), isNull);
    // 焦点卡 + 全局计时条两处"未在记录"。
    expect(find.text('未在记录'), findsNWidgets(2));
    // 快捷区：分类 chip 行 + 全部入口。
    expect(find.text('全部'), findsOneWidget);
    // 今日累计与会话数角标在焦点卡。
    expect(find.text('今日累计'), findsOneWidget);
    expect(find.text('会话数'), findsOneWidget);
    store.dispose();
  });

  testWidgets('计时页：切换分类筛选不改变各分类计数', (tester) async {
    final store = await _createStore();
    final catA = await store.category.createCategory(
      name: '计数A',
      color: 0xff6366f1,
      parentId: null,
    );
    final catB = await store.category.createCategory(
      name: '计数B',
      color: 0xff22c55e,
      parentId: null,
    );
    expect(catA.isSuccess && catB.isSuccess, isTrue);
    final allActivities = (await store.activities.activities()).requireValue();
    final ordinary = allActivities.where((a) => !a.isUnassigned).toList();
    await store.category.setActivityCategories(
      activityId: ordinary[0].id,
      primaryCategoryId: catA.requireValue().id,
    );
    await store.category.setActivityCategories(
      activityId: ordinary[1].id,
      primaryCategoryId: catB.requireValue().id,
    );

    await _pumpApp(tester, store);
    final allChip = find.widgetWithText(AppChip, '全部');
    final chipA = find.widgetWithText(AppChip, '计数A');
    final chipB = find.widgetWithText(AppChip, '计数B');
    final totalBefore = tester.widget<AppChip>(allChip).count;
    expect(totalBefore, greaterThan(0));
    expect(tester.widget<AppChip>(chipA).count, 1);
    expect(tester.widget<AppChip>(chipB).count, 1);

    await tester.tap(chipA);
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppChip>(allChip).count,
      totalBefore,
      reason: '“全部”计数不应随筛选条件改变',
    );
    expect(tester.widget<AppChip>(chipA).count, 1);
    expect(tester.widget<AppChip>(chipB).count, 1, reason: '其他分类计数不应随当前筛选缩水');
    store.dispose();
  });

  testWidgets('计时页：桌面与窄窗焦点区均为左右分栏', (tester) async {
    final store = await _createStore();
    await _pumpApp(tester, store);

    // 1280 桌面：环在左，今日累计/会话数在右。
    expect(find.byKey(const ValueKey('timer-focus-wide')), findsOneWidget);
    expect(find.byKey(const ValueKey('timer-focus-narrow')), findsNothing);
    final ring = find.byKey(const ValueKey('timer-session-ring'));
    final statsLabel = find.text('今日累计');
    expect(
      tester.getCenter(statsLabel).dx,
      greaterThan(tester.getCenter(ring).dx),
      reason: '桌面焦点区为左右分栏（统计列在环右侧）',
    );

    // 800 窄窗（底部导航形态）：仍左右分栏，两半等宽。
    tester.view.physicalSize = const Size(800, 900);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('timer-focus-narrow')), findsOneWidget);
    expect(find.byKey(const ValueKey('timer-focus-wide')), findsNothing);
    expect(find.byType(VerticalDivider), findsNothing, reason: '移动端中间不再有分隔线');
    final ringSection = find.byKey(const ValueKey('timer-focus-ring-section'));
    final controlsSection = find.byKey(
      const ValueKey('timer-focus-controls-section'),
    );
    expect(
      tester.getSize(ringSection).width,
      closeTo(tester.getSize(controlsSection).width, 0.1),
      reason: '环区与控制区各占一半宽度',
    );
    expect(
      tester.getCenter(statsLabel).dx,
      greaterThan(tester.getCenter(ring).dx),
      reason: '窄窗统计/操作仍在环的右侧，而不是下方',
    );
    store.dispose();
  });

  testWidgets('紧凑档：焦点区左右各半居中，快捷活动双列且行拆两行', (tester) async {
    final store = await _createStore();
    await _pumpApp(tester, store, size: const Size(390, 844));

    // 焦点区：环在左半区、信息在右半区，两半等宽，中间无分隔线。
    expect(find.byKey(const ValueKey('timer-focus-narrow')), findsOneWidget);
    expect(find.byType(VerticalDivider), findsNothing);
    final ringSection = find.byKey(const ValueKey('timer-focus-ring-section'));
    final controlsSection = find.byKey(
      const ValueKey('timer-focus-controls-section'),
    );
    final ring = find.byKey(const ValueKey('timer-session-ring'));
    final statsLabel = find.text('今日累计');
    expect(
      tester.getSize(ringSection).width,
      closeTo(tester.getSize(controlsSection).width, 0.1),
      reason: '环区与控制区各占一半宽度',
    );
    expect(
      tester.getCenter(statsLabel).dx,
      greaterThan(tester.getCenter(ring).dx),
      reason: '窄窗信息在环右侧',
    );
    expect(
      tester.getCenter(ring).dy,
      closeTo(tester.getCenter(controlsSection).dy, 24),
      reason: '两块在半区内部垂直居中',
    );

    // 快捷活动：双列，行高 64，名称第一行、分类+时长第二行。
    final rows = find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> &&
          key.value.startsWith('timer-activity-row-');
    });
    expect(rows, findsWidgets);
    final rowKeys = [
      for (final element in rows.evaluate()) element.widget.key!,
    ];
    final rowXs = {
      for (final key in rowKeys) tester.getTopLeft(find.byKey(key)).dx,
    };
    expect(rowXs.length, 2, reason: '390 宽度下快捷活动应为双列');

    final firstRow = rows.first;
    // 行内容 64 + 行间距 4（margin 在 keyed 容器外由渲染盒计入）。
    expect(tester.getSize(firstRow).height, 68);
    final rowKey =
        tester.widget<AnimatedContainer>(firstRow).key! as ValueKey<String>;
    final id = rowKey.value.substring('timer-activity-row-'.length);
    final rowName = find
        .descendant(of: firstRow, matching: find.byType(Text))
        .first;
    final meta = find.byKey(ValueKey('timer-activity-meta-$id'));
    expect(meta, findsOneWidget);
    expect(
      tester.getCenter(meta).dy,
      greaterThan(tester.getCenter(rowName).dy),
      reason: '分类路径/时长在活动名下一行',
    );

    expect(tester.takeException(), isNull);
    store.dispose();
  });

  testWidgets('计时页：切换活动 → 焦点卡运行态；再击确认中间态；停止回落', (tester) async {
    final store = await _createStore();
    await _pumpApp(tester, store);
    await store.dispatcher.dispatch(
      CommandInvocation(name: 'switch', args: const ['学习']),
    );
    await tester.pumpAndSettle();
    // 焦点卡 + 计时条 + 快捷卡三处"学习"。
    expect(find.text('学习'), findsNWidgets(3));
    expect(find.text('今日累计'), findsOneWidget);

    // 再击确认中间态：点"通勤"卡（种子活动之一）→ 提示条出现；再击 → 切换。
    await tester.tap(find.text('通勤'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('再击确认切换'), findsOneWidget);
    // 2.5s 未确认自动取消（中间态回退）。
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('再击确认切换'), findsNothing);
    // 双击直接切换（契约 4.1 已定交互）。
    final card = tester.getCenter(find.text('通勤'));
    await tester.tapAt(card);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(card);
    await tester.pumpAndSettle();
    expect(store.timer.runningEntry?.activityNameSnapshot, '通勤');

    // 页面级停止（作用域到 TimerPage）→ 回落未记录。
    await tester.tap(
      find.descendant(of: find.byType(TimerPage), matching: find.text('停止')),
    );
    await tester.pumpAndSettle();
    expect(find.text('未在记录'), findsNWidgets(2));
    store.dispose();
  });

  testWidgets('计时页：分类 chip 过滤快捷活动；临时活动即开即记', (tester) async {
    final store = await _createStore();
    // 建分类"工作"并把 学习 归入（经分类仓储 + link）。
    final created = await store.category.createCategory(
      name: '代码开发',
      color: 0xff6366f1,
      parentId: null,
    );
    expect(created.isSuccess, isTrue);
    final learn = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '学习');
    await store.category.setActivityCategories(
      activityId: learn.id,
      primaryCategoryId: created.requireValue().id,
      secondaryCategoryIds: const [],
    );

    await _pumpApp(tester, store);
    // chip 行含"代码开发"；点击过滤：学习在、通勤不在。分组头/路径也会
    // 出现同名文字，因此按 chip 组件定位，避免歧义。
    await tester.tap(find.widgetWithText(AppChip, '代码开发'));
    await tester.pump();
    expect(find.text('学习'), findsWidgets);
    expect(find.text('通勤'), findsNothing);

    // 临时活动：一键创建（一次性活动）+ 切换。
    await tester.tap(find.text('临时活动'));
    await tester.pumpAndSettle();
    expect(store.timer.runningEntry?.activityNameSnapshot, '临时活动');
    expect(store.timer.runningEntry?.activityId != null, isTrue);
    store.dispose();
  });

  testWidgets('计时页：长按/卡片编辑按钮进入活动编辑且不触发切换', (tester) async {
    final store = await _createStore();
    await _pumpApp(tester, store);
    final commute = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '通勤');
    final row = find.byKey(ValueKey('timer-activity-row-${commute.id}'));
    expect(row, findsOneWidget);

    // 长按：打开编辑表单，而不是原来的选择器/切换。
    await tester.longPress(find.text('通勤'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('编辑'), findsOneWidget);
    expect(store.timer.runningEntry, isNull, reason: '编辑手势不应切换活动');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    // 卡片编辑按钮：同一编辑入口，且点击不会冒泡成卡片单击切换。
    final editButton = find.descendant(
      of: row,
      matching: find.byTooltip('编辑活动'),
    );
    expect(editButton, findsOneWidget);
    await tester.tap(editButton);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('编辑'), findsOneWidget);
    expect(store.timer.runningEntry, isNull, reason: '编辑按钮不应触发切换');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    store.dispose();
  });

  testWidgets('计时页：分类编辑入口打开分类管理，点击分类直接编辑', (tester) async {
    final store = await _createStore();
    final created = await store.category.createCategory(
      name: '代码开发',
      color: 0xff6366f1,
      parentId: null,
    );
    expect(created.isSuccess, isTrue);
    final categoryId = created.requireValue().id;
    await _pumpApp(tester, store);
    await tester.tap(find.byTooltip('编辑分类'));
    await tester.pumpAndSettle();
    expect(find.text('分类管理'), findsOneWidget);
    expect(find.text('新建分类'), findsOneWidget);
    expect(find.text('代码开发'), findsWidgets);
    expect(find.byTooltip('编辑分类'), findsOneWidget, reason: '分类行不再有编辑按钮');
    await tester.tap(
      find.byKey(ValueKey('category-manager-category-$categoryId')),
    );
    await tester.pumpAndSettle();
    expect(find.text('编辑'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog).last,
        matching: find.text('取消'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('分类管理'), findsNothing);
    store.dispose();
  });

  testWidgets('计时页：分类文件夹可折叠与展开', (tester) async {
    final store = await _createStore();
    final parent = await store.category.createCategory(
      name: '项目',
      color: 0xff6366f1,
      parentId: null,
    );
    final parentId = parent.requireValue().id;
    final child = await store.category.createCategory(
      name: '子项目',
      color: 0xff22c55e,
      parentId: parentId,
    );
    final childId = child.requireValue().id;
    final commute = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '通勤');
    await store.category.setActivityCategories(
      activityId: commute.id,
      primaryCategoryId: childId,
    );
    await _pumpApp(tester, store);
    await tester.tap(find.byTooltip('编辑分类'));
    await tester.pumpAndSettle();

    final childFolder = find.byKey(
      ValueKey('category-manager-category-$childId'),
    );
    final childActivity = find.byKey(
      ValueKey('category-manager-folder-activity-${commute.id}'),
    );
    final toggle = find.byKey(ValueKey('category-manager-collapse-$parentId'));
    expect(childFolder, findsOneWidget);
    expect(childActivity, findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(childFolder, findsNothing, reason: '折叠父文件夹后子文件夹应隐藏');
    expect(childActivity, findsNothing, reason: '折叠后直属事项也应隐藏');

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(childFolder, findsOneWidget);
    expect(childActivity, findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    store.dispose();
  });

  testWidgets('计时页：宽屏左侧文件夹事项可拖动归类', (tester) async {
    final store = await _createStore();
    final sourceCategory = await store.category.createCategory(
      name: '来源',
      color: 0xff6366f1,
      parentId: null,
    );
    final targetCategory = await store.category.createCategory(
      name: '目标',
      color: 0xff22c55e,
      parentId: null,
    );
    final sourceId = sourceCategory.requireValue().id;
    final targetId = targetCategory.requireValue().id;
    final commute = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '通勤');
    await store.category.setActivityCategories(
      activityId: commute.id,
      primaryCategoryId: sourceId,
    );
    await _pumpApp(tester, store);
    await tester.tap(find.byTooltip('编辑分类'));
    await tester.pumpAndSettle();

    final source = find.byKey(
      ValueKey('category-manager-folder-drag-${commute.id}'),
    );
    final target = find.byKey(ValueKey('category-manager-category-$targetId'));
    expect(source, findsOneWidget);
    expect(target, findsOneWidget);
    await tester.drag(
      source,
      tester.getCenter(target) - tester.getCenter(source),
    );
    await tester.pumpAndSettle();

    final primary = store.category.links.where(
      (link) => link.activityId == commute.id && link.isPrimary,
    );
    expect(primary, hasLength(1));
    expect(primary.single.categoryId, targetId);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    store.dispose();
  });

  testWidgets('计时页：分类管理使用文件夹树与紧凑事项网格', (tester) async {
    final store = await _createStore();
    final parent = await store.category.createCategory(
      name: '项目',
      color: 0xff6366f1,
      parentId: null,
    );
    expect(parent.isSuccess, isTrue);
    final parentId = parent.requireValue().id;
    final child = await store.category.createCategory(
      name: '子项目',
      color: 0xff22c55e,
      parentId: parentId,
    );
    expect(child.isSuccess, isTrue);
    final childId = child.requireValue().id;
    final commute = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '通勤');
    await _pumpApp(tester, store);
    await tester.tap(find.byTooltip('编辑分类'));
    await tester.pumpAndSettle();

    final parentFinder = find.byKey(
      ValueKey('category-manager-category-$parentId'),
    );
    final childFinder = find.byKey(
      ValueKey('category-manager-category-$childId'),
    );
    expect(parentFinder, findsOneWidget);
    expect(childFinder, findsOneWidget);
    expect(
      tester.getTopLeft(childFinder).dx,
      greaterThan(tester.getTopLeft(parentFinder).dx),
      reason: '子分类应缩进到父文件夹下',
    );
    expect(find.byIcon(Icons.folder_rounded), findsWidgets);
    expect(find.byType(GridView), findsOneWidget, reason: '宽屏右侧显示全部事项');
    expect(find.byType(Wrap), findsNothing, reason: '宽屏左侧分类使用紧凑文件行');
    expect(
      find.byKey(ValueKey('category-manager-folder-activity-${commute.id}')),
      findsOneWidget,
      reason: '宽屏左侧文件夹下应显示直属事项文件行',
    );

    final card = find.byKey(
      ValueKey('category-manager-activity-${commute.id}'),
    );
    expect(card, findsOneWidget);
    final size = tester.getSize(card);
    expect(size.height, 64);
    expect(size.width, lessThan(250), reason: '事项应使用紧凑网格卡片');
    expect(
      tester.getTopLeft(card).dx,
      greaterThan(tester.getTopRight(parentFinder).dx),
      reason: '宽屏左侧是文件夹树，右侧展示全部事项',
    );

    // 拖动反馈卡必须与源卡同宽同高，不能拖起来突然变大。
    final gesture = await tester.startGesture(tester.getCenter(card));
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveBy(const Offset(30, -40));
    await tester.pump();
    final feedback = find.byKey(
      ValueKey('category-manager-activity-feedback-${commute.id}'),
    );
    expect(feedback, findsOneWidget);
    expect(tester.getSize(feedback), size);
    await gesture.up();
    await tester.pumpAndSettle();

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    store.dispose();
  });

  testWidgets('计时页：分类管理拖动事项完成归类', (tester) async {
    final store = await _createStore();
    final created = await store.category.createCategory(
      name: '代码开发',
      color: 0xff6366f1,
      parentId: null,
    );
    expect(created.isSuccess, isTrue);
    final categoryId = created.requireValue().id;
    final commute = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '通勤');
    await _pumpApp(tester, store);
    await tester.tap(find.byTooltip('编辑分类'));
    await tester.pumpAndSettle();

    final source = find.byKey(
      ValueKey('category-manager-activity-${commute.id}'),
    );
    final target = find.byKey(
      ValueKey('category-manager-category-$categoryId'),
    );
    expect(source, findsOneWidget);
    expect(target, findsOneWidget);
    await tester.drag(
      source,
      tester.getCenter(target) - tester.getCenter(source),
    );
    await tester.pumpAndSettle();

    final primary = store.category.links.where(
      (link) => link.activityId == commute.id && link.isPrimary,
    );
    expect(primary, hasLength(1));
    expect(primary.single.categoryId, categoryId);

    // 归类后文件行在左栏下方，先滚动到可见位置再断言移除键。
    await tester.scrollUntilVisible(
      find.byKey(ValueKey('category-manager-folder-activity-${commute.id}')),
      80,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('category-manager-folder-scroll')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();

    final remove = find.byKey(
      ValueKey('category-manager-remove-activity-${commute.id}'),
    );
    expect(remove, findsOneWidget, reason: '文件夹内的事项应有移除键');
    final removeIcon = tester.widget<Icon>(
      find.descendant(of: remove, matching: find.byType(Icon)),
    );
    expect(removeIcon.icon, Icons.close_rounded, reason: '移除键使用红色 X');
    expect(
      removeIcon.color,
      Theme.of(tester.element(remove)).colorScheme.error,
      reason: 'X 使用错误色（红色）',
    );
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(
      store.category.links.where((link) => link.activityId == commute.id),
      isEmpty,
      reason: '移除键只解除分类关联，不删除活动本身',
    );
    expect(
      (await store.activities.activities()).requireValue().any(
        (activity) => activity.id == commute.id,
      ),
      isTrue,
      reason: '活动本身仍应存在，删除的是文件夹里的归类',
    );

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    store.dispose();
  });

  testWidgets('计时页：紧凑档分类管理拖动事项归类', (tester) async {
    final store = await _createStore();
    final created = await store.category.createCategory(
      name: '代码开发',
      color: 0xff6366f1,
      parentId: null,
    );
    expect(created.isSuccess, isTrue);
    final categoryId = created.requireValue().id;
    final commute = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '通勤');
    await _pumpApp(tester, store, size: const Size(390, 844));
    await tester.tap(find.byTooltip('编辑分类'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(Wrap), findsWidgets, reason: '事项在文件夹下面用网格排列');
    expect(find.byType(GridView), findsNothing);
    expect(
      find.text('长按卡片拖动归类，上下滑动浏览'),
      findsOneWidget,
      reason: '窄屏长按整卡拖动，普通滑动用于滚动',
    );
    expect(
      find.byIcon(Icons.drag_indicator_rounded),
      findsNothing,
      reason: '不再显示拖动手柄六点',
    );
    expect(
      find.byKey(const ValueKey('category-manager-unassigned')),
      findsOneWidget,
    );

    final source = find.byKey(
      ValueKey('category-manager-activity-${commute.id}'),
    );
    final target = find.byKey(
      ValueKey('category-manager-category-$categoryId'),
    );
    expect(source, findsOneWidget);
    expect(target, findsOneWidget);
    final gesture = await tester.startGesture(tester.getCenter(source));
    await tester.pump(const Duration(milliseconds: 700));
    await gesture.moveTo(tester.getCenter(target));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    final primary = store.category.links.where(
      (link) => link.activityId == commute.id && link.isPrimary,
    );
    expect(primary, hasLength(1));
    expect(primary.single.categoryId, categoryId);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    store.dispose();
  });

  testWidgets('今日页：活动数指标 + 饼图 + 宽屏预览', (tester) async {
    final store = await _createStore();
    // 经指令通道补记：学习 09:00–10:00。
    await store.dispatcher.dispatch(
      CommandInvocation(
        name: 'add',
        args: const ['学习'],
        options: const {'start': '09:00', 'end': '10:00'},
      ),
    );
    await _pumpApp(tester, store);
    // 切到今日页。
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();
    // 指标区：活动数（1 个活动）+ 未分配一张已选卡（学习无分类）。
    expect(find.text('活动数'), findsOneWidget);
    expect(find.text('分类与事项'), findsOneWidget);
    expect(find.text('时间占比'), findsOneWidget);
    // 旧 4 指标已下线。
    expect(find.text('总时长'), findsNothing);
    expect(find.text('会话数'), findsNothing);
    expect(find.text('专注时长'), findsNothing);
    expect(find.text('休息时长'), findsNothing);
    // 饼图卡内到时间线预览的整页装配未报错。
    expect(tester.takeException(), isNull);
    // 宽屏时间线列表可见（完整列表，不再有跳转按钮）。
    expect(find.text('时间线预览'), findsOneWidget);
    expect(find.text('查看完整时间线'), findsNothing, reason: '右侧已是完整列表');
    store.dispose();
  });

  testWidgets('今日页：同一活动多条记录 → 活动数为 1', (tester) async {
    final store = await _createStore();
    for (final range in [
      ('08:00', '09:00'),
      ('10:00', '10:30'),
      ('11:00', '11:20'),
    ]) {
      await store.dispatcher.dispatch(
        CommandInvocation(
          name: 'add',
          args: const ['学习'],
          options: {'start': range.$1, 'end': range.$2},
        ),
      );
    }
    await _pumpApp(tester, store);
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();
    // 3 条记录、1 个活动：活动数是去重计数而非条目数。
    final countCard = tester.widget<TnumText>(
      find.descendant(
        of: find.byType(TodayPage),
        matching: find.byType(TnumText),
      ).first,
    );
    expect(countCard.text, '1', reason: '3 条记录同属"学习"，活动数应为 1');
    store.dispose();
  });

  testWidgets('今日页：日期步进 → 空日照常渲染布局；紧凑档隐藏预览', (tester) async {
    final store = await _createStore();
    await store.dispatcher.dispatch(
      CommandInvocation(
        name: 'add',
        args: const ['学习'],
        options: const {'start': '09:00', 'end': '10:00'},
      ),
    );
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TimeTrack2App(container: store.container, locale: const Locale('zh')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();
    // 紧凑档无预览卡。
    expect(find.text('时间线预览'), findsNothing);

    // 步进到明天：空日不换空态，指标/选择树/饼图卡照常（数值 0）。
    await tester.tap(find.byIcon(Icons.chevron_right_rounded));
    await tester.pumpAndSettle();
    expect(find.text('该日暂无记录'), findsNothing);
    expect(find.text('活动数'), findsOneWidget);
    expect(find.text('分类与事项'), findsOneWidget);
    expect(find.text('时间占比'), findsOneWidget);
    expect(find.text('回到今天'), findsOneWidget);
    store.dispose();
  });

  testWidgets('今日页：清空选择 → 饼图空态；勾选子活动 → 独立成片', (tester) async {
    final store = await _createStore();
    final cat = await store.category.createCategory(
      name: '工作',
      color: 0xff6366f1,
      parentId: null,
    );
    expect(cat.isSuccess, isTrue);
    final categoryId = cat.requireValue().id;
    final activities = (await store.activities.activities()).requireValue();
    final study = activities.firstWhere((a) => a.name == '学习');
    await store.category.setActivityCategories(
      activityId: study.id,
      primaryCategoryId: categoryId,
    );
    for (final range in [
      ('08:00', '09:00'),
      ('10:00', '11:00'),
    ]) {
      await store.dispatcher.dispatch(
        CommandInvocation(
          name: 'add',
          args: const ['学习'],
          options: {'start': range.$1, 'end': range.$2},
        ),
      );
    }
    await _pumpApp(tester, store);
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();

    // 清空：已选卡消失、饼图变空环（卡片骨架与文案不变，不再显示提示句）。
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.text('未选择任何分类或事项'), findsNothing);
    expect(find.text('时间占比'), findsOneWidget);

    // 先勾子活动、再勾掉根分类 → 该活动仍独立成片（不随父分类一起消失）。
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    // 只在今日页内找（壳层 IndexedStack 保活其余页面，别页也可能有复选框）。
    final treeRows = find.descendant(
      of: find.byType(TodayPage),
      matching: find.byType(AppCheckbox),
    );
    expect(treeRows, findsAtLeastNWidgets(2));
    // 行序：第一个 = 根分类「工作」，第二个 = 其下活动「学习」。
    await tester.tap(treeRows.at(1));
    await tester.pumpAndSettle();
    await tester.tap(treeRows.first);
    await tester.pumpAndSettle();
    // 根分类取消但活动仍选中：饼图非空、活动数仍是 1。
    expect(find.text('未选择任何分类或事项'), findsNothing);
    expect(find.text('学习'), findsWidgets);
    store.dispose();
  });

  testWidgets('今日页：树默认列全部分类与事项，「仅显示有记录的」可收敛', (tester) async {
    final store = await _createStore();
    // 建两个分类：一个有记录（工作），一个完全没有记录（空闲分类）。
    final work = (await store.category.createCategory(
      name: '工作',
      color: 0xff6366f1,
    )).requireValue();
    final empty = (await store.category.createCategory(
      name: '无记录分类',
      color: 0xff22c55e,
    )).requireValue();
    final activities = (await store.activities.activities()).requireValue();
    final study = activities.firstWhere((a) => a.name == '学习');
    await store.category.setActivityCategories(
      activityId: study.id,
      primaryCategoryId: work.id,
    );
    // 一个已挂分类但今天没用到的事项。
    final rest = activities.firstWhere((a) => a.name == '休息');
    await store.category.setActivityCategories(
      activityId: rest.id,
      primaryCategoryId: empty.id,
    );
    await store.dispatcher.dispatch(
      CommandInvocation(
        name: 'add',
        args: const ['学习'],
        options: const {'start': '09:00', 'end': '10:00'},
      ),
    );
    await _pumpApp(tester, store);
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();

    Finder inTree(String text) => find.descendant(
      of: find.byType(SelectionTree),
      matching: find.text(text),
    );

    // 默认列全部：今天没用到的分类与事项也出现。
    expect(inTree('工作'), findsOneWidget);
    expect(inTree('无记录分类'), findsOneWidget);
    expect(inTree('休息'), findsOneWidget);
    // 「无事项」节点也在（今天 00:00–09:00 等空档）。
    expect(inTree('无事项'), findsOneWidget);

    // 打开「仅显示有记录的」→ 无记录的分类/事项消失，有记录的仍在。
    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    expect(inTree('工作'), findsOneWidget);
    expect(inTree('无记录分类'), findsNothing);
    expect(inTree('休息'), findsNothing);

    // 关掉开关 → 又回到全部。
    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    expect(inTree('无记录分类'), findsOneWidget);
    store.dispose();
  });

  testWidgets('今日页：饼图「隐藏无事项」只影响图，不改树与指标', (tester) async {
    final store = await _createStore();
    await store.dispatcher.dispatch(
      CommandInvocation(
        name: 'add',
        args: const ['学习'],
        options: const {'start': '09:00', 'end': '10:00'},
      ),
    );
    await _pumpApp(tester, store);
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();

    final pie = find.byType(SharePieChart);
    expect(pie, findsWidgets);
    // 默认含「无事项」片（套件时钟 00:30，今天 00:00–00:30 是空的）。
    expect(
      tester.widget<SharePieChart>(pie.first).slices.any((s) => s.$1 == '无事项'),
      isTrue,
      reason: '饼图默认含无事项片',
    );

    // 打开「图表隐藏无事项」→ 该片从图里消失。
    final toggle = find.descendant(
      of: find.byType(TodayPage),
      matching: find.text('图表隐藏无事项'),
    );
    expect(toggle, findsWidgets);
    await tester.tap(find.byType(Switch).last);
    await tester.pumpAndSettle();
    expect(
      tester.widget<SharePieChart>(pie.first).slices.any((s) => s.$1 == '无事项'),
      isFalse,
      reason: '隐藏后饼图不含无事项片',
    );

    // 树上的「无事项」节点仍在（开关只管图表）。
    expect(
      find.descendant(
        of: find.byType(SelectionTree),
        matching: find.text('无事项'),
      ),
      findsOneWidget,
      reason: '隐藏开关不影响树',
    );
    store.dispose();
  });

  testWidgets('今日页：常驻指标不随分类筛选变化', (tester) async {
    final store = await _createStore();
    final cat = await store.category.createCategory(
      name: '工作',
      color: 0xff6366f1,
      parentId: null,
    );
    final categoryId = cat.requireValue().id;
    final activities = (await store.activities.activities()).requireValue();
    final study = activities.firstWhere((a) => a.name == '学习');
    await store.category.setActivityCategories(
      activityId: study.id,
      primaryCategoryId: categoryId,
    );
    await store.dispatcher.dispatch(
      CommandInvocation(
        name: 'add',
        args: const ['学习'],
        options: const {'start': '09:00', 'end': '10:00'},
      ),
    );
    // 配置两项常驻指标：总时长 + 该分类时长。
    final settings = store.settings.current!;
    await store.settings.save(
      settings.copyWith(
        pinnedMetrics: [
          const PinnedMetric(MetricKind.totalDuration),
          PinnedMetric(MetricKind.categoryDuration, targetId: categoryId),
        ],
      ),
    );
    await _pumpApp(tester, store);
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();

    expect(find.text('总时长'), findsOneWidget);
    expect(find.text('工作'), findsWidgets);
    expect(find.text('01:00:00'), findsWidgets, reason: '总时长 1 小时');

    // 清空左侧分类选择：饼图变空环（卡片仍在），常驻指标数值不变。
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.text('未选择任何分类或事项'), findsNothing);
    expect(find.text('时间占比'), findsOneWidget, reason: '饼图卡不因清空消失');
    expect(find.text('总时长'), findsOneWidget, reason: '常驻指标不随筛选消失');
    expect(find.text('01:00:00'), findsWidgets, reason: '常驻指标数值不随筛选变化');
    store.dispose();
  });

  testWidgets('今日页：添加指标 → 写库并出现新卡', (tester) async {
    final store = await _createStore();
    await store.dispatcher.dispatch(
      CommandInvocation(
        name: 'add',
        args: const ['学习'],
        options: const {'start': '09:00', 'end': '10:00'},
      ),
    );
    await _pumpApp(tester, store);
    await tester.tap(find.byIcon(Icons.calendar_today_outlined));
    await tester.pumpAndSettle();

    // 点「＋ 添加指标」→ 弹层 → 选「总时长」。
    await tester.tap(find.text('添加指标'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('总时长'));
    await tester.pumpAndSettle();

    // 写库后新卡常驻。
    final saved = store.settings.current!.pinnedMetrics;
    expect(
      saved.any((m) => m.kind == MetricKind.totalDuration),
      isTrue,
      reason: '添加的指标应写入设置',
    );
    store.dispose();
  });
}
