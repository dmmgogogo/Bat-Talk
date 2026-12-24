// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpStatus, WebSocketException;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../config/app_config.dart';
import '../platform/desktop_caps.dart';
import 'api_service.dart';
import 'device_identity.dart';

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

  /// 同账号的其他设备有新数据，去拉一次。metadata 只有 kind 和 id，不带内容。
  static const String selfSync = 'self_sync';

  /// 本设备已被移除，服务器随后断开连接。由 AuthService 处理。
  static const String deviceRemoved = 'device_removed';

  // WebRTC 通话信令
  static const String callOffer = 'call_offer';
  static const String callAnswer = 'call_answer';
  static const String callIce = 'call_ice';
  static const String callSas = 'call_sas';
  static const String callHangup = 'call_hangup';
  static const String callRinging = 'call_ringing';
  static const String callBusy = 'call_busy';
  static const String callReject = 'call_reject';

  /// 来电已在其他设备处理或已超时，metadata.reason 为 answered、rejected 或 timeout。
  static const String callHandledElsewhere = 'call_handled_elsewhere';

  /// 以上通话信令的类型都以此开头
  static const String callPrefix = 'call_';
}

/// 写日志用：握手失败的异常文本里带完整的连接地址，去掉其中的 token。
String redactUrlToken(Object? value) =>
    '$value'.replaceAll(RegExp(r'token=[^&\s#]+'), 'token=***');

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
  bool _connecting = false;
  // 连接代次：每次 connect()/disconnect() 自增，用于识别一次 connect() 的两个 await
  // 间隙（token 续期、握手 ready）期间是否已被 disconnect()/新的 connect() 作废。
  int _connectGen = 0;
  // 曾经成功连上过：用于区分"首次连接"和"断线后重连成功"（后者才通知补拉）
  bool _hasConnectedBefore = false;
  int _reconnectAttempts = 0;
  // 最近一次收到 pong（或连接成功初始化）的时间，用于检测 TCP 半开
  DateTime? _lastPongAt;

  /// 心跳周期（生产默认 30s）。@visibleForTesting 允许测试缩短以驱动定时器。
  @visibleForTesting
  Duration pingInterval = const Duration(seconds: 30);

  /// 指数退避的上限（生产默认 60s）。
  @visibleForTesting
  Duration maxReconnectDelay = const Duration(seconds: 60);

  /// 当前时间来源。@visibleForTesting 允许测试注入假时钟（配合 fake_async）。
  @visibleForTesting
  DateTime Function() nowProvider = DateTime.now;

  /// WebSocket channel 工厂。@visibleForTesting 允许测试注入假 channel。
  @visibleForTesting
  WebSocketChannel Function(Uri uri) channelFactory = defaultChannelFactory;

  /// 测试里由 test/flutter_test_config.dart 换成只许连本机的：WebSocket 不走
  /// HttpOverrides，漏换 [channelFactory] 的用例会连到线上。
  @visibleForTesting
  static WebSocketChannel Function(Uri uri) defaultChannelFactory =
      WebSocketChannel.connect;

  /// 每次连接前先等它完成，由 AuthService 设置（给升级前的 token 换设备号）。
  Future<void> Function()? beforeConnect;

  /// 握手时服务器不认这个 token（HTTP 401）或不让连（403，如要先改密码、账号被封禁）时
  /// 调用，由 AuthService 设置。改密码、被移除之后
  /// 一直重连不上，又不一定有别的请求，不处理的话界面会停在已登录的样子。
  void Function(String token)? onUnauthorized;

  /// 最近分发过的消息推送，按插入顺序淘汰最旧的。只在一次连接内有效：
  /// 重连和切换账号都会经过 [connect]，在那里清空。
  final _seenPushes = <Object>{};

  @visibleForTesting
  static const int maxSeenPushes = 1000;

  // 消息流
  final _messageController = StreamController<WsMessage>.broadcast();
  Stream<WsMessage> get messageStream => _messageController.stream;

  // 断线后重连成功的通知流（首次连接不触发）
  final _reconnectedController = StreamController<void>.broadcast();

  /// 断线后重连成功时触发（首次连接不触发），供各页面补拉断线期间漏掉的消息。
  Stream<void> get onReconnected => _reconnectedController.stream;

  // 每次连接成功（含首次连接）的通知流
  final _connectedController = StreamController<void>.broadcast();

  /// 每次连接成功时触发（首次连接与断线重连都触发）。
  /// 好友上下线只推变化：连上之前发生的变化收不到，要在连上之后按服务端快照对齐一次。
  Stream<void> get onConnected => _connectedController.stream;

  /// 是否已连接
  bool get isConnected => _isConnected;

  /// 最近一次计算出的重连退避时长（仅用于测试断言）。
  @visibleForTesting
  Duration? get lastReconnectDelay => _lastReconnectDelay;
  Duration? _lastReconnectDelay;

  /// 当前重连尝试次数（仅用于测试断言）。
  @visibleForTesting
  int get reconnectAttempts => _reconnectAttempts;

  /// 当前正在查看的聊天联系人 ID（用于判断是否增加未读数）
  /// 如果用户正在与某人聊天，新消息不应增加未读数
  int? activeContactId;

  /// 当前正在查看的会话 ID（用于判断该会话的本地缓存该由谁清理）
  int? activeConversationId;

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
    // 并发守卫：已连接或正在连接中都直接返回，避免重入造成多重 channel/监听器。
    if (_isConnected || _connecting) return;
    _connecting = true;
    // 记录本次连接代次。两个 await 间隙内若发生 disconnect()（如 401 自动登出、手动登出）
    // 或新的 connect()，代次会变化，本次连接必须放弃，绝不能把已关掉的重连开关重新打开。
    final gen = ++_connectGen;
    try {
      final prepare = beforeConnect;
      if (prepare != null) {
        await prepare();
        if (gen != _connectGen) {
          _logger.i('WebSocket: 连接前的准备期间已被取消，放弃本次连接');
          return;
        }
      }

      String token = AuthSession.token;
      if (token.isEmpty) {
        _logger.w('WebSocket: 未登录，跳过连接');
        return;
      }
      if (!AuthSession.isAuthorized) {
        _logger.i('WebSocket: 设备待授权，跳过连接');
        return;
      }
      if (AuthSession.mustChangePassword) {
        _logger.i('WebSocket: 要先修改密码，跳过连接');
        return;
      }

      // WebSocket 不经过 ApiService 拦截器，连接前主动续期一次，避免过期 token 重连死循环。
      await _refreshAccessTokenIfNeeded(token);
      // 续期期间被 disconnect()/新 connect() 作废：此时尚未创建本次 channel，直接放弃。
      if (gen != _connectGen) {
        _logger.i('WebSocket: 续期期间连接已被取消，放弃本次连接');
        return;
      }
      // 续期期间 token 可能被别处换掉（改密码），以保存的为准
      token = AuthSession.token;

      // 设备号由服务器从 token 里取。call=1 表示这台设备能接电话
      final url =
          '$_wsUrl?token=$token&call=${DesktopCaps.calls ? 1 : 0}';

      _logger.i('WebSocket: 正在连接 $_wsUrl');
      _logger.i('当前环境: ${AppConfig.environmentName}');
      _logger.i('BaseURL: ${AppConfig.baseUrl}');

      final channel = channelFactory(Uri.parse(url));
      _channel = channel;

      // 监听消息（保存订阅；先取消上一次连接遗留的订阅，避免重连时监听器叠加）
      _streamSub?.cancel();
      _seenPushes.clear();
      final sub = channel.stream.listen(
        _onMessage,
        onError: _onError,
        onDone: _onDone,
      );
      _streamSub = sub;

      // WebSocketChannel.connect 是惰性的：拨号失败不抛同步异常，只会让 ready 失败 /
      // stream onError。必须等握手完成后才置 isConnected，否则失败瞬间会误判为已连接。
      try {
        // 网络刚断时握手会一直卡着，等系统超时要一分多钟，期间谁都连不了
        await channel.ready.timeout(handshakeTimeout);
      } catch (e) {
        _logger.e('WebSocket: 握手失败 - $_wsUrl', error: redactUrlToken(e));
        if (!identical(_channel, channel)) {
          // 等的时候已经断开或换了连接，只收拾自己的
          unawaited(sub.cancel());
          unawaited(channel.sink.close());
          return;
        }
        _teardownChannel();
        _scheduleReconnect();
        if (gen == _connectGen &&
            e is WebSocketException &&
            const {HttpStatus.unauthorized, HttpStatus.forbidden}
                .contains(e.httpStatusCode)) {
          onUnauthorized?.call(token);
        }
        return;
      }

      // 握手期间被 disconnect()/新 connect() 作废：ready 成功也必须放弃，否则会重新打开
      // _shouldReconnect、留下脏 _isConnected 与空转 ping timer。只清理本次创建的 channel：
      // 若 _channel 已被新一轮 connect 替换，则不能动共享状态，只关掉自己这个 channel。
      if (gen != _connectGen) {
        _logger.i('WebSocket: 握手期间连接已被取消，放弃本次连接');
        if (identical(_channel, channel)) {
          _teardownChannel();
        } else {
          sub.cancel();
          channel.sink.close();
        }
        return;
      }

      _isConnected = true;
      _reconnectAttempts = 0;
      _shouldReconnect = true;
      _lastPongAt = nowProvider();
      _startPingTimer();

      // 首次连接不通知；只有"曾断开后重新连上"才触发补拉。
      final isReconnect = _hasConnectedBefore;
      _hasConnectedBefore = true;
      if (isReconnect && !_reconnectedController.isClosed) {
        _reconnectedController.add(null);
      }
      if (!_connectedController.isClosed) {
        _connectedController.add(null);
      }

      _logger.i('WebSocket: 连接成功');
    } catch (e) {
      _logger.e('WebSocket: 连接失败', error: redactUrlToken(e));
      _scheduleReconnect();
    } finally {
      // 已被作废时，标志属于新一轮连接
      if (gen == _connectGen) _connecting = false;
    }
  }

  /// 回到前台时调用：没连着就立刻连；以为连着的，发一次心跳确认，[timeout] 内没有回应
  /// 就当连接已经断了，马上重连。
  ///
  /// 应用在后台时系统会掐断连接，本机不一定收到通知，[isConnected] 仍是 true。只等定时心跳的话
  /// 最多要一分多钟才发现，这期间的来电不会响。
  Future<void> ensureAlive({Duration timeout = const Duration(seconds: 2)}) async {
    if (!_isConnected) return connect();
    final channel = _channel;
    final reply = _probe ??= Completer<void>();
    _sendPing();
    final alive = await reply.future
        .then((_) => true)
        .timeout(timeout, onTimeout: () => false);
    if (identical(_probe, reply)) _probe = null;
    // 等的时候已经断开或换了连接，由那边处理
    if (alive || !_isConnected || !identical(channel, _channel)) return;
    _logger.w('WebSocket: 回到前台后心跳没有回应，立刻重连');
    _teardownChannel();
    _reconnectTimer?.cancel();
    _reconnectAttempts = 0;
    await connect();
  }

  /// 要紧的内容发出去之前调用：确认连接真的通，断了就重连并等它连上。[timeout] 内连不上返回 false。
  ///
  /// 刚从 Wi-Fi 换到流量时，旧连接已经断了，[isConnected] 却还是 true，这时发出去的内容会直接丢掉。
  Future<bool> waitUntilReady(
      {Duration timeout = const Duration(seconds: 10)}) async {
    // 先订阅再检查，免得正好在中间连上
    final connected = Completer<void>();
    final sub = onConnected.listen((_) {
      if (!connected.isCompleted) connected.complete();
    });
    try {
      await (() async {
        await ensureAlive();
        if (!_isConnected) await connected.future;
      })()
          .timeout(timeout);
      return _isConnected;
    } on TimeoutException {
      return _isConnected;
    } finally {
      unawaited(sub.cancel());
    }
  }

  /// 握手最多等多久。
  static const Duration handshakeTimeout = Duration(seconds: 8);

  /// 等着确认连接还活着，收到心跳回应就完成。
  Completer<void>? _probe;

  void _sendPing() => _send(WsMessage(
        type: WsMessageType.ping,
        timestamp: nowProvider().millisecondsSinceEpoch ~/ 1000,
      ));

  /// 断开 WebSocket
  void disconnect() {
    _shouldReconnect = false;
    _connecting = false;
    // 代次自增：正在进行中的 connect() 在其 await 间隙后会检测到代次变化并放弃，
    // 不会把 _shouldReconnect 重新打开或置脏 _isConnected。
    _connectGen++;
    // 显式断开视为一次干净的会话结束：下次 connect 当作首次连接，不误触发补拉。
    _hasConnectedBefore = false;
    _seenPushes.clear();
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
    if (!DesktopCaps.calls) return;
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
          // 心跳响应：刷新 pong 时间戳，用于半开连接检测
          _lastPongAt = nowProvider();
          _probe?.complete();
          _probe = null;
          break;
        case WsMessageType.ack:
          _logger.d('WebSocket: 消息确认 ${msg.messageKey} -> ${msg.status}');
          break;
        case WsMessageType.error:
          _logger.e('WebSocket: 服务器错误 ${msg.error}');
          break;
        default:
          // 不支持通话的平台忽略通话信令，也不回应：由同账号的手机处理
          if (!DesktopCaps.calls &&
              msg.type.startsWith(WsMessageType.callPrefix)) {
            break;
          }
          // 重放的在这里丢弃，不能等到各页面：每个页面都要收到第一条
          if (_isRepeatedPush(msg)) {
            _logger.w('WebSocket: 丢弃重复的推送 ${msg.messageKey}');
            break;
          }
          // 其他消息推送到流
          _messageController.add(msg);
      }
    } catch (e) {
      _logger.e('WebSocket: 解析消息失败', error: e);
    }
  }

  /// 同一个（发送者，群或私聊，message_key）已经分发过。没有 message_key 的不判断。
  bool _isRepeatedPush(WsMessage msg) {
    final key = msg.messageKey;
    if (key == null || key.isEmpty) return false;
    final Object? groupId;
    switch (msg.type) {
      case WsMessageType.message:
        groupId = null;
      case WsMessageType.groupMessage:
        // 与页面的解析方式一致：数字和字符串都可能
        groupId = int.tryParse('${msg.metadata?['group_id']}');
      default:
        return false;
    }
    if (!_seenPushes.add((msg.type, msg.fromUserId, groupId, key))) return true;
    if (_seenPushes.length > maxSeenPushes) {
      _seenPushes.remove(_seenPushes.first);
    }
    return false;
  }

  void _onError(dynamic error) {
    _logger.e('WebSocket: 连接错误', error: redactUrlToken(error));
    // 握手阶段（尚未 isConnected）的 error/done 由 connect() 的 ready 分支统一处理，
    // 这里提前返回，避免与 ready-catch 双路径叠加导致一次失败把重连计数 +2。
    if (!_isConnected) return;
    _isConnected = false;
    _scheduleReconnect();
  }

  void _onDone() {
    _logger.w('WebSocket: 连接已关闭');
    if (!_isConnected) return;
    _isConnected = false;
    _scheduleReconnect();
  }

  void _startPingTimer() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(pingInterval, (_) {
      if (!_isConnected) return;

      // 半开连接检测：TCP 半开时 stream 不会 onDone/onError，isConnected 恒 true、
      // 消息静默丢失。若距上次 pong 超过 2 个 ping 周期 + 5s 宽限，判定连接已死，主动重连。
      final last = _lastPongAt;
      final threshold = pingInterval * 2 + const Duration(seconds: 5);
      if (last != null && nowProvider().difference(last) > threshold) {
        _logger.w('WebSocket: pong 超时，判定半开连接，主动重连');
        _teardownChannel();
        _scheduleReconnect();
        return;
      }

      _sendPing();
    });
  }

  void _scheduleReconnect() {
    if (!_shouldReconnect) return;

    _reconnectTimer?.cancel();
    // 指数退避 1,2,4,... 封顶 maxReconnectDelay，无限重试（不再硬停止）。
    // shift 上限 30 防止位移溢出。
    final capSeconds = maxReconnectDelay.inSeconds;
    final shift = _reconnectAttempts.clamp(0, 30);
    final delay = Duration(seconds: (1 << shift).clamp(1, capSeconds));
    _lastReconnectDelay = delay;
    _reconnectAttempts++;

    _logger.i('WebSocket: ${delay.inSeconds}s 后重连 (第 $_reconnectAttempts 次)');
    _reconnectTimer = Timer(delay, connect);
  }

  /// 拆除当前 channel（不停止重连定时器），用于握手失败 / 半开连接后的重连准备。
  void _teardownChannel() {
    _pingTimer?.cancel();
    _streamSub?.cancel();
    _streamSub = null;
    _channel?.sink.close();
    _channel = null;
    _isConnected = false;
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
    _reconnectedController.close();
    _connectedController.close();
  }

  /// 测试专用：将单例内部状态复位到初始值（不关闭广播控制器，以便跨测试复用）。
  @visibleForTesting
  void resetForTest() {
    _pingTimer?.cancel();
    _reconnectTimer?.cancel();
    _streamSub?.cancel();
    _streamSub = null;
    _channel = null;
    _isConnected = false;
    _shouldReconnect = true;
    _connecting = false;
    _connectGen = 0;
    _hasConnectedBefore = false;
    _reconnectAttempts = 0;
    _lastPongAt = null;
    _lastReconnectDelay = null;
    _seenPushes.clear();
    pingInterval = const Duration(seconds: 30);
    maxReconnectDelay = const Duration(seconds: 60);
    nowProvider = DateTime.now;
    channelFactory = defaultChannelFactory;
  }

  Future<void> _refreshAccessTokenIfNeeded(String token) async {
    if (!_isTokenExpiringSoon(token)) return;

    final box = Hive.box(AppConfig.userBox);
    final refreshToken = box.get('refresh_token');
    if (refreshToken == null || refreshToken.toString().isEmpty) {
      _logger.w('WebSocket: access token 即将过期，但 refresh_token 缺失');
      return;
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
        _logger.w('WebSocket: access token 续期失败');
        // 离线期间被移除。退出登录会同步作废本次连接
        if (resp.data is Map &&
            !ApiService.handleAccountBanned(
                resp.data, refreshToken.toString())) {
          ApiService.handleDeviceRemoved(
              resp.data['code'], refreshToken.toString());
        }
        return;
      }

      final data = resp.data['data'];
      if (data is! Map || data['token'] == null) {
        _logger.w('WebSocket: access token 续期响应缺少 token');
        return;
      }

      final saved = await AuthSession.saveRefreshed(
        usedRefreshToken: refreshToken.toString(),
        token: data['token'].toString(),
        expiresIn: data['expires_in'],
      );
      _logger.i(saved
          ? 'WebSocket: access token 续期成功'
          : 'WebSocket: 续期期间登录态已更换，丢弃续期结果');
    } catch (e) {
      _logger.w('WebSocket: access token 续期异常: $e');
      if (e is DioException) {
        ApiService.handleAccountBanned(
            e.response?.data, refreshToken.toString());
      }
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
