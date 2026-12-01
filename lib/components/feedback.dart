import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../viewmodels/commands/command_invocation.dart';
import 'app_toast.dart';

/// 全局反馈载体（契约 §5.2 决策规则的"载体"实现；语义分配到壳/页调用方）。
///
/// - 不可逆/二选一决策 → [showAppConfirmationDialog]（对话框）
/// - 纯通知 → [showAppSnackBar]（轻提示 Toast：左下角、短时、半透明）
/// - 常驻提醒 → [AppBanner]（横幅）

/// 轻提示：单条通知，可带动作（如"撤销"）与错误态。
///
/// 实现已从 Material `SnackBar` 换成 [AppToast]（见 `app_toast.dart` 文档）：
/// SnackBar 只能贴底居中，会压住底部全局计时条的常驻信息。函数名保留以
/// 避免改动全部调用点，语义等价。
void showAppSnackBar(
  BuildContext context, {
  required String message,
  String? actionLabel,
  VoidCallback? onAction,
  bool isError = false,
}) {
  AppToast.show(
    context,
    message: message,
    isError: isError,
    action: actionLabel,
    onAction: onAction,
  );
}

/// 把指令执行结果渲染为用户可见文案并弹出轻提示。
///
/// 切换/停止这类操作的成功提示需要**具体活动名**（"已切换到「学习」"），
/// 而 `CommandDispatcher` 是纯逻辑层（不 import l10n）——它把活动名放在
/// `CommandSuccess.data` 里，本地化拼装统一在此处完成（铁律 6：文案进 ARB）。
void showCommandResultToast(BuildContext context, CommandResult result) {
  final l10n = AppLocalizations.of(context)!;
  final (message, isError) = result.fold(
    onSuccess: (s) => (_localizedSuccessMessage(l10n, s), false),
    onFailure: (f) => (f.reason, true),
  );
  AppToast.show(context, message: message, isError: isError);
}

/// 成功提示的本地化：优先用 `data` 携带的业务对象拼具体文案，否则回退到
/// 指令自带的通用描述（dispatcher 提供）或全局「已完成」。
///
/// 语义分派依赖 `CommandSuccess.message` 的固定标识（dispatcher 侧定义的
/// 稳定常量，非用户可见文案）——避免用中文字面量匹配（改文案就断）。
String _localizedSuccessMessage(
  AppLocalizations l10n,
  CommandSuccess<dynamic> success,
) {
  final name = success.data;
  final isSemanticId =
      success.message == CommandMessages.switchedToActivity ||
      success.message == CommandMessages.stoppedActivity;
  // 语义标识不可直接展示给用户：缺 data 时回退到不带名字的说法。
  final generic = (success.message == null ||
          success.message!.isEmpty ||
          isSemanticId)
      ? l10n.commandDone
      : success.message!;
  if (name is! String || name.trim().isEmpty) {
    // 缺活动名时用不带名字的完整说法（"已停止当前活动"），而不是露出内部标识。
    return switch (success.message) {
      CommandMessages.switchedToActivity => l10n.commandDone,
      CommandMessages.stoppedActivity => l10n.stoppedCurrentActivity,
      _ => generic,
    };
  }
  final normalized = name.trim();
  return switch (success.message) {
    CommandMessages.switchedToActivity => l10n.switchedToActivity(normalized),
    CommandMessages.stoppedActivity => l10n.stoppedActivity(normalized),
    _ => generic,
  };
}

/// 常驻提醒横幅（三类型：info / warning / error），可关闭。
class AppBanner extends StatelessWidget {
  const AppBanner({
    super.key,
    required this.type,
    required this.title,
    this.message,
    this.actionLabel,
    this.onAction,
    this.onDismiss,
  });

  final AppBannerType type;
  final String title;
  final String? message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    final color = switch (type) {
      AppBannerType.info => const Color(0xff0ea5e9), // sky-500
      AppBannerType.warning => const Color(0xfff59e0b), // amber-500
      AppBannerType.error => scheme.error,
    };
    final icon = switch (type) {
      AppBannerType.info => Icons.info_outline,
      AppBannerType.warning => Icons.warning_amber_rounded,
      AppBannerType.error => Icons.error_outline,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: Theme.of(context).brightness == Brightness.dark ? 0.14 : 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border(left: BorderSide(color: color, width: 4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurface,
                  ),
                ),
                if (message != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    message!,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (actionLabel != null && onAction != null) ...[
                  const SizedBox(height: 6),
                  TextButton(
                    onPressed: onAction,
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(48, 32),
                    ),
                    child: Text(actionLabel!),
                  ),
                ],
              ],
            ),
          ),
          if (onDismiss != null)
            IconButton(
              tooltip: l10n.close,
              iconSize: 16,
              visualDensity: VisualDensity.compact,
              color: scheme.onSurfaceVariant,
              onPressed: onDismiss,
              icon: const Icon(Icons.close),
            ),
        ],
      ),
    );
  }
}

enum AppBannerType { info, warning, error }

/// 确认对话框（不可逆/二选一决策的载体）：返回 true 表示确认。
///
/// 桌面居中、移动同为居中（契约 §5.2 允许对话框居中；移动抽屉形态留给
/// 底部操作类大决策在页面侧自行实现）。
Future<bool?> showAppConfirmationDialog(
  BuildContext context, {
  required String title,
  required String message,
  String? confirmLabel,
  String? cancelLabel,
  bool isDestructive = false,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final scheme = Theme.of(context).colorScheme;
  return showDialog<bool>(
    context: context,
    builder: (context) {
      return AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(cancelLabel ?? l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: isDestructive
                ? TextButton.styleFrom(
                    foregroundColor: scheme.error,
                  )
                : null,
            child: Text(confirmLabel ?? l10n.ok),
          ),
        ],
      );
    },
  );
}
