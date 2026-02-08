import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:uuid/uuid.dart';

/// 环境配置
enum AppEnvironment {
  development, // 开发环境
  production, // 正式环境
}

/// 应用配置
class AppConfig {
  // 当前环境 - 修改这里可以切换环境
  // 开发时改为 AppEnvironment.development
  // 打正式包时改为 AppEnvironment.production
  static const AppEnvironment currentEnvironment = AppEnvironment.development;

  // API 配置 - 基础 URL（不含 /api/v1）
  static String get baseUrl {
    // 正式环境
    if (currentEnvironment == AppEnvironment.production) {
      return 'https://bat-talk.example.com';
    }

    // 开发环境 - 根据 currentEnvironment 判断，不依赖 kDebugMode
    // 这样 flutter run --profile 也能连测试服
    if (kIsWeb) {
      return 'http://localhost:8080';
    }
    if (!kIsWeb && Platform.isIOS) {
      return 'http://192.168.1.100:8080';
    }
    if (!kIsWeb && Platform.isAndroid) {
      return 'http://10.0.2.2:8080';
    }
    return 'http://localhost:8080';
  }

  // 获取环境名称（用于调试）
  static String get environmentName {
    switch (currentEnvironment) {
      case AppEnvironment.development:
        return '开发环境 (localhost)';
      case AppEnvironment.production:
        return '正式环境 (bat-talk.example.com)';
    }
  }

  // 判断是否为正式环境
  static bool get isProduction =>
      currentEnvironment == AppEnvironment.production;

  // API 配置 - 完整 API URL
  static String get apiUrl => '$baseUrl/api/v1';

  /// 将服务端返回的相对路径解析为完整 URL
  ///
  /// 支持处理:
  /// - 相对路径: "/uploads/messages/xxx.jpg" → "http://host:port/uploads/messages/xxx.jpg"
  /// - 旧的完整 URL (localhost): 自动替换为当前平台的 baseUrl
  /// - 已经是正确完整 URL: 原样返回
  static String resolveFileUrl(String url) {
    if (url.isEmpty) return url;

    // 已经是完整 URL
    if (url.startsWith('http://') || url.startsWith('https://')) {
      // 兼容旧数据：替换 localhost 或旧域名为当前平台的 baseUrl
      if (url.contains('localhost:8080') ||
          url.contains('127.0.0.1:8080') ||
          url.contains('192.168.')) {
        final path = Uri.parse(url).path;
        return '$baseUrl$path';
      }
      return url;
    }

    // 相对路径，拼接 baseUrl
    if (url.startsWith('/')) {
      return '$baseUrl$url';
    }

    return '$baseUrl/$url';
  }

  // WebSocket URL
  static String get wsUrl {
    final uri = Uri.parse(baseUrl);
    final scheme = uri.scheme == 'https' ? 'wss' : 'ws';
    return '$scheme://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}/ws';
  }

  static const Duration connectTimeout = Duration(seconds: 30);
  static const Duration receiveTimeout = Duration(seconds: 30);

  // Hive Box 名称
  static const String userBox = 'user';
  static const String settingsBox = 'settings';
  static const String messagesBox = 'messages';
  static const String conversationsBox = 'conversations';
  static const String keysBox = 'keys';
  static const String sessionsBox = 'sessions';

  // Signal Protocol / 设备标识配置
  static String? _cachedDeviceId;
  static const String _deviceIdStorageKey = 'device_id';
  static String get defaultDeviceId {
    if (_cachedDeviceId != null && _cachedDeviceId!.isNotEmpty) {
      return _cachedDeviceId!;
    }

    final fallback = 'device-${const Uuid().v4()}';
    const legacyDeviceId = 'default-device';

    try {
      if (Hive.isBoxOpen(settingsBox)) {
        final box = Hive.box(settingsBox);
        final existing = box.get(_deviceIdStorageKey) as String?;
        if (existing != null &&
            existing.isNotEmpty &&
            existing != legacyDeviceId) {
          _cachedDeviceId = existing;
          return existing;
        }

        _cachedDeviceId = fallback;
        unawaited(box.put(_deviceIdStorageKey, fallback));
        return _cachedDeviceId!;
      }
    } catch (_) {
      // Ignore and fallback to in-memory device id.
    }

    _cachedDeviceId = fallback;
    return _cachedDeviceId!;
  }
  static const int preKeyCount = 100; // 每次上传的 PreKey 数量
  static const int preKeyRefillThreshold = 20; // 低于此数量时补充
  static const Duration signedPreKeyRotationInterval = Duration(days: 30);

  // 消息配置
  static const int messagePageSize = 20;
  static const int conversationPageSize = 20;
  static const int maxMessageLength = 10000;

  // 文件上传配置
  static const int maxImageSize = 10 * 1024 * 1024; // 10MB
  static const int maxVideoSize = 100 * 1024 * 1024; // 100MB
  static const int maxFileSize = 50 * 1024 * 1024; // 50MB

  // 消息类型
  static const int messageTypeText = 1;
  static const int messageTypeImage = 2;
  static const int messageTypeVideo = 3;
  static const int messageTypeFile = 4;
  static const int messageTypeAudio = 5;

  // WebRTC / 语音通话配置
  static const int maxVoiceMessageDuration = 60; // 最长语音消息秒数
  static const int callRingTimeout = 30; // 来电振铃超时秒数

  /// ICE 服务器列表（用于 NAT 穿透）
  static const List<Map<String, dynamic>> iceServers = [
    {'urls': 'stun:stun.l.google.com:19302'},
    {'urls': 'stun:stun1.l.google.com:19302'},
    {'urls': 'stun:stun2.l.google.com:19302'},
  ];

  // App 信息
  static const String appName = 'Bat Talk';
  static const String appVersion = '1.0.0';
}
