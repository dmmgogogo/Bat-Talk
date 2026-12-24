// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/ui/screens/call/call_voice_wave.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

void main() {
  StatsReport report(String type, Object? level) =>
      StatsReport(type, type, 0, {'audioLevel': level});

  test('音量取双方较大的；自己静音时不算麦克风；取不到为 null', () {
    final stats = [
      report('media-source', 0.4),
      report('inbound-rtp', '0.1'),
      report('candidate-pair', 0.9),
    ];
    expect(CallService.audioLevelFromStats(stats, muted: false), 0.4);
    expect(CallService.audioLevelFromStats(stats, muted: true), 0.1);
    expect(CallService.audioLevelFromStats([report('inbound-rtp', null)],
        muted: false), isNull);
  });

  testWidgets('有声音时起伏，安静后回到平的，离开页面停止读取', (tester) async {
    double? level = 0.3;
    var reads = 0;
    List<double> levels() => (tester
            .widget<CustomPaint>(find.descendant(
                of: find.byType(CallVoiceWave),
                matching: find.byType(CustomPaint)))
            .painter as CallVoiceWavePainter)
        .levels;

    await tester.pumpWidget(MaterialApp(
      home: CallVoiceWave(
        color: Colors.blue,
        readLevel: () async {
          reads++;
          return level;
        },
      ),
    ));
    expect(levels().every((v) => v == 0), isTrue);

    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(levels().last, 0.3);
    expect(reads, 1);
    Animation<double> shift() => (tester
            .widget<CustomPaint>(find.descendant(
                of: find.byType(CallVoiceWave),
                matching: find.byType(CustomPaint)))
            .painter as CallVoiceWavePainter)
        .shift;
    await tester.pump(const Duration(milliseconds: 100));
    expect(shift().value, closeTo(0.5, 0.1), reason: '两次取值之间在平移');

    level = null;
    for (var i = 0; i < 45; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.pump(const Duration(milliseconds: 199));
    expect(levels().every((v) => v == 0), isTrue);
    expect(tester.binding.hasScheduledFrame, isFalse, reason: '安静时不重绘');

    await tester.pumpWidget(const SizedBox());
    final before = reads;
    await tester.pump(const Duration(seconds: 1));
    expect(reads, before);
  });

  test('没声音是一个点，声音越大越高且不超出', () {
    double h(double v) => CallVoiceWavePainter.barHeight(v, 40);
    expect(h(0), 0.5);
    expect(h(0.05), greaterThan(h(0.01)));
    expect(h(1), 40);
  });
}
