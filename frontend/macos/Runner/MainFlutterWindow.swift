import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  static let autosaveName = "BatTalkMain"

  /// 全屏时点了关闭：退出全屏后再隐藏，否则会留下一块黑屏
  private var hideAfterFullScreen = false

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
    MainActor.assumeIsolated { SparkleUpdater.shared.start() }

    delegate = self
    restoreFrame()

    super.awakeFromNib()
  }

  /// 恢复上次的位置和大小；第一次打开、或原来的显示器已经不在时用默认大小居中。
  private func restoreFrame() {
    // 位置由下面的自动保存管；系统的窗口恢复会把退出前隐藏的窗口也恢复成隐藏
    isRestorable = false
    contentMinSize = NSSize(width: 400, height: 560)
    let restored = setFrameUsingName(Self.autosaveName)
    if !restored || !NSScreen.screens.contains(where: { isReachable(on: $0) }) {
      setContentSize(NSSize(width: 1080, height: 720))
      center()
    }
    setFrameAutosaveName(Self.autosaveName)
  }

  /// 标题栏在这块屏幕上露出的部分够不够拖动。
  private func isReachable(on screen: NSScreen) -> Bool {
    let titleBar = NSRect(x: frame.minX, y: frame.maxY - 28, width: frame.width, height: 28)
    let visible = titleBar.intersection(screen.visibleFrame)
    return visible.width >= 100 && visible.height >= 10
  }

  // MARK: - 关闭是隐藏，不退出

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if styleMask.contains(.fullScreen) {
      hideAfterFullScreen = true
      toggleFullScreen(nil)
    } else {
      hide()
    }
    return false
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    guard hideAfterFullScreen else { return }
    hideAfterFullScreen = false
    hide()
  }

  func windowDidMiniaturize(_ notification: Notification) {
    NativeBridge.shared?.sendMenuCommand("window_hidden")
  }

  private func hide() {
    orderOut(nil)
    NativeBridge.shared?.sendMenuCommand("window_hidden")
  }

  /// 显示并置前。
  func reveal() {
    hideAfterFullScreen = false
    if isMiniaturized { deminiaturize(nil) }
    makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
}
