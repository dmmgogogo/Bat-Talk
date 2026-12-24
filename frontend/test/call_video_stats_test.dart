// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 视频收发情况的记录：取哪些字段、什么时候上报、画面卡住认不认得出来。
import 'package:bat_talk/services/call_video_stats.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

List<StatsReport> _stats({int packets = 0, int decoded = 0}) => [
      StatsReport('c1', 'codec', 0, {'mimeType': 'video/VP8'}),
      StatsReport('a', 'inbound-rtp', 0, {'kind': 'audio', 'packetsReceived': 9}),
      StatsReport('v', 'inbound-rtp', 0, {
        'kind': 'video',
        'codecId': 'c1',
        'packetsReceived': packets,
        'framesDecoded': decoded,
        'decoderImplementation': 'libvpx',
      }),
      StatsReport('o', 'outbound-rtp', 0,
          {'kind': 'video', 'codecId': 'c1', 'framesEncoded': 5}),
      StatsReport('l', 'local-candidate', 0, {'address': '192.0.2.1'}),
    ];

void main() {
  test('只取视频的数量和格式，不带地址；没有视频时是 null', () {
    final video = videoStatsOf(_stats(packets: 3, decoded: 2))!;
    expect(video['in'], {
      'codec': 'video/VP8',
      'decoderImplementation': 'libvpx',
      'packetsReceived': 3,
      'framesDecoded': 2,
    });
    expect(video['out'], {'codec': 'video/VP8', 'framesEncoded': 5});
    expect('$video', isNot(contains('192.0.2.1')));
    expect(videoStatsOf([_stats()[1]]), isNull);
  });

  test('正常时第一次和每分钟各报一次；卡住时马上报，不重复；停止后不再报', () {
    fakeAsync((time) {
      var packets = 0, decoded = 0, frozen = false, on = true;
      final reports = <bool>[];
      final watcher = CallVideoStatsWatcher(
        read: () async {
          packets += 400;
          if (!frozen) decoded += 150;
          return on ? _stats(packets: packets, decoded: decoded) : null;
        },
        report: (_, {required stalled}) => reports.add(stalled),
      )..start();
      time.elapse(const Duration(seconds: 60));
      expect(reports, [false]);
      time.elapse(const Duration(seconds: 15));
      expect(reports, [false, false]);
      frozen = true;
      time.elapse(const Duration(seconds: 30));
      expect(reports, [false, false, true]);
      on = false;
      time.elapse(const Duration(minutes: 2));
      expect(reports, hasLength(3), reason: '没开视频不报');
      watcher.stop();
      on = true;
      time.elapse(const Duration(minutes: 5));
      expect(reports, hasLength(3));
    });
  });
}
