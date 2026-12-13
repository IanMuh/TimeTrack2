import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/providers/data.dart';
import 'package:timetrack2/providers/engines.dart';
import 'package:timetrack2/providers/foundation.dart';
import 'package:timetrack2/utils/date_time_ext.dart';
import 'package:timetrack2/viewmodels/selection_tree.dart';

import '../support/provider_harness.dart';

void main() {
  // TestStore 装配 TrayService：MethodChannel 处理器注册需要 Binding。
  TestWidgetsFlutterBinding.ensureInitialized();

  group('statsProvider（选择树混合粒度）', () {
    test('聚合 + 排除自动开关极性：默认计入，关闭后自动条目剔除', () async {
      final container = createTestContainer();
      await pumpAppStore(container);
      final today = DateTime.now().startOfDay;
      final repo = container.read(timeEntryRepositoryProvider);
      final activities = await container.read(activitiesProvider.future);
      final xuexi = activities.firstWhere((a) => a.name == '学习');

      final manual = await repo.createManualEntry(
        activityId: xuexi.id,
        startAt: today.add(const Duration(hours: 9)),
        endAt: today.add(const Duration(hours: 10)),
        note: '',
      );
      expect(manual.isSuccess, isTrue);

      final auto = (await container
              .read(activityRepositoryProvider)
              .createActivity(name: '自动备份', color: 1))
          .requireValue();
      final autoEntry = await repo.createManualEntry(
        activityId: auto.id,
        startAt: today.add(const Duration(hours: 10)),
        endAt: today.add(const Duration(hours: 10, minutes: 20)),
        note: '',
        isAuto: true,
      );
      expect(autoEntry.isSuccess, isTrue);

      StatsQuery query({required bool includeAuto}) => StatsQuery(
            start: today,
            end: today.add(const Duration(days: 1)),
            // 两个活动都无分类 → 选中「未分配」根节点即纳入统计。
            includeAuto: includeAuto,
            selectedNodes: {selectionUnassignedKey},
          );

      final included =
          await container.read(statsProvider(query(includeAuto: true)).future);
      expect(included.totalDuration, const Duration(hours: 1, minutes: 20));
      expect(
        included.rows.fold<Duration>(Duration.zero, (s, r) => s + r.totalDuration),
        const Duration(hours: 1, minutes: 20),
      );
      // 未分类：两个活动合成一组，条数为 2。
      final unassigned =
          included.rows.firstWhere((r) => r.id == selectionUnassignedKey);
      expect(unassigned.count, 2);

      final excluded = await container
          .read(statsProvider(query(includeAuto: false)).future);
      expect(excluded.totalDuration, const Duration(hours: 1));
      final excludedUnassigned =
          excluded.rows.firstWhere((r) => r.id == selectionUnassignedKey);
      expect(excludedUnassigned.count, 1, reason: '自动条目应被剔除');
    });

    test('勾选事项键 → 该事项单独成组；调用方可从树取到该键', () async {
      final container = createTestContainer();
      await pumpAppStore(container);
      final today = DateTime.now().startOfDay;
      final repo = container.read(timeEntryRepositoryProvider);

      // 两个分类各一个活动，各记 1 小时。
      final cat = (await container
              .read(statsRepositoryProvider)
              .categories
              .createCategory(name: '工作', color: 0xff4f46e5))
          .requireValue();
      final act = (await container
              .read(activityRepositoryProvider)
              .createActivity(name: '写代码', color: 0xff2563eb))
          .requireValue();
      await container
          .read(categoryStoreProvider)
          .setActivityCategories(activityId: act.id, primaryCategoryId: cat.id);

      await repo.createManualEntry(
        activityId: act.id,
        startAt: today.add(const Duration(hours: 9)),
        endAt: today.add(const Duration(hours: 10)),
        note: '',
      );
      container.read(dataRevisionProvider.notifier).bump();
      await container.read(categoryStoreProvider).reload();

      final treeQuery = StatsTreeQuery(
        start: today,
        end: today.add(const Duration(days: 1)),
        includeAuto: true,
      );
      final tree = await container.read(statsTreeProvider(treeQuery).future);
      final work = tree.firstWhere(
        (n) => n.key == selectionCategoryKey(cat.id),
      );
      expect(work.children.single.label, '写代码');
      expect(work.children.single.key, selectionActivityKey(act.id));

      // 只勾选事项键 → 分片是事项而不是分类。
      final query = StatsQuery(
        start: today,
        end: today.add(const Duration(days: 1)),
        includeAuto: true,
        selectedNodes: {selectionActivityKey(act.id)},
      );
      final snapshot = await container.read(statsProvider(query).future);
      expect(snapshot.rows.single.id, selectionActivityKey(act.id));
      expect(snapshot.rows.single.totalDuration, const Duration(hours: 1));
    });

    test('按日堆叠：跨两天分别成柱段', () async {
      final container = createTestContainer();
      await pumpAppStore(container);
      final today = DateTime.now().startOfDay;
      final repo = container.read(timeEntryRepositoryProvider);
      final activities = await container.read(activitiesProvider.future);
      final target = activities.firstWhere((a) => !a.isUnassigned);

      // 日历日推算（DST 安全）：固定 24h 相减在切换日会偏移一小时。
      DateTime dayBefore(int n) => DateTime(today.year, today.month, today.day - n);
      for (final dayOffset in [0, 1]) {
        final day = dayBefore(dayOffset);
        await repo.createManualEntry(
          activityId: target.id,
          startAt: day.add(const Duration(hours: 9)),
          endAt: day.add(const Duration(hours: 10)),
          note: '',
        );
      }

      final snapshot = await container.read(
        statsProvider(StatsQuery(
          start: dayBefore(1),
          end: DateTime(today.year, today.month, today.day + 1),
          includeAuto: true,
          selectedNodes: {selectionUnassignedKey},
        )).future,
      );
      expect(snapshot.barDays, hasLength(2));
      expect(snapshot.barDays.first.day, dayBefore(1));
      expect(snapshot.barDays.last.day, today);
      expect(snapshot.barDays.last.total, const Duration(hours: 1));
    });

    test('写库 + bump 修订号 → 同键统计重新计算（无需换 query）', () async {
      final container = createTestContainer();
      await pumpAppStore(container);
      final today = DateTime.now().startOfDay;
      final query = StatsQuery(
        start: today,
        end: today.add(const Duration(days: 1)),
        includeAuto: true,
        selectedNodes: {selectionUnassignedKey},
      );

      final sub = container.listen(statsProvider(query), (_, _) {});
      addTearDown(sub.close);

      final empty = await container.read(statsProvider(query).future);
      expect(empty.rows, isEmpty);
      expect(empty.totalDuration, Duration.zero);

      final activities = await container.read(activitiesProvider.future);
      final target = activities.firstWhere((a) => !a.isUnassigned);
      final created = await container
          .read(timeEntryRepositoryProvider)
          .createManualEntry(
            activityId: target.id,
            startAt: today.add(const Duration(hours: 9)),
            endAt: today.add(const Duration(hours: 10)),
            note: '',
          );
      expect(created.isSuccess, isTrue);
      container.read(dataRevisionProvider.notifier).bump();

      final refreshed = await container.read(statsProvider(query).future);
      expect(refreshed.totalDuration, const Duration(hours: 1));
      expect(refreshed.rows.single.id, selectionUnassignedKey);
    });

    test('空选中集 → 统计为空（清空选择的语义）', () async {
      final container = createTestContainer();
      await pumpAppStore(container);
      final today = DateTime.now().startOfDay;
      final activities = await container.read(activitiesProvider.future);
      final target = activities.firstWhere((a) => !a.isUnassigned);
      await container.read(timeEntryRepositoryProvider).createManualEntry(
            activityId: target.id,
            startAt: today.add(const Duration(hours: 9)),
            endAt: today.add(const Duration(hours: 10)),
            note: '',
          );

      final snapshot = await container.read(
        statsProvider(StatsQuery(
          start: today,
          end: today.add(const Duration(days: 1)),
          includeAuto: true,
          selectedNodes: const {},
        )).future,
      );
      expect(snapshot.rows, isEmpty);
      expect(snapshot.totalDuration, Duration.zero);
      // 柱图仍按范围补齐空日（每根柱高度为 0），但不含任何事项段。
      for (final day in snapshot.barDays) {
        expect(day.total, Duration.zero);
        expect(day.segments, isEmpty);
      }
    });

    test('StatsQuery 值键：选中集顺序无关、空集与 null 等价', () {
      final start = DateTime(2026, 10, 23);
      final end = start.add(const Duration(days: 1));
      StatsQuery q(Set<String>? ids) => StatsQuery(
            start: start,
            end: end,
            includeAuto: true,
            selectedNodes: ids,
          );

      expect(q({'a', 'b'}), q({'b', 'a'}));
      expect(q({'a', 'b'}).hashCode, q({'b', 'a'}).hashCode);
      expect(q(null), q(<String>{}));
      expect(q(null), isNot(q({'a'})));
    });

    test('StatsTreeQuery 值键：范围/开关变化即换键', () {
      final start = DateTime(2026, 10, 23);
      final end = start.add(const Duration(days: 1));
      expect(
        StatsTreeQuery(start: start, end: end, includeAuto: true),
        StatsTreeQuery(start: start, end: end, includeAuto: true),
      );
      expect(
        StatsTreeQuery(start: start, end: end, includeAuto: true),
        isNot(StatsTreeQuery(start: start, end: end, includeAuto: false)),
      );
    });
  });
}
