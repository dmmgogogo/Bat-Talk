// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// CallService 和系统通话界面的配合（docs/background-call-ringing-plan.md 2.8）：
// 谁管音频会话、拨出和接通的上报、静音同步、通话号的格式。
import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_alert_coordinator.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/system_call_alert.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'call_encryption_test.dart' hide main;
import 'contact_key_test_helpers.dart';

class FakeAlert extends NoSystemCallAlert {
  final controller = StreamController<SystemCallEvent>.broadcast(sync: true);
  final List<String> log = [];
  bool system = true, accepts = true;
  Completer<void>? holdOutgoing;
  void Function()? onOutgoing;

  @override
  Stream<SystemCallEvent> get events => controller.stream;
  @override
  Future<SystemCallCapabilities> capabilities() async =>
      SystemCallCapabilities(system: system);
  @override
  Future<bool> startOutgoing(String callId, int toUserId) async {
    log.add('拨出 $callId $toUserId');
    onOutgoing?.call();
    await holdOutgoing?.future;
    return accepts;
  }

  @override
  Future<void> connected(String callId) async => log.add('接通 $callId');
  @override
  Future<void> setMuted(bool muted) async => log.add('静音 $muted');
  @override
  Future<void> setBusy(bool busy) async => log.add('忙 $busy');
  @override
  Future<void> end(String callId, SystemCallEndReason reason) async =>
      log.add('结束 $callId ${reason.wire}');
}

final hex32 = RegExp(r'^[0-9a-f]{32}$');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Server server;
  late FakeKeySource keys;
  late Person alicePerson, bobPerson;
  late Phone alice, bob;
  late FakeAlert alert;

  /// 应用自己配置音频会话、切扬声器的次数。
  late int configured, routed;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    configured = routed = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.av_audio_session',
      'com.ryanheise.android_audio_manager',
      'FlutterWebRTC.Method',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        if (call.method == 'setConfiguration') configured++;
        if (call.method == 'enableSpeakerphone') routed++;
        return null;
      });
    }
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    server = Server();
    alicePerson = await Person.create();
    bobPerson = await Person.create();
    keys = FakeKeySource()
      ..current[aliceId] = alicePerson.key.base64
      ..current[bobId] = bobPerson.key.base64;
    alert = FakeAlert();
  });
  tearDown(() async {
    alice.call.hangup();
    bob.call.hangup();
    await settle();
    debugDefaultTargetPlatformOverride = null;
    await Hive.close();
  });

  /// [mine] 是接了系统界面的那台，另一台没有。
  void start({int mine = aliceId, bool encrypted = false}) {
    Phone phone(int id, Person person, String sdp) =>
        Phone(server, id, FakeSignal(id, person, keys), sdp, encrypted,
            alert: id == mine ? alert : const NoSystemCallAlert());
    alice = phone(aliceId, alicePerson, sdpA);
    bob = phone(bobId, bobPerson, sdpB);
  }

  List<String> logOf(String prefix) =>
      alert.log.where((l) => l.startsWith(prefix)).toList();

  WsMessage plainOffer(String callId) => WsMessage(
        type: WsMessageType.callOffer,
        fromUserId: aliceId,
        toUserId: bobId,
        ciphertext: jsonEncode({'sdp': sdpA, 'type': 'offer'}),
        metadata: {'call_id': callId},
        timestamp: 0,
      );

  for (final encrypted in [false, true]) {
    final kind = encrypted ? '密文' : '明文';
    test('$kind拨出：拿麦克风之前就告诉系统，编号和 offer 的相同，是 32 位十六进制', () async {
      start(encrypted: encrypted);
      alert.onOutgoing = () => expect(alice.streams, isEmpty);
      await alice.call.makeCall(bobId);
      await settle();
      final callId =
          server.sent('call_offer').single.metadata!['call_id'] as String;
      expect(callId, matches(hex32));
      expect(logOf('拨出'), ['拨出 $callId $bobId']);
      expect(alice.streams, hasLength(1));

      alert.controller.add(const SystemCallAudioActive(true));
      await settle();
      final before = routed;
      await bob.call.answerCall();
      await settle();
      expect(alice.call.state, CallState.connected);
      expect(logOf('接通'), ['接通 $callId']);
      await alice.call.ensureInCallAudioReady();
      expect(routed, greaterThan(before));
      alice.call.hangup();
      await settle();
      expect(logOf('忙'), ['忙 true', '忙 false']);
    });
  }

  test('两通的编号不同', () async {
    start();
    final ids = <Object?>{};
    for (var i = 0; i < 3; i++) {
      await alice.call.makeCall(bobId);
      await settle();
      alice.call.hangup();
      await settle();
    }
    ids.addAll(server.sent('call_offer').map((m) => m.metadata!['call_id']));
    expect(ids, hasLength(3));
  });

  test('系统通话期间不自己配置音频会话；系统激活后重设一次扬声器', () async {
    start();
    await alice.call.makeCall(bobId);
    await settle();
    final fromBob = configured;
    expect(fromBob, 0);
    expect(routed, 0);
    alert.controller.add(const SystemCallAudioActive(true));
    await settle();
    expect(routed, 1);
    alert.controller.add(const SystemCallAudioActive(false));
    alert.controller.add(const SystemCallAudioActive(true));
    await settle();
    expect(routed, 2, reason: '被别的电话打断后恢复');
    alice.call.hangup();
    await settle();
    expect(configured, 0);
  });

  test('原生没接受拨出：照原来的自己管音频，系统里的收掉，结束时不再收一次', () async {
    start();
    alert.accepts = false;
    await alice.call.makeCall(bobId);
    await settle();
    expect(configured, 1);
    expect(server.sent('call_offer'), hasLength(1));
    // 可能只是答复得晚：系统里的那一通要收掉，不然音频一直等它激活
    expect(logOf('结束'), hasLength(1));
    alice.call.hangup();
    await settle();
    expect(logOf('结束'), hasLength(1));
  });

  // 没有协调器：登出、设备被移除、登录失效、闸门关闭时它先被停掉
  for (final connect in [false, true]) {
    for (final (name, finish, reason) in <(String, void Function(), String)>[
      ('挂断', () => alice.call.hangup(), 'remote_ended'),
      ('设备被移除', () => alice.call.endForDeviceRemoval(), 'remote_ended'),
      ('对方挂断', () => bob.call.hangup(), 'remote_ended'),
    ]) {
      if (!connect && name == '对方挂断') continue;
      test('${connect ? '接通后' : '拨出中'}$name：不靠协调器，自己收掉系统通话', () async {
        start();
        alert.system = false; // 问能力超时过一次也一样
        await alice.call.makeCall(bobId);
        await settle();
        if (connect) {
          await bob.call.answerCall();
          await settle();
        }
        expect(logOf('结束'), isEmpty);
        finish();
        await settle();
        final callId = server.sent('call_offer').single.metadata!['call_id'];
        expect(logOf('结束'), ['结束 $callId $reason']);
      });
    }
  }

  test('在系统界面上接听的来电，结束时也自己收掉；没经过系统的不收', () async {
    const callId = '00112233445566778899aabbccddeeff';
    start(mine: bobId);
    for (final system in [true, false]) {
      final id = system ? callId : callId.replaceFirst('00', 'ff');
      server.deliver(plainOffer(id));
      await settle();
      if (system) bob.call.useSystemAudio(id);
      await bob.call.answerIncoming(id);
      await settle();
      bob.call.endForDeviceRemoval();
      await settle();
      expect(logOf('结束'), ['结束 $callId remote_ended']);
    }
  });

  test('接听没成按本机失败处理：回的是设备原因，不是手动拒接', () async {
    const callId = '00112233445566778899aabbccddeeff';
    start(mine: bobId);
    server.deliver(plainOffer(callId));
    await settle();
    bob.call.failIncoming('别的');
    expect(bob.call.state, CallState.incoming);
    bob.call.failIncoming(callId);
    await settle();
    expect(bob.call.state, CallState.idle);
    expect(server.sent('call_reject').single.metadata,
        {'call_id': callId, 'reason': CallRejectReason.deviceError});
  });

  test('接通后系统一直没激活音频：5 秒后改由应用自己管', () {
    fakeAsync((async) {
      start();
      alice.call.makeCall(bobId);
      async.elapse(const Duration(seconds: 1));
      bob.call.answerCall();
      async.elapse(const Duration(seconds: 1));
      final base = configured; // Bob 那台没有系统界面，自己配置过
      expect(alice.call.state, CallState.connected);
      async.elapse(const Duration(milliseconds: 3900));
      expect(logOf('接通'), hasLength(1));
      expect(configured, base);
      async.elapse(const Duration(seconds: 1));
      expect(logOf('接通').last, '接通 ');
      expect(configured, base + 1);
      alice.call.hangup();
      async.elapse(const Duration(seconds: 1));
    });
  });

  test('激活过的不会被改掉', () {
    fakeAsync((async) {
      start();
      alice.call.makeCall(bobId);
      async.elapse(const Duration(seconds: 1));
      alert.controller.add(const SystemCallAudioActive(true));
      bob.call.answerCall();
      async.elapse(const Duration(seconds: 10));
      expect(logOf('接通'), hasLength(1));
      alice.call.hangup();
      async.elapse(const Duration(seconds: 1));
    });
  });

  test('告诉系统的途中挂断：不拿麦克风，系统界面收掉', () async {
    start();
    alert.holdOutgoing = Completer();
    unawaited(alice.call.makeCall(bobId));
    await settle();
    alice.call.hangup();
    alert.holdOutgoing!.complete();
    await settle();
    expect(alice.streams, isEmpty);
    expect(server.sent('call_offer'), isEmpty);
    expect(logOf('结束'), hasLength(1));
  });

  test('安卓、电脑不走系统通话', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    start();
    await alice.call.makeCall(bobId);
    await settle();
    expect(logOf('拨出'), isEmpty);
    expect(configured, 1);
  });

  test('静音两边同步，不成环；没变也回报', () async {
    start();
    await alice.call.makeCall(bobId);
    await settle();
    final track = alice.streams.single.track;
    alice.call.toggleMute();
    expect(logOf('静音'), ['静音 true']);
    alert.controller.add(const SystemCallSetMuted(false));
    expect((alice.call.isMuted, track.enabled), (false, true));
    alert.controller.add(const SystemCallSetMuted(false));
    alert.controller.add(const SystemCallSetMuted(true));
    expect((alice.call.isMuted, track.enabled), (true, false));
    expect(logOf('静音'), ['静音 true', '静音 false', '静音 false', '静音 true']);
    alice.call.hangup();
    alert.controller.add(const SystemCallSetMuted(true));
    expect(alice.call.isMuted, isFalse, reason: '没有电话时不改');
    expect(alert.log.last, '静音 false');
  });

  group('接听', () {
    test('旧格式通话号：应用内照常接听，自己管音频，接通照样上报', () async {
      const legacy = '1700000000000-123456';
      start(mine: bobId);
      server.deliver(plainOffer(legacy));
      await settle();
      expect(bob.call.state, CallState.incoming);
      await bob.call.answerIncoming(legacy);
      await settle();
      expect(bob.call.state, CallState.connected);
      expect(configured, greaterThan(0));
      expect(logOf('接通'), ['接通 $legacy']);
      expect(server.sent('call_answer'), hasLength(1));
      expect(logOf('忙'), ['忙 true']);
    });

    test('从推送拉起、在系统界面上接听的明文语音：offer 到了就接通，不自己配置音频', () async {
      const callId = '00112233445566778899aabbccddeeff';
      start(mine: bobId);
      final c = CallAlertCoordinator(
        callService: bob.call,
        alert: alert,
        systemCalls: true,
        ensureAlive: () async {},
        isConnected: () => true,
        onConnected: const Stream.empty(),
        presentAnsweredCall: (id, _) => bob.call.answerIncoming(id),
        onAnswerFailed: (_, __) => fail('不该失败'),
      );
      addTearDown(c.dispose);
      c.handle(SystemCallIncoming(
          callId, aliceId, DateTime.now().millisecondsSinceEpoch + 40000));
      c.handle(const SystemCallAnswer(callId, aliceId));
      await settle();
      expect(bob.streams, isEmpty);
      server.deliver(plainOffer(callId));
      await settle();
      expect(bob.call.state, CallState.connected);
      expect(logOf('接通'), ['接通 $callId']);
      expect(configured, 0);
    });

    test('应用内接听的新格式来电：自己管音频，接通照样上报', () async {
      const callId = '00112233445566778899aabbccddeeff';
      start(mine: bobId);
      server.deliver(plainOffer(callId));
      await settle();
      await bob.call.answerIncoming(callId);
      await settle();
      expect(configured, greaterThan(0));
      expect(logOf('接通'), ['接通 $callId']);
      bob.call.hangup();
      await settle();
      expect(alert.log.last, '忙 false');
    });
  });
}
