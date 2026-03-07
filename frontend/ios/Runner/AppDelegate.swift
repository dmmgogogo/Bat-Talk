import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let pushChannelName = "secure_chat/push"
  private var apnsTokenHex: String?
  private var pushChannel: FlutterMethodChannel?
  private var pendingNotificationTap: [String: Any]?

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
    return data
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
