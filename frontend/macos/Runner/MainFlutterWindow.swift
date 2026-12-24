// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  static let autosaveName = "BatTalkMain"

  /// 全屏时点了关闭：退出全屏后再隐藏，否则会留下一块黑屏
  private var hideAfterFullScreen = false

  /// 问界面某一点上是什么、取消按下（lib/ui/desktop/window_hit.dart）
  private var hitChannel: FlutterMethodChannel?

  /// 顶部条里的一次按下。
  private final class BarPress {
    let event: NSEvent
    /// blank 空白、control 按钮、drag 自己要拖动的、text 输入框；还没有答复时为空
    var target: String?
    var movingWindow = false
    var doubleClicked = false
    init(_ event: NSEvent) { self.event = event }
  }
  private var press: BarPress?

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
    // 工具栏是空的，右键不要弹「仅图标、仅文字」菜单
    bar.allowsUserCustomization = false
    bar.displayMode = .iconOnly
    if #available(macOS 15.0, *) { bar.allowsDisplayModeCustomization = false }
    toolbar = bar
    toolbarStyle = .unified
  }

  // MARK: - 顶部条

  /// 系统默认把顶部条里的每次按下都当成拖窗口，悬浮在里面的按钮就点不准。这里让按下照常
  /// 交给界面，移动了才拖窗口，落在分隔线、滚动条、输入框上的归它们自己；双击只有落在空白处
  /// 才缩放。
  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown:
      press = nil
      guard isInBar(event) else { break }
      let press = BarPress(event)
      self.press = press
      askTarget(press)
      isMovable = false
      super.sendEvent(event)
      isMovable = true
      return
    case .leftMouseDragged:
      guard let press else { break }
      if press.movingWindow { return }
      // 还没有答复时先照常交给界面
      guard press.target == "blank" || press.target == "control" else { break }
      let dx = event.locationInWindow.x - press.event.locationInWindow.x
      let dy = event.locationInWindow.y - press.event.locationInWindow.y
      guard dx * dx + dy * dy > 16 else { return }
      press.movingWindow = true
      cancelInInterface(press)
      performDrag(with: press.event)
      return
    case .leftMouseUp:
      guard let press else { break }
      self.press = nil
      if press.movingWindow { return }
      super.sendEvent(event)
      press.doubleClicked = event.clickCount == 2
      zoomIfBlank(press)
      return
    default:
      break
    }
    super.sendEvent(event)
  }

  /// 顶部条的高度，随系统版本、工具栏和窗口状态变，每次现算。
  var barHeight: CGFloat { max(0, frame.height - contentLayoutRect.height) }

  private func isInBar(_ event: NSEvent) -> Bool {
    guard !styleMask.contains(.fullScreen), attachedSheet == nil, let content = contentView
    else { return false }
    let point = event.locationInWindow
    guard content.frame.height - point.y <= barHeight, content.frame.contains(point)
    else { return false }
    // 红绿灯和窗口边缘的缩放照系统的来
    let edge: CGFloat = 4
    guard content.frame.insetBy(dx: edge, dy: edge).contains(point) else { return false }
    return ![NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].contains {
      guard let button = standardWindowButton($0) else { return false }
      return button.convert(button.bounds, to: nil).insetBy(dx: -2, dy: -2).contains(point)
    }
  }

  private func askTarget(_ press: BarPress) {
    let point = press.event.locationInWindow
    let height = contentView?.frame.height ?? 0
    hitChannel?.invokeMethod("target", arguments: [point.x, height - point.y]) { [weak self] in
      press.target = $0 as? String ?? "blank"
      self?.zoomIfBlank(press)
    }
  }

  private func zoomIfBlank(_ press: BarPress) {
    guard press.doubleClicked, press.target == "blank" else { return }
    press.doubleClicked = false
    titleBarDoubleClicked()
  }

  /// 开始拖窗口：让界面作废这次按下，再补一个松开，引擎才知道鼠标键已经放开。
  /// 作废之后界面不会把它当成点击。
  private func cancelInInterface(_ press: BarPress) {
    hitChannel?.invokeMethod("cancel", arguments: nil) { [weak self] _ in
      self?.releaseInInterface(press)
    }
  }

  private func releaseInInterface(_ press: BarPress) {
    // 已经又按下了：那一次会自己松开
    if let current = self.press, current !== press { return }
    guard
      let up = NSEvent.mouseEvent(
        with: .leftMouseUp, location: press.event.locationInWindow, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
        eventNumber: press.event.eventNumber, clickCount: 1, pressure: 0)
    else { return }
    super.sendEvent(up)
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
