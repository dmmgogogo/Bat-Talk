// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../main.dart' show navigatorKey;
import '../../providers/message_provider.dart';
import '../../services/call_service.dart';
import '../../services/chat_visibility.dart';
import '../../services/desktop_bridge.dart';
import '../../services/ringtone_service.dart';
import '../../utils/after_frame.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../screens/call/call_camera.dart';
import '../screens/call/call_device_menu.dart';
import '../screens/call/call_session_controller.dart';
import '../screens/call/call_session_view.dart';
import '../screens/call/call_video_view.dart';
import '../screens/call/start_call.dart';
import '../../utils/dialogs.dart';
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
      onConfirmCamera: _confirmCamera,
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
    DesktopCallOverlay._syncCover();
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

  Future<bool> _confirmCamera() async {
    final context = navigatorKey.currentContext;
    return context != null && 
        await confirmCameraIntro(context, _text,
            closeOn: controller.whenEnded);
  }

  void _onEnded(CallStateEvent event) {
    final end = CallSessionController.endMessage(event, _text);
    if (end == null) return;
    // 一直没有响应的不算：权限框多半还开着，没有拒绝
    final denied = event.notice == CallNotice.microphoneDenied &&
        event.failure == null;
    showMessage(
      end.message,
      duration: end.duration,
      // 等用户去开权限：浮层自己收起后还留着，点了按钮、划掉或打下一通才没
      persist: denied,
      action: denied
          ? ToastAction(_text.t('call_open_settings'),
              DesktopBridge.openMicrophoneSettings)
          : null,
    );
  }

  static void _onRecordSent() {
    final context = navigatorKey.currentContext;
    if (context == null) return;
    ProviderScope.containerOf(context, listen: false)
        .invalidate(conversationsProvider);
  }

  /// 收掉上一通「没有麦克风权限」的提示，没有就是 null。
  static VoidCallback? _closeDenied;

  void showMessage(String message,
      {Duration duration = const Duration(seconds: 4),
      ToastAction? action,
      bool persist = false}) {
    final context = navigatorKey.currentContext;
    if (context == null) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final toast = showToastOn(messenger, message,
        duration: duration,
        action: action,
        persist: persist,
        priority: ToastPriority.important);
    if (!persist || toast == null) return;
    void close() => toast.close();
    _closeDenied = close;
    toast.closed.then((_) {
      if (_closeDenied == close) _closeDenied = null;
    });
  }

  void _close() {
    if (DesktopCallOverlay.current.value == this) {
      DesktopCallOverlay._current.value = null;
      DesktopCallOverlay._syncCover();
    }
    if (_closed.isCompleted) return;
    _closed.complete();
    _losses.dispose();
    controller.dispose();
    dispose();
  }

}

/// Mac 主窗口里的通话浮层（方案 5.1）。会话放在这里，由 DesktopShell 显示。
class DesktopCallOverlay {
  DesktopCallOverlay._();

  @visibleForTesting
  static CallService Function() serviceFactory = CallService.new;
  @visibleForTesting
  static RingtoneService? debugRingtone;
  static ValueNotifier<DesktopCallSession?> get current => _current;
  static final _current = ValueNotifier<DesktopCallSession?>(null);

  static void _syncCover() =>
      ChatVisibility.setCallExpanded(_current.value?.expanded ?? false);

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
    DesktopCallSession._closeDenied?.call();
    final session = DesktopCallSession._(
      contactId: contactId,
      contactName: contactName,
      contactAvatar: contactAvatar,
      isOutgoing: isOutgoing,
      video: video,
    );
    _current.value = session;
    _syncCover();
    session.controller.start();
    if (onReady != null) afterNextFrame(onReady);
    return session._closed.future;
  }

  /// 电脑上的 [presentCall]，由 main.dart 接上。没有首页时退回整页。
  static Future<void> present(NavigatorState navigator, CallTarget call,
          {VoidCallback? onReady}) =>
      open(
        contactId: call.contactId,
        contactName: call.contactName,
        contactAvatar: call.contactAvatar,
        isOutgoing: call.isOutgoing,
        video: call.video,
        onReady: onReady,
      ) ??
      pushCallScreen(navigator, call, onReady: onReady);

  /// 首页没了（登出、登录失效）：通话已经没有地方显示，挂断并收掉。
  static void shutdown() {
    DesktopCallSession._closeDenied?.call();
    final session = _current.value;
    if (session == null) return;
    if (!session.controller.ended) session.service.endForDeviceRemoval();
    session._close();
  }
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
    final call = session.controller;
    return ExcludeFocus(
      child: ListenableBuilder(
        listenable: Listenable.merge([session, call]),
        builder: (context, _) {
          final live = !call.ended;
          return CallSessionView(
            call: call,
            text: text,
            contactName: session.contactName,
            contactAvatar: session.contactAvatar,
            showsSpeaker: false,
            showsFlip: false,
            isFullscreen: session.fullscreen,
            onDevices: live
                ? (button) => showCallDeviceMenu(
                      context,
                      service: session.service,
                      text: text,
                      onMessage: session.showMessage,
                      anchor: (button.findRenderObject()! as RenderBox)
                          .localToGlobal(const Offset(0, -8)),
                    )
                : null,
            onToggleFullscreen:
                live && canFullscreen ? session.toggleFullscreen : null,
            onCollapse: live ? () => _collapse(session) : null,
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
        listenable: session.controller,
        builder: (context, _) => CallCompactBar(
          state: callViewState(context, session.controller, text,
              contactName: session.contactName,
              contactAvatar: session.contactAvatar),
          text: text,
          onExpand: session.expand,
          onToggleMute: session.controller.toggleMute,
          onHangup: session.controller.hangup,
        ),
      ),
    );
  }
}
