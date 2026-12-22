import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../main.dart' show navigatorKey;
import '../../providers/contact_avatar_seed.dart';
import '../../providers/message_provider.dart';
import '../../services/call_control.dart';
import '../../services/call_media.dart';
import '../../services/call_service.dart';
import '../../services/ringtone_service.dart';
import '../../utils/after_frame.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../screens/call/call_camera.dart';
import '../screens/call/call_device_menu.dart';
import '../screens/call/call_session_controller.dart';
import '../screens/call/call_video_view.dart';
import '../screens/call/call_voice_wave.dart';
import 'desktop_nav.dart';

/// 主窗口里正在显示的一通电话。浮层和通话条共用同一个 [controller]，收起、展开、
/// 宽窄切换都不重建它，外壳重建也不丢。
class DesktopCallSession extends ChangeNotifier {
  DesktopCallSession._({
    required this.contactId,
    required this.contactName,
    required this.contactAvatar,
    required bool isOutgoing,
    required bool video,
  }) : service = DesktopCallOverlay.serviceFactory() {
    controller = CallSessionController(
      contactId: contactId,
      isOutgoing: isOutgoing,
      video: video,
      callService: service,
      ringtoneService: DesktopCallOverlay.debugRingtone,
      onEnded: _onEnded,
      onClose: _close,
      onRecordSent: _onRecordSent,
    )..addListener(_watchDevices);
    _losses = CallDeviceLossWatcher(
        service.devices,
        (name) => showMessage(
            _text.t('call_device_lost').replaceAll('{name}', name)));
  }

  final int contactId;
  final String contactName;
  final String? contactAvatar;
  final CallService service;
  late final CallSessionController controller;
  late final CallDeviceLossWatcher _losses;
  final _closed = Completer<void>();
  bool _watching = false;

  static AppText get _text => AppText(AppLanguageNotifier.currentLanguage());

  /// 收起后只剩通话条。
  bool get expanded => _expanded;
  bool _expanded = true;

  /// 铺满整个窗口内容区，只在展开时有意义。
  bool get fullscreen => _fullscreen;
  bool _fullscreen = false;

  void expand() => _set(expanded: true);

  /// 收起时退出全屏，摄像头不关。
  void collapse() => _set(expanded: false, fullscreen: false);

  void toggleFullscreen() => _set(fullscreen: !_fullscreen);

  void _set({bool? expanded, bool? fullscreen}) {
    expanded ??= _expanded;
    fullscreen ??= _fullscreen;
    if (expanded == _expanded && fullscreen == _fullscreen) return;
    _expanded = expanded;
    _fullscreen = fullscreen;
    notifyListeners();
  }

  /// 麦克风打开之后才列设备，见 [CallDeviceMenu]。
  void _watchDevices() {
    if (_watching ||
        (controller.state != CallState.ringing &&
            controller.state != CallState.connected)) {
      return;
    }
    _watching = true;
    unawaited(service.watchDevices());
  }

  void _onEnded(CallStateEvent event) {
    if (event.failure == CallFailure.networkLost) {
      return showMessage(_text.t('call_network_lost'));
    }
    final end = CallSessionController.endMessage(event, _text);
    if (end != null) showMessage(end.message, duration: end.duration);
  }

  static void _onRecordSent() {
    final context = navigatorKey.currentContext;
    if (context == null) return;
    ProviderScope.containerOf(context, listen: false)
        .invalidate(conversationsProvider);
  }

  void showMessage(String message,
      {Duration duration = const Duration(seconds: 4),
      SnackBarAction? action}) {
    final context = navigatorKey.currentContext;
    if (context == null) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        duration: duration,
        action: action,
      ));
  }

  Future<void> toggleCamera(BuildContext context) async {
    final text = _text;
    if (service.videoState.value.localCamera != CallCameraState.off) {
      await service.setCameraEnabled(false);
      return;
    }
    if (!await confirmCameraIntro(context, text)) return;
    if (controller.ended) return;
    switch (await service.setCameraEnabled(true)) {
      case CallCameraResult.ok || CallCameraResult.cancelled:
        break;
      case CallCameraResult.unavailable:
        showMessage(text.t('call_video_unavailable'));
      case CallCameraResult.failed:
        showMessage(text.t('call_camera_failed'));
      case CallCameraResult.permissionDenied:
        showMessage(
          text.t('call_camera_denied_desktop'),
          duration: const Duration(seconds: 8),
          action: SnackBarAction(
            label: text.t('call_open_settings'),
            onPressed: () => launchUrl(Uri.parse(
                'x-apple.systempreferences:com.apple.preference.security?Privacy_Camera')),
          ),
        );
    }
  }

  void _close() {
    if (DesktopCallOverlay.current.value == this) {
      DesktopCallOverlay._current.value = null;
    }
    if (_closed.isCompleted) return;
    _closed.complete();
    _losses.dispose();
    controller.dispose();
    dispose();
  }

  CallViewState viewState(BuildContext context, AppText text) {
    final video = service.videoState.value;
    final notice = switch (service.videoNotice.value) {
      null => null,
      CallVideoNotice.cameraDenied ||
      CallVideoNotice.cameraFailed =>
        'call_video_to_voice_no_camera',
      CallVideoNotice.peerMayNotSupport => 'call_video_maybe_unsupported',
      CallVideoNotice.peerUnsupported => 'call_video_unsupported_to_voice',
      CallVideoNotice.cameraClosedOnHide => 'call_camera_turned_off',
    };
    return CallViewState(
      contactId: contactId,
      contactName: contactName,
      contactAvatar: contactAvatar,
      avatarSeed: contactAvatarSeedOf(context, contactId),
      callState: controller.state,
      statusText: controller.statusText(text),
      security: service.security.value,
      video: switch (video.availability) {
        CallVideoAvailability.unknown => CallViewVideo.unknown,
        CallVideoAvailability.available => CallViewVideo.available,
        CallVideoAvailability.temporarilyUnavailable =>
          CallViewVideo.temporarilyUnavailable,
        CallVideoAvailability.unavailable => CallViewVideo.unavailable,
      },
      localCamera: switch (video.localCamera) {
        CallCameraState.off => CallViewCamera.off,
        CallCameraState.on => CallViewCamera.on,
        // 拨出等待时已经有预览
        CallCameraState.starting => service.localVideo.value == null
            ? CallViewCamera.starting
            : CallViewCamera.on,
      },
      remoteCameraOn: video.remoteCamera,
      isMuted: service.audioState.value.muted,
      isFullscreen: fullscreen,
      notice: notice == null ? null : text.t(notice),
    );
  }

  /// 画面要跟着变的全部状态。
  late final Listenable changes = Listenable.merge([
    this,
    controller,
    service.security,
    service.videoState,
    service.videoNotice,
    service.audioState,
    service.localVideo,
    service.remoteVideo,
  ]);
}

/// Mac 主窗口里的通话浮层（方案 5.1）。会话放在这里，由 DesktopShell 显示。
class DesktopCallOverlay {
  DesktopCallOverlay._();

  @visibleForTesting
  static CallService Function() serviceFactory = CallService.new;
  @visibleForTesting
  static RingtoneService? debugRingtone;
  @visibleForTesting
  static Widget Function(RTCVideoRenderer renderer, {required bool mirror})
      videoBuilder = _video;

  static ValueNotifier<DesktopCallSession?> get current => _current;
  static final _current = ValueNotifier<DesktopCallSession?>(null);

  /// 展开显示一通电话。拨出时在这里真正拨打。
  ///
  /// 来电时电话还没有接听：浮层画出来之后调一次 [onReady]，由它去接听。
  /// 返回的 Future 在浮层消失后完成。首页没有挂载时返回 null，什么都不做。
  static Future<void>? open({
    required int contactId,
    required String contactName,
    String? contactAvatar,
    required bool isOutgoing,
    bool video = false,
    VoidCallback? onReady,
  }) {
    if (DesktopNav.masterKey.currentState == null) return null;
    // 上一通刚结束、还停在结果上
    _current.value?._close();
    final session = DesktopCallSession._(
      contactId: contactId,
      contactName: contactName,
      contactAvatar: contactAvatar,
      isOutgoing: isOutgoing,
      video: video,
    );
    _current.value = session;
    session.controller.start();
    if (onReady != null) afterNextFrame(onReady);
    return session._closed.future;
  }

  /// 首页没了（登出、登录失效）：通话已经没有地方显示，挂断并收掉。
  static void shutdown() {
    final session = _current.value;
    if (session == null) return;
    if (!session.controller.ended) session.service.endForDeviceRemoval();
    session._close();
  }

  static Widget _video(RTCVideoRenderer renderer, {required bool mirror}) =>
      RTCVideoView(renderer,
          mirror: mirror,
          objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover);
}

/// 展开的浮层。
///
/// 按钮都不接受键盘焦点：打字时按空格不能误静音。静音的快捷键是 ⇧⌘M，在外壳里处理。
class DesktopCallPanel extends ConsumerWidget {
  const DesktopCallPanel(
      {super.key, required this.session, required this.canFullscreen});

  final DesktopCallSession session;

  /// 单栏时浮层本来就铺满窗口，不显示全屏按钮。
  final bool canFullscreen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.watch(appLanguageProvider));
    final controller = session.controller, service = session.service;
    return ExcludeFocus(
      child: ListenableBuilder(
        listenable: session.changes,
        builder: (context, _) {
          final live = !controller.ended;
          final remote = service.remoteVideo.value;
          final local = service.localVideo.value;
          return CallVideoView(
            state: session.viewState(context, text),
            text: text,
            remoteVideo: remote == null
                ? null
                : DesktopCallOverlay.videoBuilder(remote, mirror: false),
            localVideo: local == null
                ? null
                : DesktopCallOverlay.videoBuilder(local, mirror: true),
            voiceWave: CallVoiceWave(
                readLevel: controller.readAudioLevel, color: Colors.white),
            actions: CallViewActions(
              onHangup: controller.hangup,
              onToggleMute: live ? controller.toggleMute : null,
              onToggleCamera:
                  live ? () => session.toggleCamera(context) : null,
              onDevices: live
                  ? (button) => showCallDeviceMenu(
                        context,
                        service: service,
                        text: text,
                        onMessage: session.showMessage,
                        anchor: (button.findRenderObject()! as RenderBox)
                            .localToGlobal(const Offset(0, -8)),
                      )
                  : null,
              onToggleFullscreen:
                  live && canFullscreen ? session.toggleFullscreen : null,
              onCollapse: live ? () => _collapse(session) : null,
            ),
          );
        },
      ),
    );
  }

  static void _collapse(DesktopCallSession session) {
    session.collapse();
    // 接着打字
    if (DesktopNav.current.value != null) {
      afterNextFrame(DesktopCommands.focusComposer.fire);
    }
  }
}

/// 收起后的通话条，同样不接受键盘焦点。
class DesktopCallBar extends ConsumerWidget {
  const DesktopCallBar({super.key, required this.session});

  final DesktopCallSession session;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.watch(appLanguageProvider));
    return ExcludeFocus(
      child: ListenableBuilder(
        listenable: session.changes,
        builder: (context, _) => CallCompactBar(
          state: session.viewState(context, text),
          text: text,
          onExpand: session.expand,
          onToggleMute: session.controller.toggleMute,
          onHangup: session.controller.hangup,
        ),
      ),
    );
  }
}
