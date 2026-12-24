// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCVideoRenderer;

import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../services/call_control.dart';
import '../../../services/call_media.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../../services/keep_awake.dart';
import '../../../services/message_service.dart';
import '../../../services/ringtone_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/sync/sync_coordinator.dart';
import '../../i18n/app_text.dart';
import 'call_security_view.dart';
import 'call_video_view.dart' show CallViewLayout;

/// 一通电话的界面逻辑：铃声、计时、按钮、视频和提示、亮屏、通话记录。
///
/// 不依赖页面，手机整页和电脑浮层共用。一个控制器只管一通，结束后不再理会别的来电。
/// 浮层收起、展开时要留着同一个控制器；[dispose] 不会挂断电话。
class CallSessionController extends ChangeNotifier {
  /// 视频提示停留多久。
  static const noticeDuration = Duration(seconds: 6);

  final int contactId;
  final bool isOutgoing;

  /// 拨出时要不要开视频，来电不看这个。通话中的状态见 [video]。
  final bool startsWithVideo;

  /// 用户点了「视频接听」，该打开摄像头了：界面先给出第一次的说明，返回是否继续。
  final Future<bool> Function()? onConfirmCamera;

  /// 刚结束时调用一次，用来显示提示，文字见 [endMessage]。
  final void Function(CallStateEvent event)? onEnded;

  /// 该收起通话界面了：结束 1.5 秒后，或结束后又点了挂断。可能不止一次。
  /// 直接在计时器里调用：这时不一定有下一帧，不能等。
  final VoidCallback? onClose;

  /// 通话记录发出去之后。可能在 [dispose] 之后才调用；抛出的错误会被忽略。
  final VoidCallback? onRecordSent;

  final CallService _callService;
  final RingtoneService _ringtoneService;
  final bool _playsRingback;
  final Future<void> Function(int userId, String content) _sendRecord;
  final void Function(int userId) _syncChat;
  final Future<void> Function(bool on) _keepAwake;

  /// 服务里会变、界面要跟着变的几项。
  late final Listenable _serviceState = Listenable.merge([
    _callService.security,
    _callService.audioState,
    _callService.videoState,
    _callService.localVideo,
    _callService.remoteVideo,
    _callService.videoNotice,
    _callService.preparation,
    _callService.reconnecting,
  ]);

  CallState _state = CallState.idle;
  bool _peerMayBeOffline = false;
  int _duration = 0;
  Timer? _durationTimer;
  Timer? _closeTimer;

  /// 正在显示的提示和上次看到的服务提示。
  CallVideoNotice? _notice;
  CallVideoNotice? _seenNotice;
  CallCameraResult? _cameraError;
  Timer? _noticeTimer;
  bool _awake = false;
  StreamSubscription<CallStateEvent>? _stateSub;

  /// 这通电话已经结束，之后的状态都属于别的来电。
  bool _ended = false;
  bool _disposed = false;

  CallSessionController({
    required this.contactId,
    required this.isOutgoing,
    bool video = false,
    this.onConfirmCamera,
    this.onEnded,
    this.onClose,
    this.onRecordSent,
    CallService? callService,
    RingtoneService? ringtoneService,
    bool? playsRingback,
    Future<void> Function(int userId, String content)? sendRecord,
    void Function(int userId)? syncChat,
    Future<void> Function(bool on)? keepAwake,
  })  : startsWithVideo = video,
        _keepAwake = keepAwake ?? KeepAwake.set,
        _callService = callService ?? CallService(),
        _ringtoneService = ringtoneService ?? RingtoneService(),
        // iOS 上 just_audio 回铃音可能覆盖 WebRTC 通话会话，导致接通后无声/单向
        _playsRingback = playsRingback ?? !(Platform.isIOS && !kIsWeb),
        _sendRecord = sendRecord ?? _sendRecordMessage,
        _syncChat = syncChat ?? SyncCoordinator().onPrivatePush;

  /// 小窗的位置和有没有互换，电脑浮层收起再展开时留着。
  final layout = CallViewLayout();

  /// 结束或释放时完成，只属于这通电话的弹窗据此关掉。
  Future<void> get whenEnded => _whenEnded.future;
  final _whenEnded = Completer<void>();

  CallState get state => _state;
  bool get ended => _ended;

  // 以下都直接读服务，不另存一份。结束后服务里的是下一通的，不能再读。
  bool get isMuted => !_ended && _callService.audioState.value.muted;
  bool get isSpeakerOn => !_ended && _callService.audioState.value.speakerOn;
  CallSecurity get security => _ended
      ? const CallSecurity(CallSecurityPhase.none)
      : _callService.security.value;
  CallVideoState get video =>
      _ended ? CallVideoState.none : _callService.videoState.value;
  RTCVideoRenderer? get localVideo =>
      _ended ? null : _callService.localVideo.value;
  RTCVideoRenderer? get remoteVideo =>
      _ended ? null : _callService.remoteVideo.value;

  /// 接通后断线，正在等恢复。计时照走。
  bool get reconnecting => !_ended && _callService.reconnecting.value;
  CallPreparation get _preparation =>
      _ended ? CallPreparation.none : _callService.preparation.value;

  /// 接通后的秒数。
  int get duration => _duration;

  Future<double?> readAudioLevel() => _callService.readAudioLevel();

  /// 开始监听；主叫同时拨出。只调用一次。
  void start() {
    assert(_stateSub == null && !_ended);
    _stateSub = _callService.stateStream.listen(_onStateChanged);
    if (isOutgoing) {
      _callService.makeCall(contactId, video: startsWithVideo);
      if (_playsRingback) _ringtoneService.playRingback();
    }
    // 锁屏上先接通、解锁后才打开的页面，收不到接通的事件
    if (!isOutgoing &&
        _callService.state == CallState.connected &&
        _callService.remoteUserId == contactId) {
      _state = CallState.connected;
      _duration = _callService.callDuration;
      _startDurationTimer();
    }
    // 拨出时服务的状态已经同步变过，放在后面免得在页面初始化时就通知
    _serviceState.addListener(_onServiceChanged);
    _syncNotice();
    _syncAwake();
  }

  void _onServiceChanged() {
    if (_disposed || _ended) return;
    _syncNotice();
    _syncAwake();
    notifyListeners();
    _openRequestedCamera();
  }

  /// 点「视频接听」的那一通，接通并且视频可用后打开摄像头，只试一次。
  Future<void> _openRequestedCamera() async {
    if (isOutgoing ||
        _state != CallState.connected ||
        !_callService.takeCameraRequest()) {
      return;
    }
    if (!(await onConfirmCamera?.call() ?? false)) return;
    // 看说明的时候可能已经结束
    if (_ended || _disposed) return;
    if (!_callService.confirmCameraRequest()) {
      // 切过后台：说一声为什么没开，要用户自己再点
      _show(notice: CallVideoNotice.cameraClosedOnHide);
      notifyListeners();
      return;
    }
    _onCameraResult(await _callService.setCameraEnabled(true));
  }

  /// 摄像头开着或在看对方画面时不熄屏。
  void _syncAwake() {
    final on = !_disposed &&
        (video.localCamera != CallCameraState.off || video.remoteCamera);
    if (on == _awake) return;
    _awake = on;
    unawaited(_keepAwake(on));
  }

  /// 提示停几秒就收起。「可能不支持」等服务自己撤掉，那时才有结论。
  void _syncNotice() {
    final notice = _callService.videoNotice.value;
    if (notice == _seenNotice) return;
    _seenNotice = notice;
    _show(
        notice: notice,
        stays: notice == CallVideoNotice.peerMayNotSupport ||
            notice == CallVideoNotice.cameraStopFailed);
  }

  void _show(
      {CallVideoNotice? notice, CallCameraResult? error, bool stays = false}) {
    _noticeTimer?.cancel();
    _notice = notice;
    _cameraError = error;
    if (stays || (notice == null && error == null)) return;
    _noticeTimer = Timer(noticeDuration, () {
      _notice = null;
      _cameraError = null;
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    if (!_whenEnded.isCompleted) _whenEnded.complete();
    // 结束时已经停过；这时响着的可能是下一通来电的铃声
    if (!_ended) _ringtoneService.stopAll();
    _stateSub?.cancel();
    _durationTimer?.cancel();
    _closeTimer?.cancel();
    _noticeTimer?.cancel();
    _serviceState.removeListener(_onServiceChanged);
    _syncAwake();
    super.dispose();
  }

  void _onStateChanged(CallStateEvent event) {
    if (_disposed || _ended) return;
    _state = event.state;
    _peerMayBeOffline = event.peerMayBeOffline;
    if (event.state == CallState.ended) {
      _ended = true;
      if (!_whenEnded.isCompleted) _whenEnded.complete();
      _noticeTimer?.cancel();
      _syncAwake();
    }
    notifyListeners();

    if (event.state == CallState.connected) {
      // 接通后停止回铃音
      _ringtoneService.stopAll();
      // 铃声播放器可能覆盖 iOS 音频会话，停止后再确保一次通话路由
      _callService.ensureInCallAudioReady();
      _startDurationTimer();
      _openRequestedCamera();
    }

    if (event.state == CallState.ended) {
      _stateSub?.cancel();
      _ringtoneService.stopAll();
      _durationTimer?.cancel();

      // 发送通话记录消息（由发起方发送，避免双方重复）
      if (event.remoteUserId != null && event.leavesRecord) {
        _record(event);
      }
      onEnded?.call(event);

      // 停一下让用户看到结果
      _closeTimer = Timer(const Duration(milliseconds: 1500), _close);
    }
  }

  void _startDurationTimer() {
    _durationTimer?.cancel();
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _duration = _callService.callDuration;
      notifyListeners();
    });
  }

  void _close() {
    _closeTimer?.cancel();
    if (!_disposed) onClose?.call();
  }

  void accept() => _callService.answerCall();

  void reject() => _callService.rejectCall();

  /// 结束后还没关掉时再点，不能挂掉别的来电，只收起界面。
  void hangup() => _ended ? _close() : _callService.hangup();

  void toggleMute() {
    if (_ended) return;
    _callService.toggleMute();
  }

  void toggleSpeaker() {
    if (_ended) return;
    _callService.toggleSpeaker();
  }

  /// 开关自己的摄像头，只能由用户的点击触发。打开之前界面要先弹过说明。
  Future<void> toggleCamera() async {
    if (_ended || _disposed) return;
    _onCameraResult(await _callService
        .setCameraEnabled(video.localCamera == CallCameraState.off));
  }

  Future<void> flipCamera() async {
    if (_ended) return;
    _onCameraResult(await _callService.switchCamera());
  }

  void _onCameraResult(CallCameraResult result) {
    if (_ended ||
        _disposed ||
        result == CallCameraResult.ok ||
        result == CallCameraResult.cancelled) {
      return;
    }
    _show(error: result);
    notifyListeners();
  }

  /// 按钮上方的提示，没有时为 null。
  String? noticeText(AppText text) {
    if (_ended) return null;
    if (_preparation == CallPreparation.awaitingMicrophone) {
      return text.t('call_allow_microphone');
    }
    final denied =
        text.t(_desktop ? 'call_camera_denied_desktop' : 'call_camera_denied');
    return switch (_cameraError) {
      CallCameraResult.permissionDenied => denied,
      CallCameraResult.failed => text.t('call_camera_failed'),
      CallCameraResult.unavailable => text.t('call_video_unavailable'),
      _ => switch (_notice) {
          null => null,
          CallVideoNotice.cameraDenied =>
            '${text.t('call_video_to_voice_no_camera')}\n$denied',
          CallVideoNotice.cameraFailed =>
            text.t('call_video_to_voice_no_camera'),
          CallVideoNotice.peerMayNotSupport =>
            text.t('call_video_maybe_unsupported'),
          CallVideoNotice.peerUnsupported =>
            text.t('call_video_unsupported_to_voice'),
          CallVideoNotice.cameraClosedOnHide =>
            text.t('call_camera_turned_off'),
          CallVideoNotice.cameraStopFailed =>
            text.t('call_camera_stop_failed'),
        },
    };
  }

  static bool get _desktop => DesktopLayout.enabled;

  /// 状态一行字，接通后是时长。
  String statusText(AppText text) => switch (_state) {
        CallState.idle => text.t('call_preparing'),
        // 还没真正拨出，或点了接听还没接起来
        CallState.outgoing ||
        CallState.incoming when _preparation != CallPreparation.none =>
          text.t('call_preparing'),
        CallState.outgoing => text.t('call_calling'),
        CallState.incoming => text.t('call_incoming'),
        CallState.ringing => text.t(
            _peerMayBeOffline ? 'call_ringing_offline' : 'call_ringing'),
        CallState.connected => formatDuration(_duration),
        CallState.ended => text.t('call_ended'),
      };

  static String formatDuration(int seconds) =>
      '${(seconds ~/ 60).toString().padLeft(2, '0')}:'
      '${(seconds % 60).toString().padLeft(2, '0')}';

  /// 结束时要提示的话和停留时间；正常挂断没有。
  static ({String message, Duration duration})? endMessage(
      CallStateEvent event, AppText text) {
    const long = Duration(seconds: 4);
    // 更具体的原因先看：麦克风没有响应时服务同时会带「没有权限」的提示
    final failure = event.failure;
    if (failure != null) {
      return (
        message: text.t(switch (failure) {
          CallFailure.microphoneTimeout => 'call_microphone_timeout',
          CallFailure.setupTimeout => 'call_setup_timeout',
          CallFailure.networkLost => 'call_network_lost',
        }),
        duration: long,
      );
    }
    final notice = event.notice;
    if (notice != null) {
      return (message: callNoticeText(notice, text), duration: long);
    }
    final key = switch (event.endReason) {
      CallEndReason.offline => 'call_offline',
      CallEndReason.busy => 'call_busy',
      CallEndReason.rejected => 'call_rejected',
      CallEndReason.timeout => 'call_timeout',
      CallEndReason.error => 'call_error',
      CallEndReason.hangup || null => null,
    };
    if (key == null) return null;
    return (message: text.t(key), duration: const Duration(seconds: 2));
  }

  Future<void> _record(CallStateEvent event) async {
    try {
      await _sendRecord(
        event.remoteUserId!,
        jsonEncode({
          'duration': event.durationSeconds ?? 0,
          'reason': event.endReason?.name ?? 'unknown',
          'connected': event.wasConnected ?? false,
          // 语音不加，旧版本只认前面三项
          if (event.isVideoCall) 'media': 'video',
        }),
      );
      // 自己发的不会推回来，不拉一次本机就没有这条，通话页也看不到
      _syncChat(event.remoteUserId!);
      onRecordSent?.call();
    } catch (e) {
      // 通话记录消息发送失败不影响用户体验
    }
  }

  static Future<void> _sendRecordMessage(int userId, String content) async {
    final encrypted = await SignalProtocolService().encryptMessage(
      plaintext: content,
      recipientUserId: userId,
    );
    await MessageService().sendMessage(
      recipientUserId: userId,
      encryptedContent: encrypted,
      messageType: AppConfig.messageTypeCall,
    );
  }
}
