import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/api/supabase/sync_backend.dart';
import 'package:timetrack2/app.dart';
import 'package:timetrack2/components/controls.dart' show AppCheckbox;
import 'package:timetrack2/pages/stats_widgets.dart';
import 'package:timetrack2/utils/result.dart';
import 'package:timetrack2/viewmodels/commands/command_invocation.dart';

import '../support/provider_harness.dart';

/// 统计页 PR-C 重做（`docs/UI重建方案.md` §5）：
/// 两栏主从 / 响应式图表 / 树表弹性与下钻 / 三档宽度无溢出。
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

/// 套件时钟：真实当日 00:30（早于快速提醒触发时刻，防模态挡交互）。
final DateTime _harnessNow = () {
  final r = DateTime.now();
  return DateTime(r.year, r.month, r.day, 0, 30);
}();

Future<TestStore> _createStore() => pumpAppStore(
  createTestContainer(backend: _FakeBackend(), now: () => _harnessNow),
);

/// 造数：一个分类「工作」+ 活动「学习」归入该分类，并记两段时长。
Future<String> _seedWithCategory(TestStore store) async {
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
  // 按名称精确定位「学习」——`activities().first` 会命中未分配活动或位序
  // 不稳的其他行，导致给错误的活动建分类关联（条目仍挂原活动 → 归未分类）。
  final activity = (await store.activities.activities()).requireValue()
      .firstWhere((a) => a.name == '学习');
  await store.category.setActivityCategories(
    activityId: activity.id,
    primaryCategoryId: category.id,
  );
  // 写路径只 bump 修订号，store 内存缓存由异步监听刷新；测试是同步流，
  // 显式 reload 才能让后续统计聚合读到刚写入的分类关联。
  await store.category.reload();
  return category.id;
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
  // 进统计页（底部导航/侧导航第五项）。
  await tester.tap(find.byIcon(Icons.pie_chart_outline));
  await tester.pumpAndSettle();
}

void main() {
  group('两栏主从断点', () {
    testWidgets('1280（≥1200）：筛选栏常驻、右侧内容同屏、无横向溢出', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(1280, 900));

      // 常驻筛选栏：分类树节点与筛选标题同屏可见。
      expect(find.text('分类筛选'), findsOneWidget);
      expect(find.text('工作'), findsAtLeastNWidgets(1));
      // 右侧内容仍在（两栏并列，不是把筛选栏挤掉）。
      expect(find.text('每日分布'), findsOneWidget);
      expect(find.text('总计'), findsOneWidget);
      expect(tester.takeException(), isNull);
      store.dispose();
    });

    testWidgets('800（<1200）：筛选折叠为弹层入口，弹层内可勾选', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(800, 900));

      // 非两栏：筛选树不在页面常驻，只剩入口按钮。
      expect(find.text('分类筛选'), findsOneWidget); // 入口按钮文案
      final entry = find.widgetWithText(OutlinedButton, '分类筛选');
      expect(entry, findsOneWidget);

      await tester.tap(entry);
      await tester.pumpAndSettle();
      // 弹层内出现筛选树（含「全选」「清空」）。
      expect(find.text('全选'), findsOneWidget);
      expect(find.text('清空'), findsOneWidget);
      // 在弹层内点分类复选框（不是右侧聚合行）。
      final checkbox = find.byType(AppCheckbox).first;
      await tester.tap(checkbox);
      await tester.pumpAndSettle();
      // 弹层内「全选/清空」仍在，说明弹层未关；先验证选中状态已落到树上。
      expect(tester.widget<AppCheckbox>(checkbox).checked, isTrue);
      // 关闭弹层（bottom sheet 无返回按钮，直接 pop 路由）。
      Navigator.of(tester.element(find.text('全选'))).pop();
      await tester.pumpAndSettle();
      expect(find.text('已选 1'), findsOneWidget);
      store.dispose();
    });

    testWidgets('480（紧凑）：无溢出，筛选入口可用', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(480, 900));

      expect(tester.takeException(), isNull);
      expect(find.text('总计'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '分类筛选'), findsOneWidget);
      store.dispose();
    });
  });

  group('页头总计', () {
    testWidgets('总计显示范围内合计时长（随过滤口径）', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(1280, 900));

      // 09:00-10:00 + 13:00-15:30 = 3h30m（formatHm 输出 "3:30"）。
      expect(find.text('总计'), findsOneWidget);
      expect(find.text('3:30'), findsAtLeastNWidgets(1));
      store.dispose();
    });
  });

  group('图表响应式', () {
    testWidgets('≥1024：柱图与环图并排（同一行）', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      // 1920 窗口：PageFrame 限 1440，扣筛选栏 280 + 间距后图表区可达
      // ≥1024（并排阈值按**图表区**可用宽判定——1280/1600 窗口下不足，
      // 按方案应当堆叠）。
      await _pump(tester, store, size: const Size(1920, 1080));

      // 图表容器实际可用宽（诊断用，确认是否达到并排阈值）。
      final chartWidth = tester
          .getSize(find.byType(StDailyBarChart).first)
          .width;
      final bar = tester.getTopLeft(find.text('每日分布'));
      final pie = tester.getTopLeft(find.text('占比分布'));
      // 并排：纵向接近同一行（不同卡片标题各自在卡顶，行差不含卡片高度差）。
      expect(
        (bar.dy - pie.dy).abs(),
        lessThan(40),
        reason:
            '1600 窗口下图表区应并排；柱图宽=$chartWidth '
            'bar=$bar pie=$pie',
      );
      expect(pie.dx, greaterThan(bar.dx));
      store.dispose();
    });

    testWidgets('<1024：柱图与环图上下堆叠', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      // 1280 窗口：右列可用宽约 1000（<1024）——应按方案堆叠。
      await _pump(tester, store, size: const Size(1280, 900));

      final bar = tester.getTopLeft(find.text('每日分布'));
      final pie = tester.getTopLeft(find.text('占比分布'));
      expect(pie.dy, greaterThan(bar.dy + 100));
      store.dispose();
    });
  });

  group('树表下钻', () {
    testWidgets('点分类行 → 加入筛选，筛选树对应节点同步勾选', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(1280, 900));

      // 聚合树里「未分类」行（category:none）不可下钻，找第一个可下钻的分类行。
      final rows = find.byType(StTreeRow);
      expect(rows, findsAtLeastNWidgets(1));
      final drillable = tester
          .widgetList<StTreeRow>(rows)
          .where((r) => r.onDrillDown != null)
          .toList();
      expect(
        drillable,
        isNotEmpty,
        reason: '种子数据里「工作」分类应有可下钻行',
      );
      final targetId = drillable.first.row.id;
      final target = find.byWidget(drillable.first);
      expect(drillable.first.selected, isFalse);

      await tester.tap(target);
      await tester.pumpAndSettle();

      // 行变为选中态（与筛选树共用同一集合）。
      final after = tester
          .widgetList<StTreeRow>(find.byType(StTreeRow))
          .firstWhere((r) => r.row.id == targetId);
      expect(after.selected, isTrue);
      expect(tester.takeException(), isNull);
      store.dispose();
    });

    testWidgets('再点同一分类行 → 取消筛选', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(1280, 900));

      final rows = find.byType(StTreeRow);
      final target = tester
          .widgetList<StTreeRow>(rows)
          .firstWhere((r) => r.onDrillDown != null);
      final targetId = target.row.id;
      final finder = find.byWidget(target);

      await tester.tap(finder);
      await tester.pumpAndSettle();
      expect(
        tester
            .widgetList<StTreeRow>(find.byType(StTreeRow))
            .firstWhere((r) => r.row.id == targetId)
            .selected,
        isTrue,
      );

      await tester.tap(
        find.byWidget(
          tester
              .widgetList<StTreeRow>(find.byType(StTreeRow))
              .firstWhere((r) => r.row.id == targetId),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widgetList<StTreeRow>(find.byType(StTreeRow))
            .firstWhere((r) => r.row.id == targetId)
            .selected,
        isFalse,
      );
      store.dispose();
    });

    testWidgets('活动维度行不可下钻（onDrillDown 为 null）', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(1280, 900));

      // 切「活动」维度。
      await tester.tap(find.text('活动').last);
      await tester.pumpAndSettle();
      final rows = find.byType(StTreeRow);
      expect(rows, findsAtLeastNWidgets(1));
      for (final row in tester.widgetList<StTreeRow>(rows)) {
        expect(
          row.onDrillDown,
          isNull,
          reason: '活动行没有对应的筛选目标，不应给可点反馈',
        );
      }
      store.dispose();
    });
  });

  group('树表布局', () {
    testWidgets('占比条弹性：宽屏行宽被填充（不再固定 140px）', (tester) async {
      final store = await _createStore();
      await _seedWithCategory(store);
      await _pump(tester, store, size: const Size(1280, 900));

      final bars = find.byType(ActivityColorBar2);
      expect(bars, findsAtLeastNWidgets(1));
      // 首行占比条宽度应显著大于旧固定值 140（弹性伸展）。
      final width = tester.getSize(bars.first).width;
      expect(width, greaterThan(160));
      store.dispose();
    });

    testWidgets('StTreeRow 行高不变量为 40（常量为布局契约）', (tester) async {
      expect(StTreeRow.rowHeight, 40);
    });
  });
}
