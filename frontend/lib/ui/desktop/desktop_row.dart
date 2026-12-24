// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import '../theme/tg_mac_metrics.dart';
import 'desktop_nav.dart';

/// 列表行在桌面上的附加行为：右栏正开着 [target] 时是蓝底圆角白字（仅双栏），右键和长按弹菜单。
/// 手机原样返回 [child]，组件树不变。
///
/// [onMenu] 的参数是右键或长按的位置（全局坐标）。行自己的 onLongPress 在桌面上要留空，
/// 否则会抢走长按，菜单就不知道该从哪里弹出。
Widget desktopRow({
  required Widget child,
  DetailTarget? target,
  void Function(Offset anchor)? onMenu,
}) =>
    DesktopLayout.enabled
        ? _DesktopRow(target: target, onMenu: onMenu, child: child)
        : child;

class _DesktopRow extends StatelessWidget {
  const _DesktopRow({required this.child, this.target, this.onMenu});

  final Widget child;
  final DetailTarget? target;
  final void Function(Offset anchor)? onMenu;

  @override
  Widget build(BuildContext context) {
    final wide = DesktopNav.isWide(context);
    final color = TgMac.selectedRow(Theme.of(context));
    return GestureDetector(
      onSecondaryTapUp: onMenu == null
          ? null
          : (details) => onMenu!(details.globalPosition),
      onLongPressStart: onMenu == null
          ? null
          : (details) => onMenu!(details.globalPosition),
      child: ValueListenableBuilder<DetailTarget?>(
        valueListenable: DesktopNav.current,
        builder: (context, current, child) {
          final selected = wide && target != null && current == target;
          return Semantics(
            selected: selected ? true : null,
            child: CustomPaint(
              painter: _SelectedPainter(selected ? color : null),
              // 行里的悬停和按下效果画在底色上面
              child: Material(
                type: MaterialType.transparency,
                child: _RowSelection(selected: selected, child: child!),
              ),
            ),
          );
        },
        child: child,
      ),
    );
  }
}

class _RowSelection extends InheritedWidget {
  const _RowSelection({required this.selected, required super.child});

  final bool selected;

  @override
  bool updateShouldNotify(_RowSelection oldWidget) =>
      oldWidget.selected != selected;
}

/// 所在的行是蓝底选中行时文字和图标用的白色，否则为空。
Color? desktopRowForeground(BuildContext context) =>
    context.dependOnInheritedWidgetOfExactType<_RowSelection>()?.selected ??
            false
        ? Colors.white
        : null;

class _SelectedPainter extends CustomPainter {
  _SelectedPainter(this.color);

  final Color? color;

  @override
  void paint(Canvas canvas, Size size) {
    final color = this.color;
    if (color == null) return;
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            (Offset.zero & size).deflate(TgMac.selectedInset),
            const Radius.circular(TgMac.selectedRadius)),
        Paint()..color = color);
  }

  @override
  bool shouldRepaint(_SelectedPainter oldDelegate) =>
      oldDelegate.color != color;
}
