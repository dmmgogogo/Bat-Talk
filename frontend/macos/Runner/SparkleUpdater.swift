import Cocoa
import Sparkle

/// Sparkle 升级（docs/desktop-and-distribution-plan.md 4.3）。界面和定时检查都用 Sparkle 自带的。
@MainActor
final class SparkleUpdater: NSObject, SPUUpdaterDelegate {
  static let shared = SparkleUpdater()

  private lazy var controller = SPUStandardUpdaterController(
    startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
  private var started = false

  private override init() {}

  /// 开始后台定时检查。调试版不自动开始，免得开发中的应用提示把自己换成线上版。
  func start() {
    #if !DEBUG
      startIfNeeded()
    #endif
  }

  func checkForUpdates() {
    startIfNeeded()
    controller.checkForUpdates(nil)
  }

  private func startIfNeeded() {
    guard !started else { return }
    started = true
    controller.startUpdater()
  }

  // MARK: - SPUUpdaterDelegate

  /// 只认包里写死的地址。不实现这个方法的话，Sparkle 会优先用 defaults 或启动参数里的 SUFeedURL。
  func feedURLString(for updater: SPUUpdater) -> String? {
    Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
  }
}
