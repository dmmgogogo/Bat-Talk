import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:audio_session/audio_session.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import 'api_service.dart';
import 'call_diagnostics_service.dart';
import 'signal_protocol_service.dart';
import 'websocket_service.dart';

/// 通话状态
enum CallState {
  idle, // 空闲
  outgoing, // 发起中（等待对方接听）
  incoming, // 来电中（等待用户接听）
  ringing, // 对方已振铃
  connected, // 通话中
  ended, // 已结束
}

/// 通话结束原因
enum CallEndReason {
  hangup, // 正常挂断
  rejected, // 对方拒接
  busy, // 对方忙线
  timeout, // 超时未接
  error, // 错误
  offline, // 对方离线
}

/// 通话状态变化事件
class CallStateEvent {
  final CallState state;
  final int? remoteUserId;
  final CallEndReason? endReason;
  final int? durationSeconds;
  final bool? wasConnected;
  final bool? isOutgoing;

  CallStateEvent({
    required this.state,
    this.remoteUserId,
    this.endReason,
    this.durationSeconds,
    this.wasConnected,
    this.isOutgoing,
  });
}

/// WebRTC 语音通话服务
class CallService {
  final Logger _logger = createLogger();
  static final CallService _instance = CallService._internal();
  factory CallService() => _instance;
  CallService._internal();

  final WebSocketService _wsService = WebSocketService();
  final ApiService _apiService = ApiService();
  final CallDiagnosticsService _diagService = CallDiagnosticsService();
  final Random _random = Random();

  // WebRTC
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  final List<RTCIceCandidate> _pendingRemoteCandidates = [];

  // 通话状态
  CallState _state = CallState.idle;
  int? _remoteUserId;
  bool _isMuted = false;
  bool _isSpeakerOn = false;
  Timer? _ringTimer;
  Timer? _disconnectTimer;
  DateTime? _callStartTime;
  DateTime? _callInitTime;
  DateTime? _iceGatheringStartedAt;
  DateTime? _iceCheckingStartedAt;
  String? _callId;
  bool _wasConnected = false;
  bool _audioSessionActive = false;
  bool? _lastAppliedSpeakerState;
  final Map<String, int> _localCandidateTypeCounts = {};
  final Map<String, int> _remoteCandidateTypeCounts = {};
  bool _isOutgoing = false;

  // 流控制器
  final _stateController = StreamController<CallStateEvent>.broadcast();
  final _remoteStreamController = StreamController<MediaStream?>.broadcast();

  /// 通话状态流
  Stream<CallStateEvent> get stateStream => _stateController.stream;

  /// 远程媒体流
  Stream<MediaStream?> get remoteStreamStream => _remoteStreamController.stream;

  /// 当前通话状态
  CallState get state => _state;

  /// 是否静音
  bool get isMuted => _isMuted;

  /// 是否外放
  bool get isSpeakerOn => _isSpeakerOn;

  /// 通话时长（秒）
  int get callDuration {
    if (_callStartTime == null) return 0;
    return DateTime.now().difference(_callStartTime!).inSeconds;
  }

  /// 远程用户 ID
  int? get remoteUserId => _remoteUserId;

  StreamSubscription<WsMessage>? _wsSub;

  /// 初始化（监听 WebSocket 通话信令）
  void initialize() {
    _wsSub?.cancel();
    _wsSub = _wsService.messageStream.listen(_handleWsMessage);
    _logger.i('CallService 已初始化');
  }

  /// 判断一条通话信令该不该处理。服务端对通话信令是纯转发，
  /// 不校验的话任何人发一条 call_hangup / call_busy / call_reject 都能结束别人正在进行的通话。
  ///
  /// 来电 offer 和非通话消息不归这里管（offer 由 [_handleIncomingCall] 自己判断）。
  /// 其余通话信令必须属于当前这通通话：
  /// - 带发送方的：发送方必须是当前通话的对端；
  /// - 不带发送方的：只可能是服务端自己发的忙线 / 振铃，其它类型一律丢弃；
  /// - 信令和本地都带 call_id 时两者必须相等。
  ///   客户端回的忙线、服务端发的信令、旧版客户端的信令都可能不带 call_id，缺一侧时不比。
  static bool shouldHandleCallSignal({
    required String type,
    required int? fromUserId,
    required int? remoteUserId,
    required String? signalCallId,
    required String? currentCallId,
  }) {
    if (!type.startsWith('call_') || type == WsMessageType.callOffer) {
      return true;
    }

    if (fromUserId == null) {
      if (type != WsMessageType.callBusy && type != WsMessageType.callRinging) {
        return false;
      }
    } else if (fromUserId != remoteUserId) {
      return false;
    }

    final theirs = (signalCallId ?? '').trim();
    final mine = (currentCallId ?? '').trim();
    if (theirs.isNotEmpty && mine.isNotEmpty && theirs != mine) return false;

    return true;
  }

  /// 处理 WebSocket 中的通话信令
  void _handleWsMessage(WsMessage msg) {
    if (!shouldHandleCallSignal(
      type: msg.type,
      fromUserId: msg.fromUserId,
      remoteUserId: _remoteUserId,
      signalCallId: msg.metadata?['call_id']?.toString(),
      currentCallId: _callId,
    )) {
      // 挂断后对端还在路上的 ICE 候选属于正常现象，只记调试日志
      final note =
          '[Call] 忽略不属于当前通话的信令: type=${msg.type}, from=${msg.fromUserId}';
      if (msg.type == WsMessageType.callIce) {
        _logger.d(note);
      } else {
        _logger.w(note);
      }
      return;
    }

    switch (msg.type) {
      case WsMessageType.callOffer:
        _handleIncomingCall(msg);
        break;
      case WsMessageType.callAnswer:
        _handleCallAnswer(msg);
        break;
      case WsMessageType.callIce:
        _handleIceCandidate(msg);
        break;
      case WsMessageType.callHangup:
        _handleRemoteHangup(msg);
        break;
      case WsMessageType.callRinging:
        _handleRinging(msg);
        break;
      case WsMessageType.callBusy:
        _handleBusy(msg);
        break;
      case WsMessageType.callReject:
        _handleRejected(msg);
        break;
    }
  }

  // ============= 发起通话 =============

  /// 发起语音通话
  Future<void> makeCall(int recipientUserId) async {
    if (_state != CallState.idle) {
      _logger.w('当前正在通话中');
      return;
    }
    // 通话信令不走加密入口，身份钥只读时要在这里单独拦
    SignalProtocolService().ensureIdentityWritable();

    final callId = _newCallId();
    try {
      _callId = callId;
      _callInitTime = DateTime.now();
      _remoteUserId = recipientUserId;
      _isOutgoing = true;
      _isSpeakerOn = true;
      _wasConnected = false;
      _localCandidateTypeCounts.clear();
      _remoteCandidateTypeCounts.clear();
      _diagService.startCallSession(
        callId: _callId!,
        direction: 'outgoing',
        remoteUserId: recipientUserId,
      );
      _setState(CallState.outgoing);

      // 1. 创建 PeerConnection
      await _createPeerConnection();
      await _configureCallAudioSession();

      // 2. 获取本地音频流
      _localStream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': false,
      });

      // 3. 添加音频轨道到 PeerConnection
      _localStream!.getAudioTracks().forEach((track) {
        track.enabled = true;
        _peerConnection!.addTrack(track, _localStream!);
        _logger.i(
            '[Call] local track added: id=${track.id}, enabled=${track.enabled}');
      });

      // 4. 创建 Offer
      final offer = await _peerConnection!.createOffer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': false,
      });
      await _peerConnection!.setLocalDescription(offer);

      // 上面几步都是异步的（取 TURN 凭证、建连接、开麦克风）。期间用户点了挂断的话，
      // _endCall 执行时这些资源还不存在，没被释放；这里再发 offer，对方会对着一通已取消的电话响铃。
      if (_callId != callId) {
        _logger.i('[Call] 准备期间通话已结束，不再发起呼叫');
        if (_state == CallState.idle) _releaseOrphanedSetup();
        return;
      }

      // 5. 通过 WebSocket 发送 Offer
      _wsService.sendCallSignal(
        type: WsMessageType.callOffer,
        toUserId: recipientUserId,
        ciphertext: jsonEncode({
          'sdp': offer.sdp,
          'type': offer.type,
        }),
        metadata: {
          'call_id': _callId,
        },
      );
      _recordDiag(
        event: 'offer_sent',
        stage: 'signaling',
        important: true,
      );

      // 6. 启动超时计时器
      _startRingTimer();

      _logger.i('发起通话: to=$recipientUserId');
    } catch (e) {
      _logger.e('发起通话失败', error: e);
      _endCall(CallEndReason.error);
    }
  }

  // ============= 接听来电 =============

  /// 处理来电
  void _handleIncomingCall(WsMessage msg) {
    // 来电必须有发送方：没有的话后面回振铃、拒接都无从发起，状态会卡在来电中
    if (msg.fromUserId == null) {
      _logger.w('[Call] 忽略没有发送方的来电');
      return;
    }

    if (_state != CallState.idle) {
      // 忙线
      _wsService.sendCallSignal(
        type: WsMessageType.callBusy,
        toUserId: msg.fromUserId!,
      );
      return;
    }

    _callId = (msg.metadata?['call_id'] ?? '').toString().trim();
    if (_callId == null || _callId!.isEmpty) {
      _callId = _newCallId();
    }
    _callInitTime = DateTime.now();
    _remoteUserId = msg.fromUserId;
    _isOutgoing = false;
    _wasConnected = false;
    _localCandidateTypeCounts.clear();
    _remoteCandidateTypeCounts.clear();
    _diagService.startCallSession(
      callId: _callId!,
      direction: 'incoming',
      remoteUserId: msg.fromUserId,
    );
    _setState(CallState.incoming);

    // 保存 Offer 到 metadata
    _pendingOffer = msg.ciphertext;

    // 通知对方振铃
    _wsService.sendCallSignal(
      type: WsMessageType.callRinging,
      toUserId: msg.fromUserId!,
      metadata: {'call_id': _callId},
    );
    _recordDiag(
        event: 'incoming_offer_received', stage: 'signaling', important: true);

    // 超时自动挂断
    _startRingTimer();

    _logger.i('收到来电: from=${msg.fromUserId}');
  }

  String? _pendingOffer;

  /// 接听通话
  Future<void> answerCall() async {
    if (_state != CallState.incoming || _pendingOffer == null) return;

    try {
      _ringTimer?.cancel();
      _isSpeakerOn = true;

      // 1. 创建 PeerConnection
      await _createPeerConnection();
      await _configureCallAudioSession();

      // 2. 获取本地音频流
      _localStream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': false,
      });

      _localStream!.getAudioTracks().forEach((track) {
        track.enabled = true;
        _peerConnection!.addTrack(track, _localStream!);
        _logger.i(
            '[Call] local track added: id=${track.id}, enabled=${track.enabled}');
      });

      // 3. 设置远程 Offer
      final offerData = jsonDecode(_pendingOffer!) as Map<String, dynamic>;
      final offer = RTCSessionDescription(
        offerData['sdp'] as String,
        offerData['type'] as String,
      );
      await _peerConnection!.setRemoteDescription(offer);
      await _flushPendingIceCandidates();

      // 4. 创建 Answer
      final answer = await _peerConnection!.createAnswer({
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': false,
      });
      await _peerConnection!.setLocalDescription(answer);

      // 5. 发送 Answer
      _wsService.sendCallSignal(
        type: WsMessageType.callAnswer,
        toUserId: _remoteUserId!,
        ciphertext: jsonEncode({
          'sdp': answer.sdp,
          'type': answer.type,
        }),
        metadata: {'call_id': _callId},
      );
      _recordDiag(event: 'answer_sent', stage: 'signaling', important: true);

      await _onCallConnected();
      _pendingOffer = null;

      _logger.i('已接听通话');
    } catch (e) {
      _logger.e('接听通话失败', error: e);
      _endCall(CallEndReason.error);
    }
  }

  /// 拒接来电
  void rejectCall() {
    if (_state != CallState.incoming) return;

    _wsService.sendCallSignal(
      type: WsMessageType.callReject,
      toUserId: _remoteUserId!,
      metadata: {'call_id': _callId},
    );

    _endCall(CallEndReason.rejected);
    _logger.i('已拒接通话');
  }

  // ============= 通话控制 =============

  /// 挂断通话
  void hangup() {
    if (_remoteUserId != null) {
      _wsService.sendCallSignal(
        type: WsMessageType.callHangup,
        toUserId: _remoteUserId!,
        metadata: {'call_id': _callId},
      );
    }
    _endCall(CallEndReason.hangup);
  }

  /// 切换静音
  void toggleMute() {
    _isMuted = !_isMuted;
    _localStream?.getAudioTracks().forEach((track) {
      track.enabled = !_isMuted;
    });
    _logger.i('静音: $_isMuted');
  }

  /// 切换扬声器
  void toggleSpeaker() {
    _isSpeakerOn = !_isSpeakerOn;
    _applyAudioRoute();
    _logger.i('扬声器: $_isSpeakerOn');
  }

  // ============= 信令处理 =============

  void _handleCallAnswer(WsMessage msg) async {
    // outgoing（还没振铃）或 ringing（对方已振铃）都可以接收 answer
    if (_state != CallState.outgoing && _state != CallState.ringing) return;

    try {
      _ringTimer?.cancel();

      final answerData = jsonDecode(msg.ciphertext!) as Map<String, dynamic>;
      final answer = RTCSessionDescription(
        answerData['sdp'] as String,
        answerData['type'] as String,
      );

      await _peerConnection!.setRemoteDescription(answer);
      await _flushPendingIceCandidates();
      _recordDiag(
          event: 'answer_received', stage: 'signaling', important: true);

      await _onCallConnected();

      _logger.i('对方已接听');
    } catch (e) {
      _logger.e('处理 Answer 失败', error: e);
      _endCall(CallEndReason.error);
    }
  }

  void _handleIceCandidate(WsMessage msg) async {
    if (msg.ciphertext == null) return;

    try {
      final iceData = jsonDecode(msg.ciphertext!) as Map<String, dynamic>;
      final sdpMLineIndexRaw = iceData['sdpMLineIndex'];
      final candidateStr = iceData['candidate'] as String;
      final candidate = RTCIceCandidate(
        candidateStr,
        iceData['sdpMid'] as String?,
        sdpMLineIndexRaw is num ? sdpMLineIndexRaw.toInt() : null,
      );

      final typeMatch = RegExp(r'typ (\w+)').firstMatch(candidateStr);
      final candidateType = typeMatch?.group(1) ?? 'unknown';
      _remoteCandidateTypeCounts[candidateType] =
          (_remoteCandidateTypeCounts[candidateType] ?? 0) + 1;
      _logger.i('[ICE] 收到远程候选: type=$candidateType, candidate=$candidateStr');

      // PeerConnection 还未创建（被叫方来电振铃阶段），先缓存
      if (_peerConnection == null) {
        _pendingRemoteCandidates.add(candidate);
        _logger.d(
            '[Call] ICE candidate queued (PC not created yet), queue=${_pendingRemoteCandidates.length}');
        return;
      }

      final remoteDesc = await _peerConnection!.getRemoteDescription();
      if (remoteDesc == null) {
        _pendingRemoteCandidates.add(candidate);
        _logger.d(
            '[Call] ICE candidate queued (remote desc not ready), queue=${_pendingRemoteCandidates.length}');
        return;
      }

      await _peerConnection!.addCandidate(candidate);
    } catch (e) {
      _logger.e('添加 ICE 候选失败', error: e);
      _recordDiag(
        event: 'remote_candidate_add_failed',
        stage: 'ice_checking',
        important: true,
        payload: {'error': e.toString()},
      );
    }
  }

  Future<void> _flushPendingIceCandidates() async {
    if (_peerConnection == null || _pendingRemoteCandidates.isEmpty) return;

    final remoteDesc = await _peerConnection!.getRemoteDescription();
    if (remoteDesc == null) return;

    final pending = List<RTCIceCandidate>.from(_pendingRemoteCandidates);
    _pendingRemoteCandidates.clear();

    for (final candidate in pending) {
      try {
        await _peerConnection!.addCandidate(candidate);
      } catch (e) {
        _logger.w('[Call] flush ICE candidate failed: $e');
      }
    }
    _logger.d('[Call] flushed ${pending.length} queued ICE candidates');
  }

  void _handleRemoteHangup(WsMessage msg) {
    if (_state == CallState.idle) {
      _logger.d('[Call] 收到远端挂断但本地已是 idle，忽略重复事件');
      return;
    }
    _recordDiag(
      event: 'remote_hangup_received',
      stage: 'signaling',
      important: true,
    );
    _endCall(CallEndReason.hangup);
    _logger.i('对方已挂断');
  }

  void _handleRinging(WsMessage msg) {
    if (_state == CallState.outgoing) {
      _setState(CallState.ringing);
      _recordDiag(event: 'remote_ringing', stage: 'signaling');
      _logger.i('对方振铃中...');
    }
  }

  void _handleBusy(WsMessage msg) {
    // 忙线是对"我发出的呼叫"的答复，只在呼出、对方振铃阶段有效；
    // 接通之后再到的忙线（比如上一通残留的暂存来电超时）不能把通话结束掉。
    if (_state != CallState.outgoing && _state != CallState.ringing) return;

    final reason = msg.metadata?['reason'];
    _recordDiag(
      event: 'remote_busy_or_offline',
      stage: 'signaling',
      important: true,
      payload: {'reason': reason},
    );
    if (reason == 'offline') {
      _endCall(CallEndReason.offline);
    } else {
      _endCall(CallEndReason.busy);
    }
    _logger.i('对方忙线/离线');
  }

  void _handleRejected(WsMessage msg) {
    // 同 _handleBusy：拒接只在呼出、对方振铃阶段有效
    if (_state != CallState.outgoing && _state != CallState.ringing) return;

    _recordDiag(
      event: 'remote_rejected',
      stage: 'signaling',
      important: true,
    );
    _endCall(CallEndReason.rejected);
    _logger.i('对方拒接');
  }

  // ============= 内部方法 =============

  Future<void> _createPeerConnection() async {
    _recordDiag(event: 'pc_create_start', stage: 'call_setup');
    final resolvedIceServers = await _resolveIceServers();
    final config = {
      'iceServers': resolvedIceServers,
      'sdpSemantics': 'unified-plan',
      if (AppConfig.forceRelayOnly) 'iceTransportPolicy': 'relay',
    };

    _peerConnection = await createPeerConnection(config);
    _recordDiag(
      event: 'pc_created',
      stage: 'call_setup',
      payload: {
        'ice_server_count': resolvedIceServers.length,
        'force_relay_only': AppConfig.forceRelayOnly,
      },
    );
    _logger.i('WebRTC ICE servers: $resolvedIceServers');
    _logger.i('[Call] force relay only: ${AppConfig.forceRelayOnly}');

    // 监听 ICE 候选
    _peerConnection!.onIceCandidate = (RTCIceCandidate candidate) {
      final c = candidate.candidate ?? '';
      // 提取候选类型用于诊断（host / srflx / relay）
      final typeMatch = RegExp(r'typ (\w+)').firstMatch(c);
      final candidateType = typeMatch?.group(1) ?? 'unknown';
      _localCandidateTypeCounts[candidateType] =
          (_localCandidateTypeCounts[candidateType] ?? 0) + 1;
      _logger.i('[ICE] 本地候选: type=$candidateType, candidate=$c');

      if (_remoteUserId != null) {
        _wsService.sendCallSignal(
          type: WsMessageType.callIce,
          toUserId: _remoteUserId!,
          ciphertext: jsonEncode({
            'candidate': candidate.candidate,
            'sdpMid': candidate.sdpMid,
            'sdpMLineIndex': candidate.sdpMLineIndex,
          }),
          metadata: {'call_id': _callId},
        );
      }
    };

    // ICE 收集完毕
    _peerConnection!.onIceGatheringState = (RTCIceGatheringState state) {
      _logger.i('[ICE] gathering 状态: $state');
      final stateStr = state.toString();
      if (stateStr.contains('Gathering')) {
        _iceGatheringStartedAt ??= DateTime.now();
      }
      if (stateStr.contains('Complete')) {
        _recordDiag(
          event: 'ice_gathering_complete',
          stage: 'ice_gathering',
          payload: {
            'gathering_ms': _elapsedMs(_iceGatheringStartedAt),
            'local_candidate_types':
                Map<String, int>.from(_localCandidateTypeCounts),
          },
        );
      }
    };

    // 监听远程媒体流
    _peerConnection!.onTrack = (RTCTrackEvent event) {
      if (event.streams.isNotEmpty) {
        _remoteStream = event.streams[0];
        for (final t in _remoteStream!.getAudioTracks()) {
          t.enabled = true;
          _logger.i(
              '[Call] remote track received: id=${t.id}, enabled=${t.enabled}');
        }
        _remoteStreamController.add(_remoteStream);
        _logger.i('收到远程音频流');
      }
    };

    // 监听连接状态
    _peerConnection!.onConnectionState = (RTCPeerConnectionState state) {
      _logger.i('PeerConnection 状态: $state');
      _recordDiag(
        event: 'pc_state',
        stage: 'transport',
        payload: {'state': state.toString()},
      );
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _disconnectTimer?.cancel();
        _disconnectTimer = null;
        return;
      }

      if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        // 已建立通话后，disconnected 在移动网络切换时非常常见，不直接挂断
        if (_state == CallState.connected) {
          _logger.w('[Call] 连接状态变为 disconnected，等待 ICE 自恢复');
          return;
        }

        _disconnectTimer?.cancel();
        _disconnectTimer = Timer(const Duration(seconds: 20), () {
          if (_state == CallState.connected ||
              _state == CallState.ringing ||
              _state == CallState.outgoing) {
            _logger.w('[Call] 连接长时间处于 disconnected，结束通话');
            _endCall(CallEndReason.error);
          }
        });
        return;
      }

      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        // 已建立通话后 failed 也可能被后续 ICE 重协商拉回，先不自动挂断
        if (_state == CallState.connected) {
          _logger.w('[Call] 连接状态 failed（已接通），保持通话态等待恢复');
          return;
        }

        // 未接通阶段 failed 视为真正失败
        _disconnectTimer?.cancel();
        _disconnectTimer = Timer(const Duration(seconds: 5), () {
          if (_state == CallState.connected ||
              _state == CallState.ringing ||
              _state == CallState.outgoing) {
            _logger.w('[Call] 连接状态 failed 持续，结束通话');
            _endCall(CallEndReason.error);
          }
        });
      }
    };

    _peerConnection!.onIceConnectionState = (RTCIceConnectionState state) {
      _logger.i('ICE 连接状态: $state');
      final stateStr = state.toString();
      if (stateStr.contains('Checking')) {
        _iceCheckingStartedAt ??= DateTime.now();
      }
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        _logger.i('[Call] ICE 已连通');
        _logSelectedCandidatePair();
        _recordDiag(
          event: 'ice_connected',
          stage: 'ice_checking',
          payload: {
            'checking_ms': _elapsedMs(_iceCheckingStartedAt),
            'remote_candidate_types':
                Map<String, int>.from(_remoteCandidateTypeCounts),
          },
        );
      }
      if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _logger.e('[Call] ICE 连接失败！TURN 服务器可能不可达');
        _recordDiag(
          event: 'ice_failed',
          stage: 'ice_checking',
          important: true,
          payload: {
            'checking_ms': _elapsedMs(_iceCheckingStartedAt),
            'remote_candidate_types':
                Map<String, int>.from(_remoteCandidateTypeCounts),
          },
        );
      }
    };
  }

  Future<void> _logSelectedCandidatePair() async {
    try {
      final pc = _peerConnection;
      if (pc == null) return;
      final stats = await pc.getStats();
      final candidateByID = <String, Map<String, dynamic>>{};
      Map<String, dynamic>? selectedPair;
      for (final report in stats) {
        final values = report.values;
        if (values['type'] == 'candidate-pair' &&
            values['state'] == 'succeeded') {
          selectedPair ??= {
            'local_candidate_id': values['localCandidateId'],
            'remote_candidate_id': values['remoteCandidateId'],
            'nominated': values['nominated'],
          };
          _logger.i('[ICE] 选中的候选对: local=${values['localCandidateId']}, '
              'remote=${values['remoteCandidateId']}, '
              'nominated=${values['nominated']}');
        }
        if (values['type'] == 'local-candidate' ||
            values['type'] == 'remote-candidate') {
          final id = (values['id'] ?? '').toString();
          if (id.isNotEmpty) {
            candidateByID[id] = {
              'type': values['type'],
              'candidate_type': values['candidateType'],
              'protocol': values['protocol'],
              'address': values['address'],
              'port': values['port'],
            };
          }
          _logger.i('[ICE] ${values['type']}: id=${values['id']}, '
              'candidateType=${values['candidateType']}, '
              'protocol=${values['protocol']}, '
              'address=${values['address']}:${values['port']}');
        }
      }
      if (selectedPair != null) {
        final localID = (selectedPair['local_candidate_id'] ?? '').toString();
        final remoteID = (selectedPair['remote_candidate_id'] ?? '').toString();
        if (candidateByID.containsKey(localID)) {
          selectedPair['local_candidate'] = candidateByID[localID];
        }
        if (candidateByID.containsKey(remoteID)) {
          selectedPair['remote_candidate'] = candidateByID[remoteID];
        }
        _recordDiag(
          event: 'selected_candidate_pair',
          stage: 'ice_checking',
          payload: selectedPair,
        );
      }
    } catch (e) {
      _logger.w('[ICE] 获取候选对信息失败: $e');
      _recordDiag(
        event: 'selected_candidate_pair_failed',
        stage: 'ice_checking',
        payload: {'error': e.toString()},
      );
    }
  }

  Future<void> _configureCallAudioSession({bool force = false}) async {
    if (_audioSessionActive && !force) return;
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.speech());
      await session.setActive(true);
      _audioSessionActive = true;
      _logger.i('[Call] iOS/Android 音频会话已切换为通话模式');
    } catch (e) {
      _logger.w('[Call] 配置音频会话失败: $e');
    }
  }

  Future<void> _applyAudioRoute({bool force = false}) async {
    if (!force && _lastAppliedSpeakerState == _isSpeakerOn) return;
    try {
      await Helper.setSpeakerphoneOn(_isSpeakerOn);
      _lastAppliedSpeakerState = _isSpeakerOn;
      _logger.i('[Call] audio route speaker=$_isSpeakerOn');
    } catch (e) {
      _logger.w('[Call] 设置音频路由失败: $e');
    }
  }

  Future<void> _onCallConnected() async {
    // 兜底取消振铃超时，避免已接通后被旧计时器误挂断
    _ringTimer?.cancel();
    _disconnectTimer?.cancel();
    _disconnectTimer = null;

    _setState(CallState.connected);
    _callStartTime = DateTime.now();
    _wasConnected = true;
    _recordDiag(
      event: 'call_connected',
      stage: 'call_connected',
      important: true,
      payload: {
        'setup_ms': _elapsedMs(_callInitTime),
      },
    );
    // 接通后再强制切一次通话音频会话，避免铃声播放器覆盖会话模式
    await _configureCallAudioSession();
    await _applyAudioRoute();
  }

  Future<List<Map<String, dynamic>>> _resolveIceServers() async {
    final start = DateTime.now();
    try {
      final response = await _apiService.get('/call/turn-credentials');
      if (response.data is Map && response.data['code'] == 200) {
        final data = response.data['data'];
        if (data is Map && data['ice_servers'] is List) {
          final servers = (data['ice_servers'] as List)
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
          if (servers.isNotEmpty) {
            _logger.i('[Call] 使用服务端下发 ICE: mode=${data['mode']}');
            _recordDiag(
              event: 'turn_credentials_loaded',
              stage: 'turn_credentials',
              payload: {
                'mode': data['mode'],
                'server_count': servers.length,
                'elapsed_ms': DateTime.now().difference(start).inMilliseconds,
              },
            );
            return servers;
          }
        }
      }
    } catch (e) {
      _logger.w('[Call] 获取临时 TURN 凭证失败，回退本地配置: $e');
      _recordDiag(
        event: 'turn_credentials_failed',
        stage: 'turn_credentials',
        important: true,
        payload: {
          'error': e.toString(),
          'elapsed_ms': DateTime.now().difference(start).inMilliseconds,
        },
      );
    }

    _recordDiag(
      event: 'turn_credentials_fallback',
      stage: 'turn_credentials',
      important: true,
      payload: {
        'fallback_server_count': AppConfig.iceServers.length,
        'elapsed_ms': DateTime.now().difference(start).inMilliseconds,
      },
    );
    return AppConfig.iceServers;
  }

  /// 释放"通话已结束之后才建出来"的连接和麦克风，不改状态、不发事件。
  /// 只在本端空闲时调用：如果用户已经又拨出了一通新的，这些字段可能属于新通话，不能动。
  void _releaseOrphanedSetup() {
    _peerConnection?.close();
    _peerConnection = null;
    _localStream?.getTracks().forEach((track) => track.stop());
    _localStream?.dispose();
    _localStream = null;
    _pendingRemoteCandidates.clear();
    _deactivateAudioSession();
  }

  void _setState(CallState newState) {
    _state = newState;
    _stateController.add(CallStateEvent(
      state: newState,
      remoteUserId: _remoteUserId,
    ));
  }

  void _startRingTimer() {
    _ringTimer?.cancel();
    _ringTimer = Timer(
      const Duration(seconds: AppConfig.callRingTimeout),
      () {
        if (_state == CallState.outgoing || _state == CallState.ringing) {
          hangup();
          _endCall(CallEndReason.timeout);
        } else if (_state == CallState.incoming) {
          rejectCall();
        }
      },
    );
  }

  void _endCall(CallEndReason reason) {
    final hadActiveCall = _state != CallState.idle ||
        _peerConnection != null ||
        _localStream != null ||
        _remoteUserId != null;
    if (!hadActiveCall) {
      _logger.d('[Call] _endCall ignored, no active call context');
      return;
    }

    _ringTimer?.cancel();
    _disconnectTimer?.cancel();
    _disconnectTimer = null;

    // 关闭 PeerConnection
    _peerConnection?.close();
    _peerConnection = null;

    // 停止本地媒体流
    _localStream?.getTracks().forEach((track) => track.stop());
    _localStream?.dispose();
    _localStream = null;

    // 清理远程流
    _remoteStream = null;
    _remoteStreamController.add(null);

    _pendingOffer = null;
    _pendingRemoteCandidates.clear();

    final prevState = _state;
    final hadConnected = _wasConnected;
    final setupMs = _elapsedMs(_callInitTime);
    final connectedSeconds = callDuration;
    final outgoing = _isOutgoing;

    _callStartTime = null;
    _isMuted = false;
    _isSpeakerOn = false;
    _lastAppliedSpeakerState = null;
    _state = CallState.idle;
    _stateController.add(CallStateEvent(
      state: CallState.ended,
      remoteUserId: _remoteUserId,
      endReason: reason,
      durationSeconds: connectedSeconds,
      wasConnected: hadConnected,
      isOutgoing: outgoing,
    ));

    _remoteUserId = null;
    _deactivateAudioSession();

    final callId = _callId;
    final failed = reason == CallEndReason.error ||
        reason == CallEndReason.timeout ||
        !hadConnected;
    if (callId != null && callId.isNotEmpty) {
      if (failed) {
        _diagService.markCallFailed(callId, reason: reason.name);
      }
      _diagService.endCallSession(
        callId: callId,
        result: failed ? 'failed' : 'success',
        summary: {
          'reason': reason.name,
          'prev_state': prevState.name,
          'had_connected': hadConnected,
          'setup_ms': setupMs,
          'connected_seconds': connectedSeconds,
          'local_candidate_types':
              Map<String, int>.from(_localCandidateTypeCounts),
          'remote_candidate_types':
              Map<String, int>.from(_remoteCandidateTypeCounts),
        },
      );
    }

    _callId = null;
    _callInitTime = null;
    _iceGatheringStartedAt = null;
    _iceCheckingStartedAt = null;
    _wasConnected = false;
    _isOutgoing = false;
    _localCandidateTypeCounts.clear();
    _remoteCandidateTypeCounts.clear();

    _logger.i('通话结束: reason=$reason, prevState=$prevState');
  }

  Future<void> _deactivateAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.setActive(false);
      _audioSessionActive = false;
    } catch (_) {
      _audioSessionActive = false;
    }
  }

  /// 供 UI 在停止回铃/来电铃声后主动再次确保通话音频会话
  Future<void> ensureInCallAudioReady() async {
    if (_state != CallState.connected) return;
    await _configureCallAudioSession(force: true);
    await _applyAudioRoute(force: true);
  }

  /// 释放资源
  void dispose() {
    _wsSub?.cancel();
    hangup();
    unawaited(_diagService.flushNow());
    _stateController.close();
    _remoteStreamController.close();
  }

  String _newCallId() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final nonce = _random.nextInt(1 << 30);
    return '$now-$nonce';
  }

  int _elapsedMs(DateTime? startAt) {
    if (startAt == null) return 0;
    return DateTime.now().difference(startAt).inMilliseconds;
  }

  void _recordDiag({
    required String event,
    required String stage,
    bool important = false,
    Map<String, dynamic>? payload,
  }) {
    final callId = _callId;
    if (callId == null || callId.isEmpty) return;
    _diagService.record(
      callId: callId,
      event: event,
      stage: stage,
      important: important,
      payload: payload,
    );
  }
}
