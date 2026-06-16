import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../config/app_config.dart';

/// WebSocket 消息类型（与后端一致）
class WsMessageType {
  static const String message = 'message';
  static const String typing = 'typing';
  static const String read = 'read';
  static const String delivery = 'delivery';
  static const String ack = 'ack';
  static const String ping = 'ping';
  static const String pong = 'pong';
  static const String error = 'error';
  static const String online = 'online';
  static const String offline = 'offline';
  static const String friendRequest = 'friend_request';
  static const String friendAccepted = 'friend_accepted';
  static const String friendRejected = 'friend_rejected';
  static const String groupMessage = 'group_message';
  static const String groupMemberJoined = 'group_member_joined';
  static const String groupMemberRemoved = 'group_member_removed';
  static const String groupKeyDistributed = 'group_key_distributed';
  static const String groupDissolved = 'group_dissolved';
  static const String messageDeleted = 'message_deleted';
  static const String conversationCleared = 'conversation_cleared';
  static const String messageBlocked = 'message_blocked';

  // WebRTC 通话信令
  static const String callOffer = 'call_offer';
  static const String callAnswer = 'call_answer';
  static const String callIce = 'call_ice';
  static const String callHangup = 'call_hangup';
  static const String callRinging = 'call_ringing';
  static const String callBusy = 'call_busy';
  static const String callReject = 'call_reject';
}

/// WebSocket 消息结构（与后端一致）
class WsMessage {
  final String type;
  final int? toUserId;
  final String? toDeviceId;
  final int? fromUserId;
  final String? ciphertext;
  final String? messageKey;
  final bool? isPreKey;
  final int? chatMessageType; // 聊天消息类型: 1=文本 2=图片 3=视频 4=文件 5=音频
  final int timestamp;
  final String? status;
  final String? error;
  final Map<String, dynamic>? metadata; // 附加元数据

  WsMessage({
    required this.type,
    this.toUserId,
    this.toDeviceId,
    this.fromUserId,
    this.ciphertext,
    this.messageKey,
    this.isPreKey,
    this.chatMessageType,
    required this.timestamp,
    this.status,
    this.error,
    this.metadata,
  });

  factory WsMessage.fromJson(Map<String, dynamic> json) {
    return WsMessage(
      type: json['type'] ?? '',
      toUserId: json['to_user_id'],
      toDeviceId: json['to_device_id'],
      fromUserId: json['from_user_id'],
      ciphertext: json['ciphertext'],
      messageKey: json['message_key'],
      isPreKey: json['is_prekey'],
      chatMessageType: json['chat_message_type'],
      timestamp: json['timestamp'] ?? 0,
      status: json['status'],
      error: json['error'],
      metadata: json['metadata'] as Map<String, dynamic>?,
    );
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{'type': type, 'timestamp': timestamp};
    if (toUserId != null) map['to_user_id'] = toUserId;
    if (toDeviceId != null) map['to_device_id'] = toDeviceId;
    if (ciphertext != null) map['ciphertext'] = ciphertext;
    if (messageKey != null) map['message_key'] = messageKey;
    if (isPreKey != null) map['is_prekey'] = isPreKey;
    if (chatMessageType != null) map['chat_message_type'] = chatMessageType;
    if (metadata != null) map['metadata'] = metadata;
    return map;
  }
}

/// WebSocket 服务 - 实时消息通信
class WebSocketService {
  final Logger _logger = createLogger();

  static final WebSocketService _instance = WebSocketService._internal();
  factory WebSocketService() => _instance;
  WebSocketService._internal();

  WebSocketChannel? _channel;
  StreamSubscription? _streamSub;
  Timer? _pingTimer;
  Timer? _reconnectTimer;
  bool _isConnected = false;
  bool _shouldReconnect = true;
  int _reconnectAttempts = 0;
  static const int _maxReconnectAttempts = 10;
  static const Duration _pingInterval = Duration(seconds: 30);

  // 消息流
  final _messageController = StreamController<WsMessage>.broadcast();
  Stream<WsMessage> get messageStream => _messageController.stream;

  /// 是否已连接
  bool get isConnected => _isConnected;

  /// 当前正在查看的聊天联系人 ID（用于判断是否增加未读数）
  /// 如果用户正在与某人聊天，新消息不应增加未读数
  int? activeContactId;

  /// 当前正在查看的群组 ID（用于判断是否应增加未读数）
  int? activeGroupId;

  /// 获取 WebSocket URL
  String get _wsUrl {
    // 使用 AppConfig 的 wsUrl，然后添加 /api/v1/ws/connect 路径
    final baseWsUrl = AppConfig.wsUrl;
    // AppConfig.wsUrl 返回的是 ws://host/ws 或 wss://host/ws
    // 我们需要 ws://host/api/v1/ws/connect
    return baseWsUrl.replaceFirst('/ws', '/api/v1/ws/connect');
  }

  /// 连接 WebSocket
  Future<void> connect() async {
    if (_isConnected) return;

    final box = Hive.box(AppConfig.userBox);
    final cachedToken = box.get('token');
    if (cachedToken == null || cachedToken.toString().isEmpty) {
      _logger.w('WebSocket: 未登录，跳过连接');
      return;
    }
    String token = cachedToken.toString();

    // WebSocket 不经过 ApiService 拦截器，连接前主动续期一次，避免过期 token 重连死循环。
    final refreshed = await _refreshAccessTokenIfNeeded(token);
    if (refreshed != null && refreshed.isNotEmpty) {
      token = refreshed;
    }

    const deviceId = AppConfig.defaultDeviceId;
    final url = '$_wsUrl?token=$token&device_id=$deviceId';

    try {
      _logger.i('WebSocket: 正在连接 $url');
      _logger.i('当前环境: ${AppConfig.environmentName}');
      _logger.i('BaseURL: ${AppConfig.baseUrl}');

      _channel = WebSocketChannel.connect(Uri.parse(url));

      // 监听消息（保存订阅；先取消上一次连接遗留的订阅，避免重连时监听器叠加）
      _streamSub?.cancel();
      _streamSub = _channel!.stream.listen(
        _onMessage,
        onError: _onError,
        onDone: _onDone,
      );

      _isConnected = true;
      _reconnectAttempts = 0;
      _shouldReconnect = true;
      _startPingTimer();

      _logger.i('WebSocket: 连接成功');
    } catch (e) {
      _logger.e('WebSocket: 连接失败 - $url', error: e);
      _scheduleReconnect();
    }
  }

  /// 断开 WebSocket
  void disconnect() {
    _shouldReconnect = false;
    _cleanup();
    _logger.i('WebSocket: 已断开');
  }

  /// 发送消息
  void sendMessage({
    required int toUserId,
    required String ciphertext,
    required String messageKey,
    String? toDeviceId,
    bool isPreKey = false,
  }) {
    final msg = WsMessage(
      type: WsMessageType.message,
      toUserId: toUserId,
      toDeviceId: toDeviceId ?? AppConfig.defaultDeviceId,
      ciphertext: ciphertext,
      messageKey: messageKey,
      isPreKey: isPreKey,
      timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );

    _send(msg);
  }

  /// 发送正在输入状态
  void sendTyping(int toUserId) {
    final msg = WsMessage(
      type: WsMessageType.typing,
      toUserId: toUserId,
      timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    _send(msg);
  }

  /// 发送通话信令
  void sendCallSignal({
    required String type,
    required int toUserId,
    String? ciphertext,
    Map<String, dynamic>? metadata,
  }) {
    final msg = WsMessage(
      type: type,
      toUserId: toUserId,
      ciphertext: ciphertext,
      metadata: metadata,
      timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    _send(msg);
  }

  /// 发送已读回执
  void sendReadReceipt(int toUserId, String messageKey) {
    final msg = WsMessage(
      type: WsMessageType.read,
      toUserId: toUserId,
      messageKey: messageKey,
      timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    _send(msg);
  }

  // ============= 内部方法 =============

  void _send(WsMessage msg) {
    if (!_isConnected || _channel == null) {
      _logger.w('WebSocket: 未连接，无法发送');
      return;
    }

    try {
      _channel!.sink.add(jsonEncode(msg.toJson()));
    } catch (e) {
      _logger.e('WebSocket: 发送失败', error: e);
    }
  }

  void _onMessage(dynamic data) {
    try {
      final json = jsonDecode(data as String) as Map<String, dynamic>;
      final msg = WsMessage.fromJson(json);

      switch (msg.type) {
        case WsMessageType.pong:
          // 心跳响应，忽略
          break;
        case WsMessageType.ack:
          _logger.d('WebSocket: 消息确认 ${msg.messageKey} -> ${msg.status}');
          break;
        case WsMessageType.error:
          _logger.e('WebSocket: 服务器错误 ${msg.error}');
          break;
        default:
          // 其他消息推送到流
          _messageController.add(msg);
      }
    } catch (e) {
      _logger.e('WebSocket: 解析消息失败', error: e);
    }
  }

  void _onError(dynamic error) {
    _logger.e('WebSocket: 连接错误', error: error);
    _isConnected = false;
    _scheduleReconnect();
  }

  void _onDone() {
    _logger.w('WebSocket: 连接已关闭');
    _isConnected = false;
    _scheduleReconnect();
  }

  void _startPingTimer() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(_pingInterval, (_) {
      if (_isConnected) {
        _send(WsMessage(
          type: WsMessageType.ping,
          timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        ));
      }
    });
  }

  void _scheduleReconnect() {
    if (!_shouldReconnect) return;
    if (_reconnectAttempts >= _maxReconnectAttempts) {
      _logger.w('WebSocket: 达到最大重连次数 $_maxReconnectAttempts，停止重连');
      return;
    }

    _reconnectTimer?.cancel();
    final delay = Duration(seconds: (1 << _reconnectAttempts).clamp(1, 30));
    _reconnectAttempts++;

    _logger.i('WebSocket: ${delay.inSeconds}s 后重连 (第 $_reconnectAttempts 次)');
    _reconnectTimer = Timer(delay, connect);
  }

  void _cleanup() {
    _pingTimer?.cancel();
    _reconnectTimer?.cancel();
    _streamSub?.cancel();
    _streamSub = null;
    _channel?.sink.close();
    _channel = null;
    _isConnected = false;
  }

  /// 释放资源
  void dispose() {
    disconnect();
    _messageController.close();
  }

  Future<String?> _refreshAccessTokenIfNeeded(String token) async {
    if (!_isTokenExpiringSoon(token)) return null;

    final box = Hive.box(AppConfig.userBox);
    final refreshToken = box.get('refresh_token');
    if (refreshToken == null || refreshToken.toString().isEmpty) {
      _logger.w('WebSocket: access token 即将过期，但 refresh_token 缺失');
      return null;
    }

    try {
      final dio = Dio(BaseOptions(
        baseUrl: AppConfig.apiUrl,
        connectTimeout: AppConfig.connectTimeout,
        receiveTimeout: AppConfig.receiveTimeout,
        headers: {'Content-Type': 'application/json'},
      ));
      final resp = await dio.post(
        '/auth/refresh-token',
        data: {'refresh_token': refreshToken},
      );
      if (resp.data is! Map || resp.data['code'] != 200) {
        _logger.w('WebSocket: access token 续期失败: ${resp.data}');
        return null;
      }

      final data = resp.data['data'];
      if (data is! Map || data['token'] == null) {
        _logger.w('WebSocket: access token 续期响应异常: ${resp.data}');
        return null;
      }

      final newToken = data['token'].toString();
      await box.put('token', newToken);
      if (data['expires_in'] != null) {
        await box.put('expires_in', data['expires_in']);
      }
      _logger.i('WebSocket: access token 续期成功');
      return newToken;
    } catch (e) {
      _logger.w('WebSocket: access token 续期异常: $e');
      return null;
    }
  }

  bool _isTokenExpiringSoon(String token, {int aheadSeconds = 60}) {
    try {
      final parts = token.split('.');
      if (parts.length < 2) return true;
      final payloadPart = parts[1];
      final normalized = base64Url.normalize(payloadPart);
      final payload = jsonDecode(utf8.decode(base64Url.decode(normalized)));
      if (payload is! Map || payload['exp'] == null) return true;
      final exp = (payload['exp'] is int)
          ? payload['exp'] as int
          : int.tryParse(payload['exp'].toString());
      if (exp == null) return true;
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      return (now + aheadSeconds) >= exp;
    } catch (_) {
      return true;
    }
  }
}
