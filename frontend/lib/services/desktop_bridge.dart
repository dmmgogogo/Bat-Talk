import 'dart:async';
import 'dart:typed_data';

/// 剪贴板里的文件和图片。两样都没有时按文字粘贴。
class DesktopClipboard {
  const DesktopClipboard({this.files = const [], this.imagePng});

  /// 文件的本机路径。
  final List<String> files;

  /// 图片，PNG 编码。
  final Uint8List? imagePng;

  bool get isEmpty => files.isEmpty && imagePng == null;
}

/// macOS 原生能力的 Dart 入口（方案 2.1），通道名 `secure_chat/push`。
///
/// 非桌面、原生端未实现或调用失败时，全部方法都是空操作，不抛异常。
/// 同一通道只能有一个 handler，它在 main.dart 的 _PushTapRouter 里。这里只能
/// 调用原生方法，**不要 setMethodCallHandler**，否则通知点击和推送 token 会失效。
///
/// 现在是空实现，D2 填写。
class DesktopBridge {
  DesktopBridge._();

  /// 显示本地通知，首次调用前由原生请求授权。同一个 [id] 后到的替换先到的。
  /// [payload] 与现有推送的形状一致（type、from_user_id、conversation_id、
  /// from_display_name、group_id），点击后原样交给 _PushTapRouter。
  static Future<void> showNotification({
    required String id,
    required String title,
    required String body,
    required Map<String, dynamic> payload,
  }) async {}

  /// 清掉通知中心里已投递的全部通知，登出时用。
  static Future<void> clearNotifications() async {}

  /// Dock 角标。0 清空，超过 99 由原生显示 99+。
  static Future<void> setBadge(int count) async {}

  static Future<DesktopClipboard> readClipboard() async =>
      const DesktopClipboard();

  /// 在访达中显示 [path]。
  static Future<void> revealInFinder(String path) async {}

  /// 打开 Sparkle 的检查更新窗口。返回 false 表示没有打开，调用方改为打开下载页。
  static Future<bool> checkForUpdates() async => false;

  static final _menuCommands = StreamController<String>.broadcast();

  /// 应用菜单发来的命令，目前只有 `settings`。DesktopShell 订阅。
  static Stream<String> get menuCommands => _menuCommands.stream;

  /// 由 main.dart 的通道 handler 收到 onMenuCommand 时调用。
  static void dispatchMenuCommand(String name) => _menuCommands.add(name);
}
