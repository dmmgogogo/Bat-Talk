// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/desktop_caps.dart';
import '../../../providers/message_provider.dart';
import '../../../services/call_service.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../route_stack.dart';
import 'call_camera.dart';
import 'call_mini_window.dart';
import 'call_screen.dart';
import 'call_session_controller.dart';

/// 手机上正在显示的一通电话：整页的 [CallScreen]，或收起后浮在别的页面上的小窗。
///
/// 收起、展开换的只是界面，[controller] 一直是同一个，通话和摄像头都不断。
class PhoneCall {
  PhoneCall({
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    required bool isOutgoing,
    bool video = false,
    CallService? service,
  }) {
    controller = CallSessionController(
      contactId: contactId,
      isOutgoing: isOutgoing,
      video: video,
      callService: service,
      onConfirmCamera: () async {
        final context = _context;
        return context != null &&
            await confirmCameraIntro(context, _text,
                closeOn: controller.whenEnded);
      },
      onEnded: _showEndMessage,
      onClose: _close,
      onRecordSent: () {
        final context = _context;
        if (context == null) return;
        ProviderScope.containerOf(context, listen: false)
            .invalidate(conversationsProvider);
      },
    );
  }

  final int contactId;
  final String contactName;
  final String? contactAvatar;
  late final CallSessionController controller;

  /// 收起成小窗的那一通，没有就是 null。
  static ValueListenable<PhoneCall?> get minimized => _minimized;
  static final _minimized = ValueNotifier<PhoneCall?>(null);

  NavigatorState? _navigator;
  Route<void>? _route;
  OverlayEntry? _window;
  bool _started = false;
  bool _disposed = false;
  final _closed = Completer<void>();

  static AppText get _text => AppText(AppLanguageNotifier.currentLanguage());

  /// 弹窗和提示都从根导航上出，整页和小窗时都能用。
  BuildContext? get _context {
    final navigator = _navigator;
    return navigator != null && navigator.mounted ? navigator.context : null;
  }

  /// 推出整页。返回的 Future 在通话界面完全收掉之后完成，收成小窗时不算。
  (Route<void>, Future<void>) open(NavigatorState navigator) {
    // 上一通刚结束、小窗还停在结果上
    _minimized.value?._close();
    return (_push(navigator), _closed.future);
  }

  Route<void> _push(NavigatorState navigator) {
    final route = MaterialPageRoute<void>(
      settings: const IndependentRoute(),
      builder: (_) => CallScreen.session(this),
    );
    // 马上记下：收起的那一页可能还在退场，不能把这通当成它的收掉
    _route = route;
    navigator.push(route).then((_) {
      // 被别的途径关掉时也算收掉；收成小窗的除外
      if (_window == null && !_closed.isCompleted) _closed.complete();
    });
    return route;
  }

  /// 整页出现。
  void attach(BuildContext context) {
    _navigator = Navigator.of(context);
    _route = ModalRoute.of(context) as Route<void>?;
    if (_started) return;
    _started = true;
    controller.start();
  }

  /// 整页拆掉。没有收成小窗，这通的界面就没了。
  void detach(Route<void>? route) {
    // 收起后马上又点开：旧的一页退完时新的一页已经在用
    if (_window != null || _route != route) return;
    _dispose();
  }

  /// 左上角的返回按钮和安卓返回键：收成小窗。已经结束的直接关掉。
  void minimize() {
    final navigator = _navigator;
    final overlay = navigator?.overlay;
    if (controller.ended || overlay == null) return _close();
    if (_window != null) return;
    // 导航里推入新页面时，不属于路由的浮层一直排在最上面
    overlay.insert(
        _window = OverlayEntry(builder: (_) => CallMiniWindow(call: this)));
    _minimized.value = this;
    _leavePage();
  }

  /// 点小窗：回到整页。
  void expand() {
    final navigator = _navigator;
    if (_window == null || navigator == null || !navigator.mounted) return;
    if (controller.ended) return _close();
    _removeWindow();
    _push(navigator);
  }

  void _removeWindow() {
    final window = _window;
    if (window == null) return;
    _window = null;
    if (_minimized.value == this) _minimized.value = null;
    window.remove();
    window.dispose();
  }

  /// 只关自己这一页：上面可能已经弹出下一通来电。
  void _leavePage() {
    final route = _route;
    if (route == null || !route.isActive) return;
    route.isCurrent
        ? route.navigator!.pop()
        : route.navigator!.removeRoute(route);
  }

  void _close() {
    final wasMinimized = _window != null;
    _removeWindow();
    if (!_closed.isCompleted) _closed.complete();
    if (wasMinimized) {
      _dispose();
    } else {
      _leavePage();
    }
  }

  void _dispose() {
    if (_disposed) return;
    _disposed = true;
    controller.dispose();
  }

  void _showEndMessage(CallStateEvent event) {
    final end = CallSessionController.endMessage(event, _text);
    final context = _context;
    if (end == null || context == null) return;
    showToastOn(ScaffoldMessenger.of(context), end.message,
        duration: end.duration);
  }
}

/// 手机通话中不能录音、听语音：会改掉通话正在用的音频设置，双方都可能没有声音。
/// 不能时提示并返回 true。
bool refuseVoiceInCall(BuildContext context) =>
    _refuseInCall(context, 'voice_in_call');

/// 手机通话中不能再开相机（拍照、扫码）：会抢走通话正在用的摄像头。
bool refuseCameraInCall(BuildContext context) =>
    _refuseInCall(context, 'camera_in_call');

bool _refuseInCall(BuildContext context, String key) {
  if (DesktopLayout.enabled || !_callActive()) return false;
  showSnackBar(
      context, AppText(AppLanguageNotifier.currentLanguage()).t(key));
  return true;
}

bool Function() _callActive = _serviceActive;
bool _serviceActive() => CallService().state != CallState.idle;

@visibleForTesting
set debugCallActive(bool Function()? active) =>
    _callActive = active ?? _serviceActive;
