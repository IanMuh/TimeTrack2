import 'package:flutter_test/flutter_test.dart';
import 'package:timetrack2/viewmodels/selection_tree.dart';
import 'package:timetrack2/viewmodels/stats/stats_models.dart';
import 'package:timetrack2/viewmodels/stats/stats_snapshot.dart';

void main() {
  group('StatsEntrySlice', () {
    test('startAt 参与值相等（起点不同则不等）', () {
      final base = _slice(const Duration(minutes: 30));
      final later = _slice(const Duration(minutes: 30),
          startAt: DateTime(2026, 8, 14, 10));
      expect(base == later, isFalse);
      final same = _slice(const Duration(minutes: 30));
      expect(base, same);
      expect(base.hashCode, same.hashCode);
    });

    test('rootCategoryId：有主分类取祖先链首元素，无主分类为 null', () {
      expect(_slice(Duration.zero).rootCategoryId, isNull);
      expect(
        _slice(
          Duration.zero,
          primaryCategoryId: 'c1',
          primaryCategoryLabel: '工作',
          primaryCategoryColor: 0xff000000,
          categoryAncestorIds: const ['root', 'c1'],
        ).rootCategoryId,
        'root',
      );
    });

    test('负时长：debug 下触发断言快速失败（release 下归一化为 0 兜底）', () {
      expect(
        () => _slice(const Duration(minutes: -5)),
        throwsA(isA<AssertionError>()),
      );
    });

    test('normalizeNonNegativeDuration：release 兜底逻辑可独立验证', () {
      expect(normalizeNonNegativeDuration(const Duration(minutes: -5)),
          Duration.zero);
      expect(normalizeNonNegativeDuration(Duration.zero), Duration.zero);
      expect(normalizeNonNegativeDuration(const Duration(minutes: 5)),
          const Duration(minutes: 5));
    });

    test('集合不可变视图：外部集合修改不影响实例', () {
      final linked = <String>{'c1'};
      final slice = StatsEntrySlice(
        activityId: 'a1',
        activityLabel: '工作',
        activityColor: 0xff2563eb,
        primaryCategoryId: null,
        primaryCategoryLabel: null,
        primaryCategoryColor: null,
        linkedCategoryIds: linked,
        startAt: DateTime(2026, 8, 14, 9),
        duration: Duration.zero,
      );
      linked.add('c2');
      expect(slice.linkedCategoryIds, {'c1'});
      expect(() => slice.linkedCategoryIds.add('x'), throwsUnsupportedError);

      final ancestors = <String>['root', 'c1'];
      final withCategory = StatsEntrySlice(
        activityId: 'a1',
        activityLabel: '工作',
        activityColor: 0xff2563eb,
        primaryCategoryId: 'c1',
        primaryCategoryLabel: '项目A',
        primaryCategoryColor: 0xff0f766e,
        categoryAncestorIds: ancestors,
        startAt: DateTime(2026, 8, 14, 9),
        duration: Duration.zero,
      );
      ancestors.add('x');
      expect(withCategory.categoryAncestorIds, ['root', 'c1']);
      expect(
          () => withCategory.categoryAncestorIds.add('y'), throwsUnsupportedError);
    });
  });

  group('StatsEntrySlice 进阶', () {
    test('primaryCategory 三件套一致性：id/label/color 同时存在或同时为 null', () {
      expect(
        () => StatsEntrySlice(
          activityId: 'a1',
          activityLabel: '工作',
          activityColor: 0,
          primaryCategoryId: 'c1',
          primaryCategoryLabel: null,
          primaryCategoryColor: 0,
          startAt: DateTime(2026, 8, 14, 9),
          duration: Duration.zero,
        ),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => _slice(Duration.zero,
            primaryCategoryId: 'c1',
            primaryCategoryLabel: '工作',
            primaryCategoryColor: 0xff000000,
            categoryAncestorIds: ['root', 'c1']),
        returnsNormally,
      );
      expect(
        () => _slice(Duration.zero,
            primaryCategoryId: 'c1',
            primaryCategoryLabel: '工作',
            primaryCategoryColor: 0xff000000,
            categoryAncestorIds: const []),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => _slice(Duration.zero, categoryAncestorIds: const ['root']),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => _slice(Duration.zero,
            primaryCategoryId: 'c1',
            primaryCategoryLabel: '工作',
            primaryCategoryColor: 0xff000000,
            categoryAncestorIds: const ['root']),
        throwsA(isA<AssertionError>()),
      );
    });

    test('值相等：同字段切片相等、异字段不等', () {
      final a = StatsEntrySlice(
        activityId: 'a1',
        activityLabel: '工作',
        activityColor: 0xff2563eb,
        primaryCategoryId: 'c1',
        primaryCategoryLabel: '项目A',
        primaryCategoryColor: 0xff0f766e,
        linkedCategoryIds: {'c1'},
        categoryAncestorIds: ['root', 'c1'],
        startAt: DateTime(2026, 8, 14, 9),
        duration: const Duration(minutes: 30),
      );
      final a2 = StatsEntrySlice(
        activityId: 'a1',
        activityLabel: '工作',
        activityColor: 0xff2563eb,
        primaryCategoryId: 'c1',
        primaryCategoryLabel: '项目A',
        primaryCategoryColor: 0xff0f766e,
        linkedCategoryIds: {'c1'},
        categoryAncestorIds: ['root', 'c1'],
        startAt: DateTime(2026, 8, 14, 9),
        duration: const Duration(minutes: 30),
      );
      expect(a, a2);
      expect(a.hashCode, a2.hashCode);

      // 多元素 linkedCategoryIds 顺序无关
      final multi1 = StatsEntrySlice(
        activityId: 'a1',
        activityLabel: '工作',
        activityColor: 0xff2563eb,
        primaryCategoryId: null,
        primaryCategoryLabel: null,
        primaryCategoryColor: null,
        linkedCategoryIds: {'c1', 'c2', 'c3'},
        startAt: DateTime(2026, 8, 14, 9),
        duration: Duration.zero,
      );
      final multi2 = StatsEntrySlice(
        activityId: 'a1',
        activityLabel: '工作',
        activityColor: 0xff2563eb,
        primaryCategoryId: null,
        primaryCategoryLabel: null,
        primaryCategoryColor: null,
        linkedCategoryIds: {'c3', 'c1', 'c2'},
        startAt: DateTime(2026, 8, 14, 9),
        duration: Duration.zero,
      );
      expect(multi1 == multi2, isTrue, reason: 'Set 顺序无关');
      expect(multi1.hashCode, multi2.hashCode);
    });
  });

  group('StatsGroupRow', () {
    test('copyWith 保留未变字段', () {
      final row = StatsGroupRow(
        id: 'cat:c1',
        label: '工作',
        totalDuration: const Duration(minutes: 90),
        count: 3,
        color: 0xff2563eb,
      );
      final updated = row.copyWith(totalDuration: const Duration(hours: 2));
      expect(updated.id, 'cat:c1');
      expect(updated.label, '工作');
      expect(updated.totalDuration, const Duration(hours: 2));
      expect(updated.count, 3);
      expect(updated.color, 0xff2563eb);
    });

    test('等值语义：全部展示字段参与判等（数值变化必须反映在 ==）', () {
      final row = StatsGroupRow(
        id: 'cat:c1',
        label: '工作',
        totalDuration: const Duration(minutes: 30),
        count: 2,
        color: 0xff2563eb,
      );
      // **字段变化必须不等（r 修复）**：原先只比 id，导致 totalDuration 变化时
      // provider 的相等性去重与 select 优化漏掉真实更新（UI 不刷新）。
      expect(
        row ==
            StatsGroupRow(
              id: 'cat:c1',
              label: '工作',
              totalDuration: const Duration(hours: 5), // 只有时长变
              count: 2,
              color: 0xff2563eb,
            ),
        isFalse,
        reason: '同一 id 但时长变化必须判不等',
      );
      // id 不同 → 不等。
      expect(
        row ==
            StatsGroupRow(
              id: 'cat:c2',
              label: '工作',
              totalDuration: const Duration(minutes: 30),
              count: 2,
              color: 0xff2563eb,
            ),
        isFalse,
      );
      // 全字段相同 → 相等。
      expect(
        row ==
            StatsGroupRow(
              id: 'cat:c1',
              label: '工作',
              totalDuration: const Duration(minutes: 30),
              count: 2,
              color: 0xff2563eb,
            ),
        isTrue,
      );
    });
  });

  group('SelectionNode / 键约定', () {
    test('键格式稳定：cat: / act: / unassigned', () {
      expect(selectionCategoryKey('c1'), 'cat:c1');
      expect(selectionActivityKey('a1'), 'act:a1');
      expect(selectionUnassignedKey, 'unassigned');
      // act 键不会误判为分类键。
      expect(selectionActivityKey('c1').startsWith('cat:'), isFalse);
    });

    test('plus 累加时长且保留其余字段', () {
      const node = SelectionNode(
        key: 'act:a1',
        label: '写代码',
        color: 0xff0000,
        duration: Duration(minutes: 10),
        activityId: 'a1',
      );
      final sum = node.plus(const Duration(minutes: 5));
      expect(sum.duration, const Duration(minutes: 15));
      expect(sum.key, 'act:a1');
      expect(sum.label, '写代码');
      expect(sum.color, 0xff0000);
      expect(sum.activityId, 'a1');
    });
  });
  group('StatsSnapshot 值语义（嵌套列表 / Set 顺序无关）', () {
    StatsBarSegment seg(int minutes) => StatsBarSegment(
          label: 'A',
          color: 1,
          duration: Duration(minutes: minutes),
        );
    StatsSnapshot snap({
      Duration total = const Duration(minutes: 10),
      List<StatsBarSegment>? segs,
      Set<String>? selected,
      bool running = false,
    }) =>
        StatsSnapshot(
          start: DateTime(2026, 12, 1),
          end: DateTime(2026, 12, 2),
          rows: const [],
          barDays: [
            StatsBarDay(
              day: DateTime(2026, 12, 1),
              segments: segs ?? [seg(10)],
              total: const Duration(minutes: 10),
            ),
          ],
          totalDuration: total,
          containsRunningEntry: running,
          selectedNodes: selected ?? const {'a'},
        );

    test('全字段相同 → 相等且 hashCode 相等', () {
      expect(snap(), snap());
      expect(snap().hashCode, snap().hashCode);
    });

    test('totalDuration / running / 嵌套 segments 变化 → 不等', () {
      final base = snap();
      expect(base == snap(total: const Duration(minutes: 11)), isFalse);
      expect(base == snap(running: true), isFalse);
      expect(base == snap(segs: [seg(99)]), isFalse,
          reason: '嵌套 segments 变化必须反映为快照不等');
    });

    test('selectedNodes 顺序无关、内容不同则不等', () {
      expect(
        snap(selected: const {'a', 'b'}) == snap(selected: const {'b', 'a'}),
        isTrue,
        reason: 'Set 语义：顺序不参与比较',
      );
      expect(snap(selected: const {'a', 'b'}) == snap(selected: const {'a'}),
          isFalse);
    });
  });
}

StatsEntrySlice _slice(
  Duration duration, {
  String? primaryCategoryId,
  String? primaryCategoryLabel,
  int? primaryCategoryColor,
  List<String>? categoryAncestorIds,
  DateTime? startAt,
}) {
  return StatsEntrySlice(
    activityId: 'a1',
    activityLabel: '工作',
    activityColor: 0xff2563eb,
    primaryCategoryId: primaryCategoryId,
    primaryCategoryLabel: primaryCategoryLabel,
    primaryCategoryColor: primaryCategoryColor,
    categoryAncestorIds: categoryAncestorIds ??
        (primaryCategoryId == null ? const [] : const ['root', 'c1']),
    startAt: startAt ?? DateTime(2026, 8, 14, 9),
    duration: duration,
  );
}
