// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation
import CallKit
import Flutter
import Foundation
import WebRTC

setvbuf(stdout, nil, _IONBF, 0)
var fails = 0
var n = 0
func ck(_ ok: Bool, _ m: String) {
  n += 1
  if !ok {
    fails += 1
    print("失败:", m)
  }
}
final class Fake: CallReporter {
  var log: [String] = [], ids: [UUID] = [], ended: [UUID] = [], names: [String] = [], handles: [String] = []
  var error: Error?
  var hold: [() -> Void]? = nil
  var video = false
  func reportNewIncomingCall(
    with u: UUID, update: CXCallUpdate, completion: @escaping @Sendable (Error?) -> Void
  ) {
    log.append("new")
    video = video || update.hasVideo
    ids.append(u)
    names.append(update.localizedCallerName ?? "")
    handles.append(update.remoteHandle!.value)
    let e = error
    if hold != nil { hold!.append { completion(e) } } else { completion(e) }
  }
  func reportCall(with u: UUID, endedAt: Date?, reason: CXCallEndedReason) {
    log.append("end\(reason.rawValue)")
    ended.append(u)
  }
  func reportCall(with u: UUID, updated: CXCallUpdate) {
    log.append("update")
    names.append(updated.localizedCallerName ?? "")
    video = video || updated.hasVideo
  }
  func reportOutgoingCall(with u: UUID, startedConnectingAt: Date?) { log.append("connecting") }
  func reportOutgoingCall(with u: UUID, connectedAt: Date?) { log.append("connected") }
}
struct M: FlutterBinaryMessenger {}
let id = "0123456789abcdef0123456789abcdef"
let id2 = "f" + id.dropFirst()
func js(_ s: String) -> [AnyHashable: Any] {
  try! JSONSerialization.jsonObject(with: Data(s.utf8)) as! [AnyHashable: Any]
}
func p(t: String = "\"call\"", v: String = "1", c: String = "\"\(id)\"", f: String = "42", ttl: String = "30")
  -> [AnyHashable: Any]
{
  js("{\"aps\":{},\"t\":\(t),\"v\":\(v),\"call_id\":\(c),\"from\":\(f),\"ttl\":\(ttl)}")
}
let suite = "callkit.bridge.test.\(ProcessInfo.processInfo.processIdentifier)"
let d = UserDefaults(suiteName: suite)!
let zh = CallTexts.forLanguages(["zh-Hans-CN"])
let av = AVAudioSession.sharedInstance()
let rtc = RTCAudioSession.sharedInstance()
var readable = true
var locked = 0
var starts: [CXStartCallAction] = []
var startError: Error?
var muteRequests: [CXSetMutedCallAction] = []
var ch: FlutterMethodChannel { FlutterMethodChannel.last }
let marker = LoginMarker(
  url: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("marker"))
var isActive = false
func make(
  ready: Bool? = true, listening: Bool = false, wait: TimeInterval = 10
) -> (CallKitBridge, Fake) {
  d.removePersistentDomain(forName: suite)
  marker.set(false)
  readable = true
  isActive = false
  locked = 0
  starts = []
  startError = nil
  rtc.reset()
  let b = CallKitBridge(
    defaults: d, texts: zh, answerWait: { _ in wait }, loginMarker: marker,
    isAppActive: { isActive }, isDataReadable: { readable }, notifyLockedCall: { _ in locked += 1 })
  let f = Fake()
  b.start(reporter: f) { t, done in
    if let mute = t.actions[0] as? CXSetMutedCallAction {
      muteRequests.append(mute)
      return done(startError)
    }
    starts.append(t.actions[0] as! CXStartCallAction)
    done(startError)
  }
  b.attach(messenger: M())
  if listening {
    ch.reply = nil
    _ = call("takePending")
  }
  if let r = ready { b.isReady = r }
  return (b, f)
}
@discardableResult func call(_ m: String, _ a: Any? = nil) -> Any? {
  var r: Any?
  var n = 0
  ch.handler!(FlutterMethodCall(m, a)) {
    r = $0
    n += 1
  }
  ck(n == 1, "\(m) 回复一次")
  return r
}
func pend() -> (inc: [[String: Any]], act: [[String: Any]])? {
  (call("takePending") as? [String: Any]).map {
    ($0["incoming"] as! [[String: Any]], $0["actions"] as! [[String: Any]])
  }
}
func sent() -> [String] { ch.sent.map { $0.method } }
@discardableResult func show(_ c: String = id, from: Int = 42, in s: Double = 30) -> Bool? {
  let expMs = Int64((Date().timeIntervalSince1970 + s) * 1000)
  return call("show", ["callId": c, "fromUserId": from, "expMs": expMs]) as? Bool
}
func end(_ r: String, _ c: String = id) { call("end", ["callId": c, "reason": r]) }
@discardableResult func dial(_ c: String = id) -> Bool? {
  call("startOutgoing", ["callId": c, "toUserId": 42]) as? Bool
}
func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
final class Answer: CXAnswerCallAction {
  // 系统类的初始化不一定会给 Swift 属性赋初值，用可空的
  var log: String?
  var done: String { log ?? "" }
  override func fulfill() { log = done + "ok" }
  override func fail() { log = done + "fail" }
}
final class Start: CXStartCallAction {
  // 系统类的初始化不一定会给 Swift 属性赋初值，用可空的
  var log: String?
  var done: String { log ?? "" }
  override func fulfill() { log = done + "ok" }
  override func fail() { log = done + "fail" }
}
final class Mute: CXSetMutedCallAction {
  // 系统类的初始化不一定会给 Swift 属性赋初值，用可空的
  var log: String?
  var done: String { log ?? "" }
  override func fulfill() { log = done + "ok" }
  override func fail() { log = done + "fail" }
}
func push(_ b: CallKitBridge, _ x: [AnyHashable: Any]) -> Int {
  var c = 0
  b.handlePush(x) { c += 1 }
  return c
}

// 合规
do {
  let (b, f) = make()
  call("setFriendNames", ["42": " 小\u{0}明\n"])
  ck(push(b, p()) == 1 && f.log == ["new"], "响铃")
  ck(f.ids[0].uuidString.lowercased() == "01234567-89ab-cdef-0123-456789abcdef", "uuid")
  ck(f.names == ["小明"] && f.handles == ["bt:42"], "名字")
  let t = pend()!.inc[0]
  ck(t["callId"] as? String == id && t["fromUserId"] as? Int64 == 42 && pend()!.act.isEmpty, "pending")
  ck(abs(Double(t["expMs"] as! Int64) / 1000 - Date().timeIntervalSince1970 - 30) < 1, "expMs")
  // 重复与另一通
  ck(push(b, p()) == 1 && f.log == ["new", "new"] && f.ids[1] == f.ids[0], "同一通再报一次，不结束")
  ck(
    push(b, p(c: "\"\(id2)\"")) == 1 && f.log == ["new", "new", "new", "end1"] && f.ended == [f.ids[2]]
      && Set(f.ids).count == 2, "占线不误伤")
  ck(pend() != nil, "原来那通还在")
}
for (x, y) in [
  (p(ttl: "1"), true), (p(ttl: "120"), true), (p(ttl: "0"), false), (p(ttl: "121"), false),
  (p(ttl: "-1"), false), (p(ttl: "true"), false), (p(ttl: "1.5"), false), (p(ttl: "\"30\""), false),
  (p(ttl: "1e30"), false), (p(ttl: "null"), false),
  (p(f: "0"), false), (p(f: "-3"), false), (p(f: "true"), false), (p(f: "18446744073709551615"), false),
  (p(f: "[1]"), false), (p(v: "2"), false), (p(v: "true"), false), (p(t: "\"x\""), false),
  (p(c: "\"\(id.uppercased())\""), false), (p(c: "\"\(id)0\""), false), (p(c: "\"\(id.dropLast())\""), false),
  (p(c: "\"\(id.dropLast())０\""), false), (p(c: "\"\(id.dropLast())g\""), false), (p(c: "7"), false),
  (js("{}"), false),
] {
  let (b, f) = make()
  ck(push(b, x) == 1, "completion \(x)")
  ck(f.log == (y ? ["new"] : ["new", "end1"]), "校验 \(x) \(f.log)")
  if !y { ck(f.names == ["Bat Talk 来电"] && f.ended == f.ids, "结束的是自己") }
}
// 未就绪 / 没设过 / 未解锁
for r in [false, nil] as [Bool?] {
  let (b, f) = make(ready: r)
  ck(push(b, p()) == 1 && f.log == ["new", "end1"] && pend() == nil, "未就绪")
}
do {
  let (b, f) = make()
  readable = false
  ck(push(b, p()) == 1 && f.log == ["new", "end1"] && locked == 1, "未解锁")
  _ = push(b, js("{}"))
  ck(locked == 1, "不合规不发通知")
}
// 系统拒绝
do {
  let (b, f) = make()
  f.error = NSError(domain: "x", code: 3)
  ck(push(b, p()) == 1 && f.log == ["new"] && pend() == nil, "勿扰")
  ck(push(b, js("{}")) == 1 && f.log == ["new", "new"], "拒绝后不再结束")
}
// 上报完成前第二条
do {
  let (b, f) = make()
  f.hold = []
  var c = 0
  b.handlePush(p()) { c += 1 }
  b.handlePush(p(c: "\"\(id2)\"")) { c += 1 }
  ck(c == 0 && f.log == ["new", "new"], "同步上报")
  f.hold!.forEach { $0() }
  ck(c == 2 && f.log == ["new", "new", "end1"], "都完成")
}
// 到期 + 重放
do {
  let (b, f) = make()
  _ = push(b, p(ttl: "1"))
  RunLoop.main.run(until: Date().addingTimeInterval(1.6))
  ck(f.log == ["new", "end3"] && pend() == nil, "到期 \(f.log)")
  _ = push(b, p())
  ck(f.log.suffix(2) == ["new", "end1"], "重放不响")
}
// 系统界面动作，Dart 还没开始监听
let prov = CXProvider(configuration: CXProviderConfiguration())
func uuid(_ f: Fake) -> UUID { f.ids[0] }
func answer(_ b: CallKitBridge, _ u: UUID) -> Answer {
  let a = Answer(call: u)
  b.provider(prov, perform: a)
  return a
}
do {
  let (b, f) = make()
  _ = push(b, p())
  b.provider(prov, perform: CXEndCallAction(call: UUID()))
  ck(pend()?.act.count == 0, "别的 uuid 不影响")
}
do {
  let (b, f) = make()
  _ = push(b, p())
  b.provider(prov, perform: CXEndCallAction(call: uuid(f)))
  show()
  ck(f.log == ["new"], "点了挂断，Dart 还不知道时不再响")
  let x = pend()
  ck(
    x?.inc.count == 1 && x?.act[0]["type"] as? String == "decline" && x?.act[0]["callId"] as? String == id
      && x?.act[0]["answered"] as? Bool == false && pend()?.act.count == 1 && sent() == [], "挂断在回执前每次都返回，带上来电")
  call("ackPending", id2)
  ck(pend() != nil, "别的通话号的回执不算")
  call("ackPending", id)
  ck(pend() == nil, "挂断回执后清掉")
}
do {
  let (b, f) = make()
  _ = push(b, p())
  let a = answer(b, uuid(f))
  ck(a.done == "" && f.log == ["new"], "接听挂起")
  ck(sent() == [], "没监听时不发")
  let x = pend()
  ck(
    x?.inc.count == 0 && x?.act[0]["type"] as? String == "answer" && x?.act[0]["fromUserId"] as? Int64 == 42
      && pend()?.act.count == 1, "接听在回执前每次都返回")
  call("ackPending", id)
  ck(pend() == nil && a.done == "", "接听回执后清掉，动作仍挂起")
  ck(
    rtc.useManualAudio && !rtc.isAudioEnabled && rtc.category == AVAudioSession.Category.soloAmbient.rawValue,
    "接通前不碰音频")
  call("connected", id)
  ck(
    a.done == "ok" && rtc.category == AVAudioSession.Category.playAndRecord.rawValue && !rtc.isAudioEnabled,
    "接通后完成动作")
  b.provider(prov, didActivate: av)
  ck(
    rtc.isAudioEnabled && ch.sent.last?.method == "onAudioActive" && ch.sent.last?.arguments as? Bool == true,
    "激活后收发声音")
  ck(push(b, p(c: "\"\(id2)\"")) == 1 && f.log == ["new", "new", "end1"] && f.ended[0] != uuid(f), "通话中占线")
  ck(push(b, p()) == 1 && f.log.count == 4 && f.ids.last == uuid(f), "通话中的重复推送不结束")
  end("remote_ended")
  ck(f.log.last == "end2" && f.ended.last == uuid(f) && !rtc.canPlayOrRecord, "结束后立刻停收音")
  b.provider(prov, didDeactivate: av)
  ck(
    rtc.activationCount == 0 && rtc.category == AVAudioSession.Category.soloAmbient.rawValue
      && ch.sent.last?.arguments as? Bool == false, "停用后还原类别")
  ck(!f.video, "不标成视频")
}
// 接通前系统已经激活：接通时补上
do {
  let (b, f) = make()
  _ = push(b, p())
  let a = answer(b, uuid(f))
  b.provider(prov, didActivate: av)
  ck(!rtc.isAudioEnabled && !sent().contains("onAudioActive"), "接通前激活也不收音")
  call("connected", id)
  ck(a.done == "ok" && rtc.isAudioEnabled && sent().last == "onAudioActive", "接通时补上激活")
}
// 接听后响铃到期的计时要取消；Dart 没起来时按等待上限结束，起来了就由它计时
do {
  let (b, f) = make(listening: true)
  _ = push(b, p(ttl: "1"))
  let a = answer(b, uuid(f))
  ck(sent() == ["onIncoming", "onAnswer"] && pend()?.act.count == 1, "事件送达不算回执 \(sent())")
  wait(1.5)
  ck(f.log == ["new"] && a.done == "", "到期不影响接听")
  end("failed")
  ck(a.done == "fail" && f.log == ["new", "end1"], "Dart 结束等待中的接听")
}
do {
  let (b, f) = make(wait: 0.3)
  _ = push(b, p())
  let a = answer(b, uuid(f))
  wait(0.7)
  ck(a.done == "fail" && f.log == ["new", "end1"] && pend()?.act.first?["type"] as? String == "decline"
    && pend()?.act.first?["answered"] as? Bool == true, "接听等待超时，告诉 Dart，标明点过接听")
}
do {
  let (b, f) = make(listening: true, wait: 0.3)
  _ = push(b, p())
  let a = answer(b, uuid(f))
  call("ackPending", id)
  wait(0.7)
  ck(a.done == "" && f.log == ["new"], "回执后不再由原生计时")
}
do {
  let (b, f) = make(listening: true)
  _ = push(b, p())
  let a = answer(b, uuid(f))
  call("ackPending", id)
  b.provider(prov, timedOutPerforming: a)
  ck(a.done == "" && f.log == ["new", "end1"] && sent().last == "onDecline", "系统超时")
  call("connected", id)
  ck(a.done == "", "超时后不再完成")
}
do {
  let (b, f) = make()
  _ = push(b, p())
  let a = answer(b, uuid(f))
  ck(answer(b, uuid(f)).done == "fail" && a.done == "", "重复接听")
  b.provider(prov, perform: CXEndCallAction(call: uuid(f)))
  ck(a.done == "fail" && !rtc.canPlayOrRecord, "接听中挂断")
}
do {
  let (b, f) = make(listening: true)
  ch.reply = FlutterMethodNotImplemented
  _ = push(b, p())
  b.provider(prov, perform: CXEndCallAction(call: uuid(f)))
  ck(sent() == ["onIncoming", "onDecline"] && pend()?.act.count == 1, "没送达的留给 takePending")
}
do {
  let (b, f) = make(listening: true)
  f.error = NSError(domain: "x", code: 3)
  _ = push(b, p())
  ck(sent() == [], "没响就不发 onIncoming")
}
do {
  let (b, f) = make(listening: true)
  _ = push(b, p())
  b.providerDidReset(prov)
  ck(pend() == nil && sent() == ["onIncoming"], "响铃时重置不替用户拒接")
  _ = f
}
do {
  let (b, f) = make(listening: true)
  _ = push(b, p())
  _ = answer(b, uuid(f))
  call("connected", id)
  b.providerDidReset(prov)
  ck(sent().last == "onDecline" && !rtc.canPlayOrRecord, "通话中重置")
}
// show
do {
  let (b, f) = make(listening: true)
  show()
  ck(f.log == ["new"] && sent() == [], "show 响铃，不回发 onIncoming")
  show()
  ck(f.log == ["new"], "show 幂等")
  ck(
    push(b, p()) == 1 && f.log == ["new", "new"] && f.ids[0] == f.ids[1] && f.ended.isEmpty,
    "先 show 后推送：只再报一次")
}
do {
  let (b, f) = make()
  _ = push(b, p(c: "\"\(id2)\""))
  show()
  ck(f.log == ["new", "end1", "new"] && pend()!.inc[0]["callId"] as? String == id, "验证过的顶掉没验证的")
}
do {
  let (b, f) = make()
  _ = push(b, p())
  _ = answer(b, uuid(f))
  show(id2)
  ck(f.log == ["new"], "接听中不被顶掉")
}
do {
  let (b, f) = make()
  show(in: -1)
  show(id.uppercased())
  show(from: 0)
  ck(f.log == [], "show 参数不合规")
  show(in: 9999)
  ck((pend()!.inc[0]["expMs"] as! Int64) / 1000 <= Int64(Date().timeIntervalSince1970) + 121, "show 时长封顶")
  _ = b
}
do {
  let (b, f) = make()
  end("answered_elsewhere")
  ck(push(b, p()) == 1 && f.log == ["new", "end1"], "先结束后到的推送不响")
  show()
  ck(f.log.count == 3 && f.ids[1] != CallPush.uuid(id), "重新响换 UUID")
  _ = b
}
for (r, n) in [
  ("answered_elsewhere", 4), ("remote_ended", 2), ("failed", 1), ("unanswered", 3), ("declined", 5), ("?", 1),
] {
  let (b, f) = make()
  show()
  end(r)
  ck(f.log == ["new", "end\(n)"], "原因 \(r) \(f.log)")
  end(r)
  ck(f.log.count == 2, "只结束一次")
  _ = b
}
// 拨出
do {
  let (b, f) = make(listening: true)
  dial()
  let s = starts[0]
  ck(
    s.callUUID == CallPush.uuid(id) && !s.isVideo && s.handle.value == "bt:42" && !rtc.canPlayOrRecord, "请求拨出"
  )
  dial()
  ck(starts.count == 1, "拨出幂等")
  ck(push(b, p(c: "\"\(id2)\"")) == 1 && f.log == ["new", "end1"], "拨出中占线")
  f.log = []
  let a = Start(call: s.callUUID, handle: s.handle)
  b.provider(prov, perform: a)
  ck(a.done == "ok" && f.log == ["update", "connecting"] && !f.video, "拨出 \(f.log)")
  b.provider(prov, didActivate: av)
  ck(rtc.canPlayOrRecord && rtc.activationCount == 1, "拨出激活")
  call("connected", id)
  call("connected", id)
  ck(f.log.last == "connected" && f.log.count == 3, "接通上报一次")
  b.provider(prov, perform: CXEndCallAction(call: s.callUUID))
  ck(
    ch.sent.last?.method == "onDecline" && ch.sent.last?.arguments as? String == id && !rtc.canPlayOrRecord,
    "系统界面挂断")
}
do {
  let (b, f) = make()
  dial()
  call("connected", id)
  let a = Start(call: starts[0].callUUID, handle: starts[0].handle)
  b.provider(prov, perform: a)
  ck(f.log == ["update", "connecting", "connected"], "先接通后确认")
}
do {
  let (b, f) = make()
  dial()
  end("declined")
  ck(f.log == ["end2"], "对方拒接")
  _ = b
}
do {
  let (b, f) = make()
  startError = NSError(domain: "x", code: 1)
  ck(dial() == false && rtc.canPlayOrRecord && f.log == [], "系统拒绝拨出时照常通话")
  _ = b
}
do {
  let (b, f) = make()
  dial()
  end("remote_ended")
  ck(!rtc.canPlayOrRecord, "结束后仍是手动")
  dial("1766460000000-123")
  ck(rtc.canPlayOrRecord && starts.count == 1, "旧格式通话号走自动")
  _ = (b, f)
}
do {
  let (b, f) = make()
  _ = push(b, p())
  _ = answer(b, uuid(f))
  end("failed")
  call("connected", "1766460000000-123")
  ck(rtc.canPlayOrRecord, "旧格式来电接通走自动")
}
do {
  let (b, f) = make()
  show()
  call("connected", id)
  ck(f.log == ["new", "end4"] && rtc.canPlayOrRecord, "应用内接听的收掉系统界面")
  _ = b
}
// 静音
func inCall(connect: Bool = true) -> (CallKitBridge, UUID) {
  let (b, f) = make(listening: true)
  _ = push(b, p())
  _ = answer(b, uuid(f))
  if connect { call("connected", id) }
  muteRequests = []
  return (b, uuid(f))
}
func press(_ b: CallKitBridge, _ u: UUID, _ muted: Bool) -> Mute {
  let m = Mute(call: u, muted: muted)
  b.provider(prov, perform: m)
  return m
}
do {
  let (b, u) = inCall()
  let m = press(b, u, true)
  ck(m.done == "" && sent().last == "onSetMuted" && ch.sent.last?.arguments as? Bool == true, "按静音先等 Dart")
  call("setMuted", true)
  ck(m.done == "ok" && muteRequests.isEmpty, "确认后完成，不再请求")
  let count = sent().count
  call("setMuted", false)
  ck(muteRequests.count == 1 && !muteRequests[0].isMuted, "应用内改静音同步给系统")
  b.provider(prov, perform: muteRequests[0])
  call("setMuted", false)
  ck(sent().count == count && muteRequests.count == 1, "自己请求的不回发，也不重复请求")
  let refused = press(b, u, true)
  call("setMuted", false)
  ck(refused.done == "fail" && muteRequests.count == 1, "Dart 没静音成功时弹回")
  let (first, second) = (press(b, u, true), press(b, u, false))
  call("setMuted", true)
  ck(first.done == "ok" && second.done == "" && muteRequests.count == 1, "连按两次按顺序确认")
  call("setMuted", false)
  ck(second.done == "ok" && muteRequests.count == 1, "连按两次按顺序确认")
  let late = press(b, u, true)
  b.provider(prov, timedOutPerforming: late)
  call("setMuted", true)
  ck(late.done == "" && muteRequests.count == 2, "超时的不再回复，改为请求同步")
  let waiting = press(b, u, false)
  end("remote_ended")
  ck(waiting.done == "fail" && press(b, u, true).done == "fail", "结束后不再等")
}
do {
  let (b, u) = inCall(connect: false)
  call("setMuted", true)
  ck(muteRequests.isEmpty, "接通前先记着")
  call("connected", id)
  ck(muteRequests.count == 1 && muteRequests[0].isMuted, "接通时补上")
  end("remote_ended")
  call("setMuted", true)
  show(id2)
  _ = answer(b, CallPush.uuid(id2)!)
  call("connected", id2)
  ck(muteRequests.count == 1, "静音不带到下一通")
  call("setMuted", true)
  ck(muteRequests.count == 2, "下一通重新同步")
  _ = (b, u)
}
do {
  let (b, _) = inCall()
  startError = NSError(domain: "x", code: 1)
  call("setMuted", true)
  startError = nil
  call("setMuted", true)
  ck(muteRequests.count == 2, "同步失败后可以再试")
  _ = b
}
do {
  let (b, f) = make()
  _ = push(b, p())
  _ = answer(b, uuid(f))
  ck(press(b, uuid(f), true).done == "fail", "Dart 没在监听时弹回")
}
// 回执、占线、show 的返回值
do {
  let (b, f) = make(listening: true)
  _ = push(b, p(ttl: "1"))
  b.provider(prov, perform: CXEndCallAction(call: uuid(f)))
  ck(pend()?.act.count == 1, "到期前返回")
  wait(1.2)
  ck(pend() == nil, "没回执的挂断到期后不再返回")
}
do {
  let (b, f) = make()
  _ = push(b, p())
  b.provider(prov, perform: CXEndCallAction(call: f.ids[0]))
  _ = push(b, p(c: "\"\(id2)\""))
  b.provider(prov, perform: CXEndCallAction(call: f.ids[1]))
  ck(pend()?.act.compactMap { $0["callId"] as? String } == [id, id2], "连着挂断两通都留着，按先后")
}
do {
  let (b, u) = inCall()
  call("ackPending", id)
  b.provider(prov, perform: CXEndCallAction(call: u))
  ck(pend()?.act.count == 1, "通话中挂断没回执时也留着")
}
do {
  let (b, f) = make()
  call("setBusy", true)
  ck(push(b, p()) == 1 && f.log == ["new", "end1"], "应用内有电话时占线")
  ck(show(id2) == true && f.log.count == 3, "占线不影响 show")
  end("failed", id2)
  call("setBusy", false)
  ck(push(b, p(c: "\"\(String(repeating: "a", count: 32))\"")) == 1 && f.log.last == "new", "不忙之后照常响")
}
do {
  let (b, f) = make()
  ck(show() == true && show() == true, "显示了")
  ck(show(in: -1) == true && show(id2, from: 0) == false, "参数不合规算没显示")
  _ = answer(b, uuid(f))
  ck(show(id2) == false && show() == true, "接听中不显示别的")
  b.provider(prov, perform: CXEndCallAction(call: uuid(f)))
  ck(show() == false, "刚挂断的不再显示")
}
do {
  let (b, f) = make()
  f.error = NSError(domain: "x", code: 3)
  ck(show() == false, "勿扰时算没显示")
  f.error = nil
  f.hold = []
  _ = push(b, p(c: "\"\(id2)\""))
  var answers: [Bool] = []
  ch.handler!(FlutterMethodCall("show", ["callId": id2, "fromUserId": 42, "expMs": Int64.max / 2])) {
    answers.append($0 as! Bool)
  }
  ck(answers.isEmpty, "推送的上报还没有结果时先等着")
  f.hold!.forEach { $0() }
  ck(answers == [true], "等到结果再回答一次")
}
// 未解锁时，只有上次登录着才提示未接来电
do {
  let (b, f) = make()
  b.isReady = false
  readable = false
  ck(push(b, p()) == 1 && f.log == ["new", "end1"] && locked == 0, "没登录时不提示")
  b.isReady = true
  _ = push(b, p())
  ck(locked == 1, "登录着时提示")
}
// 名字
do {
  let (b, f) = make()
  let family = "👨\u{200D}👩\u{200D}👧"
  call("setFriendNames", ["42": String(repeating: family, count: 70)])
  _ = push(b, p())
  ck(f.names[0] == String(repeating: family, count: 64), "不拆开组合表情")
  end("failed")
  call("setFriendNames", ["42": "小\u{202E}明"])
  show(id2)
  ck(f.names[1] == "小明", "去掉改变方向的字符")
  end("failed", id2)
  call("setNamePreview", false)
  let c = String(repeating: "c", count: 32)
  show(c)
  ck(f.names[2] == "Bat Talk 来电", "关了通知预览不显示名字")
  end("failed", c)
  isActive = true
  let e = String(repeating: "e", count: 32)
  show(e)
  ck(f.names[3] == "小明", "应用就在眼前时显示")
  end("failed", e)
  dial(String(repeating: "1", count: 32))
  b.provider(prov, perform: Start(call: starts[0].callUUID, handle: starts[0].handle))
  ck(f.names[4] == "Bat Talk 来电", "拨出后可能锁屏，不显示")
  end("failed", String(repeating: "1", count: 32))
  isActive = false
  call("setNamePreview", true)
  let g = String(repeating: "2", count: 32)
  show(g)
  ck(f.names[5] == "小明", "重新打开后显示")
}
// 发给别的账号的
func to(_ user: String) -> [AnyHashable: Any] {
  var x = p()
  x["to"] = js("{\"to\":\(user)}")["to"]
  return x
}
for (ready, user, rings) in [
  (["ready": true, "userId": "7"] as Any, "\"7\"", true), (["ready": true, "userId": "7"], "\"8\"", false),
  (["ready": true, "userId": "7"], "\"\"", false), (["ready": true, "userId": "7"], "7", false),
  (["ready": true, "userId": "7"], "null", false), (["ready": true], "\"8\"", true), (true, "\"8\"", true),
  (["ready": false, "userId": "7"], "\"7\"", false), (["userId": "7"], "\"7\"", false),
] {
  let (b, f) = make(ready: nil)
  call("setReady", ready)
  ck(push(b, to(user)) == 1 && f.log == (rings ? ["new"] : ["new", "end1"]), "被叫 \(user)，\(ready)")
}
do {
  let (b, f) = make()
  call("setReady", ["ready": true, "userId": "7"])
  ck(push(b, p()) == 1 && f.log == ["new"], "旧服务器不带被叫时照常响")
  end("failed")
  call("setReady", true)
  var other = p(c: "\"\(id2)\"")
  other["to"] = "8"
  ck(push(b, other) == 1 && f.log.last == "new", "旧形式清掉上一个用户号")
}
// 系统说不必上报（iOS 26.4 起）
do {
  let (b, f) = make(listening: true)
  func quiet(_ x: [AnyHashable: Any]) -> Int {
    var n = 0
    b.handlePush(x, mustReport: false) { n += 1 }
    return n
  }
  ck(quiet(p()) == 1 && f.log == [] && sent() == ["onIncoming"], "不上报，告诉 Dart")
  ck(show() == true && f.log == ["new"], "验证过之后由 Dart 要求响铃")
  ck(quiet(p()) == 1 && quiet(p(c: "\"\(id2)\"")) == 1 && quiet(js("{}")) == 1, "都回复")
  ck(f.log == ["new"] && sent() == ["onIncoming"], "重复、占线、不合规的都不上报")
  ck(push(b, p(c: "\"\(id2)\"")) == 1 && f.log == ["new", "new", "end1"], "必须上报时照旧")
}
// 重置
do {
  let (b, _) = make(listening: true)
  dial()
  b.provider(prov, perform: Start(call: starts[0].callUUID, handle: starts[0].handle))
  b.provider(prov, didActivate: av)
  b.providerDidReset(prov)
  ck(ch.sent.contains { $0.method == "onAudioActive" && $0.arguments as? Bool == false }, "重置后告诉 Dart 音频停了")
  ck(rtc.activationCount == 0 && rtc.category == AVAudioSession.Category.soloAmbient.rawValue, "重置后还原")
  dial(id2)
  b.provider(prov, didDeactivate: av)
  ck(rtc.activationCount == 0, "迟到的停用不重复计")
}
// 接听等待
do {
  let a = CXAnswerCallAction(call: UUID())
  let left = a.timeoutDate.timeIntervalSinceNow
  let w = CallKitBridge.answerWait(a)
  ck(left > 1 && left < 121 ? abs(w - (left - 1)) < 0.5 : w == 10, "按系统时限算，时限 \(left)，等 \(w)")
}
// flutter_webrtc 0.12.11 AudioUtils.m 和上游 configureWebRTCSession 的做法
let config = { RTCAudioSessionConfiguration.webRTC() }
func pluginOpensMicrophone() {
  let c = config()
  guard rtc.category != AVAudioSession.Category.playAndRecord.rawValue else { return }
  c.category = AVAudioSession.Category.playAndRecord.rawValue
  c.categoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP, .allowAirPlay]
  (rtc.category, rtc.mode, rtc.categoryOptions) = (c.category, c.mode, c.categoryOptions)
}
func pluginTurnsOnSpeaker() -> Bool {
  let c = config()
  guard c.category == AVAudioSession.Category.playAndRecord.rawValue else { return false }
  (rtc.category, rtc.mode) = (c.category, c.mode)
  rtc.categoryOptions = [.defaultToSpeaker, .allowAirPlay, .allowBluetoothA2DP, .allowBluetoothHFP]
  return true
}
func webRTCStartsAudio() {
  guard rtc.canPlayOrRecord else { return }
  let c = config()
  (rtc.category, rtc.mode, rtc.categoryOptions) = (c.category, c.mode, c.categoryOptions)
}
func canTalk() -> Bool {
  rtc.canPlayOrRecord && rtc.category == AVAudioSession.Category.playAndRecord.rawValue
}
for viaAnswer in [false, true] {
  let (b, f) = make()
  rtc.category = AVAudioSession.Category.playback.rawValue
  if viaAnswer {
    _ = push(b, p())
    _ = answer(b, uuid(f))
    pluginOpensMicrophone()
    call("connected", id)
  } else {
    dial()
    b.provider(prov, perform: Start(call: starts[0].callUUID, handle: starts[0].handle))
    pluginOpensMicrophone()
  }
  b.provider(prov, didActivate: av)
  webRTCStartsAudio()
  ck(canTalk(), "启动后第一通有麦克风")
  ck(pluginTurnsOnSpeaker() && canTalk(), "启动后第一通能开扬声器")
  end("remote_ended")
  b.provider(prov, didDeactivate: av)
  ck(rtc.category == AVAudioSession.Category.playback.rawValue, "挂断后会话还原")
  ck(config().category == AVAudioSession.Category.playback.rawValue && config().mode == "AVAudioSessionModeDefault", "挂断后全局配置整份还原")
}
do {
  let (b, _) = make()
  rtc.category = AVAudioSession.Category.playback.rawValue
  dial()
  b.provider(prov, perform: Start(call: starts[0].callUUID, handle: starts[0].handle))
  pluginOpensMicrophone()
  call("connected", id)
  // 系统一直没激活，Dart 要求交还
  call("connected", "")
  webRTCStartsAudio()
  ck(canTalk() && pluginTurnsOnSpeaker(), "中途退出系统通话后仍能说话")
}
// 音频会话的衔接
do {
  let (b, f) = make()
  try! {
    rtc.lockForConfiguration()
    try rtc.setCategory(.playback, mode: .default, options: [])
    rtc.unlockForConfiguration()
  }()
  dial()
  b.provider(prov, perform: Start(call: starts[0].callUUID, handle: starts[0].handle))
  rtc.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
  b.provider(prov, didActivate: av)
  ck(RTCAudioSessionConfiguration.webRTC().categoryOptions.contains(.defaultToSpeaker), "扬声器选择带给 WebRTC")
  // 插件关连接时自己停用了会话
  end("remote_ended")
  rtc.isActive = false
  rtc.activationCount = 0
  b.provider(prov, didDeactivate: av)
  ck(rtc.activationCount == 0, "计数不为负")
  ck(
    rtc.category == AVAudioSession.Category.playback.rawValue
      && RTCAudioSessionConfiguration.webRTC().categoryOptions == [], "还原成语音消息用的类别")
  _ = f
}
do {
  let (b, f) = make()
  dial()
  b.provider(prov, perform: Start(call: starts[0].callUUID, handle: starts[0].handle))
  b.provider(prov, didActivate: av)
  end("remote_ended")
  dial(id2)
  b.provider(prov, didDeactivate: av)
  ck(rtc.category == AVAudioSession.Category.playAndRecord.rawValue, "上一通停用时下一通已开始，不还原")
  _ = f
}
for onlyMode in [true, false] {
  let (b, f) = make()
  rtc.categoryOptions = .mixWithOthers
  dial()
  b.provider(prov, perform: Start(call: starts[0].callUUID, handle: starts[0].handle))
  b.provider(prov, didActivate: av)
  end("remote_ended")
  if onlyMode { rtc.mode = "x" } else { rtc.category = AVAudioSession.Category.playback.rawValue }
  let options = rtc.categoryOptions
  b.provider(prov, didDeactivate: av)
  ck(rtc.categoryOptions == options && options != .mixWithOthers, "已被别的功能改掉时不动")
  _ = f
}
// 通道
do {
  let (b, _) = make()
  ck(ch.name == "secure_chat/call_alert", "通道名")
  ck(call("voipToken") as? String == "", "token 空串")
  ck(call("nope") as? NSObject === FlutterMethodNotImplemented, "未实现")
  call("setReady", false)
  ck(!b.isReady, "setReady")
  call("setReady", true)
  ck(b.isReady, "setReady")
  call("setReady")
  ck(!b.isReady, "setReady 缺参数算假")
  ck((call("capabilities") as? [String: Any?])?["system"] as? Bool == true, "capabilities")
  let off = CallKitBridge(defaults: d)
  off.attach(messenger: M())
  ck((call("capabilities") as? [String: Any?])?["system"] as? Bool == false, "停用")
  rtc.reset()
  dial()
  show()
  ck(rtc.canPlayOrRecord && pend() == nil, "停用时照常通话")
}
// 文字
for (l, w) in [
  ("zh-Hant-TW", "Bat Talk 来电"), ("ja-JP", "Bat Talk の着信"), ("en-SG", "Bat Talk call"),
  ("fr", "Bat Talk call"),
] { ck(CallTexts.forLanguages([l]).unknownCaller == w, "文字 \(l)") }
ck(CallTexts.forLanguages([]).missedCall == "You have a missed call", "没有语言时用英文")
// 地区
ck(
  CallKitBridge.isCallKitEnabled(region: "CN")
    && !CallKitBridge.isCallKitEnabled(region: "CN", disabledRegions: ["CN"])
    && CallKitBridge.isCallKitEnabled(region: "SG", disabledRegions: ["CN"])
    && CallKitBridge.isCallKitEnabled(region: nil, disabledRegions: ["CN"]), "地区")
// 首次解锁探针：只有真的读到或写成了才算，其余看现在有没有锁屏
let tmp = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("probe")
let fm = FileManager.default
func readableNow(_ url: URL, unlocked: Bool = false) -> Bool {
  FirstUnlock.isDataReadable(probe: url, isUnlockedNow: { unlocked })
}
ck(readableNow(tmp) && fm.fileExists(atPath: tmp.path) && readableNow(tmp), "写成、读到都算可读")
try! fm.setAttributes([.posixPermissions: 0], ofItemAtPath: tmp.path)
ck(!readableNow(tmp) && !readableNow(tmp), "文件在却读不到，不能换个新文件当作可读")
ck(readableNow(tmp, unlocked: true), "没锁屏时可读")
let unknown = tmp.appendingPathComponent("a/b")
ck(!readableNow(unknown) && readableNow(unknown, unlocked: true), "说不清的错误不算可读")
d.removePersistentDomain(forName: suite)
print("共 \(n) 项，失败 \(fails)")
exit(fails == 0 ? 0 : 1)
