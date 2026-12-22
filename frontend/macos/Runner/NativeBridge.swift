import Cocoa
import FlutterMacOS
import ImageIO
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

/// 桌面原生桥，通道 `secure_chat/push`（docs/desktop-and-distribution-plan.md 2.1）。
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

  private var channel: FlutterMethodChannel?

  /// Dart 能处理 onNotificationTap 之前的点击（点通知启动应用）先存着，
  /// 由 getInitialNotificationTap 取走
  private var dartReady = false
  private var pendingTap: [String: Any]?

  /// 清除通知时加一，让还在等授权的旧通知作废
  private var notificationGeneration = 0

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
    case "checkForUpdates":
      SparkleUpdater.shared.checkForUpdates()
      // Sparkle 没接入（U3 才写入 SUFeedURL）时什么也不会打开，回 false 让 Dart 改开下载页
      result(Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 应用菜单的命令，目前只有 `settings`。
  func sendMenuCommand(_ name: String) {
    channel?.invokeMethod("onMenuCommand", arguments: name)
  }

  static func badgeLabel(_ count: Int) -> String? {
    if count <= 0 { return nil }
    return count > 99 ? "99+" : String(count)
  }

  private static func badArguments(_ method: String) -> FlutterError {
    FlutterError(code: "BAD_ARGS", message: "\(method) 的参数不对", details: nil)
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

    let generation = notificationGeneration
    let reply = Reply(send: result)
    // 只有第一次会弹授权框，之后直接回调已有的结果。badge 也要授权，否则 Dock 角标可能不显示。
    // 回调在后台线程
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge]) {
      @Sendable granted, error in
      let reason = error?.localizedDescription
      DispatchQueue.main.async {
        guard granted else {
          reply.send(
            FlutterError(code: "NOTIFICATION_DENIED", message: reason ?? "没有通知权限", details: nil))
          return
        }
        self.post(request, generation: generation, reply: reply)
      }
    }
  }

  private func post(_ request: UNNotificationRequest, generation: Int, reply: Reply) {
    // 等授权期间已经登出
    guard generation == notificationGeneration else {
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

  private func clearNotifications() {
    notificationGeneration += 1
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

  private func openTap(_ payload: [String: Any]) {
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
