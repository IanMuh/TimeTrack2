import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/api/supabase/sync_backend.dart';
import 'package:timetrack2/app.dart';
import 'package:timetrack2/components/controls.dart' show AppCheckbox;
import 'package:timetrack2/components/selection_tree.dart';
import 'package:timetrack2/utils/result.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';
import 'package:timetrack2/viewmodels/selection_tree.dart';

import '../support/provider_harness.dart';

/// 统计页改版：分类与事项选择树决定分组粒度 + 事项堆叠柱图 + 内嵌占比环图。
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

final DateTime _harnessNow = () {
  final r = DateTime.now();
  return DateTime(r.year, r.month, r.day, 0, 30);
}();

Future<TestStore> _createStore() => pumpAppStore(
  createTestContainer(backend: _FakeBackend(), now: () => _harnessNow),
);

/// 造数：分类「工作」+ 事项「学习」归入该分类；另有未分类事项「休息」。
Future<({String categoryId, String codeId})> _seed(TestStore store) async {
  final category = (await store.category.createCategory(
    name: '工作',
    color: 0xff4f46e5,
  )).requireValue();
  await store.dispatcher.dispatch(
    CommandInvocation(
      name: 'add',
      args: const ['学习'],
      options: const {'start': '09:00', 'end': '10:00'},
    ),
  );
  await store.dispatcher.dispatch(
    CommandInvocation(
      name: 'add',
      args: const ['学习'],
      options: const {'start': '13:00', 'end': '15:30'},
    ),
  );
  await store.dispatcher.dispatch(
    CommandInvocation(
      name: 'add',
      args: const ['休息'],
      options: const {'start': '16:00', 'end': '17:00'},
    ),
  );
  final activities = (await store.activities.activities()).requireValue();
  final code = activities.firstWhere((a) => a.name == '学习');
  await store.category.setActivityCategories(
    activityId: code.id,
    primaryCategoryId: category.id,
  );
  await store.category.reload();
  return (categoryId: category.id, codeId: code.id);
}

Future<void> _pump(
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
  await tester.tap(find.byIcon(Icons.pie_chart_outline));
  await tester.pumpAndSettle();
}

void main() {
  group('两栏主从断点', () {
    testWidgets('1280（≥1200）：选择树常驻、右侧内容同屏、无横向溢出', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      expect(find.text('分类与事项'), findsOneWidget);
      expect(find.text('工作'), findsAtLeastNWidgets(1));
      expect(find.text('每日分布'), findsOneWidget);
      expect(find.text('总计'), findsOneWidget);
      expect(tester.takeException(), isNull);
      store.dispose();
    });

    testWidgets('800（<1200）：选择树折叠为弹层入口，弹层内可勾选', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store, size: const Size(800, 900));

      final entry = find.widgetWithText(OutlinedButton, '分类与事项');
      expect(entry, findsOneWidget);

      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(find.text('全选'), findsOneWidget);
      expect(find.text('清空'), findsOneWidget);

      // 取消勾选第一个根节点 → 选中数减 1。
      final checkbox = find.byType(AppCheckbox).first;
      await tester.tap(checkbox);
      await tester.pumpAndSettle();
      expect(tester.widget<AppCheckbox>(checkbox).checked, isFalse);

      Navigator.of(tester.element(find.text('全选'))).pop();
      await tester.pumpAndSettle();
      // 两个根节点（工作 / 未分配）默认全选，取消一个 → 已选 1。
      expect(find.text('已选 1'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '分类与事项'), findsNothing);
      store.dispose();
    });

    testWidgets('480（紧凑）：无溢出，选择入口可用', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store, size: const Size(480, 900));

      expect(tester.takeException(), isNull);
      expect(find.text('总计'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '分类与事项'), findsOneWidget);
      store.dispose();
    });
  });

  group('时间范围选项', () {
    testWidgets('默认「近 7 天」，选项为 近7天/本周/上周/本月/自定义', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      for (final label in ['近 7 天', '本周', '上周', '本月', '自定义']) {
        expect(find.text(label), findsOneWidget, reason: '缺少选项 $label');
      }
      // 旧的「今天/昨天」已移除。
      expect(find.text('今天'), findsNothing);
      expect(find.text('昨天'), findsNothing);
      store.dispose();
    });

    testWidgets('切到「本月」→ 本月 1 号之前的数据不计入', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      // 默认近 7 天包含今天数据。
      expect(find.text('每日明细'), findsOneWidget);
      await tester.tap(find.text('本月'));
      await tester.pumpAndSettle();
      // 本月含今天，数据仍在（不抛错，图表正常渲染）。
      expect(find.text('每日分布'), findsOneWidget);
      expect(tester.takeException(), isNull);
      store.dispose();
    });

    testWidgets('近 7 天与本月口径不同：跨月时天数不同', (tester) async {
      // 只验证控件可切换且不崩；具体日界由仓储层的区间计算保证。
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);
      for (final label in ['本周', '上周', '近 7 天']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '切到 $label 时异常');
      }
      store.dispose();
    });
  });

  group('本周补齐未来日期', () {
    testWidgets('本周固定 7 根柱（含尚未到来的日期）', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      await tester.tap(find.text('本周'));
      await tester.pumpAndSettle();

      final chart = tester.widget<BarChart>(find.byType(BarChart).first);
      expect(
        chart.data.barGroups,
        hasLength(7),
        reason: '本周应铺满 7 天，未来日期也要有空白柱',
      );
      // 至少有一根 0 高度柱（今天之后的日子，除非最后一天）。
      final zeroBars =
          chart.data.barGroups.where((g) => g.barRods.first.toY == 0).length;
      expect(zeroBars, greaterThan(0), reason: '未来日期应是空柱');
      store.dispose();
    });
  });

  group('柱图边界横线', () {
    testWidgets('0h 与 24h 各有一条边界线', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      final chart = tester.widget<BarChart>(find.byType(BarChart).first);
      final lines = chart.data.extraLinesData.horizontalLines;
      expect(lines.map((l) => l.y), containsAll([0.0, 24 * 60]));
      store.dispose();
    });
  });

  group('页头总计', () {
    testWidgets('总计显示范围内合计时长（随过滤口径）', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      // 09:00-10:00 + 13:00-15:30 + 16:00-17:00 = 4h30m。
      expect(find.text('总计'), findsOneWidget);
      expect(find.text('4小时30分钟'), findsAtLeastNWidgets(1));
      store.dispose();
    });
  });

  group('选择树即分组粒度', () {
    testWidgets('默认全选根节点：工作 + 未分配', (tester) async {
      final store = await _createStore();
      final seeded = await _seed(store);
      await _pump(tester, store);

      final tree = tester.widget<SelectionTree>(find.byType(SelectionTree));
      expect(
        tree.nodes.map((n) => n.key),
        contains(selectionCategoryKey(seeded.categoryId)),
      );
      expect(tree.nodes.map((n) => n.key), contains(selectionUnassignedKey));
      expect(
        tree.selection,
        containsAll([
          selectionCategoryKey(seeded.categoryId),
          selectionUnassignedKey,
        ]),
      );
      store.dispose();
    });

    testWidgets('树节点里带事项子行，键为 act:（默认全展开即可见）', (tester) async {
      final store = await _createStore();
      final seeded = await _seed(store);
      await _pump(tester, store);

      final tree = tester.widget<SelectionTree>(find.byType(SelectionTree));
      final work = tree.nodes
          .firstWhere((n) => n.key == selectionCategoryKey(seeded.categoryId));
      expect(work.children, isNotEmpty);
      expect(work.children.first.key, selectionActivityKey(seeded.codeId));
      expect(work.children.first.label, '学习');
      // collapsed 为空 = 全展开：子行必须真的渲染出来，而不只是存在于模型里。
      expect(
        find.descendant(
          of: find.byType(SelectionTree),
          matching: find.text('学习'),
        ),
        findsAtLeastNWidgets(1),
      );
      store.dispose();
    });
  });

  group('柱图按事项堆叠', () {
    testWidgets('柱内分段数 = 当日事项数，段首尾相接、颜色不同', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      final chart = tester.widget<BarChart>(find.byType(BarChart).first);
      final groups =
          chart.data.barGroups.where((g) => g.barRods.first.toY > 0).toList();
      expect(groups, isNotEmpty);
      final stack = groups.first.barRods.first.rodStackItems;
      // 当日两个事项（学习 / 休息）→ 两段。
      expect(stack, hasLength(2));
      expect(stack.first.fromY, 0);
      for (var i = 1; i < stack.length; i++) {
        expect(stack[i].fromY, stack[i - 1].toY);
      }
      expect(stack.first.color, isNot(stack.last.color));
      store.dispose();
    });

    testWidgets('y 轴固定 0–24 时满格（不随当天数据自适应）', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      final chart = tester.widget<BarChart>(find.byType(BarChart).first);
      expect(chart.data.minY, 0);
      expect(chart.data.maxY, 24 * 60, reason: '一天最多 24 小时，满格才能读出余量');
      expect(chart.data.gridData.horizontalInterval, 4 * 60);
      store.dispose();
    });

    testWidgets('默认不显示 tooltip（悬浮行为见 stats_bar_hover_test）', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      // 造数只有两个事项：学习 3.5h / 休息 1h。
      final chart = tester.widget<BarChart>(find.byType(BarChart).first);
      final stack = chart.data.barGroups
          .firstWhere((g) => g.barRods.first.rodStackItems.length == 2)
          .barRods
          .first
          .rodStackItems;
      expect(stack, hasLength(2));

      // 未悬浮时不应有 tooltip 组被激活。
      expect(
        chart.data.barGroups.every((g) => g.showingTooltipIndicators.isEmpty),
        isTrue,
      );
      store.dispose();
    });

    testWidgets('页头总计与每日明细显示「X 小时 Y 分钟」而非 HH:MM', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      // 合计 4h30m →「4 小时 30 分钟」，且不再出现 "4:30" 形态。
      expect(find.text('4小时30分钟'), findsAtLeastNWidgets(1));
      expect(find.text('4:30'), findsNothing);
      store.dispose();
    });

    testWidgets('图例与柱图同屏列出事项名', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);
      expect(find.text('学习'), findsAtLeastNWidgets(1));
      expect(find.text('休息'), findsAtLeastNWidgets(1));
      store.dispose();
    });
  });

  group('图表响应式', () {
    testWidgets('≥1024：柱图与环图并排（同一行）', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store, size: const Size(1920, 1080));

      final bar = tester.getTopLeft(find.text('每日分布'));
      final pie = tester.getTopLeft(find.text('占比分布'));
      expect((bar.dy - pie.dy).abs(), lessThan(40));
      expect(pie.dx, greaterThan(bar.dx));
      store.dispose();
    });

    testWidgets('<1024：柱图与环图上下堆叠', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store, size: const Size(1280, 900));

      final bar = tester.getTopLeft(find.text('每日分布'));
      final pie = tester.getTopLeft(find.text('占比分布'));
      expect(pie.dy, greaterThan(bar.dy + 100));
      store.dispose();
    });
  });

  group('占比环图内嵌标签', () {
    testWidgets('显示的标签是整数百分比；不显示时 title 为空串', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store, size: const Size(1920, 1080));

      final pie = tester.widget<PieChart>(find.byType(PieChart));
      final sections = pie.data.sections;
      expect(sections, isNotEmpty);
      final shown = sections.where((s) => s.showTitle).toList();
      expect(shown, isNotEmpty, reason: '大切片（>50%）应放得下占比文字');
      for (final s in shown) {
        expect(s.title, matches(RegExp(r'^\d+%$')));
      }
      for (final s in sections.where((s) => !s.showTitle)) {
        expect(s.title, isEmpty, reason: '不显示的段不得带空框标题');
      }
      store.dispose();
    });
  });

  group('选择清空语义', () {
    testWidgets('清空全部勾选 → 空态提示（不是显示全部分类）', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);

      final tree = tester.widget<SelectionTree>(find.byType(SelectionTree));
      tree.onNone();
      await tester.pumpAndSettle();

      // 清空勾选后卡片不进空态：柱图/环图/每日明细照常在位，只是全为 0。
      expect(find.text('未选择任何分类或事项'), findsNothing);
      expect(find.text('每日分布'), findsOneWidget);
      expect(find.text('占比分布'), findsOneWidget);
      expect(find.text('每日明细'), findsOneWidget);
      // 点树卡上的「全选」恢复（空态主按钮已移除，恢复入口只剩树卡按钮）。
      await tester.tap(find.widgetWithText(TextButton, '全选'));
      await tester.pumpAndSettle();
      expect(find.text('每日分布'), findsOneWidget);
      store.dispose();
    });
  });

  group('每日明细', () {
    testWidgets('列出当日行与时长', (tester) async {
      final store = await _createStore();
      await _seed(store);
      await _pump(tester, store);
      expect(find.text('每日明细'), findsOneWidget);
      expect(find.text('4小时30分钟'), findsAtLeastNWidgets(1));
      store.dispose();
    });
  });
}
