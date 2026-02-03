class AppConfig {
  // API 配置
  static const String baseUrl = 'http://localhost:8080';
  static const String apiPrefix = '/api/v1';
  static const String wsUrl = 'ws://localhost:8080/api/v1/ws';

  // 本地存储 Box 名称
  static const String userBox = 'user';
  static const String settingsBox = 'settings';
  static const String messagesBox = 'messages';
  static const String keysBox = 'signal_keys';

  // 超时配置
  static const Duration connectTimeout = Duration(seconds: 30);
  static const Duration receiveTimeout = Duration(seconds: 30);

  // Signal Protocol 配置
  static const int preKeyPoolSize = 100; // PreKey 池大小
  static const int minPreKeyCount = 20;  // 最小 PreKey 数量（低于此值需补充）

  // 消息配置
  static const int messagesPageSize = 50;

  // 完整 API URL
  static String get apiUrl => baseUrl + apiPrefix;

  // WebSocket URL（带参数）
  static String getWsUrl(String token, String deviceId) {
    return '$wsUrl?token=$token&device_id=$deviceId';
  }
}
