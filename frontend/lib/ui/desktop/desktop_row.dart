import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import 'desktop_nav.dart';

/// 列表行在桌面上的附加行为：右栏正开着 [target] 时加底色（仅双栏），右键弹菜单。
/// 手机原样返回 [child]，组件树不变。
///
/// [onMenu] 与长按共用一个处理函数，参数是右键位置（全局坐标）。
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
    final selectedColor =
        Theme.of(context).colorScheme.primary.withValues(alpha: 0.12);
    return GestureDetector(
      onSecondaryTapUp: onMenu == null
          ? null
          : (details) => onMenu!(details.globalPosition),
      child: ValueListenableBuilder<DetailTarget?>(
        valueListenable: DesktopNav.current,
        // 用 Material 上底色，行里的悬停和按下效果才画在底色上面
        builder: (context, current, child) => Material(
          color: wide && target != null && current == target
              ? selectedColor
              : Colors.transparent,
          child: child,
        ),
        child: child,
      ),
    );
  }
}
