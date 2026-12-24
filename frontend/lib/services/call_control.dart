// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 通话中的视频控制消息和状态规则（docs/calls-video-desktop-plan.md 3.4、3.7）。
///
/// 纯 Dart，不碰 WebRTC、不开定时器：[CallControlSender]、[CallControlReceiver]
/// 编解码数据通道上的消息，[CallVideoState] 是只读的状态，每个方法返回变化后的新状态。
/// 收发和计时由 `CallMediaController` 负责。
library;

import 'dart:collection';
import 'dart:convert';

import 'e2ee/call_signal_codec.dart' show CallMedia;

export 'e2ee/call_signal_codec.dart' show CallMedia;

/// 控制用数据通道的标签。
const String kCallControlLabel = 'bt-ctl';

/// 单条控制消息的字节数上限，超出的丢弃。
const int kMaxCallControlBytes = 256;

/// 每秒最多处理多少条控制消息，超出的丢弃。
const int kMaxCallControlPerSecond = 10;

/// 媒体连通后等控制通道多久，还没打开就提示视频暂不可用。
const Duration kCallControlOpenTimeout = Duration(seconds: 5);

/// 生成要发的控制消息，序号从 1 递增。每通电话新建一个。
///
/// 消息只描述发送方自己的摄像头，协议里没有让对方开摄像头的消息。
class CallControlSender {
  int _lastSeq = 0;

  String camera({required bool on}) =>
      jsonEncode({'t': 'cam', 'on': on, 'n': ++_lastSeq});
}

/// 解析对方发来的控制消息。每通电话新建一个。
class CallControlReceiver {
  /// [elapsed] 是单调递增的时间，测试里换掉。
  CallControlReceiver({Duration Function()? elapsed})
      : _elapsed = elapsed ?? _monotonic();

  final Duration Function() _elapsed;
  final Queue<Duration> _recent = Queue();
  int _lastSeq = 0;

  /// 返回对方摄像头的开关，null 表示这条忽略。内容由对方控制，任何输入都不抛异常。
  ///
  /// 超过限速时返回 false：丢掉的可能正是「关」，宁可按已关显示头像，也不停在旧画面。
  bool? receive(String text) {
    // 先限速再解析，刷屏的消息不花解析的时间
    final now = _elapsed();
    while (_recent.isNotEmpty &&
        now - _recent.first >= const Duration(seconds: 1)) {
      _recent.removeFirst();
    }
    if (_recent.length >= kMaxCallControlPerSecond) return false;
    _recent.add(now);

    // 每个 UTF-16 单元至少占一个字节，超长的不用先编码
    if (text.length > kMaxCallControlBytes ||
        utf8.encode(text).length > kMaxCallControlBytes) {
      return null;
    }
    final Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (json is! Map || json['t'] != 'cam') return null;
    final on = json['on'];
    final seq = json['n'];
    if (on is! bool || seq is! int || seq <= _lastSeq) return null;
    _lastSeq = seq;
    return on;
  }

  static Duration Function() _monotonic() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }
}

/// 本通电话能不能开视频。
enum CallVideoAvailability {
  /// 还没确定：主叫没收到 answer，或控制通道还没打开。
  unknown,

  /// 可以开关摄像头。
  available,

  /// 控制通道没打开或断了。之后打开会变回 [available]。
  temporarilyUnavailable,

  /// 明文通话，或对方的版本不支持。这通电话里不会再变。
  unavailable,
}

/// 本机摄像头。
enum CallCameraState {
  /// 没有采集。
  off,

  /// 正在打开，或只在本机预览、还没有发给对方。
  starting,

  /// 对方看得到。
  on,
}

enum CallCameraFacing { front, back }

/// 一通电话的视频状态。用 [CallVideoState.start] 开始，之后按事件逐步变化。
class CallVideoState {
  /// 拨打意图。摄像头被拒、对方不支持视频时改回语音。
  final CallMedia intent;
  final CallCameraState localCamera;

  /// 对方的摄像头，只由对方的 `cam` 消息改变。为 false 时显示头像。
  final bool remoteCamera;
  final CallCameraFacing cameraFacing;

  /// 任何一方开过摄像头。
  final bool cameraUsed;

  final bool _encrypted;

  /// 对方是否支持控制通道，null 是主叫还没收到 answer。
  final bool? _peerSupports;
  final bool _channelOpen;
  final bool _openTimedOut;

  const CallVideoState._({
    required this.intent,
    required bool encrypted,
    required bool? peerSupports,
    this.localCamera = CallCameraState.off,
    this.remoteCamera = false,
    this.cameraFacing = CallCameraFacing.front,
    this.cameraUsed = false,
    bool channelOpen = false,
    bool openTimedOut = false,
  })  : _encrypted = encrypted,
        _peerSupports = peerSupports,
        _channelOpen = channelOpen,
        _openTimedOut = openTimedOut;

  /// 没有通话。
  static const CallVideoState none = CallVideoState._(
      intent: CallMedia.voice, encrypted: false, peerSupports: false);

  /// 明文通话恒为语音、[CallVideoAvailability.unavailable]。
  ///
  /// 被叫不用等对方声明：offer 里没有这个字段，控制通道打开就说明对方支持。
  factory CallVideoState.start({
    required bool encrypted,
    required bool isOutgoing,
    CallMedia intent = CallMedia.voice,
  }) =>
      CallVideoState._(
        intent: encrypted ? intent : CallMedia.voice,
        encrypted: encrypted,
        peerSupports: isOutgoing ? null : true,
      );

  CallVideoAvailability get availability {
    if (!_encrypted || _peerSupports == false) {
      return CallVideoAvailability.unavailable;
    }
    if (_peerSupports == null) return CallVideoAvailability.unknown;
    if (_channelOpen) return CallVideoAvailability.available;
    return _openTimedOut
        ? CallVideoAvailability.temporarilyUnavailable
        : CallVideoAvailability.unknown;
  }

  /// 通话记录要不要标成视频通话。
  bool get isVideoCall => intent == CallMedia.video || cameraUsed;

  /// 主叫收到 answer。只认第一次，不支持就到通话结束都不可用。
  CallVideoState peerAnswered({required bool supportsVideo}) {
    if (_peerSupports != null) return this;
    return supportsVideo
        ? _copy(peerSupports: true)
        : _copy(
            peerSupports: false,
            intent: CallMedia.voice,
            localCamera: CallCameraState.off,
            remoteCamera: false,
          );
  }

  /// 被叫发现 offer 里没有视频段：对方版本不支持，到通话结束都不可用。
  CallVideoState videoNotOffered() => _copy(
        peerSupports: false,
        intent: CallMedia.voice,
        localCamera: CallCameraState.off,
        remoteCamera: false,
      );

  CallVideoState channelOpened() => _copy(channelOpen: true);

  /// 媒体连通 [kCallControlOpenTimeout] 之后通道还没打开。正在预览的要由控制器关掉，
  /// 之后通道打开也不会自动发送。
  CallVideoState channelOpenTimedOut() => _copy(openTimedOut: true);

  /// 通道断了就收不到对方的 `cam`，也没法告诉对方自己关了，双方画面都按关处理。
  CallVideoState channelClosed() => _copy(
        channelOpen: false,
        openTimedOut: true,
        localCamera: CallCameraState.off,
        remoteCamera: false,
      );

  /// 收到对方的 `cam`。视频不可用时忽略。
  CallVideoState remoteCameraChanged(bool on) =>
      availability == CallVideoAvailability.available
          ? _copy(remoteCamera: on, cameraUsed: cameraUsed || on)
          : this;

  /// 本机摄像头变化。不可用的通话里开不了；没到可用时最多是 [CallCameraState.starting]。
  CallVideoState localCameraChanged(CallCameraState camera) {
    final allowed = switch (camera) {
      CallCameraState.off => true,
      CallCameraState.starting =>
        availability != CallVideoAvailability.unavailable,
      CallCameraState.on => availability == CallVideoAvailability.available,
    };
    if (!allowed) return this;
    return _copy(
        localCamera: camera,
        cameraUsed: cameraUsed || camera == CallCameraState.on);
  }

  CallVideoState facingChanged(CallCameraFacing facing) =>
      _copy(cameraFacing: facing);

  /// 摄像头被拒或没有摄像头，照常拨语音。
  CallVideoState downgradedToVoice() => _copy(intent: CallMedia.voice);

  CallVideoState _copy({
    CallMedia? intent,
    CallCameraState? localCamera,
    bool? remoteCamera,
    CallCameraFacing? cameraFacing,
    bool? cameraUsed,
    bool? peerSupports,
    bool? channelOpen,
    bool? openTimedOut,
  }) =>
      CallVideoState._(
        intent: intent ?? this.intent,
        localCamera: localCamera ?? this.localCamera,
        remoteCamera: remoteCamera ?? this.remoteCamera,
        cameraFacing: cameraFacing ?? this.cameraFacing,
        cameraUsed: cameraUsed ?? this.cameraUsed,
        encrypted: _encrypted,
        peerSupports: peerSupports ?? _peerSupports,
        channelOpen: channelOpen ?? _channelOpen,
        openTimedOut: openTimedOut ?? _openTimedOut,
      );

  Object get _key => (
        intent,
        localCamera,
        remoteCamera,
        cameraFacing,
        cameraUsed,
        _encrypted,
        _peerSupports,
        _channelOpen,
        _openTimedOut,
      );

  @override
  bool operator ==(Object other) =>
      other is CallVideoState && other._key == _key;

  @override
  int get hashCode => _key.hashCode;

  @override
  String toString() => 'CallVideoState(${intent.name}, ${availability.name}, '
      '本机 ${localCamera.name}, 对方 ${remoteCamera ? 'on' : 'off'})';
}
