import 'package:flutter/material.dart';

import '../../main.dart' show navigatorKey;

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

/// 首页的四个标签，顺序与 HomeScreen 的标签下标一致。
enum DesktopTab { messages, friends, groups, me }

/// 一个没有参数的界面命令：发出方调 [fire]，处理方 addListener。
class DesktopCommand extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// 外壳发给页面的命令。处理方在 dispose 里记得移除监听。
class DesktopCommands {
  DesktopCommands._();

  /// ⌘F、⌘K：外壳先切到消息标签再发出，ConversationsTab 打开会话搜索。
  static final search = DesktopCommand();

  /// 再次点了已经打开的会话：右栏的聊天页把焦点给输入框。
  static final focusComposer = DesktopCommand();
}

/// 桌面分栏的导航（方案 1.3）。
///
/// 现在只有手机分支：桌面也按手机的方式在根导航里打开页面，D5a 填写分栏。
class DesktopNav {
  DesktopNav._();

  /// 左栏、右栏的导航，由 DesktopShell 挂载。
  static final masterKey = GlobalKey<NavigatorState>();
  static final detailKey = GlobalKey<NavigatorState>();

  /// 右栏当前会话，没有时为 null。列表选中态、通知是否弹出都读它。手机恒为 null。
  static final ValueNotifier<DetailTarget?> current = ValueNotifier(null);

  /// 各标签列表当前的显示顺序，切换上一个 / 下一个会话时用。消息标签和群标签在
  /// build 里写入自己那一项。四个标签同时挂载，所以按标签分开存。只存值，不触发重建。
  static final Map<DesktopTab, List<DetailTarget>> visibleOrder = {};

  /// 是否双栏。没有外壳（手机）时为 false。在 build 里调用，宽窄变化时会重建。
  static bool isWide(BuildContext context) => false;

  /// 聊天页是否显示返回按钮：手机 true，桌面仅单栏时 true。在 build 里调用。
  static bool showBackButton(BuildContext context) => true;

  /// 右栏回到空状态。手机上什么都不做。
  static void closeDetail() {}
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
  final navigator =
      context != null ? Navigator.of(context) : navigatorKey.currentState;
  if (navigator == null) return Future<T?>.value();
  return navigator.push<T>(MaterialPageRoute<T>(builder: builder));
}
