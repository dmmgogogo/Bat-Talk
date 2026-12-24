// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import '../route_stack.dart';

/// 操作菜单（方案 1.6）。
///
/// 手机：参数转给 showModalBottomSheet，[anchor] 不用；默认按圆角裁剪，
/// 第一行按下时的底色不会露出圆角外。
/// 桌面：在 [anchor]（全局坐标，右键位置）处弹出宽 260 的卡片，内容是同一个
/// [builder]；[anchor] 为 null 时居中。卡片在根导航上，关闭要用 builder 给的
/// context 调 Navigator.pop。点卡片外或按 Esc 关闭（[isDismissible] 为 false 时不关）。
/// 桌面只认 [isDismissible]、[barrierLabel]、[routeSettings]、[requestFocus]，
/// 其余是底部弹层的样式。
Future<T?> showAdaptiveSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Offset? anchor,
  Color? backgroundColor,
  String? barrierLabel,
  double? elevation,
  ShapeBorder? shape,
  Clip? clipBehavior,
  BoxConstraints? constraints,
  Color? barrierColor,
  bool isScrollControlled = false,
  double scrollControlDisabledMaxHeightRatio = 9.0 / 16.0,
  bool useRootNavigator = false,
  bool isDismissible = true,
  bool enableDrag = true,
  bool? showDragHandle,
  bool useSafeArea = false,
  RouteSettings? routeSettings,
  AnimationController? transitionAnimationController,
  Offset? anchorPoint,
  AnimationStyle? sheetAnimationStyle,
  bool? requestFocus,
}) {
  if (DesktopLayout.enabled) {
    final navigator = Navigator.of(context, rootNavigator: true);
    return navigator.push<T>(_MenuCardRoute<T>(
      builder: builder,
      anchor: anchor,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      barrierDismissible: isDismissible,
      barrierLabel: barrierLabel ??
          MaterialLocalizations.of(context).modalBarrierDismissLabel,
      settings: routeSettings ?? OwnedRoute.of(context),
      requestFocus: requestFocus,
    ));
  }
  return showModalBottomSheet<T>(
    context: context,
    builder: (context) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: builder(context),
    ),
    backgroundColor: backgroundColor,
    barrierLabel: barrierLabel,
    elevation: elevation,
    shape: shape,
    clipBehavior: clipBehavior ?? Clip.antiAlias,
    constraints: constraints,
    barrierColor: barrierColor,
    isScrollControlled: isScrollControlled,
    scrollControlDisabledMaxHeightRatio: scrollControlDisabledMaxHeightRatio,
    useRootNavigator: useRootNavigator,
    isDismissible: isDismissible,
    enableDrag: enableDrag,
    showDragHandle: showDragHandle,
    useSafeArea: useSafeArea,
    routeSettings: routeSettings,
    transitionAnimationController: transitionAnimationController,
    anchorPoint: anchorPoint,
    sheetAnimationStyle: sheetAnimationStyle,
    requestFocus: requestFocus,
  );
}

/// 桌面的菜单卡片：根导航上的透明遮罩，卡片贴着右键位置，放不下时往回翻。
class _MenuCardRoute<T> extends PopupRoute<T> {
  _MenuCardRoute({
    required this.builder,
    required this.anchor,
    required this.themes,
    required this.barrierDismissible,
    required this.barrierLabel,
    super.settings,
    super.requestFocus,
  });

  final WidgetBuilder builder;
  final Offset? anchor;
  final CapturedThemes themes;

  @override
  final bool barrierDismissible;

  @override
  final String? barrierLabel;

  @override
  Color? get barrierColor => null;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 120);

  @override
  Widget buildPage(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation) =>
      CustomSingleChildLayout(
        delegate: _MenuCardLayout(anchor),
        child: themes.wrap(Builder(builder: _buildCard)),
      );

  Widget _buildCard(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      elevation: 8,
      color: theme.colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: theme.colorScheme.outlineVariant, width: 0.5),
      ),
      // 菜单内容按手机底部弹层写的，这里只把列表行收紧成菜单的高度
      child: ListTileTheme.merge(
        dense: true,
        minTileHeight: 36,
        minVerticalPadding: 4,
        minLeadingWidth: 20,
        horizontalTitleGap: 10,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14),
        child: IconTheme.merge(
          data: const IconThemeData(size: 18),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Builder(builder: builder),
          ),
        ),
      ),
    );
  }

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation, Widget child) =>
      FadeTransition(opacity: animation, child: child);
}

class _MenuCardLayout extends SingleChildLayoutDelegate {
  _MenuCardLayout(this.anchor);

  static const double _width = 260;
  static const double _margin = 8;

  final Offset? anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        minWidth: math.min(_width, constraints.maxWidth),
        maxWidth: math.min(_width, constraints.maxWidth),
        maxHeight: math.max(0, constraints.maxHeight - _margin * 2),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final at = anchor;
    if (at == null) {
      return Offset((size.width - childSize.width) / 2,
          (size.height - childSize.height) / 2);
    }
    double fit(double start, double child, double total) {
      final flipped = start + child + _margin > total ? start - child : start;
      return flipped.clamp(
          _margin, math.max(_margin, total - child - _margin));
    }

    return Offset(fit(at.dx, childSize.width, size.width),
        fit(at.dy, childSize.height, size.height));
  }

  @override
  bool shouldRelayout(_MenuCardLayout oldDelegate) =>
      oldDelegate.anchor != anchor;
}
