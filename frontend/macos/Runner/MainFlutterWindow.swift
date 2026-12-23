import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  static let autosaveName = "BatTalkMain"

  /// 全屏时点了关闭：退出全屏后再隐藏，否则会留下一块黑屏
  private var hideAfterFullScreen = false

  /// 顶部能拖动窗口的高度，与悬浮顶栏一样高。
  static let dragHeight: CGFloat = 52

  /// 问界面某一点上是什么：blank 空白、control 按钮、text 输入框（lib/ui/desktop/window_hit.dart）
  private var hitChannel: FlutterMethodChannel?
  private var pressInBar: NSEvent?
  private var pressTarget = "blank"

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
    hitChannel = FlutterMethodChannel(
      name: "bat_talk/window", binaryMessenger: flutterViewController.engine.binaryMessenger)

    delegate = self
    hideTitleBar()
    restoreFrame()

    super.awakeFromNib()
  }

  /// 内容铺满整个窗口，只留红绿灯。空工具栏让系统把标题栏加高，红绿灯跟着下移到左窄栏
  /// 顶部。这一条的拖动和双击由 sendEvent 处理。
  /// 要在 restoreFrame 之前：它会改变窗口边框和内容的换算。
  private func hideTitleBar() {
    styleMask.insert(.fullSizeContentView)
    titlebarAppearsTransparent = true
    titleVisibility = .hidden
    let bar = NSToolbar(identifier: "BatTalkMain")
    bar.showsBaselineSeparator = false
    toolbar = bar
    toolbarStyle = .unified
  }

  // MARK: - 顶部条

  /// 系统默认把顶部条里的每次按下都当成拖窗口，悬浮在里面的按钮就点不准。这里让按下照常
  /// 交给界面，移动了才拖窗口；双击只有落在空白处才缩放。
  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown:
      guard isInBar(event) else { break }
      pressInBar = event
      pressTarget = "blank"
      askTarget(event)
      isMovable = false
      super.sendEvent(event)
      isMovable = true
      return
    case .leftMouseDragged:
      guard let press = pressInBar, pressTarget != "text" else { break }
      let dx = event.locationInWindow.x - press.locationInWindow.x
      let dy = event.locationInWindow.y - press.locationInWindow.y
      guard dx * dx + dy * dy > 16 else { return }
      pressInBar = nil
      cancelPress(event)
      performDrag(with: press)
      return
    case .leftMouseUp:
      guard pressInBar != nil else { break }
      pressInBar = nil
      super.sendEvent(event)
      if event.clickCount == 2, pressTarget == "blank" { titleBarDoubleClicked() }
      return
    default:
      break
    }
    super.sendEvent(event)
  }

  private func isInBar(_ event: NSEvent) -> Bool {
    guard !styleMask.contains(.fullScreen), attachedSheet == nil, let content = contentView
    else { return false }
    let point = event.locationInWindow
    guard content.frame.height - point.y <= Self.dragHeight, content.frame.contains(point)
    else { return false }
    // 红绿灯和窗口边缘的缩放照系统的来
    let edge: CGFloat = 4
    guard content.frame.insetBy(dx: edge, dy: edge).contains(point) else { return false }
    return ![NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].contains {
      guard let button = standardWindowButton($0) else { return false }
      return button.convert(button.bounds, to: nil).insetBy(dx: -2, dy: -2).contains(point)
    }
  }

  private func askTarget(_ event: NSEvent) {
    let point = event.locationInWindow
    let height = contentView?.frame.height ?? 0
    // 登录页等没有应答时按空白处理
    hitChannel?.invokeMethod("target", arguments: [point.x, height - point.y]) { [weak self] in
      if let target = $0 as? String { self?.pressTarget = target }
    }
  }

  /// 开始拖窗口后界面收不到松开：在窗口外面补一次，按钮不会被当成点了。
  private func cancelPress(_ event: NSEvent) {
    for type in [NSEvent.EventType.leftMouseDragged, .leftMouseUp] {
      if let outside = NSEvent.mouseEvent(
        with: type, location: NSPoint(x: -1000, y: -1000), modifierFlags: [],
        timestamp: event.timestamp, windowNumber: windowNumber, context: nil,
        eventNumber: event.eventNumber, clickCount: 1, pressure: 0)
      {
        super.sendEvent(outside)
      }
    }
  }

  /// 按「系统设置 - 桌面与程序坞」里双击标题栏的选项。
  private func titleBarDoubleClicked() {
    switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
    case "Minimize": performMiniaturize(nil)
    case "None": break
    default: performZoom(nil)
    }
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

  /// 全屏时工具栏跟菜单栏一起自动收起，否则空工具栏会盖住顶部的内容。
  func window(
    _ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions = []
  ) -> NSApplication.PresentationOptions {
    [.fullScreen, .autoHideMenuBar, .autoHideDock, .autoHideToolbar]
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
