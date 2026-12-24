// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import AudioToolbox
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let pushChannelName = "secure_chat/push"
  private let incomingCallAlert = IncomingCallAlert()
  private let callKitBridge = CallKitBridge()
  /// Dart 问过一次能不能读本机数据、得到的是不能，等解锁后通知它
  private var isWaitingForFirstUnlock = false
  private var apnsTokenHex: String?
  private var pushChannel: FlutterMethodChannel?
  private var pendingNotificationTap: [String: Any]?
  /// 等待 APNs token 的 getPushToken 调用（token 未就绪时先挂起，回调到达后统一回复）
  private var pendingTokenRequests: [PendingTokenRequest] = []
  /// 等待 APNs token 的超时：已授权时通常几百毫秒就回调，但模拟器/无网络可能永远等不到
  private static let pushTokenTimeout: TimeInterval = 5
  /// 最近一次 APNs 注册失败原因；注册成功或重新发起注册时清空。
  /// 注册提前到了 didFinishLaunching，失败通常发生在 Flutter 引擎起来之前，
  /// 不记住的话之后每次 getPushToken 都要白等满超时才知道根本拿不到 token。
  private var apnsRegisterError: String?
  /// Flutter 设置的当前正在查看的聊天对方 user_id / group_id，push 到达时用于判断是否展示通知
  static var activeContactId: Int?
  static var activeGroupId: Int?

  /// 挂起中的 getPushToken 请求。
  /// 只在主线程访问（MethodChannel handler、APNs 回调、asyncAfter 均在主线程），无需加锁。
  private final class PendingTokenRequest {
    let result: FlutterResult
    var isFinished = false

    init(_ result: @escaping FlutterResult) {
      self.result = result
    }
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // 被来电推送拉起时系统等着上报，放在最前面
    callKitBridge.start()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(notifyIfDataBecameReadable),
      name: UIApplication.protectedDataDidBecomeAvailableNotification,
      object: nil
    )

    if let remoteNotification = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
      pendingNotificationTap = parseNotificationData(remoteNotification)
      NSLog("[Push] launchOptions remoteNotification: \(remoteNotification)")
      NSLog("[Push] parsed initial payload: \(String(describing: pendingNotificationTap))")
    }

    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self
    }

    // Apple 要求每次启动都注册 APNs（"You register your app and receive your device token
    // each time your app launches"）。已授权时不会弹窗；即使用户拒绝了通知授权，系统同样下发
    // device token，只是通知改为静默投递。不在这里注册，冷启动时 getPushToken 永远拿不到 token。
    // 参考 https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns
    startAPNsRegistration()

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// 收起 image_picker 打开的系统相机。走它自己的「取消」回调，Dart 那边才会收到结果。
  private static func dismissCamera() {
    for scene in UIApplication.shared.connectedScenes {
      for window in (scene as? UIWindowScene)?.windows ?? [] {
        var controller = window.rootViewController
        while let current = controller {
          if let picker = current as? UIImagePickerController, picker.sourceType == .camera {
            picker.delegate?.imagePickerControllerDidCancel?(picker)
            return
          }
          controller = current.presentedViewController
        }
      }
    }
  }

  /// UIScene 生命周期下 didFinishLaunching 时还没有窗口和 FlutterViewController，
  /// 插件注册和 MethodChannel 都在引擎创建后的这个回调里做（Flutter 官方迁移指南）。
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: pushChannelName,
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    pushChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      // self 为 nil 时也必须回复，否则 Flutter 侧的 await 会永远挂住
      guard let self = self else {
        result(FlutterError(code: "UNAVAILABLE", message: "AppDelegate 已释放", details: nil))
        return
      }
      switch call.method {
      case "getPushProvider":
        result("apns")
      case "getPushToken":
        self.handleGetPushToken(result: result)
      case "requestPushPermission":
        self.requestPushPermission(result: result)
      case "getInitialNotificationTap":
        result(self.consumePendingNotificationTap())
      case "setActiveConversation":
        AppDelegate.activeContactId = call.arguments as? Int
        result(nil)
      case "setActiveGroup":
        AppDelegate.activeGroupId = call.arguments as? Int
        result(nil)
      case "dismissCamera":
        Self.dismissCamera()
        result(nil)
      case "isProtectedDataAvailable":
        let isReadable = FirstUnlock.isDataReadable()
        self.isWaitingForFirstUnlock = !isReadable
        result(isReadable)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    callKitBridge.attach(messenger: engineBridge.applicationRegistrar.messenger())

    let alert = incomingCallAlert
    FlutterMethodChannel(
      name: "secure_chat/ringtone",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    ).setMethodCallHandler { call, result in
      switch call.method {
      case "startAlert":
        let recording = call.arguments as? Bool ?? false
        alert.start(recording: recording)
        result(!recording)
      case "stopAlert":
        alert.stop()
        result(nil)
      case "releaseAudio":
        alert.releaseAudio()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let hex = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
    apnsTokenHex = hex
    apnsRegisterError = nil
    NSLog("[Push] APNs token updated")
    // 放行所有正在等 token 的 getPushToken 调用
    finishAllTokenRequests(with: hex)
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
    apnsRegisterError = error.localizedDescription
    // 注册失败必须放行挂起的 getPushToken，否则 Flutter 侧要白等到超时才继续
    finishAllTokenRequests(with: FlutterError(
      code: "APNS_REGISTER_FAILED",
      message: error.localizedDescription,
      details: nil
    ))
    DispatchQueue.main.async { [weak self] in
      self?.pushChannel?.invokeMethod("onPushTokenError", arguments: error.localizedDescription)
    }
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }

  @objc private func notifyIfDataBecameReadable() {
    guard isWaitingForFirstUnlock, FirstUnlock.isDataReadable() else { return }
    isWaitingForFirstUnlock = false
    pushChannel?.invokeMethod("onProtectedDataAvailable", arguments: nil)
  }

  /// 回到前台：清角标、补注册 APNs、清掉已投递的通知。
  /// UIScene 生命周期下系统不再调用 applicationDidBecomeActive，由 SceneDelegate 转调。
  func handleSceneDidBecomeActive() {
    // 应用挂起时可能错过解锁通知
    notifyIfDataBecameReadable()
    let application = UIApplication.shared
    application.applicationIconBadgeNumber = 0
    // Apple 文档对注册失败的要求是"set a flag and try to register again at a later time"。
    // 回到前台是天然的重试点：断网冷启动失败后，联网再切回前台就能把 token 补上。
    if apnsTokenHex == nil {
      startAPNsRegistration()
    }
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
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

  /// token 已就绪就立即返回；未就绪时挂起 result，等 APNs 回调到达再回复。
  /// 对齐 Android 侧「等异步任务完成再 success」的写法（MainActivity.kt getPushToken），
  /// 避免 Flutter 拿到 nil 后把空 token 上报给后端。
  private func handleGetPushToken(result: @escaping FlutterResult) {
    if let hex = apnsTokenHex, !hex.isEmpty {
      result(hex)
      return
    }

    // 注册已经失败过就立刻回错误：模拟器/断网/缺 aps-environment 时失败往往早于
    // 第一次 getPushToken，挂起只会让每次调用都白等满 5 秒。
    if let failure = apnsRegisterError {
      result(FlutterError(code: "APNS_REGISTER_FAILED", message: failure, details: nil))
      return
    }

    let request = PendingTokenRequest(result)
    pendingTokenRequests.append(request)

    DispatchQueue.main.asyncAfter(deadline: .now() + AppDelegate.pushTokenTimeout) { [weak self] in
      guard !request.isFinished else { return }
      guard let self = self else {
        // self 已释放同样必须回复，否则 Flutter 侧的 await 会永远挂住
        request.isFinished = true
        request.result(nil)
        return
      }
      NSLog("[Push] getPushToken 等待 APNs token 超时(\(AppDelegate.pushTokenTimeout)s)，本次返回空")
      self.finish(request, with: self.apnsTokenHex)
    }
  }

  private func finish(_ request: PendingTokenRequest, with value: Any?) {
    guard !request.isFinished else { return }
    request.isFinished = true
    pendingTokenRequests.removeAll { $0 === request }
    request.result(value)
  }

  private func finishAllTokenRequests(with value: Any?) {
    // Swift 数组是值类型，for-in 遍历的是副本，循环里改 pendingTokenRequests 是安全的
    for request in pendingTokenRequests {
      finish(request, with: value)
    }
  }

  /// 发起 APNs 注册，并清掉上一次的失败原因
  private func startAPNsRegistration() {
    apnsRegisterError = nil
    UIApplication.shared.registerForRemoteNotifications()
  }

  /// 请求通知授权，并把真实的 granted 结果回传 Flutter（此前无论授权成败都返回 true）
  private func requestPushPermission(result: @escaping FlutterResult) {
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
        if let error = error {
          NSLog("[Push] requestAuthorization error: \(error.localizedDescription)")
        }
        NSLog("[Push] 通知授权结果: granted=\(granted)")
        DispatchQueue.main.async {
          // 拒绝授权也要注册 APNs：token 照常下发，只是通知静默投递，
          // 这样用户之后在系统设置里打开通知就能立刻生效。
          self.startAPNsRegistration()
          result(granted)
        }
      }
    } else {
      DispatchQueue.main.async {
        let settings = UIUserNotificationSettings(types: [.alert, .badge, .sound], categories: nil)
        UIApplication.shared.registerUserNotificationSettings(settings)
        UIApplication.shared.registerForRemoteNotifications()
        result(true)
      }
    }
  }
}

/// 来电响铃时的循环震动和音频会话。铃声由 ringtone_service.dart 播放。
/// 只在主线程使用（MethodChannel handler 和 Timer 都在主线程）。
private final class IncomingCallAlert {
  private var timer: Timer?
  /// 响铃前的音频类别，还回去之后为 nil
  private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

  /// [recording] 正在录语音消息：换类别会让录音失效，所以只震动、不出声。
  /// 不能改成看类别是不是 playAndRecord：通话和录音结束后类别都不会还原，之后的来电就都不响了。
  func start(recording: Bool) {
    stop()
    let session = AVAudioSession.sharedInstance()
    if recording {
      // 录音时系统默认不震动
      try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
    } else {
      if previous == nil {
        previous = (session.category, session.mode, session.categoryOptions)
      }
      // soloAmbient 跟随静音开关；播放、通话用的类别都不理会它
      do {
        try session.setCategory(.soloAmbient, mode: .default, options: [])
        try session.setActive(true)
      } catch {
        NSLog("[Ringtone] 切换响铃音频会话失败: \(error.localizedDescription)")
      }
    }
    // 静音时震不震由系统设置决定
    AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
      AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
    let session = AVAudioSession.sharedInstance()
    if session.allowHapticsAndSystemSoundsDuringRecording {
      try? session.setAllowHapticsAndSystemSoundsDuringRecording(false)
    }
  }

  /// 铃声停下之后调用。类别已被通话改掉时不动它，否则接通后会没有声音。
  func releaseAudio() {
    guard let (category, mode, options) = previous else { return }
    previous = nil
    let session = AVAudioSession.sharedInstance()
    guard session.category == .soloAmbient else { return }
    do {
      // 让被铃声打断的音乐等可以继续。接听的话，通话随后会自己启用
      try session.setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
      NSLog("[Ringtone] 停用响铃音频会话失败: \(error.localizedDescription)")
    }
    do {
      try session.setCategory(category, mode: mode, options: options)
    } catch {
      NSLog("[Ringtone] 恢复音频会话失败: \(error.localizedDescription)")
    }
  }
}

/// iOS 27 起用新 SDK 编译的 App 必须采用 UIScene 生命周期，否则启动即崩溃。
/// 必须继承 FlutterSceneDelegate（Flutter 官方迁移指南）。
class SceneDelegate: FlutterSceneDelegate {
  override func sceneDidBecomeActive(_ scene: UIScene) {
    super.sceneDidBecomeActive(scene)
    (UIApplication.shared.delegate as? AppDelegate)?.handleSceneDidBecomeActive()
  }
}
