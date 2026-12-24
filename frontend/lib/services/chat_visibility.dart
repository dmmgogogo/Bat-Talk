// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/widgets.dart';

import '../platform/desktop_caps.dart';

/// 打开着的聊天是不是真的看得见。首页计未读、桌面通知、聊天页上报已读都从这里判断。
///
/// 每个聊天页打开时创建一个，关闭时 [dispose]。被整页盖住时不算看得见：资料页、安全码页、
/// 看图页等（底部弹窗、对话框、菜单不算），电脑上展开的通话浮层（收成条时不算），手机上
/// 在这个聊天页之后打开的通话页。
/// 从通知点开的聊天页在通话页上面，不算被盖住。
class ChatVisibility {
  ChatVisibility({bool Function()? pageCovered})
      : _pageCovered = pageCovered,
        _below = {..._callPages} {
    _current = this;
  }

  /// 上面有没有整页，见 route_stack.dart 的 pageCoverOf。
  final bool Function()? _pageCovered;

  /// 打开这一页时已经在下面的通话页。
  final Set<Object> _below;

  /// 最后打开的聊天页，与 WebSocketService 里正在查看的会话一致。
  static ChatVisibility? _current;

  static final _callPages = <Object>{};
  static bool _callExpanded = false;
  static final _changes = _Changes();

  /// 通话画面出现、收起、关闭，或有页面打开、关闭时通知。可能在页面拆除途中，
  /// 监听者不能直接改界面。
  static Listenable get changes => _changes;

  /// 导航里的页面变了，由 RouteStack 调用。
  static void pagesChanged() => _changes.notify();

  void dispose() {
    if (identical(_current, this)) _current = null;
  }

  /// 被整页或通话画面盖住。
  bool get covered => coveredByCall || (_pageCovered?.call() ?? false);

  bool get coveredByCall =>
      _callExpanded || _callPages.any((page) => !_below.contains(page));

  /// 正在查看的会话被整页或通话画面盖住。
  static bool get currentCovered =>
      _current?.covered ?? (_callExpanded || _callPages.isNotEmpty);

  /// 应用在前台。桌面上窗口隐藏、最小化或失去焦点都不算；还没收到过状态时按在前台处理。
  static bool get inForeground {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  /// 正在查看的会话来消息时算不算当场看到，不算的照常计未读，之后由聊天页补报已读时清掉。
  /// 手机切到后台时仍算，回到前台会重新同步。
  static bool get isViewing =>
      !currentCovered && (!DesktopLayout.enabled || inForeground);

  /// 电脑的通话浮层是否展开着。
  static void setCallExpanded(bool expanded) {
    if (_callExpanded == expanded) return;
    _callExpanded = expanded;
    _changes.notify();
  }

  /// [route] 是不是正开着的通话页。
  static bool isCallRoute(Route<dynamic> route) => _callPages.any((page) =>
      page is State && page.mounted && ModalRoute.of(page.context) == route);

  /// 整页的通话页打开、关闭。
  static void callPageOpened(Object page) {
    if (_callPages.add(page)) _changes.notify();
  }

  static void callPageClosed(Object page) {
    if (_callPages.remove(page)) _changes.notify();
  }
}

class _Changes extends ChangeNotifier {
  void notify() => notifyListeners();
}
