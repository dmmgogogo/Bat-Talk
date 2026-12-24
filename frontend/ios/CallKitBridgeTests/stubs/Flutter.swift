// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import Foundation

public typealias FlutterResult = (Any?) -> Void
public protocol FlutterBinaryMessenger {}
public let FlutterMethodNotImplemented = NSObject()

public class FlutterError: NSObject {
  public init(code: String, message: String?, details: Any?) {}
}

public class FlutterMethodCall {
  public let method: String
  public let arguments: Any?
  public init(_ method: String, _ arguments: Any? = nil) {
    self.method = method
    self.arguments = arguments
  }
}

public class FlutterMethodChannel {
  public static var last: FlutterMethodChannel!
  public let name: String
  public var handler: ((FlutterMethodCall, @escaping FlutterResult) -> Void)?
  public var sent: [(method: String, arguments: Any?)] = []
  /// Dart 侧的回复，默认是还没有注册处理器
  public var reply: Any? = FlutterMethodNotImplemented

  public init(name: String, binaryMessenger: FlutterBinaryMessenger) {
    self.name = name
    FlutterMethodChannel.last = self
  }
  public func setMethodCallHandler(
    _ handler: ((FlutterMethodCall, @escaping FlutterResult) -> Void)?
  ) { self.handler = handler }
  public func invokeMethod(_ method: String, arguments: Any?) { sent.append((method, arguments)) }
  public func invokeMethod(_ method: String, arguments: Any?, result: FlutterResult?) {
    sent.append((method, arguments))
    result?(reply)
  }
}
