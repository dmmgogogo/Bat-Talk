import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../../config/app_config.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../../services/message_service.dart';
import '../../../services/ringtone_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_text.dart';
import 'call_security_view.dart';

/// 一通电话的界面逻辑：铃声、计时、静音和扬声器、结束提示、通话记录。
///
/// 不依赖页面，手机整页和电脑浮层共用。一个控制器只管一通，结束后不再理会别的来电。
/// 浮层收起、展开时要留着同一个控制器；[dispose] 不会挂断电话。
class CallSessionController extends ChangeNotifier {
  final int contactId;
  final bool isOutgoing;

  /// 拨出时要不要开视频，来电不看这个。
  final bool video;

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

  CallState _state = CallState.idle;
  bool _isMuted = false;
  bool _isSpeakerOn = false;
  int _duration = 0;
  Timer? _durationTimer;
  Timer? _closeTimer;
  StreamSubscription<CallStateEvent>? _stateSub;

  /// 这通电话已经结束，之后的状态都属于别的来电。
  bool _ended = false;
  bool _disposed = false;

  CallSessionController({
    required this.contactId,
    required this.isOutgoing,
    this.video = false,
    this.onEnded,
    this.onClose,
    this.onRecordSent,
    CallService? callService,
    RingtoneService? ringtoneService,
    bool? playsRingback,
    Future<void> Function(int userId, String content)? sendRecord,
  })  : _callService = callService ?? CallService(),
        _ringtoneService = ringtoneService ?? RingtoneService(),
        // iOS 上 just_audio 回铃音可能覆盖 WebRTC 通话会话，导致接通后无声/单向
        _playsRingback = playsRingback ?? !(Platform.isIOS && !kIsWeb),
        _sendRecord = sendRecord ?? _sendRecordMessage;

  CallState get state => _state;
  bool get isMuted => _isMuted;
  bool get isSpeakerOn => _isSpeakerOn;
  bool get ended => _ended;

  /// 接通后的秒数。
  int get duration => _duration;

  ValueListenable<CallSecurity> get security => _callService.security;

  Future<double?> readAudioLevel() => _callService.readAudioLevel();

  /// 开始监听；主叫同时拨出。只调用一次。
  void start() {
    assert(_stateSub == null && !_ended);
    _stateSub = _callService.stateStream.listen(_onStateChanged);
    if (isOutgoing) {
      _callService.makeCall(contactId, video: video);
      if (_playsRingback) _ringtoneService.playRingback();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    // 结束时已经停过；这时响着的可能是下一通来电的铃声
    if (!_ended) _ringtoneService.stopAll();
    _stateSub?.cancel();
    _durationTimer?.cancel();
    _closeTimer?.cancel();
    super.dispose();
  }

  void _onStateChanged(CallStateEvent event) {
    if (_disposed || _ended) return;
    _state = event.state;
    if (event.state == CallState.ended) _ended = true;
    notifyListeners();

    if (event.state == CallState.connected) {
      // 接通后停止回铃音
      _ringtoneService.stopAll();
      // 铃声播放器可能覆盖 iOS 音频会话，停止后再确保一次通话路由
      _callService.ensureInCallAudioReady();
      _startDurationTimer();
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
    _isMuted = !_isMuted;
    notifyListeners();
  }

  void toggleSpeaker() {
    if (_ended) return;
    _callService.toggleSpeaker();
    _isSpeakerOn = !_isSpeakerOn;
    notifyListeners();
  }

  /// 状态一行字，接通后是时长。
  String statusText(AppText text) => switch (_state) {
        CallState.idle => text.t('call_preparing'),
        CallState.outgoing => text.t('call_calling'),
        CallState.incoming => text.t('call_incoming'),
        CallState.ringing => text.t('call_ringing'),
        CallState.connected => formatDuration(_duration),
        CallState.ended => text.t('call_ended'),
      };

  static String formatDuration(int seconds) =>
      '${(seconds ~/ 60).toString().padLeft(2, '0')}:'
      '${(seconds % 60).toString().padLeft(2, '0')}';

  /// 结束时要提示的话和停留时间；正常挂断没有。
  static ({String message, Duration duration})? endMessage(
      CallStateEvent event, AppText text) {
    final notice = event.notice;
    if (notice != null) {
      return (
        message: callNoticeText(notice, text),
        duration: const Duration(seconds: 4),
      );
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
        }),
      );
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
