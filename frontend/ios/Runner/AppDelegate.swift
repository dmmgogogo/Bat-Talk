import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let pushChannelName = "secure_chat/push"
  private var apnsTokenHex: String?
  private var pushChannel: FlutterMethodChannel?
  private var pendingNotificationTap: [String: Any]?
  /// Flutter 设置的当前正在查看的聊天对方 user_id / group_id，push 到达时用于判断是否展示通知
  static var activeContactId: Int?
  static var activeGroupId: Int?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if let remoteNotification = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
      pendingNotificationTap = parseNotificationData(remoteNotification)
      NSLog("[Push] launchOptions remoteNotification: \(remoteNotification)")
      NSLog("[Push] parsed initial payload: \(String(describing: pendingNotificationTap))")
    }

    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self
    }

    GeneratedPluginRegistrant.register(with: self)

    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(name: pushChannelName, binaryMessenger: controller.binaryMessenger)
      pushChannel = channel
      channel.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "getPushProvider":
          result("apns")
        case "getPushToken":
          result(self?.apnsTokenHex)
        case "requestPushPermission":
          self?.requestPushPermission()
          result(true)
        case "getInitialNotificationTap":
          result(self?.consumePendingNotificationTap())
        case "setActiveConversation":
          AppDelegate.activeContactId = call.arguments as? Int
          result(nil)
        case "setActiveGroup":
          AppDelegate.activeGroupId = call.arguments as? Int
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let hex = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
    apnsTokenHex = hex
    NSLog("[Push] APNs token updated")
    // 主动推送给 Flutter，兼容 token 比设备注册流程晚到达的情况
    DispatchQueue.main.async { [weak self] in
      self?.pushChannel?.invokeMethod("onPushTokenRefresh", arguments: hex)
    }
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    NSLog("[Push] APNs register failed: \(error.localizedDescription)")
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    application.applicationIconBadgeNumber = 0
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
    super.applicationDidBecomeActive(application)
  }

  @available(iOS 10.0, *)
  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let userInfo = notification.request.content.userInfo
    let parsed = parseNotificationData(userInfo)
    let pushType = parsed["type"] as? String ?? ""

    // 私聊：type=="message" 且正在查看同一个联系人 → 吞掉
    if pushType == "message",
       let activeId = AppDelegate.activeContactId,
       let fromId = toInt(parsed["from_user_id"]),
       activeId == fromId {
      NSLog("[Push] 吞掉私聊通知: 正在查看 from_user_id=%d", fromId)
      completionHandler([])
      return
    }

    // 群聊：type=="group_message" 且正在查看同一个群 → 吞掉
    if pushType == "group_message",
       let activeGid = AppDelegate.activeGroupId,
       let gid = toInt(parsed["group_id"]),
       activeGid == gid {
      NSLog("[Push] 吞掉群聊通知: 正在查看 group_id=%d", gid)
      completionHandler([])
      return
    }

    completionHandler([.banner, .sound, .badge])
  }

  @available(iOS 10.0, *)
  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let payload = parseNotificationData(response.notification.request.content.userInfo)
    NSLog("[Push] didReceive notification tap userInfo: \(response.notification.request.content.userInfo)")
    NSLog("[Push] parsed tap payload: \(payload)")
    pendingNotificationTap = payload
    DispatchQueue.main.async { [weak self] in
      UIApplication.shared.applicationIconBadgeNumber = 0
      self?.pushChannel?.invokeMethod("onNotificationTap", arguments: payload)
    }
    completionHandler()
  }

  private func consumePendingNotificationTap() -> [String: Any]? {
    let payload = pendingNotificationTap
    pendingNotificationTap = nil
    return payload
  }

  private func parseNotificationData(_ userInfo: [AnyHashable: Any]) -> [String: Any] {
    var data: [String: Any] = [:]

    let source: [AnyHashable: Any]
    if let nested = userInfo["data"] as? [AnyHashable: Any] {
      source = nested
    } else {
      source = userInfo
    }

    if let type = source["type"] as? String {
      data["type"] = type
    }
    if let fromUserID = source["from_user_id"] {
      data["from_user_id"] = fromUserID
    }
    if let conversationID = source["conversation_id"] {
      data["conversation_id"] = conversationID
    }
    if let fromUsername = source["from_username"] as? String {
      data["from_username"] = fromUsername
    }
    if let groupID = source["group_id"] {
      data["group_id"] = groupID
    }
    return data
  }

  /// APNs 自定义数据可能是 Int、String 或 NSNumber，统一转 Int
  private func toInt(_ value: Any?) -> Int? {
    if let i = value as? Int { return i }
    if let n = value as? NSNumber { return n.intValue }
    if let s = value as? String { return Int(s) }
    return nil
  }

  private func requestPushPermission() {
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
        if let error = error {
          NSLog("[Push] requestAuthorization error: \(error.localizedDescription)")
        }
        if granted {
          DispatchQueue.main.async {
            UIApplication.shared.registerForRemoteNotifications()
          }
        }
      }
    } else {
      DispatchQueue.main.async {
        let settings = UIUserNotificationSettings(types: [.alert, .badge, .sound], categories: nil)
        UIApplication.shared.registerUserNotificationSettings(settings)
        UIApplication.shared.registerForRemoteNotifications()
      }
    }
  }
}
