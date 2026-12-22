import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../../../platform/desktop_caps.dart';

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

  /// 桌面右栏里聊天内容的最大宽度，再宽就两边留白。
  static const double _maxColumnWidth = 860;

  /// 聊天内容（消息、顶栏、输入栏）两侧的留白，按所在一栏的宽度算。手机为 0。
  static double sideInset(BuildContext context) => DesktopLayout.enabled
      ? math.max(0, (MediaQuery.sizeOf(context).width - _maxColumnWidth) / 2)
      : 0;

  /// 消息气泡的最大宽度：手机 300，桌面随栏宽到 480。
  static double bubbleMaxWidth(BuildContext context) => DesktopLayout.enabled
      ? (MediaQuery.sizeOf(context).width * 0.7).clamp(300, 480)
      : 300;

  /// 桌面上鼠标移到可点的内容上显示手形。手机原样返回 [child]。
  static Widget clickable(Widget child) => DesktopLayout.enabled
      ? MouseRegion(cursor: SystemMouseCursors.click, child: child)
      : child;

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

/// 桌面聊天页的顶栏：头像、名字和状态放在一个靠左的玻璃胶囊里，点击看资料。
/// 单栏时左边多一个返回键。单聊、群聊共用。
class ChatDesktopHeader extends StatelessWidget {
  const ChatDesktopHeader({
    super.key,
    this.backButton,
    required this.avatar,
    required this.title,
    required this.subtitle,
    this.subtitleColor,
    this.onTap,
    this.actions = const [],
  });

  /// 传 null 不显示，见 DesktopNav.showBackButton。
  final Widget? backButton;
  final Widget avatar;
  final String title;
  final String subtitle;

  /// 默认 onSurfaceVariant（在线时传主色）。
  final Color? subtitleColor;
  final VoidCallback? onTap;

  /// 靠右的按钮。
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const radius = ChatComposerStyle.buttonSize / 2;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Row(
        children: [
          if (backButton != null) ...[backButton!, const SizedBox(width: 10)],
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: GlassSurface(
                radius: radius,
                child: Material(
                  type: MaterialType.transparency,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(radius),
                    canRequestFocus: false,
                    onTap: onTap,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        avatar,
                        const SizedBox(width: 10),
                        Flexible(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                  color: cs.onSurface,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                subtitle,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: subtitleColor ?? cs.onSurfaceVariant,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 20),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          for (final action in actions) ...[const SizedBox(width: 8), action],
        ],
      ),
    );
  }
}
