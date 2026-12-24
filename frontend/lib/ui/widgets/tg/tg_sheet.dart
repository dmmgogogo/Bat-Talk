// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../platform/desktop_caps.dart';
import '../../desktop/desktop_nav.dart';
import '../../theme/tg_metrics.dart';
import 'tg_widgets.dart';

/// 弹出一个整页卡片，里面自带一层导航，下级页面在卡片里推入。
///
/// 手机：从底部升起，顶部大圆角，后面那一页缩小露出一点；往下拖顶栏或点右上角关闭。
/// 桌面：右栏中间的对话框（没有双栏或放不下时在窗口中间），点外面或按 Esc 退一级，在第一页时关闭。
/// 卡片在根导航上，里面用 [closeTgSheet] 关掉整张卡片。
///
/// [compact] 只对桌面有效：窄一些、高度跟着内容走，适合只有几个输入框的一页，里面不能再推入页面。
Future<T?> showTgSheet<T>(BuildContext context, WidgetBuilder builder,
    {bool compact = false}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  return navigator.push<T>(_TgSheetRoute<T>(
    builder: builder,
    compact: compact,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
  ));
}

/// 卡片里页面的返回、关闭按钮：能退一级就退一级，已经是第一页就关掉卡片。
/// 不在卡片里时和 [Navigator.maybePop] 一样。
Future<void> backInTgSheet(BuildContext context) async {
  final sheet = context.findAncestorStateOfType<_SheetBodyState>();
  sheet == null ? await Navigator.maybePop(context) : await sheet.back();
}

/// 关掉 [context] 所在的整张卡片；不在卡片里时退出本页。
void closeTgSheet(BuildContext context) {
  final sheet = context.findAncestorStateOfType<_SheetBodyState>();
  sheet == null ? Navigator.pop(context) : sheet.close();
}

class _TgSheetRoute<T> extends PopupRoute<T> {
  _TgSheetRoute(
      {required this.builder,
      required this.compact,
      required this.themes,
      required this.barrierLabel});

  final WidgetBuilder builder;
  final bool compact;
  final CapturedThemes themes;

  @override
  final String barrierLabel;

  @override
  bool get barrierDismissible => true;

  @override
  Color? get barrierColor =>
      DesktopLayout.enabled ? Colors.black38 : Colors.transparent;

  @override
  Duration get transitionDuration =>
      Duration(milliseconds: DesktopLayout.enabled ? 140 : 340);

  /// 手机上后面那一页跟着缩小、变暗。
  @override
  DelegatedTransitionBuilder? get delegatedTransition =>
      DesktopLayout.enabled ? null : _behind;

  static Widget? _behind(BuildContext context, Animation<double> animation,
      Animation<double> secondary, bool allowSnapshotting, Widget? child) {
    return AnimatedBuilder(
      animation: secondary,
      child: child,
      builder: (context, child) {
        final media = MediaQuery.of(context);
        final t = Curves.easeOutCubic.transform(secondary.value);
        final scale = 1 - t * Tg.sheetBehindInset * 2 / media.size.width;
        // 结构不随动画变，后面的页面才不会丢状态
        return ColoredBox(
          color: t == 0 ? Colors.transparent : Colors.black,
          child: Transform.translate(
            offset: Offset(0, t * media.viewPadding.top),
            child: Transform.scale(
              scale: scale,
              alignment: Alignment.topCenter,
              child: ClipRRect(
                borderRadius: BorderRadius.vertical(
                    top: Radius.circular(t * Tg.sheetRadius)),
                child: ColorFiltered(
                  colorFilter: ColorFilter.mode(
                      Colors.black.withValues(alpha: t * 0.275),
                      BlendMode.srcATop),
                  child: child,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget buildPage(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation) =>
      themes.wrap(_SheetBody(route: this, builder: builder));

  double get progress => controller?.value ?? 1;

  void settle() => controller?.forward();

  void drag(double fraction) {
    final c = controller;
    if (c != null) c.value = (c.value - fraction).clamp(0.0, 1.0);
  }

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation,
      Animation<double> secondaryAnimation, Widget child) {
    if (DesktopLayout.enabled) {
      return FadeTransition(opacity: animation, child: child);
    }
    // 拖动时跟手，不能套曲线
    final dragging = navigator?.userGestureInProgress ?? false;
    return SlideTransition(
      position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(
          dragging
              ? animation
              : CurvedAnimation(
                  parent: animation, curve: Curves.easeOutCubic)),
      child: child,
    );
  }
}

class _SheetBody extends StatefulWidget {
  const _SheetBody({required this.route, required this.builder});

  final _TgSheetRoute<dynamic> route;
  final WidgetBuilder builder;

  @override
  State<_SheetBody> createState() => _SheetBodyState();
}

class _SheetBodyState extends State<_SheetBody> {
  final _nested = GlobalKey<NavigatorState>();
  bool _dragging = false;

  void close() {
    final route = widget.route;
    if (route.isCurrent) {
      route.navigator?.pop();
    } else if (route.isActive) {
      route.navigator?.removeRoute(route);
    }
  }

  /// 第一页也先问它自己：建群的第二步要退回选人，不能直接关掉。
  Future<void> back() async {
    final handled = await _nested.currentState?.maybePop() ?? false;
    if (!handled && mounted) close();
  }

  void _dragEnd(double velocity, double height) {
    if (!_dragging) return;
    _dragging = false;
    final route = widget.route;
    route.navigator?.didStopUserGesture();
    final value = route.progress;
    if (velocity > 700 || (velocity > -300 && value < 0.7)) {
      close();
    } else {
      route.settle();
    }
  }

  /// 双栏时右栏的左边。按整个窗口居中会贴着左栏的边，看起来偏左。
  static double _paneLeft(Size window, double width) {
    final box = DesktopNav.detailKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return 0;
    final left = box.localToGlobal(Offset.zero).dx;
    return window.width - left >= width + 40 ? left : 0;
  }

  @override
  Widget build(BuildContext context) {
    final desktop = DesktopLayout.enabled;
    final media = MediaQuery.of(context);
    final size = media.size;
    final compact = desktop && widget.route.compact;
    final width = compact ? Tg.compactDialog : Tg.dialog.width;
    final page = MediaQuery(
      data: desktop
          ? media.copyWith(
              padding: EdgeInsets.zero,
              viewPadding: EdgeInsets.zero,
              viewInsets: EdgeInsets.zero)
          : media.removePadding(removeTop: true),
      child: TgSheetScope(
        child: compact
            ? SingleChildScrollView(child: widget.builder(context))
            : Navigator(
                key: _nested,
                onGenerateRoute: (settings) => MaterialPageRoute<void>(
                    settings: settings, builder: widget.builder),
              ),
      ),
    );
    final colors = TgColors.of(context);
    // 系统返回键先退卡片里的下级页面
    return NavigatorPopHandler(
      onPopWithResult: (_) => _nested.currentState?.maybePop(),
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): back},
        child: desktop
            ? Padding(
                padding: EdgeInsets.only(left: _paneLeft(size, width)),
                child: Center(
                  child: Container(
                    width: math.min(width, size.width - 40),
                    height: compact
                        ? null
                        : math.min(Tg.dialog.height, size.height - 60),
                    constraints: BoxConstraints(maxHeight: size.height - 60),
                    child: Material(
                      color: colors.sheet,
                      elevation: 16,
                      surfaceTintColor: Colors.transparent,
                      borderRadius: BorderRadius.circular(Tg.dialogRadius),
                      clipBehavior: Clip.antiAlias,
                      child: page,
                    ),
                  ),
                ),
              )
            : Padding(
                padding: EdgeInsets.only(top: media.padding.top + Tg.sheetGap),
                child: Stack(children: [
                  Positioned.fill(
                    child: Material(
                      color: colors.sheet,
                      borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(Tg.sheetRadius)),
                      clipBehavior: Clip.antiAlias,
                      child: page,
                    ),
                  ),
                  // 只有顶栏中间能拖，两边是按钮，下面是列表
                  Positioned(
                    top: 0,
                    left: 96,
                    right: 130,
                    height: Tg.sheetHeaderTop + Tg.button,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onVerticalDragStart: (_) {
                        _dragging = true;
                        widget.route.navigator?.didStartUserGesture();
                      },
                      onVerticalDragUpdate: (d) =>
                          widget.route.drag(d.primaryDelta! / size.height),
                      onVerticalDragEnd: (d) =>
                          _dragEnd(d.primaryVelocity ?? 0, size.height),
                      onVerticalDragCancel: () => _dragEnd(0, size.height),
                    ),
                  ),
                ]),
              ),
      ),
    );
  }

  @override
  void dispose() {
    if (_dragging) widget.route.navigator?.didStopUserGesture();
    super.dispose();
  }
}
