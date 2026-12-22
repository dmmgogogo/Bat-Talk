import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 桌面的新消息通知（方案 2.2）：自己订阅 WebSocketService().messageStream，
/// 符合条件时调 DesktopBridge.showNotification，正文固定为 desktop_notify_body。
///
/// 应用启动时由 main.dart 启动一次，与是否登录无关：未登录时没有消息进来。
/// 现在是空实现，D2 填写。
class DesktopNotifier {
  DesktopNotifier._();

  static final DesktopNotifier instance = DesktopNotifier._();

  /// 开始监听。可以重复调用，只订阅一次；非桌面时什么都不做。
  /// [container] 用来读群静音、好友备注和群名。
  void start({required ProviderContainer container}) {}

  /// 登出（主动和被动）时调用：角标置 0、清掉已投递的通知。监听不停。
  Future<void> reset() async {}
}
