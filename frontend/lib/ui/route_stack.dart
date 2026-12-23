import 'package:flutter/widgets.dart';

import '../platform/desktop_caps.dart';
import '../services/chat_visibility.dart';

/// 记下一个导航里现在有哪些页面，从下到上。Navigator 自己不提供这个列表。
class RouteStack extends NavigatorObserver {
  final _routes = <Route<dynamic>>[];

  /// [page] 和它上面、通话页下面的所有页面，从上到下。
  List<Route<dynamic>> _belowCall(Route<dynamic> page) => _routes
      .skipWhile((r) => r != page)
      .takeWhile((r) => !ChatVisibility.isCallRoute(r))
      .toList()
      .reversed
      .toList();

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

/// 关掉 [context] 所在的聊天页，连同盖在上面的下级页、弹窗。
/// [covered] 是正被通话画面盖着：手机上通话页也在同一个导航里，不能动它。
void closeChatPage(BuildContext context, {required bool covered}) {
  final page = ModalRoute.of(context);
  if (page == null || !page.isActive) return;
  final navigator = Navigator.of(context);
  if (covered && !DesktopLayout.enabled) {
    final stack =
        navigator.widget.observers.whereType<RouteStack>().firstOrNull;
    for (final route in stack?._belowCall(page) ?? [page]) {
      if (route.isActive) navigator.removeRoute(route);
    }
    return;
  }
  navigator.popUntil((r) => r == page);
  navigator.pop();
}
