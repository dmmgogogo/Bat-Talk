import 'dart:async';
import 'package:flutter/material.dart';
import 'package:logger/logger.dart';
import '../../../utils/debug_log_buffer.dart';
import '../../../models/friend_model.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../../services/friend_service.dart';
import '../../../services/ringtone_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/safety_waveform.dart';
import '../../widgets/sonar/encryption_hairline.dart';
import 'call_screen.dart';
import 'call_security_view.dart';

/// 来电弹窗管理器
class IncomingCallManager {
  static final IncomingCallManager _instance = IncomingCallManager._internal();
  factory IncomingCallManager() => _instance;
  IncomingCallManager._internal();

  final CallService _callService = CallService();
  final RingtoneService _ringtoneService = RingtoneService();
  final Logger _logger = createLogger();
  StreamSubscription<CallStateEvent>? _sub;
  StreamSubscription<RefusedCall>? _noticeSub;
  bool _isShowing = false;

  /// 点了接听、通话页还没推入。
  bool _openingCallScreen = false;

  static GlobalKey<NavigatorState>? navigatorKey;
  static final Map<int, String> _friendNameCache = {};
  static final Map<int, String?> _friendAvatarCache = {};

  static void updateFriendCache(List<Friend> friends) {
    _friendNameCache.clear();
    _friendAvatarCache.clear();
    for (final f in friends) {
      _friendNameCache[f.userId] = f.displayName;
      _friendAvatarCache[f.userId] = f.avatar;
    }
  }

  static String getFriendName(int userId) {
    final cached = _friendNameCache[userId];
    if (cached != null) return cached;
    // 使用多语言的 fallback
    final text = AppText(AppLanguageNotifier.currentLanguage());
    return text.t('call_user_fallback').replaceAll('{id}', '$userId');
  }

  static String? getFriendAvatar(int userId) {
    return _friendAvatarCache[userId];
  }

  void initialize(GlobalKey<NavigatorState> navKey) {
    navigatorKey = navKey;
    _sub?.cancel();
    _sub = _callService.stateStream.listen(_onCallState);
    _noticeSub?.cancel();
    _noticeSub = _callService.noticeStream.listen(_showNotice);
    _loadFriendCache();
  }

  Future<void> _loadFriendCache() async {
    try {
      final friends = await FriendService().getFriendList();
      updateFriendCache(friends);
      _logger.i('来电管理器: 缓存了 ${friends.length} 个好友名称');
    } catch (e) {
      _logger.w('来电管理器: 加载好友缓存失败: $e');
    }
  }

  /// 来电没有响铃就被拒绝，用提示条说明原因。
  void _showNotice(RefusedCall call) {
    final text = AppText(AppLanguageNotifier.currentLanguage());
    _showSnackBar(refusedCallText(call, getFriendName(call.fromUserId), text));
  }

  void _showSnackBar(String message) {
    final context = navigatorKey?.currentContext;
    if (context == null) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  void _onCallState(CallStateEvent event) {
    // 来电 → 立即弹窗（不用 addPostFrameCallback，避免延迟丢失来电）
    if (event.state == CallState.incoming && !_isShowing) {
      _showIncomingCallDialog(event.remoteUserId ?? 0);
    }
    // 通话页已经推入时由它提示
    if (event.state == CallState.ended &&
        event.notice == CallNotice.answeredElsewhere &&
        (_isShowing || _openingCallScreen)) {
      _showSnackBar(callNoticeText(CallNotice.answeredElsewhere,
          AppText(AppLanguageNotifier.currentLanguage())));
    }
  }

  void _showIncomingCallDialog(int callerUserId) {
    final context = navigatorKey?.currentContext;
    if (context == null) return;

    _isShowing = true;
    final callerName = getFriendName(callerUserId);
    final text = AppText(AppLanguageNotifier.currentLanguage());

    _ringtoneService.playRingtone();

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _IncomingCallDialog(
        callerName: callerName,
        text: text,
        onAccept: () {
          if (!_isShowing) return;
          // 1. 停铃声
          _ringtoneService.stopRingtone();
          _isShowing = false;
          _openingCallScreen = true;

          // 用 addPostFrameCallback 确保 pop 不会在导航锁期间执行
          WidgetsBinding.instance.addPostFrameCallback((_) {
            // 先关弹窗
            if (navigatorKey?.currentState?.canPop() == true) {
              navigatorKey!.currentState!.pop();
            }

            // 再 push 通话界面（下一帧，避免同帧 pop+push 冲突）
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _openingCallScreen = false;
              // 这两帧里来电已经结束（其他设备接听、对方挂断）：
              // 通话页收不到结束事件，推出来就关不掉
              if (_callService.state != CallState.incoming) return;
              final route = MaterialPageRoute<void>(
                builder: (_) => CallScreen(
                  contactId: callerUserId,
                  contactName: getFriendName(callerUserId),
                  contactAvatar: getFriendAvatar(callerUserId),
                  isOutgoing: false,
                ),
              );
              final nav = navigatorKey?.currentState;
              if (nav == null) {
                _callService.answerCall();
                return;
              }
              nav.push(route);
              _answerAfterTransition(route);
            });
          });
        },
        onReject: () {
          if (!_isShowing) return;
          _ringtoneService.stopRingtone();
          _isShowing = false;

          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (navigatorKey?.currentState?.canPop() == true) {
              navigatorKey!.currentState!.pop();
            }
          });
          _callService.rejectCall();
        },
      ),
    ).then((_) {
      _isShowing = false;
      _ringtoneService.stopRingtone();
    });
  }

  /// 通话页滑入动画结束后再接听。
  ///
  /// 接听要建 PeerConnection、切音频会话、开麦克风、设扬声器路由，都是原生调用；
  /// iOS 上它们和 Flutter 画帧共用主线程，放在转场中间会让滑入动画明显卡一下。
  /// 动画被打断（滑入途中被关掉等）拿不到 completed，用兜底计时保证照样接听，
  /// 和改动前「推页面后必接听」的行为一致；answerCall 自己会检查是否仍在来电状态。
  ///
  /// 不能看 push 后的「当前状态」：Hero 机制会在推入那一帧把新页面设成 offstage，
  /// 此时 route.animation 临时指向恒为 completed 的动画；所以只认之后发生的
  /// 「变成 completed」这次通知。
  void _answerAfterTransition(Route<void> route) {
    final animation = route is ModalRoute<void> ? route.animation : null;
    if (animation == null) {
      _callService.answerCall();
      return;
    }

    var answered = false;
    late final AnimationStatusListener listener;
    void answer() {
      if (answered) return;
      answered = true;
      animation.removeStatusListener(listener);
      _callService.answerCall();
    }

    listener = (status) {
      if (status == AnimationStatus.completed) answer();
    };
    animation.addStatusListener(listener);
    // 兜底时长要明显长于 iOS 滑入动画（约 500ms），慢机首帧拖长时也不至于半路开始接听。
    Future<void>.delayed(const Duration(milliseconds: 1200), answer);
  }

  void dispose() {
    _sub?.cancel();
    _noticeSub?.cancel();
    _ringtoneService.stopRingtone();
  }
}

/// 来电弹窗 Widget
class _IncomingCallDialog extends StatefulWidget {
  final String callerName;
  final AppText text;
  final VoidCallback onAccept;
  final VoidCallback onReject;

  const _IncomingCallDialog({
    required this.callerName,
    required this.text,
    required this.onAccept,
    required this.onReject,
  });

  @override
  State<_IncomingCallDialog> createState() => _IncomingCallDialogState();
}

class _IncomingCallDialogState extends State<_IncomingCallDialog>
    with SingleTickerProviderStateMixin {
  late AnimationController _anim;
  StreamSubscription<CallStateEvent>? _stateSub;
  bool _dismissed = false;

  /// 明文来电不能标成「加密」。格式在响铃时已经定下，之后不变。
  final bool _plain =
      CallService().security.value.phase == CallSecurityPhase.plain;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);

    // 监听通话状态变化，自动关闭弹窗（如对方取消呼叫）
    _stateSub = CallService().stateStream.listen((event) {
      if (event.state != CallState.incoming && mounted && !_dismissed) {
        _dismissed = true;
        // 用 addPostFrameCallback 确保不在构建期间 pop
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            final nav = Navigator.of(context, rootNavigator: true);
            if (nav.canPop()) nav.pop();
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _anim.dispose();
    _stateSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = widget.text;

    // 声呐皮肤：换成极简加密来电卡片，接听/拒绝回调复用现有实现，其它皮肤原样。
    if (isSonarSkin(context)) {
      return _buildSonarDialog(theme, text);
    }
    final badgeColor = _plain ? Colors.orange : Colors.greenAccent;

    return Center(
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          width: 300,
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: const Color(0xFF101D36),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: Colors.greenAccent.withValues(alpha: 0.2),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.5),
                blurRadius: 30,
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 加密标识
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    _plain ? Icons.lock_open : Icons.lock_outline,
                    size: 12,
                    color: badgeColor.withValues(alpha: 0.7),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    text.t(
                        _plain ? 'call_signal_plain' : 'call_encrypted_voice'),
                    style: TextStyle(
                      color: badgeColor.withValues(alpha: 0.7),
                      fontSize: 11,
                    ),
                  ),
                ],
              ),

              const SizedBox(height: 20),

              // 头像动画
              AnimatedBuilder(
                animation: _anim,
                builder: (_, __) {
                  return Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        colors: [
                          theme.colorScheme.primary.withValues(alpha: 0.3),
                          theme.colorScheme.secondary.withValues(alpha: 0.3),
                        ],
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.greenAccent.withValues(
                            alpha: 0.1 + _anim.value * 0.15,
                          ),
                          blurRadius: 20 + _anim.value * 10,
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.call,
                      color: Colors.greenAccent,
                      size: 32,
                    ),
                  );
                },
              ),

              const SizedBox(height: 16),

              Text(
                widget.callerName,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                ),
              ),

              const SizedBox(height: 4),

              Text(
                text.t('voice_call'),
                style: const TextStyle(color: Colors.white60, fontSize: 14),
              ),

              const SizedBox(height: 24),

              // 接听 / 拒绝
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  GestureDetector(
                    onTap: () {
                      if (_dismissed) return;
                      _dismissed = true;
                      widget.onReject();
                    },
                    child: Container(
                      width: 56,
                      height: 56,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.red,
                      ),
                      child: const Icon(
                        Icons.call_end,
                        color: Colors.white,
                        size: 26,
                      ),
                    ),
                  ),
                  GestureDetector(
                    onTap: () {
                      if (_dismissed) return;
                      _dismissed = true;
                      widget.onAccept();
                    },
                    child: Container(
                      width: 56,
                      height: 56,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.green,
                      ),
                      child: const Icon(
                        Icons.call,
                        color: Colors.white,
                        size: 26,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ==================== 声呐皮肤 ====================

  /// 声呐来电卡片：呼吸绿点 + 加密提示、方形头像（回声环为装饰性光环）、
  /// 身份波形、拒绝/接听。接听与拒绝仍走 widget.onAccept / widget.onReject。
  Widget _buildSonarDialog(ThemeData theme, AppText text) {
    final cs = theme.colorScheme;
    final seed = widget.callerName;
    final label =
        widget.callerName.isNotEmpty ? widget.callerName[0].toUpperCase() : '?';

    return Center(
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          width: 320,
          padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: cs.primary.withValues(alpha: 0.26)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.28),
                blurRadius: 30,
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 呼吸绿点 + 加密来电（复用 EncryptionHairline 的呼吸点）
              EncryptionHairline(
                text: text.t(
                    _plain ? 'call_signal_plain' : 'sonar_incoming_encrypted'),
                divider: false,
                padding: EdgeInsets.zero,
              ),
              const SizedBox(height: 20),
              SkinAvatar(
                seed: seed,
                label: label,
                size: 76,
                fontSize: 30,
                echoRing: true,
              ),
              const SizedBox(height: 14),
              Text(
                widget.callerName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: cs.onSurface,
                  fontSize: 19,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                text.t('call_incoming'),
                style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
              ),
              const SizedBox(height: 18),
              // 身份波形
              SafetyWaveform(
                seed: seed,
                color: cs.primary.withValues(alpha: 0.7),
                height: 30,
                strokeWidth: 1.4,
                samples: 40,
              ),
              const SizedBox(height: 22),
              // 拒绝 / 接听
              Row(
                children: [
                  Expanded(
                    child: _buildSonarActionButton(
                      icon: Icons.call_end,
                      background: cs.surfaceContainerHighest,
                      foreground: cs.error,
                      label: text.t('call_reject'),
                      onTap: () {
                        if (_dismissed) return;
                        _dismissed = true;
                        widget.onReject();
                      },
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _buildSonarActionButton(
                      icon: Icons.call,
                      background: cs.primary,
                      foreground: cs.onPrimary,
                      label: text.t('call_answer'),
                      onTap: () {
                        if (_dismissed) return;
                        _dismissed = true;
                        widget.onAccept();
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSonarActionButton({
    required IconData icon,
    required Color background,
    required Color foreground,
    required String label,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 48,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: foreground, size: 20),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                color: foreground,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
