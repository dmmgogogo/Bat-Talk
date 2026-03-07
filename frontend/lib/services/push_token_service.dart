import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';

import '../utils/debug_log_buffer.dart';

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
    final provider = await _resolveProvider();
    _logger.i('[PushToken] 原生 token 刷新: provider=$provider');
    _tokenRefreshController.add(PushRegistration(provider: provider, token: token));
  }

  Future<PushRegistration?> getRegistration() async {
    if (kIsWeb) {
      return null;
    }

    await _requestPushPermission();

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
      _logger.w('[PushToken] getPushToken not implemented: $e');
      return null;
    }
  }

  Future<void> _requestPushPermission() async {
    try {
      await _channel.invokeMethod('requestPushPermission');
    } catch (e) {
      _logger.w('[PushToken] requestPushPermission not implemented: $e');
    }
  }
}
