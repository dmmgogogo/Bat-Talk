// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../providers/chat_list_provider.dart';
import '../../../desktop/desktop_nav.dart';
import '../../../theme/tg_chat_metrics.dart';
import '../../../theme/tg_metrics.dart';
import '../../../widgets/tg/tg_line_icon.dart';
import 'chat_composer.dart';

/// 手机聊天页的悬浮顶栏：左边返回胶囊带其他会话的未读数，中间名字胶囊，右边头像。
/// 点名字和头像都进资料页。单聊、群聊共用。
class ChatHeader extends StatelessWidget {
  const ChatHeader({
    super.key,
    required this.target,
    required this.title,
    required this.security,
    this.subtitle,
    this.subtitleColor,
    required this.avatar,
    required this.onInfo,
  });

  /// 不含状态栏的高度。
  static const double height = Tg.headerTop + Tg.button;

  /// 当前会话，它的未读不算进返回胶囊。
  final DetailTarget target;
  final String title;

  /// 名字右边的加密状态图标，名字太长时只省略名字。
  final Widget security;
  final String? subtitle;
  final Color? subtitleColor;

  /// 直径 [TgChat.headerAvatar]，为空时留出位置。
  final Widget? avatar;

  /// 为空时不能点（群资料还没加载出来）。
  final VoidCallback? onInfo;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final subtitle = this.subtitle, avatar = this.avatar;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Tg.side, Tg.headerTop, Tg.side, 0),
      child: SizedBox(
        height: Tg.button,
        child: NavigationToolbar(
          middleSpacing: TgChat.titleGap,
          leading: Center(widthFactor: 1, child: _BackCapsule(target)),
          middle: _Tappable(
            onTap: onInfo,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                  minWidth: TgChat.titleMinWidth, minHeight: Tg.button),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: TgChat.titlePadding),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textScaler: TextScaler.noScaling,
                            style: TextStyle(
                                fontSize: Tg.titleSize,
                                height: 1.2,
                                fontWeight: FontWeight.w600,
                                color: cs.onSurface),
                          ),
                        ),
                        const SizedBox(width: 4),
                        security,
                      ],
                    ),
                    if (subtitle != null)
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textScaler: TextScaler.noScaling,
                        style: TextStyle(
                            fontSize: TgChat.titleSubtitleSize,
                            height: 1.2,
                            color: subtitleColor ??
                                TgChatColors.of(context).glassSecondary),
                      ),
                  ],
                ),
              ),
            ),
          ),
          trailing: Center(
            widthFactor: 1,
            child: avatar == null
                ? const SizedBox.square(dimension: Tg.button)
                : _Tappable(
                    onTap: onInfo,
                    child: Padding(
                      padding: const EdgeInsets.all(
                          (Tg.button - TgChat.headerAvatar) / 2),
                      child: avatar,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

class _Tappable extends StatelessWidget {
  const _Tappable({required this.onTap, required this.child});

  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => GlassSurface(
        radius: Tg.button / 2,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(Tg.button / 2),
            onTap: onTap,
            child: child,
          ),
        ),
      );
}

class _BackCapsule extends ConsumerWidget {
  const _BackCapsule(this.target);

  final DetailTarget target;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = Theme.of(context).colorScheme;
    final unread = ref.watch(otherUnreadProvider(target));
    const arrow = 24.0;
    const arrowLeft = TgChat.backArrowCenter - arrow / 2;
    return Tooltip(
      message: MaterialLocalizations.of(context).backButtonTooltip,
      child: Semantics(
        button: true,
        child: _Tappable(
          onTap: () => Navigator.pop(context),
          child: SizedBox(
            height: Tg.button,
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const SizedBox(width: arrowLeft),
              SizedBox(
                width: arrow,
                child: TgLineIcon(Icons.arrow_back_ios_new_rounded,
                    size: 21, color: cs.onSurface),
              ),
              if (unread <= 0)
                const SizedBox(width: Tg.button - arrowLeft - arrow)
              else ...[
                // 圆标盖住箭头右边的留白，离箭头中心 10
                Transform.translate(
                  offset: const Offset(-2, 0),
                  child: Container(
                    height: TgChat.backBadge,
                    constraints:
                        const BoxConstraints(minWidth: TgChat.backBadge),
                    padding:
                        EdgeInsets.symmetric(horizontal: unread > 9 ? 5 : 0),
                    decoration: BoxDecoration(
                      color: cs.onSurface,
                      borderRadius: BorderRadius.circular(TgChat.backBadge / 2),
                    ),
                    child: Center(
                      widthFactor: 1,
                      child: Text(
                        unread > 99 ? '99+' : '$unread',
                        textScaler: TextScaler.noScaling,
                        style: TextStyle(
                            fontSize: TgChat.backBadgeText,
                            height: 1.15,
                            color: cs.surface),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: TgChat.backBadgeRight - 2),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}
