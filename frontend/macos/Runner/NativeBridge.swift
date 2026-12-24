// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import Cocoa
@preconcurrency import FlutterMacOS
import ImageIO
import ServiceManagement
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

/// 把 FlutterResult 带过线程边界。只在主线程调用 send。
private struct Reply: @unchecked Sendable {
  let send: FlutterResult
}

/// 通知点击带回的数据，只含字符串和数字。
private struct TapPayload: @unchecked Sendable {
  let values: [String: Any]
}

/// 等授权期间的通知凭据。按标识撤回、全部清除、或同一标识又来了新的，旧凭据作废。
struct NotificationTickets {
  private var latest: [String: Int] = [:]
  private var counter = 0

  mutating func issue(_ id: String) -> Int {
    counter += 1
    latest[id] = counter
    return counter
  }

  /// 凭据还有效时用掉它并返回 true。
  mutating func redeem(_ id: String, _ ticket: Int) -> Bool {
    guard latest[id] == ticket else { return false }
    latest[id] = nil
    return true
  }

  mutating func cancel(_ id: String) { latest[id] = nil }
  mutating func cancelAll() { latest.removeAll() }
}

/// 通话中退出：先通知 Dart 挂断，等它确认或超时再退（docs/calls-video-desktop-plan.md 5.5）。
///
/// 一旦推迟就一定会退：计时在通知 Dart 之前开始，不依赖 Dart 有没有响应，也没有取消的途径。
@MainActor
final class CallQuitGate {
  var callActive = false
  private let timeout: TimeInterval
  private let reply: () -> Void
  private var timer: Timer?

  init(
    timeout: TimeInterval = 2,
    reply: @escaping () -> Void = { NSApp.reply(toApplicationShouldTerminate: true) }
  ) {
    self.timeout = timeout
    self.reply = reply
  }

  /// 返回 true 表示要稍后退出。等待期间再次请求退出不会重新计时，也不会重复通知。
  func delayQuit(notify: () -> Void) -> Bool {
    if timer != nil { return true }
    guard callActive else { return false }
    let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.finish() }
    }
    self.timer = timer
    // 回答 terminateLater 之后主线程只跑 modalPanel 模式，默认模式的计时器不会触发
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.add(timer, forMode: .modalPanel)
    notify()
    return true
  }

  /// 只在等待退出时有效，回答一次。
  func finish() {
    guard let timer else { return }
    timer.invalidate()
    self.timer = nil
    reply()
  }
}

/// 登录 Mac 时自动打开本应用（苹果文档 SMAppService.mainApp，macOS 13 起）。
/// 状态只以系统的为准。测试换成假的，不在本机真的登记。
@MainActor
struct LoginItem {
  enum State: String {
    case enabled, disabled, requiresApproval
  }

  /// 系统不支持时返回 nil
  var state: () -> State?
  var set: (Bool) throws -> Void
  var openSettings: () -> Void

  static let system = LoginItem(
    state: {
      guard #available(macOS 13.0, *) else { return nil }
      return state(of: SMAppService.mainApp.status)
    },
    set: { on in
      guard #available(macOS 13.0, *) else { return }
      if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    },
    openSettings: {
      if #available(macOS 13.0, *) { SMAppService.openSystemSettingsLoginItems() }
    })

  @available(macOS 13.0, *)
  static func state(of status: SMAppService.Status) -> State {
    switch status {
    case .enabled: return .enabled
    case .requiresApproval: return .requiresApproval
    // 从没登记过时可能是 notFound，照样可以登记
    default: return .disabled
    }
  }

  /// 登记或取消，返回之后的状态。已经登记、已经取消、用户没有批准时系统也报错，所以看结果不看错误。
  func change(_ on: Bool) throws -> State? {
    do {
      try set(on)
    } catch {
      let now = state()
      guard now != nil, on ? now != .disabled : now == .disabled else { throw error }
    }
    return state()
  }
}

/// 桌面原生桥，通道 `secure_chat/push`。
/// 每个方法恰好回复一次；失败回 FlutterError，由 DesktopBridge 统一吞掉。
@MainActor
final class NativeBridge: NSObject, @preconcurrency FlutterPlugin {
  private(set) static var shared: NativeBridge?

  /// 剪贴板图片的上限，与 AppConfig.maxFileSize 一致
  nonisolated static let maxImageBytes = 50 * 1024 * 1024
  /// 转码前的上限：TIFF 不压缩，比转出来的 PNG 大得多
  nonisolated static let maxRawImageBytes = 400 * 1024 * 1024
  nonisolated static let maxImagePixels = 100_000_000
  /// 同时保留访问权的剪贴板文件数
  private static let maxScopedURLs = 200

  var channel: FlutterMethodChannel?

  /// Dart 能处理 onNotificationTap 之前的点击（点通知启动应用）先存着，
  /// 由 getInitialNotificationTap 取走
  private var dartReady = false
  private var pendingTap: [String: Any]?

  private var notificationTickets = NotificationTickets()

  var loginItem = LoginItem.system

  /// 申请通知权限，用户选完后在任意线程回调。测试换成假的，不弹授权框
  var askNotifications: (@escaping @Sendable () -> Void) -> Void = { done in
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) {
      @Sendable _, _ in done()
    }
  }

  /// 挂断之后，下载好还没装的更新也要先放弃再退
  private let quitGate = CallQuitGate(reply: {
    MainActor.assumeIsolated {
      let quit = { NSApp.reply(toApplicationShouldTerminate: true) }
      if !SparkleUpdater.shared.discardBeforeQuit(reply: quit) { quit() }
    }
  })
  /// 通话期间的活动声明，不为空表示正在生效
  private(set) var callActivity: NSObjectProtocol?
  /// 正在进行的 Dock 跳动
  private var attentionRequest: Int?

  /// 保持访问权的剪贴板文件，最早的在前。Dart 拿到路径后才读，所以不能马上释放
  private var scopedURLs: [URL] = []

  static func register(with registrar: FlutterPluginRegistrar) {
    let bridge = NativeBridge()
    let channel = FlutterMethodChannel(
      name: "secure_chat/push", binaryMessenger: registrar.messenger)
    bridge.channel = channel
    registrar.addMethodCallDelegate(bridge, channel: channel)
    // delegate 是弱引用，靠 shared 持有。要在应用启动完成前设好，才收得到启动时的点击
    shared = bridge
    UNUserNotificationCenter.current().delegate = bridge
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getPushProvider", "getPushToken":
      result(nil)  // 桌面不接远程推送
    case "requestPushPermission":
      result(false)
    case "getInitialNotificationTap":
      dartReady = true
      result(pendingTap)
      pendingTap = nil
    case "setActiveConversation", "setActiveGroup":
      // 是否弹通知由 DesktopNotifier 判断。调用方没有捕获异常，这里只能回成功
      result(nil)
    case "showNotification":
      showNotification(call.arguments, result: result)
    case "clearNotifications":
      clearNotifications()
      result(nil)
    case "cancelNotification":
      guard let id = call.arguments as? String, !id.isEmpty else {
        result(Self.badArguments(call.method))
        return
      }
      cancelNotification(id)
      result(nil)
    case "requestAttention":
      cancelAttention()
      // 一直跳到应用被激活或 cancelAttention；应用已在前台时系统不会跳
      attentionRequest = NSApp.requestUserAttention(.criticalRequest)
      result(nil)
    case "cancelAttention":
      cancelAttention()
      result(nil)
    case "setCallActive":
      guard let active = call.arguments as? Bool else {
        result(Self.badArguments(call.method))
        return
      }
      setCallActive(active)
      result(nil)
    case "confirmQuit":
      quitGate.finish()
      result(nil)
    case "microphoneUndetermined":
      result(AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined)
    case "openMicrophoneSettings":
      result(NSWorkspace.shared.open(Self.microphoneSettingsURL))
    case "permissions":
      permissions(result: result)
    case "requestNotifications":
      // 允许没允许由 Dart 再查一次 permissions，这里只告诉它用户选完了
      let reply = Reply(send: result)
      askNotifications { DispatchQueue.main.async { reply.send(nil) } }
    case "openSystemSettings":
      guard let kind = call.arguments as? String, let url = Self.settingsURL(kind) else {
        result(Self.badArguments(call.method))
        return
      }
      result(NSWorkspace.shared.open(url))
    case "loginItem":
      result(loginItem.state()?.rawValue)
    case "setLoginItem":
      guard let on = call.arguments as? Bool else {
        result(Self.badArguments(call.method))
        return
      }
      do {
        result(try loginItem.change(on)?.rawValue)
      } catch {
        result(
          FlutterError(code: "LOGIN_ITEM_FAILED", message: error.localizedDescription, details: nil))
      }
    case "openLoginItemSettings":
      loginItem.openSettings()
      result(nil)
    case "setBadge":
      guard let count = call.arguments as? Int else {
        result(Self.badArguments(call.method))
        return
      }
      NSApp.dockTile.badgeLabel = Self.badgeLabel(count)
      result(nil)
    case "readClipboard":
      readClipboard(from: .general, result: result)
    case "revealInFinder":
      guard let path = call.arguments as? String, path.hasPrefix("/") else {
        result(Self.badArguments(call.method))
        return
      }
      guard FileManager.default.fileExists(atPath: path) else {
        result(FlutterError(code: "FILE_NOT_FOUND", message: "文件不存在或无权访问", details: nil))
        return
      }
      NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      result(nil)
    case "startUpdate":
      guard let force = call.arguments as? Bool else {
        result(Self.badArguments(call.method))
        return
      }
      result(SparkleUpdater.shared.startUpdate(installOnQuit: force))
    case "discardUpdate":
      SparkleUpdater.shared.driver.discard()
      result(nil)
    case "installUpdate":
      SparkleUpdater.shared.driver.installNow()
      result(nil)
    case "cancelUpdate":
      SparkleUpdater.shared.driver.cancel()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 应用菜单的命令 `settings` 和 `check_updates`、通话中请求退出的 `quit_requested`、
  /// 关窗口、最小化或 ⌘H 之后的 `window_hidden`。
  func sendMenuCommand(_ name: String) {
    channel?.invokeMethod("onMenuCommand", arguments: name)
  }

  /// 系统设置的麦克风隐私页。苹果没有公开文档；13 起的写法与 Chromium 的
  /// base/mac/mac_util.mm 相同（它在 13、14、15、26 上测过），12 用旧的偏好设置面板。
  static var microphoneSettingsURL: URL { privacySettingsURL("Privacy_Microphone") }

  private static func privacySettingsURL(_ anchor: String) -> URL {
    if #available(macOS 13.0, *) {
      return URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)")!
    }
    return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
  }

  /// [kind] 对应的系统设置页面，名字与 Dart 的 SystemPermission 一致。
  static func settingsURL(_ kind: String) -> URL? {
    switch kind {
    case "microphone": return microphoneSettingsURL
    case "camera": return privacySettingsURL("Privacy_Camera")
    case "notifications":
      // 与系统里「通知」设置扩展的标识一致，id 让它直接定位到本应用
      let id = Bundle.main.bundleIdentifier ?? ""
      if #available(macOS 13.0, *) {
        return URL(
          string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")
      }
      return URL(string: "x-apple.systempreferences:com.apple.preference.notifications?id=\(id)")
    default: return nil
    }
  }

  // MARK: - 权限

  /// 只读状态，不会弹授权框
  private func permissions(result: @escaping FlutterResult) {
    let reply = Reply(send: result)
    // 回调在后台线程
    UNUserNotificationCenter.current().getNotificationSettings { @Sendable settings in
      let notifications = Self.permissionName(settings.authorizationStatus)
      DispatchQueue.main.async {
        reply.send([
          "notifications": notifications,
          "microphone": Self.permissionName(AVCaptureDevice.authorizationStatus(for: .audio)),
          "camera": Self.permissionName(AVCaptureDevice.authorizationStatus(for: .video)),
        ])
      }
    }
  }

  nonisolated static func permissionName(_ status: UNAuthorizationStatus) -> String {
    switch status {
    case .denied: return "denied"
    case .notDetermined: return "undetermined"
    default: return "granted"
    }
  }

  nonisolated static func permissionName(_ status: AVAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "granted"
    case .notDetermined: return "undetermined"
    default: return "denied"  // 拒绝，或被管理策略禁止
    }
  }

  static func badgeLabel(_ count: Int) -> String? {
    if count <= 0 { return nil }
    return count > 99 ? "99+" : String(count)
  }

  private static func badArguments(_ method: String) -> FlutterError {
    FlutterError(code: "BAD_ARGS", message: "\(method) 的参数不对", details: nil)
  }

  // MARK: - 通话

  private func setCallActive(_ active: Bool) {
    quitGate.callActive = active
    if active {
      guard callActivity == nil else { return }
      // userInitiated 含「不因闲置休眠」，也避免窗口隐藏后被系统降速。屏幕常亮不归这里管
      callActivity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiated, reason: "Call in progress")
    } else if let activity = callActivity {
      ProcessInfo.processInfo.endActivity(activity)
      callActivity = nil
    }
  }

  /// 通话进行中就通知 Dart 挂断，并返回 true 表示要稍后退出。
  func delayQuitForCall() -> Bool {
    guard channel != nil else { return false }
    return quitGate.delayQuit { sendMenuCommand("quit_requested") }
  }

  private func cancelAttention() {
    guard let request = attentionRequest else { return }
    NSApp.cancelUserAttentionRequest(request)
    attentionRequest = nil
  }

  // MARK: - 通知

  private func showNotification(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let args = arguments as? [String: Any],
      let id = args["id"] as? String, !id.isEmpty,
      let title = args["title"] as? String,
      let body = args["body"] as? String
    else {
      result(Self.badArguments("showNotification"))
      return
    }
    dartReady = true

    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.userInfo = Self.plainPayload(args["payload"] as? [AnyHashable: Any] ?? [:])
    // 不设 sound：提示音由 Dart 的 MessageSoundService 播
    let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)

    let ticket = notificationTickets.issue(id)
    let reply = Reply(send: result)
    // 只有第一次会弹授权框，之后直接回调已有的结果。badge 也要授权，否则 Dock 角标可能不显示。
    // 回调在后台线程
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) {
      @Sendable granted, error in
      let reason = error?.localizedDescription
      DispatchQueue.main.async {
        guard granted else {
          _ = self.notificationTickets.redeem(id, ticket)
          reply.send(
            FlutterError(code: "NOTIFICATION_DENIED", message: reason ?? "没有通知权限", details: nil))
          return
        }
        self.post(request, ticket: ticket, reply: reply)
      }
    }
  }

  private func post(_ request: UNNotificationRequest, ticket: Int, reply: Reply) {
    // 等授权期间已经登出、撤回，或同一标识又来了新的
    guard notificationTickets.redeem(request.identifier, ticket) else {
      reply.send(nil)
      return
    }
    UNUserNotificationCenter.current().add(request) { @Sendable error in
      let reason = error?.localizedDescription
      DispatchQueue.main.async {
        reply.send(
          reason.map { FlutterError(code: "NOTIFICATION_FAILED", message: $0, details: nil) })
      }
    }
  }

  private func cancelNotification(_ id: String) {
    notificationTickets.cancel(id)
    let center = UNUserNotificationCenter.current()
    center.removePendingNotificationRequests(withIdentifiers: [id])
    center.removeDeliveredNotifications(withIdentifiers: [id])
  }

  private func clearNotifications() {
    notificationTickets.cancelAll()
    pendingTap = nil
    let center = UNUserNotificationCenter.current()
    center.removeAllPendingNotificationRequests()
    center.removeAllDeliveredNotifications()
  }

  /// 只留字符串和数字：userInfo 里有 NSNull 等类型时系统会抛 Swift 接不住的异常。
  nonisolated static func plainPayload(_ source: [AnyHashable: Any]) -> [String: Any] {
    var values: [String: Any] = [:]
    for (key, value) in source {
      guard let key = key as? String, value is String || value is NSNumber else { continue }
      values[key] = value
    }
    return values
  }

  func openTap(_ payload: [String: Any]) {
    (NSApp.delegate as? AppDelegate)?.showMainWindow()
    if dartReady {
      channel?.invokeMethod("onNotificationTap", arguments: payload)
    } else {
      pendingTap = payload
    }
  }

  // MARK: - 剪贴板

  func readClipboard(from pasteboard: NSPasteboard, result: @escaping FlutterResult) {
    let urls =
      pasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    if !urls.isEmpty {
      // 有文件时不看图片：访达复制文件会附带文件图标
      readFiles(urls, result: result)
      return
    }

    let types = [UTType.png, .tiff, .jpeg, .heic].map {
      NSPasteboard.PasteboardType($0.identifier)
    }
    guard let type = pasteboard.availableType(from: types) else {
      result(nil)
      return
    }
    guard let data = pasteboard.data(forType: type) else {
      result(FlutterError(code: "CLIPBOARD_READ_FAILED", message: "读不到剪贴板里的图片", details: nil))
      return
    }
    let isPNG = type.rawValue == UTType.png.identifier
    let reply = Reply(send: result)
    // 大图转码要几百毫秒，不占主线程
    DispatchQueue.global(qos: .userInitiated).async {
      let png = isPNG ? data : Self.encodePNG(data)
      DispatchQueue.main.async {
        guard let png else {
          reply.send(FlutterError(code: "IMAGE_INVALID", message: "图片无法解码或过大", details: nil))
          return
        }
        guard png.count <= Self.maxImageBytes else {
          reply.send(FlutterError(code: "IMAGE_TOO_LARGE", message: "图片超过 50MB", details: nil))
          return
        }
        reply.send(["imagePng": FlutterStandardTypedData(bytes: png)])
      }
    }
  }

  /// 只回路径，不读内容，文件多大都不占内存；大小由 Dart 检查。文件夹发不了，跳过。
  private func readFiles(_ urls: [URL], result: @escaping FlutterResult) {
    var files: [String] = []
    var denied = false
    for item in urls {
      let url = (item as NSURL).filePathURL ?? item
      // 沙盒里读容器以外的文件靠剪贴板带来的访问权
      let scoped = item.startAccessingSecurityScopedResource()
      var isDirectory: ObjCBool = false
      let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
      let usable =
        exists && !isDirectory.boolValue && FileManager.default.isReadableFile(atPath: url.path)
      if usable {
        files.append(url.path)
        if scoped { scopedURLs.append(item) }
      } else {
        if !isDirectory.boolValue { denied = true }
        if scoped { item.stopAccessingSecurityScopedResource() }
      }
    }
    while scopedURLs.count > Self.maxScopedURLs {
      scopedURLs.removeFirst().stopAccessingSecurityScopedResource()
    }
    if files.isEmpty && denied {
      result(FlutterError(code: "FILE_ACCESS_DENIED", message: "剪贴板里的文件读不到", details: nil))
      return
    }
    result(["files": files])
  }

  /// 转成 PNG，按方向信息摆正，不带拍摄位置等元数据。解不开或像素过多时返回 nil。
  nonisolated static func encodePNG(_ data: Data) -> Data? {
    guard data.count <= maxRawImageBytes,
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = info[kCGImagePropertyPixelWidth] as? Int,
      let height = info[kCGImagePropertyPixelHeight] as? Int,
      width > 0, height > 0, width <= maxImagePixels / height
    else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: max(width, height),
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { return nil }
    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? output as Data : nil
  }
}

/// 系统可能在任意线程回调，碰界面和通道前都切回主线程。
extension NativeBridge: UNUserNotificationCenterDelegate {
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    // 该不该弹已由 DesktopNotifier 判断过；不返回的话，窗口在前台时系统不显示
    completionHandler([.banner, .list])
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
      let payload = TapPayload(
        values: Self.plainPayload(response.notification.request.content.userInfo))
      DispatchQueue.main.async { self.openTap(payload.values) }
    }
    completionHandler()
  }
}
