import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../config/app_config.dart';
import '../../../providers/message_provider.dart';
import '../../../services/call_service.dart';
import '../../../services/message_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/ringtone_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';

/// 语音通话界面
class CallScreen extends ConsumerStatefulWidget {
  final int contactId;
  final String contactName;
  final String? contactAvatar;
  final bool isOutgoing;

  const CallScreen({
    super.key,
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    required this.isOutgoing,
  });

  @override
  ConsumerState<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends ConsumerState<CallScreen>
    with SingleTickerProviderStateMixin {
  final CallService _callService = CallService();
  final RingtoneService _ringtoneService = RingtoneService();
  CallState _callState = CallState.idle;
  bool _isMuted = false;
  bool _isSpeakerOn = false;
  int _duration = 0;
  Timer? _durationTimer;
  StreamSubscription<CallStateEvent>? _stateSub;
  late AnimationController _pulseController;
  bool _isPopping = false; // 防止重复 pop

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void initState() {
    super.initState();

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    )..repeat(reverse: true);

    // 监听通话状态
    _stateSub = _callService.stateStream.listen(_onCallStateChanged);

    // 发起或准备接听
    if (widget.isOutgoing) {
      _callService.makeCall(widget.contactId);
      // iOS 上 just_audio 回铃音可能覆盖 WebRTC 通话会话，导致接通后无声/单向
      if (!(Platform.isIOS && !kIsWeb)) {
        _ringtoneService.playRingback();
      }
    }
  }

  @override
  void dispose() {
    _ringtoneService.stopAll();
    _stateSub?.cancel();
    _durationTimer?.cancel();
    _pulseController.dispose();
    super.dispose();
  }

  void _onCallStateChanged(CallStateEvent event) {
    if (!mounted) return;

    setState(() {
      _callState = event.state;
    });

    if (event.state == CallState.connected) {
      // 接通后停止回铃音
      _ringtoneService.stopAll();
      // 铃声播放器可能覆盖 iOS 音频会话，停止后再确保一次通话路由
      _callService.ensureInCallAudioReady();
      _startDurationTimer();
    }

    if (event.state == CallState.ended) {
      _ringtoneService.stopAll();
      _durationTimer?.cancel();

      // 发送通话记录消息（由发起方发送，避免双方重复）
      if (event.remoteUserId != null && event.isOutgoing == true) {
        _sendCallRecordMessage(event);
      }

      // 根据结束原因显示提示
      final reason = event.endReason;
      String? toastMsg;
      if (reason == CallEndReason.offline) {
        toastMsg = _text.t('call_offline');
      } else if (reason == CallEndReason.busy) {
        toastMsg = _text.t('call_busy');
      } else if (reason == CallEndReason.rejected) {
        toastMsg = _text.t('call_rejected');
      } else if (reason == CallEndReason.timeout) {
        toastMsg = _text.t('call_timeout');
      } else if (reason == CallEndReason.error) {
        toastMsg = _text.t('call_error');
      }

      if (toastMsg != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(toastMsg),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      }

      // 延迟关闭页面（用 addPostFrameCallback 避免 !_debugLocked）
      Future.delayed(const Duration(milliseconds: 1500), () {
        if (mounted && !_isPopping) {
          _isPopping = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) Navigator.of(context).pop();
          });
        }
      });
    }
  }

  Future<void> _sendCallRecordMessage(CallStateEvent event) async {
    try {
      final callData = jsonEncode({
        'duration': event.durationSeconds ?? 0,
        'reason': event.endReason?.name ?? 'unknown',
        'connected': event.wasConnected ?? false,
      });

      final encrypted = await SignalProtocolService().encryptMessage(
        plaintext: callData,
        recipientUserId: event.remoteUserId!,
      );

      await MessageService().sendMessage(
        recipientUserId: event.remoteUserId!,
        encryptedContent: encrypted,
        messageType: AppConfig.messageTypeCall,
      );
      ref.invalidate(conversationsProvider);
    } catch (e) {
      // 通话记录消息发送失败不影响用户体验
    }
  }

  void _startDurationTimer() {
    _durationTimer?.cancel();
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) {
        setState(() {
          _duration = _callService.callDuration;
        });
      }
    });
  }

  String _formatDuration(int seconds) {
    final min = seconds ~/ 60;
    final sec = seconds % 60;
    return '${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  String _getStatusText() {
    switch (_callState) {
      case CallState.idle:
        return _text.t('call_preparing');
      case CallState.outgoing:
        return _text.t('call_calling');
      case CallState.incoming:
        return _text.t('call_incoming');
      case CallState.ringing:
        return _text.t('call_ringing');
      case CallState.connected:
        return _formatDuration(_duration);
      case CallState.ended:
        return _text.t('call_ended');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return Scaffold(
      backgroundColor: const Color(0xFF0A1328),
      body: SafeArea(
        child: Column(
          children: [
            // 顶部信息
            const SizedBox(height: 60),

            // 加密标识
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.lock_outline,
                  size: 14,
                  color: Colors.greenAccent.withValues(alpha: 0.7),
                ),
                const SizedBox(width: 4),
                Text(
                  text.t('call_e2e_encrypted'),
                  style: TextStyle(
                    color: Colors.greenAccent.withValues(alpha: 0.7),
                    fontSize: 12,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 40),

            // 头像
            AnimatedBuilder(
              animation: _pulseController,
              builder: (context, child) {
                final isRinging = _callState == CallState.outgoing ||
                    _callState == CallState.ringing ||
                    _callState == CallState.incoming;
                final scale =
                    isRinging ? 1.0 + _pulseController.value * 0.08 : 1.0;

                return Transform.scale(
                  scale: scale,
                  child: Container(
                    width: 120,
                    height: 120,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          theme.colorScheme.primary.withValues(alpha: 0.3),
                          theme.colorScheme.secondary.withValues(alpha: 0.3),
                        ],
                      ),
                      border: Border.all(
                        color: theme.colorScheme.secondary.withValues(alpha: 0.3),
                        width: 2,
                      ),
                    ),
                    child: widget.contactAvatar != null
                        ? ClipOval(
                            child: Image.network(
                              widget.contactAvatar!,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) =>
                                  _buildAvatarText(theme),
                            ),
                          )
                        : _buildAvatarText(theme),
                  ),
                );
              },
            ),

            const SizedBox(height: 24),

            // 联系人名称
            Text(
              widget.contactName,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 24,
                fontWeight: FontWeight.w600,
              ),
            ),

            const SizedBox(height: 8),

            // 通话状态
            Text(
              _getStatusText(),
              style: TextStyle(
                color: _callState == CallState.connected
                    ? Colors.greenAccent
                    : Colors.white70,
                fontSize: 16,
              ),
            ),

            const Spacer(),

            // 控制按钮
            if (_callState == CallState.incoming)
              _buildIncomingControls(theme, text)
            else
              _buildCallControls(theme, text),

            const SizedBox(height: 60),
          ],
        ),
      ),
    );
  }

  Widget _buildAvatarText(ThemeData theme) {
    return Center(
      child: Text(
        widget.contactName.isNotEmpty
            ? widget.contactName[0].toUpperCase()
            : '?',
        style: TextStyle(
          color: theme.colorScheme.secondary,
          fontSize: 48,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  /// 来电时的控制按钮（接听 + 拒绝）
  Widget _buildIncomingControls(ThemeData theme, AppText text) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 60),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // 拒绝
          _buildCircleButton(
            icon: Icons.call_end,
            color: Colors.red,
            label: text.t('call_reject'),
            size: 64,
            onTap: () => _callService.rejectCall(),
          ),
          // 接听
          _buildCircleButton(
            icon: Icons.call,
            color: Colors.green,
            label: text.t('call_answer'),
            size: 64,
            onTap: () => _callService.answerCall(),
          ),
        ],
      ),
    );
  }

  /// 通话中的控制按钮
  Widget _buildCallControls(ThemeData theme, AppText text) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 40),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          // 静音
          _buildCircleButton(
            icon: _isMuted ? Icons.mic_off : Icons.mic,
            color: _isMuted
                ? Colors.white.withValues(alpha: 0.3)
                : Colors.white.withValues(alpha: 0.1),
            iconColor: _isMuted ? Colors.red : Colors.white,
            label: text.t('call_mute'),
            onTap: () {
              _callService.toggleMute();
              setState(() => _isMuted = !_isMuted);
            },
          ),
          // 挂断
          _buildCircleButton(
            icon: Icons.call_end,
            color: Colors.red,
            label: text.t('call_hangup'),
            size: 64,
            onTap: () => _callService.hangup(),
          ),
          // 扬声器
          _buildCircleButton(
            icon: _isSpeakerOn ? Icons.volume_up : Icons.volume_down,
            color: _isSpeakerOn
                ? Colors.white.withValues(alpha: 0.3)
                : Colors.white.withValues(alpha: 0.1),
            iconColor: _isSpeakerOn ? Colors.blue : Colors.white,
            label: text.t('call_speaker'),
            onTap: () {
              _callService.toggleSpeaker();
              setState(() => _isSpeakerOn = !_isSpeakerOn);
            },
          ),
        ],
      ),
    );
  }

  Widget _buildCircleButton({
    required IconData icon,
    required Color color,
    required String label,
    Color iconColor = Colors.white,
    double size = 56,
    required VoidCallback onTap,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        GestureDetector(
          onTap: onTap,
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color,
            ),
            child: Icon(icon, color: iconColor, size: size * 0.45),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 12,
          ),
        ),
      ],
    );
  }
}
