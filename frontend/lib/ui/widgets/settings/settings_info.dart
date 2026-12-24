// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import 'settings_list.dart';

/// 资料页的内容宽度上限，与右栏其他页面一致。
double get kInfoContentWidth =>
    DesktopLayout.enabled ? TgMac.infoWidth : 560;

/// 资料页的大头像、名字、副标题。设置主页和各资料页共用。
class InfoHeader extends StatelessWidget {
  const InfoHeader({
    super.key,
    required this.avatar,
    required this.name,
    this.subtitle,
    this.subtitleColor,
  });

  /// 直径 [TgChat.infoAvatar]。
  final Widget avatar;
  final String name;
  final String? subtitle;
  final Color? subtitleColor;

  @override
  Widget build(BuildContext context) {
    final subtitle = this.subtitle;
    return Column(children: [
      avatar,
      SizedBox(height: TgChat.infoNameTop),
      Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: TgChat.infoNameSize,
          height: TgChat.infoNameLine / TgChat.infoNameSize,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.onSurface,
        ),
      ),
      if (subtitle != null)
        Text(
          subtitle,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: TgChat.infoSubtitleSize,
            height: TgChat.infoSubtitleLine / TgChat.infoSubtitleSize,
            color: subtitleColor ?? TgColors.of(context).secondary,
          ),
        ),
    ]);
  }
}

/// 资料页的一个操作按钮。[onTap] 收到按钮自己的 context，桌面菜单贴着它弹出。
typedef InfoAction = ({
  IconData icon,
  String label,
  void Function(BuildContext button) onTap,
});

/// 头像下面的一排操作按钮。手机平分宽度，电脑是居中的圆形按钮，文字在下面。
class InfoActions extends StatelessWidget {
  const InfoActions(this.actions, {super.key});

  final List<InfoAction> actions;

  @override
  Widget build(BuildContext context) {
    if (DesktopLayout.enabled) return _circles(context);
    final cs = Theme.of(context).colorScheme;
    return Row(children: [
      for (final (i, action) in actions.indexed) ...[
        if (i > 0) const SizedBox(width: TgChat.actionGap),
        Expanded(
          child: Builder(
            builder: (button) => Material(
              color: SettingsColors.card(context),
              borderRadius: BorderRadius.circular(TgChat.actionRadius),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => action.onTap(button),
                child: ConstrainedBox(
                  constraints:
                      const BoxConstraints(minHeight: TgChat.actionHeight),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(action.icon,
                            size: TgChat.actionIcon, color: cs.primary),
                        const SizedBox(height: 3),
                        Text(
                          action.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: TgChat.actionLabelSize,
                              height: 1.2,
                              fontWeight: FontWeight.w500,
                              color: cs.primary),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ]);
  }

  Widget _circles(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    return Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      for (final action in actions)
        SizedBox(
          width: TgMac.infoActionSpacing,
          // 圆和文字是同一个按钮
          child: Builder(
            builder: (button) => Material(
              type: MaterialType.transparency,
              child: InkWell(
                onTap: () => action.onTap(button),
                borderRadius: BorderRadius.circular(12),
                child: Column(children: [
                  Container(
                    width: TgMac.infoAction,
                    height: TgMac.infoAction,
                    decoration: BoxDecoration(
                      color: cs.onSurface.withValues(alpha: 0.06),
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: colors.glassBorder, width: Tg.hairline),
                    ),
                    child: Icon(action.icon, size: 23, color: cs.onSurface),
                  ),
                  const SizedBox(height: 6),
                  Text(action.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12,
                          height: 16 / 12,
                          fontWeight: FontWeight.w500,
                          color: cs.onSurface)),
                ]),
              ),
            ),
          ),
        ),
    ]);
  }
}

/// 资料页的骨架：返回键浮在内容上，往上滚过头像后顶栏中间显示名字。
/// [slivers] 的左右留白由这里加。
class InfoPage extends StatefulWidget {
  const InfoPage({
    super.key,
    required this.title,
    required this.header,
    this.actions = const [],
    required this.slivers,
    this.onRefresh,
  });

  final String title;
  final Widget header;
  final List<InfoAction> actions;
  final List<Widget> slivers;
  final RefreshCallback? onRefresh;

  @override
  State<InfoPage> createState() => _InfoPageState();
}

class _InfoPageState extends State<InfoPage> {
  final _scroll = ScrollController();
  final _collapsed = ValueNotifier(false);

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() => _collapsed.value =
        _scroll.offset > TgChat.infoAvatarTop + TgChat.infoAvatar);
  }

  @override
  void dispose() {
    _scroll.dispose();
    _collapsed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final background = SettingsColors.background(context);
    final safe = MediaQuery.paddingOf(context);
    final canPop = ModalRoute.of(context)?.impliesAppBarDismissal ?? false;
    final desktop = DesktopLayout.enabled;
    final backTop =
        safe.top + (desktop ? TgMac.chatInset : Tg.headerTop);
    final barHeight =
        backTop + (desktop ? TgMac.chatButton : Tg.buttonSize);
    return Scaffold(
      backgroundColor: background,
      body: LayoutBuilder(builder: (context, constraints) {
        final side =
            math.max(Tg.side, (constraints.maxWidth - kInfoContentWidth) / 2);
        final list = CustomScrollView(
          controller: _scroll,
          physics: widget.onRefresh == null
              ? null
              : const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                  side, safe.top + TgChat.infoAvatarTop, side, 0),
              sliver: SliverToBoxAdapter(child: widget.header),
            ),
            SliverToBoxAdapter(
              child: widget.actions.isEmpty
                  ? SizedBox(height: TgChat.infoCardTop)
                  : Padding(
                      padding: EdgeInsets.fromLTRB(side, TgChat.infoActionsTop,
                          side, TgChat.actionsBottom),
                      child: InfoActions(widget.actions),
                    ),
            ),
            for (final sliver in widget.slivers)
              SliverPadding(
                padding: EdgeInsets.symmetric(horizontal: side),
                sliver: sliver,
              ),
            SliverToBoxAdapter(child: SizedBox(height: safe.bottom + 28)),
          ],
        );
        final refresh = widget.onRefresh;
        return SettingsGap(
          gap: Tg.cardGap,
          child: Stack(children: [
            Positioned.fill(
              child: refresh == null
                  ? list
                  : RefreshIndicator(
                      onRefresh: refresh, edgeOffset: barHeight, child: list),
            ),
            // 内容滚到顶栏下面时渐隐
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: barHeight + 10,
              child: ValueListenableBuilder(
                valueListenable: _collapsed,
                builder: (context, collapsed, child) => IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: collapsed ? 1 : 0,
                    duration: const Duration(milliseconds: 160),
                    // 看不见时读屏也不要念第二遍名字
                    child:
                        ExcludeSemantics(excluding: !collapsed, child: child),
                  ),
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0, 0.85, 1],
                      colors: [
                        background,
                        background,
                        background.withValues(alpha: 0),
                      ],
                    ),
                  ),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                        72, backTop, 72, 10),
                    child: Center(
                      child: _CollapsedTitle(widget.title),
                    ),
                  ),
                ),
              ),
            ),
            if (canPop)
              Positioned(
                top: backTop,
                left: desktop ? TgMac.chatInset : Tg.side,
                child: const SettingsBackButton(),
              ),
          ]),
        );
      }),
    );
  }
}

class _CollapsedTitle extends StatelessWidget {
  const _CollapsedTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) => Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
            fontSize:
                DesktopLayout.enabled ? TgMac.titleSize : Tg.titleSize,
            height: 1.2,
            fontWeight: FontWeight.w600,
            color: Theme.of(context).colorScheme.onSurface),
      );
}

/// 桌面菜单的弹出位置：贴在 [button] 右下角。手机返回空，用底部弹层。
Offset? menuAnchor(BuildContext button) {
  if (!DesktopLayout.enabled) return null;
  final box = button.findRenderObject()! as RenderBox;
  return box.localToGlobal(box.size.bottomRight(const Offset(0, 6)));
}
