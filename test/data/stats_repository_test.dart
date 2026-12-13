import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/data/database/app_database.dart' hide ProfileSettings;
import 'package:timetrack2/data/repositories/activity_repository.dart';
import 'package:timetrack2/data/repositories/category_repository.dart';
import 'package:timetrack2/data/repositories/settings_repository.dart';
import 'package:timetrack2/data/repositories/stats_repository.dart';
import 'package:timetrack2/data/repositories/time_entry_repository.dart';
import 'package:timetrack2/viewmodels/activity.dart';
import 'package:timetrack2/viewmodels/activity_category.dart';
import 'package:timetrack2/viewmodels/selection_tree.dart';
import 'package:timetrack2/viewmodels/stats/stats_models.dart';

/// 内存库测试环境（与 repositories_test 同模式）。
class TestHarness {
  TestHarness() {
    db = AppDatabase(NativeDatabase.memory());
    activities = ActivityRepository(database: db);
    categories = CategoryRepository(database: db);
    settings = SettingsRepository(database: db);
    entries = TimeEntryRepository(
      database: db,
      activityRepository: activities,
      settingsRepository: settings,
    );
    stats = StatsRepository(
      activities: activities,
      categories: categories,
      entries: entries,
    );
  }

  late final AppDatabase db;
  late final ActivityRepository activities;
  late final CategoryRepository categories;
  late final SettingsRepository settings;
  late final TimeEntryRepository entries;
  late final StatsRepository stats;

  Future<void> close() => db.close();
}

Future<Activity> seedActivity(
  TestHarness h, {
  String? name,
  int color = 0xff2563eb,
}) async {
  // 默认名用自增序号（原用 DateTime.now() 微秒取模 100000，同一微秒窗口内
  // 可能重名导致间歇性失败；且依赖真实时钟）。
  _activitySeq += 1;
  final result = await h.activities.createActivity(
    name: name ?? '活动$_activitySeq',
    color: color,
    isOneOff: false,
  );
  return result.requireValue();
}

int _activitySeq = 0;

Future<ActivityCategory> seedCategory(
  TestHarness h, {
  required String name,
  int color = 0xff0f766e,
  String? parentId,
}) async {
  final result = await h.categories
      .createCategory(name: name, color: color, parentId: parentId);
  return result.requireValue();
}

Future<void> seedEntry(
  TestHarness h, {
  required String activityId,
  required DateTime startAt,
  required DateTime endAt,
}) async {
  (await h.entries.createManualEntry(
    activityId: activityId,
    startAt: startAt,
    endAt: endAt,
    note: '',
  )).requireValue();
}

void main() {
  group('StatsRepository.slicesForRange', () {
    late TestHarness h;

    setUp(() => h = TestHarness());
    tearDown(() => h.close());

    test('按起点过滤：范围内起点的条目计入，范围外排除', () async {
      final a = await seedActivity(h, name: 'A');
      await seedEntry(h, activityId: a.id, startAt: _t(10), endAt: _t(10, 30));
      await seedEntry(h, activityId: a.id, startAt: _t(10, 30), endAt: _t(11));
      await seedEntry(h, activityId: a.id, startAt: _t(11), endAt: _t(12)); // 范围外

      final result = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(11),
      )).requireValue();
      expect(result.slices, hasLength(2));
      final total = result.slices.fold(Duration.zero, (s, x) => s + x.duration);
      expect(total, const Duration(hours: 1));
      expect(result.hasRunningEntry, isFalse);
    });

    test('裁剪：单条目跨范围边界 → [start, end) 内切片时长与起点', () async {
      final a = await seedActivity(h, name: 'A');
      await seedEntry(h, activityId: a.id, startAt: _t(9, 30), endAt: _t(11, 30));
      final slices = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(11),
      )).requireValue().slices;
      expect(slices, hasLength(1));
      expect(slices.single.duration, const Duration(hours: 1));
      // startAt 必须裁剪到范围起点（按日堆叠据此归日）。
      expect(slices.single.startAt, _t(10));
    });

    test('运行中条目（endAt==null）用 effectiveNow 裁剪', () async {
      final a = await seedActivity(h, name: 'A');
      final running = (await h.entries.switchToActivity(a.id)).requireValue();
      expect(running.endAt, isNull);
      final start = running.startAt.subtract(const Duration(hours: 1));
      final end = running.startAt.add(const Duration(hours: 1));

      final result = (await h.stats.slicesForRange(
        start: start,
        end: end,
        effectiveNow: running.startAt.add(const Duration(minutes: 30)),
      )).requireValue();
      expect(result.slices, hasLength(1));
      expect(result.slices.first.duration, const Duration(minutes: 30));
      expect(result.hasRunningEntry, isTrue);
    });

    test('end <= start 返回空（不崩）', () async {
      final a = await seedActivity(h, name: 'A');
      await seedEntry(h, activityId: a.id, startAt: _t(10), endAt: _t(11));
      final slices = (await h.stats.slicesForRange(
        start: _t(11),
        end: _t(10),
      )).requireValue().slices;
      expect(slices, isEmpty);
    });

    test('活动已删后：条目回退活动快照（名/色）', () async {
      final a = await seedActivity(h, name: 'A', color: 0x112233);
      await seedEntry(h, activityId: a.id, startAt: _t(10), endAt: _t(11));
      await h.activities.deleteActivity(a);

      final slices = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(12),
      )).requireValue().slices;
      expect(slices.first.activityLabel, 'A');
      expect(slices.first.activityColor, 0x112233);
    });

    test('分类已删后：主分类链接失效，primary 回退 null', () async {
      final a = await seedActivity(h, name: 'A');
      final category = await seedCategory(h, name: '工作');
      await h.categories.setActivityCategories(
        activityId: a.id,
        primaryCategoryId: category.id,
      );
      await seedEntry(h, activityId: a.id, startAt: _t(10), endAt: _t(11));

      final before = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(12),
      )).requireValue().slices;
      expect(before.first.primaryCategoryId, category.id);

      await h.categories.deleteCategory(category);

      final after = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(12),
      )).requireValue().slices;
      expect(after.first.primaryCategoryId, isNull);
      expect(after.first.categoryAncestorIds, isEmpty);
      expect(after.first.rootCategoryId, isNull);
    });

    test('主分类 = isPrimary 链接优先于 sortOrder', () async {
      final a = await seedActivity(h, name: 'A');
      final primary = await seedCategory(h, name: '主');
      final secondary = await seedCategory(h, name: '次');
      await h.categories.setActivityCategories(
        activityId: a.id,
        secondaryCategoryIds: [secondary.id],
        primaryCategoryId: primary.id,
      );
      await seedEntry(h, activityId: a.id, startAt: _t(10), endAt: _t(11));

      final slices = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(12),
      )).requireValue().slices;
      expect(slices.first.primaryCategoryId, primary.id);
      expect(slices.first.primaryCategoryLabel, '主');
      expect(slices.first.categoryAncestorIds, [primary.id]);
      expect(slices.first.rootCategoryId, primary.id);
    });

    test('子分类：rootCategoryId 为祖先链首元素（非主分类自身）', () async {
      final root = await seedCategory(h, name: '工作');
      final child =
          await seedCategory(h, name: '项目A', parentId: root.id);
      final a = await seedActivity(h, name: 'A');
      await h.categories.setActivityCategories(
        activityId: a.id,
        primaryCategoryId: child.id,
      );
      await seedEntry(h, activityId: a.id, startAt: _t(10), endAt: _t(11));

      final slice = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(12),
      )).requireValue().slices.single;
      expect(slice.primaryCategoryId, child.id);
      expect(slice.categoryAncestorIds, [root.id, child.id]);
      expect(slice.rootCategoryId, root.id);
    });

    test('无链接：无主分类，ancestorIds 为空', () async {
      final a = await seedActivity(h, name: 'A');
      await seedEntry(h, activityId: a.id, startAt: _t(10), endAt: _t(11));
      final slices = (await h.stats.slicesForRange(
        start: _t(10),
        end: _t(12),
      )).requireValue().slices;
      expect(slices.first.primaryCategoryId, isNull);
      expect(slices.first.categoryAncestorIds, isEmpty);
    });
  });

  group('StatsRepository.buildSelectionTree', () {
    late TestHarness h;

    setUp(() => h = TestHarness());
    tearDown(() => h.close());

    test('按根分类挂载，子分类事项上浮到根（分片不重复计数）', () {
      final categoryById = <String, ActivityCategory>{
        'root': _cat('root', '工作'),
        'child': _cat('child', '项目A', parentId: 'root'),
      };
      final tree = h.stats.buildSelectionTree(
        [
          // 子分类活动 → 挂到 root 根节点下
          _slice('a1', '写代码', 0xff0000,
              primary: ('child', '项目A', 0), ancestors: ['root', 'child'],
              duration: const Duration(minutes: 30)),
          _slice('a2', '开会', 0x00ff00,
              primary: ('root', '工作', 0), duration: const Duration(minutes: 10)),
          _slice('a3', '休息', 0x0000ff, duration: const Duration(minutes: 5)),
        ],
        categoryById: categoryById,
        unassignedLabel: '未分配',
      );
      expect(tree, hasLength(2));

      final work = tree.firstWhere((n) => n.key == selectionCategoryKey('root'));
      expect(work.label, '工作');
      // 根时长 = 子分类活动 + 直接挂在根上的活动，**不因层级而重复**。
      expect(work.duration, const Duration(minutes: 40));
      expect(work.children.map((c) => c.label), ['写代码', '开会']);
      expect(work.children.first.duration, const Duration(minutes: 30));

      // 未分配固定置底。
      expect(tree.last.key, selectionUnassignedKey);
      expect(tree.last.label, '未分配');
      expect(tree.last.duration, const Duration(minutes: 5));
    });

    test('根按总时长降序；同一事项多条记录合并', () {
      final tree = h.stats.buildSelectionTree(
        [
          _slice('a1', 'A', 0, primary: ('c1', '一', 0),
              duration: const Duration(minutes: 5)),
          _slice('a1', 'A', 0, primary: ('c1', '一', 0),
              duration: const Duration(minutes: 5)),
          _slice('a2', 'B', 0, primary: ('c2', '二', 0),
              duration: const Duration(minutes: 30)),
        ],
        // 分类名从映射解析；缺失时 label 会回退「未分类」，本用例要断言名称。
        categoryById: {
          'c1': _cat('c1', '一'),
          'c2': _cat('c2', '二'),
        },
      );
      expect(tree.map((n) => n.label), ['二', '一']);
      final first = tree.last;
      expect(first.duration, const Duration(minutes: 10));
      expect(first.children.single.duration, const Duration(minutes: 10));
    });

    test('零时长切片不建节点', () {
      final tree = h.stats.buildSelectionTree([
        _slice('a1', 'A', 0, duration: Duration.zero),
      ]);
      expect(tree, isEmpty);
    });

    test('includeEmpty：列出全部分类与事项（无记录时长为 0）', () {
      final categories = <ActivityCategory>[
        _cat('root', '工作'),
        _cat('child', '项目A', parentId: 'root'),
        _cat('empty', '空分类'),
      ];
      final activities = [
        Activity(
          id: 'a1',
          name: '写代码',
          color: 0xff0000,
          isFavorite: false,
          updatedAt: DateTime(2026, 8, 14),
        ),
        Activity(
          id: 'a2',
          name: '没记录的事',
          color: 0x00ff00,
          isFavorite: false,
          updatedAt: DateTime(2026, 8, 14),
        ),
      ];
      final tree = h.stats.buildSelectionTree(
        [
          _slice('a1', '写代码', 0xff0000,
              primary: ('child', '项目A', 0),
              ancestors: ['root', 'child'],
              duration: const Duration(minutes: 30)),
        ],
        categoryById: {
          for (final c in categories) c.id: c,
        },
        includeEmpty: true,
        categories: categories,
        activities: activities,
        // 子分类下的活动 → 归到根节点
        primaryCategoryByActivity: const {'a1': 'child', 'a2': 'root'},
      );

      final work = tree.firstWhere((n) => n.key == selectionCategoryKey('root'));
      // 有记录的事 + 无记录的事都在，后者时长 0。
      expect(work.children.map((c) => c.label), containsAll(['写代码', '没记录的事']));
      expect(
        work.children.firstWhere((c) => c.label == '没记录的事').duration,
        Duration.zero,
      );
      // 完全没有记录的分类也作为一个根出现（时长 0）。
      expect(
        tree.any((n) => n.key == selectionCategoryKey('empty')),
        isTrue,
        reason: '空分类也要列出',
      );
      // 根时长不变（只累计有记录的）。
      expect(work.duration, const Duration(minutes: 30));
    });

    test('includeEmpty=false：只列有记录的节点（统计页口径）', () {
      final categories = [_cat('root', '工作'), _cat('empty', '空分类')];
      final tree = h.stats.buildSelectionTree(
        [
          _slice('a1', '写代码', 0xff0000,
              primary: ('root', '工作', 0),
              duration: const Duration(minutes: 30)),
        ],
        categoryById: {for (final c in categories) c.id: c},
        includeEmpty: false,
        categories: categories,
      );
      expect(tree.map((n) => n.key), [selectionCategoryKey('root')]);
    });

    test('「无事项」作为独立根节点参与（置底、不可与未分配混淆）', () {
      final tree = h.stats.buildSelectionTree(
        [
          _slice('a1', 'A', 0, primary: ('c1', '一', 0),
              duration: const Duration(minutes: 10)),
          _slice('a2', 'B', 0, duration: const Duration(minutes: 5)),
        ],
        categoryById: {'c1': _cat('c1', '一')},
        uncovered: const Duration(hours: 2),
        uncoveredLabel: '无事项',
      );
      final uncovered = tree.firstWhere((n) => n.key == selectionUncoveredKey);
      expect(uncovered.label, '无事项');
      expect(uncovered.duration, const Duration(hours: 2));
      expect(uncovered.children, isEmpty);
      // 未分配与无事项都在末尾两个位置（它们不是真实分类；两者之间按
      // 时长降序，不强行规定先后）。
      expect(
        tree.skip(tree.length - 2).map((n) => n.key),
        containsAll([selectionUnassignedKey, selectionUncoveredKey]),
      );
    });
  });

  group('StatsRepository.aggregate（混合粒度）', () {
    late TestHarness h;

    setUp(() => h = TestHarness());
    tearDown(() => h.close());

    final categoryById = <String, ActivityCategory>{
      'c1': _cat('c1', '工作'),
      'c2': _cat('c2', '生活'),
    };

    List<StatsEntrySlice> data() => [
          _slice('a1', '写代码', 0xff0000,
              primary: ('c1', '工作', 0), duration: const Duration(minutes: 30)),
          _slice('a2', '开会', 0x00ff00,
              primary: ('c1', '工作', 0), duration: const Duration(minutes: 20)),
          _slice('a3', '休息', 0x0000ff,
              primary: ('c2', '生活', 0), duration: const Duration(minutes: 10)),
          _slice('a4', '无分类', 0xff8800, duration: const Duration(minutes: 5)),
        ];

    test('全选根节点：按根分类成组，父子不重复计数', () {
      final rows = h.stats.aggregate(
        data(),
        selectedNodes: {
          selectionCategoryKey('c1'),
          selectionCategoryKey('c2'),
          selectionUnassignedKey,
        },
        categoryById: categoryById,
        unassignedLabel: '未分配',
      );
      expect(rows, hasLength(3));
      final work = rows.firstWhere((r) => r.id == selectionCategoryKey('c1'));
      expect(work.label, '工作');
      // 30 + 20，不因为 a1/a2 分别成组而翻倍。
      expect(work.totalDuration, const Duration(minutes: 50));
      expect(work.count, 2);
      final life = rows.firstWhere((r) => r.id == selectionCategoryKey('c2'));
      expect(life.totalDuration, const Duration(minutes: 10));
      final unassigned = rows.firstWhere((r) => r.id == selectionUnassignedKey);
      expect(unassigned.label, '未分配');
      expect(unassigned.totalDuration, const Duration(minutes: 5));
    });

    test('勾选事项：该事项单独成组，同分类其余仍归分类', () {
      final rows = h.stats.aggregate(
        data(),
        // 选中「写代码」事项 + 两个根分类 + 未分配
        selectedNodes: {
          selectionActivityKey('a1'),
          selectionCategoryKey('c1'),
          selectionCategoryKey('c2'),
          selectionUnassignedKey,
        },
        categoryById: categoryById,
        unassignedLabel: '未分配',
      );
      final code = rows.firstWhere((r) => r.id == selectionActivityKey('a1'));
      expect(code.label, '写代码');
      expect(code.totalDuration, const Duration(minutes: 30));
      final work = rows.firstWhere((r) => r.id == selectionCategoryKey('c1'));
      expect(work.totalDuration, const Duration(minutes: 20)); // 只剩开会
      expect(work.count, 1);
    });

    test('空选中集 = 全未选中 → 结果为空（不是"全选"）', () {
      final rows = h.stats.aggregate(
        data(),
        selectedNodes: const {},
        categoryById: categoryById,
        unassignedLabel: '未分配',
      );
      expect(rows, isEmpty, reason: '用户点「清空」后必须什么都不显示');
    });

    test('selectSlices：选中集之外不参与统计（总计/柱图同口径）', () {
      final all = data();
      expect(h.stats.selectSlices(all, const {}), isEmpty);

      final onlyLife = h.stats.selectSlices(
        all,
        {selectionCategoryKey('c2')},
      );
      expect(onlyLife, hasLength(1));
      expect(onlyLife.single.activityId, 'a3');

      // 事项键单独选中（其分类未选中）也应命中。
      final onlyCode = h.stats.selectSlices(
        all,
        {selectionActivityKey('a1')},
      );
      expect(onlyCode.single.activityId, 'a1');

      // 全选两个根 + 未分配 = 全部切片。
      expect(
        h.stats.selectSlices(all, {
          selectionCategoryKey('c1'),
          selectionCategoryKey('c2'),
          selectionUnassignedKey,
        }),
        hasLength(4),
      );
    });

    test('未选中且其分类也未选中 → 不计入', () {
      final rows = h.stats.aggregate(
        data(),
        selectedNodes: {selectionCategoryKey('c2')},
        categoryById: categoryById,
        unassignedLabel: '未分配',
      );
      expect(rows, hasLength(1));
      expect(rows.single.id, selectionCategoryKey('c2'));
      expect(rows.single.totalDuration, const Duration(minutes: 10));
    });

    test('时间降序 + 名称升序（稳定排序）', () {
      final rows = h.stats.aggregate(
        [
          _slice('a1', 'B', 0, primary: ('c1', '工作', 0),
              duration: const Duration(minutes: 10)),
          _slice('a2', 'A', 0, primary: ('c2', '生活', 0),
              duration: const Duration(minutes: 10)),
          _slice('a3', 'C', 0, primary: ('c3', '其它', 0),
              duration: const Duration(minutes: 30)),
        ],
        selectedNodes: {
          selectionCategoryKey('c1'),
          selectionCategoryKey('c2'),
          selectionCategoryKey('c3'),
        },
        categoryById: {
          'c1': _cat('c1', '工作'),
          'c2': _cat('c2', '生活'),
          'c3': _cat('c3', '其它'),
        },
      );
      expect(rows.map((r) => r.label), ['其它', '工作', '生活']);
    });

    test('零时长切片不产生分组', () {
      final rows = h.stats.aggregate(
        [_slice('a1', 'A', 0, duration: Duration.zero)],
        selectedNodes: {selectionUnassignedKey},
      );
      expect(rows, isEmpty);
    });
  });

  group('StatsRepository.buildBarDays（按日堆叠）', () {
    late TestHarness h;

    setUp(() => h = TestHarness());
    tearDown(() => h.close());

    test('按起点本地日归日；日内按事项分段并降序', () {
      final days = h.stats.buildBarDays([
        _slice('a1', '写代码', 0xff0000,
            startAt: DateTime(2026, 8, 14, 9),
            duration: const Duration(minutes: 30)),
        _slice('a2', '开会', 0x00ff00,
            startAt: DateTime(2026, 8, 14, 10),
            duration: const Duration(minutes: 10)),
        _slice('a1', '写代码', 0xff0000,
            startAt: DateTime(2026, 8, 15, 9),
            duration: const Duration(minutes: 20)),
      ]);
      expect(days, hasLength(2));
      expect(days.first.day, DateTime(2026, 8, 14));
      expect(days.first.total, const Duration(minutes: 40));
      // 段按时长降序：写代码(30) → 开会(10)。
      expect(days.first.segments.map((s) => s.label), ['写代码', '开会']);
      expect(days.first.segments.first.color, 0xff0000);
      expect(days.last.segments.single.duration, const Duration(minutes: 20));
    });

    test('超出 top N 的事项并入「其他」，固定置底', () {
      final slices = [
        for (var i = 0; i < 4; i++)
          _slice('a$i', '事项$i', 0xff000000 + i,
              startAt: DateTime(2026, 8, 14, 9),
              duration: Duration(minutes: 30 - i * 5)),
      ];
      final days = h.stats.buildBarDays(slices, topActivities: 2);
      final segments = days.single.segments;
      expect(segments, hasLength(3)); // top2 + 其他
      expect(segments.last.label, '其他');
      expect(segments.last.isOthers, isTrue, reason: '合并段必须带身份标记');
      expect(segments.first.isOthers, isFalse, reason: '真实事项不是合并段');
      // 其他 = 事项2(20) + 事项3(15)
      expect(segments.last.duration, const Duration(minutes: 35));
      expect(days.single.total, const Duration(minutes: 90));
    });

    test('跨午夜切片按实际时间分摊到两日（不整段记起始日）', () {
      // 12/1 22:00 起 10 小时 → 12/1 占 2h、12/2 占 8h。
      final days = h.stats.buildBarDays([
        _slice('sleep', '睡眠', 0xff6366f1,
            startAt: DateTime(2026, 12, 1, 22),
            duration: const Duration(hours: 10)),
      ]);
      expect(days, hasLength(2));
      expect(days.first.day, DateTime(2026, 12, 1));
      expect(days.first.total, const Duration(hours: 2));
      expect(days.last.day, DateTime(2026, 12, 2));
      expect(days.last.total, const Duration(hours: 8));
      // 两日合计 = 原时长，不丢失也不重复。
      expect(
        days.fold(Duration.zero, (s, d) => s + d.total),
        const Duration(hours: 10),
      );
    });

    test('恰好落在日内（不跨夜）不做拆分', () {
      final days = h.stats.buildBarDays([
        _slice('a1', 'A', 0,
            startAt: DateTime(2026, 12, 2, 9),
            duration: const Duration(hours: 8)),
      ]);
      expect(days, hasLength(1));
      expect(days.single.total, const Duration(hours: 8));
    });

    test('空切片 + 无范围 → 空列表', () {
      expect(h.stats.buildBarDays(const []), isEmpty);
    });

    test('includeUncovered：已过去的日子补灰段，未来日不补', () {
      final effectiveEnd = DateTime(2026, 12, 3, 12);
      final days = h.stats.buildBarDays(
        [
          _slice('a1', 'A', 0xff0000,
              startAt: DateTime(2026, 12, 3, 9),
              duration: const Duration(hours: 1)),
        ],
        rangeStart: DateTime(2026, 12, 1),
        rangeEnd: DateTime(2026, 12, 5), // 半开 → 12/1..12/4
        effectiveEnd: effectiveEnd,
        includeUncovered: true,
        uncoveredLabel: '无事项',
      );
      expect(days, hasLength(4));

      // 12/1、12/2 是已过去的整天：整段都是无事项（24h）。
      for (final d in days.take(2)) {
        expect(d.segments.single.isUncovered, isTrue);
        expect(d.segments.single.duration, const Duration(hours: 24));
        expect(d.segments.single.label, '无事项');
        // 无事项不计入 total（total 仍是"有记录的时长"）。
        expect(d.total, Duration.zero);
      }

      // 12/3：09:00–10:00 有记录 → 无事项 = 12h − 1h = 11h，且置底。
      final day3 = days[2];
      expect(day3.segments.first.label, 'A');
      expect(day3.segments.last.isUncovered, isTrue);
      expect(day3.segments.last.duration, const Duration(hours: 11));

      // 12/4 是未来日期：只有空柱，不补无事项。
      expect(days[3].segments, isEmpty);
      expect(days[3].total, Duration.zero);
    });

    test('includeUncovered：一天被完全覆盖时不产生无事项段', () {
      final days = h.stats.buildBarDays(
        [
          _slice('a1', 'A', 0xff0000,
              startAt: DateTime(2026, 12, 3),
              duration: const Duration(hours: 24)),
        ],
        rangeStart: DateTime(2026, 12, 3),
        rangeEnd: DateTime(2026, 12, 4),
        effectiveEnd: DateTime(2026, 12, 4),
        includeUncovered: true,
      );
      expect(days.single.segments.any((s) => s.isUncovered), isFalse);
    });

    test('includeUncovered：用实际区间求差，未来时段的记录不顶掉凌晨空档', () {
      // 12/3 09:00 一条 1h，已过去终点是 12/3 00:30：
      // 无事项 = 00:00–00:30（30 分钟），那条 09:00 的记录还没发生。
      final days = h.stats.buildBarDays(
        [
          _slice('a1', 'A', 0xff0000,
              startAt: DateTime(2026, 12, 3, 9),
              duration: const Duration(hours: 1)),
        ],
        rangeStart: DateTime(2026, 12, 3),
        rangeEnd: DateTime(2026, 12, 4),
        effectiveEnd: DateTime(2026, 12, 3, 0, 30),
        includeUncovered: true,
      );
      final uncovered =
          days.single.segments.firstWhere((s) => s.isUncovered);
      expect(uncovered.duration, const Duration(minutes: 30));
    });

    test('传入范围边界 → 每一天都产出（含零时长空日）', () {
      final days = h.stats.buildBarDays(
        [
          // 只在 12/3 有一小时
          _slice('a1', 'A', 0,
              startAt: DateTime(2026, 12, 3, 9),
              duration: const Duration(hours: 1)),
        ],
        rangeStart: DateTime(2026, 12, 1),
        rangeEnd: DateTime(2026, 12, 5), // 半开：[12/1, 12/5) = 4 天
      );
      expect(days, hasLength(4), reason: '范围 4 天就要产出 4 根柱');
      expect(days.map((d) => d.day), [
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 2),
        DateTime(2026, 12, 3),
        DateTime(2026, 12, 4),
      ]);
      // 空日的段为空、总量为 0。
      expect(days[0].segments, isEmpty);
      expect(days[0].total, Duration.zero);
      expect(days[1].total, Duration.zero);
      // 有数据的那天正常。
      expect(days[2].total, const Duration(hours: 1));
      expect(days[3].total, Duration.zero);
    });

    test('非零点 rangeEnd → 当天也要补一根柱（含当天部分时段）', () {
      // 自定义区间 12/3 15:00 结束：12/3 当天仍有 00:00–15:00 要统计。
      final days = h.stats.buildBarDays(
        const [],
        rangeStart: DateTime(2026, 12, 3),
        rangeEnd: DateTime(2026, 12, 3, 15),
      );
      expect(days, hasLength(1));
      expect(days.single.day, DateTime(2026, 12, 3));
    });

    test('范围为空时仍返回空（不补天）', () {
      expect(
        h.stats.buildBarDays(
          const [],
          rangeStart: DateTime(2026, 12, 5),
          rangeEnd: DateTime(2026, 12, 5),
        ),
        isEmpty,
      );
    });
  });
}

DateTime _t(int hour, [int minute = 0]) => DateTime(2026, 8, 14, hour, minute);

/// 快速构造切片。
StatsEntrySlice _slice(
  String activityId,
  String activityLabel,
  int activityColor, {
  required Duration duration,
  (String, String, int)? primary, // (id, label, color)
  List<String> ancestors = const [],
  DateTime? startAt,
}) {
  final primaryId = primary?.$1;
  final effectiveAncestors = primaryId == null
      ? ancestors
      : (ancestors.isEmpty ? [primaryId] : ancestors);
  return StatsEntrySlice(
    activityId: activityId,
    activityLabel: activityLabel,
    activityColor: activityColor,
    primaryCategoryId: primaryId,
    primaryCategoryLabel: primary?.$2,
    primaryCategoryColor: primary?.$3,
    categoryAncestorIds: effectiveAncestors,
    startAt: startAt ?? DateTime(2026, 8, 14, 9),
    duration: duration,
  );
}

ActivityCategory _cat(String id, String name, {String? parentId}) {
  return ActivityCategory(
    id: id,
    name: name,
    color: 0xff0f766e,
    updatedAt: DateTime(2026, 8, 14),
    parentId: parentId,
  );
}
