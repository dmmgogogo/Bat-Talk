// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';
import 'package:permission_handler/permission_handler.dart';

import '../platform/desktop_caps.dart';
import '../utils/debug_log_buffer.dart';
import 'system_call_alert.dart';

class PushRegistration {
  final String provider; // apns, fcm, jpush
  final String? token;

  const PushRegistration({
    required this.provider,
    this.token,
  });
}

/// 推送 token 服务（双通道架构）
///
/// 当前通过 MethodChannel 读取原生 token/provider：
/// - getPushToken
/// - getPushProvider
/// 未接入原生实现时会安全降级，仅上报 provider。
class PushTokenService {
  static const MethodChannel _channel = MethodChannel('secure_chat/push');
  final Logger _logger = createLogger();
  static final PushTokenService _instance = PushTokenService._internal();

  factory PushTokenService() => _instance;
  PushTokenService._internal();

  // 原生侧主动推送 token 刷新事件
  final _tokenRefreshController = StreamController<PushRegistration>.broadcast();

  /// 监听原生侧推送的 token 刷新事件（iOS APNs / Android FCM）
  Stream<PushRegistration> get tokenRefreshStream => _tokenRefreshController.stream;

  /// 由 main.dart 统一 MethodChannel handler 调用，分发原生 token 刷新事件
  void handleNativeTokenRefresh(String token) async {
    if (!DesktopCaps.remotePush) return;
    final provider = await _resolveProvider();
    _logger.i('[PushToken] 原生 token 刷新: provider=$provider');
    _tokenRefreshController.add(PushRegistration(provider: provider, token: token));
  }

  /// iOS 的 PushKit token 有了、换了或失效了。首个可能在订阅之前就到了，
  /// 要用 [voipToken] 主动取。
  Stream<void> get voipTokenChanges =>
      SystemCallAlert().events.where((e) => e is SystemCallVoipToken);

  static final RegExp _voipTokenPattern = RegExp(r'^[0-9a-fA-F]{64,200}$');

  /// 当前的 PushKit token。没有时为空串；没问到时为 null，不能当成没有去清空。格式不对也当作没有：服务器会拒绝整个请求，
  /// 连带普通推送的 token 都报不上去。
  Future<String?> voipToken() async {
    final token = await SystemCallAlert().voipToken();
    if (token == null || token.isEmpty || _voipTokenPattern.hasMatch(token)) return token;
    _logger.w('[PushToken] PushKit token 格式不对，忽略');
    return '';
  }

  bool _permissionDenied = false;

  /// 系统里关掉了通知，来电也提醒不了。只对安卓有意义：iOS 的来电走系统通话界面，
  /// 不需要通知权限。
  bool get callAlertsBlocked =>
      _permissionDenied && defaultTargetPlatform == TargetPlatform.android;

  /// 重新查安卓的通知权限，不弹窗。返回能不能提醒来电变了没有。
  Future<bool> refreshPermission() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    final before = _permissionDenied;
    try {
      final status = await Permission.notification.status
          .timeout(const Duration(seconds: 2));
      _permissionDenied = !status.isGranted;
    } on MissingPluginException {
      return false;
    } catch (e) {
      _logger.w('[PushToken] 查不到通知权限: $e');
    }
    return _permissionDenied != before;
  }

  Future<PushRegistration?> getRegistration() async {
    if (kIsWeb || !DesktopCaps.remotePush) {
      return null;
    }

    _permissionDenied = await _requestPushPermission() == false;

    final provider = await _resolveProvider();
    final token = await _resolveToken();
    return PushRegistration(
      provider: provider,
      token: token?.trim().isEmpty == true ? null : token,
    );
  }

  Future<String> _resolveProvider() async {
    try {
      final provider = await _channel.invokeMethod<String>('getPushProvider');
      if (provider != null && provider.trim().isNotEmpty) {
        return provider.trim().toLowerCase();
      }
    } catch (e) {
      _logger.w('[PushToken] getPushProvider not implemented: $e');
    }

    if (Platform.isIOS) return 'apns';
    if (Platform.isAndroid) return 'fcm';
    return 'fcm';
  }

  Future<String?> _resolveToken() async {
    try {
      final token = await _channel.invokeMethod<String>('getPushToken');
      if (token == null || token.trim().isEmpty) return null;
      return token.trim();
    } catch (e) {
      // iOS 侧 APNs 注册失败会回 APNS_REGISTER_FAILED，未接原生实现会回 notImplemented
      _logger.w('[PushToken] getPushToken 未拿到 token: $e');
      return null;
    }
  }

  /// 请求通知授权，返回原生侧的授权结果（拿不到结果时为 null）。
  ///
  /// 两端都回传真实结果；旧版安卓原生固定回 true。
  ///
  /// iOS 的 result 是在授权弹窗回调里才返回的，用户不点弹窗就不会返回，
  /// 因此加超时上限：超时后照常继续取 token（token 由 App 启动时的 APNs
  /// 注册下发，与授权弹窗无关），不能让设备注册被一个没人点的弹窗永久卡住。
  Future<bool?> _requestPushPermission() async {
    try {
      final granted = await _channel
          .invokeMethod<bool>('requestPushPermission')
          .timeout(const Duration(seconds: 15));
      _logger.i('[PushToken] 通知授权结果: granted=$granted');
      return granted;
    } on TimeoutException {
      _logger.w('[PushToken] 通知授权弹窗超时未响应，继续后续流程');
      return null;
    } catch (e) {
      _logger.w('[PushToken] requestPushPermission 调用失败: $e');
      return null;
    }
  }
}
