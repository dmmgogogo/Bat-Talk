import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';

import '../platform/desktop_caps.dart';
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
    if (!DesktopCaps.remotePush) return;
    final provider = await _resolveProvider();
    _logger.i('[PushToken] 原生 token 刷新: provider=$provider');
    _tokenRefreshController.add(PushRegistration(provider: provider, token: token));
  }

  Future<PushRegistration?> getRegistration() async {
    if (kIsWeb || !DesktopCaps.remotePush) {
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
      // iOS 侧 APNs 注册失败会回 APNS_REGISTER_FAILED，未接原生实现会回 notImplemented
      _logger.w('[PushToken] getPushToken 未拿到 token: $e');
      return null;
    }
  }

  /// 请求通知授权，返回原生侧的授权结果（拿不到结果时为 null）。
  ///
  /// ⚠️ 平台差异：iOS 回传用户在系统弹窗上的真实选择；Android 侧
  /// （MainActivity.kt）目前固定回 true，不代表用户真的授权了。
  /// 要按授权结果分支处理时必须先把 Android 补齐，否则只有 iOS 是准的。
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
