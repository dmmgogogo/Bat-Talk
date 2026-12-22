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
import 'call_security_view.dart';
import 'call_voice_wave.dart';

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

  /// 这通电话已经结束。一个页面只管一通，之后的状态都属于别的来电，不再理会。
  bool _ended = false;
  Timer? _closeTimer;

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
    // 结束时已经停过；这时响着的可能是下一通来电的铃声
    if (!_ended) _ringtoneService.stopAll();
    _stateSub?.cancel();
    _durationTimer?.cancel();
    _closeTimer?.cancel();
    _pulseController.dispose();
    super.dispose();
  }

  void _onCallStateChanged(CallStateEvent event) {
    if (!mounted || _ended) return;

    setState(() {
      _callState = event.state;
    });
    // 头像的脉动只在接通之前有
    if (event.state == CallState.connected || event.state == CallState.ended) {
      _pulseController.stop();
    }

    if (event.state == CallState.connected) {
      // 接通后停止回铃音
      _ringtoneService.stopAll();
      // 铃声播放器可能覆盖 iOS 音频会话，停止后再确保一次通话路由
      _callService.ensureInCallAudioReady();
      _startDurationTimer();
    }

    if (event.state == CallState.ended) {
      _ended = true;
      _stateSub?.cancel();
      _ringtoneService.stopAll();
      _durationTimer?.cancel();

      // 发送通话记录消息（由发起方发送，避免双方重复）
      if (event.remoteUserId != null && event.leavesRecord) {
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

      // 停一下让用户看到结果。计时器回调不在构建过程中，可以直接关，不能等下一帧：
      // 接通后页面是静止的，不一定有下一帧
      _closeTimer = Timer(const Duration(milliseconds: 1500), _close);
    }
  }

  /// 只关自己这一页：上面可能已经弹出下一通来电。
  void _close() {
    _closeTimer?.cancel();
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    route.isCurrent
        ? Navigator.of(context).pop()
        : Navigator.of(context).removeRoute(route);
  }

  /// 结束后还没关掉时再点，不能挂掉别的来电。
  void _hangup() => _ended ? _close() : _callService.hangup();

  void _toggleMute() {
    if (_ended) return;
    _callService.toggleMute();
    setState(() => _isMuted = !_isMuted);
  }

  void _toggleSpeaker() {
    if (_ended) return;
    _callService.toggleSpeaker();
    setState(() => _isSpeakerOn = !_isSpeakerOn);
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
    return Scaffold(
      backgroundColor: const Color(0xFF0A1328),
      body: SafeArea(
        child: Column(
          children: [
            // 顶部信息
            const SizedBox(height: 60),

            // 加密标识
            CallSecurityBadge(
              phase: security.phase,
              text: text,
              style: const TextStyle(fontSize: 12),
              readyKey: 'call_e2e_encrypted',
              readyColor: Colors.greenAccent.withValues(alpha: 0.7),
              neutralColor: Colors.white70,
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
            onTap: _toggleMute,
          ),
          // 挂断
          _buildCircleButton(
            icon: Icons.call_end,
            color: Colors.red,
            label: text.t('call_hangup'),
            size: 64,
            onTap: _hangup,
          ),
          // 扬声器
          _buildCircleButton(
            icon: _isSpeakerOn ? Icons.volume_up : Icons.volume_down,
            color: _isSpeakerOn
                ? Colors.white.withValues(alpha: 0.3)
                : Colors.white.withValues(alpha: 0.1),
            iconColor: _isSpeakerOn ? Colors.blue : Colors.white,
            label: text.t('call_speaker'),
            onTap: _toggleSpeaker,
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

  /// 声呐皮肤下的通话页：端到端直连提示 + 声呐环头像 + 计时 + 音量波形 + 控制。
  /// 通话状态/计时/接听挂断等逻辑全部复用现有实现，这里只是视觉呈现。
  Widget _buildSonarScreen(
      ThemeData theme, AppText text, CallSecurity security) {
    final cs = theme.colorScheme;

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: SafeArea(
        child: Column(
          children: [
            const SizedBox(height: 32),
            // 端到端直连提示
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: CallSecurityBadge(
                phase: security.phase,
                text: text,
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                readyKey: 'sonar_call_p2p',
                readyColor: cs.primary,
                neutralColor: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 28),
            // 头像 + 声呐环
            _SonarPulseRings(
              size: 132,
              color: cs.primary,
              active: _callState != CallState.connected &&
                  _callState != CallState.ended,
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
            // 校验 emoji：双方一致 = 没有中间人
            CallSasView(
              security: security,
              text: text,
              hintStyle: sonarMono(context,
                  fontSize: 11, fontWeight: FontWeight.w500),
            ),
            const SizedBox(height: 18),
            // 接通后随双方说话的音量起伏
            if (_callState == CallState.connected)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 40),
                child: CallVoiceWave(
                  readLevel: _callService.readAudioLevel,
                  color: cs.primary.withValues(alpha: 0.7),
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
            onTap: _toggleMute,
          ),
          _buildSonarControlButton(
            icon: Icons.call_end,
            background: cs.error,
            iconColor: cs.onError,
            label: text.t('call_hangup'),
            size: 68,
            onTap: _hangup,
          ),
          _buildSonarControlButton(
            icon: _isSpeakerOn ? Icons.volume_up : Icons.volume_down,
            background: cs.surfaceContainerHighest,
            iconColor: _isSpeakerOn ? cs.primary : cs.onSurface,
            label: text.t('call_speaker'),
            onTap: _toggleSpeaker,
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
/// scale 1→1.55、opacity .5→0。仅声呐通话页使用；[active] 为 false 时停下并隐藏。
class _SonarPulseRings extends StatefulWidget {
  final Widget child;
  final Color color;
  final double size;
  final bool active;

  const _SonarPulseRings({
    required this.child,
    required this.color,
    required this.size,
    required this.active,
  });

  @override
  State<_SonarPulseRings> createState() => _SonarPulseRingsState();
}

class _SonarPulseRingsState extends State<_SonarPulseRings>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2800),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _controller.repeat();
  }

  @override
  void didUpdateWidget(_SonarPulseRings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active == oldWidget.active) return;
    widget.active ? _controller.repeat() : _controller.stop();
  }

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
              if (widget.active) ...[_ring(t0), _ring(t1)],
              child!,
            ],
          );
        },
        child: widget.child,
      ),
    );
  }
}
