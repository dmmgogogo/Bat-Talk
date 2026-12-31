// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';

import '../platform/desktop_caps.dart';
import '../utils/debug_log_buffer.dart';

/// 系统来电界面（iOS 的 CallKit、安卓的来电通知）的通道封装，
/// 接口见 docs/background-call-ringing-plan.md 5.1。
///
/// 两端原生照这里的格式实现：
/// - 只有一个参数的方法直接传值：`setFriendNames(Map)`、`setNamePreview(bool)`、`connected(String)`、
///   `setMuted(bool)`、`setBusy(bool)`、`ackPending(String)`、
///   `onDecline(String)`、`onHangup(String)`、`onAudioActive(bool)`、`onSetMuted(bool)`、`onVoipToken(String)`；
///   多个参数的传 Map，键就是参数名：`{callId, fromUserId, expMs}`、`{callId, reason}` 等。
/// - `setReady` 传 `{ready: bool, userId: String?}`，`userId` 是当前登录的用户号，不能接来电时为 null。
/// - `setFriendNames` 的键是用户号的十进制字符串，值是名字。
/// - `expMs` 是本机时钟的 Unix 毫秒。
/// - `capabilities` 返回 `{system: bool, reason: String?}`。
/// - `takePending` 没有时返回 null。两端的格式不同，都认：
///   安卓是单独一通 `{callId, fromUserId, expMs, action?}`；
///   iOS 是 `{incoming: [{callId, fromUserId, expMs}], actions: [{type, callId, fromUserId}]}`。
///   `action`、`type` 是 `answer` 或 `decline`。读取不算交付，到期前每次都会返回，
///   收的一方要能重复处理，处理完调 `ackPending(callId)`。
/// - `show` 返回系统是不是真的在响，为 false 时改由应用内响铃。
abstract class SystemCallAlert {
  static final SystemCallAlert _instance = _supported
      ? ChannelSystemCallAlert()
      : const NoSystemCallAlert();

  factory SystemCallAlert() => _instance;

  static bool get _supported =>
      !kIsWeb &&
      !DesktopCaps.isDesktop &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  /// 原生发来的事件。没有人订阅时发生的会丢，靠 [takePending] 补。
  Stream<SystemCallEvent> get events;

  Future<SystemCallCapabilities> capabilities();

  /// 能不能接来电。能接时带上当前登录的用户号，原生据此不理发给别的账号的推送。
  Future<void> setReady(bool ready, {int? userId});
  Future<void> setFriendNames(Map<int, String> names);

  /// 系统来电界面能不能显示名字，跟随账号的通知预览设置。原生会记住，没设过算能。
  Future<void> setNamePreview(bool show);

  /// 返回系统是不是真的在响。为假时要改由应用内响铃。
  Future<bool> show(String callId, int fromUserId, int expMs);
  Future<void> end(String callId, SystemCallEndReason reason);

  /// 每一通电话接通时都要调，包括应用内接听的和旧格式通话号的：
  /// iOS 据此决定音频由系统还是由 WebRTC 激活，漏了会没有声音。
  Future<void> connected(String callId);

  /// 返回是否交给了系统。为假时音频照旧由应用自己管理。
  Future<bool> startOutgoing(String callId, int toUserId);

  /// 应用内现在是否静音。收到 [SystemCallSetMuted] 后即使没变也要调。
  Future<void> setMuted(bool muted);

  /// 正在呼出、接听或通话：这期间的来电推送不响铃。为假时 [startOngoing] 的通知一起收掉。
  Future<void> setBusy(bool busy);

  /// 安卓：显示「正在通话」的常驻通知，应用切到后台、锁屏后仍能用麦克风和网络，
  /// 没有它系统会让对方听不到声音。要在界面可见、已经拿到麦克风之后调用。
  Future<void> startOngoing(String callId, int peerUserId);
  Future<PendingSystemCalls> takePending();

  /// 用户在系统界面上的操作已经处理完，[takePending] 不必再返回。
  Future<void> ackPending(String callId);

  /// iOS 的 PushKit token。没有返回空串，没问到（超时、出错）返回 null。
  Future<String?> voipToken();
}

class SystemCallCapabilities {
  final bool system;
  final String? reason;

  /// [reason] 的一种：没问到（超时、出错）。
  static const String unavailable = 'unavailable';
  const SystemCallCapabilities({required this.system, this.reason});
}

enum SystemCallEndReason {
  answeredElsewhere('answered_elsewhere'),
  remoteEnded('remote_ended'),
  failed('failed'),
  unanswered('unanswered'),
  declined('declined');

  final String wire;
  const SystemCallEndReason(this.wire);
}

sealed class SystemCallEvent {
  const SystemCallEvent();
}

/// 和某一通来电有关的事件。
sealed class SystemCallSignal extends SystemCallEvent {
  final String callId;
  const SystemCallSignal(this.callId);
}

class SystemCallIncoming extends SystemCallSignal {
  final int fromUserId;
  final int expMs;
  const SystemCallIncoming(super.callId, this.fromUserId, this.expMs);
}

class SystemCallAnswer extends SystemCallSignal {
  final int fromUserId;
  const SystemCallAnswer(super.callId, this.fromUserId);
}

class SystemCallDecline extends SystemCallSignal {
  /// 用户点过接听、没等到结果就结束了，不算用户拒接。只有 takePending 会带。
  final bool answered;
  const SystemCallDecline(super.callId, {this.answered = false});
}

class SystemCallAudioActive extends SystemCallEvent {
  final bool active;
  const SystemCallAudioActive(this.active);
}

/// 用户在系统界面上按了静音。
class SystemCallSetMuted extends SystemCallEvent {
  final bool muted;
  const SystemCallSetMuted(this.muted);
}

/// 用户在安卓的「正在通话」通知上点了挂断。
class SystemCallHangup extends SystemCallEvent {
  final String callId;
  const SystemCallHangup(this.callId);
}

/// token 失效时为空串。
class SystemCallVoipToken extends SystemCallEvent {
  final String token;
  const SystemCallVoipToken(this.token);
}

class PendingSystemCalls {
  final List<SystemCallIncoming> incoming;

  /// 只会是 [SystemCallAnswer] 和 [SystemCallDecline]。
  final List<SystemCallSignal> actions;

  const PendingSystemCalls({this.incoming = const [], this.actions = const []});

  bool get isEmpty => incoming.isEmpty && actions.isEmpty;
}

/// 系统来电界面只认 32 位十六进制的通话号：iOS 直接拿它当 UUID。
bool isSystemCallId(String? callId) =>
    callId != null && _callIdPattern.hasMatch(callId);
final RegExp _callIdPattern = RegExp(r'^[0-9a-f]{32}$');

/// 电脑上用：什么都不做。
class NoSystemCallAlert implements SystemCallAlert {
  const NoSystemCallAlert();

  @override
  Stream<SystemCallEvent> get events => const Stream.empty();
  @override
  Future<SystemCallCapabilities> capabilities() async =>
      const SystemCallCapabilities(system: false, reason: 'unsupported');
  @override
  Future<void> setReady(bool ready, {int? userId}) async {}
  @override
  Future<void> setFriendNames(Map<int, String> names) async {}
  @override
  Future<void> setNamePreview(bool show) async {}
  @override
  Future<bool> show(String callId, int fromUserId, int expMs) async => false;
  @override
  Future<void> end(String callId, SystemCallEndReason reason) async {}
  @override
  Future<void> connected(String callId) async {}
  @override
  Future<bool> startOutgoing(String callId, int toUserId) async => false;
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<void> setBusy(bool busy) async {}
  @override
  Future<void> startOngoing(String callId, int peerUserId) async {}
  @override
  Future<void> ackPending(String callId) async {}
  @override
  Future<PendingSystemCalls> takePending() async => const PendingSystemCalls();
  @override
  Future<String?> voipToken() async => '';
}

/// 走方法通道。原生没有实现或出错时按「没有系统来电界面」处理，不抛异常。
class ChannelSystemCallAlert implements SystemCallAlert {
  static const MethodChannel _channel = MethodChannel('secure_chat/call_alert');

  /// 原生不回应时不能一直等，后面还要连长连接。
  static const Duration _timeout = Duration(seconds: 2);

  final Logger _logger = createLogger();
  final _events = StreamController<SystemCallEvent>.broadcast();

  ChannelSystemCallAlert() {
    _channel.setMethodCallHandler((call) async {
      final event = _parseEvent(call.method, call.arguments);
      if (event == null) {
        _logger.w('[CallAlert] 忽略无效的事件: ${call.method}');
        return;
      }
      _events.add(event);
    });
  }

  @override
  Stream<SystemCallEvent> get events => _events.stream;

  @override
  Future<SystemCallCapabilities> capabilities() async {
    final data = await _invoke('capabilities');
    if (data is! Map) {
      return const SystemCallCapabilities(
          system: false, reason: SystemCallCapabilities.unavailable);
    }
    return SystemCallCapabilities(
        system: data['system'] == true, reason: data['reason']?.toString());
  }

  @override
  Future<void> setReady(bool ready, {int? userId}) =>
      _invoke('setReady', {'ready': ready, 'userId': userId?.toString()});

  @override
  Future<void> setFriendNames(Map<int, String> names) => _invoke(
      'setFriendNames', {for (final e in names.entries) '${e.key}': e.value});

  @override
  Future<void> setNamePreview(bool show) => _invoke('setNamePreview', show);

  @override
  Future<bool> show(String callId, int fromUserId, int expMs) => _accepted(
      'show', {'callId': callId, 'fromUserId': fromUserId, 'expMs': expMs});

  @override
  Future<void> end(String callId, SystemCallEndReason reason) =>
      _invoke('end', {'callId': callId, 'reason': reason.wire});

  @override
  Future<void> connected(String callId) => _invoke('connected', callId);

  @override
  Future<bool> startOutgoing(String callId, int toUserId) =>
      _accepted('startOutgoing', {'callId': callId, 'toUserId': toUserId});

  @override
  Future<void> setMuted(bool muted) => _invoke('setMuted', muted);

  @override
  Future<void> setBusy(bool busy) => _invoke('setBusy', busy);

  @override
  Future<void> startOngoing(String callId, int peerUserId) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    if (!await _accepted(
        'startOngoing', {'callId': callId, 'fromUserId': peerUserId})) {
      _logger.w('[CallAlert] 通话保活没有启动，切到后台可能没有声音');
    }
  }

  @override
  Future<void> ackPending(String callId) => _invoke('ackPending', callId);

  @override
  Future<PendingSystemCalls> takePending() async {
    final data = await _invoke('takePending');
    if (data is! Map) return const PendingSystemCalls();
    final single = data.containsKey('callId');
    final incoming = single ? [data] : _list(data['incoming']);
    final actions = single
        ? [
            {...data, 'type': data['action']}
          ]
        : _list(data['actions']);
    return PendingSystemCalls(
      incoming: [
        for (final item in incoming)
          if (_parseEvent('onIncoming', item) case final SystemCallIncoming e) e,
      ],
      actions: [
        for (final item in actions)
          if (item is Map)
            if (_parseEvent(
                switch (item['type']) {
                  'answer' => 'onAnswer',
                  'decline' => 'onDecline',
                  _ => '',
                },
                item) case final SystemCallSignal e)
              e,
      ],
    );
  }

  @override
  Future<String?> voipToken() async {
    final token = await _invoke('voipToken');
    return token is String ? token.trim() : null;
  }

  /// 出错、超时、没有实现都算没有接受。
  Future<bool> _accepted(String method, Object arguments) async =>
      await _invoke(method, arguments) == true;

  Future<Object?> _invoke(String method, [Object? arguments]) async {
    try {
      return await _channel
          .invokeMethod<Object?>(method, arguments)
          .timeout(_timeout);
    } on MissingPluginException {
      return null;
    } catch (e) {
      _logger.w('[CallAlert] $method 失败: $e');
      return null;
    }
  }

  static List<Object?> _list(Object? value) => value is List ? value : const [];

  static SystemCallEvent? _parseEvent(String method, Object? args) {
    switch (method) {
      case 'onAudioActive':
        return args is bool ? SystemCallAudioActive(args) : null;
      case 'onSetMuted':
        return args is bool ? SystemCallSetMuted(args) : null;
      case 'onVoipToken':
        return SystemCallVoipToken(args is String ? args.trim() : '');
    }
    final map = args is Map ? args : {'callId': args};
    // iOS 的 UUID 转成字符串是大写
    final callId = map['callId']?.toString().toLowerCase();
    if (!isSystemCallId(callId)) return null;
    final from = _asInt(map['fromUserId']) ?? 0;
    switch (method) {
      case 'onIncoming':
        final expMs = _asInt(map['expMs']);
        if (from <= 0 || expMs == null) return null;
        return SystemCallIncoming(callId!, from, expMs);
      case 'onAnswer':
        return from > 0 ? SystemCallAnswer(callId!, from) : null;
      case 'onHangup':
        return SystemCallHangup(callId!);
      case 'onDecline':
        return SystemCallDecline(callId!, answered: map['answered'] == true);
    }
    return null;
  }

  static int? _asInt(Object? value) => switch (value) {
        final int v => v,
        final num v => v.toInt(),
        final String v => int.tryParse(v),
        _ => null,
      };
}
