import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import '../theme/tg_chat_metrics.dart';
import 'chat_wallpaper.dart';

/// 列表页空状态（参照 Telegram）：不套卡片，浅主色圆底大图标 + 加粗标题 + 灰色说明，
/// 可选一个主色按钮引导下一步操作。好友、群组、会话列表共用。
class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;

  /// 距顶部的偏移；为 0 时在可用空间内垂直居中。
  final double topOffset;

  /// 放在说明（卡片）下面的附加内容。
  final Widget? footer;

  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.actionLabel,
    this.onAction,
    this.topOffset = 0,
    this.footer,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    // 铺在聊天背景上时套一块深色半透明卡片，白字
    final onWallpaper = ChatWallpaper.isBehind(context);
    final mac = DesktopLayout.enabled;
    final accent = onWallpaper ? Colors.white : cs.primary;
    Widget content = Padding(
      padding: onWallpaper
          ? const EdgeInsets.all(20)
          : const EdgeInsets.symmetric(horizontal: 40),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: mac ? 72 : 96,
            height: mac ? 72 : 96,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: accent.withValues(alpha: onWallpaper ? 0.16 : 0.10),
            ),
            child: Icon(icon, size: mac ? 34 : 46, color: accent),
          ),
          SizedBox(height: mac ? 14 : 20),
          Text(
            title,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: onWallpaper ? Colors.white : cs.onSurface,
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 8),
            Text(
              subtitle!,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: onWallpaper ? Colors.white : cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
          if (actionLabel != null && onAction != null) ...[
            const SizedBox(height: 20),
            FilledButton(
              onPressed: onAction,
              style: FilledButton.styleFrom(
                shape: const StadiumBorder(),
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              ),
              child: Text(actionLabel!),
            ),
          ],
        ],
      ),
    );

    if (onWallpaper) {
      content = Container(
        margin: const EdgeInsets.symmetric(horizontal: 40),
        constraints: const BoxConstraints(minWidth: 200, maxWidth: 320),
        decoration: BoxDecoration(
          color: TgChatColors.of(context).datePill,
          borderRadius: BorderRadius.circular(20),
        ),
        child: content,
      );
    }

    if (footer != null) {
      // 键盘弹起时可能放不下，要能滚动
      content = SingleChildScrollView(
        // 铺满宽度，滚动条在栏边
        child: SizedBox(
          width: double.infinity,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [content, const SizedBox(height: 12), footer!],
          ),
        ),
      );
    }

    if (topOffset > 0) {
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.only(top: topOffset),
          child: content,
        ),
      );
    }
    return Center(child: content);
  }
}
