// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 通话信令加密接入（规格 1.5）：两个 CallService 经假服务器互通。
// 假 PeerConnection 记录每一份 SDP 和 ICE，服务器可以改、扣、重放任意信令。
import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/api_service.dart';
import 'package:bat_talk/services/call_diagnostics_service.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/e2ee/call_signal_codec.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/system_call_alert.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_security_view.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';
import 'e2ee/e2ee_test_helpers.dart';

const aliceId = 1, bobId = 2;
final sdpA = bundledSdp(vectors['sdpA'] as String);
final sdpB = bundledSdp(vectors['sdpB'] as String);

class _Fake {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class FakeApi extends _Fake implements ApiService {}

class FakeDiag extends _Fake implements CallDiagnosticsService {
  @override
  Future<void> flushNow() async {}
}

class FakeWs extends _Fake implements WebSocketService {
  final Server server;
  final int userId;
  final incoming = StreamController<WsMessage>.broadcast(sync: true);
  FakeWs(this.server, this.userId);

  /// 拨号前确认连接的结果，默认是通的。
  Future<bool> Function() ready = () async => true;

  @override
  Future<bool> waitUntilReady(
          {Duration timeout = const Duration(seconds: 10)}) =>
      ready();

  @override
  bool isConnected = true;

  /// 长连接重新连上。
  final connected = StreamController<void>.broadcast(sync: true);
  @override
  Stream<void> get onConnected => connected.stream;

  @override
  Stream<WsMessage> get messageStream => incoming.stream;

  @override
  void sendCallSignal({
    required String type,
    required int toUserId,
    String? ciphertext,
    Map<String, dynamic>? metadata,
  }) =>
      server.onSend(WsMessage(
        type: type,
        fromUserId: userId,
        toUserId: toUserId,
        ciphertext: ciphertext,
        metadata: metadata,
        timestamp: 0,
      ));
}

/// 假服务器：记下全部信令。[intercept] 返回要实际投递的内容。
class Server {
  final Map<int, FakeWs> online = {};
  final List<WsMessage> log = [];
  List<WsMessage> Function(WsMessage msg)? intercept;

  void onSend(WsMessage msg) {
    log.add(msg);
    for (final m in intercept?.call(msg) ?? [msg]) {
      scheduleMicrotask(() => deliver(m));
    }
  }

  void deliver(WsMessage msg) => online[msg.toUserId]?.incoming.add(msg);

  List<WsMessage> sent(String type, {int? from}) => log
      .where((m) => m.type == type && (from == null || m.fromUserId == from))
      .toList();
}

WsMessage edited(WsMessage m, {String? ciphertext, String? type}) => WsMessage(
      type: type ?? m.type,
      fromUserId: m.fromUserId,
      toUserId: m.toUserId,
      ciphertext: ciphertext ?? m.ciphertext,
      metadata: m.metadata,
      timestamp: 0,
    );

class FakeSignal extends _Fake implements SignalProtocolService {
  FakeSignal(this.userId, this.person, this.source);
  int userId;
  final Person person;
  final FakeKeySource source;
  bool readOnly = false;

  @override
  late final ContactKeyService contactKeys = ContactKeyService(
    currentUserId: () => userId,
    storagePrefix: () => keyStoragePrefix,
    loadKeyPair: () async => person.pair,
    source: source,
  );
  @override
  int? get currentUserId => userId;
  @override
  String get keyStoragePrefix => prefixOf(userId);
  @override
  bool get identityReadOnly => readOnly;
  @override
  void ensureIdentityWritable() {
    if (readOnly) throw const IdentityReadOnlyException();
  }
}

class FakeTrack extends _Fake implements MediaStreamTrack {
  bool stopped = false;
  @override
  bool enabled = false;
  @override
  String? get id => 'mic';
  @override
  Future<void> stop() async => stopped = true;
}

class FakeStream extends _Fake implements MediaStream {
  final track = FakeTrack();
  @override
  List<MediaStreamTrack> getTracks() => [track];
  @override
  List<MediaStreamTrack> getAudioTracks() => [track];
  @override
  Future<void> dispose() async {}
}

class FakePc extends _Fake implements RTCPeerConnection {
  final Phone phone;
  FakePc(this.phone);
  RTCSessionDescription? local, remote;
  final List<String> candidates = [];
  bool closed = false;
  int remoteCalls = 0;

  @override
  Function(RTCIceCandidate candidate)? onIceCandidate;
  @override
  Function(RTCPeerConnectionState state)? onConnectionState;
  @override
  Function(RTCIceConnectionState state)? onIceConnectionState;

  @override
  Future<RTCSessionDescription> createOffer([Map? constraints]) async {
    await phone.gate('createOffer');
    return RTCSessionDescription(phone.sdp, 'offer');
  }

  @override
  Future<RTCSessionDescription> createAnswer([Map? constraints]) async {
    await phone.gate('createAnswer');
    return RTCSessionDescription(phone.sdp, 'answer');
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    local = description;
    // 真实实现也是从这里开始收集，早于 offer / answer 发出
    for (var i = 1; i <= 2; i++) {
      onIceCandidate?.call(RTCIceCandidate(phone.candidate(i), '0', 0));
    }
    await phone.gate('setLocal');
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    remoteCalls++;
    await phone.gate('setRemote');
    remote = description;
  }

  @override
  Future<RTCSessionDescription?> getRemoteDescription() async => remote;
  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async =>
      candidates.add(candidate.candidate!);
  @override
  Future<RTCRtpSender> addTrack(MediaStreamTrack track,
          [MediaStream? stream]) async =>
      FakeSender();
  @override
  Future<void> close() async => closed = true;

  // 密文通话会带上视频段和控制通道，这里只要求调用不出错
  @override
  Future<RTCRtpTransceiver> addTransceiver(
          {MediaStreamTrack? track,
          RTCRtpMediaType? kind,
          RTCRtpTransceiverInit? init}) async =>
      FakeTransceiver();
  @override
  Future<RTCDataChannel> createDataChannel(
          String label, RTCDataChannelInit init) async =>
      FakeChannel();
  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async => [];
}

class FakeSender extends _Fake implements RTCRtpSender {
  @override
  String get senderId => 'video';
}

class FakeTransceiver extends _Fake implements RTCRtpTransceiver {
  @override
  RTCRtpSender get sender => FakeSender();
}

class FakeChannel extends _Fake implements RTCDataChannel {
  @override
  Future<void> close() async {}
}

/// 一台手机。
class Phone {
  final Server server;
  final int userId;
  final FakeSignal signal;
  String sdp;
  final List<FakePc> pcs = [];
  final List<FakeStream> streams = [];
  final List<CallStateEvent> events = [];
  final List<CallNotice> notices = [];

  /// 不再提示、只用来收掉系统来电界面的拒绝。
  int repeatedRefusals = 0;
  final List<CallSecurityPhase> phases = [];
  late CallService call;

  /// 停在哪一步，放行前一直等。
  final Map<String, Completer<void>> gates = {};
  Future<void> gate(String step) => gates[step]?.future ?? Future.value();
  Completer<void> hold(String step) => gates[step] = Completer<void>();

  /// 系统通话界面，默认没有。
  final SystemCallAlert alert;

  Phone(this.server, this.userId, this.signal, this.sdp, bool encrypted,
      {this.alert = const NoSystemCallAlert()}) {
    start(encrypted);
  }

  /// 重新启动 App：新的服务对象，落盘的数据还在。
  void start(bool encrypted) {
    final ws = server.online[userId] = FakeWs(server, userId);
    call = CallService.withDependencies(
      wsService: ws,
      apiService: FakeApi(),
      diagService: FakeDiag(),
      signalService: signal,
      peerConnection: (_) async {
        await gate('pc');
        final pc = FakePc(this);
        pcs.add(pc);
        return pc;
      },
      userMedia: (_) async {
        await gate('mic');
        final stream = FakeStream();
        streams.add(stream);
        return stream;
      },
      sendEncryptedCall: encrypted,
      alert: alert,
    )..initialize();
    call.stateStream.listen(events.add);
    call.security.addListener(() => phases.add(phase));
    call.noticeStream.listen((r) {
      if (r.repeated) {
        repeatedRefusals++;
      } else {
        notices.add(r.notice);
      }
    });
  }

  String candidate(int i) => 'candidate:$userId-$i typ host';
  bool get rang => events.any((e) => e.state == CallState.incoming);
  CallNotice? get endNotice =>
      events.lastWhere((e) => e.state == CallState.ended).notice;
  CallSecurityPhase get phase => call.security.value.phase;
}

Future<void> settle() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Server server;
  late FakeKeySource keys;
  late Person alicePerson, bobPerson, mallory;
  late Phone alice, bob;
  late Box box;
  late Uint8List sessionKey;

  setUpAll(() {
    // 音频插件直接应答，不用等真实的事件循环，假时钟里才走得动
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.av_audio_session',
      'com.ryanheise.android_audio_manager',
      'FlutterWebRTC.Method',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
  });
  setUp(() async {
    box = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    server = Server();
    alicePerson = await Person.create();
    bobPerson = await Person.create();
    mallory = await Person.create();
    sessionKey = await alicePerson.sessionWith(bobPerson.key);
    keys = FakeKeySource()
      ..current[aliceId] = alicePerson.key.base64
      ..current[bobId] = bobPerson.key.base64;
  });
  tearDown(() async {
    alice.call.hangup();
    bob.call.hangup();
    await settle();
    await box.clear();
    await Hive.close();
  });

  void connect({bool a = true, bool b = true}) {
    alice = Phone(server, aliceId, FakeSignal(aliceId, alicePerson, keys), sdpA, a);
    bob = Phone(server, bobId, FakeSignal(bobId, bobPerson, keys), sdpB, b);
  }

  /// 打通到双方接通。
  Future<void> callThrough() async {
    await alice.call.makeCall(bobId);
    await settle();
    expect(bob.call.state, CallState.incoming);
    await bob.call.answerCall();
    await settle();
  }

  test('拨号时连接已断：等重连好了再发呼叫；连不上就提示网络中断，不发呼叫', () async {
    connect();
    final reconnected = Completer<bool>();
    server.online[aliceId]!.ready = () => reconnected.future;
    final calling = alice.call.makeCall(bobId);
    await settle();
    expect(server.sent(WsMessageType.callOffer), isEmpty);
    expect(alice.call.state, CallState.outgoing);
    reconnected.complete(true);
    await calling;
    await settle();
    expect(server.sent(WsMessageType.callOffer), hasLength(1));
    expect(bob.call.state, CallState.incoming);
    alice.call.hangup();
    await settle();

    // 等的时候挂断，连上以后也不能再发出去
    server.log.clear();
    final late = Completer<bool>();
    server.online[aliceId]!.ready = () => late.future;
    final cancelled = alice.call.makeCall(bobId);
    await settle();
    alice.call.hangup();
    late.complete(true);
    await cancelled;
    await settle();
    expect(server.sent(WsMessageType.callOffer), isEmpty);

    server.online[aliceId]!.ready = () async => false;
    await alice.call.makeCall(bobId);
    await settle();
    expect(server.sent(WsMessageType.callOffer), isEmpty);
    expect(alice.call.state, CallState.idle);
  });

  void expectConnected() {
    expect(alice.call.state, CallState.connected);
    expect(bob.call.state, CallState.connected);
    // 双方 PeerConnection 拿到的就是对方交给 setLocalDescription 的那一份
    expect(bob.pcs.single.remote!.sdp, alice.pcs.single.local!.sdp);
    expect(alice.pcs.single.remote!.sdp, bob.pcs.single.local!.sdp);
    expect(alice.pcs.single.candidates, [bob.candidate(1), bob.candidate(2)]);
    expect(bob.pcs.single.candidates, [alice.candidate(1), alice.candidate(2)]);
  }

  test('接听时连接已断：等重连好了再发应答；连不上就提示网络中断，不会假装接通', () async {
    connect();
    await alice.call.makeCall(bobId);
    await settle();
    final reconnected = Completer<bool>();
    server.online[bobId]!.ready = () => reconnected.future;
    final answering = bob.call.answerCall();
    await settle();
    expect(server.sent(WsMessageType.callAnswer), isEmpty);
    expect(bob.call.state, isNot(CallState.connected));
    reconnected.complete(true);
    await answering;
    await settle();
    expect(server.sent(WsMessageType.callAnswer), hasLength(1));
    expectConnected();
    alice.call.hangup();
    await settle();

    server.log.clear();
    await alice.call.makeCall(bobId);
    await settle();
    server.online[bobId]!.ready = () async => false;
    await bob.call.answerCall();
    await settle();
    expect(server.sent(WsMessageType.callAnswer), isEmpty);
    expect(bob.call.state, CallState.idle);
  });

  /// 以 Alice 的身份造一条 offer。
  Future<(CallerCallSession, WsMessage)> craftOffer(
      {DateTime? now, String? sdp, Uint8List? key}) async {
    final session = CallerCallSession(
        sessionKey: key ?? sessionKey,
        callerUserId: aliceId,
        calleeUserId: bobId);
    final content = await session.createOffer(sdp ?? sdpA, now: now);
    return (
      session,
      WsMessage(
        type: WsMessageType.callOffer,
        fromUserId: aliceId,
        toUserId: bobId,
        ciphertext: content,
        metadata: {'call_id': session.callId},
        timestamp: 0,
      )
    );
  }

  group('明文、密文互通', () {
    test('都是第一版：明文接通，双方标「未加密」，没有 emoji', () async {
      connect(a: false, b: false);
      await callThrough();
      expectConnected();
      expect(isPlainCallSignal(server.sent('call_offer').single.ciphertext!),
          isTrue);
      expect(server.sent('call_sas'), isEmpty);
      for (final p in [alice, bob]) {
        expect(p.phase, CallSecurityPhase.plain);
        expect(p.call.security.value.emoji, isEmpty);
      }
    });

    group('视频优先 VP8', () {
      late String h264First;
      setUp(() {
        final samples = jsonDecode(
            File('test/e2ee/call_sdp_samples.json').readAsStringSync()) as Map;
        h264First = (samples['ios'] as Map)
            .values
            .whereType<String>()
            .firstWhere((s) => s.contains('m=video'));
        expect(preferVp8(h264First), isNot(h264First));
      });

      test('主叫：发出去的、自己用的、对方收到的是同一份，emoji 照样一致', () async {
        connect();
        alice.sdp = h264First;
        await callThrough();
        expectConnected();
        expect(alice.pcs.single.local!.sdp, preferVp8(h264First));
        expect(alice.phase, CallSecurityPhase.emojiReady);
        expect(alice.call.security.value.emoji, bob.call.security.value.emoji);
      });

      test('旧版主叫发来 H264 在前的 offer：被叫自己换顺序', () async {
        connect();
        final (_, offer) = await craftOffer(sdp: h264First);
        server.deliver(offer);
        await settle();
        expect(bob.call.state, CallState.incoming);
        await bob.call.answerCall();
        await settle();
        expect(bob.pcs.single.remote!.sdp, preferVp8(h264First));
        expect(server.sent('call_answer'), hasLength(1));
      });
    });

    for (final b in [false, true]) {
      test('主叫第二版、被叫${b ? "第二版" : "第一版"}：全程密文，emoji 一致', () async {
        connect(a: true, b: b);
        await callThrough();
        expectConnected();
        for (final m in server.log.where((m) => m.ciphertext != null)) {
          expect(isPlainCallSignal(m.ciphertext!), isFalse, reason: m.type);
        }
        expect(alice.phase, CallSecurityPhase.emojiReady);
        expect(bob.phase, CallSecurityPhase.emojiReady);
        expect(alice.call.security.value.emoji, hasLength(6));
        expect(alice.call.security.value.emoji, bob.call.security.value.emoji);
      });
    }

    test('主叫第一版、被叫第二版：不响铃，双方都有升级提示', () async {
      connect(a: false, b: true);
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.rang, isFalse);
      expect(server.sent('call_reject').single.metadata!['reason'],
          'upgrade_required');
      expect(alice.endNotice, CallNotice.selfUpgradeRequired);
      expect(bob.notices, [CallNotice.peerUpgradeRequired]);
    });

    test('不传开关就是新规则：拨语音发密文；明文来电不响铃，回绝并提示对方升级', () async {
      connect(a: false);
      final ws = server.online[bobId] = FakeWs(server, bobId);
      final call = CallService.withDependencies(
        wsService: ws,
        apiService: FakeApi(),
        diagService: FakeDiag(),
        signalService: bob.signal,
        peerConnection: (_) async => FakePc(bob),
        userMedia: (_) async => FakeStream(),
      )..initialize();
      final states = <CallState>[];
      final notices = <CallNotice>[];
      call.stateStream.listen((e) => states.add(e.state));
      call.noticeStream.listen((r) => notices.add(r.notice));

      await alice.call.makeCall(bobId);
      await settle();
      expect(isPlainCallSignal(server.sent('call_offer').single.ciphertext!),
          isTrue);
      expect(states, isEmpty);
      expect(server.sent('call_ringing'), isEmpty);
      expect(server.sent('call_reject').single.metadata!['reason'],
          'upgrade_required');
      expect(notices, [CallNotice.peerUpgradeRequired]);

      await call.makeCall(aliceId);
      await settle();
      expect(
          isPlainCallSignal(
              server.sent('call_offer', from: bobId).single.ciphertext!),
          isFalse);
    });

    test('密文通话收到明文 answer：挂断并提示对方升级', () async {
      connect();
      server.intercept = (m) => [
            m.type == 'call_answer'
                ? edited(m, ciphertext: jsonEncode({'sdp': sdpB, 'type': 'answer'}))
                : m
          ];
      await callThrough();
      expect(alice.endNotice, CallNotice.peerUpgradeRequired);
      expect(alice.pcs.single.remote, isNull);
      expect(server.sent('call_hangup', from: aliceId), hasLength(1));
      expect(bob.call.state, CallState.idle);
    });

    test('明文通话收到密文 answer、密文通话收到明文 ICE：忽略', () async {
      connect(a: false, b: false);
      await alice.call.makeCall(bobId);
      await settle();
      final (_, offer) = await craftOffer();
      final callId = server.sent('call_offer').single.metadata;
      server.deliver(WsMessage(
          type: 'call_answer',
          fromUserId: bobId,
          toUserId: aliceId,
          ciphertext: offer.ciphertext,
          metadata: callId,
          timestamp: 0));
      await settle();
      expect(alice.call.state, CallState.ringing);
      alice.call.hangup();
      await settle();

      alice.start(true);
      alice.pcs.clear();
      bob.pcs.clear();
      await callThrough();
      final before = [...bob.pcs.single.candidates];
      server.deliver(edited(server.sent('call_ice', from: aliceId).last,
          ciphertext: jsonEncode({
            'candidate': 'candidate:evil typ relay',
            'sdpMid': '0',
            'sdpMLineIndex': 0
          })));
      await settle();
      expect(bob.pcs.single.candidates, before);
    });
  });

  group('服务器改动信令', () {
    test('改密文 offer：不响铃也不回应', () async {
      connect();
      server.intercept = (m) => [
            m.type == 'call_offer'
                ? edited(m,
                    ciphertext: editEnvelope(
                        m.ciphertext!, (j) => flipByte(j, 'ct', 5)))
                : m
          ];
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.rang, isFalse);
      expect(bob.notices, isEmpty);
      expect(server.sent('call_reject'), isEmpty);
    });

    test('第一版被叫：把密文 offer 换成明文，主叫不会接通', () async {
      connect(a: true, b: false);
      server.intercept = (m) => [
            m.type == 'call_offer'
                ? edited(m, ciphertext: jsonEncode({'sdp': sdpA, 'type': 'offer'}))
                : m
          ];
      await callThrough();
      expect(alice.pcs.single.remote, isNull);
      expect(alice.endNotice, CallNotice.peerUpgradeRequired);
      expect(bob.phases, [CallSecurityPhase.plain, CallSecurityPhase.none]);
    });

    test('改过的 answer 被忽略，真的到了照样接通', () async {
      connect();
      server.intercept = (m) => [
            if (m.type == 'call_answer')
              edited(m,
                  ciphertext:
                      editEnvelope(m.ciphertext!, (j) => flipByte(j, 'ct', 5))),
            m,
          ];
      await callThrough();
      expectConnected();
    });

    test('承诺不符：被叫挂断', () async {
      connect();
      server.intercept = (m) => m.type == 'call_sas' ? [] : [m];
      await callThrough();
      final reveal = server.sent('call_sas').single;
      server.deliver(edited(reveal,
          ciphertext: await encryptCallSas(
            callerRandom: newCallSasRandom(),
            sessionKey: sessionKey,
            callId: reveal.metadata!['call_id'] as String,
            fromUserId: aliceId,
            toUserId: bobId,
          )));
      await settle();
      expect(bob.call.state, CallState.idle);
      expect(bob.endNotice, CallNotice.securityCheckFailed);
      expect(server.sent('call_hangup', from: bobId), hasLength(1));
    });

    test('指纹不合规：offer 里的不响铃，answer 里的挂断', () async {
      connect();
      // 状态对象不肯生成这样的 offer，直接用底层函数造
      final twoPrints = '$sdpA\r\n${sdpB.split('\n').firstWhere((l) => l.contains('a=fingerprint')).trim()}\r\n';
      final callId = newCallId();
      server.deliver(WsMessage(
        type: 'call_offer',
        fromUserId: aliceId,
        toUserId: bobId,
        ciphertext: await encryptCallOffer(
          sdp: twoPrints,
          callerRandom: newCallSasRandom(),
          sessionKey: sessionKey,
          callId: callId,
          fromUserId: aliceId,
          toUserId: bobId,
        ),
        metadata: {'call_id': callId},
        timestamp: 0,
      ));
      await settle();
      expect(bob.rang, isFalse);
      expect(bob.notices, [CallNotice.securityCheckFailed]);
      expect(server.sent('call_reject').single.metadata!['reason'],
          CallRejectReason.securityCheckFailed);

      await alice.call.makeCall(bobId);
      await settle();
      final offer = server.sent('call_offer').last;
      server.deliver(WsMessage(
        type: 'call_answer',
        fromUserId: bobId,
        toUserId: aliceId,
        ciphertext: await encryptCallAnswer(
          sdp: twoPrints,
          offerCiphertext: offer.ciphertext!,
          calleeRandom: newCallSasRandom(),
          sessionKey: sessionKey,
          callId: offer.metadata!['call_id'] as String,
          fromUserId: bobId,
          toUserId: aliceId,
        ),
        metadata: offer.metadata,
        timestamp: 0,
      ));
      await settle();
      expect(alice.pcs.single.remote, isNull);
      expect(alice.endNotice, CallNotice.securityCheckFailed);
    });
  });

  group('重放', () {
    test('当前通话的 offer：不回忙线；结束后、重启后重放都不再响铃', () async {
      connect();
      await alice.call.makeCall(bobId);
      await settle();
      final offer = server.sent('call_offer').single;
      server.deliver(offer);
      await settle();
      expect(server.sent('call_busy'), isEmpty);
      expect(alice.call.state, CallState.ringing);

      alice.call.hangup();
      await settle();
      bob.events.clear();
      server.deliver(offer);
      await settle();
      bob.start(true);
      server.deliver(offer);
      await settle();
      expect(bob.rang, isFalse);
    });

    test('同一条 offer 几乎同时到两次：只响一次', () async {
      connect();
      server.intercept = (m) => m.type == 'call_offer' ? [m, m] : [m];
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.events.where((e) => e.state == CallState.incoming),
          hasLength(1));
      expect(server.sent('call_busy'), isEmpty);
    });

    test('answer、call_sas、ICE：各只生效一次，通话不受影响', () async {
      connect();
      server.intercept = (m) => m.type == 'call_offer' ? [m] : [m, m];
      await callThrough();
      expectConnected();
      final emoji = bob.call.security.value.emoji;
      for (final type in ['call_answer', 'call_sas', 'call_ice']) {
        server.sent(type).forEach(server.deliver);
      }
      await settle();
      expectConnected();
      expect(server.sent('call_sas'), hasLength(1));
      expect(bob.call.security.value.emoji, emoji);
    });

    test('上一通的 answer 不能用在下一通', () async {
      connect();
      await callThrough();
      final old = server.sent('call_answer').single;
      alice.call.hangup();
      await settle();
      alice.pcs.clear();
      await alice.call.makeCall(bobId);
      await settle();
      server.deliver(WsMessage(
          type: old.type,
          fromUserId: bobId,
          toUserId: aliceId,
          ciphertext: old.ciphertext,
          metadata: server.sent('call_offer').last.metadata,
          timestamp: 0));
      await settle();
      expect(alice.call.state, CallState.ringing);
      expect(alice.pcs.single.remote, isNull);
    });
  });

  group('已处理的来电', () {
    WsMessage plainOffer(String callId, {int from = aliceId}) => WsMessage(
        type: 'call_offer',
        fromUserId: from,
        toUserId: bobId,
        ciphertext: jsonEncode({'sdp': sdpA, 'type': 'offer'}),
        metadata: {'call_id': callId},
        timestamp: 0);
    String? stored() =>
        box.get('${prefixOf(bobId)}handled_call_ids') as String?;

    test('明文来电只记在内存，不落盘，重放不再响铃；密文的才落盘', () async {
      connect(a: false, b: false);
      server.deliver(plainOffer('p1'));
      await settle();
      expect(bob.rang, isTrue);
      bob.call.rejectCall();
      await settle();
      bob.events.clear();
      server.deliver(plainOffer('p1'));
      await settle();
      expect(bob.rang, isFalse);
      expect(stored(), isNull);

      final (session, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      expect(stored(), isNull, reason: '还在响铃，不算已处理');
      bob.call.rejectCall();
      await settle();
      expect(stored(), contains(session.callId));
    });

    test('解不开的来电不落盘', () async {
      connect();
      final (_, bad) = await craftOffer(key: Uint8List(32));
      server.deliver(bad);
      await settle();
      expect(stored(), isNull);
    });

    test('忙线时到的来电：回忙线带 call_id，挂断后重放不响铃', () async {
      connect();
      await callThrough();
      final (session, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      expect(server.sent('call_busy').single.metadata,
          {'call_id': session.callId});
      expectConnected();
      bob.call.hangup();
      await settle();
      bob.events.clear();
      server.deliver(offer);
      await settle();
      expect(bob.rang, isFalse);
    });

    test('call_id 过长直接丢弃', () async {
      connect(a: false, b: false);
      server.deliver(plainOffer('x' * (kMaxCallIdLength + 1)));
      await settle();
      expect(bob.rang, isFalse);
      server.deliver(plainOffer('x' * kMaxCallIdLength));
      await settle();
      expect(bob.rang, isTrue);
    });

    test('内存记录按发送者限额，刷不掉别人的', () {
      final memory = RecentOfferMemory()..add('a', 'keep');
      for (var i = 0; i <= RecentOfferMemory.maxPerSender; i++) {
        memory.add('b', '$i');
      }
      expect(memory.contains('a', 'keep'), isTrue);
      expect(memory.contains('b', '0'), isFalse);
      expect(memory.contains('b', '1'), isTrue);
      for (var i = 0; i < RecentOfferMemory.maxSenders; i++) {
        memory.add('s$i', 'x');
      }
      expect(memory.contains('a', 'keep'), isFalse);
    });

    test('启动时清掉过期的', () async {
      connect();
      final key = '${prefixOf(bobId)}handled_call_ids';
      final now = DateTime.now().millisecondsSinceEpoch;
      await box.put(key, jsonEncode({'9|old': 0, '9|new': now}));
      bob.start(true);
      await settle();
      expect(jsonDecode(stored()!), {'9|new': now});
      await box.put(key, jsonEncode({'9|old': 0}));
      bob.start(true);
      await settle();
      expect(box.containsKey(key), isFalse);
    });

    test('被拒的来电：同一发送者限频提示，每次仍回拒绝；不同发送者各自提示', () async {
      connect(a: false, b: true);
      for (final id in ['a', 'b', 'c']) {
        server.deliver(plainOffer(id));
      }
      server.deliver(plainOffer('d', from: 55));
      await settle();
      expect(bob.notices, hasLength(2));
      expect(server.sent('call_reject'), hasLength(4));
    });
  });

  test('明文通话只接受第一个 answer', () async {
    connect(a: false, b: false);
    final gate = alice.hold('setRemote');
    server.intercept = (m) => [
          m,
          if (m.type == 'call_answer')
            edited(m, ciphertext: jsonEncode({'sdp': 'evil', 'type': 'answer'}))
        ];
    await callThrough();
    gate.complete();
    await settle();
    expect(alice.pcs.single.remoteCalls, 1);
    expectConnected();
  });

  test('通话结束后清空校验状态', () async {
    connect();
    await callThrough();
    expect(alice.call.security.value.emoji, isNotEmpty);
    alice.call.hangup();
    await settle();
    for (final p in [alice, bob]) {
      expect(p.phase, CallSecurityPhase.none);
      expect(p.call.security.value.emoji, isEmpty);
    }
  });

  test('主叫没有麦克风权限：提示去开权限，对方没响过铃，不留通话记录', () async {
    connect();
    final gate = alice.hold('mic');
    unawaited(alice.call.makeCall(bobId));
    await settle();
    gate.completeError(
        'Unable to getUserMedia: DOMException, NotAllowedError');
    await settle();
    expect(alice.endNotice, CallNotice.microphoneDenied);
    expect(alice.events.last.leavesRecord, isFalse);
    expect(server.log, isEmpty);
    for (final lang in AppLanguage.values) {
      expect(callNoticeText(CallNotice.microphoneDenied, AppText(lang)),
          contains('Bat Talk'));
    }
  });

  test('通话记录：响过铃再取消的发，没响过就取消的不发，被叫一律不发', () async {
    connect();
    await alice.call.makeCall(bobId);
    await settle();
    expect(alice.call.state, CallState.ringing);
    alice.call.hangup();
    await settle();
    expect(alice.events.last.leavesRecord, isTrue);
    expect(bob.events.last.leavesRecord, isFalse);

    server.online.remove(bobId);
    await alice.call.makeCall(bobId);
    await settle();
    alice.call.hangup();
    expect(alice.events.last.leavesRecord, isFalse);
  });

  test('被叫麦克风打不开：主叫也结束，不会一直响', () async {
    connect();
    await alice.call.makeCall(bobId);
    await settle();
    final gate = bob.hold('mic');
    unawaited(bob.call.answerCall());
    await settle();
    gate.completeError(StateError('没有麦克风权限'));
    await settle();
    expect(bob.call.state, CallState.idle);
    // 不能发挂断：服务器会当成用户拒接，其他设备也停止响铃
    expect(server.sent('call_hangup', from: bobId), isEmpty);
    expect(server.sent('call_reject', from: bobId).single.metadata!['reason'],
        CallRejectReason.deviceError);
    expect(alice.call.state, CallState.idle);
  });

  group('多设备来电', () {
    /// 服务器发给 Bob 的 call_handled_elsewhere，发送者填主叫。
    void elsewhere(String? callId, String? reason) => server.deliver(WsMessage(
        type: WsMessageType.callHandledElsewhere,
        fromUserId: aliceId,
        toUserId: bobId,
        metadata: {
          if (callId != null) 'call_id': callId,
          if (reason != null) 'reason': reason,
        },
        timestamp: 0));
    List<String> bobSent() =>
        [for (final m in server.log) if (m.fromUserId == bobId) m.type];

    for (final (reason, endReason, notice) in [
      ('answered', CallEndReason.hangup, CallNotice.answeredElsewhere),
      ('rejected', CallEndReason.hangup, null),
      ('timeout', CallEndReason.timeout, null),
      (null, CallEndReason.hangup, null),
    ]) {
      test('响铃时收到 $reason：停止响铃，不回信令，重放不再响', () async {
        connect();
        final (session, offer) = await craftOffer();
        server.deliver(offer);
        await settle();
        expect(bob.call.state, CallState.incoming);
        server.log.clear();
        elsewhere(session.callId, reason);
        await settle();
        expect(bob.call.state, CallState.idle);
        final ended = bob.events.last;
        expect(ended.state, CallState.ended);
        expect(ended.endReason, endReason);
        expect(ended.notice, notice);
        expect(ended.isOutgoing, isFalse, reason: '通话页据此不发通话记录');
        expect(server.log, isEmpty);

        bob.events.clear();
        server.deliver(offer);
        await settle();
        expect(bob.rang, isFalse);
      });
    }

    test('call_id 不符或没有：继续响铃', () async {
      connect();
      await alice.call.makeCall(bobId);
      await settle();
      for (final id in ['other', '', null]) {
        elsewhere(id, 'answered');
      }
      await settle();
      expect(bob.call.state, CallState.incoming);
    });

    for (final (name, connectMedia) in <(String, void Function(FakePc))>[
      (
        'PeerConnection',
        (pc) => pc.onConnectionState!(
            RTCPeerConnectionState.RTCPeerConnectionStateConnected)
      ),
      (
        'ICE',
        (pc) => pc.onIceConnectionState!(
            RTCIceConnectionState.RTCIceConnectionStateConnected)
      ),
    ]) {
      test('本机已接听、媒体已连通（$name）：迟到的通知不影响通话', () async {
        connect();
        await callThrough();
        connectMedia(bob.pcs.single);
        final id = server.sent('call_offer').single.metadata!['call_id'];
        for (final reason in ['answered', 'rejected', 'timeout']) {
          elsewhere(id as String, reason);
        }
        await settle();
        expectConnected();
      });
    }

    test('几乎同时接听没抢到：媒体没连通时只认 answered，结束且不回信令', () async {
      connect();
      final (session, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      await bob.call.answerCall();
      await settle();
      expect(server.sent('call_answer'), hasLength(1));
      server.log.clear();
      elsewhere(session.callId, 'rejected');
      elsewhere(session.callId, 'timeout');
      elsewhere('other', 'answered');
      await settle();
      expect(bob.call.state, CallState.connected);

      elsewhere(session.callId, 'answered');
      await settle();
      expect(bob.call.state, CallState.idle);
      expect(bob.endNotice, CallNotice.answeredElsewhere);
      expect(bob.pcs.single.closed, isTrue);
      expect(bob.streams.single.track.stopped, isTrue);
      expect(server.log, isEmpty);
    });

    test('上一通连通过媒体，不影响下一通的判断', () async {
      connect();
      await callThrough();
      bob.pcs.single.onConnectionState!(
          RTCPeerConnectionState.RTCPeerConnectionStateConnected);
      alice.call.hangup();
      await settle();
      await callThrough();
      elsewhere(server.sent('call_offer').last.metadata!['call_id'] as String,
          'answered');
      await settle();
      expect(bob.call.state, CallState.idle);
    });

    test('主叫不受 call_handled_elsewhere 影响', () async {
      connect();
      await callThrough();
      final offer = server.sent('call_offer').single;
      server.deliver(WsMessage(
          type: WsMessageType.callHandledElsewhere,
          fromUserId: bobId,
          toUserId: aliceId,
          metadata: {...offer.metadata!, 'reason': 'answered'},
          timestamp: 0));
      await settle();
      expectConnected();
    });

    test('设备被移除：响铃中只在本机结束，已接听的正常挂断', () async {
      connect();
      await alice.call.makeCall(bobId);
      await settle();
      server.log.clear();
      bob.call.endForDeviceRemoval();
      await settle();
      expect(bob.call.state, CallState.idle);
      expect(server.log, isEmpty);
      alice.call.hangup();
      await settle();

      await callThrough();
      bob.call.endForDeviceRemoval();
      await settle();
      expect(server.sent('call_hangup', from: bobId), hasLength(1));
      expect(alice.call.state, CallState.idle);
    });

    test('点了接听还在准备时被其他设备抢先：停下，不发 answer', () async {
      connect();
      final (session, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      final gate = bob.hold('mic');
      unawaited(bob.call.answerCall());
      await settle();
      server.log.clear();
      elsewhere(session.callId, 'answered');
      await settle();
      gate.complete();
      await settle();
      expect(bob.call.state, CallState.idle);
      expect(bob.streams.single.track.stopped, isTrue);
      expect(server.log, isEmpty);
    });

    test('来电还在解密时已在其他设备处理：不响铃也不回应', () async {
      connect();
      final gate = Completer<String>();
      keys.onCurrent = (_) => gate.future;
      final (session, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      elsewhere(session.callId, 'answered');
      gate.complete(alicePerson.key.base64);
      await settle();
      expect(bob.rang, isFalse);
      expect(server.log, isEmpty);
    });

    test('补投：正在响铃的不重复响，回 call_ringing，仍能接通', () async {
      connect();
      await alice.call.makeCall(bobId);
      await settle();
      final offer = server.sent('call_offer').single;
      server.deliver(offer);
      await settle();
      expect(bob.events.where((e) => e.state == CallState.incoming),
          hasLength(1));
      final ringing = server.sent('call_ringing', from: bobId);
      expect(ringing, hasLength(2));
      // 第一条可能丢了，两条都要带视频标记
      expect(ringing.last.metadata, {...offer.metadata!, 'video': 1});
      await bob.call.answerCall();
      await settle();
      expectConnected();
    });

    test('补投：已拒接的不再响，只回 call_ringing；身份只读时不回', () async {
      connect();
      final (session, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      bob.call.rejectCall();
      await settle();
      expect(server.sent('call_reject').single.metadata,
          {'call_id': session.callId}, reason: '手动拒接不带 reason');
      bob.events.clear();
      server.log.clear();
      server.deliver(offer);
      await settle();
      expect(bob.rang, isFalse);
      expect(bobSent(), ['call_ringing']);
      expect(server.log.single.metadata,
          {'call_id': session.callId, 'video': 1});

      bob.signal.readOnly = true;
      server.log.clear();
      server.deliver(offer);
      await settle();
      expect(server.log, isEmpty);
    });

    test('响铃时 App 被杀，重启后补投还能响；接听后重启就不再响', () async {
      connect();
      await alice.call.makeCall(bobId);
      await settle();
      final offer = server.sent('call_offer').single;
      final killed = bob.call;
      bob.start(true);
      bob.events.clear();
      server.deliver(offer);
      await settle();
      expect(bob.rang, isTrue);
      await bob.call.answerCall();
      await settle();
      expect(bob.call.state, CallState.connected);

      final answered = bob.call;
      bob.start(true);
      bob.events.clear();
      server.deliver(offer);
      await settle();
      expect(bob.rang, isFalse);
      killed.hangup();
      answered.hangup();
    });

    test('响铃超时：自动拒接带 reason', () {
      fakeAsync((async) {
        connect(a: false, b: false);
        server.deliver(WsMessage(
            type: 'call_offer',
            fromUserId: aliceId,
            toUserId: bobId,
            ciphertext: jsonEncode({'sdp': sdpA, 'type': 'offer'}),
            metadata: {'call_id': 't1'},
            timestamp: 0));
        async.flushMicrotasks();
        expect(bob.call.state, CallState.incoming);
        async.elapse(const Duration(seconds: AppConfig.callRingTimeout));
        expect(bob.call.state, CallState.idle);
        expect(server.sent('call_reject').single.metadata,
            {'call_id': 't1', 'reason': CallRejectReason.timeout});
        expect(bob.events.last.endReason, CallEndReason.timeout);
      });
    });

    /// 主叫拨出；[ringing] 为 true 时对方已回振铃。被叫不在线，由用例自己发信令。
    void dialing(FakeAsync async, {required bool ringing}) {
      connect(a: false, b: false);
      server.online.remove(bobId);
      alice.call.makeCall(bobId);
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 100));
      expect(server.sent('call_offer'), hasLength(1));
      if (!ringing) return;
      server.deliver(WsMessage(
          type: 'call_ringing',
          fromUserId: bobId,
          toUserId: aliceId,
          metadata: server.sent('call_offer').single.metadata,
          timestamp: 0));
      async.flushMicrotasks();
      expect(alice.call.state, CallState.ringing);
    }

    CallEndReason? endReasonOf(Phone phone) => phone.events
        .where((e) => e.state == CallState.ended)
        .single
        .endReason;

    test('主叫响铃超时：记为无人接听，只结束一次，仍通知对方停止响铃', () {
      for (final ringing in [false, true]) {
        fakeAsync((async) {
          server.log.clear();
          dialing(async, ringing: ringing);
          async.elapse(const Duration(seconds: AppConfig.callRingTimeout));
          expect(alice.call.state, CallState.idle);
          expect(endReasonOf(alice), CallEndReason.timeout);
          expect(alice.events.last.isOutgoing, isTrue);
          expect(server.sent('call_hangup', from: aliceId).single.metadata,
              server.sent('call_offer').single.metadata);
        });
      }
    });

    test('主叫自己挂断仍是挂断', () {
      fakeAsync((async) {
        dialing(async, ringing: true);
        alice.call.hangup();
        async.elapse(const Duration(minutes: 1));
        expect(endReasonOf(alice), CallEndReason.hangup);
      });
    });

    test('对方或服务器先超时：主叫也记为无人接听；真的拒接、离线不受影响', () {
      for (final (type, reason, ringing, expected) in [
        ('call_reject', 'timeout', true, CallEndReason.timeout),
        ('call_reject', null, true, CallEndReason.rejected),
        ('call_busy', 'offline', true, CallEndReason.timeout),
        ('call_busy', 'offline', false, CallEndReason.offline),
        ('call_busy', null, true, CallEndReason.busy),
      ]) {
        fakeAsync((async) {
          server.log.clear();
          dialing(async, ringing: ringing);
          server.deliver(WsMessage(
              type: type,
              fromUserId: bobId,
              toUserId: aliceId,
              metadata: {
                ...server.sent('call_offer').single.metadata!,
                if (reason != null) 'reason': reason,
              },
              timestamp: 0));
          async.flushMicrotasks();
          expect(endReasonOf(alice), expected, reason: '$type $reason');
        });
      }
    });

    test('主叫接通后，其他设备迟到的 answer、忙线、拒接都无效', () async {
      connect();
      await callThrough();
      final answer = server.sent('call_answer').single;
      // 另一台设备对同一条 offer 的有效应答
      final offer = server.sent('call_offer').single;
      server.deliver(edited(answer,
          ciphertext: await encryptCallAnswer(
            sdp: sdpB,
            offerCiphertext: offer.ciphertext!,
            calleeRandom: newCallSasRandom(),
            sessionKey: sessionKey,
            callId: offer.metadata!['call_id'] as String,
            fromUserId: bobId,
            toUserId: aliceId,
          )));
      for (final type in ['call_answer', 'call_busy', 'call_reject']) {
        server.deliver(edited(answer, type: type));
      }
      await settle();
      expectConnected();
      expect(alice.pcs.single.remoteCalls, 1);
      expect(server.sent('call_sas'), hasLength(1));
    });
  });

  group('时间', () {
    test('晚于本机：拒绝，双方提示检查时间；重放不再打扰', () async {
      connect();
      final (_, offer) =
          await craftOffer(now: DateTime.now().add(const Duration(minutes: 6)));
      server.deliver(offer);
      server.deliver(offer);
      await settle();
      server.deliver(offer);
      await settle();
      expect(bob.rang, isFalse);
      expect(bob.notices, [CallNotice.clockSkew]);
      expect(server.sent('call_reject').single.metadata!['reason'],
          'clock_skew');

      await alice.call.makeCall(bobId);
      await settle();
      server.deliver(WsMessage(
          type: 'call_reject',
          fromUserId: bobId,
          toUserId: aliceId,
          metadata: {
            ...server.sent('call_offer').last.metadata!,
            'reason': 'clock_skew'
          },
          timestamp: 0));
      await settle();
      expect(alice.endNotice, CallNotice.clockSkew);
    });

    test('早于本机：只丢弃，不回应不提示', () async {
      connect();
      final (_, offer) = await craftOffer(
          now: DateTime.now().subtract(const Duration(minutes: 6)));
      server.deliver(offer);
      await settle();
      expect(bob.rang, isFalse);
      expect(bob.notices, isEmpty);
      expect(server.log, isEmpty);
    });
  });

  group('乱序', () {
    test('来电还在解密时到的 ICE 不丢，数量有上限', () async {
      connect();
      final gate = Completer<String>();
      keys.onCurrent = (id) =>
          id == aliceId ? gate.future : Future.value(keys.current[id]);
      server.intercept = (m) => m.type == 'call_ice' && m.fromUserId == aliceId
          ? List.filled(kMaxPendingCallIce + 50, m)
          : [m];
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.rang, isFalse);
      gate.complete(alicePerson.key.base64);
      await settle();
      await bob.call.answerCall();
      await settle();
      // 前 128 条都是第一个候选的重复，占满后第二个被丢掉
      expect(bob.pcs.single.candidates, [alice.candidate(1)]);
      expect(alice.call.state, CallState.connected);
    });

    test('响铃期间暂存的 ICE 有上限；同时解密的来电数有上限', () async {
      connect();
      final (session, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      for (var i = 1; i <= kMaxPendingCallIce + 5; i++) {
        server.deliver(edited(offer,
            type: 'call_ice',
            ciphertext: await encryptCallIce(
              candidate: CallIceCandidate(candidate: 'c$i'),
              seq: i,
              sessionKey: sessionKey,
              callId: session.callId,
              fromUserId: aliceId,
              toUserId: bobId,
            )));
      }
      await settle();
      await bob.call.answerCall();
      await settle();
      expect(bob.pcs.single.candidates, hasLength(kMaxPendingCallIce));
      bob.call.hangup();
      await settle();

      final never = Completer<String>();
      keys.onCurrent = (_) => never.future;
      keys.currentCalls.clear();
      for (var from = 100; from < 120; from++) {
        server.deliver(WsMessage(
            type: 'call_offer',
            fromUserId: from,
            toUserId: bobId,
            ciphertext: offer.ciphertext,
            metadata: {'call_id': newCallId()},
            timestamp: 0));
      }
      await settle();
      expect(keys.currentCalls, hasLength(8));
    });

    test('来电还在解密时对方挂断：不响铃', () async {
      connect();
      final gate = Completer<String>();
      keys.onCurrent = (id) =>
          id == aliceId ? gate.future : Future.value(keys.current[id]);
      await alice.call.makeCall(bobId);
      await settle();
      alice.call.hangup();
      await settle();
      gate.complete(alicePerson.key.base64);
      await settle();
      expect(bob.rang, isFalse);
    });

    test('ICE 先于 answer 到、call_sas 先于应答到', () async {
      connect();
      WsMessage? answer;
      server.intercept = (m) {
        if (m.type != 'call_answer') return [m];
        answer = m;
        return [];
      };
      await alice.call.makeCall(bobId);
      await settle();
      // 还没应答：顺序不对的 call_sas 只是被忽略
      final offer = server.sent('call_offer').single;
      server.deliver(edited(offer, type: 'call_sas'));
      await bob.call.answerCall();
      await settle();
      expect(server.sent('call_ice', from: bobId), hasLength(2));
      expect(alice.pcs.single.candidates, isEmpty);
      server.deliver(answer!);
      await settle();
      expectConnected();
      expect(bob.phase, CallSecurityPhase.emojiReady);
    });

    test('本机 ICE 不会先于 offer、answer 发出', () async {
      connect();
      await callThrough();
      for (final (id, type) in [(aliceId, 'call_offer'), (bobId, 'call_answer')]) {
        final types = [
          for (final m in server.log)
            if (m.fromUserId == id) m.type
        ];
        expect(types.indexOf(type), lessThan(types.indexOf('call_ice')));
      }
    });
  });

  group('公钥变更与身份只读', () {
    for (final encrypted in [true, false]) {
      final name = encrypted ? '密文' : '明文';
      test('$name拨打：对方公钥有变更就不拨', () async {
        connect(a: encrypted, b: encrypted);
        await alice.signal.contactKeys.currentSession(bobId);
        keys.current[bobId] = mallory.key.base64;
        await alice.call.makeCall(bobId);
        await settle();
        expect(server.sent('call_offer'), isEmpty);
        expect(alice.pcs, isEmpty);
        expect(alice.endNotice, CallNotice.contactKeyChanged);
      });

      test('$name来电：已知有变更不响铃；响铃后才变更不能接听', () async {
        connect(a: encrypted, b: encrypted);
        await alice.call.makeCall(bobId);
        await settle();
        await bob.signal.contactKeys.currentSession(aliceId);
        keys.current[aliceId] = mallory.key.base64;
        await bob.signal.contactKeys.refresh(aliceId);
        await bob.call.answerCall();
        await settle();
        expect(server.sent('call_answer'), isEmpty);
        expect(bob.pcs, isEmpty);
        expect(bob.endNotice, CallNotice.contactKeyChanged);
        expect(alice.call.state, CallState.idle);
        expect(server.sent('call_reject').single.metadata!['reason'],
            CallRejectReason.contactKeyChanged);

        bob.events.clear();
        await alice.call.makeCall(bobId);
        await settle();
        expect(bob.rang, isFalse);
        expect(bob.notices, [CallNotice.contactKeyChanged]);
        expect(server.sent('call_reject').last.metadata!['reason'],
            CallRejectReason.contactKeyChanged);
      });
    }

    test('准备期间公钥变更或切换账号：offer、answer 都不发出', () async {
      connect();
      final gate = alice.hold('mic');
      unawaited(alice.call.makeCall(bobId));
      await settle();
      keys.current[bobId] = mallory.key.base64;
      await alice.signal.contactKeys.refresh(bobId);
      gate.complete();
      await settle();
      expect(server.sent('call_offer'), isEmpty);
      expect(alice.endNotice, CallNotice.contactKeyChanged);

      final (_, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      final answerGate = bob.hold('mic');
      unawaited(bob.call.answerCall());
      await settle();
      bob.signal.userId = 77;
      answerGate.complete();
      await settle();
      bob.signal.userId = bobId;
      expect(server.sent('call_answer'), isEmpty);
      expect(bob.call.state, CallState.idle);
    });

    test('响铃期间用户把变更确认成另一把钥：不能接听', () async {
      connect();
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.call.state, CallState.incoming);
      keys.current[aliceId] = mallory.key.base64;
      await bob.signal.contactKeys.refresh(aliceId);
      await bob.signal.contactKeys
          .confirmChange(aliceId, shownKey: mallory.key);
      expect(bob.signal.contactKeys.stateOf(aliceId).blocked, isFalse);
      await bob.call.answerCall();
      await settle();
      expect(server.sent('call_answer'), isEmpty);
      expect(bob.streams, isEmpty);
      expect(bob.endNotice, CallNotice.contactKeyChanged);
    });

    test('来电解密期间变成只读：不响也不回', () async {
      connect();
      final gate = Completer<String>();
      keys.onCurrent = (_) => gate.future;
      final (_, offer) = await craftOffer();
      server.deliver(offer);
      await settle();
      bob.signal.readOnly = true;
      gate.complete(alicePerson.key.base64);
      await settle();
      expect(bob.rang, isFalse);
      expect(server.log, isEmpty);
    });

    test('解不开的来电在联网核对时不占解密名额，同一人只查一次', () async {
      connect();
      await bob.signal.contactKeys.currentSession(aliceId);
      keys.currentCalls.clear();
      final never = Completer<String>();
      keys.onCurrent = (_) => never.future;
      for (var i = 0; i < 10; i++) {
        final (_, bad) = await craftOffer(key: Uint8List(32));
        server.deliver(bad);
      }
      await settle();
      expect(keys.currentCalls, [aliceId]);
      final (_, good) = await craftOffer();
      server.deliver(good);
      await settle();
      expect(bob.call.state, CallState.incoming);
      never.complete(alicePerson.key.base64);
    });

    test('对方换了钥来电：解不开后核对，提示变更', () async {
      connect();
      await bob.signal.contactKeys.currentSession(aliceId);
      keys.current[aliceId] = mallory.key.base64;
      final (_, offer) =
          await craftOffer(key: await mallory.sessionWith(bobPerson.key));
      server.deliver(offer);
      await settle();
      expect(bob.rang, isFalse);
      expect(bob.notices, [CallNotice.contactKeyChanged]);
      expect(server.sent('call_reject').single.metadata!['reason'],
          CallRejectReason.contactKeyChanged);
    });

    test('身份只读：不能拨打；来电不响也不回；响铃后变只读不能接听', () async {
      connect();
      alice.signal.readOnly = true;
      await expectLater(alice.call.makeCall(bobId),
          throwsA(isA<IdentityReadOnlyException>()));
      expect(alice.call.state, CallState.idle);
      alice.signal.readOnly = false;

      bob.signal.readOnly = true;
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.rang, isFalse);
      expect(server.log.where((m) => m.fromUserId == bobId), isEmpty);
      alice.call.hangup();
      await settle();

      bob.signal.readOnly = false;
      await alice.call.makeCall(bobId);
      await settle();
      bob.signal.readOnly = true;
      await bob.call.answerCall();
      await settle();
      expect(server.sent('call_answer'), isEmpty);
      expect(bob.endNotice, CallNotice.identityReadOnly);
      expect(bob.streams, isEmpty, reason: '不能先开麦克风');
      expect(server.sent('call_reject'), isEmpty, reason: '不能替另一台设备拒接');
    });

    test('身份只读时明文来电也不响不回', () async {
      connect(a: false, b: false);
      bob.signal.readOnly = true;
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.rang, isFalse);
      expect(server.log.where((m) => m.fromUserId == bobId), isEmpty);
    });
  });

  group('准备期间挂断', () {
    for (final step in ['key', 'pc', 'mic', 'createOffer', 'setLocal']) {
      test('拨打停在 $step：不发 offer，资源释放，不影响下一通', () async {
        connect();
        final keyGate = Completer<String>();
        if (step == 'key') keys.onCurrent = (_) => keyGate.future;
        final gate = alice.hold(step);
        unawaited(alice.call.makeCall(bobId));
        await settle();
        alice.call.hangup();
        // 旧的一通还卡着，新的一通已经打出
        alice.gates.clear();
        keys.onCurrent = null;
        await alice.call.makeCall(bobId);
        await settle();
        expect(server.sent('call_offer'), hasLength(1));
        final current = alice.pcs.last;

        gate.complete();
        keyGate.complete(bobPerson.key.base64);
        await settle();
        expect(server.sent('call_offer'), hasLength(1));
        expect(alice.call.state, CallState.ringing);
        expect(current.closed, isFalse);
        expect(alice.pcs.where((pc) => !pc.closed), [current]);
        expect(alice.streams.where((s) => !s.track.stopped), hasLength(1));
        await bob.call.answerCall();
        await settle();
        expect(alice.call.state, CallState.connected);
        expect(current.remote!.sdp, sdpB);
      });
    }

    for (final step in ['pc', 'mic', 'setRemote', 'createAnswer', 'setLocal']) {
      test('接听停在 $step：不发 answer，资源释放', () async {
        connect();
        await alice.call.makeCall(bobId);
        await settle();
        final gate = bob.hold(step);
        unawaited(bob.call.answerCall());
        await settle();
        alice.call.hangup();
        await settle();
        expect(bob.call.state, CallState.idle);
        gate.complete();
        await settle();
        expect(server.sent('call_answer'), isEmpty);
        expect(bob.call.state, CallState.idle);
        expect(bob.pcs.where((pc) => !pc.closed), isEmpty);
        expect(bob.streams.where((s) => !s.track.stopped), isEmpty);
      });
    }

    test('上一通的准备步骤迟到报错：不影响已经打出的下一通', () async {
      connect();
      final gate = alice.hold('createOffer');
      unawaited(alice.call.makeCall(bobId));
      await settle();
      alice.call.hangup();
      alice.gates.clear();
      await alice.call.makeCall(bobId);
      await settle();
      gate.completeError(StateError('PeerConnection 已关闭'));
      await settle();
      expect(alice.call.state, CallState.ringing);
      expect(bob.call.state, CallState.incoming);
    });

    test('主叫处理 answer 时挂断：不会变成接通', () async {
      connect();
      final gate = alice.hold('setRemote');
      await callThrough();
      alice.call.hangup();
      gate.complete();
      await settle();
      expect(alice.call.state, CallState.idle);
      expect(alice.events.map((e) => e.state),
          isNot(contains(CallState.connected)));
    });
  });

  test('接通 5 秒后仍没有 call_sas：提示无法核对；迟到的有效揭示仍然可用', () async {
    connect();
    server.intercept = (m) => m.type == 'call_sas' ? [] : [m];
    await alice.call.makeCall(bobId);
    await settle();
    // 只有接听在假时钟里；主叫的监听注册在外面，仍走真时钟
    fakeAsync((async) {
      unawaited(bob.call.answerCall());
      async.flushMicrotasks();
      expect(bob.call.state, CallState.connected);
      async.elapse(const Duration(milliseconds: 4900));
      expect(bob.phase, CallSecurityPhase.pending);
      async.elapse(const Duration(milliseconds: 200));
      expect(bob.phase, CallSecurityPhase.sasMissing);
    });
    await settle();
    expect(alice.phase, CallSecurityPhase.emojiReady);
    server.deliver(server.sent('call_sas').single);
    await settle();
    expect(bob.phase, CallSecurityPhase.emojiReady);
    expect(bob.call.security.value.emoji, alice.call.security.value.emoji);
  });

  group('视频字段', () {
    Future<(CallSignaling, CallSignaling, String)> encryptedPair(
        {CallMedia media = CallMedia.voice}) async {
      final caller = CallSignaling.outgoing(
          encrypted: true, localUserId: aliceId, remoteUserId: bobId, callId: '')
        ..useSessionKey(sessionKey);
      expect(caller.media, CallMedia.voice);
      final offer = await caller.createOffer(sdpA, media: media);
      final callee = CallSignaling.incomingEncrypted(
        session: await CalleeCallSession.receiveOffer(
            ciphertext: offer,
            sessionKey: sessionKey,
            callId: caller.callId,
            callerUserId: aliceId,
            calleeUserId: bobId),
        sessionKey: sessionKey,
        contactFingerprint: '',
      );
      return (caller, callee, offer);
    }

    test('密文通话：media 和 video 双向带到', () async {
      connect();
      final (caller, callee, _) = await encryptedPair(media: CallMedia.video);
      expect(caller.media, CallMedia.video);
      expect(callee.media, CallMedia.video);
      final answer = await callee.createAnswer(sdpB, supportsVideo: true);
      expect(caller.answerSupportsVideo, isFalse);
      expect(await caller.acceptAnswer(answer), sdpB);
      expect(caller.answerSupportsVideo, isTrue);
    });

    test('密文通话缺省：语音、不支持', () async {
      connect();
      final (caller, callee, _) = await encryptedPair();
      expect(callee.media, CallMedia.voice);
      await caller.acceptAnswer(await callee.createAnswer(sdpB));
      expect(caller.answerSupportsVideo, isFalse);
    });

    test('明文通话：内容逐字节不变，不能带视频，对方写了也不认', () async {
      connect();
      final caller = CallSignaling.outgoing(
          encrypted: false,
          localUserId: aliceId,
          remoteUserId: bobId,
          callId: 'c');
      final refused = throwsType<E2eeCallStateException>();
      await expectLater(
          () => caller.createOffer(sdpA, media: CallMedia.video), refused);
      expect(await caller.createOffer(sdpA),
          jsonEncode({'sdp': sdpA, 'type': 'offer'}));
      expect(caller.media, CallMedia.voice);

      final callee = CallSignaling.incomingPlain(
          localUserId: bobId,
          remoteUserId: aliceId,
          callId: 'c',
          offer:
              jsonEncode({'sdp': sdpA, 'type': 'offer', 'media': 'video'}));
      expect(callee.media, CallMedia.voice);
      await expectLater(
          () => callee.createAnswer(sdpB, supportsVideo: true), refused);
      expect(await callee.createAnswer(sdpB),
          jsonEncode({'sdp': sdpB, 'type': 'answer'}));
      await caller.acceptAnswer(
          jsonEncode({'sdp': sdpB, 'type': 'answer', 'video': true}));
      expect(caller.answerSupportsVideo, isFalse);
    });
  });

  test('ICE 去重最多 512 项，超出忽略；伪造的不占序号', () async {
    connect();
    final caller = CallSignaling.outgoing(
        encrypted: true, localUserId: aliceId, remoteUserId: bobId, callId: '')
      ..useSessionKey(sessionKey);
    final offer = await caller.createOffer(sdpA);
    final callee = CallSignaling.incomingEncrypted(
      session: await CalleeCallSession.receiveOffer(
          ciphertext: offer,
          sessionKey: sessionKey,
          callId: caller.callId,
          callerUserId: aliceId,
          calleeUserId: bobId),
      sessionKey: sessionKey,
      contactFingerprint: '',
    );
    const ice = CallIceCandidate(candidate: 'c');
    final first = await caller.sealIce(ice);
    await expectLater(
        callee.openIce(editEnvelope(first, (j) => flipByte(j, 'ct', 0))),
        throwsA(anything));
    expect(await callee.openIce(first), isNotNull);
    expect(await callee.openIce(first), isNull);
    for (var i = 2; i <= kMaxCallIceSeqs; i++) {
      expect(await callee.openIce(await caller.sealIce(ice)), isNotNull);
    }
    expect(await callee.openIce(await caller.sealIce(ice)), isNull);
  });

  test('已处理的来电：按账号、发送者隔离，15 分钟后清掉', () async {
    connect();
    var prefix = 'u1_';
    final log = HandledCallLog(box: () => box, storagePrefix: () => prefix);
    int ago(int minutes) => DateTime.now()
        .subtract(Duration(minutes: minutes))
        .millisecondsSinceEpoch;
    await box.put('u1_handled_call_ids',
        jsonEncode({'9|old': ago(16), '9|recent': ago(14)}));
    expect(log.contains(9, 'old'), isFalse);
    expect(log.contains(9, 'recent'), isTrue);
    expect(log.contains(8, 'recent'), isFalse);
    await log.add(9, 'new');
    expect((jsonDecode(box.get('u1_handled_call_ids') as String) as Map).keys,
        ['9|recent', '9|new']);
    prefix = 'u2_';
    expect(log.contains(9, 'recent'), isFalse);
    for (var i = 0; i <= HandledCallLog.maxEntries; i++) {
      unawaited(log.add(9, '$i'));
    }
    expect(log.contains(9, '0'), isFalse);
    expect(log.contains(9, '${HandledCallLog.maxEntries}'), isTrue);
    await box.put('u2_handled_call_ids', '坏数据');
    expect(log.contains(9, '1'), isFalse);
  });
}
