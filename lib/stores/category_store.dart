/// 分类树 store（模块 3b）：层级分类的单一写路径 + 树缓存。
///
/// 职责：
/// - **写路径**：create/update/delete（递归级联软删子孙及 links）/
///   setActivityCategories 全部经仓储；
/// - **undo 包装**：删除分类的 [CategoryDeletion]（categories+links）整体
///   作为**一条** undo 记录（不变式 6——防 undo 半恢复，计划风险 10）；
/// - **dataRevision**：每次分类/link 变更成功递增（不变式 9，老项目已知坑：
///   分类改完统计不刷新）；
/// - **树缓存**：childrenByParent / descendantsOf / 祖先链 内存索引，写后
///   重建（分类数据量小，重建成本低；同步导入/undo 恢复经 dataRevision
///   监听触发的 [reload] 重建）。
///
/// undo 语义（与 TimerStore 一致：快照权威、updatedAt 推进参与同步）：
/// - 新建分类：undo 软删该分类，redo 恢复；
/// - 删除分类（级联）：undo 复活全部被删分类+links，redo 重软删；
/// - 修改分类：undo 写回旧快照，redo 写回新快照（分类级联 undo 记录的
///   CategoryDeletion 由仓储单事务原子恢复）。
library;

import 'dart:io' show stderr;

import '../data/repositories/category_repository.dart';
import '../utils/result.dart';
import '../viewmodels/activity_category.dart';
import 'data_revision.dart';
import 'undo_store.dart';

/// 一次分类/链接恢复的复合操作（3a 契约：一条 undo 记录一个 change）。
class CategoryStateChange {
  const CategoryStateChange({
    required this.categories,
    required this.links,
  });

  /// 每项 entry 为**恢复目标状态**；softDelete=false 写该状态（推进
  /// updatedAt），true 软删该行。
  final List<({ActivityCategory entry, bool softDelete})> categories;
  final List<({ActivityCategoryLink entry, bool softDelete})> links;
}

/// 分类/链接恢复写库契约（3a [UndoApplier] 实现）。
class CategoryChangeApplier implements UndoApplier {
  CategoryChangeApplier(this._categories);

  final CategoryRepository _categories;

  /// 冲突预检（不写库）：按 [expected] 校验当前库状态——softDelete=false
  ///（预期当前未删）行必须存在且未删；softDelete=true（预期当前软删）行
  /// 必须存在且已删。任一不符 = 恢复前状态被并发改动，拒绝恢复。
  ///
  /// **字段级覆盖说明**：undo 是快照权威语义——恢复写库会用旧快照覆盖操作
  /// 时之后的并发字段修改（推进 updatedAt 后作为最新在下次同步胜出），这是
  /// undo 的预期行为（用户主动撤销），非缺陷；但"复活已软删行"是真正的
  /// TOCTOU 窗口（validate 后行被软删），由 apply 事务内的二次校验关闭
  ///（见 [restoreCategoryStatesForUndo]）。
  @override
  Future<AppResult<void>> validate(Object? expected) async {
    if (expected case CategoryStateChange change) {
      for (final op in change.categories) {
        final current = await _categories.categoryByIdIncludingDeleted(
          op.entry.id,
        );
        if (op.softDelete) {
          if (current == null || !current.isDeleted) {
            return const AppFailure('分类当前未处于软删态，无法撤销');
          }
        } else {
          if (current == null) return const AppFailure('分类已被删除，无法恢复');
          if (current.isDeleted) {
            return const AppFailure('分类当前已软删，无法恢复');
          }
        }
      }
      for (final op in change.links) {
        final current = await _categories.linkByIdIncludingDeleted(op.entry.id);
        if (op.softDelete) {
          if (current == null || !current.isDeleted) {
            return const AppFailure('分类关联当前未处于软删态，无法撤销');
          }
        } else {
          if (current == null) {
            return const AppFailure('分类关联已被删除，无法恢复');
          }
          if (current.isDeleted) {
            return const AppFailure('分类关联当前已软删，无法恢复');
          }
        }
      }
      return const AppSuccess(null);
    }
    return const AppFailure('未知恢复目标类型');
  }

  @override
  Future<AppResult<void>> apply(Object? target) async {
    if (target case CategoryStateChange change) {
      final result = await _categories.restoreCategoryStatesForUndo(
        change.categories,
        change.links,
      );
      if (result.isSuccess) {
        onApplied?.call();
      }
      return result;
    }
    return const AppFailure('未知恢复目标类型');
  }

  /// 恢复写库成功后的回调（store 注入：bump dataRevision + reload 树缓存）。
  void Function()? onApplied;
}

/// 分类树 store。
class CategoryStore {
  CategoryStore({
    required this.categories,
    required this.undo,
    required this.dataRevision,
  }) : _applier = CategoryChangeApplier(categories) {
    _applier.onApplied = () {
      if (_disposed) return;
      // bump 会同步触发 _reloadOnDataChange → reload（去重：不再显式调用，
      // 防每轮写/undo 两轮 reload 共 4 条查询——模块门禁 medium）。
      dataRevision.bump();
    };
    // 订阅 dataRevision：其他 store（Timer/Settings）与未来同步导入/undo
    // 恢复 bump 时统一重建树缓存（不变式 9——防"分类改完统计/选择器不刷新"
    // 的历史问题）。_reloadSeq 序号守卫天然去重并发 reload。
    dataRevision.addChangeListener(_reloadOnDataChange);
  }

  final CategoryRepository categories;
  final UndoStore undo;
  final DataRevision dataRevision;

  final CategoryChangeApplier _applier;

  /// 树缓存重建/加载失败后的通知（由 `categoryChangeProvider` 挂载）。
  void Function()? onChanged;

  bool _disposed = false;
  bool _loadFailed = false; // reload 失败标志（缓存保持旧值，UI 提示用）

  void _reloadOnDataChange() {
    if (_disposed) return;
    reload();
  }

  /// reload 序号守卫：dataRevision 监听/bump 以 fire-and-forget 触发 reload，
  /// 连续写/undo/redo 时并发 reload 可能乱序完成——仅应用最新一次启动的结果
  ///（防旧数据覆盖新缓存）。
  int _reloadSeq = 0;

  /// 全量未删分类（缓存；写后/数据变更后 [reload] 重建）。
  List<ActivityCategory> _all = const [];
  List<ActivityCategoryLink> _links = const [];

  /// 分类 id → 直属子分类列表（顶层分类 key = null）。
  Map<String?, List<ActivityCategory>> get childrenByParent =>
      _childrenByParent;
  Map<String?, List<ActivityCategory>> _childrenByParent = const {};

  /// 分类 id → 全部子孙（含自身）id。
  Map<String, Set<String>> get descendantsOf => _descendantsOf;
  Map<String, Set<String>> _descendantsOf = const {};

  /// 分类 id → 祖先链 id（根 → 父，不含自身）。
  Map<String, List<String>> get ancestorChains => _ancestorChains;
  Map<String, List<String>> _ancestorChains = const {};

  /// 分类 id → **完整路径名**（根 → 自身，含自身，` / ` 连接）。
  ///
  /// 与 [ancestorChains] 的区别：那个是 **id 链且不含自身**，供树遍历/根
  /// 回溯用；这个是**直接可展示的文案**。UI 拼路径一律用它——拿
  /// [ancestorChains] 直接 `join(' / ')` 会把 UUID 当名字渲染到界面上。
  /// 路径里悬空的父（已删/不存在）跳过，不影响自身名。
  Map<String, String> get categoryPaths => _categoryPaths;
  Map<String, String> _categoryPaths = const {};

  /// 分类 id → 完整路径名链（根 → 自身，含自身）；[categoryPaths] 的
  /// 列表形态，供需要逐段处理的 UI（如选择器深链扁平展示）使用。
  Map<String, List<String>> get categoryNameChains => _categoryNameChains;
  Map<String, List<String>> _categoryNameChains = const {};

  /// 全量未删分类（缓存视图；赋值时不可变，getter 零拷贝）。
  List<ActivityCategory> get all => _all;

  /// 全量未删链接（缓存视图；赋值时不可变，getter 零拷贝）。
  List<ActivityCategoryLink> get links => _links;

  /// 加载分类/链接并重建树索引（启动、数据变更后调用）。
  ///
  /// **异常兜底（r 修复）**：由 dataRevision 监听器以 fire-and-forget 触发——
  /// 仓储若未按契约返回 AppFailure 而是直接抛（mock/未来重构）、或
  /// `_rebuildIndexes`/`notifyListeners` 内部抛错，会成为未处理的异步异常
  ///（listener 调用链无 try/catch）——整体包 try/catch，失败置位不崩溃。
  Future<void> reload() async {
    if (_disposed) return; // dispose 后静默跳过（防 async 恢复执行崩溃）
    final seq = ++_reloadSeq;
    try {
      final categoriesResult = await categories.categories();
      if (categoriesResult case AppFailure<List<ActivityCategory>> _) {
        if (_disposed || seq != _reloadSeq) return;
        // 失败置位供 UI 提示（缓存保持旧值）——防"写成功但缓存静默陈旧"。
        _loadFailed = true;
        onChanged?.call();
        return;
      }
      if (_disposed || seq != _reloadSeq) return; // await 期间 dispose/更新的 reload
      final linksResult = await categories.links();
      if (linksResult case AppFailure<List<ActivityCategoryLink>> _) {
        if (_disposed || seq != _reloadSeq) return;
        _loadFailed = true;
        onChanged?.call();
        return;
      }
      if (_disposed || seq != _reloadSeq) return;
      _all = List<ActivityCategory>.unmodifiable(categoriesResult.requireValue());
      _links = List<ActivityCategoryLink>.unmodifiable(linksResult.requireValue());
      _loadFailed = false;
      _rebuildIndexes();
      onChanged?.call();
    } catch (e, st) {
      // 契约外异常（仓储直接抛错等）：不崩溃、不静默——置失败位供 UI 提示，
      // stderr 记录便于排障。
      if (_disposed) return;
      // ignore: avoid_print
      stderr.writeln('[category] reload 未预期异常：$e\n$st');
      _loadFailed = true;
      onChanged?.call();
    }
  }

  /// 最近一次分类/链接加载失败（缓存保持旧值；UI 提示用）。
  bool get loadFailed => _loadFailed;

  /// 分类 id → 分类模型（缓存 map，UI 查询用）。
  Map<String, ActivityCategory> get categoryById => _categoryById;
  Map<String, ActivityCategory> _categoryById = const {};

  void _rebuildIndexes() {
    _categoryById = Map.unmodifiable({for (final c in _all) c.id: c});
    // children 的 key 为 parentId（顶层分类 = null）。
    final children = <String?, List<ActivityCategory>>{};
    final ancestors = <String, List<String>>{};
    for (final category in _all) {
      final parentId = category.parentId;
      children.putIfAbsent(parentId, () => []).add(category);
      if (parentId == null) {
        ancestors[category.id] = const [];
      } else {
        final chain = <String>[];
        String? current = parentId;
        final visited = <String>{};
        while (current != null &&
            _categoryById.containsKey(current) &&
            visited.add(current)) {
          chain.insert(0, current);
          current = _categoryById[current]!.parentId;
        }
        ancestors[category.id] = chain;
      }
    }
    // 确定性排序：children 按 name。
    for (final list in children.values) {
      list.sort((a, b) => a.name.compareTo(b.name));
    }
    // 两段式构造不可变索引（显式类型标注，规避 map literal + for 元素的
    // 值类型推断在部分运行时的 cast 问题）。
    final immutableChildren = <String?, List<ActivityCategory>>{};
    for (final entry in children.entries) {
      immutableChildren[entry.key] = List<ActivityCategory>.unmodifiable(entry.value);
    }
    _childrenByParent = Map.unmodifiable(immutableChildren);
    final immutableAncestors = <String, List<String>>{};
    for (final entry in ancestors.entries) {
      immutableAncestors[entry.key] = List<String>.unmodifiable(entry.value);
    }
    _ancestorChains = Map.unmodifiable(immutableAncestors);
    // 展示用完整路径（根 → 自身，含自身）：由 id 链映射名字得到，悬空父跳过。
    final paths = <String, String>{};
    final nameChains = <String, List<String>>{};
    for (final category in _all) {
      // ancestors 构建时已用 `_categoryById.containsKey` 截断，链里不可能出现
      // 悬空 id；这里直接映射即可（不需要再判空）。
      final names = <String>[
        for (final id in ancestors[category.id] ?? const <String>[])
          _categoryById[id]!.name,
        category.name,
      ];
      paths[category.id] = names.join(' / ');
      nameChains[category.id] = List<String>.unmodifiable(names);
    }
    _categoryPaths = Map.unmodifiable(paths);
    _categoryNameChains = Map.unmodifiable(nameChains);
    _descendantsOf = _buildDescendants();
  }

  Map<String, Set<String>> _buildDescendants() {
    final result = <String, Set<String>>{};
    // 自底向上：先收集直接子集，再逐层合并。
    for (final category in _all) {
      result[category.id] = {category.id};
    }
    bool changed = true;
    while (changed) {
      changed = false;
      for (final category in _all) {
        final parentId = category.parentId;
        if (parentId == null || !result.containsKey(parentId)) continue;
        final parentSet = result[parentId]!;
        final childSet = result[category.id]!;
        final before = parentSet.length;
        parentSet.addAll(childSet);
        if (parentSet.length != before) changed = true;
      }
    }
    final immutableDescendants = <String, Set<String>>{};
    for (final entry in result.entries) {
      immutableDescendants[entry.key] = Set<String>.unmodifiable(entry.value);
    }
    return Map.unmodifiable(immutableDescendants);
  }

  // ---------------------------------------------------------------------------
  // 写路径
  // ---------------------------------------------------------------------------

  /// 新建分类（可带 [parentId]）。
  Future<AppResult<ActivityCategory>> createCategory({
    required String name,
    required int color,
    String? parentId,
  }) async {
    final result = await categories.createCategory(
      name: name,
      color: color,
      parentId: parentId,
    );
    if (result case AppFailure<ActivityCategory> failure) {
      return failure;
    }
    final created = result.requireValue();
    undo.record(
      label: '新建分类',
      changes: [
        UndoChange(
          before: CategoryStateChange(
            categories: [(entry: created, softDelete: true)], // undo 软删新建
            links: const [],
          ),
          after: CategoryStateChange(
            categories: [(entry: created, softDelete: false)], // redo 恢复
            links: const [],
          ),
          applier: _applier,
        ),
      ],
    );
    _afterWrite();
    return result;
  }

  /// 更新分类（名/色/parentId）。undo 恢复旧快照。
  ///
  /// [clearParentId] = true 时把分类移回顶级（清除父级）；传 [parentId] 非空
  /// 则挂到指定父分类下。二者互斥（clearParentId 优先，防静默忽略——copyWith
  /// 的 `parentId ?? this.parentId` 语义会让传 null 意图清空父级被吞掉）。
  Future<AppResult<ActivityCategory>> updateCategory({
    required ActivityCategory category,
    String? name,
    int? color,
    String? parentId,
    bool clearParentId = false,
  }) async {
    final result = await categories.updateCategory(
      category: category,
      name: name,
      color: color,
      parentId: parentId,
      clearParentId: clearParentId,
    );
    if (result case AppFailure<ActivityCategory> failure) {
      return failure;
    }
    final updated = result.requireValue();
    undo.record(
      label: '修改分类',
      changes: [
        UndoChange(
          before: CategoryStateChange(
            categories: [(entry: category, softDelete: false)], // undo 写回旧
            links: const [],
          ),
          after: CategoryStateChange(
            categories: [(entry: updated, softDelete: false)], // redo 写新
            links: const [],
          ),
          applier: _applier,
        ),
      ],
    );
    _afterWrite();
    return result;
  }

  /// 删除分类（递归软删子孙及 links，一条 undo 记录）。
  Future<AppResult<CategoryDeletion>> deleteCategory(String categoryId) async {
    // 直接按 id 查仓储（含删行）：不依赖树缓存新鲜度——新建后立即删除
    //（reload 未完成）或外部变更致缓存过期时不得误报"分类不存在"。
    final category =
        await categories.categoryByIdIncludingDeleted(categoryId);
    if (category == null || category.isDeleted) {
      return const AppFailure('分类不存在，无法删除');
    }
    final result = await categories.deleteCategory(category);
    if (result case AppFailure<CategoryDeletion> failure) {
      return failure;
    }
    final deletion = result.requireValue();
    undo.record(
      label: '删除分类',
      changes: [
        UndoChange(
          // undo：复活被删分类+links；redo：重软删（快照权威，不重查子孙）。
          before: CategoryStateChange(
            categories: [
              for (final c in deletion.categories)
                (entry: c, softDelete: false),
            ],
            links: [
              for (final l in deletion.links) (entry: l, softDelete: false),
            ],
          ),
          after: CategoryStateChange(
            categories: [
              for (final c in deletion.categories)
                (entry: c, softDelete: true),
            ],
            links: [
              for (final l in deletion.links) (entry: l, softDelete: true),
            ],
          ),
          applier: _applier,
        ),
      ],
    );
    _afterWrite();
    return result;
  }

  /// 设置活动分类（primary + secondary）。undo 恢复旧链接集。
  Future<AppResult<List<ActivityCategoryLink>>> setActivityCategories({
    required String activityId,
    String? primaryCategoryId,
    List<String> secondaryCategoryIds = const [],
  }) async {
    // before 采集含软删：操作可能软删旧链接（_links 缓存排除已删，须显式
    // 查含删集合并入 undo 记录，否则 undo 无法复活被软删的旧链接）。
    final oldLinksResult = await categories.links(includeDeleted: true);
    if (oldLinksResult case AppFailure<List<ActivityCategoryLink>> failure) {
      return AppFailure(failure.message);
    }
    final oldLinks =
        oldLinksResult.requireValue().where((l) => l.activityId == activityId).toList();
    final result = await categories.setActivityCategories(
      activityId: activityId,
      primaryCategoryId: primaryCategoryId,
      secondaryCategoryIds: secondaryCategoryIds,
    );
    if (result case AppFailure<List<ActivityCategoryLink>> failure) {
      return failure;
    }
    final saved = result.requireValue();
    undo.record(
      label: '设置分类',
      changes: [
        UndoChange(
          // undo：写回旧链接集（含被软删的旧链接复活）+ **本次新建链接软删**
          //（saved 中不属于 oldLinks 的——首次分配等场景，undo 须移除）；
          // redo：整个新链接集写回（含被重新激活的软删旧链接）+ 未保留
          // 旧链接软删——保证单条 undo 记录完整性。
          before: CategoryStateChange(
            categories: const [],
            links: [
              for (final l in oldLinks)
                (entry: l, softDelete: l.isDeleted),
              for (final s in saved)
                if (!oldLinks.any((l) => l.id == s.id))
                  (entry: s, softDelete: true),
            ],
          ),
          after: CategoryStateChange(
            categories: const [],
            links: [
              for (final s in saved) (entry: s, softDelete: false),
              for (final l in oldLinks)
                if (!saved.any((s) => s.id == l.id))
                  (entry: l, softDelete: true),
            ],
          ),
          applier: _applier,
        ),
      ],
    );
    _afterWrite();
    return result;
  }

  void _afterWrite() {
    // bump 同步触发 _reloadOnDataChange → reload（去重：不再显式调用）。
    dataRevision.bump();
  }

  /// 容器释放时标记（dispose 只置位，无 ChangeNotifier 生命周期）。
  void dispose() {
    _disposed = true;
    dataRevision.removeChangeListener(_reloadOnDataChange);
  }
}

