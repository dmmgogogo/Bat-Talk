import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import '../models/user_model.dart';
import 'api_service.dart';
import 'call_service.dart';
import 'device_service.dart';
import 'push_token_service.dart';
import 'signal_protocol_service.dart';
import 'websocket_service.dart';
import '../main.dart' show navigatorKey;
import '../ui/screens/call/incoming_call_overlay.dart';

class AuthService {
  final ApiService _apiService = ApiService();
  final SignalProtocolService _signalService = SignalProtocolService();
  final DeviceService _deviceService = DeviceService();
  final PushTokenService _pushTokenService = PushTokenService();
  final Logger _logger = createLogger();
  static final AuthService _instance = AuthService._internal();

  factory AuthService() => _instance;
  AuthService._internal();

  /// 口算题结果
  static Map<String, dynamic> mathChallengeFromData(Map<String, dynamic> data) {
    return {
      'problem': data['problem'] as String? ?? '',
      'math_token': data['math_token'] as String? ?? '',
    };
  }

  /// 获取口算题（替代发送短信）
  Future<Map<String, dynamic>> getMathChallenge(String phoneNumber,
      {String scene = 'login'}) async {
    try {
      final response = await _apiService.post(
        '/auth/math-challenge',
        data: {
          'phone_number': phoneNumber,
          'scene': scene,
        },
      );

      if (response.data['code'] == 200) {
        return mathChallengeFromData(
            Map<String, dynamic>.from(response.data['data'] as Map));
      } else {
        throw Exception(response.data['msg'] ?? '获取题目失败');
      }
    } on DioException catch (e) {
      _logger.e('获取口算题失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 验证口算答案并完成注册
  Future<User> verifySMS(
      String phoneNumber, int answer, String mathToken, String username) async {
    try {
      final response = await _apiService.post(
        '/auth/verify-sms',
        data: {
          'phone_number': phoneNumber,
          'username': username,
          'answer': answer,
          'math_token': mathToken,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];

        // 保存 token 和 user_id
        final box = Hive.box(AppConfig.userBox);
        await box.put('token', data['token']);
        await box.put('refresh_token', data['refresh_token']);
        await box.put('user_id', data['user_id']);
        await box.put('expires_in', data['expires_in']);

        // 初始化 Signal Protocol
        try {
          await _signalService.initialize(
            userId: data['user_id'],
            deviceId: AppConfig.defaultDeviceId,
          );
          await _signalService.initializeKeys(
              deviceId: AppConfig.defaultDeviceId);
          _logger.i('Signal Protocol 初始化成功');
        } catch (e) {
          _logger.w('Signal Protocol 初始化失败，但注册成功: $e');
          // 不阻止注册流程
        }

        // 连接 WebSocket + 初始化通话服务
        try {
          final wsService = WebSocketService();
          await wsService.connect();
          CallService().initialize();
          IncomingCallManager().initialize(navigatorKey);
          _logger.i('WebSocket + 通话服务已初始化');
        } catch (e) {
          _logger.w('WebSocket 连接失败: $e');
        }

        // 注册设备（推送）
        await _registerCurrentDevice();

        // 创建并返回用户对象
        return User(
          id: data['user_id'],
          phoneNumber: phoneNumber,
          username: username,
        );
      } else {
        throw Exception(response.data['msg'] ?? '验证失败');
      }
    } on DioException catch (e) {
      _logger.e('验证失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 登录（口算答案 + math_token）
  Future<User> login(String phoneNumber, int answer, String mathToken) async {
    try {
      final response = await _apiService.post(
        '/auth/login',
        data: {
          'phone_number': phoneNumber,
          'answer': answer,
          'math_token': mathToken,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];

        // 保存 token 和 user_id
        final box = Hive.box(AppConfig.userBox);
        await box.put('token', data['token']);
        await box.put('refresh_token', data['refresh_token']);
        await box.put('user_id', data['user_id']);
        await box.put('expires_in', data['expires_in']);

        // 初始化 Signal Protocol
        // 密钥按 userId 隔离存储，切换账号会自动读取对应用户的密钥
        try {
          await _signalService.initialize(
            userId: data['user_id'],
            deviceId: AppConfig.defaultDeviceId,
          );
          await _signalService.initializeKeys(
              deviceId: AppConfig.defaultDeviceId);
          _logger.i('Signal Protocol 初始化成功');
        } catch (e) {
          _logger.w('Signal Protocol 初始化失败，但登录成功: $e');
          // 不阻止登录流程
        }

        // 连接 WebSocket + 初始化通话服务
        try {
          final wsService = WebSocketService();
          await wsService.connect();
          CallService().initialize();
          IncomingCallManager().initialize(navigatorKey);
          _logger.i('WebSocket + 通话服务已初始化');
        } catch (e) {
          _logger.w('WebSocket 连接失败: $e');
        }

        // 注册设备（推送）
        await _registerCurrentDevice();

        // 返回用户对象
        return User(
          id: data['user_id'],
          phoneNumber: phoneNumber,
          username: '', // 后续从服务器获取
        );
      } else {
        throw Exception(response.data['msg'] ?? '登录失败');
      }
    } on DioException catch (e) {
      _logger.e('登录失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 登出
  ///
  /// 密钥按 userId 隔离存储（keysBox / sessionsBox），永不删除。
  /// 切换账号后重新登录会自动读取对应用户的密钥。
  Future<void> logout() async {
    // 断开实时连接，避免旧账号消息继续进入
    WebSocketService().disconnect();

    final box = Hive.box(AppConfig.userBox);
    await box.clear();

    // 只清除消息/会话列表缓存（UI 数据，非加密密钥）
    // ⚠️ 不清除 keysBox / sessionsBox —— 密钥按 userId 隔离存储，永不删除
    try {
      await Hive.box(AppConfig.messagesBox).clear();
      await Hive.box(AppConfig.conversationsBox).clear();
    } catch (e) {
      _logger.w('清理本地缓存失败: $e');
    }

    _logger.i('用户已登出（密钥按用户隔离保留）');
  }

  /// 删除账号
  Future<void> deleteAccount() async {
    try {
      final response = await _apiService.delete(
        '/auth/account',
        data: {'confirmation': 'DELETE'},
      );

      if (response.data['code'] == 200) {
        // 删除成功，清除本地数据
        await logout();
        _logger.i('账号已删除');
      } else {
        throw Exception(response.data['msg'] ?? '删除账号失败');
      }
    } on DioException catch (e) {
      _logger.e('删除账号失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 检查是否已登录
  bool isLoggedIn() {
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    return token != null && token.isNotEmpty;
  }

  /// 获取当前用户 ID
  /// 统一转为 int?，避免 iOS 与 H5 行为差异（Hive 可能返回 double/String 导致聊天 isMine 判断错误）
  int? getCurrentUserId() {
    final box = Hive.box(AppConfig.userBox);
    final raw = box.get('user_id');
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is double) return raw.toInt();
    if (raw is String) return int.tryParse(raw);
    return null;
  }

  /// 获取当前 token
  String? getToken() {
    final box = Hive.box(AppConfig.userBox);
    return box.get('token');
  }

  /// 错误处理
  String _handleError(DioException e) {
    if (e.response != null) {
      final data = e.response?.data;
      if (data is Map && data.containsKey('msg')) {
        return data['msg'];
      }
      return '请求失败: ${e.response?.statusCode}';
    } else if (e.type == DioExceptionType.connectionTimeout) {
      return '连接超时，请检查网络';
    } else if (e.type == DioExceptionType.receiveTimeout) {
      return '接收超时，请重试';
    } else {
      return '网络错误，请检查网络连接';
    }
  }

  Future<void> _registerCurrentDevice() async {
    try {
      final registration = await _pushTokenService.getRegistration();
      if (registration == null) {
        _logger.i('[Push] 当前平台无需注册推送设备');
        return;
      }

      final deviceType = _resolveDeviceType();
      await _deviceService.registerDevice(
        deviceId: AppConfig.defaultDeviceId,
        deviceType: deviceType,
        deviceName: deviceType == 'ios' ? 'iPhone' : 'Android',
        pushProvider: registration.provider,
        pushToken: registration.token,
      );
      _logger.i(
          '[Push] 设备注册成功: type=$deviceType, provider=${registration.provider}, token=${registration.token == null ? 'empty' : 'set'}');

      // iOS 首次授权时 token 可能稍后才可用，补一次延迟刷新。
      if (registration.token == null || registration.token!.isEmpty) {
        _refreshPushTokenLater(deviceId: AppConfig.defaultDeviceId);
      }
    } catch (e) {
      _logger.w('[Push] 设备注册失败（不影响登录）: $e');
    }
  }

  void _refreshPushTokenLater({required String deviceId}) {
    Future<void>.delayed(const Duration(seconds: 3), () async {
      try {
        final registration = await _pushTokenService.getRegistration();
        final token = registration?.token;
        if (registration == null || token == null || token.isEmpty) {
          _logger.i('[Push] 延迟刷新 token 仍为空，跳过更新');
          return;
        }
        await _deviceService.updatePushToken(
          deviceId: deviceId,
          pushProvider: registration.provider,
          pushToken: token,
        );
        _logger.i('[Push] 延迟刷新 token 成功');
      } catch (e) {
        _logger.w('[Push] 延迟刷新 token 失败: $e');
      }
    });
  }

  String _resolveDeviceType() {
    if (kIsWeb) return 'android';
    if (Platform.isIOS) return 'ios';
    return 'android';
  }
}
