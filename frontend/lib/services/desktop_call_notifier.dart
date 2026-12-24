// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../platform/desktop_caps.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../ui/screens/call/incoming_call_overlay.dart';
import 'call_control.dart';
import 'call_service.dart';
import 'desktop_bridge.dart';
import 'ringtone_service.dart';

/// Mac 上通话和窗口、系统之间的事（方案 5.2、5.5）：不在前台时来电发通知、Dock 跳动，
/// 通话中隐藏窗口时提醒，退出前先挂断。应用内的铃声和来电框由 IncomingCallManager 负责。
///
/// 只看通话状态，不依赖任何界面：窗口隐藏时 Flutter 不画帧，弹窗里的监听可能还没建立。
/// 应用启动时由 main.dart 启动一次。
class DesktopCallNotifier {
  DesktopCallNotifier({
    CallService? service,
    RingtoneService? ringtone,
    String Function(int userId)? nameOf,
  })  : _service = service ?? CallService(),
        _ringtone = ringtone ?? RingtoneService(),
        _nameOf = nameOf ?? IncomingCallManager.getFriendName;

  static final DesktopCallNotifier instance = DesktopCallNotifier();

  final CallService _service;
  final RingtoneService _ringtone;
  final String Function(int userId) _nameOf;

  StreamSubscription<CallStateEvent>? _states;
  StreamSubscription<String>? _commands;
  AppLifecycleListener? _lifecycle;

  CallState _state = CallState.idle;
  int? _peer;

  /// 每通电话一个号，通知的 id 用它：通话服务不公开 call_id。
  int _serial = 0;

  /// 还没撤回的通知。
  String? _incomingId, _activeId;
  bool _quitting = false;

  /// 挂断后等多久再退出，让挂断信令和通话记录发出去。原生最多等 2 秒。
  static const quitDelay = Duration(milliseconds: 800);

  /// 开始监听。可以重复调用；非桌面时什么都不做。
  void start() {
    if (!DesktopCaps.isDesktop || _states != null) return;
    _states = _service.stateStream.listen(_onState);
    _commands = DesktopBridge.menuCommands.listen((name) {
      if (name == DesktopBridge.quitRequested) unawaited(_quit());
      if (name == DesktopBridge.windowHidden) _onWindowHidden();
    });
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
  }

  @visibleForTesting
  void stop() {
    _states?.cancel();
    _states = null;
    _commands?.cancel();
    _lifecycle?.dispose();
  }

  static bool _inCall(CallState s) =>
      s != CallState.idle && s != CallState.ended;

  static bool get _inForeground =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void _onState(CallStateEvent event) {
    final before = _state;
    _state = event.state;
    if (_inCall(_state) != _inCall(before)) {
      unawaited(DesktopBridge.setCallActive(_inCall(_state)));
      if (_inCall(_state)) {
        _serial++;
      }
    }
    if (_state == CallState.incoming) {
      _peer = event.remoteUserId;
      if (!_inForeground) _alertIncoming();
    } else {
      if (_inCall(_state)) _peer = event.remoteUserId ?? _peer;
      if (before == CallState.incoming) {
        // 来电框没画出来时，没有别人会停铃
        unawaited(_ringtone.stopRingtone());
        _withdrawIncoming();
      }
      if (!_inCall(_state)) _withdrawActive();
    }
    // 窗口隐藏时不会自己画帧，来电框既建不起来也关不掉
    if (!WidgetsBinding.instance.framesEnabled) {
      WidgetsBinding.instance.scheduleForcedFrame();
    }
  }

  void _onLifecycle(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _withdrawIncoming();
      _withdrawActive();
      return;
    }
    if (_state == CallState.incoming) _alertIncoming();
  }

  /// 通话继续，摄像头关掉：看不到自己的画面时不能还开着。
  void _onWindowHidden() {
    if (!_inCall(_state)) return;
    // 点了「视频接听」、还没接通时也要：接通后不能在看不见的窗口里打开
    _service.closeCameraOnHide();
    if (_state == CallState.incoming || _activeId != null) return;
    _activeId = 'call-active-$_serial';
    _show(_activeId!, 'call_still_active');
  }

  void _alertIncoming() {
    if (_incomingId != null) return;
    _incomingId = 'call-$_serial';
    final video = _service.videoState.value.intent == CallMedia.video;
    _show(_incomingId!, video ? 'call_incoming_video' : 'call_incoming_voice');
    unawaited(DesktopBridge.requestAttention());
  }

  /// 标题是对方名字，和消息通知一致。payload 的 type 是 call：点了只显示窗口，不跳转。
  void _show(String id, String bodyKey) {
    final text = AppText(AppLanguageNotifier.currentLanguage());
    unawaited(DesktopBridge.showNotification(
      id: id,
      title: _nameOf(_peer ?? 0),
      body: text.t(bodyKey),
      payload: {'type': 'call', 'from_user_id': _peer},
    ));
  }

  void _withdrawIncoming() {
    final id = _incomingId;
    if (id == null) return;
    _incomingId = null;
    unawaited(DesktopBridge.cancelNotification(id));
    unawaited(DesktopBridge.cancelAttention());
  }

  void _withdrawActive() {
    final id = _activeId;
    if (id == null) return;
    _activeId = null;
    unawaited(DesktopBridge.cancelNotification(id));
  }

  Future<void> _quit() async {
    if (_quitting) return;
    _quitting = true;
    try {
      final state = _service.state;
      // 还在响铃时只结束这一台，不替用户拒接，手机继续响
      _service.endForDeviceRemoval();
      if (_inCall(state) && state != CallState.incoming) {
        await Future<void>.delayed(quitDelay);
      }
    } finally {
      _quitting = false;
      await DesktopBridge.confirmQuit();
    }
  }
}
