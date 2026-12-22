import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    // 必须在 RegisterGeneratedPlugins 之后：要覆盖原插件的同名通道
    NonInteractiveSecureStorage.register(
      with: flutterViewController.registrar(forPlugin: "NonInteractiveSecureStorage"))
    NativeBridge.register(
      with: flutterViewController.registrar(forPlugin: "NativeBridge"))
    SparkleUpdater.shared.start()

    super.awakeFromNib()
  }
}
