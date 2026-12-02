/// 自适应布局令牌（UI 重建 PR-A）。
///
/// 页面与壳层统一从这里取断点/内容宽度/间距，避免魔法数散落
/// （旧实现散落 600/840/1024/208/260/320/420/760 等硬编码）。
abstract final class AppBreakpoints {
  /// 紧凑档上界：< 600 单列、紧凑控件密度。
  static const double compact = 600;

  /// 侧栏断点（Material 逻辑像素）：≥ 840 用左侧导航，否则底部导航。
  static const double expanded = 840;

  /// 宽档：≥ 1280 多列列表、图表并排。
  static const double wide = 1280;

  /// 主从（筛选栏常驻）断点：≥ 1200 筛选栏与内容并列常驻，否则折叠为弹层
  /// （`docs/UI重建方案.md` §5）。取 1200 而非 840：扣掉 280 筛选栏 + 16
  /// 间距后正文仍须放下并排图表与树表，840 下正文只剩 544 会被压扁。
  static const double masterDetail = 1200;
}

/// 页面内局部布局尺寸（区别于「内容最大宽」）。
abstract final class AppLayout {
  /// 统计页左侧筛选栏宽度（方案 §5）。
  static const double filterPane = 280;

  /// 统计页右侧内容列最大宽（方案 §5）：外层 PageFrame 仍按 1440 铺设，
  /// 右列单独收敛到 1120 以保证图表/树表行宽可读。
  static const double statsContent = 1120;

  /// 底部全局计时条高度（`GlobalTimerBar._barHeight` 的对外镜像——
  /// Toast 需要按它算避让距离，组件内部常量无法跨文件引用）。
  static const double timerBarHeight = 60;

  /// 底部导航（紧凑档 < 840）高度，Material NavigationBar 默认 80。
  static const double bottomNavHeight = 80;

  /// 轻提示（Toast）锚点：左距（与侧栏内容左内边距对齐）与距底部常驻栏的间隙。
  static const double toastLeftInset = 16;
  static const double toastGap = 12;
}

/// 轻提示（Toast）时长与外观令牌。
///
/// 取代此前 Material `SnackBar`（默认 4s、贴底居中、实底 elevation 4）——
/// 那条横条会压住底部全局计时条，遮挡常驻信息。
abstract final class AppToastSpec {
  /// 纯成功提示的停留时长：只够读完一行字。
  static const Duration shortDuration = Duration(milliseconds: 2000);

  /// 带动作（如「撤销」）或错误提示：需要留出反应时间。
  static const Duration longDuration = Duration(milliseconds: 3500);

  /// 底色不透明度：略透，能看到背后内容但文字对比度仍达标。
  static const double backgroundAlpha = 0.92;
  static const double backgroundAlphaDark = 0.88;

  /// 圆角与投影：比 SnackBar（elevation 4）更轻。
  static const double radius = 12;
  static const double elevation = 2;

  /// 内容最大宽度，超出两行省略。
  ///
  /// 420 而非 380：切换/停止提示要带活动名（"已切换到「工作 / 项目A」"），
  /// 380 下常见中长名称就会折行到省略号。
  static const double maxWidth = 420;

  /// 入场动画时长：短促、不抢注意力。
  static const Duration enterDuration = Duration(milliseconds: 120);

  /// 入场位移（自下而上 6px），同时作为底部避让的一小块余量。
  static const double enterOffset = 6;
}

/// 各页面内容最大宽度（按语义分配，不再全壳统一 1024）。
abstract final class AppContentWidth {
  /// 计时页：活动多列列表 + 焦点区，宽屏可铺开到 1440。
  static const double timer = 1440;

  /// 今日页：指标卡行 + 「分类选择 / 饼图」分块 + 宽屏右侧时间线预览。
  /// 与统计页同档 1440——超宽窗下两页等宽；1120 时正文左右各空出上百像素。
  static const double today = 1440;

  /// 统计页：筛选栏 + 图表/聚合区并排。
  static const double stats = 1440;

  /// 设置页：分区导航 + 分区正文。
  static const double settings = 1280;

  /// 表单/阅读型内容（设置分区正文、编辑器弹层）。
  static const double form = 760;
}

/// 间距令牌（4 的倍数）。
abstract final class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}
