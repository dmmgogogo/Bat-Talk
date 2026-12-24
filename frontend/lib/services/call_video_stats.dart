// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';

/// 从 WebRTC 统计里取视频的收发情况，用来查「画面卡住」是没收到、解不开还是没发出。
/// 只有数量和编解码器名字，没有地址，也没有画面。没有视频时返回 null。
Map<String, dynamic>? videoStatsOf(List<StatsReport> stats) {
  final codecs = <String, Object?>{
    for (final r in stats)
      if (r.type == 'codec') r.id: r.values['mimeType'],
  };
  Map<String, dynamic>? pick(String type, List<String> keys) {
    for (final r in stats) {
      final v = r.values;
      if (r.type != type || (v['kind'] ?? v['mediaType']) != 'video') continue;
      return {
        if (codecs[v['codecId']] != null) 'codec': codecs[v['codecId']],
        for (final key in keys)
          if (v[key] != null) key: v[key],
      };
    }
    return null;
  }

  final received = pick('inbound-rtp', const [
    'decoderImplementation',
    'packetsReceived',
    'packetsLost',
    'framesReceived',
    'framesDecoded',
    'keyFramesDecoded',
    'framesDropped',
    'freezeCount',
    'pliCount',
    'nackCount',
    'frameWidth',
    'frameHeight',
  ]);
  final sent = pick('outbound-rtp', const [
    'encoderImplementation',
    'packetsSent',
    'retransmittedPacketsSent',
    'framesEncoded',
    'keyFramesEncoded',
    'pliCount',
    'nackCount',
    'qualityLimitationReason',
    'frameWidth',
    'frameHeight',
  ]);
  final peer =
      pick('remote-inbound-rtp', const ['roundTripTime', 'fractionLost']);
  if (received == null && sent == null) return null;
  return {
    if (received != null) 'in': received,
    if (sent != null) 'out': sent,
    if (peer != null) 'peer': peer,
  };
}

/// 通话中定时看一次视频收发情况。第一次、之后每分钟，以及「一直在收、却解不出新画面」时
/// 交给 [report]。
class CallVideoStatsWatcher {
  CallVideoStatsWatcher({required this.read, required this.report});

  static const interval = Duration(seconds: 15);

  final Future<List<StatsReport>?> Function() read;
  final void Function(Map<String, dynamic> stats, {required bool stalled})
      report;

  Timer? _timer;
  bool _reading = false;
  int _samples = 0;
  num _packets = 0, _decoded = 0;
  bool _wasStalled = false;

  void start() => _timer ??= Timer.periodic(interval, (_) => _sample());

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _sample() async {
    if (_reading) return;
    _reading = true;
    try {
      final stats = await read();
      if (_timer == null || stats == null) return;
      final video = videoStatsOf(stats);
      if (video == null) return;
      final received = video['in'] as Map<String, dynamic>? ?? const {};
      final packets = _number(received['packetsReceived']);
      final decoded = _number(received['framesDecoded']);
      // 收了不少包，一帧新的都没解出来
      final stalled = packets - _packets > 30 && decoded <= _decoded;
      _packets = packets;
      _decoded = decoded;
      final regular = _samples++ % 4 == 0;
      if (regular || (stalled && !_wasStalled)) {
        report(video, stalled: stalled);
      }
      _wasStalled = stalled;
    } catch (_) {
      // 正在挂断时连接可能已关闭
    } finally {
      _reading = false;
    }
  }

  static num _number(Object? value) =>
      value is num ? value : num.tryParse('$value') ?? 0;
}
