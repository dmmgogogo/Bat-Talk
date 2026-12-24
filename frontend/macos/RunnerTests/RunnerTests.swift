// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import Cocoa
import FlutterMacOS
import Security
import ServiceManagement
import Sparkle
import UniformTypeIdentifiers
import UserNotifications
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

/// 原生桥。跑在真的应用进程里，带沙盒。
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
    _ = call("setCallActive", false)
    _ = call("cancelAttention")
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
      ("cancelNotification", ""), ("cancelNotification", NSNull()), ("setCallActive", "x"),
      ("setCallActive", NSNull()),
    ] {
      XCTAssertEqual((call(method, args) as? FlutterError)?.code, "BAD_ARGS", method)
    }
    XCTAssertEqual(
      (call("revealInFinder", "/no/such/file") as? FlutterError)?.code, "FILE_NOT_FOUND")
  }

  /// 只查状态和地址：不弹权限框，也不真的打开系统设置。
  func testMicrophone() {
    XCTAssertTrue(call("microphoneUndetermined") is Bool)
    XCTAssertEqual(NativeBridge.microphoneSettingsURL.scheme, "x-apple.systempreferences")
    XCTAssertEqual(NativeBridge.microphoneSettingsURL.query, "Privacy_Microphone")
    XCTAssertNotNil(
      NSWorkspace.shared.urlForApplication(toOpen: NativeBridge.microphoneSettingsURL))
  }

  /// 只查状态和地址：不弹权限框，也不真的打开系统设置。
  func testPermissions() {
    let states = call("permissions") as? [String: String]
    XCTAssertEqual(Set(states?.keys.map { $0 } ?? []), ["notifications", "microphone", "camera"])
    for state in (states ?? [:]).values {
      XCTAssertTrue(["granted", "denied", "undetermined"].contains(state), state)
    }
    XCTAssertEqual(
      [UNAuthorizationStatus.authorized, .provisional, .denied, .notDetermined].map {
        NativeBridge.permissionName($0)
      }, ["granted", "granted", "denied", "undetermined"])
    XCTAssertEqual(
      [AVAuthorizationStatus.authorized, .denied, .restricted, .notDetermined].map {
        NativeBridge.permissionName($0)
      }, ["granted", "denied", "denied", "undetermined"])

    for kind in ["notifications", "microphone", "camera"] {
      let url = NativeBridge.settingsURL(kind)!
      XCTAssertEqual(url.scheme, "x-apple.systempreferences")
      XCTAssertNotNil(NSWorkspace.shared.urlForApplication(toOpen: url))
    }
    XCTAssertEqual(NativeBridge.settingsURL("camera")?.query, "Privacy_Camera")
    XCTAssertEqual(
      NativeBridge.settingsURL("notifications")?.query, "id=\(Bundle.main.bundleIdentifier!)")
    XCTAssertEqual((call("openSystemSettings", "x") as? FlutterError)?.code, "BAD_ARGS")
    XCTAssertEqual((call("openSystemSettings", NSNull()) as? FlutterError)?.code, "BAD_ARGS")
  }

  /// 只有明确申请时才弹授权框，查询状态不弹。
  func testRequestNotifications() {
    var asked = 0
    bridge.askNotifications = { done in
      asked += 1
      DispatchQueue.global().async { done() }
    }
    XCTAssertNotNil(call("permissions"))
    XCTAssertEqual(asked, 0)
    XCTAssertNil(call("requestNotifications"))
    XCTAssertEqual(asked, 1)
  }

  /// 全部用假的登记，不动本机的登录项。
  func testLoginItem() {
    var state: LoginItem.State? = .disabled
    var after: LoginItem.State? = .enabled
    var fails = false
    var asked: [Bool] = []
    var opened = 0
    bridge.loginItem = LoginItem(
      state: { state },
      set: {
        asked.append($0)
        state = after
        if fails { throw CocoaError(.featureUnsupported) }
      },
      openSettings: { opened += 1 })

    XCTAssertEqual(call("loginItem") as? String, "disabled")
    XCTAssertEqual(call("setLoginItem", true) as? String, "enabled")
    after = .disabled
    XCTAssertEqual(call("setLoginItem", false) as? String, "disabled")
    XCTAssertEqual(asked, [true, false])

    fails = true
    XCTAssertEqual((call("setLoginItem", true) as? FlutterError)?.code, "LOGIN_ITEM_FAILED")
    XCTAssertEqual(call("setLoginItem", false) as? String, "disabled", "已经取消时系统报错")
    after = .requiresApproval
    XCTAssertEqual(call("setLoginItem", true) as? String, "requiresApproval", "等用户批准时系统报错")
    after = .disabled
    fails = false
    XCTAssertEqual(call("setLoginItem", false) as? String, "disabled", "等批准时撤销")
    fails = true
    after = .enabled
    XCTAssertEqual(call("setLoginItem", true) as? String, "enabled", "已经登记时系统报错")
    XCTAssertEqual((call("setLoginItem", false) as? FlutterError)?.code, "LOGIN_ITEM_FAILED")

    asked = []
    XCTAssertEqual((call("setLoginItem", "x") as? FlutterError)?.code, "BAD_ARGS")
    XCTAssertEqual(asked, [])
    state = nil
    XCTAssertNil(call("loginItem"), "macOS 12")
    XCTAssertNil(call("openLoginItemSettings"))
    XCTAssertEqual(opened, 1)

    if #available(macOS 13.0, *) {
      XCTAssertEqual(
        [SMAppService.Status.notRegistered, .enabled, .requiresApproval, .notFound].map {
          LoginItem.state(of: $0)
        }, [.disabled, .enabled, .requiresApproval, .disabled])
    }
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

  func testCancelledTicketsAreNotPosted() {
    var tickets = NotificationTickets()
    let ringing = tickets.issue("call-1")
    let other = tickets.issue("chat:1")
    tickets.cancel("call-1")
    XCTAssertFalse(tickets.redeem("call-1", ringing), "等授权时已撤回")
    XCTAssertTrue(tickets.redeem("chat:1", other), "只撤回指定的那条")
    XCTAssertFalse(tickets.redeem("chat:1", other), "只能用一次")

    let old = tickets.issue("chat:2")
    let new = tickets.issue("chat:2")
    XCTAssertFalse(tickets.redeem("chat:2", old))
    XCTAssertTrue(tickets.redeem("chat:2", new))

    let last = tickets.issue("chat:3")
    tickets.cancelAll()
    XCTAssertFalse(tickets.redeem("chat:3", last))
  }

  func testCallMethods() {
    XCTAssertNil(call("cancelNotification", "call-1"))
    XCTAssertNil(call("requestAttention"))
    XCTAssertNil(call("requestAttention"))
    XCTAssertNil(call("cancelAttention"))
    XCTAssertNil(call("cancelAttention"))
    XCTAssertNil(call("confirmQuit"), "没有待处理的退出时什么也不做")

    XCTAssertNil(call("setCallActive", true))
    let activity = bridge.callActivity
    XCTAssertNotNil(activity)
    XCTAssertNil(call("setCallActive", true))
    XCTAssertTrue(bridge.callActivity === activity, "重复开始不重复申请")
    XCTAssertNil(call("setCallActive", false))
    XCTAssertNil(bridge.callActivity)
    XCTAssertNil(call("setCallActive", false))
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

/// 通话中退出（docs/calls-video-desktop-plan.md 5.5）。不走 NSApp.terminate，否则测试进程会退出。
@MainActor
final class CallQuitGateTests: XCTestCase {
  /// 只跑退出等待期间的那种模式。
  private func spinModal(_ seconds: TimeInterval, until done: () -> Bool = { false }) {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end {
      RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.02))
    }
  }

  func testNoCallQuitsAtOnce() {
    var replies = 0
    let gate = CallQuitGate(timeout: 0.1) { replies += 1 }
    XCTAssertFalse(gate.delayQuit { XCTFail("不该通知") })
    gate.callActive = true
    gate.callActive = false
    XCTAssertFalse(gate.delayQuit { XCTFail("不该通知") })
    gate.finish()
    spinModal(0.3)
    XCTAssertEqual(replies, 0)
  }

  func testUnresponsiveDartIsReleasedByTimeout() {
    var replies = 0
    var notified = 0
    let gate = CallQuitGate(timeout: 0.3) { replies += 1 }
    gate.callActive = true
    let start = Date()
    XCTAssertTrue(gate.delayQuit { notified += 1 })
    spinModal(0.15)
    XCTAssertEqual(replies, 0)
    XCTAssertTrue(gate.delayQuit { notified += 1 }, "再按一次仍在等")
    // 挂断先到、确认没到：也要等到超时退出
    gate.callActive = false
    XCTAssertTrue(gate.delayQuit { notified += 1 })
    spinModal(3) { replies > 0 }
    XCTAssertEqual(replies, 1)
    XCTAssertEqual(notified, 1)
    XCTAssertLessThan(Date().timeIntervalSince(start), 1, "再次请求不能重新计时")
    gate.finish()
    spinModal(0.4)
    XCTAssertEqual(replies, 1, "只回答一次")
  }

  func testConfirmQuitsEarlyAndOnce() {
    var replies = 0
    let gate = CallQuitGate(timeout: 0.2) { replies += 1 }
    gate.callActive = true
    XCTAssertTrue(gate.delayQuit {})
    gate.finish()
    XCTAssertEqual(replies, 1)
    spinModal(0.4)
    XCTAssertEqual(replies, 1)
  }

  /// 退出等待期间 Dart 仍能收到消息并回复，否则每次都只能等超时。用应用里真的引擎。
  func testDartRespondsWhileWaitingToQuit() throws {
    let window = (NSApp.delegate as! AppDelegate).mainFlutterWindow
    let flutter = try XCTUnwrap(window?.contentViewController as? FlutterViewController)
    // 框架自己会应答的询问，只回「可以退出」，不会真的退出；不依赖应用启动到哪一步
    let channel = FlutterMethodChannel(
      name: "flutter/platform", binaryMessenger: flutter.engine.binaryMessenger,
      codec: FlutterJSONMethodCodec.sharedInstance())
    let ready = expectation(description: "Dart 已启动")
    channel.invokeMethod("System.requestAppExit", arguments: nil) { _ in ready.fulfill() }
    wait(for: [ready], timeout: 60)

    var reply: Any?
    channel.invokeMethod("System.requestAppExit", arguments: nil) { reply = $0 }
    XCTAssertNil(reply)
    spinModal(1.5) { reply != nil }
    XCTAssertEqual((reply as? [String: Any])?["response"] as? String, "exit")
  }

  /// 没有通话时退出判断走 Flutter 原来的实现，它确实存在。
  func testFlutterStillHandlesNormalQuit() {
    XCTAssertEqual(NativeBridge.shared?.delayQuitForCall(), false)
    XCTAssertTrue(
      FlutterAppDelegate.instancesRespond(
        to: #selector(NSApplicationDelegate.applicationShouldTerminate(_:))))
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

/// 应用内升级（方案 4.3）。只测自己的部分，不启动 Sparkle，不联网。
@MainActor
final class InAppUpdateTests: XCTestCase {
  func testInfoPlistNeverChecksByItselfAndKeepsVerification() {
    let info = Bundle.main.infoDictionary ?? [:]
    XCTAssertEqual(info["SUEnableAutomaticChecks"] as? Bool, false)
    XCTAssertEqual(info["SUAllowsAutomaticUpdates"] as? Bool, false)
    XCTAssertEqual(info["SURequireSignedFeed"] as? Bool, true)
    XCTAssertEqual(info["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
    XCTAssertEqual(info["SUSignedFeedFailureExpirationInterval"] as? Int, 0)
    XCTAssertNotNil(info["SUPublicEDKey"])
    XCTAssertEqual(
      info["SUFeedURL"] as? String, "https://chat.example.com/releases/appcast.xml")
  }

  func testMissingFeedURLIsUnavailable() {
    XCTAssertNil(SparkleUpdater.feedURL(nil))
    XCTAssertNil(SparkleUpdater.feedURL([:]))
    XCTAssertNil(SparkleUpdater.feedURL(["SUFeedURL": ""]))
    XCTAssertEqual(SparkleUpdater.feedURL(["SUFeedURL": "https://a/b"]), "https://a/b")
  }

  func testOnlyUserChecksAreAllowedAndFeedIsFromBundle() {
    let sparkle = SparkleUpdater.shared
    let updater = SPUUpdater(
      hostBundle: .main, applicationBundle: .main, userDriver: InAppUserDriver(), delegate: nil)
    XCTAssertNoThrow(try sparkle.updater(updater, mayPerform: .updates))
    XCTAssertThrowsError(try sparkle.updater(updater, mayPerform: .updatesInBackground))
    XCTAssertThrowsError(try sparkle.updater(updater, mayPerform: .updateInformation))
    XCTAssertFalse(sparkle.updaterShouldPromptForPermissionToCheck(forUpdates: updater))
    UserDefaults.standard.set("https://evil.example/a.xml", forKey: "SUFeedURL")
    defer { UserDefaults.standard.removeObject(forKey: "SUFeedURL") }
    XCTAssertEqual(
      sparkle.feedURLString(for: updater),
      Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
  }

  func testDiscardAnswersSkipOnceAndCanStartAgain() {
    let (driver, log) = recorded()
    driver.begin()
    var choices: [SPUUserUpdateChoice] = []
    driver.showReady { choices.append($0) }
    XCTAssertTrue(driver.mayInstallOnQuit)
    driver.discard()
    driver.discard()
    driver.installNow()
    XCTAssertEqual(choices, [.skip])
    XCTAssertTrue(driver.mayInstallOnQuit, "Sparkle 收尾之前还不能直接退出")
    // 收尾之前又点了更新：中间不报空闲
    driver.beginAfterSession()
    driver.dismissUpdateInstallation()
    XCTAssertFalse(driver.mayInstallOnQuit)
    XCTAssertTrue(driver.takeRestart())
    XCTAssertFalse(driver.takeRestart())
    XCTAssertEqual(log(), ["checking 0", "ready 0", "idle 0", "checking 0"])
  }

  func testCancelBeforeRestartDoesNotStart() {
    let (driver, log) = recorded()
    driver.beginAfterSession()
    driver.cancel()
    driver.dismissUpdateInstallation()
    XCTAssertFalse(driver.takeRestart())
    XCTAssertEqual(log(), ["checking 0", "idle 0"])
  }

  func testQuitWhileExtractingDiscardsWhenReady() {
    let (driver, _) = recorded()
    driver.showDownloadDidStartExtractingUpdate()
    XCTAssertTrue(driver.mayInstallOnQuit)
    driver.discardWhenReady = true
    var choices: [SPUUserUpdateChoice] = []
    driver.showReady { choices.append($0) }
    XCTAssertEqual(choices, [.skip])
  }

  func testQuitWithoutUpdateIsNotDelayed() {
    XCTAssertFalse(SparkleUpdater.shared.discardBeforeQuit { XCTFail("不该回答") })
  }

  func testOldChoicesAreCleared() throws {
    let name = "InAppUpdateTests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(true, forKey: "SUEnableAutomaticChecks")
    defaults.set(true, forKey: "SUAutomaticallyUpdate")
    SparkleUpdater.clearOldChoices(defaults)
    XCTAssertNil(defaults.persistentDomain(forName: name)?["SUEnableAutomaticChecks"])
    XCTAssertNil(defaults.persistentDomain(forName: name)?["SUAutomaticallyUpdate"])
  }

  func testChoice() {
    XCTAssertEqual(InAppUserDriver.choice(userInitiated: true, informationOnly: false), .install)
    XCTAssertEqual(InAppUserDriver.choice(userInitiated: false, informationOnly: false), .dismiss)
    XCTAssertEqual(InAppUserDriver.choice(userInitiated: true, informationOnly: true), .dismiss)
  }

  private func recorded() -> (InAppUserDriver, () -> [String]) {
    let driver = InAppUserDriver()
    var log: [String] = []
    driver.report = { log.append("\($0.rawValue) \($1)") }
    return (driver, { log })
  }

  func testPermissionIsAnsweredWithoutAsking() {
    let (driver, log) = recorded()
    var answer: SUUpdatePermissionResponse?
    driver.show(SPUUpdatePermissionRequest(systemProfile: [])) { answer = $0 }
    XCTAssertEqual(answer?.automaticUpdateChecks, false)
    XCTAssertEqual(answer?.sendSystemProfile, false)
    XCTAssertTrue(log().isEmpty)
  }

  func testProgressAndInstallOnlyAfterTap() {
    let (driver, log) = recorded()
    driver.begin()
    driver.showDownloadInitiated {}
    driver.showDownloadDidReceiveExpectedContentLength(200)
    driver.showDownloadDidReceiveData(ofLength: 100)
    driver.showDownloadDidReceiveData(ofLength: 300)
    driver.showDownloadDidStartExtractingUpdate()
    driver.cancel()
    var choices: [SPUUserUpdateChoice] = []
    driver.showReady { choices.append($0) }
    XCTAssertTrue(choices.isEmpty, "用户点之前不安装")
    driver.installNow()
    driver.installNow()
    XCTAssertEqual(choices, [.install], "只回答一次")
    XCTAssertEqual(
      log(),
      ["checking 0", "downloading 0", "downloading 50", "downloading 100", "extracting 0", "ready 0"])
  }

  func testCancelIsRememberedAndFailureIsKept() {
    let (driver, log) = recorded()
    var cancelled = 0
    driver.begin()
    driver.cancel()
    driver.showUserInitiatedUpdateCheck { cancelled += 1 }
    XCTAssertEqual(cancelled, 1)
    driver.dismissUpdateInstallation()
    driver.begin()
    var acknowledged = false
    driver.showUpdaterError(CocoaError(.fileReadCorruptFile)) { acknowledged = true }
    driver.dismissUpdateInstallation()
    XCTAssertTrue(acknowledged)
    XCTAssertEqual(log(), ["checking 0", "idle 0", "checking 0", "failed 0"], "收尾不盖掉失败")
  }
}
