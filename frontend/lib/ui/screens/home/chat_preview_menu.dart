// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui' show ImageFilter, lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/chat_list_provider.dart';

import '../../desktop/desktop_nav.dart' show DetailTarget;
import '../../theme/tg_metrics.dart';
import 'chat_preview_card.dart';

/// 菜单里的一项。
class ChatMenuAction {
  const ChatMenuAction(this.icon, this.label, this.onTap,
      {this.destructive = false});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  /// 删除类，红色，和前面的隔一条线。
  final bool destructive;
}

/// 照 Telegram iOS 版（440 点宽，3 倍屏）截图量出的尺寸。
abstract final class _M {
  static const double side = 12;
  static const double gap = 10;
  static const double radius = 30;
  static const double menuWidth = 225;
  static const double row = 43;
  static const double menuPadding = 10.5;

  /// 分隔线上下连线一共占的高度，线两端的缩进。
  static const double separator = 21;
  static const double separatorInset = 18;
  static const double iconCenter = 36;
  static const double textStart = 61;
  static const double textSize = 17;

  /// 卡片高和宽之比。
  static const double cardRatio = 1.14;

  /// 平板上卡片不再变宽。
  static const double maxWidth = 460;

  /// 放不下这么高的预览就只显示菜单。
  static const double minCard = 110;
  static const double minCardWidth = 200;
}

/// 长按会话行弹出的预览和菜单（照 Telegram）。[rowContext] 是那一行，从它的位置放大弹出。
///
/// 选中的操作在弹层出栈之后才执行，那时最上面已经是原来的页面。
void showChatPreviewMenu(
  BuildContext rowContext, {
  required DetailTarget target,
  required List<ChatMenuAction> actions,
  required VoidCallback onOpen,
}) {
  final box = rowContext.findRenderObject();
  if (actions.isEmpty || box is! RenderBox || !box.hasSize) return;
  final navigator = Navigator.of(rowContext);
  final overlay = navigator.context.findRenderObject();
  // 震动由行上的 InkWell 长按反馈给出
  closeChatPreview();
  final route = _ChatMenuRoute(
    background: _blurredBackground(box),
    row: box.localToGlobal(Offset.zero, ancestor: overlay) & box.size,
    target: target,
    actions: actions,
    onOpen: onOpen,
    themes: InheritedTheme.capture(
        from: rowContext, to: navigator.context),
    barrierLabel:
        MaterialLocalizations.of(rowContext).modalBarrierDismissLabel,
  );
  _shown = route;
  navigator.push(route);
}

_ChatMenuRoute? _shown;

/// 关掉开着的预览，没有就什么都不做。处理通知点击之前要先关，否则它会盖在新页面下面，
/// 退回来还在。
void closeChatPreview() {
  final route = _shown;
  _shown = null;
  if (route == null || !route.isActive) return;
  route.isCurrent
      ? route.navigator?.pop()
      : route.navigator?.removeRoute(route);
}

/// 模糊强度，和缩图的比例。
const double _sigma = 34;
const double _shrink = 0.25;

/// 弹出那一刻整个屏幕的模糊小图。
///
/// 整屏的 [BackdropFilter] 每一帧都要重算，在预览里滑动时低端安卓会掉帧；
/// 先缩小再模糊，只算一次，后面只是拉伸一张小图。截不到时返回 null，退回实时模糊。
ui.Image? _blurredBackground(RenderObject row) {
  RenderRepaintBoundary? page;
  for (RenderObject? node = row; node != null; node = node.parent) {
    if (node is RenderRepaintBoundary) page = node;
  }
  if (page == null) return null;
  ui.Image? shot;
  try {
    shot = page.toImageSync(pixelRatio: _shrink);
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawImage(
        shot,
        Offset.zero,
        Paint()
          ..imageFilter = ImageFilter.blur(
              sigmaX: _sigma * _shrink,
              sigmaY: _sigma * _shrink,
              tileMode: TileMode.clamp));
    final picture = recorder.endRecording();
    final blurred = picture.toImageSync(shot.width, shot.height);
    picture.dispose();
    return blurred;
  } catch (e) {
    debugPrint('截取背景失败，改用实时模糊: ${e.runtimeType}');
    return null;
  } finally {
    shot?.dispose();
  }
}

class _ChatMenuRoute extends PopupRoute<void> {
  _ChatMenuRoute({
    required this.background,
    required this.row,
    required this.target,
    required this.actions,
    required this.onOpen,
    required this.themes,
    required this.barrierLabel,
  });

  final ui.Image? background;
  final Rect row;
  final DetailTarget target;
  final List<ChatMenuAction> actions;
  final VoidCallback onOpen;
  final CapturedThemes themes;

  @override
  void dispose() {
    if (identical(_shown, this)) _shown = null;
    background?.dispose();
    super.dispose();
  }

  @override
  final String barrierLabel;

  @override
  bool get barrierDismissible => true;

  /// 模糊和变暗自己画，跟着动画走。
  @override
  Color? get barrierColor => null;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 320);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 220);

  @override
  Widget buildPage(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation) =>
      themes.wrap(Consumer(
        builder: (context, ref, child) {
          // 对方删掉对话、群解散、被移出时会话就没了，预览跟着关
          ref.listen(chatRowProvider(target), (_, row) {
            if (row == null && identical(_shown, this)) closeChatPreview();
          });
          return child!;
        },
        child: _page(animation),
      ));

  Widget _page(Animation<double> animation) => _ChatMenuPage(
        background: background,
        animation: animation,
        row: row,
        target: target,
        actions: actions,
        onSelected: (run) {
          // 连点两下只算一次
          if (!isCurrent) return;
          navigator?.pop();
          run();
        },
        onOpen: onOpen,
      );
}

typedef _Layout = ({Rect? card, Rect menu, double scale});

class _ChatMenuPage extends StatefulWidget {
  const _ChatMenuPage({
    required this.background,
    required this.animation,
    required this.row,
    required this.target,
    required this.actions,
    required this.onSelected,
    required this.onOpen,
  });

  final ui.Image? background;
  final Animation<double> animation;
  final Rect row;
  final DetailTarget target;
  final List<ChatMenuAction> actions;
  final ValueChanged<VoidCallback> onSelected;
  final VoidCallback onOpen;

  @override
  State<_ChatMenuPage> createState() => _ChatMenuPageState();
}

class _ChatMenuPageState extends State<_ChatMenuPage> {
  late final _curve = CurvedAnimation(
      parent: widget.animation,
      curve: const Cubic(0.18, 0.9, 0.25, 1),
      reverseCurve: Curves.easeInCubic);

  @override
  void dispose() {
    _curve.dispose();
    super.dispose();
  }

  bool _separated(int i) =>
      i > 0 && widget.actions[i].destructive && !widget.actions[i - 1].destructive;

  /// 菜单先占够自己的高度，剩下的给预览。横屏左右并排。
  _Layout _layout(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safe = MediaQuery.viewPaddingOf(context);
    final scale =
        (MediaQuery.textScalerOf(context).scale(_M.textSize) / _M.textSize)
            .clamp(1.0, 1.5);
    final top = safe.top + 8;
    final bottom = size.height - math.max(safe.bottom, _M.side);
    final height = bottom - top;
    final width = size.width - safe.horizontal - _M.side * 2;
    final menuWidth = math.min(_M.menuWidth * scale, width);
    final separators = [
      for (var i = 0; i < widget.actions.length; i++)
        if (_separated(i)) i
    ].length;
    final menuHeight = math.min(
        widget.actions.length * _M.row * scale +
            separators * _M.separator +
            _M.menuPadding * 2,
        height);

    double centered(double total) {
      final max = math.max(top, bottom - total);
      return (widget.row.center.dy - total / 2).clamp(top, max);
    }

    final beside = width - menuWidth - _M.gap;
    if (size.width > size.height && beside >= _M.minCardWidth) {
      final cardWidth = math.min(beside, _M.maxWidth);
      final cardHeight = math.min(height, cardWidth * _M.cardRatio);
      final left = safe.left +
          _M.side +
          (width - cardWidth - _M.gap - menuWidth) / 2;
      final y = centered(math.max(cardHeight, menuHeight));
      return (
        card: Rect.fromLTWH(left, y, cardWidth, cardHeight),
        menu: Rect.fromLTWH(
            left + cardWidth + _M.gap, y, menuWidth, menuHeight),
        scale: scale,
      );
    }
    final block = math.min(width, _M.maxWidth);
    final left = safe.left + _M.side + (width - block) / 2;
    final cardHeight =
        math.min(height - menuHeight - _M.gap, block * _M.cardRatio);
    final hasCard = cardHeight >= _M.minCard;
    final y =
        centered(menuHeight + (hasCard ? cardHeight + _M.gap : 0));
    return (
      card: hasCard ? Rect.fromLTWH(left, y, block, cardHeight) : null,
      menu: Rect.fromLTWH(left + block - menuWidth,
          hasCard ? y + cardHeight + _M.gap : y, menuWidth, menuHeight),
      scale: scale,
    );
  }

  @override
  Widget build(BuildContext context) {
    final layout = _layout(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final still = MediaQuery.disableAnimationsOf(context);
    final card = layout.card;
    final preview = card == null
        ? null
        : ChatPreviewCard(
            key: const ValueKey('chat_preview_card'),
            target: widget.target,
            onTap: () => widget.onSelected(widget.onOpen),
          );
    final menu = _menu(context, layout.scale);
    return Semantics(
      scopesRoute: true,
      explicitChildNodes: true,
      child: Material(
        type: MaterialType.transparency,
        child: AnimatedBuilder(
          animation: _curve,
          builder: (context, _) {
            final t = _curve.value;
            final move = still ? 1.0 : t;
            return Stack(children: [
              // 不接点击，点空白处落到后面的遮罩上，关掉弹层
              Positioned.fill(
                child: IgnorePointer(child: _backdrop(dark, t)),
              ),
              if (card != null && preview != null)
                _flying(card, Rect.lerp(widget.row, card, move)!, move, t,
                    preview),
              Positioned.fromRect(
                rect: layout.menu,
                child: Transform.scale(
                  scale: lerpDouble(0.25, 1, move)!,
                  alignment: card == null || card.bottom > layout.menu.top
                      ? Alignment.topLeft
                      : Alignment.topRight,
                  child: Opacity(
                      opacity: ((t - 0.15) / 0.6).clamp(0, 1), child: menu),
                ),
              ),
            ]);
          },
        ),
      ),
    );
  }

  Widget _backdrop(bool dark, double t) {
    final tint = ColoredBox(
        color: (dark ? Colors.black : const Color(0xFF10131F))
            .withValues(alpha: (dark ? 0.6 : 0.24) * t));
    final image = widget.background;
    if (image == null) {
      return BackdropFilter(
          filter: ImageFilter.blur(sigmaX: _sigma * t, sigmaY: _sigma * t),
          child: tint);
    }
    return Stack(fit: StackFit.expand, children: [
      RawImage(
        image: image,
        fit: BoxFit.fill,
        filterQuality: FilterQuality.medium,
        opacity: AlwaysStoppedAnimation(t),
      ),
      tint,
    ]);
  }

  /// 从那一行长成卡片。内容一直按最终大小排版，只缩放和裁剪。
  Widget _flying(Rect card, Rect now, double move, double t, Widget child) =>
      Positioned.fromRect(
        rect: now,
        child: Opacity(
          opacity: (t / 0.4).clamp(0, 1),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(_M.radius * move),
            child: OverflowBox(
              alignment: Alignment.topCenter,
              minWidth: card.width,
              maxWidth: card.width,
              minHeight: card.height,
              maxHeight: card.height,
              child: Transform.scale(
                scale: now.width / card.width,
                alignment: Alignment.topCenter,
                child: child,
              ),
            ),
          ),
        ),
      );

  Widget _menu(BuildContext context, double scale) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final radius = BorderRadius.circular(_M.radius);
    return DecoratedBox(
      key: const ValueKey('chat_preview_menu'),
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: const [
          BoxShadow(
              color: Color(0x1F000000), blurRadius: 30, offset: Offset(0, 8)),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                  color: Colors.white.withValues(alpha: dark ? 0.14 : 0.7),
                  width: Tg.hairline),
            ),
            child: Material(
              color: dark ? const Color(0xC72A2A2D) : const Color(0xBAFFFFFF),
              // 只有极端情况（横屏加最大字号）才放不下，那时能滚
              child: SingleChildScrollView(
                primary: false,
                padding:
                    const EdgeInsets.symmetric(vertical: _M.menuPadding),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < widget.actions.length; i++) ...[
                      if (_separated(i))
                        Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: _M.separatorInset,
                              vertical: (_M.separator - 1) / 2),
                          child: SizedBox(
                            height: 1,
                            child: ColoredBox(
                                color: theme.colorScheme.onSurface
                                    .withValues(alpha: 0.14)),
                          ),
                        ),
                      _item(theme, widget.actions[i], scale),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _item(ThemeData theme, ChatMenuAction action, double scale) {
    final color = action.destructive
        ? (theme.brightness == Brightness.dark
            ? const Color(0xFFFF5A52)
            : const Color(0xFFEB4034))
        : theme.colorScheme.onSurface;
    final icon = 23.0 * scale;
    return Semantics(
      button: true,
      child: InkWell(
        onTap: () => widget.onSelected(action.onTap),
        child: SizedBox(
          height: _M.row * scale,
          child: Row(children: [
            SizedBox(width: _M.iconCenter * scale - icon / 2),
            Icon(action.icon, size: icon, color: color),
            SizedBox(
                width: (_M.textStart - _M.iconCenter) * scale - icon / 2),
            Expanded(
              child: Text(
                action.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textScaler: TextScaler.linear(scale),
                style: TextStyle(
                    fontSize: _M.textSize,
                    height: 1.2,
                    letterSpacing: 0,
                    color: color),
              ),
            ),
            SizedBox(width: 14 * scale),
          ]),
        ),
      ),
    );
  }
}
