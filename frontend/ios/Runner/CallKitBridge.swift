import CallKit
import Flutter
import Foundation
import PushKit
import UIKit
import UserNotifications

/// 来电推送的内容。推送不可信，任何一项不合规都得不到实例。
struct CallPush: Equatable {
  let callId: String
  let fromUserId: Int64
  /// 发送时还剩多少秒响铃
  let ttl: Int

  init?(_ payload: [AnyHashable: Any]) {
    guard payload["t"] as? String == "call",
          CallPush.integer(payload["v"]) == 1,
          let callId = payload["call_id"] as? String, CallPush.isCallId(callId),
          let from = CallPush.integer(payload["from"]), from > 0,
          let ttl = CallPush.integer(payload["ttl"]), (1...120).contains(ttl)
    else { return nil }
    self.callId = callId
    self.fromUserId = from
    self.ttl = Int(ttl)
  }

  /// call_id 的 32 个字符加上连字符就是 CallKit 用的 UUID。
  var uuid: UUID? {
    var text = callId
    for offset in [20, 16, 12, 8] {
      text.insert("-", at: text.index(text.startIndex, offsetBy: offset))
    }
    return UUID(uuidString: text)
  }

  /// 只认小写，和 call_signal_codec.dart 一致。按字节比，全角数字之类的不会混进来。
  private static func isCallId(_ text: String) -> Bool {
    text.utf8.count == 32 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  /// JSON 的 true 也是 NSNumber，要单独排除。
  private static func integer(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    return Int64(exactly: number)
  }
}

/// 收到来电推送后做什么。没有「忽略」这一项：不上报 CallKit 会被系统终止应用。
enum CallPushDecision: Equatable {
  case ring(CallPush, UUID)
  case endImmediately(Reason)

  enum Reason: String {
    /// 推送不合规
    case invalid
    /// 重启后还没解锁过，读不到本机数据
    case locked
    case notReady
    /// 已经在响，包括同一通的重复推送
    case busy
    /// 这一通在本机已经结束
    case ended
  }

  static func make(
    payload: [AnyHashable: Any],
    dataReadable: Bool,
    ready: @autoclosure () -> Bool,
    busy: Bool,
    endedCallIds: [String]
  ) -> CallPushDecision {
    guard let push = CallPush(payload), let uuid = push.uuid else { return .endImmediately(.invalid) }
    guard dataReadable else { return .endImmediately(.locked) }
    guard ready() else { return .endImmediately(.notReady) }
    guard !busy else { return .endImmediately(.busy) }
    guard !endedCallIds.contains(push.callId) else { return .endImmediately(.ended) }
    return .ring(push, uuid)
  }
}

/// 设备重启后解锁过没有。
///
/// 不能用 UIApplication.isProtectedDataAvailable：它在每次锁屏时都为假，
/// 而应用的文件是系统默认级别，解锁过一次之后锁屏也能读。这里直接读一个同级别的文件来判断。
enum FirstUnlock {
  static let probeURL = FileManager.default
    .urls(for: .libraryDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("first_unlock_probe")

  static func isDataReadable(probe: URL = probeURL) -> Bool {
    do {
      _ = try Data(contentsOf: probe)
      return true
    } catch CocoaError.fileReadNoSuchFile {
      do {
        try Data([1]).write(to: probe, options: .completeFileProtectionUntilFirstUserAuthentication)
        return true
      } catch {
        return !isPermissionError(error)
      }
    } catch {
      return !isPermissionError(error)
    }
  }

  /// 磁盘满之类的错误不算没解锁，否则应用会一直等一个不会来的解锁事件。
  private static func isPermissionError(_ error: Error) -> Bool {
    let code = (error as? CocoaError)?.code
    return code == .fileReadNoPermission || code == .fileWriteNoPermission
  }
}

/// CXProvider 里用到的两个方法，测试时换成假的。
protocol CallReporter: AnyObject {
  func reportNewIncomingCall(
    with UUID: UUID, update: CXCallUpdate, completion: @escaping @Sendable (Error?) -> Void)
  func reportCall(with UUID: UUID, endedAt dateEnded: Date?, reason endedReason: CXCallEndedReason)
}

extension CXProvider: CallReporter {}

/// 收 VoIP 推送并向 CallKit 上报来电，另一头是 Dart 的 SystemCallAlert。
/// 只在主线程使用：PushKit、CallKit 的回调队列都指定为主队列，MethodChannel 也在主线程。
final class CallKitBridge: NSObject {
  /// 设备地区在这里面时不用 CallKit，来电改走普通推送。上中国区商店前加入 "CN"。
  static let callKitDisabledRegions: Set<String> = []

  static func isCallKitEnabled(
    region: String? = Locale.current.region?.identifier,
    disabledRegions: Set<String> = callKitDisabledRegions
  ) -> Bool {
    guard let region = region else { return true }
    return !disabledRegions.contains(region)
  }

  private struct RingingCall {
    let push: CallPush
    let uuid: UUID
    let expiresAt: Date

    var arguments: [String: Any] {
      [
        "callId": push.callId,
        "fromUserId": push.fromUserId,
        "expMs": Int64(expiresAt.timeIntervalSince1970 * 1000),
      ]
    }
  }

  private static let readyKey = "call_alert_ready"
  private static let friendNamesKey = "call_alert_friend_names"
  private static let unknownCaller = "Bat Talk 来电"
  private static let maxEndedCallIds = 8

  private let defaults: UserDefaults
  private let isDataReadable: () -> Bool
  private let notifyLockedCall: () -> Void
  private var reporter: CallReporter?
  private var pushRegistry: PKPushRegistry?
  private var channel: FlutterMethodChannel?

  /// 还没收到过为 nil，失效后为空串
  private var token: String?
  private var ringing: RingingCall?
  private var expiry: DispatchWorkItem?
  /// 用户已在系统界面点了挂断，Dart 还没取走
  private var declined: RingingCall?
  /// 最近结束的几通，迟到或重放的推送不再响
  private var endedCallIds: [String] = []

  init(
    defaults: UserDefaults = .standard,
    isDataReadable: @escaping () -> Bool = { FirstUnlock.isDataReadable() },
    notifyLockedCall: @escaping () -> Void = CallKitBridge.postLockedCallNotification
  ) {
    self.defaults = defaults
    self.isDataReadable = isDataReadable
    self.notifyLockedCall = notifyLockedCall
    super.init()
  }

  /// 要在 didFinishLaunching 里调用：被推送拉起时，系统等着这里接收推送。
  func start() {
    guard CallKitBridge.isCallKitEnabled() else { return }

    let configuration = CXProviderConfiguration()
    configuration.supportsVideo = false
    configuration.supportedHandleTypes = [.generic]
    configuration.maximumCallGroups = 1
    configuration.maximumCallsPerCallGroup = 1
    // 不在系统电话应用里留通话记录
    configuration.includesCallsInRecents = false
    let provider = CXProvider(configuration: configuration)
    // 队列不能传 nil，否则上报的完成回调不在主线程
    provider.setDelegate(self, queue: .main)
    start(reporter: provider)

    let registry = PKPushRegistry(queue: .main)
    registry.delegate = self
    registry.desiredPushTypes = [.voIP]
    pushRegistry = registry
  }

  func start(reporter: CallReporter) {
    self.reporter = reporter
  }

  // MARK: - 本机保存的状态

  /// 没设过算假。
  var isReady: Bool {
    get { defaults.bool(forKey: CallKitBridge.readyKey) }
    set { defaults.set(newValue, forKey: CallKitBridge.readyKey) }
  }

  func setFriendNames(_ names: [Int64: String]) {
    let stored = Dictionary(uniqueKeysWithValues: names.map { (String($0.key), $0.value) })
    defaults.set(stored, forKey: CallKitBridge.friendNamesKey)
  }

  func callerName(_ userId: Int64) -> String {
    let names = defaults.dictionary(forKey: CallKitBridge.friendNamesKey)
    guard let raw = names?[String(userId)] as? String else { return CallKitBridge.unknownCaller }
    let printable = raw.components(separatedBy: .controlCharacters).joined()
    let name = printable.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)
    return name.isEmpty ? CallKitBridge.unknownCaller : String(name)
  }

  // MARK: - 推送

  /// 每条推送都上报一次，completion 在上报完成后调用一次。
  func handlePush(_ payload: [AnyHashable: Any], completion: @escaping () -> Void) {
    guard let reporter = reporter else {
      NSLog("[CallKit] 收到推送时还没有 CXProvider")
      completion()
      return
    }

    let decision = CallPushDecision.make(
      payload: payload,
      dataReadable: isDataReadable(),
      ready: isReady,
      busy: ringing != nil,
      endedCallIds: endedCallIds
    )
    switch decision {
    case .ring(let push, let uuid):
      NSLog("[CallKit] 收到来电推送，开始响铃")
      let call = RingingCall(
        push: push, uuid: uuid, expiresAt: Date().addingTimeInterval(TimeInterval(push.ttl)))
      // 上报完成之前就记下，紧跟着的第二条推送才知道已经有一通
      ringing = call
      declined = nil
      scheduleExpiry(of: call)
      let update = makeUpdate(userId: push.fromUserId, name: callerName(push.fromUserId))
      reporter.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
        if let error = error {
          // 勿扰、专注模式等：系统不显示，本机不响，也不替用户拒接
          NSLog("[CallKit] 系统没有显示来电: \(error.localizedDescription)")
          self?.clearRinging(uuid)
        }
        completion()
      }
    case .endImmediately(let reason):
      NSLog("[CallKit] 来电上报后立刻结束: \(reason.rawValue)")
      // 用新的 UUID：重复推送的 call_id 会和正在响的那一通撞上，结束时也会误伤它
      let uuid = UUID()
      let update = makeUpdate(userId: 0, name: CallKitBridge.unknownCaller)
      reporter.reportNewIncomingCall(with: uuid, update: update) { error in
        if error == nil {
          reporter.reportCall(with: uuid, endedAt: nil, reason: .failed)
        }
        completion()
      }
      if reason == .locked { notifyLockedCall() }
    }
  }

  private func makeUpdate(userId: Int64, name: String) -> CXCallUpdate {
    let update = CXCallUpdate()
    // 通用类型，系统不会拿它去匹配通讯录
    update.remoteHandle = CXHandle(type: .generic, value: "bt:\(userId)")
    update.localizedCallerName = name
    update.hasVideo = false
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = false
    return update
  }

  private func scheduleExpiry(of call: RingingCall) {
    expiry?.cancel()
    let item = DispatchWorkItem { [weak self] in
      self?.finish(call.uuid, reason: .unanswered)
    }
    expiry = item
    // 用墙上时钟，设备休眠的时间也算在内
    DispatchQueue.main.asyncAfter(
      wallDeadline: .now() + .seconds(call.push.ttl), execute: item)
  }

  /// 由应用结束正在响的来电。不是这一通时什么都不做。
  private func finish(_ uuid: UUID, reason: CXCallEndedReason) {
    guard clearRinging(uuid) != nil else { return }
    reporter?.reportCall(with: uuid, endedAt: nil, reason: reason)
  }

  @discardableResult
  private func clearRinging(_ uuid: UUID) -> RingingCall? {
    guard let call = ringing, call.uuid == uuid else { return nil }
    ringing = nil
    expiry?.cancel()
    expiry = nil
    endedCallIds.append(call.push.callId)
    if endedCallIds.count > CallKitBridge.maxEndedCallIds { endedCallIds.removeFirst() }
    return call
  }

  static func postLockedCallNotification() {
    let content = UNMutableNotificationContent()
    content.title = "Bat Talk"
    content.body = "解锁后查看未接来电"
    content.sound = .default
    // 标识固定，多次来电只留一条
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: "call_before_first_unlock", content: content, trigger: nil)
    ) { error in
      if let error = error {
        NSLog("[CallKit] 发送未接来电通知失败: \(error.localizedDescription)")
      }
    }
  }

  // MARK: - secure_chat/call_alert 通道

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "secure_chat/call_alert", binaryMessenger: messenger)
    self.channel = channel
    NSLog("[CallKit] 引擎已就绪，来电通道已挂上")
    channel.setMethodCallHandler { [weak self] call, result in
      // self 为 nil 时也必须回复，否则 Dart 侧的 await 会永远挂住
      guard let self = self else {
        result(FlutterError(code: "UNAVAILABLE", message: "CallKitBridge 已释放", details: nil))
        return
      }
      switch call.method {
      case "voipToken":
        result(self.voipToken())
      case "takePending":
        result(self.takePending())
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// 没有时为空串，和 onVoipToken 一致。
  func voipToken() -> String {
    token ?? pushRegistry?.pushToken(for: .voIP).map(CallKitBridge.hex) ?? ""
  }

  /// 正在响的来电，或用户已经挂断、Dart 还不知道的来电；都没有时为 nil。
  /// 正在响的每次都返回，挂断只返回一次。
  func takePending() -> [String: Any]? {
    if let call = ringing { return call.arguments }
    guard let call = declined else { return nil }
    declined = nil
    guard call.expiresAt > Date() else { return nil }
    return call.arguments.merging(["action": "decline"]) { $1 }
  }

  private func updateToken(_ value: String) {
    guard token != value else { return }
    token = value
    channel?.invokeMethod("onVoipToken", arguments: value)
  }

  private static func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }
}

extension CallKitBridge: PKPushRegistryDelegate {
  func pushRegistry(
    _ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType
  ) {
    guard type == .voIP else { return }
    updateToken(CallKitBridge.hex(pushCredentials.token))
  }

  func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    guard type == .voIP else { return }
    updateToken("")
  }

  func pushRegistry(
    _ registry: PKPushRegistry,
    didReceiveIncomingPushWith payload: PKPushPayload,
    for type: PKPushType,
    completion: @escaping () -> Void
  ) {
    // 只注册了 voIP，不按类型过滤，免得漏报
    handlePush(payload.dictionaryPayload, completion: completion)
  }
}

extension CallKitBridge: CXProviderDelegate {
  func providerDidReset(_ provider: CXProvider) {
    if let call = ringing { clearRinging(call.uuid) }
  }

  /// 还不能从系统界面接通（任务 I2），先以失败结束，不打开麦克风。
  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    action.fail()
    finish(action.callUUID, reason: .failed)
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    declined = clearRinging(action.callUUID) ?? declined
    action.fulfill()
  }
}
