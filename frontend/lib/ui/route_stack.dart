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

  Iterable<Route<dynamic>> _above(Route<dynamic> page) =>
      _routes.skipWhile((r) => r != page).skip(1);

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    final below = previousRoute == null ? -1 : _routes.indexOf(previousRoute);
    _routes.insert(below < 0 ? _routes.length : below + 1, route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _routes.remove(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _routes.remove(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final i = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (newRoute == null) return;
    i < 0 ? _routes.add(newRoute) : _routes[i] = newRoute;
  }
}

/// 整个 App 的导航用这一个，在 main.dart 里登记。
final appRouteStack = RouteStack();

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
