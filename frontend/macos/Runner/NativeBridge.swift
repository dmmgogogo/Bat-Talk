import Cocoa
import FlutterMacOS

/// 桌面原生桥，通道 `secure_chat/push`（docs/desktop-and-distribution-plan.md 2.1）。
/// 空壳：由 D2 实现。在此之前不占用通道，Dart 侧按「没有原生端」处理。
final class NativeBridge: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {}
}
