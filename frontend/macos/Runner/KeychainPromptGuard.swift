import Cocoa
import FlutterMacOS

/// 禁止钥匙串弹窗的守卫（docs/desktop-and-distribution-plan.md 3.2）。
/// 空壳：由 D4a 实现。
final class KeychainPromptGuard {}

/// 空壳：由 D4a 实现。在此之前不注册通道，否则会顶掉 flutter_secure_storage 原插件。
final class NonInteractiveSecureStorage: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {}
}
