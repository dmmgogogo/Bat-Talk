// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';

import 'package:bat_talk/services/call_control.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Duration now;
  late CallControlReceiver receiver;
  setUp(() {
    now = Duration.zero;
    receiver = CallControlReceiver(elapsed: () => now);
  });
  String cam(Object? on, Object? n) =>
      jsonEncode({'t': 'cam', 'on': on, 'n': n});

  group('控制消息', () {
    test('发送：格式固定，序号从 1 递增', () {
      final sender = CallControlSender();
      expect(sender.camera(on: true), '{"t":"cam","on":true,"n":1}');
      expect(sender.camera(on: false), '{"t":"cam","on":false,"n":2}');
      expect(receiver.receive(sender.camera(on: true)), isTrue);
      expect(receiver.receive(sender.camera(on: false)), isFalse);
    });

    test('序号不递增的忽略', () {
      expect(receiver.receive(cam(true, 5)), isTrue);
      expect(receiver.receive(cam(false, 5)), isNull);
      expect(receiver.receive(cam(false, 4)), isNull);
      expect(receiver.receive(cam(false, 6)), isFalse);
    });

    test('从 1 开始，0 和负数忽略', () {
      expect(receiver.receive(cam(true, 0)), isNull);
      expect(receiver.receive(cam(true, -1)), isNull);
      expect(receiver.receive(cam(true, 1)), isTrue);
    });

    for (final (name, text) in [
      ('空串', ''),
      ('不是 JSON', '{"t":"cam"'),
      ('不是对象', '[1]'),
      ('null', 'null'),
      ('没有类型', '{"on":true,"n":9}'),
      ('不认识的类型', '{"t":"open_camera","on":true,"n":9}'),
      ('on 是字符串', '{"t":"cam","on":"true","n":9}'),
      ('on 是数字', '{"t":"cam","on":1,"n":9}'),
      ('没有 on', '{"t":"cam","n":9}'),
      ('n 是小数', '{"t":"cam","on":true,"n":9.0}'),
      ('n 是字符串', '{"t":"cam","on":true,"n":"9"}'),
      ('n 超过 64 位', '{"t":"cam","on":true,"n":99999999999999999999}'),
      ('没有 n', '{"t":"cam","on":true}'),
    ]) {
      test('$name：忽略，不抛异常，也不占序号', () {
        expect(receiver.receive(text), isNull);
        expect(receiver.receive(cam(true, 1)), isTrue);
      });
    }

    test('正好 256 字节接受，多一个字节忽略；按 UTF-8 字节算', () {
      String padded(int n, String pad) =>
          '{"t":"cam","on":true,"n":$n,"x":"$pad"}';
      final base = padded(1, '').length;
      expect(receiver.receive(padded(1, 'a' * (257 - base))), isNull);
      expect(receiver.receive(padded(1, 'a' * (256 - base))), isTrue);
      final chinese = padded(2, '好' * 80);
      expect(chinese.length, lessThan(256));
      expect(receiver.receive(chinese), isNull);
    });

    test('一秒内第 11 条丢弃并按对方已关处理，满一秒后恢复；无效的也计数', () {
      for (var n = 1; n <= 9; n++) {
        expect(receiver.receive(cam(true, n)), isTrue);
      }
      expect(receiver.receive('垃圾'), isNull);
      now = const Duration(milliseconds: 999);
      expect(receiver.receive(cam(true, 11)), isFalse);
      now = const Duration(seconds: 1);
      expect(receiver.receive(cam(true, 11)), isTrue);
    });
  });

  group('状态规则', () {
    CallVideoState start(
            {bool encrypted = true,
            bool outgoing = true,
            CallMedia intent = CallMedia.video}) =>
        CallVideoState.start(
            encrypted: encrypted, isOutgoing: outgoing, intent: intent);
    CallVideoState ready() =>
        start().peerAnswered(supportsVideo: true).channelOpened();

    test('明文通话恒为语音、不可用', () {
      for (final outgoing in [true, false]) {
        var state = start(encrypted: false, outgoing: outgoing);
        expect(state.intent, CallMedia.voice);
        state = state
            .peerAnswered(supportsVideo: true)
            .channelOpened()
            .localCameraChanged(CallCameraState.starting)
            .localCameraChanged(CallCameraState.on)
            .remoteCameraChanged(true);
        expect(state.availability, CallVideoAvailability.unavailable);
        expect(state.localCamera, CallCameraState.off);
        expect(state.remoteCamera, isFalse);
        expect(state.isVideoCall, isFalse);
      }
    });

    test('主叫：answer 声明支持，并且通道打开，才可用', () {
      expect(start().availability, CallVideoAvailability.unknown);
      expect(
          start().channelOpened().availability, CallVideoAvailability.unknown);
      expect(start().peerAnswered(supportsVideo: true).availability,
          CallVideoAvailability.unknown);
      expect(ready().availability, CallVideoAvailability.available);
    });

    test('answer 不支持：到通话结束都不可用，降为语音，摄像头关', () {
      final state = start()
          .localCameraChanged(CallCameraState.starting)
          .peerAnswered(supportsVideo: false);
      expect(state.localCamera, CallCameraState.off);
      expect(state.intent, CallMedia.voice);
      final later = state
          .channelOpened()
          .peerAnswered(supportsVideo: true)
          .localCameraChanged(CallCameraState.starting);
      expect(later.availability, CallVideoAvailability.unavailable);
      expect(later.localCamera, CallCameraState.off);
    });

    test('被叫：通道打开即可用', () {
      final state = start(outgoing: false);
      expect(state.availability, CallVideoAvailability.unknown);
      expect(state.intent, CallMedia.video);
      expect(state.localCamera, CallCameraState.off);
      expect(
          state.channelOpened().availability, CallVideoAvailability.available);
    });

    test('超时后暂不可用，通道之后打开就恢复；已打开时超时不影响', () {
      final late = start(outgoing: false).channelOpenTimedOut();
      expect(late.availability, CallVideoAvailability.temporarilyUnavailable);
      expect(
          late.channelOpened().availability, CallVideoAvailability.available);
      expect(ready().channelOpenTimedOut().availability,
          CallVideoAvailability.available);
    });

    test('通道断开：暂不可用，双方画面都关', () {
      final state = ready()
          .localCameraChanged(CallCameraState.on)
          .remoteCameraChanged(true)
          .channelClosed();
      expect(state.availability, CallVideoAvailability.temporarilyUnavailable);
      expect(state.localCamera, CallCameraState.off);
      expect(state.remoteCamera, isFalse);
    });

    test('没到可用时只能预览，不能算作已发送', () {
      final preview = start().localCameraChanged(CallCameraState.starting);
      expect(preview.localCamera, CallCameraState.starting);
      expect(preview.localCameraChanged(CallCameraState.on).localCamera,
          CallCameraState.starting);
      expect(preview.cameraUsed, isFalse);
    });

    test('收到任何消息都不改变本机摄像头', () {
      for (final local in CallCameraState.values) {
        for (final text in [cam(true, 1), cam(false, 2), '{"t":"x"}', '坏']) {
          final before = ready().localCameraChanged(local);
          final on = CallControlReceiver().receive(text);
          final after = on == null ? before : before.remoteCameraChanged(on);
          expect(after.localCamera, local);
          expect(after.remoteCamera, on ?? false);
        }
      }
    });

    test('视频通话的判定：拨的是视频，或任何一方开过', () {
      CallVideoState voice() => start(intent: CallMedia.voice)
          .peerAnswered(supportsVideo: true)
          .channelOpened();
      expect(voice().isVideoCall, isFalse);
      expect(start().isVideoCall, isTrue);
      expect(start().downgradedToVoice().isVideoCall, isFalse);
      expect(
          voice()
              .remoteCameraChanged(true)
              .remoteCameraChanged(false)
              .isVideoCall,
          isTrue);
      expect(
          voice()
              .localCameraChanged(CallCameraState.on)
              .localCameraChanged(CallCameraState.off)
              .isVideoCall,
          isTrue);
    });

    test('相同的状态相等，不会重复通知界面', () {
      expect(ready(), ready());
      expect(ready().channelOpened(), ready());
      expect(ready().facingChanged(CallCameraFacing.back), isNot(ready()));
      expect(
          CallVideoState.none.availability, CallVideoAvailability.unavailable);
    });
  });
}
