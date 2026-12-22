import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../config/app_config.dart';
import '../../../providers/message_provider.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../../services/message_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/ringtone_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/safety_waveform.dart';
import 'call_security_view.dart';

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
      final notice = event.notice;
      if (notice != null) toastMsg = callNoticeText(notice, _text);

      if (toastMsg != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(toastMsg),
            behavior: SnackBarBehavior.floating,
            duration: Duration(seconds: notice == null ? 2 : 4),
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

    return ValueListenableBuilder<CallSecurity>(
      valueListenable: _callService.security,
      // 声呐皮肤：结构化改造为端到端直连的极简通话页，其它皮肤原样。
      builder: (context, security, _) => isSonarSkin(context)
          ? _buildSonarScreen(theme, text, security)
          : _buildDefaultScreen(theme, text, security),
    );
  }

  Widget _buildDefaultScreen(
      ThemeData theme, AppText text, CallSecurity security) {
    final plain = security.phase == CallSecurityPhase.plain;
    final badgeColor = plain ? Colors.orange : Colors.greenAccent;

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
                  plain ? Icons.lock_open : Icons.lock_outline,
                  size: 14,
                  color: badgeColor.withValues(alpha: 0.7),
                ),
                const SizedBox(width: 4),
                Text(
                  text.t(plain ? 'call_signal_plain' : 'call_e2e_encrypted'),
                  style: TextStyle(
                    color: badgeColor.withValues(alpha: 0.7),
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

            const SizedBox(height: 16),
            CallSasView(
              security: security,
              text: text,
              hintStyle: const TextStyle(color: Colors.white70, fontSize: 12),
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

  // ==================== 声呐皮肤 ====================

  /// 声呐皮肤下的通话页：端到端直连提示 + 声呐环头像 + 计时 + 身份波形 + 控制。
  /// 通话状态/计时/接听挂断等逻辑全部复用现有实现，这里只是视觉呈现。
  Widget _buildSonarScreen(
      ThemeData theme, AppText text, CallSecurity security) {
    final cs = theme.colorScheme;
    final plain = security.phase == CallSecurityPhase.plain;
    final badgeColor = plain ? Colors.orange : cs.primary;

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: SafeArea(
        child: Column(
          children: [
            const SizedBox(height: 32),
            // 端到端直连提示
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(plain ? Icons.lock_open : Icons.lock,
                      size: 14, color: badgeColor),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      text.t(plain ? 'call_signal_plain' : 'sonar_call_p2p'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: badgeColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 28),
            // 头像 + 声呐环
            _SonarPulseRings(
              size: 132,
              color: cs.primary,
              child: _buildSonarAvatar(132),
            ),
            const SizedBox(height: 18),
            // 姓名
            Text(
              widget.contactName,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: cs.onSurface,
                fontSize: 25,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 10),
            // 通话计时 / 状态（复用 _getStatusText 的时长字符串）
            Text(
              _getStatusText(),
              style: sonarMono(
                context,
                fontSize: 30,
                color: cs.primary,
                fontWeight: FontWeight.w500,
                letterSpacing: 3,
              ),
            ),
            const SizedBox(height: 12),
            // 校验 emoji：双方一致 = 没有中间人。还没得出时显示端到端加密文案。
            if (security.phase == CallSecurityPhase.pending)
              Text(
                text.t('sonar_code_verified'),
                style: sonarMono(context,
                    fontSize: 12.5, fontWeight: FontWeight.w500),
              )
            else
              CallSasView(
                security: security,
                text: text,
                hintStyle: sonarMono(context,
                    fontSize: 11, fontWeight: FontWeight.w500),
              ),
            const SizedBox(height: 18),
            // 身份波形，随心跳轻微 sweep（复用 _pulseController）
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 40),
              child: AnimatedBuilder(
                animation: _pulseController,
                builder: (context, child) => Opacity(
                  opacity: 0.65 + 0.35 * _pulseController.value,
                  child: child,
                ),
                child: SafetyWaveform(
                  seed: '${widget.contactId}-${widget.contactName}',
                  color: cs.primary.withValues(alpha: 0.6),
                  height: 46,
                  strokeWidth: 1.6,
                  samples: 64,
                ),
              ),
            ),
            const Spacer(),
            // 底部控制（回调复用现有 CallService）
            if (_callState == CallState.incoming)
              _buildSonarIncomingControls(cs, text)
            else
              _buildSonarCallControls(cs, text),
            const SizedBox(height: 28),
          ],
        ),
      ),
    );
  }

  /// 声呐头像：圆角方形，有网络头像则铺图（失败回落字母）。
  Widget _buildSonarAvatar(double size) {
    return SkinAvatar(
      seed: '${widget.contactId}-${widget.contactName}',
      label: widget.contactName.isNotEmpty
          ? widget.contactName[0].toUpperCase()
          : '?',
      size: size,
      fontSize: 46,
      avatarUrl: widget.contactAvatar,
    );
  }

  /// 通话中控制：静音 / 挂断 / 扬声器。
  Widget _buildSonarCallControls(ColorScheme cs, AppText text) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 40),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          _buildSonarControlButton(
            icon: _isMuted ? Icons.mic_off : Icons.mic,
            background: cs.surfaceContainerHighest,
            iconColor: _isMuted ? cs.error : cs.onSurface,
            label: text.t('call_mute'),
            onTap: () {
              _callService.toggleMute();
              setState(() => _isMuted = !_isMuted);
            },
          ),
          _buildSonarControlButton(
            icon: Icons.call_end,
            background: cs.error,
            iconColor: cs.onError,
            label: text.t('call_hangup'),
            size: 68,
            onTap: () => _callService.hangup(),
          ),
          _buildSonarControlButton(
            icon: _isSpeakerOn ? Icons.volume_up : Icons.volume_down,
            background: cs.surfaceContainerHighest,
            iconColor: _isSpeakerOn ? cs.primary : cs.onSurface,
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

  /// 来电时控制：拒绝 / 接听（复用现有 reject/answer 回调）。
  Widget _buildSonarIncomingControls(ColorScheme cs, AppText text) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 56),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _buildSonarControlButton(
            icon: Icons.call_end,
            background: cs.surfaceContainerHighest,
            iconColor: cs.error,
            label: text.t('call_reject'),
            size: 68,
            onTap: () => _callService.rejectCall(),
          ),
          _buildSonarControlButton(
            icon: Icons.call,
            background: cs.primary,
            iconColor: cs.onPrimary,
            label: text.t('call_answer'),
            size: 68,
            onTap: () => _callService.answerCall(),
          ),
        ],
      ),
    );
  }

  Widget _buildSonarControlButton({
    required IconData icon,
    required Color background,
    required Color iconColor,
    required String label,
    required VoidCallback onTap,
    double size = 56,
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
              color: background,
              shape: BoxShape.circle,
            ),
            child: Icon(icon, color: iconColor, size: size * 0.42),
          ),
        ),
        const SizedBox(height: 9),
        Text(label,
            style: sonarMono(context, fontSize: 10.5, fontWeight: FontWeight.w500)),
      ],
    );
  }
}

/// 声呐环：头像外围两圈向外扩散的描边方框，2.8s 循环、两圈相位差 1.4s，
/// scale 1→1.55、opacity .5→0。仅声呐通话页使用。
class _SonarPulseRings extends StatefulWidget {
  final Widget child;
  final Color color;
  final double size;

  const _SonarPulseRings({
    required this.child,
    required this.color,
    required this.size,
  });

  @override
  State<_SonarPulseRings> createState() => _SonarPulseRingsState();
}

class _SonarPulseRingsState extends State<_SonarPulseRings>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2800),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Widget _ring(double t) {
    // t ∈ [0,1)：向外扩散并淡出。
    final scale = 1.0 + t * 0.55;
    final opacity = 0.5 * (1.0 - t);
    return Opacity(
      opacity: opacity,
      child: Transform.scale(
        scale: scale,
        child: Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(36),
            border: Border.all(
              color: widget.color.withValues(alpha: 0.26),
              width: 1,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 自身仅占头像大小，缩放后的环用 Clip.none 溢出到四周空白，不挤压相邻布局。
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          final t0 = _controller.value;
          final t1 = (_controller.value + 0.5) % 1.0; // 1.4s 相位差
          return Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              _ring(t0),
              _ring(t1),
              child!,
            ],
          );
        },
        child: widget.child,
      ),
    );
  }
}
