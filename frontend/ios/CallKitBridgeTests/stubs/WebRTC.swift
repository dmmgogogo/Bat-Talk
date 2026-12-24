// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import AVFoundation

/// 只保留用到的部分。激活计数的规则照上游 RTCAudioSession.mm。
public class RTCAudioSession {
  static let shared = RTCAudioSession()
  public static func sharedInstance() -> RTCAudioSession { shared }

  public var category = AVAudioSession.Category.soloAmbient.rawValue
  public var mode = AVAudioSession.Mode.default.rawValue
  public var categoryOptions: AVAudioSession.CategoryOptions = []
  public var useManualAudio = false
  public var isAudioEnabled = false
  public var isActive = false
  public var activationCount = 0
  public var isLocked = false
  public var canPlayOrRecord: Bool { !useManualAudio || isAudioEnabled }

  public func reset() {
    category = AVAudioSession.Category.soloAmbient.rawValue
    mode = AVAudioSession.Mode.default.rawValue
    categoryOptions = []
    useManualAudio = false
    isAudioEnabled = false
    isActive = false
    activationCount = 0
    RTCAudioSessionConfiguration.shared = nil
  }
  public func lockForConfiguration() { isLocked = true }
  public func unlockForConfiguration() { isLocked = false }
  public func setCategory(
    _ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
    options: AVAudioSession.CategoryOptions
  ) throws {
    precondition(isLocked, "上游要求先加锁")
    self.category = category.rawValue
    self.mode = mode.rawValue
    categoryOptions = options
  }
  public func audioSessionDidActivate(_ session: AVAudioSession) {
    activationCount += 1
    isActive = true
  }
  public func audioSessionDidDeactivate(_ session: AVAudioSession) {
    isActive = false
    activationCount -= 1
  }
}

/// 上游在第一次用到时照抄当时的会话。
public class RTCAudioSessionConfiguration {
  static var shared: RTCAudioSessionConfiguration!
  public static func webRTC() -> RTCAudioSessionConfiguration {
    if shared == nil { shared = RTCAudioSessionConfiguration() }
    return shared
  }
  public var category = RTCAudioSession.shared.category
  public var mode = RTCAudioSession.shared.mode
  public var categoryOptions = RTCAudioSession.shared.categoryOptions
}
