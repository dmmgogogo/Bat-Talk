// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:logger/logger.dart';
import '../../../main.dart' as app show navigatorKey;
import '../../../platform/desktop_caps.dart';
import '../../../utils/after_frame.dart';
import '../../../utils/debug_log_buffer.dart';
import '../../../models/friend_model.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../services/call_alert_coordinator.dart';
import '../../../services/call_control.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../../services/call_wake.dart';
import '../../../services/device_identity.dart';
import '../../../services/friend_service.dart';
import '../../../services/ringtone_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../route_stack.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../../utils/dialogs.dart';
import 'call_security_view.dart';
import 'call_video_view.dart';
import 'start_call.dart';

/// 正在响的一通来电，和它自己的弹窗。
class _Ring {
  final String? callId;

  /// 导航还没有挂载时没有弹窗，挂载之后补上。
  Route<void>? dialog;
  _Ring(this.callId);
}

/// 已经决定接听、通话页还没推入的一通。
class _Opening {
  final String? callId;

  /// 在系统界面上点的接听：没有接通时要提示，应用内没有别的地方说明。
  final bool fromSystem;
  _Opening(this.callId, {this.fromSystem = false});
}

/// 来电弹窗管理器
class IncomingCallManager {
  static final IncomingCallManager _instance = IncomingCallManager._internal();
  factory IncomingCallManager() => _instance;
  IncomingCallManager._internal();

  CallService _callService = CallService();
  @visibleForTesting
  set callService(CallService service) => _callService = service;
  final RingtoneService _ringtoneService = RingtoneService();
  final Logger _logger = createLogger();
  StreamSubscription<CallStateEvent>? _sub;
  StreamSubscription<RefusedCall>? _noticeSub;
  StreamSubscription<CallPresentationChange>? _presentationSub;

  /// 正在响、等用户决定的那一通。离开来电状态时马上清掉，不等弹窗关闭：
  /// 切到后台时没有下一帧，弹窗关不了，等它的话下一通就既不响也不弹。
  _Ring? _ring;

  _Opening? _opening;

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
    // 系统来电界面上的名字从这里取，推送里没有
    CallWake().setFriendNames(_friendNameCache);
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
    _presentationSub?.cancel();
    _presentationSub = CallWake()
        .coordinator
        ?.presentationChanges
        .listen(_onPresentationChange);
    CallWake().presentAnsweredCall = openAnsweredCall;
    _loadFriendCache();
  }

  Future<void> _loadFriendCache() async {
    final userId = AuthSession.userId;
    try {
      final friends = await FriendService().getFriendList();
      if (AuthSession.userId != userId) return; // 期间换了账号
      updateFriendCache(friends);
      _logger.i('来电管理器: 缓存了 ${friends.length} 个好友名称');
    } catch (e) {
      _logger.w('来电管理器: 加载好友缓存失败: $e');
    }
  }

  /// 来电没有响铃就被拒绝，用提示条说明原因。
  void _showNotice(RefusedCall call) {
    if (call.repeated) return;
    final text = AppText(AppLanguageNotifier.currentLanguage());
    _showSnackBar(refusedCallText(call, getFriendName(call.fromUserId), text));
  }

  void _showSnackBar(String message) {
    // 冷启动被闸门拦下时还没有初始化过，用应用的
    final context = (navigatorKey ?? app.navigatorKey).currentContext;
    if (context == null) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      showToastOn(messenger, message, priority: ToastPriority.important);
    }
  }

  /// 在系统界面上点了接听，但没能接通。应用可能刚启动，等界面画出来再提示。
  void showAnswerFailed() => afterNextFrame(() => _showSnackBar(
      AppText(AppLanguageNotifier.currentLanguage()).t('call_answer_failed')));

  /// 安卓响铃途中切到后台、切回前台：系统通知和应用内来电框交接。
  void _onPresentationChange(CallPresentationChange change) {
    if (change.presentation == CallPresentation.system) {
      final ring = _ring;
      if (ring == null || ring.callId != change.callId) return;
      _stopRinging();
      afterNextFrame(() => _closeDialog(ring));
    } else if (_ring == null &&
        _opening == null &&
        _callService.state == CallState.incoming &&
        _callService.callId == change.callId) {
      _startRinging(change.remoteUserId, change.callId);
    }
  }

  void _onCallState(CallStateEvent event) {
    if (event.state == CallState.incoming) {
      // 系统界面在响，应用内不弹框、不响铃、不震动
      if (_ring == null &&
          CallWake().presentationFor(event.callId) == CallPresentation.inApp) {
        _startRinging(event.remoteUserId ?? 0, event.callId);
      }
      return;
    }
    final ring = _ring;
    _stopRinging();
    if (ring != null) afterNextFrame(() => _closeDialog(ring));
    if (event.state != CallState.ended) return;
    // 通话页已经推入时由它提示
    final opening = _opening;
    if (event.notice == CallNotice.answeredElsewhere &&
        (ring != null || opening != null)) {
      _showSnackBar(callNoticeText(CallNotice.answeredElsewhere,
          AppText(AppLanguageNotifier.currentLanguage())));
    } else if (opening != null &&
        opening.fromSystem &&
        opening.callId == event.callId &&
        event.wasConnected != true) {
      showAnswerFailed();
    }
  }

  void _startRinging(int callerUserId, String? callId) {
    final ring = _ring = _Ring(callId);
    _ringtoneService.playRingtone();
    // 立即弹窗（不用 addPostFrameCallback，避免延迟丢失来电）
    _showIncomingCallDialog(ring, callerUserId);
  }

  void _stopRinging() {
    _ring = null;
    _ringtoneService.stopRingtone();
  }

  /// 只关这一通自己的弹窗：上面可能已经是下一通的了。
  void _closeDialog(_Ring ring) {
    final route = ring.dialog;
    if (route == null || !route.isActive) return;
    route.isCurrent
        ? route.navigator!.pop()
        : route.navigator!.removeRoute(route);
  }

  /// 按钮只对 [ring] 这一通有效：它结束后马上又有别的来电时，不能接错。
  void _showIncomingCallDialog(_Ring ring, int callerUserId) {
    final context = navigatorKey?.currentContext;
    if (context == null) {
      // 导航还没有挂载：铃已经在响，挂载之后补弹
      afterNextFrame(() {
        if (_ring == ring) _showIncomingCallDialog(ring, callerUserId);
      });
      return;
    }

    // 类型和信令格式在响铃时已经定下，之后不变
    final video = _callService.videoState.value.intent == CallMedia.video;
    final route = ring.dialog = DialogRoute<void>(
      context: context,
      settings: const IndependentRoute(),
      barrierDismissible: false,
      traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
      // 安卓返回键不能关掉它：关了就没有地方接听和拒绝
      builder: (_) => PopScope(
        canPop: false,
        child: _IncomingCallDialog(
          callerId: callerUserId,
          callerName: getFriendName(callerUserId),
          callerAvatar: getFriendAvatar(callerUserId),
          video: video,
          security: _callService.security.value.phase,
          text: AppText(AppLanguageNotifier.currentLanguage()),
          onAccept: () => _accept(ring, callerUserId, video: video),
          onAcceptVideo: () =>
              _accept(ring, callerUserId, video: video, openCamera: true),
          onReject: () => _reject(ring),
        ),
      ),
    );
    navigatorKey!.currentState!.push(route).then((_) {
      // 弹窗被别的途径关掉（登出时清空页面）；这时可能已经在响下一通
      if (_ring == ring) _stopRinging();
    });
  }

  /// 接听 [ring] 这一通。[video] 是来电的类型。
  ///
  /// 默认不开摄像头，别的接听入口都用默认值。[openCamera] 只给来电框上的
  /// 「视频接听」用：必须是用户在这台设备上的那次点击，接通后才会打开摄像头。
  void _accept(_Ring ring, int callerUserId,
      {required bool video, bool openCamera = false}) {
    if (_ring != ring) return;
    _stopRinging();
    // 点的时候就登记：之后切到后台、来电结束都会作废
    if (openCamera) _callService.openCameraOnConnect(ring.callId);
    _openCall(_Opening(ring.callId), callerUserId, video: video, ring: ring);
  }

  /// 用户在系统来电界面、锁屏或通知上点了接听：接听并推出通话页，一律不开摄像头。
  /// 调用时 [callId] 已经校验通过、正在响。
  Future<void> openAnsweredCall(String callId, int remoteUserId) async {
    if (_callService.state != CallState.incoming ||
        _callService.callId != callId) {
      return;
    }
    final ring = _ring;
    if (ring != null) _stopRinging();
    // iOS 锁屏接听时没有帧，等页面就位再接的话要到解锁才接通
    final answerFirst = defaultTargetPlatform == TargetPlatform.iOS &&
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;
    _openCall(_Opening(callId, fromSystem: true), remoteUserId,
        video: _callService.videoState.value.intent == CallMedia.video,
        ring: ring,
        answered: answerFirst);
    if (answerFirst) await _callService.answerIncoming(callId);
  }

  /// 关掉 [ring] 的弹窗，推出通话页。[answered] 为假时页面就位后才接听。
  void _openCall(_Opening opening, int callerUserId,
      {required bool video, _Ring? ring, bool answered = false}) {
    _opening = opening;

    // 等一帧，确保关弹窗不会在导航锁期间执行
    afterNextFrame(() {
      if (ring != null) _closeDialog(ring);

      // 再 push 通话界面（下一帧，避免同帧 pop+push 冲突）
      afterNextFrame(() {
        if (_opening == opening) _opening = null;
        // 这之前来电已经结束（其他设备接听、对方挂断）：
        // 通话页收不到结束事件，推出来就关不掉
        final callId = opening.callId;
        final alive = _callService.state == CallState.incoming ||
            (answered && _callService.state == CallState.connected);
        if (!alive || (callId != null && callId != _callService.callId)) {
          return;
        }
        final nav = navigatorKey?.currentState;
        if (nav == null) {
          if (!answered) _callService.answerIncoming(callId);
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
          onReady:
              answered ? null : () => _callService.answerIncoming(callId),
        ));
      });
    });
  }

  void _reject(_Ring ring) {
    if (_ring != ring) return;
    _stopRinging();
    afterNextFrame(() => _closeDialog(ring));
    _callService.rejectIncoming(ring.callId);
  }

  void dispose() {
    _sub?.cancel();
    _noticeSub?.cancel();
    _presentationSub?.cancel();
    _stopRinging();
  }
}

/// 来电弹窗 Widget
class _IncomingCallDialog extends StatelessWidget {
  final int callerId;
  final String callerName;
  final String? callerAvatar;
  final bool video;

  /// 明文来电要照实标出来。
  final CallSecurityPhase security;
  final AppText text;

  /// 接听，摄像头保持关闭。
  final VoidCallback onAccept;

  /// 接听并打开摄像头，视频来电才有这个按钮。
  final VoidCallback onAcceptVideo;
  final VoidCallback onReject;

  const _IncomingCallDialog({
    required this.callerId,
    required this.callerName,
    this.callerAvatar,
    required this.video,
    required this.security,
    required this.text,
    required this.onAccept,
    required this.onAcceptVideo,
    required this.onReject,
  });

  /// 和接听后的通话界面同一套颜色、头像和按钮，手机和电脑共用。
  @override
  Widget build(BuildContext context) {
    final name = callerName;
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
                        seed: contactAvatarSeedOf(context, callerId),
                        label: name.isEmpty
                            ? '?'
                            : name.characters.first.toUpperCase(),
                        size: avatar,
                        avatarUrl: callerAvatar,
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
                        fontSize: desktop ? 20 : 26,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      text.t(video
                          ? 'call_incoming_video'
                          : 'call_incoming_voice'),
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: desktop ? TgMac.text : 16),
                    ),
                    const SizedBox(height: 8),
                    CallSecurityBadge(
                      phase: security,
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
                          onTap: onReject,
                        ),
                        CallRoundButton(
                          icon: Icons.call_rounded,
                          label: text
                              .t(video ? 'call_answer_voice' : 'call_answer'),
                          color: callAcceptColor,
                          onTap: onAccept,
                        ),
                        if (video)
                          CallRoundButton(
                            icon: Icons.videocam_rounded,
                            label: text.t('call_answer_video'),
                            color: callAcceptColor,
                            onTap: onAcceptVideo,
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
