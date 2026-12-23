import 'dart:async';
import 'package:flutter/material.dart';
import 'package:logger/logger.dart';
import '../../../platform/desktop_caps.dart';
import '../../../utils/after_frame.dart';
import '../../../utils/debug_log_buffer.dart';
import '../../../models/friend_model.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../services/call_control.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../../services/friend_service.dart';
import '../../../services/ringtone_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/sonar/skin_avatar.dart';
import 'call_security_view.dart';
import 'call_video_view.dart';
import 'start_call.dart';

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
    // 不能等弹窗关掉：切到后台时没有下一帧，弹窗关不了，会一直响
    if (event.state != CallState.incoming) _ringtoneService.stopRingtone();
    // 来电 → 立即弹窗（不用 addPostFrameCallback，避免延迟丢失来电）
    if (event.state == CallState.incoming && !_isShowing) {
      _showIncomingCallDialog(event.remoteUserId ?? 0, event.callId);
    }
    // 通话页已经推入时由它提示
    if (event.state == CallState.ended &&
        event.notice == CallNotice.answeredElsewhere &&
        (_isShowing || _openingCallScreen)) {
      _showSnackBar(callNoticeText(CallNotice.answeredElsewhere,
          AppText(AppLanguageNotifier.currentLanguage())));
    }
  }

  /// 按钮只对 [callId] 这一通有效：它结束后马上又有别的来电时，不能接错。
  void _showIncomingCallDialog(int callerUserId, String? callId) {
    final context = navigatorKey?.currentContext;
    if (context == null) return;

    _isShowing = true;
    final callerName = getFriendName(callerUserId);
    // 类型在响铃时已经定下，之后不变
    final video =
        _callService.videoState.value.intent == CallMedia.video;
    final text = AppText(AppLanguageNotifier.currentLanguage());

    _ringtoneService.playRingtone();

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _IncomingCallDialog(
        callerId: callerUserId,
        callerName: callerName,
        callerAvatar: getFriendAvatar(callerUserId),
        video: video,
        text: text,
        onAccept: () {
          if (!_isShowing) return;
          // 1. 停铃声
          _ringtoneService.stopRingtone();
          _isShowing = false;
          _openingCallScreen = true;

          // 等一帧，确保 pop 不会在导航锁期间执行
          afterNextFrame(() {
            // 先关弹窗
            if (navigatorKey?.currentState?.canPop() == true) {
              navigatorKey!.currentState!.pop();
            }

            // 再 push 通话界面（下一帧，避免同帧 pop+push 冲突）
            afterNextFrame(() {
              _openingCallScreen = false;
              // 这两帧里来电已经结束（其他设备接听、对方挂断）：
              // 通话页收不到结束事件，推出来就关不掉
              if (_callService.state != CallState.incoming ||
                  (callId != null && callId != _callService.callId)) {
                return;
              }
              final nav = navigatorKey?.currentState;
              if (nav == null) {
                _callService.answerIncoming(callId);
                return;
              }
              unawaited(presentCall(
                nav,
                CallTarget(
                  contactId: callerUserId,
                  contactName: getFriendName(callerUserId),
                  contactAvatar: getFriendAvatar(callerUserId),
                  isOutgoing: false,
                  video: video,
                ),
                onReady: () => _callService.answerIncoming(callId),
              ));
            });
          });
        },
        onReject: () {
          if (!_isShowing) return;
          _ringtoneService.stopRingtone();
          _isShowing = false;

          afterNextFrame(() {
            if (navigatorKey?.currentState?.canPop() == true) {
              navigatorKey!.currentState!.pop();
            }
          });
          _callService.rejectIncoming(callId);
        },
      ),
    ).then((_) {
      _isShowing = false;
      _ringtoneService.stopRingtone();
    });
  }

  void dispose() {
    _sub?.cancel();
    _noticeSub?.cancel();
    _ringtoneService.stopRingtone();
  }
}

/// 来电弹窗 Widget
class _IncomingCallDialog extends StatefulWidget {
  final int callerId;
  final String callerName;
  final String? callerAvatar;
  final bool video;
  final AppText text;
  final VoidCallback onAccept;
  final VoidCallback onReject;

  const _IncomingCallDialog({
    required this.callerId,
    required this.callerName,
    this.callerAvatar,
    required this.video,
    required this.text,
    required this.onAccept,
    required this.onReject,
  });

  @override
  State<_IncomingCallDialog> createState() => _IncomingCallDialogState();
}

class _IncomingCallDialogState extends State<_IncomingCallDialog> {
  StreamSubscription<CallStateEvent>? _stateSub;
  bool _dismissed = false;

  /// 格式在响铃时已经定下，之后不变。明文来电要照实标出来。
  final CallSecurityPhase _security = CallService().security.value.phase;

  @override
  void initState() {
    super.initState();
    // 监听通话状态变化，自动关闭弹窗（如对方取消呼叫）
    _stateSub = CallService().stateStream.listen((event) {
      if (event.state != CallState.incoming && mounted && !_dismissed) {
        _dismissed = true;
        // 等一帧，确保不在构建期间 pop
        afterNextFrame(() {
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
    _stateSub?.cancel();
    super.dispose();
  }

  void _choose(VoidCallback action) {
    if (_dismissed) return;
    _dismissed = true;
    action();
  }

  /// 和接听后的通话界面同一套颜色、头像和按钮，手机和电脑共用。
  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    final name = widget.callerName;
    final desktop = DesktopLayout.enabled;
    final avatar = desktop ? 104.0 : 124.0;

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.3,
      child: SafeArea(
        minimum: const EdgeInsets.all(20),
        child: Center(
          // 手机横屏放不下时整体缩小
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Material(
              borderRadius: BorderRadius.circular(28),
              clipBehavior: Clip.antiAlias,
              elevation: 16,
              child: Container(
                width: desktop ? 300 : 330,
                padding: EdgeInsets.fromLTRB(
                    24, desktop ? 54 : 62, 24, desktop ? 24 : 30),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: callWaitingColors,
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CallAvatarHalo(
                      size: avatar,
                      pulsing: true,
                      child: SkinAvatar(
                        seed: contactAvatarSeedOf(context, widget.callerId),
                        label: name.isEmpty
                            ? '?'
                            : name.characters.first.toUpperCase(),
                        size: avatar,
                        avatarUrl: widget.callerAvatar,
                      ),
                    ),
                    SizedBox(height: desktop ? 40 : 48),
                    Text(
                      name,
                      maxLines: 2,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: desktop ? 22 : 26,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      text.t(widget.video
                          ? 'call_incoming_video'
                          : 'call_incoming_voice'),
                      style: const TextStyle(color: Colors.white, fontSize: 16),
                    ),
                    const SizedBox(height: 8),
                    CallSecurityBadge(
                      phase: _security,
                      text: text,
                      style: const TextStyle(fontSize: 12),
                      readyKey: 'call_e2e_encrypted',
                      readyColor: Colors.white60,
                      neutralColor: Colors.white60,
                    ),
                    SizedBox(height: desktop ? 28 : 40),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        CallRoundButton(
                          icon: Icons.call_end_rounded,
                          label: text.t('call_reject'),
                          color: callRejectColor,
                          onTap: () => _choose(widget.onReject),
                        ),
                        CallRoundButton(
                          icon: widget.video
                              ? Icons.videocam_rounded
                              : Icons.call_rounded,
                          label: text.t('call_answer'),
                          color: callAcceptColor,
                          onTap: () => _choose(widget.onAccept),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
