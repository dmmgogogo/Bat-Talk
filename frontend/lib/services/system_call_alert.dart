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
/// - 只有一个参数的方法直接传值：`setReady(bool)`、`setFriendNames(Map)`、`connected(String)`、
///   `onDecline(String)`、`onAudioActive(bool)`、`onVoipToken(String)`；
///   多个参数的传 Map，键就是参数名：`{callId, fromUserId, expMs}`、`{callId, reason}` 等。
/// - `setFriendNames` 的键是用户号的十进制字符串，值是名字。
/// - `expMs` 是本机时钟的 Unix 毫秒。
/// - `capabilities` 返回 `{system: bool, reason: String?}`。
/// - `takePending` 没有时返回 null。两端的格式不同，都认：
///   iOS 是一通来电 `{callId, fromUserId, expMs, action?}`；
///   安卓是 `{incoming: [{callId, fromUserId, expMs}], actions: [{type, callId, fromUserId}]}`。
///   `action`、`type` 是 `answer` 或 `decline`。还在响的每次都会返回，收的一方要能重复处理。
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
  Future<void> setReady(bool ready);
  Future<void> setFriendNames(Map<int, String> names);
  Future<void> show(String callId, int fromUserId, int expMs);
  Future<void> end(String callId, SystemCallEndReason reason);
  Future<void> connected(String callId);
  Future<void> startOutgoing(String callId, int toUserId);
  Future<PendingSystemCalls> takePending();

  /// iOS 的 PushKit token，没有返回空串。
  Future<String> voipToken();
}

class SystemCallCapabilities {
  final bool system;
  final String? reason;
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
  const SystemCallDecline(super.callId);
}

class SystemCallAudioActive extends SystemCallEvent {
  final bool active;
  const SystemCallAudioActive(this.active);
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
  Future<void> setReady(bool ready) async {}
  @override
  Future<void> setFriendNames(Map<int, String> names) async {}
  @override
  Future<void> show(String callId, int fromUserId, int expMs) async {}
  @override
  Future<void> end(String callId, SystemCallEndReason reason) async {}
  @override
  Future<void> connected(String callId) async {}
  @override
  Future<void> startOutgoing(String callId, int toUserId) async {}
  @override
  Future<PendingSystemCalls> takePending() async => const PendingSystemCalls();
  @override
  Future<String> voipToken() async => '';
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
      return const SystemCallCapabilities(system: false, reason: 'unavailable');
    }
    return SystemCallCapabilities(
        system: data['system'] == true, reason: data['reason']?.toString());
  }

  @override
  Future<void> setReady(bool ready) => _invoke('setReady', ready);

  @override
  Future<void> setFriendNames(Map<int, String> names) => _invoke(
      'setFriendNames', {for (final e in names.entries) '${e.key}': e.value});

  @override
  Future<void> show(String callId, int fromUserId, int expMs) => _invoke('show',
      {'callId': callId, 'fromUserId': fromUserId, 'expMs': expMs});

  @override
  Future<void> end(String callId, SystemCallEndReason reason) =>
      _invoke('end', {'callId': callId, 'reason': reason.wire});

  @override
  Future<void> connected(String callId) => _invoke('connected', callId);

  @override
  Future<void> startOutgoing(String callId, int toUserId) =>
      _invoke('startOutgoing', {'callId': callId, 'toUserId': toUserId});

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
  Future<String> voipToken() async {
    final token = await _invoke('voipToken');
    return token is String ? token.trim() : '';
  }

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
      case 'onDecline':
        return SystemCallDecline(callId!);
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
