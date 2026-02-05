import 'dart:io';
import 'package:flutter/foundation.dart';

/// 应用配置
class AppConfig {
  // API 配置
  static String get apiUrl {
    if (kDebugMode) {
      // Web 平台必须先判断，避免访问 Platform.xxx
      if (kIsWeb) {
        return 'http://localhost:8080/api/v1';
      }
      // iOS 模拟器无法访问 localhost，需要使用本机 IP
      if (Platform.isIOS) {
        return 'http://192.168.64.1:8080/api/v1';
      }
      // Android 模拟器使用 10.0.2.2 代表宿主机的 localhost
      if (Platform.isAndroid) {
        return 'http://10.0.2.2:8080/api/v1';
      }
      // 其他平台使用 localhost
      return 'http://localhost:8080/api/v1';
    }
    return 'https://api.securechat.com/api/v1';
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

  // Signal Protocol 配置
  static const String defaultDeviceId = 'default-device';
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

  // App 信息
  static const String appName = 'Secure Chat';
  static const String appVersion = '1.0.0';
}
