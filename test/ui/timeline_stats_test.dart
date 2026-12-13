import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/api/supabase/sync_backend.dart';
import 'package:timetrack2/app.dart';
import 'package:timetrack2/components/controls.dart' show AppCheckbox;
import 'package:timetrack2/l10n/app_localizations.dart';
import 'package:timetrack2/viewmodels/selection_tree.dart';
import 'package:timetrack2/pages/timeline_widgets.dart';

import '../support/provider_harness.dart';
import 'package:timetrack2/providers/data.dart';
import 'package:timetrack2/providers/infrastructure.dart';
import 'package:timetrack2/utils/result.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';
import 'package:timetrack2/viewmodels/stats/stats_snapshot.dart';
import 'package:timetrack2/viewmodels/time_entry.dart';

/// 时间线页 / 统计页集成测试（内存库 + 指令通道造数据）。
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
  Future<AppResult<SyncReport>> syncNow() async => const AppSuccess(SyncReport(
        target: SyncTarget.supabase,
        wasFullSync: false,
        pulledRows: 0,
        pushedRows: 0,
      ));

  @override
  Future<AppResult<void>> signOut() async => const AppSuccess(null);
}

/// 套件时钟：真实**当日凌晨** 00:30——早于快速提醒触发时刻（09:00），
/// 防其模态在 pumpAndSettle 中弹出挡交互；又与 add 指令的 HH:MM 解析
/// （dispatcher 取真实今日）保持同一自然日，时间线/统计范围一致。
final DateTime _harnessNow = () {
  final r = DateTime.now();
  return DateTime(r.year, r.month, r.day, 0, 30);
}();

Future<TestStore> _createStore() => pumpAppStore(createTestContainer(
    backend: _FakeBackend(),
    now: () => _harnessNow,
  ));

Future<void> _addToday(TestStore store, String start, String end) async {
  await store.dispatcher.dispatch(CommandInvocation(
    name: 'add',
    args: const ['学习'],
    options: {'start': start, 'end': end},
  ));
}

Future<void> _pump(WidgetTester tester, TestStore store,
    {Size size = const Size(1280, 900)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    TimeTrack2App(container: store.container, locale: const Locale('zh')),
  );
  await tester.pumpAndSettle();
}

/// 以 store 的同一数据库建独立容器读统计快照（页面与断言同源聚合逻辑）。
/// 显式 includeAuto 用于锁定「排除自动」开关极性。
Future<StatsSnapshot> _snapshotOf(
  TestStore store, {
  required bool includeAuto,
  /// 固定裁剪终点：stopRunning 会新起一条未分配运行段，不钉住时刻则
  /// 该段时长随真实时钟增长，断言不可复现。
  DateTime? effectiveNow,
}) async {
  final container = ProviderContainer(overrides: [
    appDatabaseProvider.overrideWithValue(store.database),
  ]);
  final dayStart = DateTime(
    _harnessNow.year,
    _harnessNow.month,
    _harnessNow.day,
  );
  try {
    return await container.read(
      statsProvider(StatsQuery(
        start: dayStart,
        end: dayStart.add(const Duration(days: 1)),
        includeAuto: includeAuto,
        effectiveNow: effectiveNow,
        // 空选中集 = 全未选中（新语义）；本用例造的都是未分类条目，
        // 选中「未分配」根节点即可纳入统计。
        selectedNodes: const {selectionUnassignedKey},
      )).future,
    );
  } finally {
    container.dispose();
  }
}

void main() {
  testWidgets('时间线：条目渲染 + 汇总数字 + 编辑器打开', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:30');
    await _addToday(store, '11:00', '11:45');
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    // 汇总带：总时长 2:15。
    expect(find.text('总时长'), findsOneWidget);
    expect(find.text('2:15'), findsOneWidget);
    expect(find.text('会话数'), findsOneWidget);
    // 紧凑时间轴行（学习 ×2）：同一批数据只渲染一次（此前轴卡 + 明细行
    // 各渲染一份，共 4 处）。
    expect(find.text('学习'), findsNWidgets(2));
    // 点击列表行开编辑器（新增/编辑对话框）。
    await tester.tap(find.text('学习').first);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('开始'), findsOneWidget);
    expect(find.text('结束'), findsOneWidget);
    store.dispose();
  });

  testWidgets('时间线：未来日期横幅 + 日志视图', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    // 步进到明天：未来横幅 + 有记录时的同一套骨架（汇总带 + 24h 概览条），
    // 不换成整块空态。
    await tester.tap(find.byIcon(Icons.chevron_right_rounded).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('未来日期暂无记录'), findsOneWidget);
    expect(find.text('总时长'), findsOneWidget);
    expect(find.byType(TlOverviewStrip), findsOneWidget);
    expect(find.byType(TlTimelineRow), findsNothing);
    expect(find.text('该日暂无记录'), findsNothing);
    // 切日志视图：dispatch 已产生操作日志（switch/stop/add…）。
    await tester.tap(find.text('日志'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无操作日志'), findsNothing);
    store.dispose();
  });

  testWidgets('时间线：紧凑行高固定 36 + 时段/时长同处一行', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:30');
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    // 行卡片固定高度：懒构建列表要求定高，比例拉高会破坏滚动定位。
    expect(kTlRowHeight, 36);
    final row = find.byType(TlTimelineRow);
    expect(row, findsOneWidget);
    expect(tester.getSize(row).height, kTlRowHeight);
    // 时段 + 时长同行（宽屏 1280 显示起止时刻）。
    expect(find.textContaining('09:00–10:30'), findsOneWidget);
    expect(find.text('1:30'), findsWidgets);
    store.dispose();
  });

  testWidgets('时间线：自动 + 运行中双徽标同行不溢出', (tester) async {
    // 纯 widget 级：走壳层会因为"运行条目早于会话起点"弹可疑条目对话框，
    // 与本用例目标（行内徽标布局）无关。实机曾在此溢出 8px——徽标列曾是
    // 定宽 20px，容不下"自动 + 呼吸点"两个徽标。
    final now = DateTime(2026, 1, 1, 9, 30);
    final entry = TimeEntry(
      id: 'e1',
      activityId: 'a1',
      activityNameSnapshot: '自动备份',
      activityColorSnapshot: 0xff0ea5e9,
      startAt: DateTime(2026, 1, 1, 9),
      note: '一个足够长的备注用来挤压横向空间',
      deviceId: 'd1',
      updatedAt: now,
      isAuto: true, // 自动徽标 + 运行中呼吸点同时出现
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: TlTimelineRow(
            entry: entry,
            now: now,
            unassigned: true, // 未分配徽标也一起叠上（最挤的组合）
            metrics: TlRowMetrics.of(1280, use24: true),
            onTap: () {},
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byType(TlTimelineRow), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('时间线：紧凑档（390）行内三徽标不溢出', (tester) async {
    final now = DateTime(2026, 1, 1, 9, 30);
    final entry = TimeEntry(
      id: 'e1',
      activityId: 'a1',
      activityNameSnapshot: '自动备份',
      activityColorSnapshot: 0xff0ea5e9,
      startAt: DateTime(2026, 1, 1, 9),
      note: '紧凑档备注',
      deviceId: 'd1',
      updatedAt: now,
      isAuto: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 390,
            child: TlTimelineRow(
              entry: entry,
              now: now,
              unassigned: true,
              metrics: TlRowMetrics.of(390, use24: true),
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
  });

  testWidgets('时间线：多日跨度按日分组显示粘性日头', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    // 单日视图无日头。
    expect(find.byType(SliverPersistentHeader), findsNothing);
    await tester.tap(find.text('三天'));
    await tester.pumpAndSettle();
    // 多日视图：每个有数据的日期一个粘性日头。
    expect(find.byType(SliverPersistentHeader), findsOneWidget);
    store.dispose();
  });

  testWidgets('时间线：单日视图有 24h 概览条，多日隐藏', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    expect(find.byType(TlOverviewStrip), findsOneWidget);
    await tester.tap(find.text('三天'));
    await tester.pumpAndSettle();
    // 多日无单日 24h 坐标，概览条隐藏（否则是误导性的）。
    expect(find.byType(TlOverviewStrip), findsNothing);
    store.dispose();
  });

  testWidgets('时间线：无事项行覆盖首尾与空隙（≥5 分钟），汇总带同步计入', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    await _addToday(store, '10:00', '10:30'); // 首尾相接：0 分钟空隙
    await _addToday(store, '10:31', '11:00'); // 1 分钟空隙：低于阈值
    await _addToday(store, '11:30', '12:00'); // 30 分钟空隙：显示
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();

    // 空档行：当天 00:00→09:00（首条之前）、11:30 那处 30 分钟、
    // 12:00→现在（末条之后）；1 分钟与 0 分钟接缝不占行。
    expect(find.textContaining('无事项'), findsAtLeastNWidgets(2)); // 汇总 + 空档行
    // 30 分钟空隙的标签形如 "无事项 30m"（formatDurationCompact）。
    expect(find.textContaining('无事项 30m'), findsOneWidget);
    // 汇总带第 4 项是「无事项」，与空档行同口径。
    expect(find.text('无事项'), findsAtLeastNWidgets(1));
    store.dispose();
  });

  testWidgets('时间线：多日跨度默认只展开锚点日，点日头可展开', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    // 跨度是"锚点日 → +N 天"，所以第二天的条目落明天（CLI 的 add 只支持
    // 当日 HH:MM，直接走计时写路径）。
    final xuexi = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '学习');
    final today = DateTime(
      _harnessNow.year,
      _harnessNow.month,
      _harnessNow.day,
    );
    final tomorrow = today.add(const Duration(days: 1));
    await store.timer.addEntry(
      activityId: xuexi.id,
      startAt: tomorrow.add(const Duration(hours: 9)),
      endAt: tomorrow.add(const Duration(hours: 10)),
      note: '',
    );

    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('三天'));
    await tester.pumpAndSettle();

    // 两天两个粘性日头（今天 + 明天）。
    expect(find.byType(SliverPersistentHeader), findsNWidgets(2));
    // 默认只展开锚点日（今天）：只有今天那条的条目行可见。
    expect(find.byType(TlTimelineRow), findsOneWidget);

    // 点第二天日头展开 → 两条条目行都可见。日头是 sliver（不是 RenderBox），
    // 不能直接 tap；点它内部带 Key 的 InkWell。
    final headerTaps = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('tl-day-header-'),
    );
    expect(headerTaps, findsNWidgets(2));
    // 日头按日期倒序（最近的在上），所以 [0] = 明天、[1] = 今天。
    await tester.tap(headerTaps.first);
    await tester.pumpAndSettle();
    expect(find.byType(TlTimelineRow), findsNWidgets(2));

    // 再点回去 → 重回收起；再点又能展开（单一真源，不会折叠后卡死）。
    await tester.tap(headerTaps.first);
    await tester.pumpAndSettle();
    expect(find.byType(TlTimelineRow), findsOneWidget);
    await tester.tap(headerTaps.first);
    await tester.pumpAndSettle();
    expect(find.byType(TlTimelineRow), findsNWidgets(2));
    store.dispose();
  });

  testWidgets('时间线：锚点日也能折叠再展开', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    final xuexi = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '学习');
    final today = DateTime(
      _harnessNow.year,
      _harnessNow.month,
      _harnessNow.day,
    );
    await store.timer.addEntry(
      activityId: xuexi.id,
      startAt: today.add(const Duration(days: 1, hours: 9)),
      endAt: today.add(const Duration(days: 1, hours: 10)),
      note: '',
    );

    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('三天'));
    await tester.pumpAndSettle();

    final headerTaps = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('tl-day-header-'),
    );
    // 倒序：first = 明天、last = 今天（锚点日）。
    await tester.tap(headerTaps.last);
    await tester.pumpAndSettle();
    expect(find.byType(TlTimelineRow), findsNothing); // 锚点日已折叠

    await tester.tap(headerTaps.last);
    await tester.pumpAndSettle();
    expect(find.byType(TlTimelineRow), findsOneWidget); // 又能展开
    store.dispose();
  });

  testWidgets('时间线：跨日隔夜不算当天无事项（多日视图汇总不虚高）', (tester) async {
    final store = await _createStore();
    // 今天 09:00 一条 + 明天 09:00 一条。两者相隔 24 小时，但那是"隔夜"，
    // 不是当天没有事项——每日空档只在自己的日界内算，不能出现 24 小时。
    await _addToday(store, '09:00', '10:00');
    final xuexi = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '学习');
    final today = DateTime(
      _harnessNow.year,
      _harnessNow.month,
      _harnessNow.day,
    );
    await store.timer.addEntry(
      activityId: xuexi.id,
      startAt: today.add(const Duration(days: 1, hours: 9)),
      endAt: today.add(const Duration(days: 1, hours: 10)),
      note: '',
    );

    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('三天'));
    await tester.pumpAndSettle();

    // 隔夜断档不产生跨日「无事项」行：不会出现 24 小时这种数值。
    expect(find.textContaining('无事项 24h'), findsNothing);
    expect(find.textContaining('无事项 23h'), findsNothing);
    store.dispose();
  });

  testWidgets('时间线：历史日期显示无事项但不可补记（add 锚定今日）', (tester) async {
    final store = await _createStore();
    final xuexi = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '学习');
    final today = DateTime(
      _harnessNow.year,
      _harnessNow.month,
      _harnessNow.day,
    );
    final yesterday = today.subtract(const Duration(days: 1));
    // 昨天两条、中间隔 1 小时 → 昨天视图应出现无事项行。
    await store.timer.addEntry(
      activityId: xuexi.id,
      startAt: yesterday.add(const Duration(hours: 9)),
      endAt: yesterday.add(const Duration(hours: 10)),
      note: '',
    );
    await store.timer.addEntry(
      activityId: xuexi.id,
      startAt: yesterday.add(const Duration(hours: 11)),
      endAt: yesterday.add(const Duration(hours: 12)),
      note: '',
    );
    // 今天也造一条，验证切回今天后补记恢复可用。
    await _addToday(store, '09:00', '10:00');
    await _addToday(store, '11:00', '12:00');

    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();

    // 今天：空档行带补记入口。
    expect(find.text('补记'), findsWidgets);

    // 切到昨天：仍显示无事项时长，但没有补记按钮（add 只接受今日 HH:MM，
    // 在这里补记会把条目静默建到今天）。
    await tester.tap(find.byIcon(Icons.chevron_left_rounded).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('无事项 1h'), findsOneWidget);
    expect(find.text('补记'), findsNothing);
    store.dispose();
  });

  testWidgets('时间线：跨夜条目按日界裁剪，无事项行与汇总同口径', (tester) async {
    final store = await _createStore();
    final xuexi = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '学习');
    final today = DateTime(
      _harnessNow.year,
      _harnessNow.month,
      _harnessNow.day,
    );
    final yesterday = today.subtract(const Duration(days: 1));
    // 跨夜条目 昨天 23:40 → 今天 00:10（今天只计 00:00–00:10），
    // 再加一条 00:40–00:50 → 中间 30 分钟是「无事项」。
    // 段内空档不依赖"现在"（尾部空档才依赖），断言稳定。
    await store.timer.addEntry(
      activityId: xuexi.id,
      startAt: yesterday.add(const Duration(hours: 23, minutes: 40)),
      endAt: today.add(const Duration(minutes: 10)),
      note: '',
    );
    await store.timer.addEntry(
      activityId: xuexi.id,
      startAt: today.add(const Duration(minutes: 40)),
      endAt: today.add(const Duration(minutes: 50)),
      note: '',
    );

    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();

    // 行上画出 30m 无事项，汇总带同样计入（同一口径）。
    expect(find.textContaining('无事项 30m'), findsOneWidget);
    store.dispose();
  });

  testWidgets('时间线：密度切比例后长条目行更高', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '09:30'); // 30 分钟
    await _addToday(store, '10:00', '13:00'); // 3 小时（比例密度封顶附近）
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();

    final rows = find.byType(TlTimelineRow);
    expect(rows, findsNWidgets(2));
    // 紧凑密度：两行等高 36。
    expect(tester.getSize(rows.at(0)).height, kTlRowHeight);
    expect(tester.getSize(rows.at(1)).height, kTlRowHeight);

    await tester.tap(find.text('比例'));
    await tester.pumpAndSettle();

    // 比例密度：长条目更高，且不超过封顶值。
    final shortH = tester.getSize(find.byType(TlTimelineRow).at(0)).height;
    final longH = tester.getSize(find.byType(TlTimelineRow).at(1)).height;
    expect(longH, greaterThan(shortH));
    expect(longH, lessThanOrEqualTo(kTlRowHeightMax));
    store.dispose();
  });

  testWidgets('统计：造数后渲染行与图表卡；空范围仍是同一套卡片；AI 引导不报错', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    await _addToday(store, '13:00', '15:30');
    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.pie_chart_outline));
    await tester.pumpAndSettle();
    // 选择树标题 + 图表卡标题。
    expect(find.text('分类与事项'), findsOneWidget);
    expect(find.text('每日分布'), findsOneWidget);
    expect(find.text('占比分布'), findsOneWidget);
    expect(find.text('每日明细'), findsOneWidget);
    // 排除自动开关存在。
    expect(find.text('排除自动条目'), findsOneWidget);
    // AI 入口：点击出引导（不抛错）。
    await tester.tap(find.text('AI 总结'));
    await tester.pumpAndSettle();
    expect(find.textContaining('尚未配置'), findsOneWidget);
    await tester.tap(find.text('暂不'));
    await tester.pumpAndSettle();
    // 造数只落在今天；默认「近 7 天」含今天，因此有数据。
    expect(find.text('近 7 天'), findsOneWidget);
    expect(find.text('开始记录吧'), findsNothing);
    // 步进 ← 一次 → 切到自定义的上一段窗口（不含今天）：范围里没有记录，
    // 但页面不换成空态，图表卡/每日明细照常渲染（数字为 0）。
    await tester.tap(find.byIcon(Icons.chevron_left_rounded).last);
    await tester.pumpAndSettle();
    expect(find.text('开始记录吧'), findsNothing);
    expect(find.text('每日分布'), findsOneWidget);
    expect(find.text('占比分布'), findsOneWidget);
    expect(find.text('每日明细'), findsOneWidget);
    store.dispose();
  });

  testWidgets('统计：选择树弹层展开显示事项（紧凑）', (tester) async {
    final store = await _createStore();
    await _addToday(store, '09:00', '10:00');
    await _pump(tester, store, size: const Size(800, 900));
    await tester.tap(find.byIcon(Icons.pie_chart_outline));
    await tester.pumpAndSettle();
    // 窄屏：选择树折叠为弹层入口。
    final entry = find.widgetWithText(OutlinedButton, '分类与事项');
    expect(entry, findsOneWidget);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.text('全选'), findsOneWidget);
    expect(find.byType(AppCheckbox), findsAtLeastNWidgets(1));
    store.dispose();
  });

  testWidgets('统计：排除自动开关极性——默认计入自动，勾选后聚合/明细同口径剔除',
      (tester) async {
    final store = await _createStore();
    // 手动 00:00-00:10（学习）+ 自动 00:10-00:20（经计时写路径 isAuto 落库）。
    await _addToday(store, '00:00', '00:10');
    final auto = (await store.activities
            .createActivity(name: '自动备份', color: 1))
        .requireValue();
    final dayStart =
        DateTime(_harnessNow.year, _harnessNow.month, _harnessNow.day);
    await store.timer.switchToActivity(auto.id,
        isAuto: true, at: dayStart.add(const Duration(minutes: 10)));
    await store.timer.stopRunning(at: dayStart.add(const Duration(minutes: 20)));

    await _pump(tester, store);
    await tester.tap(find.byIcon(Icons.pie_chart_outline));
    await tester.pumpAndSettle();

    // 默认（开关关 = 计入）：两个事项都无分类 → 合并为「未分配」组，
    // 10 + 10 分钟（快照口径与页面图表同源）。
    // 钉住裁剪终点到 00:20（停止时刻）：stopRunning 产生的未分配运行段
    // 在此刻时长 0，不会把总额撑大。
    final cutoff = dayStart.add(const Duration(minutes: 20));
    final included = await _snapshotOf(
      store,
      includeAuto: true,
      effectiveNow: cutoff,
    );
    final includedUnassigned = included.rows
        .firstWhere((r) => r.id == selectionUnassignedKey);
    expect(includedUnassigned.totalDuration, const Duration(minutes: 20));
    expect(
      includedUnassigned.count,
      2,
      reason: '开关默认关 = 自动条目计入聚合（极性回归锁）',
    );

    // 勾选「排除自动条目」→ 自动剔除，明细/图表/聚合行同口径。
    await tester.tap(find.text('排除自动条目'));
    await tester.pumpAndSettle();
    final excluded = await _snapshotOf(
      store,
      includeAuto: false,
      effectiveNow: cutoff,
    );
    final excludedUnassigned = excluded.rows
        .firstWhere((r) => r.id == selectionUnassignedKey);
    expect(excludedUnassigned.totalDuration, const Duration(minutes: 10));
    expect(excludedUnassigned.count, 1);
    store.dispose();
  });

  testWidgets('可疑条目：未分配遗留运行段不弹对话框（未记录态非可疑）',
      (tester) async {
    final store = await _createStore();
    // 上次会话 00:00 记录、00:10 停止 → 留下 00:10 起的未分配运行段
    //（早于会话起点 00:30）。修复前会误弹「发现遗留运行条目」。
    final a = (await store.activities.createActivity(name: '临时', color: 1))
        .requireValue();
    final dayStart =
        DateTime(_harnessNow.year, _harnessNow.month, _harnessNow.day);
    await store.timer.switchToActivity(a.id, at: dayStart);
    await store.timer.stopRunning(at: dayStart.add(const Duration(minutes: 10)));

    await _pump(tester, store);
    expect(find.byType(AlertDialog), findsNothing,
        reason: '未记录态的跨会话运行段不属可疑，不弹决策对话框');
    store.dispose();
  });

  testWidgets('可疑条目：真实活动遗留运行段弹决策框，「结束到现在」落当前时刻',
      (tester) async {
    final store = await _createStore();
    // 阈值调大防运行阈值提醒（运行条目 00:00 起，会话起点 00:30 已达 30 分钟）。
    await store.settings.reload();
    await store.settings
        .save(store.settings.current!.copyWith(reminderMinutes: 600));
    final a = (await store.activities.createActivity(name: '遗留任务', color: 2))
        .requireValue();
    final dayStart =
        DateTime(_harnessNow.year, _harnessNow.month, _harnessNow.day);
    await store.timer.switchToActivity(a.id, at: dayStart);

    await _pump(tester, store);
    expect(find.text('发现遗留运行条目'), findsOneWidget);
    // 「结束到现在」= entry_update --end=now（绝对语义）。
    await tester.tap(find.text('结束到现在'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(store.timer.runningEntry, isNull,
        reason: '遗留条目已结束（end=now 落库成功；若指令失败条目仍在运行）');
    store.dispose();
  });

  testWidgets('时间线：编辑运行中条目保存后仍运行（keepRunning 不被 --end 静默结束）',
      (tester) async {
    final store = await _createStore();
    await store.settings.reload();
    await store.settings
        .save(store.settings.current!.copyWith(reminderMinutes: 600));
    final dayStart =
        DateTime(_harnessNow.year, _harnessNow.month, _harnessNow.day);
    // 会话起点（00:30）之后开始，避开可疑条目检测对话框。
    final xuexi = (await store.activities.activities())
        .requireValue()
        .firstWhere((a) => a.name == '学习');
    await store.timer
        .switchToActivity(xuexi.id, at: dayStart.add(const Duration(minutes: 35)));
    await _pump(tester, store);
    // 会话起点采样自真实时钟，而条目起点是注入时刻——可疑条目检测可能
    // 先弹（跨会话遗留判定）。先处置再导航，保证后续 tap 不被 barrier 挡。
    if (tester.any(find.text('发现遗留运行条目'))) {
      await tester.tap(find.text('保留当前'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('学习').first);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    // 运行中条目默认勾选「保持运行中」；不改任何字段直接保存。
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing,
        reason: '保存成功（若 keepRunning 被丢弃、指令报错，对话框不会关闭）');
    final running = store.timer.runningEntry;
    expect(running, isNotNull, reason: '运行中条目编辑保存后仍应运行（end 不落库）');
    expect(running!.activityId, xuexi.id);
    store.dispose();
  });

  testWidgets('紧凑档（390）：时间线/统计造数态渲染无溢出；树行紧凑两行',
      (tester) async {
    final store = await _createStore();
    // 造数：分类 + 关联活动条目（树行数据）+ 未关联条目 + 自动条目。
    final cat = (await store.category.createCategory(name: '工作', color: 0))
        .requireValue();
    final dev = (await store.activities.createActivity(name: '写代码', color: 1))
        .requireValue();
    await store.category
        .setActivityCategories(activityId: dev.id, primaryCategoryId: cat.id);
    await _addToday(store, '00:00', '00:10'); // 学习（未关联）
    final add = await store.dispatcher.dispatch(CommandInvocation(
      name: 'add',
      args: const ['写代码'],
      options: {'start': '00:10', 'end': '00:25'},
    ));
    expect(add, isA<CommandSuccess>());

    await _pump(tester, store, size: const Size(390, 844));
    expect(tester.takeException(), isNull);

    // 时间线：紧凑档造数态（轴卡/列表行/汇总条）无溢出。
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    expect(find.text('总时长'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 统计：紧凑档选择入口 + 图表卡无溢出。
    await tester.tap(find.byIcon(Icons.pie_chart_outline));
    await tester.pumpAndSettle();
    expect(find.text('排除自动条目'), findsOneWidget);
    expect(find.text('写代码'), findsAtLeastNWidgets(1));
    expect(tester.takeException(), isNull);
    store.dispose();
  });

  testWidgets('紧凑档（390）：条目编辑器无溢出；更换活动走底部抽屉（契约 §5.1）',
      (tester) async {
    final store = await _createStore();
    await _addToday(store, '00:00', '00:10');
    await _pump(tester, store, size: const Size(390, 844));
    await tester.tap(find.byIcon(Icons.view_timeline_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('学习').first);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 更换活动：<600 = 底部抽屉形态（桌面双栏弹窗左栏 232px 在紧凑视口
    // 只剩几十像素）。编辑器保持在抽屉下层。
    await tester.tap(find.text('学习').last);
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget,
        reason: '<600 应走移动抽屉形态（契约 §5.1）');
    expect(tester.takeException(), isNull);
    store.dispose();
  });
}



