// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// 菜单标题，按系统语言取，与应用内选的语言无关
  static let menuTitles: [String: [String: String]] = [
    "zh": ["update": "检查更新…", "settings": "设置…", "close": "关闭窗口"],
    "en": ["update": "Check for Updates…", "settings": "Settings…", "close": "Close Window"],
  ]

  static func menuTitle(_ key: String, languages: [String] = Locale.preferredLanguages) -> String {
    let language = languages.first?.hasPrefix("zh") == true ? "zh" : "en"
    return menuTitles[language]?[key] ?? key
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    // 不能调 super：FlutterAppDelegate 没有实现这个方法，调了会抛异常，后面的都不执行
    installMenuItems()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  /// 通话中先挂断再退出，最多等 2 秒（docs/calls-video-desktop-plan.md 5.5）。
  /// Sparkle 装好更新要重启时也是请求应用正常退出，走到这里：同样先挂断，应用退出后它才替换并重启。
  /// 不在通话时按 Flutter 原来的流程。
  /// ⌘H
  override func applicationDidHide(_ notification: Notification) {
    NativeBridge.shared?.sendMenuCommand("window_hidden")
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if NativeBridge.shared?.delayQuitForCall() == true { return .terminateLater }
    if SparkleUpdater.shared.discardBeforeQuit(reply: {
      NSApp.reply(toApplicationShouldTerminate: true)
    }) { return .terminateLater }
    return super.applicationShouldTerminate(sender)
  }

  /// 点 Dock 图标：窗口隐藏或最小化时重新显示。
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMainWindow()
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  /// 显示并置前主窗口：点通知、点 Dock 图标、点菜单里的「设置」时用。
  func showMainWindow() {
    (mainFlutterWindow as? MainFlutterWindow)?.reveal()
  }

  // MARK: - 菜单

  private func installMenuItems() {
    if let menu = applicationMenu {
      let update = NSMenuItem(
        title: Self.menuTitle("update"), action: #selector(checkForUpdates(_:)), keyEquivalent: "")
      update.target = self
      menu.insertItem(update, at: min(1, menu.numberOfItems))  // 「关于」下面

      // 自带的 Preferences… 占着 ⌘, 却没有动作，直接改成「设置…」
      let settings: NSMenuItem
      if let existing = menu.items.first(where: { $0.keyEquivalent == "," }) {
        settings = existing
      } else {
        settings = NSMenuItem(title: "", action: nil, keyEquivalent: ",")
        menu.insertItem(settings, at: min(2, menu.numberOfItems))
      }
      settings.title = Self.menuTitle("settings")
      settings.action = #selector(openSettings(_:))
      settings.target = self
    }

    // 自带的菜单里没有关闭项，不加的话 ⌘W 没有反应
    if let menu = NSApp.windowsMenu, !menu.items.contains(where: { $0.keyEquivalent == "w" }) {
      menu.insertItem(
        NSMenuItem(
          title: Self.menuTitle("close"), action: #selector(NSWindow.performClose(_:)),
          keyEquivalent: "w"),
        at: 0)
    }
  }

  @MainActor @objc private func checkForUpdates(_ sender: Any?) {
    showMainWindow()
    NativeBridge.shared?.sendMenuCommand("check_updates")
  }

  @MainActor @objc private func openSettings(_ sender: Any?) {
    showMainWindow()
    NativeBridge.shared?.sendMenuCommand("settings")
  }
}
