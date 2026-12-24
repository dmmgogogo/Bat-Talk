// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/widgets.dart';

import '../services/chat_visibility.dart';

/// 不属于下面那一页的路由：来电框、通话页、另一个聊天页、身份异常、升级提示等。
/// 关聊天页时遇到它就停，它和它上面的都不动。
class IndependentRoute extends RouteSettings {
  const IndependentRoute();

  static bool matches(Route<dynamic> route) =>
      route.settings is IndependentRoute || ChatVisibility.isCallRoute(route);
}

/// 由 [owner] 这一页打开的下级页和弹窗。电脑上弹窗在根导航上，靠它跟着页面一起关。
class OwnedRoute extends RouteSettings {
  const OwnedRoute(this.owner);

  final Route<dynamic> owner;

  /// 从 [context] 所在的页面打开。下级页再打开的，仍算在最初那一页名下。
  static OwnedRoute? of(BuildContext context) {
    final route = ModalRoute.of(context);
    if (route == null) return null;
    final settings = route.settings;
    return settings is OwnedRoute ? settings : OwnedRoute(route);
  }
}

/// 记下一个导航里现在有哪些页面，从下到上。Navigator 自己不提供这个列表。
class RouteStack extends NavigatorObserver {
  final _routes = <Route<dynamic>>[];

  static RouteStack? _of(NavigatorState navigator) =>
      navigator.widget.observers.whereType<RouteStack>().firstOrNull;

  /// [context] 在哪个路由里。
  Route<dynamic>? _containing(BuildContext context) {
    final contents = {
      for (final route in _routes)
        if (route is ModalRoute && route.subtreeContext != null)
          route.subtreeContext!: route
    };
    Route<dynamic>? found = contents[context];
    if (found == null) {
      context.visitAncestorElements((element) {
        found = contents[element];
        return found == null;
      });
    }
    return found;
  }

  Iterable<Route<dynamic>> _above(Route<dynamic> page) =>
      _routes.skipWhile((r) => r != page).skip(1);

  /// [route] 上面有没有盖着整页。
  bool pageAbove(Route<dynamic> route) =>
      _above(route).any((r) => r is PageRoute);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final below = previousRoute == null ? -1 : _routes.indexOf(previousRoute);
    _routes.insert(below < 0 ? _routes.length : below + 1, route);
    ChatVisibility.pagesChanged();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remove(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remove(route);

  void _remove(Route<dynamic> route) {
    _routes.remove(route);
    ChatVisibility.pagesChanged();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final i = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (newRoute == null) return;
    i < 0 ? _routes.add(newRoute) : _routes[i] = newRoute;
    ChatVisibility.pagesChanged();
  }
}

/// 整个 App 的导航用这一个，在 main.dart 里登记。
final appRouteStack = RouteStack();

/// 返回一个函数，问 [context] 所在的页面现在有没有被整页盖住。底部弹窗、对话框、菜单不算。
///
/// 一次找好所在的路由再反复问：不建立依赖，页面拆除途中也能问。电脑的聊天页在右栏的
/// 导航里，盖住整个窗口的页面在根导航上，所以一层层往外都要看。
bool Function() pageCoverOf(BuildContext context) {
  final pages = <(RouteStack, Route<dynamic>)>[];
  BuildContext? inner = context;
  while (inner != null) {
    final navigator = inner.findAncestorStateOfType<NavigatorState>();
    if (navigator == null) break;
    final stack = RouteStack._of(navigator);
    final page = stack?._containing(inner);
    if (stack != null && page != null) pages.add((stack, page));
    inner = navigator.context;
  }
  return () => pages.any((entry) => entry.$1
      ._above(entry.$2)
      .any((route) => route is PageRoute && route.opaque));
}

/// [context] 所在的页面上面盖着不属于它的页面。
bool hasIndependentAbove(BuildContext context) {
  final page = ModalRoute.of(context);
  if (page == null) return false;
  return RouteStack._of(Navigator.of(context))
          ?._above(page)
          .any(IndependentRoute.matches) ??
      false;
}

/// 关掉 [context] 所在的聊天页，连同从它打开的下级页、弹窗。
/// 盖在上面的来电框、通话页、另一个聊天页等（[IndependentRoute]）留着，返回时不会再露出本页。
void closeChatPage(BuildContext context) {
  final page = ModalRoute.of(context);
  if (page == null || !page.isActive) return;
  final navigator = Navigator.of(context);
  final root = Navigator.of(context, rootNavigator: true);
  if (root != navigator) {
    // 电脑：聊天页在右栏的导航里，它打开的弹窗在根导航上
    for (final route in [...?RouteStack._of(root)?._routes]) {
      if (_ownedBy(route, page) && route.isActive) root.removeRoute(route);
    }
  }
  final above = [...?RouteStack._of(navigator)?._above(page)];
  final kept = above.indexWhere(IndependentRoute.matches);
  if (kept < 0) {
    navigator.popUntil((r) => r == page);
    navigator.pop();
    return;
  }
  final own = [
    page,
    ...above.take(kept),
    ...above.skip(kept).where((r) => _ownedBy(r, page)),
  ];
  for (final route in own.reversed) {
    if (route.isActive) navigator.removeRoute(route);
  }
}

bool _ownedBy(Route<dynamic> route, Route<dynamic> page) {
  final settings = route.settings;
  return settings is OwnedRoute && settings.owner == page;
}
