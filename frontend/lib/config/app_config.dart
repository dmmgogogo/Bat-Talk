// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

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
  static const AppEnvironment currentEnvironment = AppEnvironment.production;

  // App 信息
  static const String appName = 'Bat Talk';
  static const String appVersion = '1.10.4+24';

  // 发版。全部写死，不采用服务器下发的值。
  // ⚠️ 下面的域名、公钥、TestFlight 链接和证书指纹都要换成你自己的
  /// 下载站，也是版本清单和安装包的来源。末尾不带斜杠。
  static const String releaseBaseUrl = 'https://chat.example.com';

  /// 版本清单的签名公钥：32 字节 Ed25519 公钥的 Base64。
  static const String releaseManifestPublicKey =
      'IbiwupCeJq6osTkip1b2fETs4Hd0RqKfyTm0c93zrjU=';

  /// 客户端接受的全部清单公钥，任一把验签通过即可。换钥时先发一版把新公钥加进来，
  /// 等旧版清零后再停用旧钥。
  static const List<String> releaseManifestPublicKeys = [
    releaseManifestPublicKey,
    // 备用公钥加在这里，它的种子要与主钥分开存放
  ];

  /// iOS 的 TestFlight 公开链接。
  static const String testFlightUrl =
      'https://testflight.apple.com/join/YOURCODE';

  /// 安卓签名证书的 SHA-256，发版脚本核对用，客户端不用。
  static const String androidSignerSha256 =
      '162341c1541f3143efba5d7e4ed4d2651251e61758aec577e5a4f63c272ff103';

  // 官方账号（帮助与反馈页展示，用户可一键发送好友请求）
  static const String officialAccountPrimary = 'official';
  static const String officialAccountBackup = 'official_backup';

  // API 配置 - 基础 URL（不含 /api/v1）
  static String get baseUrl {
    // 正式环境
    if (currentEnvironment == AppEnvironment.production) {
      return 'https://bat-talk.example.com';
    }

    // 开发环境 - 根据 currentEnvironment 判断，不依赖 kDebugMode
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
  /// - 已经是正确完整 URL、或地址畸形解析不了: 原样返回，不抛异常
  static String resolveFileUrl(String url) {
    if (url.isEmpty) return url;

    // 已经是完整 URL
    if (url.startsWith('http://') || url.startsWith('https://')) {
      // 兼容旧数据：替换 localhost 或旧域名为当前平台的 baseUrl
      if (url.contains('localhost:8080') ||
          url.contains('127.0.0.1:8080') ||
          url.contains('192.168.')) {
        final uri = Uri.tryParse(url);
        return uri == null ? url : '$baseUrl${uri.path}';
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

  static const Duration connectTimeout = Duration(seconds: 30); // 连接超时时间
  static const Duration receiveTimeout = Duration(seconds: 30); // 接收超时时间

  // Hive Box 名称
  static const String userBox = 'user'; // 用户信息
  static const String settingsBox = 'settings'; // 设置
  static const String messagesBox = 'messages'; // 消息
  static const String conversationsBox = 'conversations'; // 会话
  static const String keysBox = 'keys'; // 密钥
  static const String sessionsBox = 'sessions'; // 会话

  // Signal Protocol / 设备标识配置
  // 身份密钥相关接口固定用这个 device ID：同账号的设备共用一把身份钥。
  // 升级前登录的 token 也是它。本机真正的设备号见 DeviceIdentity.installId。
  static const String defaultDeviceId = 'default-device';
  static const int preKeyCount = 100; // 每次上传的 PreKey 数量
  static const int preKeyRefillThreshold = 20; // 低于此数量时补充
  static const Duration signedPreKeyRotationInterval = Duration(days: 30);

  // 消息配置
  static const int messagePageSize = 20; // 每页消息数量
  static const int conversationPageSize = 20; // 每页会话数量
  static const int maxMessageLength = 10000; // 最大消息长度

  // 文件上传配置
  static const int maxImageSize = 10 * 1024 * 1024; // 10MB
  static const int maxVideoSize = 100 * 1024 * 1024; // 100MB 最大视频大小
  static const int maxFileSize = 50 * 1024 * 1024; // 50MB 最大文件大小

  // 消息类型
  static const int messageTypeText = 1; // 文本消息
  static const int messageTypeImage = 2; // 图片消息
  static const int messageTypeVideo = 3; // 视频消息
  static const int messageTypeFile = 4; // 文件消息
  static const int messageTypeAudio = 5; // 语音消息
  static const int messageTypeSystem = 6; // 系统通知
  static const int messageTypeSticker = 7; // 贴纸（明文见 StickerCodec）
  static const int messageTypeCall = 10; // 通话记录

  // WebRTC / 语音通话配置
  static const int maxVoiceMessageDuration = 60; // 最长语音消息秒数
  static const int callRingTimeout = 45; // 来电振铃超时秒数

  // TURN 配置（建议生产必配，解决跨网络无声/单向语音）
  // 可通过 --dart-define 注入，不写死敏感信息:
  // --dart-define=TURN_URLS=turn:turn.yourdomain.com:3478,turns:turn.yourdomain.com:5349
  // --dart-define=TURN_USERNAME=your_user
  // --dart-define=TURN_CREDENTIAL=your_password
  static const String _turnUrls = String.fromEnvironment('TURN_URLS');
  static const String _turnUsername = String.fromEnvironment('TURN_USERNAME');
  static const String _turnCredential = String.fromEnvironment(
    'TURN_CREDENTIAL',
  );
  static const bool forceRelayOnly = bool.fromEnvironment(
    'TURN_FORCE_RELAY',
    defaultValue: false,
  );

  /// ICE 服务器列表（用于 NAT 穿透）
  static List<Map<String, dynamic>> get iceServers {
    final servers = <Map<String, dynamic>>[
      {'urls': 'stun:stun.l.google.com:19302'},
      {'urls': 'stun:stun1.l.google.com:19302'},
      {'urls': 'stun:stun2.l.google.com:19302'},
    ];

    final turnList = _turnUrls
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (turnList.isNotEmpty &&
        _turnUsername.isNotEmpty &&
        _turnCredential.isNotEmpty) {
      servers.add({
        'urls': turnList,
        'username': _turnUsername,
        'credential': _turnCredential,
      });
    }

    return servers;
  }
}
