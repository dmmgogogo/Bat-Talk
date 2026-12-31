// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import 'api_service.dart';
import 'audio_service.dart';
import 'call_control.dart';
import 'call_diagnostics_service.dart';
import 'call_media.dart';
import 'call_signaling.dart';
import 'call_video_stats.dart';
import 'contact_key_service.dart';
import 'e2ee/call_signal_codec.dart';
import 'e2ee/e2ee_exceptions.dart';
import 'e2ee/e2ee_flags.dart';
import 'signal_protocol_service.dart';
import 'system_call_alert.dart';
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

/// 通话没能接通、或被中止时要给用户看的具体原因。
/// 不放进 [CallEndReason]：它的 name 会写进通话记录消息，旧版本不认识新值。
enum CallNotice {
  contactKeyChanged, // 对方公钥有未确认的变更
  contactKeyUnreadable, // 对方公钥记录损坏或不可用
  identityReadOnly, // 本机身份只读
  clockSkew, // 双方系统时间相差太多
  peerUpgradeRequired, // 对方版本太旧
  selfUpgradeRequired, // 本机版本太旧
  securityCheckFailed, // 承诺不符、DTLS 指纹不合规等
  answeredElsewhere, // 来电已在本账号的另一台设备上接听
  microphoneDenied, // 没有麦克风权限
}

/// 出错结束时更具体的原因，见 [CallStateEvent.failure]。
/// 不写进通话记录；[CallEndReason] 和 [CallNotice] 不变，不认识它的界面照旧提示。
enum CallFailure {
  /// 打开麦克风一直没有结果，多半是权限框没有处理。同时带
  /// [CallNotice.microphoneDenied]。
  microphoneTimeout,

  /// 建立连接的某一步一直没有返回。
  setupTimeout,

  /// 接通后断线超过 [kCallReconnectTimeout] 没有恢复。
  networkLost,
}

/// 真正拨出、接通之前的准备，见 [CallService.preparation]。
enum CallPreparation {
  none,

  /// 正在建立连接、打开麦克风，对方还不知道这通电话（或还不知道已经接听）。
  preparing,

  /// 电脑上麦克风权限还没决定，系统弹窗正等着用户。
  awaitingMicrophone,
}

/// 通话中关于视频的提示，见 [CallService.videoNotice]。通话不受影响。
enum CallVideoNotice {
  /// 拨视频时没有摄像头权限，已改拨语音。
  cameraDenied,

  /// 拨视频时没有摄像头或打不开，已改拨语音。
  cameraFailed,

  /// 拨的是视频，已响铃的设备都没有声明支持视频，可能要变成语音。
  /// 有一台声明支持就会消失。只是提示，服务器能让它出现，不影响通话。
  peerMayNotSupport,

  /// 拨的是视频，对方接听了但版本不支持，已转为语音。
  peerUnsupported,

  /// 进后台或关窗口时自动关了摄像头，回来不自动打开。
  cameraClosedOnHide,

  /// 关了摄像头，但系统没有确认停下来，指示灯可能还亮着。对方已经看不到画面。
  cameraStopFailed,
}

/// 静音和外放的真实状态，见 [CallService.audioState]。
@immutable
class CallAudioState {
  final bool muted;

  /// 电脑没有听筒和外放之分，不用看。
  final bool speakerOn;

  const CallAudioState({this.muted = false, this.speakerOn = false});

  @override
  bool operator ==(Object other) =>
      other is CallAudioState &&
      other.muted == muted &&
      other.speakerOn == speakerOn;

  @override
  int get hashCode => Object.hash(muted, speakerOn);
}

/// 建立连接的每一步最多等多久。Mac 上麦克风权限没有决定时，原生调用可能很久不返回。
const Duration kCallNegotiationTimeout = Duration(seconds: 20);

/// 接通后多久媒体还没有连通过就结束通话。
const Duration kCallMediaConnectTimeout = Duration(seconds: 45);

/// 挂断时长连接断着，最多等多久补发。
const Duration kCallHangupResendTimeout = Duration(seconds: 20);

/// 接通后连续断线多久就结束通话。期间恢复则重新算。
const Duration kCallReconnectTimeout = Duration(seconds: 30);

class _CallTimeout implements Exception {
  final CallFailure failure;
  const _CallTimeout(this.failure);

  @override
  String toString() => '通话准备超时: ${failure.name}';
}

/// 自动回绝来电时 `call_reject` 的 metadata.reason。服务器只看有没有：
/// 没有就当成用户手动拒接，会让这个账号的所有设备停止响铃。
abstract final class CallRejectReason {
  static const clockSkew = 'clock_skew';
  static const upgradeRequired = 'upgrade_required';
  static const contactKeyChanged = 'contact_key_changed';
  static const contactKeyUnreadable = 'contact_key_unreadable';
  static const securityCheckFailed = 'security_check_failed';
  static const timeout = 'timeout';

  /// 麦克风等本机故障，接不起来。
  static const deviceError = 'device_error';
}

/// 没有响铃就被拒绝的来电。
class RefusedCall {
  final int fromUserId;
  final CallNotice notice;

  /// 刚为这个人提示过，不用再提示；系统来电界面照样要收掉。
  final bool repeated;

  const RefusedCall(this.fromUserId, this.notice, {this.repeated = false});
}

/// 通话状态变化事件
class CallStateEvent {
  final CallState state;

  /// 属于哪一通。
  final String? callId;
  final int? remoteUserId;
  final CallEndReason? endReason;
  final int? durationSeconds;
  final bool? wasConnected;
  final bool? isOutgoing;
  final CallNotice? notice;
  final CallFailure? failure;

  /// 只在结束时有意义：通话记录要不要写成视频通话。
  final bool isVideoCall;

  /// 结束之前对方响过铃。
  final bool peerRang;

  /// 只在 [CallState.ringing] 时有意义：对方没有设备在线，服务器在等推送唤醒，还没有真的响。
  /// 有设备响铃后会再发一次为 false 的。
  final bool peerMayBeOffline;

  CallStateEvent({
    required this.state,
    this.callId,
    this.remoteUserId,
    this.endReason,
    this.durationSeconds,
    this.wasConnected,
    this.isOutgoing,
    this.notice,
    this.failure,
    this.isVideoCall = false,
    this.peerRang = false,
    this.peerMayBeOffline = false,
  });

  /// 结束后主叫要不要发通话记录。对方没响过铃就取消或出错的（没有麦克风权限等）不发，
  /// 对方并不知道有这通电话；没人接、离线、忙线、拒接的照发。
  bool get leavesRecord =>
      isOutgoing == true &&
      (peerRang ||
          wasConnected == true ||
          const {
            CallEndReason.timeout,
            CallEndReason.offline,
            CallEndReason.busy,
            CallEndReason.rejected,
          }.contains(endReason));
}

/// 通话结束的原因，换成系统通话界面用的。
SystemCallEndReason systemEndReason(CallEndReason? reason,
    {CallNotice? notice, CallFailure? failure}) {
  if (notice == CallNotice.answeredElsewhere) {
    return SystemCallEndReason.answeredElsewhere;
  }
  if (failure != null || notice != null) return SystemCallEndReason.failed;
  return switch (reason) {
    CallEndReason.timeout => SystemCallEndReason.unanswered,
    CallEndReason.rejected => SystemCallEndReason.declined,
    CallEndReason.error => SystemCallEndReason.failed,
    _ => SystemCallEndReason.remoteEnded,
  };
}

/// WebRTC 通话服务。视频部分在 [CallMediaController]，这里只接线。
class CallService {
  final Logger _logger = createLogger();
  static final CallService _instance = CallService._internal();
  factory CallService() => _instance;
  CallService._internal() : this.withDependencies();

  /// 测试里换掉网络、WebRTC 和版本开关。正式代码用 [CallService.new]。
  @visibleForTesting
  CallService.withDependencies({
    WebSocketService? wsService,
    ApiService? apiService,
    CallDiagnosticsService? diagService,
    SignalProtocolService? signalService,
    Future<RTCPeerConnection> Function(Map<String, dynamic>)? peerConnection,
    Future<MediaStream> Function(Map<String, dynamic>)? userMedia,
    CallMediaPlatform mediaPlatform = const CallMediaPlatform(),
    bool sendEncryptedCall = kSendEncryptedCall,
    SystemCallAlert? alert,
  })  : _wsService = wsService ?? WebSocketService(),
        _apiService = apiService ?? ApiService(),
        _diagService = diagService ?? CallDiagnosticsService(),
        _signalService = signalService ?? SignalProtocolService(),
        _newPeerConnection = peerConnection ?? createPeerConnection,
        _getUserMedia = userMedia ??
            ((constraints) =>
                navigator.mediaDevices.getUserMedia(constraints)),
        _mediaPlatform = mediaPlatform,
        _systemAlert = alert,
        _sendEncryptedCall = sendEncryptedCall;

  final WebSocketService _wsService;
  final ApiService _apiService;
  final CallDiagnosticsService _diagService;
  final SignalProtocolService _signalService;
  final Future<RTCPeerConnection> Function(Map<String, dynamic>)
      _newPeerConnection;
  final Future<MediaStream> Function(Map<String, dynamic>) _getUserMedia;
  final CallMediaPlatform _mediaPlatform;

  /// 拨语音用密文，同时拒绝明文信令。拨视频总是密文，不看它。
  final bool _sendEncryptedCall;

  /// 用到时才取，创建它要注册通道。
  SystemCallAlert? _systemAlert;
  SystemCallAlert get _alert => _systemAlert ??= SystemCallAlert();
  StreamSubscription<SystemCallEvent>? _alertSub;

  /// 这通电话经过 iOS 的系统通话界面：音频会话由系统激活和停用，自己不能碰。
  bool _systemAudio = false;

  /// 系统通话界面上有的那一通，结束时要由这里收掉。协调器可能先被停掉，不能靠它：
  /// 留在系统里的通话会让之后的来电都被当成占线。
  String? _systemCallId;
  bool _systemAudioActive = false;
  Timer? _systemAudioTimer;
  static const Duration _systemAudioTimeout = Duration(seconds: 5);

  // WebRTC
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  final List<RTCIceCandidate> _pendingRemoteCandidates = [];

  /// setRemoteDescription 已完成。用同步的标志，不再异步查询：查询返回「还没有」之后、
  /// 放进暂存之前，暂存可能刚好已经清过，候选就丢了。
  bool _remoteDescriptionSet = false;

  /// 当前这通电话的信令。每通新建一个，也用来在每个 await 之后确认仍是同一通：
  /// `_call != call` 就说明已经挂断，或已经是另一通了。
  CallSignaling? _call;

  /// 当前这通电话的视频部分，和 [_call] 同时建立和结束。
  CallMediaController? _media;

  /// 上一通的视频部分释放完。不抛异常，最多等 [kCallMediaCleanupTimeout]。
  Future<void> _mediaCleanup = Future.value();

  /// 没能停下来的摄像头，跨通话保留，见 [CallMediaController]。
  final List<MediaStreamTrack> _unstoppedCameras = [];

  /// 用户选过的声音设备（Mac）。原生端一直用着，下一通也要如实显示。
  String? _microphoneId, _speakerId;

  /// 正在解密、还没响铃的来电，键是「发送者|call_id」。
  final Map<String, OpeningOffer> _openingOffers = {};
  static const int _maxOpeningOffers = 8;
  late final HandledCallLog _handledCalls = HandledCallLog(
    box: () => Hive.box(AppConfig.keysBox),
    storagePrefix: () => _signalService.keyStoragePrefix,
  );
  final RecentOfferMemory _recentOffers = RecentOfferMemory();

  /// 来电解不开、正在联网核对公钥的发送者。每人同时只查一次，总数也有上限。
  final Set<int> _checkingKeys = {};

  /// 上次提示某个发送者来电被拒的时间。
  final Map<String, DateTime> _refusalNoticedAt = {};
  static const Duration _refusalNoticeInterval = Duration(minutes: 1);

  /// 本端 offer / answer 发出之前收集到的 ICE 先攒着，否则会比它先到，被对端丢掉。
  final List<CallIceCandidate> _heldLocalCandidates = [];
  bool _localSdpSent = false;
  bool _answering = false;

  /// 媒体连通过。之后断开也不变回去，重连由 WebRTC 处理。
  bool _mediaConnected = false;
  Timer? _sasTimer;

  /// 有一台响铃的设备声明支持视频。
  bool _peerRangWithVideo = false;

  /// 见 [CallStateEvent.peerMayBeOffline]。
  bool _peerMayBeOffline = false;

  /// 这通电话期间进过后台或关过窗口，不再自动打开预览。
  bool _hiddenDuringCall = false;

  /// 用户点了「视频接听」、还没有打开摄像头的那一通。见 [openCameraOnConnect]。
  CallSignaling? _cameraOnConnect;

  /// 已经放行、界面正在给用户看说明的那一通。见 [confirmCameraRequest]。
  CallSignaling? _cameraConfirming;
  AppLifecycleListener? _lifecycle;

  // 通话状态
  CallState _state = CallState.idle;
  int? _remoteUserId;
  final ValueNotifier<CallAudioState> _audioState =
      ValueNotifier(const CallAudioState());
  bool get _isMuted => _audioState.value.muted;
  set _isMuted(bool value) => _audioState.value =
      CallAudioState(muted: value, speakerOn: _isSpeakerOn);
  bool get _isSpeakerOn => _audioState.value.speakerOn;
  set _isSpeakerOn(bool value) =>
      _audioState.value = CallAudioState(muted: _isMuted, speakerOn: value);
  Timer? _ringTimer;
  Timer? _disconnectTimer;
  Timer? _mediaTimer;
  DateTime? _callStartTime;
  DateTime? _callInitTime;
  DateTime? _iceGatheringStartedAt;
  DateTime? _iceCheckingStartedAt;
  String? _callId;
  bool _wasConnected = false;
  bool _audioSessionActive = false;
  bool? _lastAppliedSpeakerState;

  /// 切换外放依次执行，否则连按时最后生效的可能是前一次。
  Future<void> _audioRoute = Future.value();
  final Map<String, int> _localCandidateTypeCounts = {};
  final Map<String, int> _remoteCandidateTypeCounts = {};
  bool _isOutgoing = false;

  // 流控制器
  final _stateController = StreamController<CallStateEvent>.broadcast();
  final _remoteStreamController = StreamController<MediaStream?>.broadcast();

  final _noticeController = StreamController<RefusedCall>.broadcast();

  /// 来电没有响铃就被拒绝，这时没有通话页可以显示原因。同一发送者一分钟最多一次。
  Stream<RefusedCall> get noticeStream => _noticeController.stream;

  /// 当前通话的信令安全状态和校验 emoji，结束时清空。
  ValueListenable<CallSecurity> get security => _security;
  final ValueNotifier<CallSecurity> _security =
      ValueNotifier(const CallSecurity(CallSecurityPhase.none));

  /// 当前通话的视频状态，结束后是 [CallVideoState.none]。来电响铃时
  /// [CallVideoState.intent] 已经是对方拨的类型。
  ValueListenable<CallVideoState> get videoState => _videoState;
  final ValueNotifier<CallVideoState> _videoState =
      ValueNotifier(CallVideoState.none);

  /// 本机画面，只在摄像头开着时有。
  ValueListenable<RTCVideoRenderer?> get localVideo => _localVideo;
  final ValueNotifier<RTCVideoRenderer?> _localVideo = ValueNotifier(null);

  /// 对方画面。要不要显示看 [CallVideoState.remoteCamera]。
  ValueListenable<RTCVideoRenderer?> get remoteVideo => _remoteVideo;
  final ValueNotifier<RTCVideoRenderer?> _remoteVideo = ValueNotifier(null);

  /// Mac 的设备菜单，[watchDevices] 之后才有内容。
  ValueListenable<CallDevices> get devices => _devices;
  final ValueNotifier<CallDevices> _devices =
      ValueNotifier(const CallDevices());

  /// 关于视频的提示，null 是没有。会随通话进展出现和消失，结束时清空。
  ValueListenable<CallVideoNotice?> get videoNotice => _videoNotice;
  final ValueNotifier<CallVideoNotice?> _videoNotice = ValueNotifier(null);

  /// 拨出时到 offer 发出为止、接听时到接通为止。
  ValueListenable<CallPreparation> get preparation => _preparation;
  final ValueNotifier<CallPreparation> _preparation =
      ValueNotifier(CallPreparation.none);

  /// 接通后断线、正在等恢复。恢复或通话结束后为 false。
  ValueListenable<bool> get reconnecting => _reconnecting;
  final ValueNotifier<bool> _reconnecting = ValueNotifier(false);

  /// 通话状态流
  Stream<CallStateEvent> get stateStream => _stateController.stream;

  /// 远程媒体流
  Stream<MediaStream?> get remoteStreamStream => _remoteStreamController.stream;

  /// 当前通话状态
  CallState get state => _state;

  /// 静音和外放。界面直接用它，不要自己记一份再翻转：拨出和接听后默认就是外放。
  ValueListenable<CallAudioState> get audioState => _audioState;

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

  /// 当前这通电话，没有通话时为 null。
  String? get callId => _callId;

  StreamSubscription<WsMessage>? _wsSub;

  /// 初始化（监听 WebSocket 通话信令）
  void initialize() {
    _wsSub?.cancel();
    _wsSub = _wsService.messageStream.listen(_handleWsMessage);
    _alertSub?.cancel();
    _alertSub = _alert.events.listen(_onSystemEvent);
    unawaited(Future.sync(_handledCalls.purgeExpired).catchError((Object e) {
      _logger.w('[Call] 清理过期的来电记录失败: $e');
    }));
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
  ///   客户端回的忙线、服务端发的信令、旧版客户端的信令都可能不带 call_id，缺一侧时不比，
  ///   只有 call_handled_elsewhere 必须两侧都有且相等。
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
    // 缺一侧也不行：迟到的通知可能属于同一个人的上一通来电
    if (type == WsMessageType.callHandledElsewhere) {
      return theirs.isNotEmpty && theirs == mine;
    }
    if (theirs.isNotEmpty && mine.isNotEmpty && theirs != mine) return false;

    return true;
  }

  /// 处理 WebSocket 中的通话信令
  void _handleWsMessage(WsMessage msg) {
    if (_routeToOpeningOffer(msg)) return;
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
      case WsMessageType.callSas:
        _handleCallSas(msg);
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
      case WsMessageType.callHandledElsewhere:
        _handleHandledElsewhere(msg);
        break;
    }
  }

  // ============= 发起通话 =============

  /// 发起通话。[video] 为真时先打开摄像头在本机预览，对方接听并支持视频之后才发出去；
  /// 摄像头打不开就改拨语音，原因在 [videoNotice]。
  Future<void> makeCall(int recipientUserId, {bool video = false}) async {
    if (_state != CallState.idle) {
      _logger.w('当前正在通话中');
      return;
    }
    // 通话信令不走加密入口，身份钥只读时要在这里单独拦
    _signalService.ensureIdentityWritable();

    final call = CallSignaling.outgoing(
      // 视频一律用密文。不能去改 _sendEncryptedCall，它还决定收不收明文来电
      encrypted: video || _sendEncryptedCall,
      localUserId: _signalService.currentUserId ?? 0,
      remoteUserId: recipientUserId,
      // 明文的也用同样的格式：服务器和原生只认这种编号，别的不发来电推送
      callId: newCallId(),
    );
    // 第一个 await 之前就占住，准备期间挂断才能生效
    final media =
        _beginCall(call, video ? CallMedia.video : CallMedia.voice);
    _isSpeakerOn = true;
    unawaited(_alert.setBusy(true));
    try {
      if (call.encrypted) {
        final session =
            await _signalService.contactKeys.sessionForSending(recipientUserId);
        if (_call != call) return;
        call.useSessionKey(session.sessionKey);
        _callId = call.callId;
      } else {
        await _requireUsableContactKey(recipientUserId);
        if (_call != call) return;
      }
      _diagService.startCallSession(
        callId: call.callId,
        direction: 'outgoing',
        remoteUserId: recipientUserId,
      );
      // 和后面的准备同时进行，连接正常时不会多等
      final ready = _wsService.waitUntilReady();
      await _startSystemOutgoing(call);
      if (_call != call) return;

      if (video) {
        await _openPreview(call, media);
        if (_call != call) return;
      }

      // 1. 创建 PeerConnection，打开麦克风
      final pc = await _prepareMedia(call, media);
      if (pc == null) return;
      await _negotiate(media.prepareOffer(pc));
      if (_call != call) return;

      // 2. 创建 Offer。先加密再 setLocalDescription，用的是同一份 SDP
      final offer = await _negotiate(pc.createOffer(media.sdpOptions));
      if (_call != call) return;
      offer.sdp = preferVp8(offer.sdp!);
      final content = await call.createOffer(offer.sdp!,
          media: media.state.value.intent);
      if (_call != call) return;
      await _negotiate(pc.setLocalDescription(offer));

      // 上面几步都是异步的，期间用户点了挂断的话，这里再发 offer，
      // 对方会对着一通已取消的电话响铃。
      if (_call != call) {
        _logger.i('[Call] 准备期间通话已结束，不再发起呼叫');
        return;
      }
      // 刚换过网络时旧连接可能已经断了，呼叫发进去就丢了，对方不会响铃
      if (!await ready) throw const _CallTimeout(CallFailure.networkLost);
      if (_call != call) return;
      _requireStillAllowed(call);

      // 3. 通过 WebSocket 发送 Offer
      _sendSignal(call, WsMessageType.callOffer, content);
      _preparation.value = CallPreparation.none;
      _releaseLocalCandidates(call);
      _recordDiag(
        event: 'offer_sent',
        stage: 'signaling',
        important: true,
      );

      // 4. 启动超时计时器
      _startRingTimer();

      _logger.i('发起通话: to=$recipientUserId');
    } catch (e) {
      _handleSetupError(call, e);
    }
  }

  /// 拨视频时先在本机预览。打不开就把这通改成语音，照常拨打。
  Future<void> _openPreview(
      CallSignaling call, CallMediaController media) async {
    // 上一通刚挂断时摄像头可能还没放开
    await _mediaCleanup;
    if (_call != call) return;
    if (_hiddenDuringCall) {
      _videoNotice.value = CallVideoNotice.cameraClosedOnHide;
      return;
    }
    final result = await media.setCameraEnabled(true);
    if (_call != call) return;
    if (result == CallCameraResult.permissionDenied ||
        result == CallCameraResult.failed) {
      media.downgradeToVoice();
      _videoNotice.value = result == CallCameraResult.failed
          ? CallVideoNotice.cameraFailed
          : CallVideoNotice.cameraDenied;
    }
  }

  /// 建立连接的一步，超时抛 [_CallTimeout]。
  ///
  /// 任何一步出错都结束通话，包括准备视频段和控制通道：连接只做了一半，
  /// 按语音继续的话双方对有没有视频的理解会不一致。
  Future<T> _negotiate<T>(Future<T> step) =>
      step.timeout(kCallNegotiationTimeout,
          onTimeout: () => throw const _CallTimeout(CallFailure.setupTimeout));

  /// 每通电话一个，明文通话也建（什么都不做）。只登记，不碰设备和连接。
  CallMediaController _createMedia(CallSignaling call, CallMedia intent) {
    final media = CallMediaController(
      encrypted: call.encrypted,
      isOutgoing: call.isOutgoing,
      intent: intent,
      platform: _mediaPlatform,
      microphoneId: _microphoneId,
      speakerId: _speakerId,
      unstoppedCameras: _unstoppedCameras,
      // 多半在挂断之后才到，要记在这一通名下。只上报有没有停下，不带轨的编号
      onDiagnostic: (event, payload) {
        if (_call == call) _onCameraStop(event);
        _recordDiag(
          callId: call.callId,
          event: event,
          stage: 'media',
          important: true,
          payload: {
            if (payload.containsKey('stopped'))
              'stopped': payload['stopped'] == true,
          },
        );
      },
    );
    _media = media;
    media.devices.addListener(() {
      if (_media != media) return;
      _microphoneId = media.devices.value.microphoneId;
      _speakerId = media.devices.value.speakerId;
    });
    void mirror<T>(ValueListenable<T> from, ValueNotifier<T> to) {
      to.value = from.value;
      from.addListener(() {
        if (_media == media) to.value = from.value;
      });
    }

    mirror(media.state, _videoState);
    mirror(media.localView, _localVideo);
    mirror(media.remoteView, _remoteVideo);
    mirror(media.devices, _devices);
    // 只在能开视频的通话里监听。权限框弹出时是 inactive，不算进后台。
    // 电脑上窗口被别的应用挡住也会报 hidden，不能用，关窗口时由外面调用
    if (media.encrypted && !_mediaPlatform.isDesktop) {
      _lifecycle = AppLifecycleListener(onStateChange: (state) {
        if (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) {
          closeCameraOnHide();
        }
        // 锁屏接听时界面可能还没显示，系统不让启动保活；回到前台再启动一次。
        // 已经在运行的不受影响
        final callId = _callId;
        final peer = _remoteUserId;
        if (state == AppLifecycleState.resumed &&
            _media == media &&
            _localStream != null &&
            callId != null &&
            peer != null) {
          unawaited(_alert.startOngoing(callId, peer));
        }
        // 安卓从最近任务划掉：通话随界面一起没了，要告诉对方，免得它等到超时。
        // iOS 上后台启动时也会是 detached，不能用
        if (state == AppLifecycleState.detached &&
            defaultTargetPlatform == TargetPlatform.android &&
            _media == media &&
            _state != CallState.incoming) {
          hangup();
        }
      });
    }
    return media;
  }

  void _onCameraStop(String event) {
    if (event == 'camera_stop_failed') {
      _videoNotice.value = CallVideoNotice.cameraStopFailed;
    } else if (_unstoppedCameras.isEmpty) {
      _clearVideoNotice(const {CallVideoNotice.cameraStopFailed});
    }
  }

  /// 停摄像头并释放视频部分。不等它完成：停止采集的调用在返回前已经发出，
  /// 其余步骤在原生端卡住时可能要好几秒，不能拖住麦克风和连接。
  void _closeMedia() {
    final media = _media;
    _media = null;
    _cameraOnConnect = _cameraConfirming = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    _devices.value = const CallDevices();
    _videoNotice.value = null;
    _videoState.value = CallVideoState.none;
    _localVideo.value = null;
    _remoteVideo.value = null;
    if (media == null) return;
    _mediaCleanup = media
        .dispose()
        .timeout(kCallMediaCleanupTimeout, onTimeout: () {})
        .catchError((Object e) {
      _logger.w('[Call] 释放视频失败: $e');
    });
  }

  CallMediaController _beginCall(CallSignaling call, CallMedia intent) {
    _call = call;
    _callId = call.callId;
    _callInitTime = DateTime.now();
    _remoteUserId = call.remoteUserId;
    _isOutgoing = call.isOutgoing;
    _wasConnected = false;
    _isMuted = false;
    _isSpeakerOn = false;
    _peerRangWithVideo = false;
    _peerMayBeOffline = false;
    _hiddenDuringCall = false;
    _localCandidateTypeCounts.clear();
    _remoteCandidateTypeCounts.clear();
    _security.value = CallSecurity(
        call.encrypted ? CallSecurityPhase.pending : CallSecurityPhase.plain);
    _preparation.value =
        call.isOutgoing ? CallPreparation.preparing : CallPreparation.none;
    final media = _createMedia(call, intent);
    _setState(call.isOutgoing ? CallState.outgoing : CallState.incoming);
    return media;
  }

  void _sendSignal(CallSignaling call, String type, [String? ciphertext]) {
    _wsService.sendCallSignal(
      type: type,
      toUserId: call.remoteUserId,
      ciphertext: ciphertext,
      metadata: {'call_id': call.callId},
    );
  }

  /// 明文通话也要拦住公钥变更。查不到服务器时按本机记录判断：
  /// 明文信令本来就防不住服务器，不必因此打不了电话。
  Future<void> _requireUsableContactKey(int contactUserId) async {
    final keys = _signalService.contactKeys;
    ContactKeyState state;
    try {
      state = await keys.refresh(contactUserId);
    } on E2eeException {
      rethrow;
    } on IdentityAccountChangedException {
      rethrow;
    } catch (e) {
      _logger.w('[Call] 核对对方公钥失败，按本机记录判断: $e');
      state = keys.stateOf(contactUserId);
    }
    _requireNotBlocked(state);
  }

  void _requireNotBlocked(ContactKeyState state) {
    if (state.status == ContactKeyStatus.changed) {
      throw const IdentityKeyChangedException();
    }
    if (state.blocked) throw const E2eeMalformedException('公钥记录损坏');
  }

  /// 发出 offer / answer 前最后核对一次：准备期间账号、身份、对方公钥都可能变了。
  void _requireStillAllowed(CallSignaling call) {
    if ((_signalService.currentUserId ?? 0) != call.localUserId) {
      throw const IdentityAccountChangedException();
    }
    _signalService.ensureIdentityWritable();
    _requireNotBlocked(_signalService.contactKeys.stateOf(call.remoteUserId));
  }

  CallNotice? _noticeFor(Object error) => switch (error) {
        IdentityReadOnlyException() => CallNotice.identityReadOnly,
        IdentityKeyChangedException() => CallNotice.contactKeyChanged,
        E2eeMalformedException() ||
        E2eeUnsupportedVersionException() =>
          CallNotice.contactKeyUnreadable,
        E2eeException() => CallNotice.securityCheckFailed,
        _CallTimeout(failure: CallFailure.microphoneTimeout) =>
          CallNotice.microphoneDenied,
        // flutter_webrtc 在 iOS、安卓上都把权限被拒报成这个名字，外面包的类型不一样
        _ when '$error'.contains('NotAllowedError') =>
          CallNotice.microphoneDenied,
        _ => null,
      };

  /// 拨打或接听的准备过程出错。
  void _handleSetupError(CallSignaling call, Object error) {
    if (_call != call) {
      _logger.i('[Call] 准备期间通话已结束: $error');
      if (_state == CallState.idle) _deactivateAudioSession();
      return;
    }
    _logger.e(call.isOutgoing ? '发起通话失败' : '接听通话失败', error: error);
    final notice = _noticeFor(error);
    // 接不了要告诉对方，免得一直响。身份只读时不回：账号已在另一台设备上使用，那台可能正在响铃
    if (!call.isOutgoing && notice != CallNotice.identityReadOnly) {
      if (_state == CallState.incoming) {
        // 只代表这台接不了。发挂断的话服务器会当成用户拒接，其他设备也停止响铃
        _sendReject(call.remoteUserId, call.callId, switch (notice) {
          CallNotice.contactKeyChanged => CallRejectReason.contactKeyChanged,
          CallNotice.contactKeyUnreadable =>
            CallRejectReason.contactKeyUnreadable,
          null || CallNotice.microphoneDenied => CallRejectReason.deviceError,
          _ => CallRejectReason.securityCheckFailed,
        });
      } else {
        _sendSignal(call, WsMessageType.callHangup);
      }
    }
    _endCall(CallEndReason.error, notice: notice, failure: _failureFor(error));
  }

  static CallFailure? _failureFor(Object error) =>
      error is _CallTimeout ? error.failure : null;

  /// 创建 PeerConnection 并接上麦克风。期间通话已结束时释放刚建出来的资源，返回 null。
  ///
  /// 麦克风必须在协商之前拿到，否则 Mac 上协商会卡住（方案 9.1.1 第 4 条）。
  Future<RTCPeerConnection?> _prepareMedia(
      CallSignaling call, CallMediaController media) async {
    final pc = await _createPeerConnection(call, media);
    if (pc == null) return null;
    await AudioService.interruptRecording();
    await _configureCallAudioSession();
    MediaStream? stream;
    if (_call == call) {
      unawaited(_checkMicrophonePrompt(call));
      try {
        stream = await acquireMedia(
            () => _getUserMedia({'audio': true, 'video': false}));
      } on TimeoutException {
        throw const _CallTimeout(CallFailure.microphoneTimeout);
      }
    }
    if (_call != call || stream == null) {
      // pc 已经由 _endCall 关掉。可能已经是另一通电话，不能动它的字段
      stream?.getTracks().forEach((track) => track.stop());
      stream?.dispose();
      if (_state == CallState.idle) _deactivateAudioSession();
      return null;
    }

    // 选过的声音设备可能已经不在，列一次设备，不在就换回系统默认。
    // 要在拿到麦克风权限之后，否则原生端会卡住（方案 9.1.1 第 5 条）
    if (_microphoneId != null || _speakerId != null) {
      unawaited(media.watchDevices());
    }

    final mic = _localStream = stream;
    unawaited(_alert.startOngoing(call.callId, call.remoteUserId));
    if (_preparation.value == CallPreparation.awaitingMicrophone) {
      _preparation.value = CallPreparation.preparing;
    }
    mic.getAudioTracks().forEach((track) {
      // 等麦克风期间可能已经按了静音
      track.enabled = !_isMuted;
      pc.addTrack(track, mic);
      _logger.i(
          '[Call] local track added: id=${track.id}, enabled=${track.enabled}');
    });
    return pc;
  }

  /// 不等它：查不到也照常打开麦克风。
  Future<void> _checkMicrophonePrompt(CallSignaling call) async {
    final undetermined = await _mediaPlatform.microphoneUndetermined();
    if (undetermined &&
        _call == call &&
        _localStream == null &&
        _preparation.value == CallPreparation.preparing) {
      _preparation.value = CallPreparation.awaitingMicrophone;
    }
  }

  // ============= 接听来电 =============

  /// 处理来电
  void _handleIncomingCall(WsMessage msg) {
    // 来电必须有发送方：没有的话后面回振铃、拒接都无从发起，状态会卡在来电中
    final from = msg.fromUserId;
    if (from == null) {
      _logger.w('[Call] 忽略没有发送方的来电');
      return;
    }
    final content = msg.ciphertext ?? '';
    final callId = (msg.metadata?['call_id'] ?? '').toString().trim();

    if (callId.length > kMaxCallIdLength) {
      _logger.w('[Call] call_id 过长，丢弃来电: from=$from');
      return;
    }

    // 要在忙线之前：重放当前这通的 offer 时回忙线，会把对方那边的通话结束掉
    if (callId.isNotEmpty &&
        ((from == _remoteUserId && callId == _callId) ||
            _openingOffers.containsKey('$from|$callId') ||
            _recentOffers.contains(_senderKey(from), callId) ||
            _handledCalls.contains(from, callId))) {
      _logger.w('[Call] 忽略重复的来电: from=$from');
      // 服务器没收到这台的回应时，重连后会补投，要让它知道已经收到。
      // 还在解密的不用回，解完会回；身份只读时什么都不回
      if (!_openingOffers.containsKey('$from|$callId') &&
          !_signalService.identityReadOnly) {
        _wsService.sendCallSignal(
          type: WsMessageType.callRinging,
          toUserId: from,
          // 第一条回执可能丢了，标记要一样，见 [_ring]
          metadata: {
            'call_id': callId,
            if (!isPlainCallSignal(content)) 'video': 1,
          },
        );
      }
      return;
    }

    if (_state != CallState.idle) {
      // 忙线。记下来，免得挂断后又被重放出来响铃
      _markHandled(from, callId, authenticated: false);
      _wsService.sendCallSignal(
        type: WsMessageType.callBusy,
        toUserId: from,
        metadata: callId.isEmpty ? null : {'call_id': callId},
      );
      return;
    }

    // 账号已在另一台设备上使用，那台会响铃。这里不响也不回，免得替它拒接
    if (_signalService.identityReadOnly) {
      _logger.w('[Call] 身份只读，忽略来电');
      return;
    }

    if (!isPlainCallSignal(content)) {
      if (_openingOffers.length >= _maxOpeningOffers) {
        _logger.w('[Call] 同时到达的来电太多，丢弃: from=$from');
        return;
      }
      unawaited(_openEncryptedOffer(from, callId, content));
      return;
    }
    if (_sendEncryptedCall) {
      _refuseOffer(from, callId, CallNotice.peerUpgradeRequired,
          reason: CallRejectReason.upgradeRequired);
      return;
    }
    final blocked = _signalService.contactKeys.stateOf(from);
    if (blocked.blocked) {
      _refuseOffer(
          from,
          callId,
          blocked.unreadable
              ? CallNotice.contactKeyUnreadable
              : CallNotice.contactKeyChanged,
          reason: blocked.unreadable
              ? CallRejectReason.contactKeyUnreadable
              : CallRejectReason.contactKeyChanged);
      return;
    }
    _ring(CallSignaling.incomingPlain(
      localUserId: _signalService.currentUserId ?? 0,
      remoteUserId: from,
      callId: callId.isEmpty ? newCallId() : callId,
      offer: content,
    ));
  }

  /// 解密来电，全部检查通过才响铃。
  Future<void> _openEncryptedOffer(
      int from, String callId, String content) async {
    final keys = _signalService.contactKeys;
    final localUserId = _signalService.currentUserId;
    if (localUserId == null) return;
    final key = '$from|$callId';
    final opening = _openingOffers[key] = OpeningOffer(from, callId);
    CallSignaling? call;
    (CallNotice, String)? refusal;
    var authenticated = true;
    var undecryptable = false;
    try {
      // 解得开就说明对方持有已记录的那把钥，不必先联网核对，响铃不受影响
      final session = await keys.currentSession(from);
      call = CallSignaling.incomingEncrypted(
        session: await CalleeCallSession.receiveOffer(
          ciphertext: content,
          sessionKey: session.sessionKey,
          callId: callId,
          callerUserId: from,
          calleeUserId: localUserId,
        ),
        sessionKey: session.sessionKey,
        contactFingerprint: session.contactKey.fingerprint,
      );
    } on E2eeOfferFromFutureException {
      refusal = (CallNotice.clockSkew, CallRejectReason.clockSkew);
    } on E2eeOfferExpiredException {
      _logger.w('[Call] 来电已过期，丢弃: from=$from');
    } on IdentityKeyChangedException {
      refusal =
          (CallNotice.contactKeyChanged, CallRejectReason.contactKeyChanged);
      authenticated = false; // 还没有解密
    } on E2eeDtlsFingerprintException {
      refusal = (
        CallNotice.securityCheckFailed,
        CallRejectReason.securityCheckFailed
      );
    } on E2eeAuthenticationException {
      _logger.w('[Call] 来电解不开: from=$from');
      undecryptable = true;
    } catch (e) {
      _logger.w('[Call] 来电无效，丢弃: from=$from, $e');
    } finally {
      _openingOffers.remove(key);
    }

    // 到函数结束都没有 await，下面的判断不会过时
    if (opening.cancelled || _signalService.currentUserId != localUserId) {
      return;
    }
    if (undecryptable) {
      // 解密名额已经放出，联网慢也不耽误别人的来电
      unawaited(_checkKeyOfUndecryptable(from, callId, localUserId));
      return;
    }
    if (refusal != null) {
      final (notice, reason) = refusal;
      _refuseOffer(from, callId, notice,
          reason: reason, authenticated: authenticated);
      return;
    }
    if (call == null || _signalService.identityReadOnly) return;
    if (_state != CallState.idle) {
      _markHandled(from, callId, authenticated: true);
      _sendSignal(call, WsMessageType.callBusy);
      return;
    }
    _ring(call);
    for (final ice in opening.pendingIce) {
      unawaited(_receiveIce(call, ice));
    }
  }

  /// 来电解不开，可能是对方换了钥。核对后确有变更就提示，否则当作伪造的丢弃。
  Future<void> _checkKeyOfUndecryptable(
      int from, String callId, int localUserId) async {
    _markHandled(from, callId, authenticated: false);
    if (_checkingKeys.length >= _maxOpeningOffers || !_checkingKeys.add(from)) {
      return;
    }
    try {
      final state = await _signalService.contactKeys.refresh(from);
      if (!state.blocked ||
          _signalService.currentUserId != localUserId ||
          _signalService.identityReadOnly) {
        return;
      }
      _refuseOffer(from, callId, CallNotice.contactKeyChanged,
          reason: CallRejectReason.contactKeyChanged);
    } catch (e) {
      _logger.w('[Call] 核对对方公钥失败: $e');
    } finally {
      _checkingKeys.remove(from);
    }
  }

  /// 来电还在解密时，同一通的 ICE 先存着，挂断或已在其他设备处理则作废。返回 true 表示已处理。
  bool _routeToOpeningOffer(WsMessage msg) {
    if (_openingOffers.isEmpty) return false;
    final callId = (msg.metadata?['call_id'] ?? '').toString().trim();
    final opening = _openingOffers['${msg.fromUserId}|$callId'];
    if (opening == null) return false;
    if (msg.type == WsMessageType.callIce) {
      final content = msg.ciphertext;
      if (content != null) opening.addIce(content);
      return true;
    }
    if (msg.type == WsMessageType.callHangup ||
        msg.type == WsMessageType.callHandledElsewhere) {
      opening.cancelled = true;
      return true;
    }
    return false;
  }

  /// 不响铃，直接拒绝并提示本机用户。[authenticated] 表示 offer 已通过解密认证。
  void _refuseOffer(int from, String callId, CallNotice notice,
      {required String reason, bool authenticated = false}) {
    _logger.w('[Call] 拒绝来电: from=$from, ${notice.name}');
    _markHandled(from, callId, authenticated: authenticated);
    _sendReject(from, callId, reason);

    final now = DateTime.now();
    _refusalNoticedAt.removeWhere(
        (_, at) => now.difference(at) >= _refusalNoticeInterval);
    final repeated = _refusalNoticedAt.containsKey(_senderKey(from));
    if (!repeated) _refusalNoticedAt[_senderKey(from)] = now;
    _noticeController.add(RefusedCall(from, notice, repeated: repeated));
  }

  /// 自动回绝，用户手动拒接走 [rejectCall]。[reason] 见 [CallRejectReason]。
  void _sendReject(int to, String callId, String reason) {
    _wsService.sendCallSignal(
      type: WsMessageType.callReject,
      toUserId: to,
      metadata: {
        if (callId.isNotEmpty) 'call_id': callId,
        'reason': reason,
      },
    );
  }


  String _senderKey(int from) => '${_signalService.currentUserId}|$from';

  /// 认证通过的才落盘。其余任何人都能随便造，只在内存里记。
  void _markHandled(int from, String callId, {required bool authenticated}) {
    if (callId.isEmpty) return;
    if (!authenticated) {
      _recentOffers.add(_senderKey(from), callId);
      return;
    }
    unawaited(Future.sync(() => _handledCalls.add(from, callId))
        .catchError((Object e) {
      _logger.w('[Call] 保存已处理的来电失败: $e');
    }));
  }

  void _ring(CallSignaling call) {
    // 响铃期间只记在内存，接听或结束时才落盘（见 [_markRungHandled]）：
    // 响铃时 App 被杀掉，重启连上后补投的 offer 还要能响
    _markHandled(call.remoteUserId, call.callId, authenticated: false);
    _beginCall(call, call.media);
    _diagService.startCallSession(
      callId: call.callId,
      direction: 'incoming',
      remoteUserId: call.remoteUserId,
    );

    // 通知对方振铃
    _wsService.sendCallSignal(
      type: WsMessageType.callRinging,
      toUserId: call.remoteUserId,
      metadata: {
        'call_id': call.callId,
        // 告诉主叫这台支持视频（方案 3.3）。密文来电都带，不分语音视频，
        // 否则服务器能看出通话类型；明文来电没有视频，和原来一样
        if (call.encrypted) 'video': 1,
      },
    );
    _recordDiag(
        event: 'incoming_offer_received', stage: 'signaling', important: true);

    // 超时自动挂断
    _startRingTimer();

    _logger.i('收到来电: from=${call.remoteUserId}');
  }

  /// 响过铃的密文来电已经接听或结束，落盘。
  void _markRungHandled(CallSignaling call) {
    // 账号已经切换的话，会写到另一个账号名下
    if (call.isOutgoing ||
        !call.encrypted ||
        _signalService.currentUserId != call.localUserId) {
      return;
    }
    _markHandled(call.remoteUserId, call.callId, authenticated: true);
  }

  /// 接听界面上显示的那一通。它已经结束、现在响的是另一通时什么都不做。
  Future<void> answerIncoming(String? callId) async {
    if (callId == null || callId == _callId) return answerCall();
    _logger.w('[Call] 要接听的来电已经不在了');
  }

  /// 拒接界面上显示的那一通，同 [answerIncoming]。
  void rejectIncoming(String? callId) {
    if (callId == null || callId == _callId) rejectCall();
  }

  /// 用户在这台设备上点了「视频接听」：[callId] 这一通接通、视频可用之后打开摄像头，
  /// 由通话界面用 [takeCameraRequest] 取走。只能由那次点击调用，不调就一直关着。
  ///
  /// 只认正在响的、内容已经解密并标明是视频的来电。
  void openCameraOnConnect(String? callId) {
    final call = _call;
    if (_state != CallState.incoming ||
        call == null ||
        !call.encrypted ||
        callId == null ||
        callId != _callId ||
        _videoState.value.intent != CallMedia.video) {
      return;
    }
    _cameraOnConnect = call;
  }

  /// 现在该不该打开摄像头，为真只返回一次。控制通道在加密连接里，它打开了才算视频可用。
  /// 等待期间视频变得不可用就作废，之后恢复了也要用户自己点。
  bool takeCameraRequest() {
    final call = _cameraOnConnect;
    if (call == null || _state != CallState.connected) return false;
    final video = _videoState.value;
    if (call == _call && video.availability == CallVideoAvailability.unknown) {
      return false;
    }
    _cameraOnConnect = null;
    if (call != _call ||
        video.intent != CallMedia.video ||
        video.availability != CallVideoAvailability.available ||
        video.localCamera != CallCameraState.off) {
      return false;
    }
    _cameraConfirming = call;
    return true;
  }

  /// [takeCameraRequest] 放行、用户看完说明之后再问一次，为真才去打开。
  /// 期间切过后台（Mac 是关过窗口）、换了一通或自己开过摄像头，都不再打开。
  bool confirmCameraRequest() {
    final call = _cameraConfirming;
    _cameraConfirming = null;
    return call != null &&
        call == _call &&
        _videoState.value.localCamera == CallCameraState.off;
  }

  /// 接听当前的来电
  Future<void> answerCall() async {
    final call = _call;
    if (_state != CallState.incoming || call == null || _answering) return;
    _answering = true;
    _preparation.value = CallPreparation.preparing;
    unawaited(_alert.setBusy(true));
    _markRungHandled(call);

    try {
      _ringTimer?.cancel();
      _isSpeakerOn = true;

      _signalService.ensureIdentityWritable();
      if (call.encrypted) {
        // 响铃期间公钥可能有了变更，或用户已确认成另一把
        final session =
            await _signalService.contactKeys.currentSession(call.remoteUserId);
        if (session.contactKey.fingerprint != call.contactFingerprint) {
          throw const IdentityKeyChangedException();
        }
      } else {
        await _requireUsableContactKey(call.remoteUserId);
      }
      if (_call != call) return;
      final ready = _wsService.waitUntilReady();

      // 1. 创建 PeerConnection，打开麦克风
      final media = _media!;
      final pc = await _prepareMedia(call, media);
      if (pc == null) return;

      // 2. 设置远程 Offer
      await _negotiate(pc.setRemoteDescription(
          RTCSessionDescription(preferVp8(call.offerSdp), 'offer')));
      await _flushPendingIceCandidates(call);
      if (_call != call) return;
      // 不碰摄像头，只准备好收发器和控制通道
      await _negotiate(media.prepareAnswer(pc));
      if (_call != call) return;
      if (_cameraOnConnect == call &&
          _videoState.value.availability == CallVideoAvailability.unavailable) {
        // 点了「视频接听」，但对方的 offer 里没有视频段
        _cameraOnConnect = null;
        _videoNotice.value = CallVideoNotice.peerUnsupported;
      }

      // 3. 创建 Answer。先加密再 setLocalDescription，用的是同一份 SDP
      final answer = await _negotiate(pc.createAnswer(media.sdpOptions));
      if (_call != call) return;
      final content = await call.createAnswer(answer.sdp!,
          supportsVideo: media.canSendVideo);
      if (_call != call) return;
      await _negotiate(pc.setLocalDescription(answer));
      if (_call != call) return;
      // 与拨号一样：发进断掉的连接就丢了，这边显示接通却没有声音
      if (!await ready) throw const _CallTimeout(CallFailure.networkLost);
      if (_call != call) return;
      _requireStillAllowed(call);

      // 4. 发送 Answer
      _sendSignal(call, WsMessageType.callAnswer, content);
      _releaseLocalCandidates(call);
      _recordDiag(event: 'answer_sent', stage: 'signaling', important: true);

      await _onCallConnected(call);

      _logger.i('已接听通话');
    } catch (e) {
      _handleSetupError(call, e);
    }
  }

  /// 拒接来电
  void rejectCall() {
    if (_state != CallState.incoming) return;

    _sendFinal(WsMessageType.callReject);

    _endCall(CallEndReason.rejected);
    _logger.i('已拒接通话');
  }

  /// 在系统界面上点了接听、还没接通就被系统或用户结束：只代表这台接不了，
  /// 不是拒接，其他设备继续响。
  void failIncoming(String callId) {
    if (_state != CallState.incoming || _callId != callId) return;
    _sendReject(_remoteUserId!, callId, CallRejectReason.deviceError);
    _endCall(CallEndReason.error);
  }

  // ============= 通话控制 =============

  /// 挂断通话
  void hangup() => _hangup(CallEndReason.hangup);

  /// 通知对方结束，本机按 [reason] 结束。
  ///
  /// [resend] 为 false 时只发一次：退出账号后会主动断开，不能等以后再登录时补发。
  void _hangup(CallEndReason reason,
      {CallFailure? failure, bool resend = true}) {
    if (_remoteUserId != null) {
      _sendFinal(WsMessageType.callHangup, resend: resend);
    }
    _endCall(reason, failure: failure);
  }

  /// 发挂断、拒接。马上发一次；长连接其实已经断了的话，重连后再补发，
  /// 否则对方会一直响铃，或者停在没有声音的通话里等超时。
  void _sendFinal(String type, {bool resend = true}) {
    final to = _remoteUserId!;
    final callId = _callId;
    final account = _signalService.currentUserId;
    void send() => _wsService.sendCallSignal(
        type: type, toUserId: to, metadata: {'call_id': callId});

    send();
    // 没有通话号的分不清是哪一通，补发可能挂掉后面的电话
    if (!resend || callId == null || callId.isEmpty) return;
    var lost = !_wsService.isConnected;
    final sub = _wsService.onConnected.listen((_) => lost = true);
    unawaited(_wsService
        .waitUntilReady(timeout: kCallHangupResendTimeout)
        .then((ready) {
          // 期间换了账号就不能再发
          if (ready && lost && _signalService.currentUserId == account) send();
        })
        .catchError((Object e) {
          _logger.w('[Call] 补发挂断失败: $e');
        })
        .whenComplete(sub.cancel));
  }

  /// 这台设备被移除时结束通话。响铃中只在本机结束，不发信令：
  /// 服务器会把挂断当成用户拒接，让其他设备也停止响铃。
  void endForDeviceRemoval() {
    if (_state == CallState.incoming) {
      _endCall(CallEndReason.hangup);
    } else if (_state != CallState.idle) {
      _hangup(CallEndReason.hangup, resend: false);
    }
  }

  /// 开关本机摄像头。只能由用户的操作触发，信令和对方的消息都不能调用。
  ///
  /// 打开要等 [videoState] 的 availability 为可用；拨视频还没接通时也可以，只在本机预览。
  /// 失败的原因在返回值里，通话不受影响。连按时只认最后一次。
  Future<CallCameraResult> setCameraEnabled(bool enabled) async {
    final media = _media;
    if (media == null) return CallCameraResult.unavailable;
    final result = await media.setCameraEnabled(enabled);
    if (enabled && result == CallCameraResult.ok && _media == media) {
      _clearVideoNotice(const {
        CallVideoNotice.cameraDenied,
        CallVideoNotice.cameraFailed,
        CallVideoNotice.cameraClosedOnHide,
      });
    }
    return result;
  }

  /// 翻转前后摄像头（手机）。
  Future<CallCameraResult> switchCamera() async =>
      await _media?.switchCamera() ?? CallCameraResult.unavailable;

  /// 看不到通话界面了：关掉摄像头并告诉对方，回来不自动打开，通话继续。
  /// 手机进后台时自动调用；Mac 关窗口时由窗口那边调用。
  void closeCameraOnHide() {
    final media = _media;
    if (media == null || !media.encrypted) return;
    _hiddenDuringCall = true;
    final waiting = _cameraOnConnect != null || _cameraConfirming != null;
    _cameraOnConnect = _cameraConfirming = null;
    if (!waiting && media.state.value.localCamera == CallCameraState.off) {
      return;
    }
    _videoNotice.value = CallVideoNotice.cameraClosedOnHide;
    unawaited(media.setCameraEnabled(false));
  }

  /// 开始列出设备并跟踪插拔，打开设备菜单时调用，可以重复调用。手机上什么都不做。
  Future<void> watchDevices() async => _media?.watchDevices();

  /// 换麦克风、扬声器（Mac），返回是否成功。
  Future<bool> selectMicrophone(String deviceId) async =>
      await _media?.selectMicrophone(deviceId) ?? false;

  Future<bool> selectSpeaker(String deviceId) async =>
      await _media?.selectSpeaker(deviceId) ?? false;

  /// 换摄像头（Mac）。摄像头关着时只记下，下次打开生效。
  Future<CallCameraResult> selectCamera(String deviceId) async =>
      await _media?.selectCamera(deviceId) ?? CallCameraResult.unavailable;

  /// 切换静音
  void toggleMute() {
    _isMuted = !_isMuted;
    _localStream?.getAudioTracks().forEach((track) {
      track.enabled = !_isMuted;
    });
    _logger.i('静音: $_isMuted');
    unawaited(_alert.setMuted(_isMuted));
  }

  // ============= 系统通话界面 =============

  void _onSystemEvent(SystemCallEvent event) {
    switch (event) {
      case SystemCallAudioActive(:final active):
        _systemAudioActive = active;
        if (!active || _call == null) return;
        _systemAudioTimer?.cancel();
        // 系统激活时会重设路由
        unawaited(_applyAudioRoute(force: true));
      case SystemCallHangup(:final callId):
        if (_call != null && callId == _callId) hangup();
      case SystemCallSetMuted(:final muted):
        if (_call != null && muted != _isMuted) {
          toggleMute();
        } else {
          // 没变也要报，系统界面上的动作等着它完成
          unawaited(_alert.setMuted(_isMuted));
        }
      default:
        break;
    }
  }

  /// [callId] 这一通是在 iOS 的系统界面上接听的，要在接听之前调用。
  void useSystemAudio(String callId) {
    if (_state != CallState.incoming || _callId != callId) return;
    _systemAudio = true;
    _systemCallId = callId;
  }

  /// 拨出的通话也要经过 iOS 的系统界面。必须在拿麦克风之前：之后音频由系统激活。
  /// 旧格式的通话号、系统界面停用时也要告诉原生，让它把音频交还给 WebRTC。
  Future<void> _startSystemOutgoing(CallSignaling call) async {
    if (_mediaPlatform.isDesktop ||
        defaultTargetPlatform != TargetPlatform.iOS) {
      return;
    }
    // 等答复时就可能挂断，先记下
    _systemCallId = call.callId;
    final accepted =
        await _alert.startOutgoing(call.callId, call.remoteUserId);
    if (_call != call) return;
    _systemAudio = accepted && isSystemCallId(call.callId);
    // 可能只是没等到答复：收掉系统里的这一通，否则音频会一直等系统激活
    if (!_systemAudio) {
      _systemCallId = null;
      unawaited(_alert.end(call.callId, SystemCallEndReason.failed));
    }
  }

  /// 接通了系统却一直没有激活音频（中途拒绝了这通等）：退出系统通话，自己来，不能没有声音。
  void _watchSystemAudio(CallSignaling call) {
    _systemAudioTimer?.cancel();
    if (!_systemAudio || _systemAudioActive) return;
    _systemAudioTimer = Timer(_systemAudioTimeout, () async {
      if (_call != call || _systemAudioActive) return;
      _logger.w('[Call] 系统没有激活音频，改由应用自己管理');
      _systemAudio = false;
      _systemCallId = null;
      // 不属于任何系统通话的编号：原生收到后把音频交还给 WebRTC
      await _alert.connected('');
      if (_call != call) return;
      await _configureCallAudioSession(force: true);
      await _applyAudioRoute(force: true);
    });
  }

  /// 切换扬声器。电脑上不起作用，换扬声器用 [selectSpeaker]。
  void toggleSpeaker() {
    if (_mediaPlatform.isDesktop) return;
    _isSpeakerOn = !_isSpeakerOn;
    _applyAudioRoute();
    _logger.i('扬声器: $_isSpeakerOn');
  }

  // ============= 信令处理 =============

  void _handleCallAnswer(WsMessage msg) async {
    final call = _call;
    final content = msg.ciphertext;
    // outgoing（还没振铃）或 ringing（对方已振铃）都可以接收 answer
    if (call == null ||
        content == null ||
        (_state != CallState.outgoing && _state != CallState.ringing)) {
      return;
    }

    try {
      final String sdp;
      try {
        sdp = await call.acceptAnswer(content);
      } on CallSignalFormatException {
        if (_call != call) return;
        _logger.w('[Call] answer 的格式与本通电话不一致');
        // 密文通话收到明文 answer：不能接通，也不退回明文。
        // 明文通话收到密文 answer 不可能来自对方（对方跟随 offer），忽略
        if (call.encrypted) _abortCall(call, CallNotice.peerUpgradeRequired);
        return;
      } on E2eeDtlsFingerprintException {
        rethrow;
      } on E2eeException catch (e) {
        // 重复、伪造或答复的是别的 offer。忽略并继续等，否则塞一条垃圾就能打断呼叫
        _logger.w('[Call] 忽略无效的 answer: $e');
        return;
      }
      if (_call != call) return;
      // 有效的 answer 才能停掉振铃超时
      _ringTimer?.cancel();
      _peerAnswered(call);

      if (call.encrypted) {
        final reveal = await call.createSasReveal();
        if (_call != call) return;
        _sendSignal(call, WsMessageType.callSas, reveal);
        _security.value =
            CallSecurity(CallSecurityPhase.emojiReady, call.emoji);
      }

      await _negotiate(_peerConnection!
          .setRemoteDescription(RTCSessionDescription(sdp, 'answer')));
      await _flushPendingIceCandidates(call);
      if (_call != call) return;
      _recordDiag(
          event: 'answer_received', stage: 'signaling', important: true);

      await _onCallConnected(call);

      _logger.i('对方已接听');
    } catch (e) {
      if (_call != call) return;
      _logger.e('处理 Answer 失败', error: e);
      final notice = _noticeFor(e);
      final failure = _failureFor(e);
      if (notice != null) {
        _abortCall(call, notice);
      } else {
        // 对方已经接通，要告诉它
        _hangup(CallEndReason.error, failure: failure);
      }
    }
  }

  /// 主叫接受 answer 之后、setRemoteDescription 之前。对方没有声明支持视频时，
  /// 摄像头在这里停掉，这通电话里不会再有视频。
  void _peerAnswered(CallSignaling call) {
    final wantedVideo = _videoState.value.intent == CallMedia.video;
    final supportsVideo = call.answerSupportsVideo;
    _media?.peerAnswered(supportsVideo: supportsVideo);
    if (wantedVideo && !supportsVideo) {
      _videoNotice.value = CallVideoNotice.peerUnsupported;
    } else {
      _clearVideoNotice(const {CallVideoNotice.peerMayNotSupport});
    }
  }

  void _clearVideoNotice(Set<CallVideoNotice> which) {
    if (which.contains(_videoNotice.value)) _videoNotice.value = null;
  }

  /// 因安全原因中止：通知对方挂断，本机提示原因。
  void _abortCall(CallSignaling call, CallNotice notice) {
    _sendSignal(call, WsMessageType.callHangup);
    _endCall(CallEndReason.error, notice: notice);
  }

  void _handleCallSas(WsMessage msg) async {
    final call = _call;
    final content = msg.ciphertext;
    if (call == null || content == null) return;

    try {
      await call.acceptSas(content);
    } on E2eeContextMismatchException catch (e) {
      if (_call != call) return;
      _logger.w('[Call] call_sas 核对失败: $e');
      if (e.field == 'sas_commit') {
        _abortCall(call, CallNotice.securityCheckFailed);
      }
      return;
    } catch (e) {
      // 重复、伪造、顺序不对或格式不同。一直没有有效的，由超时提示
      _logger.w('[Call] 忽略无效的 call_sas: $e');
      return;
    }
    if (_call != call) return;
    _sasTimer?.cancel();
    _security.value = CallSecurity(CallSecurityPhase.emojiReady, call.emoji);
  }

  void _handleIceCandidate(WsMessage msg) {
    final call = _call;
    final content = msg.ciphertext;
    if (call == null || content == null) return;
    unawaited(_receiveIce(call, content));
  }

  Future<void> _receiveIce(CallSignaling call, String content) async {
    try {
      final CallIceCandidate? ice;
      try {
        ice = await call.openIce(content);
      } on CallSignalFormatException {
        _logger.w('[Call] 忽略格式不一致的 ICE 候选');
        return;
      } on E2eeException catch (e) {
        _logger.w('[Call] 忽略无效的 ICE 候选: $e');
        return;
      }
      if (_call != call) return;
      if (ice == null) {
        _logger.d('[Call] 忽略重复或超出上限的 ICE 候选');
        return;
      }
      final candidateStr = ice.candidate;
      final candidate =
          RTCIceCandidate(candidateStr, ice.sdpMid, ice.sdpMLineIndex);

      final typeMatch = RegExp(r'typ (\w+)').firstMatch(candidateStr);
      final candidateType = typeMatch?.group(1) ?? 'unknown';
      _remoteCandidateTypeCounts[candidateType] =
          (_remoteCandidateTypeCounts[candidateType] ?? 0) + 1;
      _logger.i('[ICE] 收到远程候选: ${_candidateKind(candidateStr)}');

      // PeerConnection 还未创建（被叫方来电振铃阶段），先缓存
      final pc = _peerConnection;
      if (pc == null) {
        _queueRemoteCandidate(candidate, 'PC not created yet');
        return;
      }

      if (!_remoteDescriptionSet) {
        _queueRemoteCandidate(candidate, 'remote desc not ready');
        return;
      }

      await pc.addCandidate(candidate);
    } catch (e) {
      if (_call != call) return;
      // 错误原文里可能有候选地址
      _logger.e('添加 ICE 候选失败: ${e.runtimeType}');
      _recordDiag(
        event: 'remote_candidate_add_failed',
        stage: 'ice_checking',
        important: true,
        payload: {'error': '${e.runtimeType}'},
      );
    }
  }

  /// 写日志用：只留类型和传输协议。候选里有双方的公网和内网地址。
  static String _candidateKind(String candidate) {
    final type = RegExp(r'typ (\w+)').firstMatch(candidate)?.group(1);
    final protocol =
        RegExp(r'^(?:a=)?candidate:\S+ \d+ (\w+)').firstMatch(candidate);
    return 'type=${type ?? 'unknown'}, protocol=${protocol?.group(1) ?? 'unknown'}';
  }

  void _queueRemoteCandidate(RTCIceCandidate candidate, String why) {
    if (_pendingRemoteCandidates.length >= kMaxPendingCallIce) {
      _logger.w('[Call] 暂存的 ICE 候选已满，丢弃');
      return;
    }
    _pendingRemoteCandidates.add(candidate);
    _logger.d(
        '[Call] ICE candidate queued ($why), queue=${_pendingRemoteCandidates.length}');
  }

  /// setRemoteDescription 完成后调用。
  Future<void> _flushPendingIceCandidates(CallSignaling call) async {
    final pc = _peerConnection;
    if (_call != call || pc == null) return;
    _remoteDescriptionSet = true;
    if (_pendingRemoteCandidates.isEmpty) return;

    final pending = List<RTCIceCandidate>.from(_pendingRemoteCandidates);
    _pendingRemoteCandidates.clear();

    for (final candidate in pending) {
      try {
        await pc.addCandidate(candidate);
      } catch (e) {
        _logger.w('[Call] flush ICE candidate failed: ${e.runtimeType}');
      }
      if (_call != call) return;
    }
    _logger.d('[Call] flushed ${pending.length} queued ICE candidates');
  }

  /// 本端 offer / answer 已发出，放行攒着的 ICE。
  void _releaseLocalCandidates(CallSignaling call) {
    _localSdpSent = true;
    final held = List<CallIceCandidate>.from(_heldLocalCandidates);
    _heldLocalCandidates.clear();
    for (final candidate in held) {
      unawaited(_sendLocalCandidate(call, candidate));
    }
  }

  Future<void> _sendLocalCandidate(
      CallSignaling call, CallIceCandidate candidate) async {
    try {
      final content = await call.sealIce(candidate);
      if (_call != call) return;
      _sendSignal(call, WsMessageType.callIce, content);
    } catch (e) {
      _logger.w('[Call] 发送 ICE 候选失败: ${e.runtimeType}');
    }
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
    final fromServer = msg.fromUserId == null;
    if (_state == CallState.outgoing) {
      _peerMayBeOffline =
          fromServer && msg.metadata?['callee_offline'] == 1;
      _setState(CallState.ringing);
      _recordDiag(event: 'remote_ringing', stage: 'signaling');
      _logger.i(_peerMayBeOffline ? '对方可能不在线，等推送唤醒' : '对方振铃中...');
    } else if (_state == CallState.ringing &&
        _peerMayBeOffline &&
        !fromServer) {
      _peerMayBeOffline = false;
      _setState(CallState.ringing);
      _logger.i('对方振铃中...');
    }
    _updateVideoSupportHint(msg);
  }

  /// 对方可能有几台设备先后响铃，每一条都看。没有发送方的是服务器自己发的
  /// （对方没有设备在线，等推送唤醒），不能说明版本。
  void _updateVideoSupportHint(WsMessage msg) {
    if (_state != CallState.ringing ||
        msg.fromUserId == null ||
        _videoState.value.intent != CallMedia.video) {
      return;
    }
    if (msg.metadata?['video'] == 1) {
      _peerRangWithVideo = true;
      _clearVideoNotice(const {CallVideoNotice.peerMayNotSupport});
    } else if (!_peerRangWithVideo) {
      _videoNotice.value ??= CallVideoNotice.peerMayNotSupport;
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
      // 服务器的响铃计时先到时也发 offline；对方响过铃就是没人接
      _endCall(_state == CallState.ringing
          ? CallEndReason.timeout
          : CallEndReason.offline);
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
    // 对方拒绝明文来电时才说明本机版本旧；密文通话里收到这个原因没有意义
    final reason = msg.metadata?['reason'];
    if (reason == CallRejectReason.timeout) {
      // 对方响铃超时自动回绝，不是用户拒接
      _endCall(CallEndReason.timeout);
      _logger.i('对方无人接听');
      return;
    }
    final notice = switch (reason) {
      'clock_skew' => CallNotice.clockSkew,
      'upgrade_required' when _call?.encrypted == false =>
        CallNotice.selfUpgradeRequired,
      _ => null,
    };
    _endCall(CallEndReason.rejected, notice: notice);
    _logger.i('对方拒接');
  }

  /// 来电已由本账号的其他设备处理，或已超时：停止响铃，不回任何信令。
  /// call_id 已由 [shouldHandleCallSignal] 核对。
  void _handleHandledElsewhere(WsMessage msg) {
    final reason = msg.metadata?['reason'];
    // 两台几乎同时接听，本机的 answer 晚到：服务器只通知没抢到的那台，不结束就停在无声的通话页。
    // 媒体连通之后主叫一定是在和本机通话，通知不能再挂断它
    final lostRace = _state == CallState.connected &&
        !_isOutgoing &&
        !_mediaConnected &&
        reason == 'answered';
    // 点了接听但 answer 还没发出时仍是来电中，照样停下
    if (_state != CallState.incoming && !lostRace) {
      _logger.w('[Call] 忽略 call_handled_elsewhere: state=${_state.name}');
      return;
    }
    _recordDiag(
      event: 'handled_elsewhere',
      stage: 'signaling',
      important: true,
      payload: {'reason': reason},
    );
    switch (reason) {
      case 'answered':
        _endCall(CallEndReason.hangup, notice: CallNotice.answeredElsewhere);
      case 'timeout':
        _endCall(CallEndReason.timeout);
      default:
        // 在其他设备上拒接。不用 rejected：它的提示是「对方拒接」
        _endCall(CallEndReason.hangup);
    }
    _logger.i('来电已在其他设备处理: reason=$reason');
  }

  // ============= 内部方法 =============

  /// 期间通话已结束时返回 null，不碰当前通话的字段。
  Future<RTCPeerConnection?> _createPeerConnection(
      CallSignaling call, CallMediaController media) async {
    _recordDiag(event: 'pc_create_start', stage: 'call_setup');
    final resolvedIceServers = await _resolveIceServers();
    if (_call != call) return null;
    final config = {
      'iceServers': resolvedIceServers,
      'sdpSemantics': 'unified-plan',
      if (AppConfig.forceRelayOnly) 'iceTransportPolicy': 'relay',
      ...media.connectionOptions,
    };

    final pc = await _newPeerConnection(config);
    if (_call != call) {
      await pc.close();
      return null;
    }
    _peerConnection = pc;
    _recordDiag(
      event: 'pc_created',
      stage: 'call_setup',
      payload: {
        'ice_server_count': resolvedIceServers.length,
        'force_relay_only': AppConfig.forceRelayOnly,
      },
    );
    // 里面有中继的用户名和密码，只记地址
    _logger.i('WebRTC ICE servers: '
        '${[for (final s in resolvedIceServers) s['urls'] ?? s['url']]}');
    _logger.i('[Call] force relay only: ${AppConfig.forceRelayOnly}');

    // 监听 ICE 候选
    pc.onIceCandidate = (RTCIceCandidate candidate) {
      if (_call != call) return;
      final c = candidate.candidate ?? '';
      // 提取候选类型用于诊断（host / srflx / relay）
      final typeMatch = RegExp(r'typ (\w+)').firstMatch(c);
      final candidateType = typeMatch?.group(1) ?? 'unknown';
      _localCandidateTypeCounts[candidateType] =
          (_localCandidateTypeCounts[candidateType] ?? 0) + 1;
      _logger.i('[ICE] 本地候选: ${_candidateKind(c)}');

      if (c.isEmpty) return; // 收集结束的标记，对端用不到
      final local = CallIceCandidate(
        candidate: c,
        sdpMid: candidate.sdpMid,
        sdpMLineIndex: candidate.sdpMLineIndex,
      );
      if (_localSdpSent) {
        unawaited(_sendLocalCandidate(call, local));
      } else {
        _heldLocalCandidates.add(local);
      }
    };

    // ICE 收集完毕
    pc.onIceGatheringState = (RTCIceGatheringState state) {
      if (_call != call) return;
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
    pc.onTrack = (RTCTrackEvent event) {
      if (_call != call || media.handleTrack(event)) return;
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
    pc.onConnectionState = (RTCPeerConnectionState state) {
      if (_call != call) return;
      _logger.i('PeerConnection 状态: $state');
      _recordDiag(
        event: 'pc_state',
        stage: 'transport',
        payload: {'state': state.toString()},
      );
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _mediaConnected = true;
        _mediaTimer?.cancel();
        media.mediaConnected();
        _disconnectTimer?.cancel();
        _disconnectTimer = null;
        _reconnecting.value = false;
        return;
      }

      if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        // 已建立通话后，disconnected 在移动网络切换时非常常见，不直接挂断
        if (_state == CallState.connected) {
          _logger.w('[Call] 连接状态变为 disconnected，等待 ICE 自恢复');
          _waitForReconnect(call);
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
        // 已建立通话后 failed 也可能恢复，先不挂断
        if (_state == CallState.connected) {
          _logger.w('[Call] 连接状态 failed（已接通），保持通话态等待恢复');
          _waitForReconnect(call);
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

    pc.onIceConnectionState = (RTCIceConnectionState state) {
      if (_call != call) return;
      _logger.i('ICE 连接状态: $state');
      final stateStr = state.toString();
      if (stateStr.contains('Checking')) {
        _iceCheckingStartedAt ??= DateTime.now();
      }
      if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        // 断线计时不在这里取消：ICE 通了而加密通道没恢复，仍然没有声音
        _mediaConnected = true;
        _mediaTimer?.cancel();
        media.mediaConnected();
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
    return pc;
  }

  /// 接通后断线。已经在等的不重新计时：disconnected 之后通常还会变成 failed。
  void _waitForReconnect(CallSignaling call) {
    _reconnecting.value = true;
    _disconnectTimer ??= Timer(kCallReconnectTimeout, () {
      if (_call != call) return;
      _logger.w('[Call] 断线超过 ${kCallReconnectTimeout.inSeconds} 秒，结束通话');
      _endForNetworkLoss(call);
    });
  }

  void _endForNetworkLoss(CallSignaling call) {
    if (!call.isOutgoing && !_mediaConnected) {
      // 可能是另一台设备抢先接听、通知没收到。这时发挂断会断掉那台正在进行的通话；
      // 真是这台接的，主叫也会因为没连通自己结束
      _endCall(CallEndReason.error, failure: CallFailure.networkLost);
      return;
    }
    // 对方可能还连着服务器，告诉它；发不出去时它自己也会超时
    _hangup(CallEndReason.error, failure: CallFailure.networkLost);
  }

  /// 通话中当前的音量 0～1，取自己和对方里较大的那个；没接通或取不到返回 null。
  /// 只给通话页画波形用。
  Future<double?> readAudioLevel() async {
    final pc = _peerConnection;
    if (pc == null || _state != CallState.connected) return null;
    try {
      return audioLevelFromStats(await pc.getStats(), muted: _isMuted);
    } catch (_) {
      return null; // 正在挂断时连接可能已关闭
    }
  }

  /// 从 WebRTC 统计里取音量。media-source 是麦克风采到的（静音时不算），
  /// inbound-rtp 是对方的声音。
  @visibleForTesting
  static double? audioLevelFromStats(List<StatsReport> stats,
      {required bool muted}) {
    double? level;
    for (final report in stats) {
      if (report.type != 'inbound-rtp' &&
          (report.type != 'media-source' || muted)) {
        continue;
      }
      final raw = report.values['audioLevel'];
      final value = raw is num ? raw.toDouble() : double.tryParse('$raw');
      if (value != null && (level == null || value > level)) level = value;
    }
    return level;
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
          };
        }
        if (values['type'] == 'local-candidate' ||
            values['type'] == 'remote-candidate') {
          final id = (values['id'] ?? '').toString();
          // 只留类型和协议，不留地址和端口
          if (id.isNotEmpty) {
            candidateByID[id] = {
              'candidate_type': values['candidateType'],
              'protocol': values['protocol'],
            };
          }
        }
      }
      if (selectedPair != null) {
        final payload = {
          'local_candidate':
              candidateByID['${selectedPair['local_candidate_id']}'],
          'remote_candidate':
              candidateByID['${selectedPair['remote_candidate_id']}'],
        };
        _logger.i('[ICE] 选中的候选对: $payload');
        _recordDiag(
          event: 'selected_candidate_pair',
          stage: 'ice_checking',
          payload: payload,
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
    // 音频会话和听筒、外放只有手机才有（方案 5.3）
    if (_mediaPlatform.isDesktop || _systemAudio) return;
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

  Future<void> _applyAudioRoute({bool force = false}) {
    if (_mediaPlatform.isDesktop) return Future.value();
    final call = _call;
    return _audioRoute = _audioRoute.then((_) async {
      if (call == null || _call != call) return;
      final speaker = _isSpeakerOn;
      if (!force && _lastAppliedSpeakerState == speaker) return;
      try {
        await _mediaPlatform.setSpeakerphoneOn(speaker);
        if (_call == call) _lastAppliedSpeakerState = speaker;
        _logger.i('[Call] audio route speaker=$speaker');
      } catch (e) {
        _logger.w('[Call] 设置音频路由失败: $e');
        // 没切成就退回实际的状态，除非用户又按了一次
        final actual = _lastAppliedSpeakerState;
        if (_call == call && _isSpeakerOn == speaker && actual != null) {
          _isSpeakerOn = actual;
        }
      }
    });
  }

  CallVideoStatsWatcher? _videoStats;

  /// 记下视频实际收发的情况。对方只看到一张不动的画面时，光看连接状态看不出来。
  void _watchVideo(CallSignaling call) {
    _videoStats?.stop();
    _videoStats = CallVideoStatsWatcher(
      read: () async {
        final video = _videoState.value;
        if (_call != call ||
            !(video.remoteCamera || video.localCamera == CallCameraState.on)) {
          return null;
        }
        final stats = await _peerConnection?.getStats();
        return _call == call ? stats : null;
      },
      report: (stats, {required stalled}) => _recordDiag(
        event: stalled ? 'video_stalled' : 'video_stats',
        stage: 'video',
        important: true,
        payload: stats,
      ),
    )..start();
  }

  Future<void> _onCallConnected(CallSignaling call) async {
    // 兜底取消振铃超时，避免已接通后被旧计时器误挂断
    _ringTimer?.cancel();
    final alreadyLost = _disconnectTimer != null;
    _disconnectTimer?.cancel();
    _disconnectTimer = null;

    _preparation.value = CallPreparation.none;
    _setState(CallState.connected);
    if (alreadyLost) _waitForReconnect(call);
    if (!_mediaConnected) {
      _mediaTimer = Timer(kCallMediaConnectTimeout, () {
        if (_call != call || _mediaConnected) return;
        _logger.w('[Call] 接通后媒体一直没有连通，结束通话');
        _endForNetworkLoss(call);
      });
    }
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
    _watchVideo(call);
    if (call.encrypted && !call.isOutgoing) {
      _sasTimer = Timer(kCallSasTimeout, () {
        if (_call != call) return;
        _logger.w('[Call] 没有收到有效的 call_sas');
        _security.value = const CallSecurity(CallSecurityPhase.sasMissing);
      });
    }
    unawaited(_alert.connected(call.callId));
    _watchSystemAudio(call);
    // 接通后再强制切一次通话音频会话，避免铃声播放器覆盖会话模式
    await _configureCallAudioSession();
    if (_call != call) {
      if (_state == CallState.idle) _deactivateAudioSession();
      return;
    }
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

  /// 让界面收到一个状态事件，不改动服务本身。
  @visibleForTesting
  void debugEmit(CallStateEvent event) => _stateController.add(event);

  void _setState(CallState newState) {
    _state = newState;
    _stateController.add(CallStateEvent(
      state: newState,
      callId: _callId,
      remoteUserId: _remoteUserId,
      peerMayBeOffline: newState == CallState.ringing && _peerMayBeOffline,
    ));
  }

  void _startRingTimer() {
    _ringTimer?.cancel();
    _ringTimer = Timer(
      const Duration(seconds: AppConfig.callRingTimeout),
      () {
        if (_state == CallState.outgoing || _state == CallState.ringing) {
          _hangup(CallEndReason.timeout);
        } else if (_state == CallState.incoming) {
          // 没人接，不是用户拒接
          _sendReject(_remoteUserId!, _callId ?? '', CallRejectReason.timeout);
          _endCall(CallEndReason.timeout);
        }
      },
    );
  }

  void _endCall(CallEndReason reason,
      {CallNotice? notice, CallFailure? failure}) {
    final hadActiveCall = _state != CallState.idle ||
        _peerConnection != null ||
        _localStream != null ||
        _remoteUserId != null;
    if (!hadActiveCall) {
      _logger.d('[Call] _endCall ignored, no active call context');
      return;
    }

    final call = _call;
    if (call != null) _markRungHandled(call);
    final systemCallId = _systemCallId;
    _systemCallId = null;
    if (systemCallId != null) {
      unawaited(_alert.end(systemCallId,
          systemEndReason(reason, notice: notice, failure: failure)));
    }
    _systemAudio = false;
    _systemAudioActive = false;
    _systemAudioTimer?.cancel();
    unawaited(_alert.setBusy(false));
    final prevState = _state;
    _call = null;
    // 先改状态：下面几个可监听的值一变，界面就会来读
    _state = CallState.idle;
    _preparation.value = CallPreparation.none;
    _reconnecting.value = false;
    _security.value = const CallSecurity(CallSecurityPhase.none);
    _ringTimer?.cancel();
    _sasTimer?.cancel();
    _mediaTimer?.cancel();
    _videoStats?.stop();
    _videoStats = null;
    _disconnectTimer?.cancel();
    _disconnectTimer = null;

    // 先停摄像头，再关闭 PeerConnection。清空之前先取通话类型
    final wasVideo = _videoState.value.isVideoCall;
    _closeMedia();
    _peerConnection?.close();
    _peerConnection = null;

    // 停止本地媒体流
    _localStream?.getTracks().forEach((track) => track.stop());
    _localStream?.dispose();
    _localStream = null;

    // 清理远程流
    _remoteStream = null;
    _remoteStreamController.add(null);

    _pendingRemoteCandidates.clear();
    _heldLocalCandidates.clear();
    _remoteDescriptionSet = false;
    _localSdpSent = false;
    _answering = false;
    _mediaConnected = false;

    final hadConnected = _wasConnected;
    final setupMs = _elapsedMs(_callInitTime);
    final connectedSeconds = callDuration;
    final outgoing = _isOutgoing;

    _callStartTime = null;
    _isMuted = false;
    _isSpeakerOn = false;
    _lastAppliedSpeakerState = null;
    _audioRoute = Future.value();
    _stateController.add(CallStateEvent(
      state: CallState.ended,
      callId: _callId,
      remoteUserId: _remoteUserId,
      endReason: reason,
      durationSeconds: connectedSeconds,
      wasConnected: hadConnected,
      isOutgoing: outgoing,
      notice: notice,
      failure: failure,
      isVideoCall: wasVideo,
      peerRang: prevState == CallState.ringing || hadConnected,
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
    if (_mediaPlatform.isDesktop) return;
    // 没启用过就不用停。iOS 上还会有害：audio_session 没配置过时会先切成播放类别，
    // 响着的铃声不再理会静音开关，正在录的语音也会失效。
    // 安卓照常停：要归还铃声、回铃音占用的音频焦点
    if (!_audioSessionActive && defaultTargetPlatform == TargetPlatform.iOS) {
      return;
    }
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
    _noticeController.close();
  }

  int _elapsedMs(DateTime? startAt) {
    if (startAt == null) return 0;
    return DateTime.now().difference(startAt).inMilliseconds;
  }

  /// [callId] 缺省是当前这通。
  void _recordDiag({
    required String event,
    required String stage,
    bool important = false,
    Map<String, dynamic>? payload,
    String? callId,
  }) {
    final id = callId ?? _callId;
    if (id == null || id.isEmpty) return;
    _diagService.record(
      callId: id,
      event: event,
      stage: stage,
      important: important,
      payload: payload,
    );
  }
}
