import AVFoundation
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
  static func uuid(_ callId: String) -> UUID? {
    guard isCallId(callId) else { return nil }
    var text = callId
    for offset in [20, 16, 12, 8] {
      text.insert("-", at: text.index(text.startIndex, offsetBy: offset))
    }
    return UUID(uuidString: text)
  }

  /// 只认小写，和 call_signal_codec.dart 一致。按字节比，全角数字之类的不会混进来。
  static func isCallId(_ text: String) -> Bool {
    text.utf8.count == 32 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  /// JSON 的 true 也是 NSNumber，要单独排除。
  static func integer(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    return Int64(exactly: number)
  }
}

/// 收到来电推送后做什么。没有「忽略」这一项：不上报 CallKit 会被系统终止应用。
enum CallPushDecision: Equatable {
  case ring(CallPush, UUID)
  /// 这一通已经在本机响铃或通话中，用同一个 UUID 再报一次：
  /// 系统回「已存在」，不会再弹一个界面，也就不会闪一下。
  /// 文档只说要调用上报方法、没说报错时算不算，要在真机上确认；不算的话改成 endImmediately(.busy)。
  case reportAgain
  case endImmediately(Reason)

  enum Reason: String {
    /// 推送不合规
    case invalid
    /// 重启后还没解锁过，读不到本机数据
    case locked
    case notReady
    /// 应用内正有电话，或本机有另一通在响铃、通话中或拨出中
    case busy
    /// 这一通在本机已经结束
    case ended
  }

  static func make(
    payload: [AnyHashable: Any],
    dataReadable: Bool,
    ready: @autoclosure () -> Bool,
    activeCallId: String?,
    appBusy: Bool,
    endedCallIds: [String]
  ) -> CallPushDecision {
    guard let push = CallPush(payload), let uuid = CallPush.uuid(push.callId) else {
      return .endImmediately(.invalid)
    }
    guard push.callId != activeCallId else { return .reportAgain }
    guard dataReadable else { return .endImmediately(.locked) }
    guard ready() else { return .endImmediately(.notReady) }
    guard activeCallId == nil, !appBusy else { return .endImmediately(.busy) }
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

/// 系统界面和通知上的文字，跟随系统语言。和 app_text.dart 一样只有三种，其余语言用英文。
struct CallTexts: Equatable {
  let unknownCaller: String
  /// 同 call_alert_missed_body
  let missedCall: String

  static func forLanguages(_ languages: [String] = Locale.preferredLanguages) -> CallTexts {
    let language = languages.first?.lowercased() ?? ""
    if language.hasPrefix("zh") {
      return CallTexts(unknownCaller: "Bat Talk 来电", missedCall: "你有一通未接来电")
    }
    if language.hasPrefix("ja") {
      return CallTexts(unknownCaller: "Bat Talk の着信", missedCall: "不在着信があります")
    }
    return CallTexts(unknownCaller: "Bat Talk call", missedCall: "You have a missed call")
  }
}

/// CXProvider 里用到的方法，测试时换成假的。
protocol CallReporter: AnyObject {
  func reportNewIncomingCall(
    with UUID: UUID, update: CXCallUpdate, completion: @escaping @Sendable (Error?) -> Void)
  func reportCall(with UUID: UUID, updated update: CXCallUpdate)
  func reportCall(with UUID: UUID, endedAt dateEnded: Date?, reason endedReason: CXCallEndedReason)
  func reportOutgoingCall(with UUID: UUID, startedConnectingAt dateStartedConnecting: Date?)
  func reportOutgoingCall(with UUID: UUID, connectedAt dateConnected: Date?)
}

extension CXProvider: CallReporter {}

/// 收 VoIP 推送、向 CallKit 上报来电和拨出，另一头是 Dart 的 SystemCallAlert，
/// 通道的参数格式以 system_call_alert.dart 为准。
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

  typealias TransactionRequest = (CXTransaction, @escaping (Error?) -> Void) -> Void

  /// 系统界面上的一通电话，同一时间只有一通。
  private struct Call {
    enum Phase {
      case ringing
      /// 用户点了接听，等 Dart 接通
      case answering
      /// 已请求拨出，系统还没确认
      case starting
      case dialing
      case connected
    }

    let callId: String
    let userId: Int64
    let uuid: UUID
    var phase: Phase
    var expiresAt = Date.distantFuture
    /// 用户点的接听 Dart 已经回执（ackPending）
    var isAnswerAcked = false
    /// 系统接受了上报
    var isShown = false

    var incomingArguments: [String: Any] {
      [
        "callId": callId,
        "fromUserId": userId,
        "expMs": Int64(expiresAt.timeIntervalSince1970 * 1000),
      ]
    }
    var actionArguments: [String: Any] { ["callId": callId, "fromUserId": userId] }
  }

  private static let readyKey = "call_alert_ready"
  private static let friendNamesKey = "call_alert_friend_names"
  private static let maxEndedCallIds = 8
  private static let maxDeclined = 4
  /// 响铃最多这么久，和推送里 ttl 的上限相同
  private static let maxRing: TimeInterval = 120

  private let defaults: UserDefaults
  private let audio: CallAudio
  private let texts: CallTexts
  private let answerWait: TimeInterval
  private let isDataReadable: () -> Bool
  private let notifyLockedCall: (CallTexts) -> Void
  private var reporter: CallReporter?
  private var requestTransaction: TransactionRequest?
  private var pushRegistry: PKPushRegistry?
  private var channel: FlutterMethodChannel?

  /// 还没收到过为 nil，失效后为空串
  private var token: String?
  /// Dart 取过一次 takePending 才算开始监听，之前发的来电事件会丢，留给 takePending
  private var isListening = false
  private var active: Call?
  private var answerAction: CXAnswerCallAction?
  private var timer: DispatchWorkItem?
  /// 用户已在系统界面点了挂断，Dart 还没有回执
  private var declined: [Call] = []
  /// 正在响的那一通还在等系统答复时，又来问有没有显示出来的
  private var shownWaiters: [(Bool) -> Void] = []
  /// Dart 报告应用内正有电话，包括没有经过系统界面的
  private var isAppBusy = false
  /// 最近结束的几通，迟到或重放的推送不再响
  private var endedCallIds: [String] = []
  /// 应用内和系统界面各自的静音状态。应用内的以 Dart 最近一次 setMuted 为准
  private var isAppMuted = false
  private var isSystemMuted = false
  /// 系统界面上按的静音，等 Dart 用 setMuted 确认，先按的在前
  private var muteActions: [CXSetMutedCallAction] = []
  /// 为了和应用内一致而请求的静音，不再通知 Dart，否则会来回触发
  private var ownMuteRequests: Set<UUID> = []
  private var isAudioActive = false
  /// 接通之前系统就激活了音频会话，留到接通时再用
  private var earlyActivation: AVAudioSession?

  init(
    defaults: UserDefaults = .standard,
    audio: CallAudio = CallKitAudio(),
    texts: CallTexts = .forLanguages(),
    answerWait: TimeInterval = 10,
    isDataReadable: @escaping () -> Bool = { FirstUnlock.isDataReadable() },
    notifyLockedCall: @escaping (CallTexts) -> Void = CallKitBridge.postLockedCallNotification
  ) {
    self.defaults = defaults
    self.audio = audio
    self.texts = texts
    self.answerWait = answerWait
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
    let controller = CXCallController(queue: .main)
    start(reporter: provider) { controller.request($0, completion: $1) }

    let registry = PKPushRegistry(queue: .main)
    registry.delegate = self
    registry.desiredPushTypes = [.voIP]
    pushRegistry = registry
  }

  func start(reporter: CallReporter, requestTransaction: @escaping TransactionRequest) {
    self.reporter = reporter
    self.requestTransaction = requestTransaction
  }

  // MARK: - 本机保存的状态

  /// 没设过算假。
  var isReady: Bool {
    get { defaults.bool(forKey: CallKitBridge.readyKey) }
    set { defaults.set(newValue, forKey: CallKitBridge.readyKey) }
  }

  /// 键是用户号的十进制字符串。整份替换。
  func setFriendNames(_ names: [String: String]) {
    defaults.set(names, forKey: CallKitBridge.friendNamesKey)
  }

  func callerName(_ userId: Int64) -> String {
    let names = defaults.dictionary(forKey: CallKitBridge.friendNamesKey)
    guard let raw = names?[String(userId)] as? String else { return texts.unknownCaller }
    let printable = raw.components(separatedBy: .controlCharacters).joined()
    let name = printable.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)
    return name.isEmpty ? texts.unknownCaller : String(name)
  }

  // MARK: - 来电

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
      activeCallId: active?.callId,
      appBusy: isAppBusy,
      endedCallIds: endedCallIds
    )
    switch decision {
    case .ring(let push, let uuid):
      NSLog("[CallKit] 收到来电推送，开始响铃")
      let call = Call(
        callId: push.callId, userId: push.fromUserId, uuid: uuid, phase: .ringing,
        expiresAt: Date().addingTimeInterval(TimeInterval(push.ttl)))
      ring(call) { [weak self] shown in
        if shown { self?.send("onIncoming", call.incomingArguments) }
        completion()
      }
    case .reportAgain:
      NSLog("[CallKit] 同一通来电的推送，不重复响铃")
      let userId = active?.userId ?? 0
      let update = makeUpdate(userId: userId, name: callerName(userId))
      reporter.reportNewIncomingCall(with: active?.uuid ?? UUID(), update: update) { _ in
        completion()
      }
    case .endImmediately(let reason):
      NSLog("[CallKit] 来电上报后立刻结束: \(reason.rawValue)")
      // 用新的 UUID：推送里的 call_id 可能不合规，也不能影响别的来电
      let uuid = UUID()
      let update = makeUpdate(userId: 0, name: texts.unknownCaller)
      reporter.reportNewIncomingCall(with: uuid, update: update) { error in
        if error == nil {
          reporter.reportCall(with: uuid, endedAt: nil, reason: .failed)
        }
        completion()
      }
      if reason == .locked { notifyLockedCall(texts) }
    }
  }

  /// 来电先从长连接到达，由 Dart 要求响铃。推送先到的话已经在响，不重复上报。
  /// 回答系统界面有没有显示出来，不行的话由 Dart 决定怎么提醒。
  private func show(
    callId: String, userId: Int64, expMs: Int64, completion: @escaping (Bool) -> Void
  ) {
    if let current = active, current.callId == callId {
      if current.phase == .ringing, !current.isShown {
        shownWaiters.append(completion)
      } else {
        completion(true)
      }
      return
    }
    let expiresAt = min(
      Date(timeIntervalSince1970: TimeInterval(expMs) / 1000),
      Date().addingTimeInterval(CallKitBridge.maxRing))
    guard reporter != nil, let standardUUID = CallPush.uuid(callId), userId > 0,
          expiresAt > Date(), !declined.contains(where: { $0.callId == callId })
    else { return completion(false) }
    if let current = active {
      // 正在响的只是推送说的，没有验证过；Dart 要求响的这一通已经验证过
      guard current.phase == .ringing else { return completion(false) }
      finish(current, reason: .failed)
    }
    // 结束过又要重新响的换一个 UUID，系统可能不接受用过的
    let uuid = endedCallIds.contains(callId) ? UUID() : standardUUID
    ring(
      Call(callId: callId, userId: userId, uuid: uuid, phase: .ringing, expiresAt: expiresAt),
      completion: completion)
  }

  private func ring(_ call: Call, completion: @escaping (_ shown: Bool) -> Void) {
    guard let reporter = reporter else { return completion(false) }
    // 上报完成之前就记下，紧跟着的第二条推送才知道已经有一通
    active = call
    schedule(after: call.expiresAt.timeIntervalSinceNow) { [weak self] in
      self?.finish(call, reason: .unanswered)
    }
    let update = makeUpdate(userId: call.userId, name: callerName(call.userId))
    reporter.reportNewIncomingCall(with: call.uuid, update: update) { [weak self] error in
      if let error = error {
        // 勿扰、专注模式等：系统不显示，本机不响，也不替用户拒接
        NSLog("[CallKit] 系统没有显示来电: \(error.localizedDescription)")
        self?.clear(call.uuid)
      } else if self?.active?.uuid == call.uuid {
        self?.active?.isShown = true
      }
      completion(error == nil)
      self?.answerShownWaiters(error == nil)
    }
  }

  private func answerShownWaiters(_ shown: Bool) {
    let waiters = shownWaiters
    shownWaiters = []
    waiters.forEach { $0(shown) }
  }

  // MARK: - 拨出和接通

  /// 走不了系统通话的（旧格式的通话号、地区停用、系统拒绝）由 WebRTC 自己管理音频，照常通话。
  private func startOutgoing(callId: String, userId: Int64) {
    guard active?.callId != callId else { return }
    if let current = active { finish(current, reason: .failed) }
    guard let request = requestTransaction, let uuid = CallPush.uuid(callId), userId > 0 else {
      audio.useAutomaticMode()
      return
    }
    active = Call(callId: callId, userId: userId, uuid: uuid, phase: .starting)
    audio.beginSystemCall()
    let handle = CXHandle(type: .generic, value: "bt:\(userId)")
    let action = CXStartCallAction(call: uuid, handle: handle)
    action.isVideo = false
    request(CXTransaction(action: action)) { [weak self] error in
      guard let error = error else { return }
      NSLog("[CallKit] 系统不接受拨出: \(error.localizedDescription)")
      self?.leaveSystemCall(uuid)
    }
  }

  /// 电话照常打，只是不再经过系统。
  private func leaveSystemCall(_ uuid: UUID) {
    guard clear(uuid) != nil else { return }
    audio.useAutomaticMode()
  }

  private func connected(callId: String) {
    guard var call = active, call.callId == callId, call.phase != .ringing else {
      // 这通电话没有经过系统界面接听。别的来电可以继续响
      if let current = active, current.callId == callId || current.phase != .ringing {
        finish(current, reason: .answeredElsewhere)
      }
      audio.useAutomaticMode()
      return
    }
    let phase = call.phase
    call.phase = .connected
    active = call
    switch phase {
    case .answering:
      timer?.cancel()
      audio.configure()
      answerAction?.fulfill()
      answerAction = nil
      if let session = earlyActivation { activateAudio(session) }
    case .dialing:
      reporter?.reportOutgoingCall(with: call.uuid, connectedAt: nil)
    case .ringing, .starting, .connected:
      break
    }
    syncMuted()
  }

  /// Dart 报告应用内现在是否静音：确认系统界面上按的，或让系统界面跟上。
  private func setMuted(_ muted: Bool) {
    guard active != nil else { return }
    isAppMuted = muted
    if !muteActions.isEmpty {
      let action = muteActions.removeFirst()
      if action.isMuted == muted {
        isSystemMuted = muted
        action.fulfill()
      } else {
        action.fail()
      }
    }
    syncMuted()
  }

  private func syncMuted() {
    guard let call = active, call.phase == .dialing || call.phase == .connected,
          muteActions.isEmpty, isAppMuted != isSystemMuted
    else { return }
    let muted = isAppMuted
    let action = CXSetMutedCallAction(call: call.uuid, muted: muted)
    ownMuteRequests.insert(action.uuid)
    isSystemMuted = muted
    requestTransaction?(CXTransaction(action: action)) { [weak self] error in
      guard let error = error, let self = self,
            self.ownMuteRequests.remove(action.uuid) != nil
      else { return }
      NSLog("[CallKit] 系统界面没有跟上静音: \(error.localizedDescription)")
      self.isSystemMuted = !muted
    }
  }

  // MARK: - 结束

  private func end(callId: String, reason: String?) {
    guard CallPush.isCallId(callId) else { return }
    declined.removeAll { $0.callId == callId }
    guard let call = active, call.callId == callId else {
      // 推送可能还在路上
      rememberEnded(callId)
      return
    }
    switch reason {
    case "answered_elsewhere": finish(call, reason: .answeredElsewhere)
    case "remote_ended": finish(call, reason: .remoteEnded)
    case "unanswered": finish(call, reason: .unanswered)
    case "declined":
      let isIncoming = call.phase == .ringing || call.phase == .answering
      finish(call, reason: isIncoming ? .declinedElsewhere : .remoteEnded)
    default: finish(call, reason: .failed)
    }
  }

  /// 由应用结束。已经不是当前这一通时什么都不做。
  private func finish(_ call: Call, reason: CXCallEndedReason) {
    guard clear(call.uuid) != nil else { return }
    reporter?.reportCall(with: call.uuid, endedAt: nil, reason: reason)
  }

  @discardableResult
  private func clear(_ uuid: UUID) -> Call? {
    guard let call = active, call.uuid == uuid else { return nil }
    active = nil
    timer?.cancel()
    timer = nil
    answerAction?.fail()
    answerAction = nil
    muteActions.forEach { $0.fail() }
    muteActions = []
    ownMuteRequests = []
    isAppMuted = false
    isSystemMuted = false
    earlyActivation = nil
    if call.phase != .ringing { audio.endSystemCall() }
    rememberEnded(call.callId)
    answerShownWaiters(false)
    return call
  }

  private func rememberEnded(_ callId: String) {
    endedCallIds.removeAll { $0 == callId }
    endedCallIds.append(callId)
    if endedCallIds.count > CallKitBridge.maxEndedCallIds { endedCallIds.removeFirst() }
  }

  /// 用墙上时钟，设备休眠的时间也算在内。
  private func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) {
    timer?.cancel()
    let item = DispatchWorkItem(block: action)
    timer = item
    DispatchQueue.main.asyncAfter(wallDeadline: .now() + delay, execute: item)
  }

  private func makeUpdate(userId: Int64, name: String) -> CXCallUpdate {
    let update = CXCallUpdate()
    // 通用类型，系统不会拿它去匹配通讯录
    update.remoteHandle = CXHandle(type: .generic, value: "bt:\(userId)")
    update.localizedCallerName = name
    // 一律按语音显示。摄像头只由用户在通话页打开
    update.hasVideo = false
    update.supportsHolding = false
    update.supportsGrouping = false
    update.supportsUngrouping = false
    update.supportsDTMF = false
    return update
  }

  static func postLockedCallNotification(_ texts: CallTexts) {
    let content = UNMutableNotificationContent()
    content.title = "Bat Talk"
    content.body = texts.missedCall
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
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any]
    let callId = arguments?["callId"] as? String ?? ""
    switch call.method {
    case "capabilities":
      result(["system": reporter != nil, "reason": reporter != nil ? nil : "region"] as [String: Any?])
    case "setReady":
      isReady = call.arguments as? Bool ?? false
      result(nil)
    case "setFriendNames":
      setFriendNames(call.arguments as? [String: String] ?? [:])
      result(nil)
    case "show":
      show(
        callId: callId, userId: CallPush.integer(arguments?["fromUserId"]) ?? 0,
        expMs: CallPush.integer(arguments?["expMs"]) ?? 0
      ) { result($0) }
    case "end":
      end(callId: callId, reason: arguments?["reason"] as? String)
      result(nil)
    case "startOutgoing":
      startOutgoing(callId: callId, userId: CallPush.integer(arguments?["toUserId"]) ?? 0)
      result(nil)
    case "connected":
      connected(callId: call.arguments as? String ?? "")
      result(nil)
    case "setMuted":
      if let muted = call.arguments as? Bool { setMuted(muted) }
      result(nil)
    case "setBusy":
      isAppBusy = call.arguments as? Bool ?? false
      result(nil)
    case "ackPending":
      ackPending(callId: call.arguments as? String ?? "")
      result(nil)
    case "takePending":
      result(takePending())
    case "voipToken":
      result(voipToken())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 没有时为空串，和 onVoipToken 一致。
  private func voipToken() -> String {
    token ?? pushRegistry?.pushToken(for: .voIP).map(CallKitBridge.hex) ?? ""
  }

  /// 正在响的来电，和用户点了、Dart 还没有回执的接听和挂断，到期前每次都返回。都没有时为 nil。
  /// 不能取一次就清掉：Dart 那边等结果会超时，超时的话用户的操作就丢了。
  private func takePending() -> [String: Any]? {
    isListening = true
    var incoming: [[String: Any]] = []
    var actions: [[String: Any]] = []
    declined.removeAll { $0.expiresAt <= Date() }
    for call in declined {
      // Dart 可能还不知道有这一通，只说挂断它对不上号
      if call.phase == .ringing || (call.phase == .answering && !call.isAnswerAcked) {
        incoming.append(call.incomingArguments)
      }
      actions.append(call.actionArguments.merging(["type": "decline"]) { $1 })
    }
    if let call = active {
      if call.phase == .ringing {
        incoming.append(call.incomingArguments)
      } else if call.phase == .answering, !call.isAnswerAcked {
        actions.append(call.actionArguments.merging(["type": "answer"]) { $1 })
      }
    }
    return incoming.isEmpty && actions.isEmpty ? nil : ["incoming": incoming, "actions": actions]
  }

  /// Dart 已经处理了这一通的接听或挂断。
  private func ackPending(callId: String) {
    declined.removeAll { $0.callId == callId }
    if active?.callId == callId, active?.phase == .answering { active?.isAnswerAcked = true }
  }

  /// 来电事件。有没有送达都以 ackPending 为准，在那之前 takePending 一直返回。
  private func send(_ method: String, _ arguments: Any) {
    guard isListening else { return }
    channel?.invokeMethod(method, arguments: arguments)
  }

  private func sendDecline(_ call: Call) {
    var call = call
    // 已经接听或拨出的，响铃的到期时间不再适用
    if call.phase != .ringing {
      call.expiresAt = Date().addingTimeInterval(CallKitBridge.maxRing)
    }
    declined.append(call)
    if declined.count > CallKitBridge.maxDeclined { declined.removeFirst() }
    send("onDecline", call.callId)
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
    // 重置之后之前的动作都作废，不用再回复
    answerAction = nil
    muteActions = []
    guard let uuid = active?.uuid, let call = clear(uuid), call.phase != .ringing else { return }
    sendDecline(call)
  }

  /// 挂起到 Dart 校验通过并接通（connected）为止，在那之前不碰麦克风。
  func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
    guard let call = active, call.uuid == action.callUUID, call.phase == .ringing else {
      action.fail()
      return
    }
    answerAction = action
    active?.phase = .answering
    audio.beginSystemCall()
    // 取代响铃到期的计时。Dart 回执之后由它计时，这里只管它一直没有起来的情况
    schedule(after: answerWait) { [weak self] in
      guard let call = self?.active, call.uuid == action.callUUID, !call.isAnswerAcked else {
        return
      }
      self?.finish(call, reason: .failed)
    }
    send("onAnswer", call.actionArguments)
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    if let call = clear(action.callUUID) { sendDecline(call) }
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    guard let call = active, call.uuid == action.callUUID,
          call.phase == .starting || call.phase == .connected
    else {
      action.fail()
      return
    }
    audio.configure()
    action.fulfill()
    reporter?.reportCall(
      with: call.uuid, updated: makeUpdate(userId: call.userId, name: callerName(call.userId)))
    reporter?.reportOutgoingCall(with: call.uuid, startedConnectingAt: nil)
    if call.phase == .connected {
      reporter?.reportOutgoingCall(with: call.uuid, connectedAt: nil)
    } else {
      active?.phase = .dialing
    }
    syncMuted()
  }

  /// 挂起到 Dart 用 setMuted 报告实际状态为止。不能只看事件有没有送达：
  /// Dart 没处理的话，系统界面会显示已静音却还在收音。
  func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
    if ownMuteRequests.remove(action.uuid) != nil {
      action.fulfill()
      return
    }
    guard let call = active, call.uuid == action.callUUID, call.phase != .ringing, isListening
    else {
      action.fail()
      return
    }
    muteActions.append(action)
    channel?.invokeMethod("onSetMuted", arguments: action.isMuted)
  }

  /// 超时的动作不能再 fulfill 或 fail。
  func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
    if let answer = answerAction, answer === action, let call = active {
      answerAction = nil
      finish(call, reason: .failed)
      if call.isAnswerAcked { sendDecline(call) }
    } else if let mute = muteActions.firstIndex(where: { $0 === action }) {
      muteActions.remove(at: mute)
    } else if let start = action as? CXStartCallAction {
      leaveSystemCall(start.callUUID)
    }
  }

  func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
    switch active?.phase {
    case .starting, .dialing, .connected:
      activateAudio(audioSession)
    case .answering:
      earlyActivation = audioSession
    case .ringing, nil:
      break
    }
  }

  private func activateAudio(_ session: AVAudioSession) {
    earlyActivation = nil
    isAudioActive = true
    audio.didActivate(session)
    channel?.invokeMethod("onAudioActive", arguments: true)
  }

  func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
    earlyActivation = nil
    guard isAudioActive else { return }
    isAudioActive = false
    audio.didDeactivate(audioSession)
    channel?.invokeMethod("onAudioActive", arguments: false)
  }
}
