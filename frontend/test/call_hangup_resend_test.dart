// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 挂断补发、安卓的通话通知：两个 CallService 经假服务器互通。
import 'dart:async';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/system_call_alert.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';

import 'call_encryption_test.dart' as enc;
import 'contact_key_test_helpers.dart';

const aliceId = enc.aliceId, bobId = enc.bobId;
const up = RTCPeerConnectionState.RTCPeerConnectionStateConnected;

class HangupAlert extends NoSystemCallAlert {
  final controller = StreamController<SystemCallEvent>.broadcast();
  final List<String> ongoing = [];
  @override
  Stream<SystemCallEvent> get events => controller.stream;
  @override
  Future<void> startOngoing(String callId, int peerUserId) async =>
      ongoing.add('$callId $peerUserId');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late enc.Server server;
  late enc.Phone alice, bob;
  late Box box;
  late Person alicePerson, bobPerson;
  late HangupAlert alert;

  setUpAll(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.av_audio_session',
      'com.ryanheise.android_audio_manager',
      'FlutterWebRTC.Method',
    ]) {
      messenger.setMockMethodCallHandler(
          MethodChannel(name), (_) async => null);
    }
  });
  setUp(() async {
    box = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    server = enc.Server();
    alicePerson = await Person.create();
    bobPerson = await Person.create();
    final keys = FakeKeySource()
      ..current[aliceId] = alicePerson.key.base64
      ..current[bobId] = bobPerson.key.base64;
    alert = HangupAlert();
    alice = enc.Phone(server, aliceId, enc.FakeSignal(aliceId, alicePerson, keys),
        enc.sdpA, true, alert: alert);
    bob = enc.Phone(server, bobId, enc.FakeSignal(bobId, bobPerson, keys), enc.sdpB,
        true);
  });
  tearDown(() async {
    alice.call.hangup();
    bob.call.hangup();
    await enc.settle();
    await box.clear();
    await Hive.close();
  });

  Future<void> callThrough() async {
    await alice.call.makeCall(bobId);
    await enc.settle();
    await bob.call.answerCall();
    await enc.settle();
    expect(alice.call.state, CallState.connected);
    expect(bob.call.state, CallState.connected);
    alice.pcs.last.onConnectionState!(up);
    bob.pcs.last.onConnectionState!(up);
    server.log.clear();
  }

  group('挂断补发', () {
    int hangups() => server.sent('call_hangup', from: aliceId).length;

    test('连接是好的：只发一次', () async {
      await callThrough();
      alice.call.hangup();
      await enc.settle();
      expect(hangups(), 1);
    });

    test('以为连着、其实断了：重连后补发，对方结束；换了账号不发', () async {
      for (final switched in [false, true]) {
        await callThrough();
        final ready = Completer<bool>();
        server.online[aliceId]!.ready = () => ready.future;
        server.intercept = (m) => m.type == 'call_hangup' ? [] : [m];
        alice.call.hangup();
        await enc.settle();
        expect(bob.call.state, CallState.connected);
        server.intercept = null;
        if (switched) alice.signal.userId = 9;
        server.online[aliceId]!.connected.add(null);
        ready.complete(true);
        await enc.settle();
        expect(hangups(), switched ? 1 : 2);
        expect(bob.call.state,
            switched ? CallState.connected : CallState.idle);
        alice.signal.userId = aliceId;
        server.online[aliceId]!.ready = () async => true;
      }
    });
  });

  test('安卓的通话通知：拿到麦克风后出现，点挂断只挂这一通', () async {
    await callThrough();
    final id = alice.call.callId!;
    expect(alert.ongoing, ['$id $bobId']);
    alert.controller.add(SystemCallHangup('0' * 32));
    await enc.settle();
    expect(alice.call.state, CallState.connected);
    alert.controller.add(SystemCallHangup(id));
    await enc.settle();
    expect(alice.call.state, CallState.idle);
    expect(bob.call.state, CallState.idle);
  });

  test('设备被移除、退出账号时挂断只发一次', () async {
    await callThrough();
    server.online[aliceId]!.isConnected = false;
    alice.call.endForDeviceRemoval();
    await enc.settle();
    expect(server.sent('call_hangup', from: aliceId), hasLength(1));
  });
}
