import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../providers/message_provider.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/skin_avatar.dart';
import 'call_security_view.dart';
import 'call_session_controller.dart';
import 'call_voice_wave.dart';

/// 语音通话界面
class CallScreen extends ConsumerStatefulWidget {
  final int contactId;
  final String contactName;
  final String? contactAvatar;
  final bool isOutgoing;

  /// 拨的是视频，来电不用传。
  final bool video;

  const CallScreen({
    super.key,
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    required this.isOutgoing,
    this.video = false,
  });

  @override
  ConsumerState<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends ConsumerState<CallScreen>
    with SingleTickerProviderStateMixin {
  late final CallSessionController _call;
  late AnimationController _pulseController;

  @override
  void initState() {
    super.initState();

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    )..repeat(reverse: true);

    _call = CallSessionController(
      contactId: widget.contactId,
      isOutgoing: widget.isOutgoing,
      video: widget.video,
      onEnded: _showEndMessage,
      onClose: _close,
      onRecordSent: () => ref.invalidate(conversationsProvider),
    )
      ..addListener(_onCallChanged)
      ..start();
  }

  @override
  void dispose() {
    _call.dispose();
    _pulseController.dispose();
    super.dispose();
  }

  void _onCallChanged() {
    // 头像的脉动只在接通之前有
    if (_call.state == CallState.connected || _call.state == CallState.ended) {
      _pulseController.stop();
    }
    setState(() {});
  }

  void _showEndMessage(CallStateEvent event) {
    final end = CallSessionController.endMessage(
        event, AppText(ref.read(appLanguageProvider)));
    if (end == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(end.message),
        behavior: SnackBarBehavior.floating,
        duration: end.duration,
      ),
    );
  }

  /// 只关自己这一页：上面可能已经弹出下一通来电。
  void _close() {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    route.isCurrent
        ? Navigator.of(context).pop()
        : Navigator.of(context).removeRoute(route);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return ValueListenableBuilder<CallSecurity>(
      valueListenable: _call.security,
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
                final isRinging = _call.state == CallState.outgoing ||
                    _call.state == CallState.ringing ||
                    _call.state == CallState.incoming;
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
              _call.statusText(text),
              style: TextStyle(
                color: _call.state == CallState.connected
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
            if (_call.state == CallState.incoming)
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
            onTap: _call.reject,
          ),
          // 接听
          _buildCircleButton(
            icon: Icons.call,
            color: Colors.green,
            label: text.t('call_answer'),
            size: 64,
            onTap: _call.accept,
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
            icon: _call.isMuted ? Icons.mic_off : Icons.mic,
            color: _call.isMuted
                ? Colors.white.withValues(alpha: 0.3)
                : Colors.white.withValues(alpha: 0.1),
            iconColor: _call.isMuted ? Colors.red : Colors.white,
            label: text.t('call_mute'),
            onTap: _call.toggleMute,
          ),
          // 挂断
          _buildCircleButton(
            icon: Icons.call_end,
            color: Colors.red,
            label: text.t('call_hangup'),
            size: 64,
            onTap: _call.hangup,
          ),
          // 扬声器
          _buildCircleButton(
            icon: _call.isSpeakerOn ? Icons.volume_up : Icons.volume_down,
            color: _call.isSpeakerOn
                ? Colors.white.withValues(alpha: 0.3)
                : Colors.white.withValues(alpha: 0.1),
            iconColor: _call.isSpeakerOn ? Colors.blue : Colors.white,
            label: text.t('call_speaker'),
            onTap: _call.toggleSpeaker,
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
              active: _call.state != CallState.connected &&
                  _call.state != CallState.ended,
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
            // 通话计时 / 状态（复用 CallSessionController.statusText 的时长字符串）
            Text(
              _call.statusText(text),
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
            if (_call.state == CallState.connected)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 40),
                child: CallVoiceWave(
                  readLevel: _call.readAudioLevel,
                  color: cs.primary.withValues(alpha: 0.7),
                ),
              ),
            const Spacer(),
            // 底部控制（回调复用 CallSessionController）
            if (_call.state == CallState.incoming)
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
            icon: _call.isMuted ? Icons.mic_off : Icons.mic,
            background: cs.surfaceContainerHighest,
            iconColor: _call.isMuted ? cs.error : cs.onSurface,
            label: text.t('call_mute'),
            onTap: _call.toggleMute,
          ),
          _buildSonarControlButton(
            icon: Icons.call_end,
            background: cs.error,
            iconColor: cs.onError,
            label: text.t('call_hangup'),
            size: 68,
            onTap: _call.hangup,
          ),
          _buildSonarControlButton(
            icon: _call.isSpeakerOn ? Icons.volume_up : Icons.volume_down,
            background: cs.surfaceContainerHighest,
            iconColor: _call.isSpeakerOn ? cs.primary : cs.onSurface,
            label: text.t('call_speaker'),
            onTap: _call.toggleSpeaker,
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
            onTap: _call.reject,
          ),
          _buildSonarControlButton(
            icon: Icons.call,
            background: cs.primary,
            iconColor: cs.onPrimary,
            label: text.t('call_answer'),
            size: 68,
            onTap: _call.accept,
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
