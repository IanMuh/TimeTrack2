import 'dart:io' show stderr;

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../utils/result.dart';
import '../../viewmodels/activity_category.dart';
import '../database/app_database.dart';
import 'repository_mappings.dart';

/// 分类仓储：CRUD + **删除分类事务内递归级联软删**（子孙分类 + 各自 links +
/// 自身 links，返回被删集合供 undo 作一条记录）+ parentId 环检测 +
/// setActivityCategories（稳定 link id）+ LWW。
class CategoryRepository with RepositoryMappings {
  CategoryRepository({
    required this.database,
    Uuid? uuid,
  }) : _uuid = uuid ?? const Uuid();

  final AppDatabase database;
  final Uuid _uuid;

  // ---------------------------------------------------------------------------
  // 查询
  // ---------------------------------------------------------------------------

  /// 全部分类（默认排除已删除；名称升序）。
  Future<AppResult<List<ActivityCategory>>> categories({
    bool includeDeleted = false,
  }) async {
    try {
      final query = database.select(database.activityCategories)
        ..orderBy([(t) => OrderingTerm.asc(t.name)]);
      if (!includeDeleted) {
        query.where((t) => t.deletedAt.isNull());
      }
      final rows = await query.get();
      return AppSuccess(rows.map(categoryFromRow).toList());
    } catch (e) {
      return AppFailure('加载分类失败：$e');
    }
  }

  /// 全部分类关联（默认排除已删除）。
  Future<AppResult<List<ActivityCategoryLink>>> links({
    bool includeDeleted = false,
  }) async {
    try {
      final query = database.select(database.activityCategoryLinks)
        ..orderBy([
          (t) => OrderingTerm.asc(t.activityId),
          (t) => OrderingTerm.desc(t.isPrimary),
          (t) => OrderingTerm.asc(t.sortOrder),
        ]);
      if (!includeDeleted) {
        query.where((t) => t.deletedAt.isNull());
      }
      final rows = await query.get();
      return AppSuccess(rows.map(linkFromRow).toList());
    } catch (e) {
      return AppFailure('加载分类关联失败：$e');
    }
  }

  /// 指定活动的分类关联（primary 在前、sortOrder 升序）。
  Future<AppResult<List<ActivityCategoryLink>>> linksForActivity(
    String activityId, {
    bool includeDeleted = false,
  }) async {
    try {
      final query = database.select(database.activityCategoryLinks)
        ..where((t) => t.activityId.equals(activityId))
        ..orderBy([
          (t) => OrderingTerm.desc(t.isPrimary),
          (t) => OrderingTerm.asc(t.sortOrder),
        ]);
      if (!includeDeleted) {
        query.where((t) => t.deletedAt.isNull());
      }
      final rows = await query.get();
      return AppSuccess(rows.map(linkFromRow).toList());
    } catch (e) {
      return AppFailure('加载活动分类关联失败：$e');
    }
  }

  /// 增量查询分类（云同步拉取用）：`updated_at >= since`（含已删除行）。
  Future<AppResult<List<ActivityCategory>>> categoriesSince(DateTime since) async {
    try {
      final query = database.select(database.activityCategories)
        ..where((t) => t.updatedAt.isBiggerOrEqualValue(utcString(since)))
        ..orderBy([(t) => OrderingTerm.asc(t.updatedAt)]);
      final rows = await query.get();
      return AppSuccess(rows.map(categoryFromRow).toList());
    } catch (e) {
      return AppFailure('增量查询分类失败：$e');
    }
  }

  /// 增量查询分类关联（云同步拉取用）：`updated_at >= since`（含已删除行）。
  Future<AppResult<List<ActivityCategoryLink>>> linksSince(DateTime since) async {
    try {
      final query = database.select(database.activityCategoryLinks)
        ..where((t) => t.updatedAt.isBiggerOrEqualValue(utcString(since)))
        ..orderBy([(t) => OrderingTerm.asc(t.updatedAt)]);
      final rows = await query.get();
      return AppSuccess(rows.map(linkFromRow).toList());
    } catch (e) {
      return AppFailure('增量查询分类关联失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // 写操作
  // ---------------------------------------------------------------------------

  /// 新建分类（可选 parentId；parentId 环检测在落库前完成）。
  Future<AppResult<ActivityCategory>> createCategory({
    required String name,
    required int color,
    String? userId,
    String? parentId,
  }) async {
    try {
      final trimmedParent = _normalizeParentId(parentId);
      if (trimmedParent != null) {
        final parentOk = await _parentExists(trimmedParent);
        if (!parentOk) {
          return AppFailure('父分类不存在：$trimmedParent');
        }
      }
      final trimmedName = name.trim();
      if (trimmedName.isEmpty) {
        return const AppFailure('分类名不能为空');
      }
      final now = DateTime.now();
      final category = ActivityCategory(
        id: _uuid.v4(),
        userId: userId,
        name: trimmedName,
        color: color,
        updatedAt: now,
        parentId: trimmedParent,
      );
      await _upsert(category);
      return AppSuccess(category);
    } catch (e) {
      return AppFailure('新建分类失败：$e');
    }
  }

  /// 更新分类名/色/parentId（含环检测：禁止挂到自身子孙下）。
  Future<AppResult<ActivityCategory>> updateCategory({
    required ActivityCategory category,
    String? name,
    int? color,
    String? parentId,
    bool clearParentId = false,
  }) async {
    try {
      // 更新语义：目标分类必须存在且未删（防陈旧状态把更新静默变成创建/复活）。
      final existing = await _categoryById(category.id);
      if (existing == null || existing.isDeleted) {
        return AppFailure('分类不存在或已删除：${category.id}');
      }
      final newParent = clearParentId ? null : _normalizeParentId(parentId);
      // 环检测：新父分类不能是自身或自身子孙（挂到子孙下形成环）。
      if (newParent != null) {
        final descendants = await _descendantIds(category.id);
        if (descendants.contains(newParent) || newParent == category.id) {
          return AppFailure('不能把分类挂到自身或自身子孙下（会形成环）');
        }
        final parentOk = await _parentExists(newParent);
        if (!parentOk) {
          return AppFailure('父分类不存在：$newParent');
        }
      }
      // 仅显式传入 name 时才 trim+校验；null 表示不改名（保留原值，
      // 避免局部更新 color/parent 时静默改写原名的空白）。
      final trimmedName = name?.trim();
      if (trimmedName != null && trimmedName.isEmpty) {
        return const AppFailure('分类名不能为空');
      }
      // **基于库内最新行构造更新（r 修复）**：基于调用方传入的陈旧 `category`
      // 模型（列表未刷新）会把陈旧 name/color/parentId 原样写回并推进
      // updatedAt（LWW 下覆盖更新的值），且 newParent==null 时环检测/父存在
      // 校验整体被跳过、陈旧 parentId 被静默保留——基于刚查到的 `existing`
      // 构造，未显式传入的字段保持库内最新值。
      final updated = existing.copyWith(
        name: trimmedName ?? existing.name,
        color: color ?? existing.color,
        parentId: newParent,
        clearParentId: clearParentId && newParent == null,
        updatedAt: DateTime.now(),
      );
      await _upsert(updated);
      return AppSuccess(updated);
    } catch (e) {
      return AppFailure('更新分类失败：$e');
    }
  }

  /// 删除分类：事务内递归软删子孙分类 + 各自 links + 自身 links。
  ///
  /// 返回被删集合（分类 + links），供阶段 3 undo 作为**一条**快照记录
  /// （计划风险 #10：删除父分类递归级联必须是单条 undo）。
  Future<AppResult<CategoryDeletion>> deleteCategory(ActivityCategory category) async {
    try {
      final updatedAt = DateTime.now();
      final deletedCategories = <ActivityCategory>[];
      final deletedLinks = <ActivityCategoryLink>[];

      await database.transaction(() async {
        // 1) 查子孙 id 集合（WITH RECURSIVE，单次 SQL）。
        final descendantIds = await _descendantIds(category.id, executor: database);

        // 2) 软删自身 + 全部子孙分类（批量查询减少 N+1）。
        final allIds = {category.id, ...descendantIds};
        final rows = await _categoryRowsByIds(allIds, executor: database);
        for (final row in rows) {
          if (row.deletedAt != null) continue;
          final model = categoryFromRow(row);
          final deleted = model.copyWith(
            deletedAt: updatedAt,
            updatedAt: updatedAt,
          );
          await database.into(database.activityCategories).insertOnConflictUpdate(
                categoryToCompanion(deleted),
              );
          deletedCategories.add(deleted);
        }

        // 3) 软删涉及分类（含自身）的全部 links（批量 IN 查询避免 N+1）。
        final linkRows = await _linkRowsByCategoryIds(allIds, executor: database);
        for (final row in linkRows) {
          if (row.deletedAt != null) continue;
          final model = linkFromRow(row);
          final deleted = model.copyWith(
            deletedAt: updatedAt,
            updatedAt: updatedAt,
          );
          await database.into(database.activityCategoryLinks).insertOnConflictUpdate(
                linkToCompanion(deleted),
              );
          deletedLinks.add(deleted);
        }
      });

      return AppSuccess(CategoryDeletion(
        categories: deletedCategories,
        links: deletedLinks,
      ));
    } catch (e) {
      return AppFailure('删除分类失败：$e');
    }
  }

  /// 设置活动的分类（primary + secondary；稳定 link id 用 uuid v5）。
  ///
  /// 与老项目语义等价：旧 links 中不在目标集合的软删，目标集合缺失的补齐。
  Future<AppResult<List<ActivityCategoryLink>>> setActivityCategories({
    required String activityId,
    String? primaryCategoryId,
    List<String> secondaryCategoryIds = const [],
    String? userId,
  }) async {
    try {
      final updatedAt = DateTime.now();
      final normalizedPrimary = _normalizeParentId(primaryCategoryId);
      // 校验涉及分类存在且未删（防陈旧状态为已删分类建关联）。
      final allCategoryIds = <String>{
        ?normalizedPrimary,
        ...secondaryCategoryIds.whereType<String>(),
      }.map(_normalizeParentId).whereType<String>().toSet();
      for (final id in allCategoryIds) {
        if (!await _parentExists(id)) {
          return AppFailure('分类不存在或已删除：$id');
        }
      }
      final desired = <String, ({bool isPrimary, int sortOrder})>{};
      if (normalizedPrimary != null) {
        desired[normalizedPrimary] = (isPrimary: true, sortOrder: 0);
      }
      var order = 1;
      for (final id in secondaryCategoryIds) {
        final normalized = _normalizeParentId(id);
        if (normalized == null || normalized == normalizedPrimary) continue;
        desired.putIfAbsent(
          normalized,
          () => (isPrimary: false, sortOrder: order++),
        );
      }

      final saved = <ActivityCategoryLink>[];
      await database.transaction(() async {
        final existingRows = await _linkRowsByActivityId(activityId, executor: database);
        final existing = {
          for (final row in existingRows) linkFromRow(row).categoryId: linkFromRow(row),
        };

        for (final entry in desired.entries) {
          final old = existing[entry.key];
          final link = (old ??
                  ActivityCategoryLink(
                    id: _stableLinkId(activityId, entry.key),
                    userId: userId,
                    activityId: activityId,
                    categoryId: entry.key,
                    isPrimary: entry.value.isPrimary,
                    sortOrder: entry.value.sortOrder,
                    updatedAt: updatedAt,
                  ))
              .copyWith(
            userId: userId ?? old?.userId,
            isPrimary: entry.value.isPrimary,
            sortOrder: entry.value.sortOrder,
            updatedAt: updatedAt,
            deletedAt: null,
            clearDeletedAt: old?.isDeleted ?? false,
          );
          await database.into(database.activityCategoryLinks).insertOnConflictUpdate(
                linkToCompanion(link),
              );
          saved.add(link);
        }

        for (final link in existing.values) {
          if (desired.containsKey(link.categoryId) || link.isDeleted) continue;
          final deleted = link.copyWith(
            deletedAt: updatedAt,
            updatedAt: updatedAt,
          );
          await database.into(database.activityCategoryLinks).insertOnConflictUpdate(
                linkToCompanion(deleted),
              );
        }
      });

      saved.sort((a, b) {
        final primaryCompare = (b.isPrimary ? 1 : 0).compareTo(a.isPrimary ? 1 : 0);
        if (primaryCompare != 0) return primaryCompare;
        return a.sortOrder.compareTo(b.sortOrder);
      });
      return AppSuccess(saved);
    } catch (e) {
      return AppFailure('设置活动分类失败：$e');
    }
  }

  /// undo/redo 批量恢复写库（**单事务**，3a 事务化 applier 契约）：
  /// 整条 undo 记录涉及的全部分类与 links 在同一个 drift transaction 内
  /// 恢复（softDelete=false：写回快照并推进 updatedAt）或软删
  /// （softDelete=true：deletedAt = 推进后的 updatedAt）。
  ///
  /// 分类级联删除的恢复（CategoryDeletion.categories+links 一次性复活/重删）
  /// 由此保证原子性，防 undo 半恢复（计划风险 10）。
  Future<AppResult<void>> restoreCategoryStatesForUndo(
    List<({ActivityCategory entry, bool softDelete})> categories,
    List<({ActivityCategoryLink entry, bool softDelete})> links, {
    DateTime? at,
  }) async {
    try {
      final now = at ?? DateTime.now();
      await database.transaction(() async {
        // **恢复顺序：父先子后（r 修复）**。级联删除的 undo 会把整棵子树一起
        // 复活——若按快照原顺序（父在前，通常如此）尚可，但快照顺序无保证，
        // 且子分类的父引用校验要求父已恢复为未删态。按 parentId 深度排序，
        // 保证"父在子之前"写入。
        final ordered = _orderParentsFirst(categories);
        for (final op in ordered) {
          // **事务内行存在校验（模块门禁 high 处置）**：validate（外部预检
          // 已确认当前态 == expected）与事务之间窗口极小（异步交错），此处
          // 二次校验"恢复目标行仍存在"（防 validate 后行被物理删除导致写
          // 入孤儿行）；软删态断言归 validate（不同 op 的 expected 态各异——
          // 删除 undo 当前软删、修改 undo 当前存活——统一断言会误拒）。
          // 并发字段改动窗口由覆盖写推进 updatedAt 的 LWW 语义兜底。
          // **softDelete 分支同样校验（r 修复）**：validate 后行被物理删除时，
          // 无校验的 insertOnConflictUpdate 会退化为 INSERT 把物理删除的行
          // "复活"成软删僵尸行——行已不存在则跳过（物理删除即终态，无需再
          // 落软删墓碑）。
          final current = await _categoryRowById(op.entry.id,
              executor: database);
          if (current == null) {
            if (op.softDelete) continue; // 行已物理删除：终态，无需软删
            throw StateError('分类已被物理删除，无法恢复');
          }
          final target = op.softDelete
              ? op.entry.copyWith(deletedAt: now, updatedAt: now)
              : op.entry.copyWith(
                  deletedAt: null,
                  clearDeletedAt: true,
                  updatedAt: now,
                );
          // **父引用/环校验（r 修复）**：create/update 有父存在与环检测，但
          // 恢复路径此前没有。撤销"把 A 从 B 下移到顶级"后再把 B 挂到 A 下，
          // 恢复会把 A.parentId 写回 B 形成 A↔B 环——childrenByParent/
          // descendantsOf 被污染（树遍历可能死循环），categoryPaths 也变成
          // 不完整路径。仅在真正写回父引用时校验（softDelete 分支不改 parentId）。
          if (!op.softDelete && target.parentId != null) {
            final parent = await _categoryRowById(
              target.parentId!,
              executor: database,
            );
            if (parent == null || parent.deletedAt != null) {
              // 与 create/update 的父缺失语义一致：显式拒绝而非写入悬挂引用
              //（悬挂父会让该节点在 UI 树中直接"消失"）。
              throw StateError('父分类不存在或已删除，无法恢复子分类层级');
            }
            final descendants = await _descendantIds(
              target.id,
              executor: database,
            );
            if (descendants.contains(target.parentId)) {
              throw StateError('恢复分类层级会形成环，已拒绝');
            }
          }
          await database.into(database.activityCategories).insertOnConflictUpdate(
                categoryToCompanion(target),
              );
        }
        for (final op in links) {
          final query = database.select(database.activityCategoryLinks)
            ..where((t) => t.id.equals(op.entry.id));
          final current = await query.getSingleOrNull();
          if (current == null) {
            if (op.softDelete) continue; // 行已物理删除：终态，无需软删
            throw StateError('分类关联已被物理删除，无法恢复');
          }
          final target = op.softDelete
              ? op.entry.copyWith(deletedAt: now, updatedAt: now)
              : op.entry.copyWith(
                  deletedAt: null,
                  clearDeletedAt: true,
                  updatedAt: now,
                );
          await database.into(database.activityCategoryLinks).insertOnConflictUpdate(
                linkToCompanion(target),
              );
        }
      });
      return const AppSuccess(null);
    } catch (e) {
      return AppFailure('恢复分类状态失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // 同步（LWW 整行替换）
  // ---------------------------------------------------------------------------

  /// LWW upsert 分类（删除永远赢：deleted_at 随 updated_at 一起 LWW）。
  ///
  /// 同步落库前做父分类校验：避免远端数据把 parentId 指向本地子孙形成环
  /// （`_descendantIds` 递归会因此无法终止，delete/update 全部失败）。
  Future<AppResult<void>> replaceCategoryIfRemoteNewer(ActivityCategory remote) async {
    try {
      final local = await _categoryById(remote.id);
      if (local == null || local.updatedAt.isBefore(remote.updatedAt)) {
        final parentId = remote.parentId;
        // 远端已删除时跳过父校验：删除永远赢——父缺失/已删不应阻塞删除落地
        //（否则远端删除残留本地，违背 LWW 语义）。
        if (parentId != null && !remote.isDeleted) {
          final descendants = await _descendantIds(remote.id);
          if (descendants.contains(parentId) || parentId == remote.id) {
            return const AppFailure('同步分类失败：parentId 指向自身或子孙（环）');
          }
          if (!await _parentExists(parentId)) {
            return const AppFailure('同步分类失败：父分类不存在');
          }
        }
        await _upsert(remote);
      }
      return const AppSuccess(null);
    } catch (e) {
      return AppFailure('同步分类失败：$e');
    }
  }

  /// LWW upsert 分类关联。
  Future<AppResult<void>> replaceLinkIfRemoteNewer(ActivityCategoryLink remote) async {
    try {
      final local = await _linkById(remote.id);
      if (local == null || local.updatedAt.isBefore(remote.updatedAt)) {
        await database.into(database.activityCategoryLinks).insertOnConflictUpdate(
              linkToCompanion(remote),
            );
      }
      return const AppSuccess(null);
    } catch (e) {
      return AppFailure('同步分类关联失败：$e');
    }
  }

  // ---------------------------------------------------------------------------
  // 内部工具
  // ---------------------------------------------------------------------------

  /// 按 parentId 依赖把分类操作排序为"父先子后"（拓扑序）。
  ///
  /// 级联删除 undo 需要一次性复活整棵子树：子分类的父引用校验要求父先恢复
  /// 为未删态，因此不能沿用快照顺序。用 Kahn 算法；环/悬空父（不在本批内）
  /// 的元素保持原相对顺序追加在末尾（它们由后续父引用校验显式拒绝或跳过）。
  static List<({ActivityCategory entry, bool softDelete})> _orderParentsFirst(
    List<({ActivityCategory entry, bool softDelete})> ops,
  ) {
    final byId = {for (final op in ops) op.entry.id: op};
    final result = <({ActivityCategory entry, bool softDelete})>[];
    final emitted = <String>{};
    // 多轮扫描：每轮把父已就绪（或父不在本批）的项输出；无进展则剩余成环。
    while (result.length < ops.length) {
      var progressed = false;
      for (final op in ops) {
        if (emitted.contains(op.entry.id)) continue;
        final parentId = op.entry.parentId;
        // 父不在本批（悬空/已物理删）也直接输出——由父引用校验拒绝。
        if (parentId == null ||
            !byId.containsKey(parentId) ||
            emitted.contains(parentId)) {
          result.add(op);
          emitted.add(op.entry.id);
          progressed = true;
        }
      }
      if (!progressed) {
        // 剩余项构成环：按原顺序追加（父引用校验会拒绝并回滚）。
        for (final op in ops) {
          if (!emitted.contains(op.entry.id)) {
            result.add(op);
            emitted.add(op.entry.id);
          }
        }
      }
    }
    return result;
  }

  /// 子孙 id 集合（WITH RECURSIVE；不含自身）。可传 executor 供事务内使用。
  Future<Set<String>> _descendantIds(
    String parentId, {
    AppDatabase? executor,
  }) async {
    final target = executor ?? database;
    final result = await target.customSelect(
      '''
      WITH RECURSIVE descendants(id) AS (
        SELECT id FROM activity_categories WHERE parent_id = ?1
        UNION
        SELECT c.id FROM activity_categories c
        JOIN descendants d ON c.parent_id = d.id
      )
      SELECT id FROM descendants
      ''',
      variables: [Variable(parentId)],
    ).get();
    return result.map((row) => row.read<String>('id')).toSet();
  }

  /// 父分类是否存在（未删）。
  Future<bool> _parentExists(String parentId) async {
    final row = await _categoryRowById(parentId);
    return row != null && row.deletedAt == null;
  }

  /// 批量按 id 查询分类行（递归软删用，避免 N+1）。
  Future<List<ActivityCategoryRow>> _categoryRowsByIds(
    Set<String> ids, {
    required AppDatabase executor,
  }) async {
    if (ids.isEmpty) return const [];
    final query = executor.select(executor.activityCategories)
      ..where((t) => t.id.isIn(ids));
    return query.get();
  }

  Future<ActivityCategoryRow?> _categoryRowById(
    String id, {
    AppDatabase? executor,
  }) async {
    final target = executor ?? database;
    final query = target.select(database.activityCategories)
      ..where((t) => t.id.equals(id));
    return query.getSingleOrNull();
  }

  Future<ActivityCategory?> _categoryById(String id) async {
    final row = await _categoryRowById(id);
    return row == null ? null : categoryFromRow(row);
  }

  /// 按 id 查询分类（**含软删行**）：undo 冲突校验/恢复快照采集用。
  ///
  /// 复用 [_categoryById]（本就不过滤软删行）；查询异常记录 stderr 后返回
  /// null（与 [CategoryChangeApplier.validate] 的"行不存在"语义一致——
  /// 但真实错误被日志暴露，不静默掩盖）。
  Future<ActivityCategory?> categoryByIdIncludingDeleted(String id) async {
    try {
      return await _categoryById(id);
    } catch (e) {
      try {
        stderr.writeln('[category] 查询分类失败：$e');
      } catch (_) {
        // 日志写入失败不影响结论。
      }
      return null;
    }
  }

  /// 按 id 查询链接（**含软删行**）：undo 冲突校验/恢复快照采集用。
  Future<ActivityCategoryLink?> linkByIdIncludingDeleted(String id) async {
    try {
      return await _linkById(id);
    } catch (e) {
      try {
        stderr.writeln('[category] 查询链接失败：$e');
      } catch (_) {
        // 日志写入失败不影响结论。
      }
      return null;
    }
  }

  /// 批量按分类 id 查 links（递归软删用，避免 N+1）。
  Future<List<ActivityCategoryLinkRow>> _linkRowsByCategoryIds(
    Set<String> categoryIds, {
    required AppDatabase executor,
  }) async {
    if (categoryIds.isEmpty) return const [];
    final query = executor.select(executor.activityCategoryLinks)
      ..where((t) => t.categoryId.isIn(categoryIds));
    return query.get();
  }

  Future<List<ActivityCategoryLinkRow>> _linkRowsByActivityId(
    String activityId, {
    required AppDatabase executor,
  }) async {
    final query = executor.select(database.activityCategoryLinks)
      ..where((t) => t.activityId.equals(activityId));
    return query.get();
  }

  Future<ActivityCategoryLink?> _linkById(String id) async {
    final query = database.select(database.activityCategoryLinks)
      ..where((t) => t.id.equals(id));
    final row = await query.getSingleOrNull();
    return row == null ? null : linkFromRow(row);
  }

  Future<void> _upsert(ActivityCategory category) {
    return database.into(database.activityCategories).insertOnConflictUpdate(
          categoryToCompanion(category),
        );
  }

  /// 稳定 link id：activityId + categoryId 的 uuid v5。
  String _stableLinkId(String activityId, String categoryId) {
    return _uuid.v5(
      Namespace.url.value,
      'timetrack:activity-category-link:$activityId:$categoryId',
    );
  }

  /// parentId 归一化：空白 → null。
  String? _normalizeParentId(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }
}

/// 分类删除结果：被软删的分类 + links（供 undo 单条快照）。
class CategoryDeletion {
  const CategoryDeletion({
    required this.categories,
    required this.links,
  });

  final List<ActivityCategory> categories;
  final List<ActivityCategoryLink> links;

  bool get isEmpty => categories.isEmpty && links.isEmpty;
}
