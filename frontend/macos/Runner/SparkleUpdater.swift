import Cocoa
import Sparkle

/// Mac 应用内升级（docs/desktop-and-distribution-plan.md 4.3）。
///
/// 有没有新版由应用自己的签名清单判断，Sparkle 平时不启动、不检查、不出任何窗口。用户在应用
/// 的升级弹窗里点了「更新」才启动它：下载、验签、安装由它做，进度发给 Dart 显示。
@MainActor
final class SparkleUpdater: NSObject, SPUUpdaterDelegate {
  static let shared = SparkleUpdater()

  let driver = InAppUserDriver()
  private var updater: SPUUpdater?
  /// 上一次还没收尾时又点了「更新」，收尾后马上开始。
  private var startWhenIdle = false

  private override init() {}

  /// 包里写死的更新地址，没有配置时为 nil。
  nonisolated static func feedURL(_ info: [String: Any]?) -> String? {
    guard let url = info?["SUFeedURL"] as? String, !url.isEmpty else { return nil }
    return url
  }

  /// 旧版本里 Sparkle 自己存过的选择。它们优先于 Info.plist，留着会恢复定时检查和自动下载。
  static func clearOldChoices(_ defaults: UserDefaults = .standard) {
    for key in ["SUEnableAutomaticChecks", "SUAutomaticallyUpdate"] {
      defaults.removeObject(forKey: key)
    }
  }

  /// 开始下载并准备安装；已经在进行时只把进度再发一次。返回 false 表示用不了，由 Dart 改开下载页。
  func startUpdate() -> Bool {
    guard Self.feedURL(Bundle.main.infoDictionary) != nil else { return false }
    let updater: SPUUpdater
    if let started = self.updater {
      updater = started
    } else {
      Self.clearOldChoices()
      updater = SPUUpdater(
        hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
      do {
        try updater.start()
      } catch {
        NSLog("Sparkle 启动失败: %@", error.localizedDescription)
        return false
      }
      self.updater = updater
    }
    if !updater.sessionInProgress {
      driver.begin()
      updater.checkForUpdates()
    } else if driver.phase.isActive {
      driver.resend()
    } else {
      startWhenIdle = true
      driver.begin()
    }
    return true
  }

  // MARK: - SPUUpdaterDelegate

  /// 只认包里写死的地址。不实现这个方法的话，Sparkle 会优先用 defaults 或启动参数里的 SUFeedURL。
  func feedURLString(for updater: SPUUpdater) -> String? {
    Self.feedURL(Bundle.main.infoDictionary)
  }

  func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool { false }

  /// 只有用户点的才放行，后台检查一律拒绝。
  func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
    guard updateCheck == .updates else { throw CocoaError(.userCancelled) }
  }

  /// 更新内容在应用的弹窗里已经有了。
  func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate item: SUAppcastItem)
    -> Bool
  { false }

  func updater(
    _ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?
  ) {
    guard startWhenIdle else { return }
    startWhenIdle = false
    updater.checkForUpdates()
  }
}

/// 名字与 desktop_bridge.dart 的 DesktopUpdatePhase 一致。
enum UpdatePhase: String {
  case checking, downloading, extracting, ready, installing, notFound, failed, idle

  var isActive: Bool {
    switch self {
    case .notFound, .failed, .idle: return false
    default: return true
    }
  }
}

/// 代替 Sparkle 自带的窗口：不问用户，直接选安装，把进度报给 Dart。验签仍由 Sparkle 做，
/// 不通过时走 [showUpdaterError]，到不了 [showReady]。
@MainActor
final class InAppUserDriver: NSObject, SPUUserDriver {
  var report: (_ phase: UpdatePhase, _ percent: Int) -> Void = { phase, percent in
    NativeBridge.shared?.channel?.invokeMethod(
      "onUpdatePhase", arguments: ["phase": phase.rawValue, "percent": percent])
  }

  private(set) var phase = UpdatePhase.idle
  private var percent = 0
  private var expected: UInt64 = 0
  private var received: UInt64 = 0
  private var cancelled = false
  private var cancellation: (() -> Void)?
  private var install: ((SPUUserUpdateChoice) -> Void)?

  func begin() {
    cancelled = false
    move(.checking)
  }

  func resend() { report(phase, percent) }

  /// 取消检查或下载。两步之间没有可取消的东西时先记着。
  func cancel() {
    guard phase == .checking || phase == .downloading else { return }
    cancelled = true
    cancelIfAsked()
  }

  /// 用户点了「安装并重新打开」。
  func installNow() {
    guard let install else { return }
    self.install = nil
    install(.install)
  }

  private func move(_ phase: UpdatePhase, _ percent: Int = 0) {
    self.phase = phase
    self.percent = percent
    report(phase, percent)
  }

  private func cancelIfAsked() {
    guard cancelled, let cancellation else { return }
    self.cancellation = nil
    cancellation()
  }

  /// 发现更新时的选择：只有用户发起、能直接安装的才装。
  nonisolated static func choice(userInitiated: Bool, informationOnly: Bool) -> SPUUserUpdateChoice
  {
    userInitiated && !informationOnly ? .install : .dismiss
  }

  // MARK: - SPUUserDriver

  /// 不出询问窗口，直接答不自动检查、不发送系统信息。
  func show(
    _ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void
  ) {
    reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
  }

  func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
    self.cancellation = cancellation
    cancelIfAsked()
  }

  func showUpdateFound(
    with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
    reply: @escaping (SPUUserUpdateChoice) -> Void
  ) {
    cancellation = nil
    let choice = Self.choice(
      userInitiated: state.userInitiated, informationOnly: appcastItem.isInformationOnlyUpdate)
    if cancelled || choice != .install {
      if !cancelled && state.userInitiated { move(.notFound) }
      reply(.dismiss)
    } else if state.stage == .installing {
      // 上次已经准备好：这时答安装会马上重启，等用户点
      showReady(toInstallAndRelaunch: reply)
    } else {
      reply(.install)
    }
  }

  func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
  func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

  func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
    move(.notFound)
    acknowledgement()
  }

  func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
    NSLog("Sparkle 升级失败: %@", (error as NSError).description)
    move(.failed)
    acknowledgement()
  }

  func showDownloadInitiated(cancellation: @escaping () -> Void) {
    self.cancellation = cancellation
    expected = 0
    received = 0
    move(.downloading)
    cancelIfAsked()
  }

  func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
    expected = expectedContentLength
  }

  func showDownloadDidReceiveData(ofLength length: UInt64) {
    received += length
    let percent = expected == 0 ? 0 : Int(min(100, received * 100 / expected))
    if percent != self.percent { move(.downloading, percent) }
  }

  func showDownloadDidStartExtractingUpdate() {
    cancellation = nil
    move(.extracting)
  }

  func showExtractionReceivedProgress(_ progress: Double) {}

  func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
    install = reply
    move(.ready)
  }

  func showInstallingUpdate(
    withApplicationTerminated applicationTerminated: Bool,
    retryTerminatingApplication: @escaping () -> Void
  ) {
    move(.installing)
  }

  func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
    acknowledgement()
  }

  func dismissUpdateInstallation() {
    cancellation = nil
    install = nil
    if phase.isActive { move(.idle) }
  }

  func showUpdateInFocus() { resend() }
}
