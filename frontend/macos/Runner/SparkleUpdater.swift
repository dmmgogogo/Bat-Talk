import Cocoa

/// Sparkle 升级（docs/desktop-and-distribution-plan.md 4.3）。
/// 空壳：由 U3 加入 Sparkle 依赖后实现。
final class SparkleUpdater {
  static let shared = SparkleUpdater()

  private init() {}

  func start() {}

  func checkForUpdates() {}
}
