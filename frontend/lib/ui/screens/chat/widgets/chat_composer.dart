import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../platform/desktop_caps.dart';
import '../../../desktop/chat_drop_region.dart';
import '../../../desktop/desktop_nav.dart';
import '../../../theme/tg_chat_metrics.dart';
import '../../../theme/tg_metrics.dart';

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
/// 不铺整条底栏，左侧圆形附件按钮、中间胶囊输入框（表情在框内右侧）、右侧圆形语音/发送按钮，
/// 都以玻璃底浮在聊天背景上。
class ChatComposerStyle {
  static const double buttonSize = TgChat.input;

  /// 桌面顶栏的胶囊和按钮。
  static const double headerSize = Tg.button;

  /// 输入栏离左右、底边 8；上面 6，再加气泡自己的间距。
  static const EdgeInsets padding = EdgeInsets.fromLTRB(TgChat.inputSide,
      TgChat.inputTop - TgChat.bubbleGap, TgChat.inputSide, TgChat.inputSide);

  /// 桌面右栏里聊天内容的最大宽度，再宽就两边留白。
  static const double _maxColumnWidth = 860;

  /// 聊天内容（消息、顶栏、输入栏）两侧的留白，按所在一栏的宽度算。手机为 0。
  static double sideInset(BuildContext context) => DesktopLayout.enabled
      ? math.max(0, (MediaQuery.sizeOf(context).width - _maxColumnWidth) / 2)
      : 0;

  /// 消息气泡的最大宽度：手机按屏宽留出另一侧，桌面随栏宽到 480。
  /// [besideAvatar] 是群里别人的消息，左边有头像。
  static double bubbleMaxWidth(BuildContext context,
      {bool besideAvatar = false}) {
    final width = MediaQuery.sizeOf(context).width;
    if (DesktopLayout.enabled) return (width * 0.7).clamp(300, 480);
    return besideAvatar
        ? width - TgChat.groupBubbleLeft - TgChat.groupBubbleOpposite
        : width - TgChat.bubbleSide - TgChat.bubbleOpposite;
  }

  /// 聊天里图片的最大尺寸。
  static BoxConstraints get imageConstraints => DesktopLayout.enabled
      ? const BoxConstraints(maxWidth: 320, maxHeight: 360)
      : const BoxConstraints(maxWidth: 260, maxHeight: 320);

  /// 表情面板：桌面收成输入栏下方靠右的卡片，不随窗口拉宽。手机原样返回 [child]。
  static Widget panel(BuildContext context, Widget child) {
    if (!DesktopLayout.enabled) return child;
    final inset = sideInset(context) + 8;
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: ClipRRect(
              borderRadius: BorderRadius.circular(16), child: child),
        ),
      ),
    );
  }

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
  ///
  /// 桌面：回车发送，Shift+回车换行，Esc 先收表情面板再关会话，⌘V 有文件或图片时
  /// 走发送确认，标题写明发给 [recipient]，确认的交给 [onFiles]（不传就只粘贴文字）。
  static Widget inputPill({
    required ThemeData theme,
    required TextEditingController controller,
    required FocusNode focusNode,
    required String hintText,
    required bool showEmojiPicker,
    required VoidCallback onToggleEmoji,
    required VoidCallback onSubmitted,
    String recipient = '',
    SendLocalFiles? onFiles,
  }) {
    final desktop = DesktopLayout.enabled;
    final pill = GlassSurface(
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
                style: TextStyle(
                    fontSize: desktop ? 15 : TgChat.inputTextSize, height: 1.25),
                decoration: InputDecoration(
                  hintText: hintText,
                  hintStyle: TextStyle(
                      fontSize: desktop ? 15 : TgChat.inputTextSize,
                      height: 1.25,
                      color: TgChatColors.forTheme(theme).glassSecondary),
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  isDense: true,
                  contentPadding: EdgeInsets.fromLTRB(
                      TgChat.inputPadding, desktop ? 10.5 : 9, 4, desktop ? 10.5 : 9),
                ),
                minLines: 1,
                maxLines: desktop ? 8 : 5,
                textInputAction:
                    desktop ? TextInputAction.newline : TextInputAction.send,
                onSubmitted: desktop ? null : (_) => onSubmitted(),
                // 桌面点消息、按钮时焦点留在输入框，点别的输入框时它自己会拿走
                onTapOutside: desktop ? (_) {} : null,
              ),
            ),
            // 固定成按钮高度，否则默认的 48 会把输入框撑得比两边的按钮高
            SizedBox.square(
              dimension: buttonSize,
              child: IconButton(
                padding: EdgeInsets.zero,
                icon: Icon(
                  showEmojiPicker
                      ? Icons.keyboard
                      : Icons.emoji_emotions_outlined,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                onPressed: onToggleEmoji,
              ),
            ),
          ],
        ),
      ),
    );
    if (!desktop) return pill;
    return _DesktopComposerKeys(
      controller: controller,
      focusNode: focusNode,
      onSubmitted: onSubmitted,
      onEscape: showEmojiPicker ? onToggleEmoji : DesktopNav.closeDetail,
      recipient: recipient,
      onFiles: onFiles,
      child: pill,
    );
  }
}

/// 桌面输入框的回车、Esc 和粘贴。
class _DesktopComposerKeys extends StatefulWidget {
  const _DesktopComposerKeys({
    required this.controller,
    required this.focusNode,
    required this.onSubmitted,
    required this.onEscape,
    required this.recipient,
    required this.onFiles,
    required this.child,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onSubmitted;
  final VoidCallback onEscape;
  final String recipient;
  final SendLocalFiles? onFiles;
  final Widget child;

  @override
  State<_DesktopComposerKeys> createState() => _DesktopComposerKeysState();
}

class _DesktopComposerKeysState extends State<_DesktopComposerKeys> {
  late final _paste = _PasteAction(this);
  bool _reading = false;

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    // 输入法正在组字：回车上屏、Esc 取消候选，都交给输入法
    if (event is KeyUpEvent || widget.controller.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isMetaPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (keyboard.isShiftPressed) {
        _insertNewline();
      } else if (event is KeyDownEvent) {
        widget.onSubmitted();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) widget.onEscape();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 当作键盘输入交给输入框，光标会滚动到可见处，也能撤销。
  void _insertNewline() {
    final input = widget.focusNode.context;
    if (input == null) return;
    final value = widget.controller.value;
    Actions.maybeInvoke(
      input,
      ReplaceTextIntent(
        value,
        '\n',
        value.selection.isValid
            ? value.selection
            : TextSelection.collapsed(offset: value.text.length),
        SelectionChangedCause.keyboard,
      ),
    );
  }

  Future<void> _onPaste(VoidCallback pasteText) async {
    final onFiles = widget.onFiles;
    if (onFiles == null) return pasteText();
    if (_reading) return; // 按住不放会连着触发
    _reading = true;
    try {
      // 弹出确认框之后就能再粘贴，不等发完
      if (await pasteClipboardFiles(context, onFiles,
          recipient: widget.recipient, onRead: () => _reading = false)) {
        return;
      }
    } finally {
      _reading = false;
    }
    if (mounted) pasteText();
  }

  @override
  Widget build(BuildContext context) => Actions(
        actions: {PasteTextIntent: _paste},
        child: Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _onKeyEvent,
          child: widget.child,
        ),
      );
}

/// 覆盖输入框的粘贴，剪贴板里没有文件和图片时仍用它原来的。
class _PasteAction extends Action<PasteTextIntent> {
  _PasteAction(this._state);

  final _DesktopComposerKeysState _state;

  @override
  Object? invoke(PasteTextIntent intent) {
    // callingAction 只在本次调用期间有效，先取出来
    final original = callingAction;
    return _state._onPaste(() => original?.invoke(intent));
  }
}

/// 玻璃底圆形按钮（附件、语音，以及聊天页顶栏的返回键）。
class ComposerCircleButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;

  /// 图标颜色，默认 onSurface。
  final Color? iconColor;
  final double size;
  final double iconSize;

  /// 图标顺时针转的角度（弧度）。
  final double angle;

  const ComposerCircleButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.iconColor,
    this.size = ChatComposerStyle.buttonSize,
    this.iconSize = 26,
    this.angle = 0,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      width: size,
      height: size,
      child: GlassSurface(
        circle: true,
        child: IconButton(
          padding: EdgeInsets.zero,
          tooltip: tooltip,
          icon: Transform.rotate(
            angle: angle,
            child: Icon(
              icon,
              color: iconColor ?? theme.colorScheme.onSurface,
              size: iconSize,
            ),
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
    this.detail,
    this.status,
    this.statusColor,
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

  /// 接在 [subtitle] 后面的说明，放不下时先省略。
  final String? detail;

  /// 副标题末尾带小锁的状态（单聊放验证状态），始终完整显示，不会被省略。
  final String? status;
  final Color? statusColor;
  final VoidCallback? onTap;

  /// 靠右的按钮。
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const radius = ChatComposerStyle.headerSize / 2;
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
                              _buildSubtitle(cs),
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

  Widget _buildSubtitle(ColorScheme cs) {
    final muted = TextStyle(fontSize: 12, color: cs.onSurfaceVariant);
    final line = Text.rich(
      TextSpan(
        text: subtitle,
        style: muted.copyWith(color: subtitleColor),
        children: [
          if (detail != null) TextSpan(text: ' · $detail', style: muted),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    if (status == null) return line;
    final color = statusColor ?? cs.onSurfaceVariant;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: line),
        Text(' · ', style: muted),
        Icon(Icons.lock_outline_rounded, size: 12, color: color),
        const SizedBox(width: 3),
        Text(
          status!,
          style: TextStyle(
              fontSize: 12, fontWeight: FontWeight.w500, color: color),
          maxLines: 1,
        ),
      ],
    );
  }
}
