import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';

/// 全局计时条（契约 §3.3：常驻底部，贯穿所有页面）。
///
/// **无业务状态**（契约 §8）：不 import 任何 store，全部数据/回调由宿主
/// （AppShell）注入：
/// - [isRecording] false（未运行）时弱化呈现"未在记录"占位；
/// - [isRecording] true：活动色点 + 活动名 + 等宽（tabular figures）实时计时，
///   右侧"停止 / 切换活动"按钮；活动名整块可点回计时页（[onOpenTimer]）；
/// - **紧凑档（[compact]）**：活动名不省略（FittedBox 等比收缩而非截断）、
///   计时不省略，按钮收窄（契约 §3.3）。
///
/// **撤销/重做**（UI 重建 PR-D）内联在本条右侧：计时信息与操作按钮之间由竖直
/// 分隔线隔开。无论是否计时都显示——补记/删除/改分类都可能发生在未计时状态，
/// 那时撤销最常用。窄屏同样可用（此前窄屏完全没有撤销入口）。
///
/// 切换活动选择器与计时页共用（`showTimerActivityPicker`），未提供
/// [onSwitch] 时禁用并说明；停止/切换均经宿主回调落指令通道。
class GlobalTimerBar extends StatelessWidget {
  const GlobalTimerBar({
    super.key,
    this.isRecording = false,
    this.activityName,
    this.activityColor,
    this.elapsed = Duration.zero,
    this.compact = false,
    this.onStop,
    this.onSwitch,
    this.onOpenTimer,
    this.canUndo = false,
    this.canRedo = false,
    this.undoTooltip,
    this.redoTooltip,
    this.onUndo,
    this.onRedo,
  });

  /// 是否正在记录（宿主判定：运行条目非未分配活动）。
  final bool isRecording;

  /// 运行中活动名（isRecording 时必填）。
  final String? activityName;

  /// 运行中活动色（isRecording 时必填；快照色）。
  final Color? activityColor;

  /// 距 startedAt 的实时时长（宿主用时钟 clamp 计算）。
  final Duration elapsed;

  /// 紧凑档（<840）：按钮收窄；活动名/计时不省略。
  final bool compact;

  /// 停止当前会话（宿主经指令通道分发）。
  final VoidCallback? onStop;

  /// 切换活动（宿主装配计时页同款选择器；null = 禁用）。
  final VoidCallback? onSwitch;

  /// 回到计时页（契约 §3.3 入口）。
  final VoidCallback? onOpenTimer;

  /// 撤销/重做可用性（宿主由 `undoStateProvider` 取）。
  final bool canUndo;
  final bool canRedo;

  /// 已本地化的按钮提示（含操作对象，如「撤销：新增条目」）。
  ///
  /// null 时用 [AppLocalizations.undoHint] / [AppLocalizations.redoHint] 兜底；
  /// 禁用态同样显示，作为「为什么点不了」的说明。
  final String? undoTooltip;
  final String? redoTooltip;

  final VoidCallback? onUndo;
  final VoidCallback? onRedo;

  /// 条高：容纳 44px 撤销/重做按钮后取 60（原 56）。
  static const _barHeight = 60.0;

  /// 撤销/重做按钮边长（方案 §6 的 44px 操作目标）；紧凑档收窄到 34
  /// ——390 宽下还要和活动名/计时/停止/切换同排，44px 会溢出。
  static const _actionSize = 44.0;
  static const _compactActionSize = 34.0;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Material(
      color: scheme.surface,
      child: Container(
        height: _barHeight,
        width: double.infinity,
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: scheme.outline)),
        ),
        padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 20),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: compact ? double.infinity : 1024),
            child: Row(
              children: [
                // 左区：计时信息（未运行则弱化占位）。
                Expanded(
                  child: isRecording ? _buildRunning(context) : _buildIdle(context),
                ),
                SizedBox(width: compact ? 6 : 12),
                // 紧凑档省略分隔线：390 宽下再多 1px 竖直条 + 两侧间距就会
                // 把「活动名/计时/停止/切换」挤到溢出（实测 17px）。
                if (!compact) ...[
                  const _BarSeparator(),
                  const SizedBox(width: 8),
                ],
                // 右区：撤销/重做（始终显示，含未运行态与窄屏）。
                _buildUndoRedo(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 撤销/重做图标按钮组。
  ///
  /// 禁用时保留 tooltip（IconButton 的 tooltip 在禁用态不触发，故用外层
  /// Tooltip 包裹），让「不可用原因」始终可读。
  Widget _buildUndoRedo(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final size = compact ? _compactActionSize : _actionSize;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _UndoRedoAction(
          icon: Icons.undo_rounded,
          tooltip: undoTooltip ?? l10n.undoHint,
          onPressed: canUndo ? onUndo : null,
          size: size,
          compact: compact,
        ),
        if (!compact) const SizedBox(width: 2),
        _UndoRedoAction(
          icon: Icons.redo_rounded,
          tooltip: redoTooltip ?? l10n.redoHint,
          onPressed: canRedo ? onRedo : null,
          size: size,
          compact: compact,
        ),
      ],
    );
  }

  /// 未运行占位：弱化呈现"未在记录"（灰点 + 灰字）。
  Widget _buildIdle(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        _dot(theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6)),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            AppLocalizations.of(context)!.notRecording,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRunning(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    final name = activityName ?? '';
    final color = activityColor ?? const Color(0xff64748b);

    final nameBlock = InkWell(
      onTap: onOpenTimer,
      borderRadius: BorderRadius.circular(6),
      child: Tooltip(
        message: l10n.timerBarGoToTimer,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _dot(color),
              const SizedBox(width: 8),
              // 紧凑档不省略活动名：FittedBox 等比收缩而非截断（契约 §3.3）。
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    name,
                    maxLines: 1,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w500,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    // 等宽（tabular figures）实时计时：数字不跳动（契约 §8）。
    final timeText = Text(
      _formatElapsed(elapsed),
      style: theme.textTheme.bodyMedium?.copyWith(
        fontWeight: FontWeight.w600,
        letterSpacing: -0.2,
        fontFeatures: const [FontFeature.tabularFigures()],
        color: theme.colorScheme.onSurface,
      ),
    );

    // 停止按钮：危险语义（error 色描边）。
    final stopButton = Tooltip(
      message: l10n.stopCurrentActivity,
      child: OutlinedButton(
        onPressed: onStop,
        style: OutlinedButton.styleFrom(
          foregroundColor: theme.colorScheme.error,
          side: BorderSide(
            color: theme.colorScheme.error.withValues(alpha: 0.45),
          ),
          visualDensity: VisualDensity.compact,
          minimumSize: Size(0, compact ? 30 : 34),
          padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 14),
          textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
        child: Text(l10n.stop),
      ),
    );

    // 切换活动：与计时页焦点卡共用选择器；未接线时禁用并给出原因。
    // 紧凑档用图标按钮：文字按钮（en "Switch activity" ≈105px）会把活动
    // 名 FittedBox 压到不可读（契约 §3.3"活动名与计时不得省略"）。
    final switchButton = Tooltip(
      message: onSwitch == null
          ? l10n.timerBarSwitchUnavailable
          : l10n.timerBarSwitchHint,
      child: compact
          ? IconButton(
              onPressed: onSwitch,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.cached_rounded, size: 18),
            )
          : FilledButton(
              onPressed: onSwitch,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                textStyle: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              child: Text(l10n.timerBarSwitch),
            ),
    );

    return Row(
      children: [
        // 活动名整块最大可用宽度：不挤占计时与按钮。
        Expanded(child: nameBlock),
        SizedBox(width: compact ? 8 : 12),
        // 计时文字在大字号（textScaler 1.3）下也允许收缩：它是本条最长的
        // 固定文本，390 宽 + 1.3 倍缩放时曾溢出 9.2px。FittedBox 等比缩到
        // 放得下，不截断（契约 §3.3「计时不得省略」）。
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: timeText,
          ),
        ),
        SizedBox(width: compact ? 8 : 12),
        stopButton,
        SizedBox(width: compact ? 6 : 8),
        switchButton,
      ],
    );
  }

  Widget _dot(Color color) {
    return Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }

  /// HH:MM:SS（100+ 小时自然溢出为 3 位小时数）；等宽由调用处 fontFeatures 保证。
  static String _formatElapsed(Duration d) {
    // 负值钳到 0：宿主 `now.difference(startAt)` 在 startAt 为未来时刻（导入
    // 数据/系统时钟回拨）会是负值，而 Dart 的 `%` 是欧几里得取模——
    // -30 分钟会被渲染成看似正常的 00:30:00（-90 分钟则是畸形的 -1:30:00）。
    final safe = d.isNegative ? Duration.zero : d;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(safe.inHours)}:${two(safe.inMinutes % 60)}:'
        '${two(safe.inSeconds % 60)}';
  }
}

/// 计时信息与撤销/重做之间的竖直分隔线。
class _BarSeparator extends StatelessWidget {
  const _BarSeparator();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 1,
      height: 24,
      color: Theme.of(context).colorScheme.outline.withValues(alpha: 0.6),
    );
  }
}

/// 计时条内的撤销/重做单键（44×44 操作目标，紧凑档 38）。
///
/// 用外层 [Tooltip] 而非 `IconButton.tooltip`：后者在 `onPressed == null` 时
/// 不触发，而禁用态恰恰最需要「为什么点不了」的说明。
class _UndoRedoAction extends StatelessWidget {
  const _UndoRedoAction({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    required this.size,
    required this.compact,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: IconButton(
        onPressed: onPressed,
        icon: Icon(icon, size: compact ? 18 : 20),
        // 只约束最小点击区，不用 maximumSize（与 Tooltip 组合时会把内部
        // Row 压到几像素并触发溢出）。
        style: IconButton.styleFrom(
          minimumSize: Size(size, size),
          padding: EdgeInsets.zero,
          foregroundColor: scheme.onSurfaceVariant,
          disabledForegroundColor: scheme.onSurface.withValues(alpha: 0.3),
        ),
        // 置空交给外层 Tooltip 控制——IconButton 自带 tooltip 在禁用态不触发。
        tooltip: null,
        visualDensity: VisualDensity.compact,
      ),
    );
  }
}
