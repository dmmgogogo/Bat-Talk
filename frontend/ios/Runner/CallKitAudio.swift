import AVFoundation
import WebRTC

/// 系统通话期间的音频会话：由 CallKit 激活和停用，WebRTC 等它激活后才开始收发声音。
protocol CallAudio: AnyObject {
  /// 不走系统通话的电话：WebRTC 自己管理音频会话，和没有 CallKit 时一样。
  func useAutomaticMode()
  /// 系统通话开始，激活之前 WebRTC 不碰麦克风和扬声器。
  func beginSystemCall()
  /// 要在接听、拨出动作完成之前调用。只设类别，不激活。
  func configure()
  func didActivate(_ session: AVAudioSession)
  func didDeactivate(_ session: AVAudioSession)
  /// 系统通话结束，立刻停止收发声音。
  func endSystemCall()
}

/// 手动模式只在系统通话期间打开，平时的语音消息、应用内铃声不受影响。
final class CallKitAudio: CallAudio {
  private struct Saved {
    let category: String
    let mode: String
    let options: AVAudioSession.CategoryOptions
    let webRTCOptions: AVAudioSession.CategoryOptions
  }

  private let rtc = RTCAudioSession.sharedInstance()
  /// 通话开始前的设置，还回去之后为 nil
  private var saved: Saved?
  private var isInCall = false
  private var isActivated = false

  func useAutomaticMode() {
    isInCall = false
    if !isActivated { restore() }
    rtc.useManualAudio = false
  }

  func beginSystemCall() {
    isInCall = true
    rtc.isAudioEnabled = false
    rtc.useManualAudio = true
    if saved == nil {
      saved = Saved(
        category: rtc.category, mode: rtc.mode, options: rtc.categoryOptions,
        webRTCOptions: RTCAudioSessionConfiguration.webRTC().categoryOptions)
    }
  }

  func configure() {
    // 已经是通话用的类别就不动，免得冲掉 Dart 选好的扬声器
    let category = AVAudioSession.Category.playAndRecord.rawValue
    let mode = AVAudioSession.Mode.voiceChat.rawValue
    guard rtc.category != category || rtc.mode != mode else { return }
    setCategory(category, mode: mode, options: [.allowBluetoothHFP, .allowBluetoothA2DP, .allowAirPlay])
  }

  func didActivate(_ session: AVAudioSession) {
    isActivated = true
    rtc.audioSessionDidActivate(session)
    // WebRTC 开始收发声音时会按自己的配置重设一遍类别，先把当前的选项带过去
    RTCAudioSessionConfiguration.webRTC().categoryOptions = rtc.categoryOptions
    rtc.isAudioEnabled = true
  }

  func didDeactivate(_ session: AVAudioSession) {
    isActivated = false
    rtc.isAudioEnabled = false
    // flutter_webrtc 关闭最后一个连接时可能已经停用过，再报一次会把激活计数减成负数
    if rtc.isActive { rtc.audioSessionDidDeactivate(session) }
    if !isInCall { restore() }
  }

  func endSystemCall() {
    isInCall = false
    // 仍留在手动模式：连接可能还没关，切回自动会重新打开麦克风
    rtc.isAudioEnabled = false
    if !isActivated { restore() }
  }

  /// 类别已经被别的功能改掉时不动它。
  private func restore() {
    guard let saved = saved else { return }
    self.saved = nil
    RTCAudioSessionConfiguration.webRTC().categoryOptions = saved.webRTCOptions
    guard rtc.category == AVAudioSession.Category.playAndRecord.rawValue,
          rtc.mode == AVAudioSession.Mode.voiceChat.rawValue
    else { return }
    setCategory(saved.category, mode: saved.mode, options: saved.options)
  }

  private func setCategory(
    _ category: String, mode: String, options: AVAudioSession.CategoryOptions
  ) {
    rtc.lockForConfiguration()
    defer { rtc.unlockForConfiguration() }
    do {
      try rtc.setCategory(
        AVAudioSession.Category(rawValue: category), mode: AVAudioSession.Mode(rawValue: mode),
        options: options)
    } catch {
      NSLog("[CallKit] 设置音频会话失败: \(error.localizedDescription)")
    }
  }
}
