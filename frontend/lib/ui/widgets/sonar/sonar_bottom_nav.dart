// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../theme/tg_metrics.dart';

class SonarNavItem {
  final IconData icon;
  final String label;

  /// 角标数字，0 不显示。
  final int badge;

  /// 没有数字的红点，[badge] 为 0 时才看它。
  final bool dot;

  /// 有就代替 [icon]，选中时外面加一圈主色。自己按 [Tg.navAvatar] 定大小。
  final Widget? avatar;
  const SonarNavItem(
      {required this.icon, required this.label, this.badge = 0, this.dot = false, this.avatar});
}

/// 悬浮胶囊底栏，照 Telegram：毛玻璃、细描边、淡阴影，列表内容可从后面透出
/// （首页 Scaffold 为 extendBody）。选中块比一格稍宽，在各格之间滑动。
class SonarBottomNav extends StatelessWidget {
  final int currentIndex;
  final ValueChanged<int> onTap;
  final List<SonarNavItem> items;

  /// 左右滑动切页时选中块的位置（0 是第一格，可以是小数）。为空时停在 [currentIndex]。
  final double? position;

  const SonarBottomNav({
    super.key,
    required this.currentIndex,
    required this.onTap,
    required this.items,
    this.position,
  });

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final colors = TgColors.of(context);
    const radius = Tg.navHeight / 2;
    final side = DesktopLayout.enabled ? 12.0 : Tg.navSide;
    final bottom = DesktopLayout.enabled ? 12.0 : Tg.navBottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(side, 8, side, bottom),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: dark ? 0.45 : 0.10),
              blurRadius: 24,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(radius),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
            child: Container(
              height: Tg.navHeight,
              decoration: BoxDecoration(
                color: colors.glass.withValues(alpha: 0.82),
                borderRadius: BorderRadius.circular(radius),
                border:
                    Border.all(color: colors.glassBorder, width: Tg.hairline),
              ),
              child: LayoutBuilder(builder: (context, constraints) {
                const extra = Tg.navSelectedExtra;
                final cell =
                    (constraints.maxWidth - Tg.navInset * 2 - extra) /
                        items.length;
                return Stack(children: [
                  AnimatedPositionedDirectional(
                    // 跟手时不能再有动画，否则总慢一截
                    duration: position == null
                        ? const Duration(milliseconds: 240)
                        : Duration.zero,
                    curve: Curves.easeOutCubic,
                    start: Tg.navInset + cell * (position ?? currentIndex),
                    width: cell + extra,
                    top: Tg.navInset - Tg.hairline,
                    bottom: Tg.navInset - Tg.hairline,
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                          color: colors.selected.withValues(alpha: 0.9),
                          shape: const StadiumBorder()),
                    ),
                  ),
                  Positioned.fill(
                    left: Tg.navInset + extra / 2,
                    right: Tg.navInset + extra / 2,
                    child: Row(children: [
                      for (var i = 0; i < items.length; i++)
                        Expanded(
                          child: _NavCell(
                            item: items[i],
                            selected: i == currentIndex,
                            onTap: () => onTap(i),
                          ),
                        ),
                    ]),
                  ),
                ]);
              }),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavCell extends StatelessWidget {
  final SonarNavItem item;
  final bool selected;
  final VoidCallback onTap;

  const _NavCell({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = selected ? cs.primary : cs.onSurface;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        customBorder: const StadiumBorder(),
        child: Column(
          children: [
            // 图标中心离顶边 24，文字中心离顶边 46
            const SizedBox(height: 24 - Tg.navIcon / 2),
            Badge(
              isLabelVisible: item.badge > 0 || item.dot,
              smallSize: 9,
              backgroundColor: const Color(0xFFFF3B30),
              textColor: Colors.white,
              largeSize: 18,
              offset: item.badge > 0 ? const Offset(9, -5) : const Offset(2, -1),
              label: item.badge == 0 ? null : Text(item.badge > 99 ? '99+' : '${item.badge}',
                  textScaler: TextScaler.noScaling,
                  style: const TextStyle(
                      fontSize: 13, height: 1.2, letterSpacing: 0, fontWeight: FontWeight.w400)),
              child: switch (item.avatar) {
                null => Icon(item.icon, size: Tg.navIcon, color: color),
                final avatar => SizedBox.square(
                    dimension: Tg.navIcon,
                    child: Center(
                      child: Container(
                        // 画在头像外面，选中前后头像大小不变
                        foregroundDecoration: ShapeDecoration(
                          shape: CircleBorder(
                            side: BorderSide(
                              color: selected ? color : Colors.transparent,
                              width: Tg.navAvatarRing,
                              strokeAlign: BorderSide.strokeAlignOutside,
                            ),
                          ),
                        ),
                        child: ExcludeSemantics(child: avatar),
                      ),
                    ),
                  ),
              },
            ),
            const SizedBox(height: 2),
            Text(
              item.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                fontSize: Tg.navLabelSize,
                height: 1.2, letterSpacing: 0,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
