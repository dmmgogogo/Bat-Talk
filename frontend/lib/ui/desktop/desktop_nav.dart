// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../main.dart' show navigatorKey;
import '../../platform/desktop_caps.dart';
import '../route_stack.dart';

/// 右栏里打开的是哪个会话，按值比较。
@immutable
class DetailTarget {
  const DetailTarget.chat(int contactId)
      : id = contactId,
        isGroup = false;
  const DetailTarget.group(int groupId)
      : id = groupId,
        isGroup = true;

  /// 私聊是联系人 id，群聊是群 id。
  final int id;
  final bool isGroup;

  @override
  bool operator ==(Object other) =>
      other is DetailTarget && other.id == id && other.isGroup == isGroup;

  @override
  int get hashCode => Object.hash(id, isGroup);

  @override
  String toString() => isGroup ? 'group:$id' : 'chat:$id';
}

/// 首页的四个标签，手机和电脑相同。顺序就是底栏从左到右、⌘1 到 ⌘4 的顺序。
enum DesktopTab { contacts, calls, chats, settings }

/// 一个没有参数的界面命令：发出方调 [fire]，处理方 addListener。
class DesktopCommand extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// 外壳发给页面的命令。处理方在 dispose 里记得移除监听。
class DesktopCommands {
  DesktopCommands._();

  /// ⌘F、⌘K：外壳先切到聊天标签再发出，ConversationsTab 打开搜索。
  static final search = DesktopCommand();

  /// 再次点了已经打开的会话：右栏的聊天页把焦点给输入框。
  static final focusComposer = DesktopCommand();

  /// 用户点开了设置子页面（已经打开的也算）：外壳收起盖在上面的通话浮层。
  static final revealDetail = DesktopCommand();
}

/// 桌面分栏的导航（方案 1.3）。手机上没有外壳，取值恒为默认值。
class DesktopNav {
  DesktopNav._();

  static Object? _shell;
  static var _masterKey = GlobalKey<NavigatorState>();
  static var _detailKey = GlobalKey<NavigatorState>();

  /// 左栏、右栏的导航，由 DesktopShell 挂载。
  ///
  /// 每个外壳用自己的一对键：重新进首页时，新旧两个首页会在转场期间同时挂载，
  /// 共用同一对键会报 GlobalKey 重复。
  static GlobalKey<NavigatorState> get masterKey => _masterKey;
  static GlobalKey<NavigatorState> get detailKey => _detailKey;

  /// 右栏当前会话，没有时为 null。列表选中态、通知是否弹出都读它。手机恒为 null。
  static final ValueNotifier<DetailTarget?> current = ValueNotifier(null);

  /// 右栏当前打开的设置子页面（见 [openSettingsRoute]），设置列表的高亮读它。
  /// 与 [current] 不会同时有值。手机和单栏恒为 null。
  static final ValueNotifier<String?> settingsPage = ValueNotifier(null);

  /// 各标签列表当前的显示顺序，切换上一个 / 下一个会话时用。聊天标签在 build 里写入，
  /// 其他标签没有。只存值，不触发重建。
  static final Map<DesktopTab, List<DetailTarget>> visibleOrder = {};

  /// 是否双栏。没有外壳（手机）时为 false。在 build 里调用，宽窄变化时会重建。
  static bool isWide(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DesktopPaneScope>()?.isWide ??
      false;

  /// 聊天页是否显示返回按钮：手机 true，桌面仅单栏时 true。在 build 里调用。
  static bool showBackButton(BuildContext context) => !isWide(context);

  static (DetailTarget, WidgetBuilder)? _opened;
  static (DetailTarget, WidgetBuilder)? _parked;

  /// 切到设置标签时让出右栏：关掉正开着的聊天并记住，离开时用 [restoreChat] 重新打开。
  /// 聊天页真的关掉了，这期间来的消息照常通知、计未读；草稿由聊天页自己存着。
  static void parkChat() {
    final opened = _opened;
    if (opened == null || current.value != opened.$1) return;
    closeDetail();
    _parked = opened;
  }

  /// 有让出去的聊天就打开它，换掉右栏的设置子页面。返回是否打开了。
  static bool restoreChat() {
    final parked = _parked;
    if (parked == null || _detailKey.currentState == null) return false;
    openChatRoute<void>(null, target: parked.$1, builder: parked.$2);
    return true;
  }

  static void forgetParkedChat() => _parked = null;

  /// 右栏回到空状态。手机上什么都不做。
  static void closeDetail() =>
      _detailKey.currentState?.popUntil((route) => route.isFirst);

  /// 外壳挂载时调用，之后的导航都落在它的两栏里。
  static void attachShell(Object shell) {
    _shell = shell;
    _masterKey = GlobalKey<NavigatorState>();
    _detailKey = GlobalKey<NavigatorState>();
    visibleOrder.clear();
    // 此时在 build 里，不能通知监听者。旧外壳留下的会话等首帧之后再清
    WidgetsBinding.instance.addPostFrameCallback((_) => syncCurrent(shell));
  }

  static void detachShell(Object shell) {
    if (_shell != shell) return;
    _shell = null;
    _opened = _parked = null;
    visibleOrder.clear();
    current.value = null;
    settingsPage.value = null;
  }

  /// 右栏的栈变化后调用：回到空状态时清掉当前会话和设置子页面。
  static void syncCurrent(Object shell) {
    if (_shell != shell) return;
    if (_detailKey.currentState?.canPop() ?? false) return;
    current.value = null;
    settingsPage.value = null;
  }
}

/// 外壳告诉两栏里的页面现在是不是双栏，用 [DesktopNav.isWide] 读。
class DesktopPaneScope extends InheritedWidget {
  const DesktopPaneScope(
      {super.key, required this.isWide, required super.child});

  final bool isWide;

  @override
  bool updateShouldNotify(DesktopPaneScope oldWidget) =>
      oldWidget.isWide != isWide;
}

/// 右栏的聊天页和设置子页面：直接切换，没有动画，也没有边缘滑动返回。
class _DetailRoute<T> extends MaterialPageRoute<T> {
  _DetailRoute({required super.builder, super.settings});

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => Duration.zero;

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation, Widget child) =>
      child;
}

/// 打开私聊或群聊页，全应用只走这一个入口。
///
/// 手机：在 [context] 所在的导航里推入 MaterialPageRoute，与直接写
/// Navigator.of(context).push 相同；[context] 为 null 时用根导航（通知点击），
/// 根导航还没挂载时不打开，立即返回 null。
/// 桌面：在右栏打开，[target] 等于 [DesktopNav.current] 时只发
/// [DesktopCommands.focusComposer]；外壳没挂载时同手机。
/// 页面关闭或被别的会话替换时，返回的 Future 完成。
///
/// 必须同步推入（不能先 await），调用方依赖返回时页面已在栈上。
Future<T?> openChatRoute<T>(
  BuildContext? context, {
  required DetailTarget target,
  required WidgetBuilder builder,
}) {
  final detail =
      DesktopLayout.enabled ? DesktopNav.detailKey.currentState : null;
  if (detail != null) {
    if (target == DesktopNav.current.value) {
      DesktopCommands.focusComposer.fire();
      return Future<T?>.value();
    }
    // 先弹出再推入，被换掉的页面走正常的关闭流程
    detail.popUntil((route) => route.isFirst);
    DesktopNav._parked = null;
    DesktopNav._opened = (target, builder);
    DesktopNav.current.value = target;
    return detail.push<T>(_DetailRoute<T>(builder: builder));
  }
  final navigator =
      context != null ? Navigator.of(context) : navigatorKey.currentState;
  if (navigator == null) return Future<T?>.value();
  return navigator.push<T>(MaterialPageRoute<T>(
      settings: const IndependentRoute(), builder: builder));
}

/// 从设置列表打开子页面，[page] 是这一行的标识，列表用 [DesktopNav.settingsPage] 高亮。
///
/// 手机和桌面单栏：在 [context] 所在的导航里整页推入，有返回键。
/// 桌面双栏：在右栏打开，替换掉原来的内容。[DesktopNav.current] 保持为 null、聊天页已经
/// 关掉，所以这时来的消息照常弹通知、计未读。子页面里再推入用普通的
/// Navigator.of(context).push，会留在右栏；再点同一行回到该子页面的第一层。
///
/// 切到别的标签时，进设置之前开着的聊天会回来，没有聊天时子页面留在右栏（「通用」例外，会收起）；
/// 改密码、正在授权新设备时不打断。点开任一会话就换成聊天。
/// 窗口变窄时右栏的子页面先隐藏，变宽后还在；单栏里再打开子页面时才关掉它。
///
/// [automatic] 是切到设置标签时自动打开的，不是用户点的：不收起展开着的通话画面。
Future<T?> openSettingsRoute<T>(
  BuildContext context, {
  required String page,
  required WidgetBuilder builder,
  bool automatic = false,
}) {
  // 在点击回调里读，不能建立依赖
  final wide =
      context.getInheritedWidgetOfExactType<DesktopPaneScope>()?.isWide ??
          false;
  final detail = wide ? DesktopNav.detailKey.currentState : null;
  if (detail == null) {
    if (DesktopNav.settingsPage.value != null) DesktopNav.closeDetail();
    return Navigator.of(context)
        .push<T>(MaterialPageRoute<T>(builder: builder));
  }
  final name = 'settings/$page';
  if (page == DesktopNav.settingsPage.value) {
    detail.popUntil((route) => route.isFirst || route.settings.name == name);
    DesktopCommands.revealDetail.fire();
    return Future<T?>.value();
  }
  detail.popUntil((route) => route.isFirst);
  DesktopNav.settingsPage.value = page;
  final closed = detail.push<T>(
      _DetailRoute<T>(builder: builder, settings: RouteSettings(name: name)));
  if (!automatic) DesktopCommands.revealDetail.fire();
  return closed;
}
