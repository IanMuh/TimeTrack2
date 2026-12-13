import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:timetrack2/api/supabase/sync_backend.dart';
import 'package:timetrack2/app.dart';
import 'package:timetrack2/pages/settings_page.dart';
import 'package:timetrack2/pages/settings_section_general.dart';
import 'package:timetrack2/pages/settings_section_sync.dart';
import 'package:timetrack2/pages/settings_section_update.dart';

import '../support/provider_harness.dart';
import 'package:timetrack2/utils/result.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';
import 'dart:async';

import 'package:timetrack2/viewmodels/profile_settings.dart';

/// 设置页集成测试：路由化主从（UI 重建 PR-D）——十分区导航 / 偏好持久化
/// 即时生效 / 危险区清除流 / 规则表单经指令通道。
class _FakeBackend implements SyncBackend {
  final _authController = StreamController<String?>.broadcast();

  @override
  bool get isConfigured => true;

  @override
  Stream<String?> get authStateStream => _authController.stream;

  @override
  String? get currentUserId => null;

  @override
  Future<AppResult<void>> sendMagicLink(String email) async =>
      const AppSuccess(null);

  @override
  Future<AppResult<String>> verifyEmailOtp(String email, String token) async {
    // 真实后端语义：验证成功即会话建立，auth 流推新 user id。
    _authController.add('user-1');
    return AppSuccess('user-1');
  }

  @override
  Future<AppResult<SyncReport>> syncNow() async => const AppSuccess(SyncReport(
        target: SyncTarget.supabase,
        wasFullSync: false,
        pulledRows: 0,
        pushedRows: 0,
      ));

  @override
  Future<AppResult<void>> signOut() async => const AppSuccess(null);
}

Future<TestStore> _createStore() => pumpAppStore(createTestContainer(
    backend: _FakeBackend(),
    now: () => DateTime(2026, 8, 14, 8),
  ));

Future<void> _openSettings(WidgetTester tester, TestStore store,
    {Size size = const Size(1280, 900)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    TimeTrack2App(container: store.container, locale: const Locale('zh')),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byIcon(Icons.settings_outlined));
  await tester.pumpAndSettle();
}

/// 宽屏：点左侧分区导航切换到目标分区（默认着陆 general 主从）。
Future<void> _goSection(WidgetTester tester, String title) async {
  await tester.tap(find.text(title).first);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('十分区渲染：分区标题齐全（宽屏左导航 + 分区卡）', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store);
    // 宽屏左导航出现全部十分区标题。
    for (final title in [
      '通用',
      '备份与导出',
      '提醒',
      '时间线',
      '云同步',
      'AI 配置',
      '后台记录',
      '设备互通',
      '版本更新',
      '关于',
    ]) {
      expect(find.text(title), findsWidgets, reason: '分区 "$title" 应渲染');
    }
    store.dispose();
  });

  testWidgets('外观切换：主题落库即时生效（浅 → 深）', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store);
    // 初始浅色。
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.light,
    );
    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();
    // MaterialApp themeMode 即时切换（持久化驱动）。
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.dark,
      reason: '主题切换经 SettingsStore.save → app.dart 重建即时生效',
    );
    expect(
      store.settings.current?.themeMode,
      ThemeModeSetting.dark,
      reason: '偏好已落库',
    );
    store.dispose();
  });

  testWidgets('时制切换：12 小时制落库', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store);
    await tester.tap(find.text('12 小时'));
    await tester.pumpAndSettle();
    expect(store.settings.current?.use24HourFormat, isFalse);
    store.dispose();
  });

  testWidgets('清除全部数据：危险区 → 三键对话框 → 清除后活动回 seed',
      (tester) async {
    final store = await _createStore();
    // 造数据（活动 + 条目 + 自定义分类）。
    await store.dispatcher.dispatch(CommandInvocation(
      name: 'add',
      args: const ['学习'],
      options: const {'start': '09:00', 'end': '10:00'},
    ));
    await _openSettings(tester, store);
    await _goSection(tester, '备份与导出');

    // 打开清除对话框（危险区按钮唯一；设置页长，先滚动可见）。
    await tester.ensureVisible(find.text('清除全部数据').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除全部数据').last);
    await tester.pumpAndSettle();
    expect(
        find.textContaining('此操作将永久删除本设备上的全部时间条目'),
        findsOneWidget);

    // "先导出备份" 路径：不立即清除。
    await tester.tap(find.byKey(const ValueKey('wipe-export-first')));
    await tester.pumpAndSettle();
    // 取消文件保存对话框（file_selector 不可用环境返回失败路径——SnackBar 提示）。
    await tester.pump(const Duration(milliseconds: 300));

    // 再次进入并确认清除。
    await tester.ensureVisible(find.text('清除全部数据').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除全部数据').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('wipe-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('已清除全部数据'), findsOneWidget);

    // 不只是锁住 SnackBar 文案：核对真实数据。
    // 条目为 0（原 09:00-10:00 条目已物理删除）。
    final today = await store.database.select(store.database.timeEntries).get();
    expect(today, isEmpty, reason: '时间条目已物理清除');

    // 活动回到 seed 状态：seed 四默认活动重建（wipe 清空 → 空表触发重建）。
    final allActivities =
        await store.activities.activities(includeDeleted: true);
    final names = allActivities.requireValue().map((a) => a.name).toList();
    expect(
      names,
      containsAll(<String>['工作', '学习', '通勤', '休息']),
      reason: 'wipe 后 seed 默认活动已重建',
    );

    // 撤销栈已清空（历史指向已物理删除的数据）。
    expect(store.undo.canUndo, isFalse, reason: '清除后撤销历史作废');
    store.dispose();
  });

  testWidgets('后台记录：新建规则表单 → 指令通道 → 列表出现', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store);
    await _goSection(tester, '后台记录');
    await tester.ensureVisible(find.text('新建规则'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建规则'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('rule-pattern')), 'code.exe');
    // 选择目标活动（seed 活动之一）。
    await tester.tap(find.byKey(const ValueKey('rule-activity')));
    await tester.pumpAndSettle();
    // 选择器：点第一个活动（合并选择器活动卡）。
    await tester.tap(find.text('工作').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rule-save')));
    await tester.pumpAndSettle();
    // 规则行出现（pattern 徽标）。
    expect(find.text('code.exe'), findsOneWidget);
    // 指令通道落库（经 dispatcher tracking_rule_create）。
    expect(store.tracking.ruleList, hasLength(1));
    expect(store.tracking.ruleList.first.pattern, 'code.exe');
    expect(store.tracking.ruleList.first.enabled, isTrue,
        reason: '新建规则默认启用');
    store.dispose();
  });

  testWidgets('LAN 主机：启动 → 端口与配对码展示 → 停止清状态', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store);
    await _goSection(tester, '设备互通');
    // HttpServer.bind 是真实 IO——fake async zone 不会推进其完成事件，
    // 用 runAsync 直调 store（按钮 onPressed 即 lan.startHost 一行绑定）。
    await tester.runAsync(store.lan.startHost);
    await tester.pumpAndSettle();
    expect(find.text('运行中'), findsOneWidget);
    expect(store.lan.hostRunning, isTrue);
    expect(store.lan.pairingCode, isNotNull);
    expect(store.lan.pairingCode, matches(RegExp(r'^\d{6}$')));
    await tester.runAsync(store.lan.stopHost);
    await tester.pumpAndSettle();
    expect(find.text('已停止'), findsOneWidget);
    expect(store.lan.pairingCode, isNull);
    store.dispose();
  });

  testWidgets('云同步：未登录态显示登录入口，登录对话框两段流（发码→验证）',
      (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store);
    await _goSection(tester, '云同步');
    // FakeBackend isConfigured=true 且未登录 → 登录按钮。
    await tester.ensureVisible(find.text('登录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('login-email')), 'user@example.com');
    await tester.tap(find.text('发送验证码'));
    await tester.pumpAndSettle();
    // 验证码段。
    expect(find.byKey(const ValueKey('login-code')), findsOneWidget);
    await tester.enterText(
        find.byKey(const ValueKey('login-code')), '123456');
    await tester.tap(find.text('验证并登录'));
    await tester.pumpAndSettle();
    // FakeBackend verifyEmailOtp 成功 → 对话框关闭 + userId 就位。
    expect(find.byKey(const ValueKey('login-email')), findsNothing);
    expect(store.sync.userId, 'user-1');
    store.dispose();
  });

  testWidgets('更新卡：idle 态渲染（检查按钮 + 安装差异说明）', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store);
    await _goSection(tester, '版本更新');
    expect(find.byKey(const ValueKey('update-check')), findsOneWidget);
    expect(find.textContaining('安装差异'), findsOneWidget);
    expect(find.text('v${store.currentVersion}'), findsWidgets);
    store.dispose();
  });

  testWidgets('紧凑档（390）：分区列表页 → 点入分区 → 返回回列表', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store, size: const Size(390, 844));
    // 无 RenderFlex overflow（列表行/分区卡/SettingsRow 在紧凑档的回归锁）。
    expect(tester.takeException(), isNull);
    // 列表页：十分区行可达（契约 §4.5"任何功能三档均须可达"）。
    for (final title in ['通用', '提醒', '后台记录', '关于']) {
      expect(find.text(title), findsWidgets, reason: '分区 "$title" 应渲染');
    }
    // 点入分区（push）→ 只渲染该分区 + 返回头；返回键回列表页。
    await tester.tap(find.text('通用').first);
    await tester.pumpAndSettle();
    expect(find.byType(GeneralSection), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsIndexPage), findsOneWidget);
    expect(find.byType(GeneralSection), findsNothing);
    store.dispose();
  });

  testWidgets('路由化：宽屏 redirect 直达 general 主从；左导航切换分区', (tester) async {
    final store = await _createStore();
    await _openSettings(tester, store); // 1280 宽：/settings → /settings/general
    expect(find.byType(SettingsSectionPage), findsOneWidget);
    expect(find.byType(GeneralSection), findsOneWidget);
    // 只构建当前分区（docs/UI重建方案.md §6）：切走后通用分区卸载。
    await _goSection(tester, '云同步');
    expect(find.byType(SyncSection), findsOneWidget);
    expect(
      find.byType(GeneralSection),
      findsNothing,
      reason: '主从形态只渲染选中分区，未提交输入不跨分区保留',
    );
    store.dispose();
  });

  testWidgets('深链：go("/settings/update") 直达更新分区（更新 Snackbar 入口）',
      (tester) async {
    final store = await _createStore();
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TimeTrack2App(container: store.container, locale: const Locale('zh')),
    );
    await tester.pumpAndSettle();
    // 从任意壳层上下文跨分支深链（app_shell 更新提示按钮的入口行为）。
    final ctx = tester.element(find.text('TimeTrack').first);
    GoRouter.of(ctx).go('/settings/update');
    await tester.pumpAndSettle();
    expect(find.byType(UpdateSection), findsOneWidget);
    store.dispose();
  });

  testWidgets('深链未知分区：回退 general（不落到 go_router 英文错误页）',
      (tester) async {
    final store = await _createStore();
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TimeTrack2App(container: store.container, locale: const Locale('zh')),
    );
    await tester.pumpAndSettle();
    final ctx = tester.element(find.text('TimeTrack').first);
    // 未知分区段：原实现无兜底路由 → go_router 内置错误页（硬编码英文，
    // 违反"用户可见文字走 ARB"）。现由 settingsSectionById 归一到 general。
    GoRouter.of(ctx).go('/settings/not-a-section');
    await tester.pumpAndSettle();
    expect(find.byType(GeneralSection), findsOneWidget,
        reason: '未知分区应回退 general');
    // go_router 内置错误页的特征文案不应出现。
    // 大小写不敏感正则：go_router 内置文案是 "No routes for location"（首字母
    // 大写），小写字面量精确匹配永远不命中 → 该断言会恒真（vacuous）。
    expect(
      find.textContaining(RegExp('no routes for location', caseSensitive: false)),
      findsNothing,
      reason: '不得落到 go_router 英文错误页',
    );
    store.dispose();
  });

  testWidgets('窄屏深链无栈直达分区：返回键兜底回列表页（canPop=false 路径）',
      (tester) async {
    final store = await _createStore();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TimeTrack2App(container: store.container, locale: const Locale('zh')),
    );
    await tester.pumpAndSettle();
    // 窄屏无品牌侧栏（底部导航形态），从底部导航取壳层上下文。
    final ctx = tester.element(find.byType(NavigationBar));
    GoRouter.of(ctx).go('/settings/update');
    await tester.pumpAndSettle();
    expect(find.byType(UpdateSection), findsOneWidget);
    // go 直达（非 push）无返回栈：返回键走 go('/settings') 兜底 → 列表页。
    await tester.tap(find.byIcon(Icons.arrow_back_rounded));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsIndexPage), findsOneWidget);
    expect(find.byType(UpdateSection), findsNothing);
    store.dispose();
  });
}




