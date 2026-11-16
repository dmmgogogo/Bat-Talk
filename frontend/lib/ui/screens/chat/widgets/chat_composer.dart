import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

/// 参照 Telegram（iOS 26）的玻璃底：背景模糊 + 半透明白 + 细白描边 + 极淡投影。
/// 聊天页的悬浮顶栏、加密提示条和输入栏控件共用。
class GlassSurface extends StatelessWidget {
  final Widget child;

  /// true 为正圆，否则按 [radius] 画圆角（胶囊传高度一半）。
  final bool circle;
  final double radius;

  const GlassSurface({
    super.key,
    required this.child,
    this.circle = false,
    this.radius = 22,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final shape = circle ? BoxShape.circle : BoxShape.rectangle;
    final borderRadius = circle ? null : BorderRadius.circular(radius);
    final glass = BackdropFilter(
      filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: shape,
          borderRadius: borderRadius,
          color:
              theme.colorScheme.surface.withValues(alpha: dark ? 0.72 : 0.80),
          border: Border.all(
            color: Colors.white.withValues(alpha: dark ? 0.10 : 0.65),
            width: 0.6,
          ),
        ),
        child: child,
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        shape: shape,
        borderRadius: borderRadius,
        boxShadow: ChatComposerStyle.shadow(theme),
      ),
      child: circle
          ? ClipOval(child: glass)
          : ClipRRect(borderRadius: borderRadius!, child: glass),
    );
  }
}

/// 单聊 / 群聊共用的输入栏样式（参照 Telegram）：
/// 不铺整条底栏，左侧圆形附件按钮、中间胶囊输入框、右侧圆形语音/发送按钮，
/// 都以玻璃底浮在聊天背景上。
class ChatComposerStyle {
  static const double buttonSize = 44;

  static List<BoxShadow> shadow(ThemeData theme) => [
        BoxShadow(
          color: Colors.black.withValues(
            alpha: theme.brightness == Brightness.dark ? 0.32 : 0.10,
          ),
          blurRadius: 8,
          offset: const Offset(0, 1),
        ),
      ];

  /// 胶囊输入框：外层负责底色和投影，TextField 自身去掉主题里的填充和描边。
  static Widget inputPill({
    required ThemeData theme,
    required TextEditingController controller,
    required FocusNode focusNode,
    required String hintText,
    required bool showEmojiPicker,
    required VoidCallback onToggleEmoji,
    required VoidCallback onSubmitted,
    // 私聊把表情按钮放到输入框外面，这里传 false 不在框内画
    bool showEmojiButton = true,
  }) {
    return GlassSurface(
      radius: buttonSize / 2,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: buttonSize),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: TextField(
                controller: controller,
                focusNode: focusNode,
                decoration: InputDecoration(
                  hintText: hintText,
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  isDense: true,
                  contentPadding:
                      EdgeInsets.fromLTRB(16, 12, showEmojiButton ? 4 : 16, 12),
                ),
                minLines: 1,
                maxLines: 5,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => onSubmitted(),
              ),
            ),
            if (showEmojiButton)
              IconButton(
                icon: Icon(
                  showEmojiPicker
                      ? Icons.keyboard
                      : Icons.emoji_emotions_outlined,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                onPressed: onToggleEmoji,
              ),
          ],
        ),
      ),
    );
  }
}

/// 玻璃底圆形按钮（附件、语音，以及聊天页顶栏的返回键）。
class ComposerCircleButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;

  /// 图标颜色，默认 onSurfaceVariant（顶栏返回键传 onSurface）。
  final Color? iconColor;

  const ComposerCircleButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.iconColor,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      width: ChatComposerStyle.buttonSize,
      height: ChatComposerStyle.buttonSize,
      child: GlassSurface(
        circle: true,
        child: IconButton(
          padding: EdgeInsets.zero,
          tooltip: tooltip,
          icon: Icon(
            icon,
            color: iconColor ?? theme.colorScheme.onSurfaceVariant,
            size: 24,
          ),
          onPressed: onPressed,
        ),
      ),
    );
  }
}

/// 主色圆形发送按钮；发送中显示进度圈。
class ComposerSendButton extends StatelessWidget {
  final bool isSending;
  final VoidCallback onPressed;

  const ComposerSendButton({
    super.key,
    required this.isSending,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: ChatComposerStyle.buttonSize,
      height: ChatComposerStyle.buttonSize,
      decoration: BoxDecoration(color: cs.primary, shape: BoxShape.circle),
      child: IconButton(
        padding: EdgeInsets.zero,
        icon: isSending
            ? SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: cs.onPrimary,
                ),
              )
            : Icon(Icons.arrow_upward_rounded, color: cs.onPrimary, size: 24),
        onPressed: isSending ? null : onPressed,
      ),
    );
  }
}
