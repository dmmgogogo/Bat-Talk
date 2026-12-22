import Cocoa
import FlutterMacOS
import Security
import UniformTypeIdentifiers
import XCTest

@testable import Bat_Talk

class RunnerTests: XCTestCase {
  private func interactionAllowed() -> Bool {
    var allowed = DarwinBoolean(false)
    XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
    return allowed.boolValue
  }

  func testDeniedStatusesAreLatchedAndInteractionIsRestored() {
    let initial = interactionAllowed()
    for denied in [
      errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled,
    ] {
      let guarder = KeychainPromptGuard()
      var calls = 0
      XCTAssertEqual(
        guarder.run {
          calls += 1
          XCTAssertFalse(interactionAllowed())
          return denied
        }, denied)
      XCTAssertEqual(interactionAllowed(), initial)
      XCTAssertEqual(
        guarder.run {
          calls += 1
          return errSecSuccess
        }, denied)
      XCTAssertEqual(calls, 1, "denied requests must not touch the keychain again")
      guarder.reset()
      XCTAssertEqual(
        guarder.run {
          XCTAssertFalse(interactionAllowed())
          return errSecSuccess
        }, errSecSuccess, "a user retry reaches the keychain again")
    }
  }

  func testMissingItemIsNotLatched() {
    let guarder = KeychainPromptGuard()
    XCTAssertEqual(guarder.run { errSecItemNotFound }, errSecItemNotFound)
    XCTAssertEqual(guarder.run { errSecSuccess }, errSecSuccess)
  }

  func testInteractionStaysOffWhenItWasOff() {
    let initial = interactionAllowed()
    XCTAssertEqual(SecKeychainSetUserInteractionAllowed(false), errSecSuccess)
    defer { SecKeychainSetUserInteractionAllowed(initial) }
    XCTAssertEqual(KeychainPromptGuard().run { errSecSuccess }, errSecSuccess)
    XCTAssertFalse(interactionAllowed())
  }
}

/// 记下原生发给 Dart 的调用。
private final class FakeMessenger: NSObject, FlutterBinaryMessenger {
  var sent: [FlutterMethodCall] = []

  func send(onChannel channel: String, message: Data?) {
    if let message { sent.append(FlutterStandardMethodCodec.sharedInstance().decodeMethodCall(message)) }
  }
  func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {
    send(onChannel: channel, message: message)
  }
  func setMessageHandlerOnChannel(
    _ channel: String, binaryMessageHandler handler: FlutterBinaryMessageHandler?
  ) -> FlutterBinaryMessengerConnection { 0 }
  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
}

/// 原生桥（docs/desktop-and-distribution-plan.md 2.1）。跑在真的应用进程里，带沙盒。
/// 剪贴板用独立的一份，不动用户正在用的内容。
@MainActor
final class NativeBridgeTests: XCTestCase {
  private let bridge = NativeBridge()
  private var pasteboard: NSPasteboard!

  override func setUp() async throws {
    pasteboard = NSPasteboard.withUniqueName()
  }

  override func tearDown() async throws {
    pasteboard.releaseGlobally()
    NSApp.dockTile.badgeLabel = nil
  }

  private func call(_ method: String, _ arguments: Any? = nil) -> Any? {
    let done = expectation(description: method)
    var reply: Any?
    bridge.handle(FlutterMethodCall(methodName: method, arguments: arguments)) {
      reply = $0
      done.fulfill()
    }
    wait(for: [done], timeout: 5)
    return reply
  }

  private func readClipboard() -> Any? {
    let done = expectation(description: "readClipboard")
    var reply: Any?
    bridge.readClipboard(from: pasteboard) {
      reply = $0
      done.fulfill()
    }
    wait(for: [done], timeout: 20)
    return reply
  }

  private func image(width: Int, height: Int) -> NSBitmapImageRep {
    NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
  }

  func testSimpleMethods() {
    XCTAssertNil(call("getPushProvider"))
    XCTAssertNil(call("getPushToken"))
    XCTAssertEqual(call("requestPushPermission") as? Bool, false)
    XCTAssertNil(call("getInitialNotificationTap"))
    XCTAssertNil(call("setActiveConversation", 7))
    XCTAssertNil(call("setActiveConversation", NSNull()))
    XCTAssertNil(call("setActiveGroup"))
    XCTAssertTrue(call("nope") as? NSObject === FlutterMethodNotImplemented)
  }

  func testBadArgumentsReturnErrors() {
    for (method, args) in [
      ("setBadge", "x" as Any), ("revealInFinder", 3), ("revealInFinder", "relative/path"),
      ("showNotification", ["id": "a"]), ("showNotification", NSNull()),
    ] {
      XCTAssertEqual((call(method, args) as? FlutterError)?.code, "BAD_ARGS", method)
    }
    XCTAssertEqual(
      (call("revealInFinder", "/no/such/file") as? FlutterError)?.code, "FILE_NOT_FOUND")
  }

  func testBadge() {
    for (count, label) in [(1, "1"), (99, "99"), (100, "99+"), (0, nil), (-1, nil)] {
      XCTAssertNil(call("setBadge", count))
      XCTAssertEqual(NSApp.dockTile.badgeLabel ?? "", label ?? "")
    }
  }

  /// Dart 就绪前的点击存着等它来取，之后的直接发过去；都要把窗口显示出来。
  func testNotificationTap() {
    let messenger = FakeMessenger()
    bridge.channel = FlutterMethodChannel(name: "secure_chat/push", binaryMessenger: messenger)
    let window = (NSApp.delegate as! AppDelegate).mainFlutterWindow!
    window.orderOut(nil)

    bridge.openTap(["type": "message", "from_user_id": 7])
    XCTAssertTrue(window.isVisible)
    XCTAssertTrue(messenger.sent.isEmpty)
    let first = call("getInitialNotificationTap") as? [String: Any]
    XCTAssertEqual(first?["from_user_id"] as? Int, 7)
    XCTAssertNil(call("getInitialNotificationTap"), "只能取一次")

    bridge.openTap(["type": "group_message", "group_id": 9])
    bridge.sendMenuCommand("settings")
    XCTAssertEqual(messenger.sent.map(\.method), ["onNotificationTap", "onMenuCommand"])
    XCTAssertEqual((messenger.sent[0].arguments as? [String: Any])?["group_id"] as? Int, 9)
    XCTAssertEqual(messenger.sent[1].arguments as? String, "settings")
  }

  func testPayloadKeepsOnlyPlainValues() {
    let payload = NativeBridge.plainPayload(["a": 1, "b": "x", "c": NSNull(), "d": [1], 5: "y"])
    XCTAssertEqual(Set(payload.keys), ["a", "b"])
  }

  func testClipboardEmptyAndText() {
    XCTAssertNil(readClipboard())
    pasteboard.clearContents()
    pasteboard.setString("hello", forType: .string)
    XCTAssertNil(readClipboard())
  }

  func testClipboardImages() throws {
    let rep = image(width: 40, height: 20)
    pasteboard.clearContents()
    pasteboard.setData(rep.tiffRepresentation!, forType: .tiff)
    var png = (readClipboard() as? [String: Any])?["imagePng"] as? FlutterStandardTypedData
    let decoded = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(png).data))
    XCTAssertEqual([decoded.pixelsWide, decoded.pixelsHigh], [40, 20])
    XCTAssertEqual(Array(png!.data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

    let raw = rep.representation(using: .png, properties: [:])!
    pasteboard.clearContents()
    pasteboard.setData(raw, forType: .png)
    png = (readClipboard() as? [String: Any])?["imagePng"] as? FlutterStandardTypedData
    XCTAssertEqual(png?.data, raw)

    pasteboard.clearContents()
    pasteboard.setData(Data("not an image".utf8), forType: .tiff)
    XCTAssertEqual((readClipboard() as? FlutterError)?.code, "IMAGE_INVALID")

    pasteboard.clearContents()
    pasteboard.setData(Data(count: NativeBridge.maxImageBytes + 1), forType: .png)
    XCTAssertEqual((readClipboard() as? FlutterError)?.code, "IMAGE_TOO_LARGE")
  }

  func testClipboardFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("报告 1.pdf")
    try Data("x".utf8).write(to: file)

    // 访达复制文件时会附带图标，有文件就不能再当图片
    pasteboard.clearContents()
    let item = NSPasteboardItem()
    item.setString(file.absoluteString, forType: .fileURL)
    item.setData(image(width: 4, height: 4).tiffRepresentation!, forType: .tiff)
    pasteboard.writeObjects([item, dir as NSURL])
    let reply = readClipboard() as? [String: Any]
    XCTAssertNil(reply?["imagePng"])
    let files = try XCTUnwrap(reply?["files"] as? [String])
    XCTAssertEqual(files.map { ($0 as NSString).lastPathComponent }, ["报告 1.pdf"])
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: files[0])), Data("x".utf8))

    pasteboard.clearContents()
    pasteboard.writeObjects([dir.appendingPathComponent("gone.txt") as NSURL])
    XCTAssertEqual((readClipboard() as? FlutterError)?.code, "FILE_ACCESS_DENIED")
  }
}

/// 窗口、Dock、菜单（方案 1.8），直接用应用里真的主窗口。
@MainActor
final class WindowAndMenuTests: XCTestCase {
  private var app: AppDelegate { NSApp.delegate as! AppDelegate }
  private var window: MainFlutterWindow { app.mainFlutterWindow as! MainFlutterWindow }

  override func tearDown() async throws {
    window.reveal()
  }

  private func waitUntil(_ what: String, _ condition: @escaping () -> Bool) {
    wait(
      for: [expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)], timeout: 10)
    XCTAssertTrue(condition(), what)
  }

  func testCloseHidesAndDockReopens() {
    window.reveal()
    XCTAssertTrue(window.isVisible)
    window.performClose(nil)
    waitUntil("关闭后隐藏") { !self.window.isVisible }
    XCTAssertFalse(app.applicationShouldTerminateAfterLastWindowClosed(NSApp))

    _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    waitUntil("Dock 唤回") { self.window.isVisible }

    window.miniaturize(nil)
    waitUntil("最小化") { self.window.isMiniaturized }
    _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    waitUntil("从最小化唤回") { !self.window.isMiniaturized && self.window.isVisible }
  }

  func testFrameIsRemembered() throws {
    XCTAssertEqual(window.frameAutosaveName, MainFlutterWindow.autosaveName)
    XCTAssertEqual(window.contentMinSize, NSSize(width: 400, height: 560))
    let original = window.frame
    defer { window.setFrame(original, display: true) }
    let area = try XCTUnwrap(NSScreen.main).visibleFrame
    let moved = NSRect(x: area.minX + 40, y: area.minY + 30, width: 820, height: 640)
    window.setFrame(moved, display: true)
    let saved = UserDefaults.standard.string(
      forKey: "NSWindow Frame \(MainFlutterWindow.autosaveName)")
    XCTAssertEqual(
      saved?.split(separator: " ").prefix(4).compactMap { Double($0) },
      [moved.minX, moved.minY, moved.width, moved.height].map(Double.init))
  }

  func testMenu() throws {
    let menu = try XCTUnwrap(app.applicationMenu)
    XCTAssertFalse(menu.items.contains { $0.title.contains("APP_NAME") })
    let update = menu.items.filter { $0.title == AppDelegate.menuTitle("update") }
    XCTAssertEqual(update.count, 1, "\(menu.items.map(\.title))")
    XCTAssertTrue(update[0].isEnabled)
    let settings = menu.items.filter { $0.keyEquivalent == "," }
    XCTAssertEqual(settings.map(\.title), [AppDelegate.menuTitle("settings")])
    let close = NSApp.windowsMenu?.items.filter { $0.keyEquivalent == "w" } ?? []
    XCTAssertEqual(close.map(\.action), [#selector(NSWindow.performClose(_:))])

    window.performClose(nil)
    waitUntil("隐藏") { !self.window.isVisible }
    menu.performActionForItem(at: menu.index(of: settings[0]))
    waitUntil("点设置时窗口回来") { self.window.isVisible }
  }

  func testMenuLanguage() {
    XCTAssertEqual(AppDelegate.menuTitle("settings", languages: ["zh-Hans-SG", "en"]), "设置…")
    XCTAssertEqual(AppDelegate.menuTitle("settings", languages: ["en-SG", "zh-Hans"]), "Settings…")
    XCTAssertEqual(AppDelegate.menuTitle("update", languages: ["ja-JP"]), "Check for Updates…")
    XCTAssertEqual(AppDelegate.menuTitle("update", languages: []), "Check for Updates…")
  }
}
