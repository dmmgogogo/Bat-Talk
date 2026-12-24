// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import Cocoa
import FlutterMacOS
import Security
import flutter_secure_storage_macos

/// 禁止钥匙串弹窗的守卫。
///
/// 传统（文件）钥匙串不理会 SecItem 逐次查询的界面选项，只能用旧接口关掉整个进程的
/// 交互，并且只在一次同步调用期间关。见 Chromium 的
/// crypto/apple/scoped_keychain_user_interaction_allowed.cc、FB16959400。
final class KeychainPromptGuard {
  private var blockedStatus: OSStatus?

  /// 用户点「重试」时调用。交互仍然是关着的，不会弹窗。
  func reset() { blockedStatus = nil }

  /// [operation] 必须同步完成。被拒绝过一次之后不再执行，直接返回当时的错误码。
  func run(_ operation: () -> OSStatus) -> OSStatus {
    if let blockedStatus = blockedStatus { return blockedStatus }
    var previous = DarwinBoolean(false)
    let getStatus = SecKeychainGetUserInteractionAllowed(&previous)
    guard getStatus == errSecSuccess else { return getStatus }
    let setStatus = SecKeychainSetUserInteractionAllowed(false)
    guard setStatus == errSecSuccess else { return setStatus }
    defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }

    let status = operation()
    if [errSecInteractionNotAllowed, errSecInteractionRequired,
        errSecAuthFailed, errSecUserCanceled].contains(status) {
      blockedStatus = status
    }
    return status
  }
}

/// 顶替 flutter_secure_storage 的通道，每次调用都包在守卫里再转给原插件，数据格式不变。
///
/// 前提是插件的存取都是同步的（flutter_secure_storage_macos 3.1.3 如此），
/// 升级插件之前要重新核对。
final class NonInteractiveSecureStorage: NSObject, FlutterPlugin {
  private let storage = FlutterSecureStoragePlugin()
  private let promptGuard = KeychainPromptGuard()

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "plugins.it_nomads.com/flutter_secure_storage",
      binaryMessenger: registrar.messenger)
    registrar.addMethodCallDelegate(NonInteractiveSecureStorage(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    // 本应用自己加的，原插件没有
    if call.method == "resetPromptGuard" {
      promptGuard.reset()
      result(nil)
      return
    }
    // 唯一异步返回的方法，不访问钥匙串
    if call.method == "isProtectedDataAvailable" {
      storage.handle(call, result: result)
      return
    }
    var response: Any?
    let status = promptGuard.run {
      var operationStatus = errSecSuccess
      storage.handle(call) { value in
        response = value
        if let error = value as? FlutterError,
          let number = error.details as? NSNumber
        {
          operationStatus = number.int32Value
        }
      }
      return operationStatus
    }
    if status == errSecSuccess {
      result(response)
    } else {
      result(
        FlutterError(
          code: "KEYCHAIN_UNAVAILABLE", message: "Keychain access failed", details: status))
    }
  }
}
