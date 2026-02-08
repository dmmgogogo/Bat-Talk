import Flutter
import UIKit
import UserNotifications

@UIApplicationMain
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
    }

    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
        if let error = error {
          NSLog("[Push] requestAuthorization error: \(error.localizedDescription)")
        }
        if granted {
          DispatchQueue.main.async {
            application.registerForRemoteNotifications()
          }
        }
      }
    } else {
      let settings = UIUserNotificationSettings(types: [.alert, .badge, .sound], categories: nil)
      application.registerUserNotificationSettings(settings)
      application.registerForRemoteNotifications()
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
    apnsTokenHex = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
    NSLog("[Push] APNs token updated")
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    NSLog("[Push] APNs register failed: \(error.localizedDescription)")
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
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
    pendingNotificationTap = payload
    DispatchQueue.main.async { [weak self] in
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
    if let type = userInfo["type"] as? String {
      data["type"] = type
    }
    if let fromUserID = userInfo["from_user_id"] {
      data["from_user_id"] = fromUserID
    }
    if let conversationID = userInfo["conversation_id"] {
      data["conversation_id"] = conversationID
    }
    if let fromUsername = userInfo["from_username"] as? String {
      data["from_username"] = fromUsername
    }
    return data
  }
}
