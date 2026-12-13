import 'dart:async';

import 'package:flutter/material.dart';

import '../constants/layout.dart';
import '../l10n/app_localizations.dart';

/// 轻提示（Toast）：左下角、短时、半透明的单行通知。
///
/// 取代 Material `SnackBar` 用于「纯通知」语义（`UI功能契约.md` §5.2 载体
/// 规则）。改动动因：
/// - `SnackBarBehavior.floating` 只能贴底居中，会压住底部全局计时条的常驻
///   信息（用户明确反馈「阻挡了原本位置的信息」）；
/// - 默认 4s 停留与 `elevation: 4` 实底对「已完成」这类轻提示过重。
///
/// 位置锚在**窗口左下、底部常驻栏之上**（宽屏让开计时条，紧凑档再让开底部
/// 导航），与侧栏内容左内边距对齐。用 `Overlay` 而非 `ScaffoldMessenger`：
/// 位置由本组件全权决定，且不随页面栈变化被顶掉。
///
/// 单条策略：新提示立即顶掉当前提示（与旧 `clearSnackBars` 语义一致）。
class AppToast {
  AppToast._();

  /// 当前活动提示的 Overlay 条目（单条顶替用）。
  static OverlayEntry? _current;
  static Timer? _timer;

  /// 展示一条轻提示。
  ///
  /// - [message]：单行文案，超出 [AppToastSpec.maxWidth] 省略；
  /// - [isError]：错误态（加图标 + error 色左边条）；
  /// - [action] / [onAction]：可选的单动作（如「撤销」），提供时停留时间
  ///   自动延长为 [AppToastSpec.longDuration]；
  /// - [duration]：显式覆盖停留时间（一般不必传）。
  static void show(
    BuildContext context, {
    required String message,
    bool isError = false,
    String? action,
    VoidCallback? onAction,
    Duration? duration,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return; // 无 Overlay（纯组件测试等）静默跳过

    dismiss();

    final hasAction = action != null && onAction != null;
    final effectiveDuration =
        duration ??
        (isError || hasAction
            ? AppToastSpec.longDuration
            : AppToastSpec.shortDuration);

    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (context) => _ToastHost(
        ownerEntry: entry,
        message: message,
        isError: isError,
        action: hasAction ? action : null,
        onAction: hasAction ? onAction : null,
        onDismissRequested: dismiss,
      ),
    );
    _current = entry;
    overlay.insert(entry);

    _timer = Timer(effectiveDuration, dismiss);
  }

  /// 立即隐去当前提示（幂等）。
  static void dismiss() {
    _timer?.cancel();
    _timer = null;
    final entry = _current;
    _current = null;
    if (entry == null) return;
    // 直接移除：出场由 `_ToastHostState` 在 `dispose` 后不可见，瞬消在
    // 「新提示顶替旧提示」场景反而是期望行为（避免两条叠着淡出）。
    _removeSafely(entry);
  }

  static void _removeSafely(OverlayEntry entry) {
    // remove 在条目已被 Overlay 移除后再调用会抛错（快速连点时可能发生）。
    try {
      entry.remove();
    } catch (_) {
      // 忽略：已移除。
    }
  }

  /// 仅供测试：是否正有提示显示。
  @visibleForTesting
  static bool get isVisible => _current != null;
}

/// Toast 实际呈现（带出入场动画与位置避让计算）。
class _ToastHost extends StatefulWidget {
  const _ToastHost({
    required this.ownerEntry,
    required this.message,
    required this.isError,
    required this.action,
    required this.onAction,
    required this.onDismissRequested,
  });

  /// 承载本宿主的那条 OverlayEntry：用于在 dispose 时确认「我是不是当前
  /// 那条」，是则取消静态停留计时（见 `_ToastHostState.dispose`）。
  final OverlayEntry ownerEntry;

  final String message;
  final bool isError;
  final String? action;
  final VoidCallback? onAction;
  final VoidCallback onDismissRequested;

  @override
  State<_ToastHost> createState() => _ToastHostState();
}

class _ToastHostState extends State<_ToastHost>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppToastSpec.enterDuration,
  );
  late final Animation<double> _fade = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOut,
  );
  late final Animation<Offset> _slide = Tween<Offset>(
    // Offset 以自身高度为 1 单位；6px 位移视典型 34px 高约 0.18。
    begin: const Offset(0, 0.18),
    end: Offset.zero,
  ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOut));

  @override
  void initState() {
    super.initState();
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    // 宿主被移除（页面销毁/Overlay 拆解）时取消停留计时：否则 Timer 会
    // 在 widget 树销毁后仍挂起（测试框架判 "Timer still pending"），真机上
    // 也只是无意义地等一次空回调。
    if (identical(AppToast._current, widget.ownerEntry)) {
      AppToast._timer?.cancel();
      AppToast._timer = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final l10n = AppLocalizations.of(context)!;
    final accent = widget.isError ? scheme.error : scheme.primary;
    final bgAlpha = dark
        ? AppToastSpec.backgroundAlphaDark
        : AppToastSpec.backgroundAlpha;

    // 距底避让：宽屏（≥840，无底部导航）让开计时条；紧凑档再让开底部导航。
    final wide = MediaQuery.sizeOf(context).width >= 840;
    final bottomInset = wide
        ? AppLayout.timerBarHeight + AppToastSpec.enterOffset + AppLayout.toastGap
        : AppLayout.timerBarHeight +
              AppLayout.bottomNavHeight +
              AppToastSpec.enterOffset +
              AppLayout.toastGap;

    return Positioned(
      left: AppLayout.toastLeftInset,
      // **同时约束 right（r 修复）**：原实现只给 left/bottom，宽度由子树
      // maxWidth: 420 决定——窗口窄于 16+420（手机窄屏/分屏小窗）时提示会
      // 超出视口右侧被裁掉，右侧动作按钮可能点不到。
      right: AppLayout.toastLeftInset,
      bottom: bottomInset,
      child: FadeTransition(
        opacity: _fade,
        child: SlideTransition(
          position: _slide,
          child: Align(
            alignment: Alignment.bottomLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: AppToastSpec.maxWidth,
              ),
              child: Material(
                color: Colors.transparent,
                child: Container(
                  decoration: BoxDecoration(
                    // 半透明底色：能看到背后内容，同时保留文字对比度。
                    color: Color.alphaBlend(
                      scheme.surfaceContainerHighest.withValues(alpha: bgAlpha),
                      scheme.surface,
                    ).withValues(alpha: bgAlpha),
                    borderRadius: BorderRadius.circular(AppToastSpec.radius),
                    border: Border.all(
                      color: scheme.outline.withValues(alpha: 0.5),
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(
                          alpha: dark ? 0.32 : 0.10,
                        ),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    children: [
                      // 错误态左侧色条（成功后不加，保持轻量）。
                      if (widget.isError)
                        Positioned(
                          left: 0,
                          top: 0,
                          bottom: 0,
                          width: 3,
                          child: ColoredBox(color: accent),
                        ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          widget.isError ? 14 : 12,
                          9,
                          12,
                          9,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              widget.isError
                                  ? Icons.error_outline
                                  : Icons.check_circle_outline,
                              size: 16,
                              color: accent,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                widget.message,
                                // 允许两行：切换/停止提示带活动名（可含分类
                                // 路径或长名称），单行 380px 会截断成
                                // 「已切换到「…」。两行仍远短于原 SnackBar
                                // 的满宽横条，不影响避让效果。
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                  height: 1.3,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                            if (widget.action != null) ...[
                              const SizedBox(width: 4),
                              TextButton(
                                onPressed: () {
                                  try {
                                    widget.onAction?.call();
                                  } finally {
                                    // **仅收起本条（r 修复）**：`onAction` 若再次
                                    // 调用 AppToast.show(...)（如「撤销」后立刻
                                    // 提示「已撤销」），无参数的全局 dismiss()
                                    // 会把刚插入的新提示一并移除（新提示瞬消）。
                                    if (identical(
                                      AppToast._current,
                                      widget.ownerEntry,
                                    )) {
                                      widget.onDismissRequested();
                                    }
                                  }
                                },
                                style: TextButton.styleFrom(
                                  foregroundColor: accent,
                                  minimumSize: const Size(0, 28),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  textStyle: const TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                child: Text(widget.action!),
                              ),
                            ],
                            const SizedBox(width: 2),
                            // 手动关闭：长提示（带动作/错误）可能来不及读完。
                            Semantics(
                              label: l10n.close,
                              button: true,
                              child: InkWell(
                                onTap: widget.onDismissRequested,
                                borderRadius: BorderRadius.circular(6),
                                child: Padding(
                                  padding: const EdgeInsets.all(2),
                                  child: Icon(
                                    Icons.close,
                                    size: 14,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
