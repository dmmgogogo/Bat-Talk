// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../theme/tg_mac_metrics.dart';
import '../theme/tg_metrics.dart';

/// 标签条的一格。[avatar] 不为空时代替图标；[badge] 大于 0 时显示红点，数量给读屏念。
typedef DesktopTabItem = ({
  IconData icon,
  String label,
  int badge,
  Widget? avatar,
});

/// 电脑上悬浮在中栏底部的标签条：只有图标，文字放在悬停提示和读屏标签里。
class DesktopTabBar extends StatelessWidget {
  const DesktopTabBar({
    super.key,
    required this.currentIndex,
    required this.onTap,
    required this.items,
  });

  final int currentIndex;
  final ValueChanged<int> onTap;
  final List<DesktopTabItem> items;

  @override
  Widget build(BuildContext context) {
    final colors = TgColors.of(context);
    final light = Theme.of(context).brightness == Brightness.light;
    final radius = BorderRadius.circular(TgMac.tabBar / 2);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          TgMac.tabSide, 0, TgMac.tabSide, TgMac.tabBottom),
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            height: TgMac.tabBar,
            padding: const EdgeInsets.all(TgMac.tabInset),
            decoration: BoxDecoration(
              // 浅色时近乎白色，选中块才看得清
              color: light
                  ? Colors.white.withValues(alpha: 0.86)
                  : colors.selected.withValues(alpha: 0.72),
              borderRadius: radius,
            ),
            foregroundDecoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(color: colors.glassBorder, width: Tg.hairline),
            ),
            child: Row(children: [
              for (final (i, item) in items.indexed)
                Expanded(child: _cell(context, i, item)),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _cell(BuildContext context, int index, DesktopTabItem item) {
    final cs = Theme.of(context).colorScheme;
    final selected = index == currentIndex;
    // 合成一项，读屏只念一次
    return MergeSemantics(
        child: Semantics(
      button: true,
      selected: selected,
      value: item.badge > 0 ? '${item.badge}' : null,
      child: Tooltip(
        message: item.label,
        child: Material(
          color: selected
              ? cs.onSurface.withValues(
                  alpha: cs.brightness == Brightness.light ? 0.08 : 0.10)
              : Colors.transparent,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => onTap(index),
            child: Center(
              child: Badge(
                isLabelVisible: item.badge > 0,
                smallSize: 8,
                backgroundColor: const Color(0xFFFF3B30),
                child: item.avatar ??
                    Icon(item.icon,
                        size: TgMac.tabIcon,
                        color: selected ? cs.primary : cs.onSurface),
              ),
            ),
          ),
        ),
      ),
    ));
  }
}
