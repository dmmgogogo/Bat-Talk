// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:ui' show ColorFilter, ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../platform/desktop_caps.dart';
import '../../../../services/desktop_prefs.dart';
import '../../../desktop/chat_drop_region.dart';
import '../../../desktop/desktop_nav.dart';
import '../../../theme/tg_chat_metrics.dart';
import '../../../theme/tg_mac_metrics.dart';

/// 电脑浅色皮肤的玻璃盖多少白。
const double kMacGlassAlpha = 0.80;

/// 参照 Telegram（iOS 26）的玻璃底：背景模糊 + 半透明白 + 细白描边 + 极淡投影。
/// 聊天页的悬浮顶栏、加密提示条和输入栏控件共用。
///
/// 电脑浅色皮肤更透：盖的白少一些，描边更亮。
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

  /// 把后面的颜色加浓再盖白，背景的颜色才透得出来，不会发灰（量自 Telegram Mac 版）。
  static const _vivid = ColorFilter.matrix([
    1.630, -0.572, -0.058, 0, 0, //
    -0.170, 1.228, -0.058, 0, 0, //
    -0.170, -0.572, 1.742, 0, 0, //
    0, 0, 0, 1, 0, //
  ]);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final clear = DesktopLayout.enabled && !dark;
    final blur = ImageFilter.blur(sigmaX: 18, sigmaY: 18);
    final shape = circle ? BoxShape.circle : BoxShape.rectangle;
    final borderRadius = circle ? null : BorderRadius.circular(radius);
    final glass = BackdropFilter(
      filter: clear ? ImageFilter.compose(outer: _vivid, inner: blur) : blur,
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: shape,
          borderRadius: borderRadius,
          color: theme.colorScheme.surface
              .withValues(alpha: clear ? kMacGlassAlpha : (dark ? 0.72 : 0.80)),
          border: Border.all(
            color: Colors.white
                .withValues(alpha: clear ? 0.9 : (dark ? 0.10 : 0.65)),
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
  static const double headerSize = TgMac.chatButton;

  /// 桌面顶栏一行占的高度。
  static const double headerRow = TgMac.chatInset + headerSize;

  /// 手机：离左右、底边 8；上面 6，再加气泡自己的间距。
  static EdgeInsets get padding => DesktopLayout.enabled
      ? const EdgeInsets.fromLTRB(
          TgMac.chatInset, 2, TgMac.chatInset, TgMac.chatInset)
      : const EdgeInsets.fromLTRB(TgChat.inputSide,
          TgChat.inputTop - TgChat.bubbleGap, TgChat.inputSide, TgChat.inputSide);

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

  /// 桌面的表情面板：浮在消息上面、输入栏右上方的圆角卡片，不把输入栏顶上去。
  /// 放在消息区的 Stack 里；手机的面板在输入栏下面，不用它。
  static Widget floatingPanel(BuildContext context, Widget child) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final radius = BorderRadius.circular(TgMac.cardRadius);
    return Positioned(
      left: TgMac.chatInset,
      right: TgMac.chatInset,
      bottom: 6,
      child: Align(
        alignment: Alignment.bottomRight,
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Container(
            decoration: BoxDecoration(borderRadius: radius, boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: dark ? 0.5 : 0.18),
                blurRadius: 24,
                offset: const Offset(0, 6),
              ),
            ]),
            foregroundDecoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                  color: (dark ? Colors.white : Colors.black)
                      .withValues(alpha: dark ? 0.12 : 0.06),
                  width: 0.5),
            ),
            child: ClipRRect(borderRadius: radius, child: child),
          ),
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
  /// 桌面：回车发送，Shift+回车换行（可在「通用」里改成 ⌘+回车发送、回车换行），Esc 先收表情面板再关会话，⌘V 有文件或图片时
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
                    fontSize: desktop ? TgMac.message : TgChat.inputTextSize, height: 1.25),
                decoration: InputDecoration(
                  hintText: hintText,
                  hintStyle: TextStyle(
                      fontSize: desktop ? TgMac.message : TgChat.inputTextSize,
                      height: 1.25,
                      color: TgChatColors.forTheme(theme).glassSecondary),
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  isDense: true,
                  contentPadding: EdgeInsets.fromLTRB(
                      TgChat.inputPadding, desktop ? 11.875 : 9, 4, desktop ? 11.875 : 9),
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
    final key = event.logicalKey;
    final isReturn = key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    // 每次按键现读，改了设置后已经打开的输入框也跟着变
    final commandReturn = isReturn && DesktopPref.commandReturn.isOn;
    if (commandReturn &&
        keyboard.isMetaPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed) {
      if (event is KeyDownEvent) widget.onSubmitted();
      return KeyEventResult.handled;
    }
    if (keyboard.isMetaPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed) {
      return KeyEventResult.ignored;
    }
    if (isReturn) {
      if (commandReturn || keyboard.isShiftPressed) {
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

/// 桌面聊天页的顶栏：头像、名字和状态放在一个靠左的玻璃胶囊里，点击看资料；
/// 右边一个胶囊放操作按钮。
/// 单栏时左边多一个返回键。单聊、群聊共用。
class ChatDesktopHeader extends StatelessWidget {
  const ChatDesktopHeader({
    super.key,
    this.backButton,
    required this.avatar,
    required this.title,
    required this.security,
    required this.subtitle,
    this.subtitleColor,
    this.onTap,
    this.actions = const [],
  });

  /// 传 null 不显示，见 DesktopNav.showBackButton。
  final Widget? backButton;
  final Widget avatar;
  final String title;

  /// 名字右边的加密状态图标，名字太长时只省略名字。
  final Widget security;
  final String subtitle;

  /// 默认 [TgChatColors.glassSecondary]（在线时传 glassAccent）。
  final Color? subtitleColor;

  final VoidCallback? onTap;

  /// 右边胶囊里的按钮，用 [ChatHeaderAction]，最后一个是菜单。窄到放不下名字时只留
  /// 菜单，其余的菜单里也有。
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const radius = ChatComposerStyle.headerSize / 2;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          TgMac.chatInset, TgMac.chatInset, TgMac.chatInset, 0),
      child: LayoutBuilder(builder: (context, constraints) {
        final room = constraints.maxWidth -
            (backButton == null
                ? 0
                : ChatComposerStyle.headerSize + TgMac.chatGap) -
            (this.actions.length * ChatComposerStyle.headerSize +
                8 +
                TgMac.chatGap);
        final actions = room < TgMac.headerPill && this.actions.isNotEmpty
            ? [this.actions.last]
            : this.actions;
        return Row(
        children: [
          if (backButton != null) ...[backButton!, const SizedBox(width: TgMac.chatGap)],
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
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                          minWidth: TgMac.headerPill,
                          minHeight: ChatComposerStyle.headerSize,
                          maxHeight: ChatComposerStyle.headerSize),
                      child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                            width: (ChatComposerStyle.headerSize -
                                    TgMac.headerAvatar) /
                                2),
                        avatar,
                        const SizedBox(width: 8),
                        Flexible(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      title,
                                      style: TextStyle(
                                        fontSize: 13,
                                        height: 1.2,
                                        fontWeight: FontWeight.w600,
                                        color: cs.onSurface,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  security,
                                ],
                              ),
                              Text(
                                subtitle,
                                style: TextStyle(
                                    fontSize: 11,
                                    height: 1.25,
                                    color: subtitleColor ??
                                        TgChatColors.of(context)
                                            .glassSecondary),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 16),
                      ],
                    ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (actions.isNotEmpty) ...[
            const SizedBox(width: TgMac.chatGap),
            GlassSurface(
              radius: radius,
              child: Material(
                type: MaterialType.transparency,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(mainAxisSize: MainAxisSize.min, children: actions),
                ),
              ),
            ),
          ],
        ],
      );
      }),
    );
  }
}

/// 顶栏右边胶囊里的一个按钮。[onPressed] 收到按钮右下角的位置，菜单贴着它弹出。
class ChatHeaderAction extends StatelessWidget {
  const ChatHeaderAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final void Function(Offset anchor) onPressed;

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: ChatComposerStyle.headerSize,
        child: IconButton(
          padding: EdgeInsets.zero,
          tooltip: tooltip,
          icon: Icon(icon,
              size: 23, color: Theme.of(context).colorScheme.onSurface),
          onPressed: () {
            final box = context.findRenderObject()! as RenderBox;
            onPressed(
                box.localToGlobal(box.size.bottomRight(const Offset(0, 6))));
          },
        ),
      );
}
