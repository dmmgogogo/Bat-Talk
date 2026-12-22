// CallService 接视频（docs/calls-video-desktop-plan.md 3、6、9.2）：两个 CallService 经假服务器互通，
// 控制通道也接在一起。假连接的回调字段只能这样覆盖。
// ignore_for_file: overridden_fields
//假服务器和身份用 call_encryption_test 的，假设备用 call_media_test 的。
import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';

import 'call_encryption_test.dart' as enc;
import 'call_encryption_test.dart' show aliceId, bobId, settle;
import 'call_media_test.dart' as fake;
import 'contact_key_test_helpers.dart';

/// 发出去的内容会到对端那条通道。
class LinkedChannel extends fake.FakeChannel {
  LinkedChannel(super.log, {super.state});
  LinkedChannel? peer;
  @override
  Future<void> send(RTCDataChannelMessage message) async {
    await super.send(message);
    peer?.receive(message.text);
  }
}

class FakePc extends fake.FakePc {
  FakePc(this.phone, this.config) : super(phone.log);
  final VideoPhone phone;
  final Map<String, dynamic> config;
  final List<Map?> sdpOptions = [];
  RTCSessionDescription? local, remote;
  bool closed = false;

  @override
  Function(RTCIceCandidate candidate)? onIceCandidate;
  @override
  Function(RTCPeerConnectionState state)? onConnectionState;
  @override
  Function(RTCIceConnectionState state)? onIceConnectionState;

  @override
  Future<RTCDataChannel> createDataChannel(
      String label, RTCDataChannelInit init) async {
    phone.log.add('createDataChannel $label');
    return created = LinkedChannel(phone.log);
  }

  @override
  Future<RTCSessionDescription> createOffer([Map? constraints]) async {
    phone.log.add('createOffer');
    sdpOptions.add(constraints);
    await phone.gate('createOffer');
    return RTCSessionDescription(phone.sdp, 'offer');
  }

  @override
  Future<RTCSessionDescription> createAnswer([Map? constraints]) async {
    phone.log.add('createAnswer');
    sdpOptions.add(constraints);
    await phone.gate('createAnswer');
    return RTCSessionDescription(phone.sdp, 'answer');
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    await phone.gate('setLocal');
    local = description;
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    phone.log.add('setRemote');
    phone.availabilityAtSetRemote = phone.video.availability;
    await phone.gate('setRemote');
    remote = description;
    if (description.type == 'offer') {
      all.addAll([
        fake.FakeTransceiver(phone.log, 'audio'),
        if (phone.offerHasVideo) fake.FakeTransceiver(phone.log, 'video'),
      ]);
    }
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {}
  @override
  Future<RTCRtpSender> addTrack(MediaStreamTrack track,
      [MediaStream? stream]) async {
    phone.log.add('addTrack ${track.id}');
    return enc.FakeSender();
  }

  @override
  Future<void> close() async {
    phone.log.add('pc close');
    closed = true;
  }

  void state(RTCPeerConnectionState state) => onConnectionState?.call(state);
  void mediaUp() =>
      state(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
}

class VideoPhone {
  VideoPhone(enc.Server server, this.userId, this.signal, this.sdp,
      {bool encrypted = false}) {
    platform = fake.FakePlatform(log);
    call = CallService.withDependencies(
      wsService: server.online[userId] = enc.FakeWs(server, userId),
      apiService: enc.FakeApi(),
      diagService: enc.FakeDiag(),
      signalService: signal,
      peerConnection: (config) async {
        final pc = FakePc(this, config);
        pcs.add(pc);
        return pc;
      },
      userMedia: (_) async {
        log.add('mic');
        await gate('mic');
        final stream = enc.FakeStream();
        mics.add(stream);
        return stream;
      },
      mediaPlatform: platform,
      sendEncryptedCall: encrypted,
    )..initialize();
    call.stateStream.listen(events.add);
    call.videoNotice.addListener(() => notices.add(call.videoNotice.value));
  }

  final int userId;
  final enc.FakeSignal signal;
  final String sdp;
  final List<String> log = [];
  late final fake.FakePlatform platform;
  late final CallService call;
  final List<FakePc> pcs = [];
  final List<enc.FakeStream> mics = [];
  final List<CallStateEvent> events = [];
  final List<CallVideoNotice?> notices = [];
  bool offerHasVideo = true;
  CallVideoAvailability? availabilityAtSetRemote;

  final Map<String, Completer<void>> gates = {};
  Future<void> gate(String step) => gates[step]?.future ?? Future.value();
  Completer<void> hold(String step) => gates[step] = Completer<void>();

  FakePc get pc => pcs.last;
  CallVideoState get video => call.videoState.value;
  CallStateEvent get ended =>
      events.lastWhere((e) => e.state == CallState.ended);
  bool get rang => events.any((e) => e.state == CallState.incoming);

  /// 挂到发送端的摄像头轨，不算卸下。
  Iterable<String> get attached =>
      log.where((l) => l.startsWith('replace ') && l != 'replace null');

  void expectReleased() {
    expect(call.state, CallState.idle);
    expect(platform.running, 0, reason: '摄像头还开着');
    expect(mics.where((s) => !s.track.stopped), isEmpty, reason: '麦克风还开着');
    expect(pcs.where((p) => !p.closed), isEmpty, reason: '连接还开着');
    expect(platform.renderers.where((r) => r.initialized && !r.disposed),
        isEmpty,
        reason: '渲染器没有释放');
    expect(video, CallVideoState.none);
    expect(call.localVideo.value, isNull);
    expect(call.remoteVideo.value, isNull);
    expect(call.videoNotice.value, isNull);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late enc.Server server;
  late FakeKeySource keys;
  late Person alicePerson, bobPerson;
  late VideoPhone alice, bob;
  late Box box;
  final platformCalls = <String>[];

  setUpAll(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.av_audio_session',
      'com.ryanheise.android_audio_manager',
      'FlutterWebRTC.Method',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        platformCalls.add(call.method);
        return null;
      });
    }
  });

  setUp(() async {
    platformCalls.clear();
    box = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    server = enc.Server();
    alicePerson = await Person.create();
    bobPerson = await Person.create();
    keys = FakeKeySource()
      ..current[aliceId] = alicePerson.key.base64
      ..current[bobId] = bobPerson.key.base64;
    alice = VideoPhone(server, aliceId,
        enc.FakeSignal(aliceId, alicePerson, keys), enc.sdpA);
    bob = VideoPhone(
        server, bobId, enc.FakeSignal(bobId, bobPerson, keys), enc.sdpB);
  });

  tearDown(() async {
    alice.call.hangup();
    bob.call.hangup();
    await settle();
    alice.expectReleased();
    bob.expectReleased();
    await box.clear();
    await Hive.close();
  });

  group('A5a 拨打', () {
    test('拨视频：开关是明文也发密文，offer 带类型，被叫响铃时就知道', () async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      expect(isPlainCallSignal(server.sent('call_offer').single.ciphertext!),
          isFalse);
      expect(bob.call.state, CallState.incoming);
      expect(bob.video.intent, CallMedia.video);
      expect(alice.pc.config['bundlePolicy'], 'max-bundle');
      expect(alice.pc.config['rtcpMuxPolicy'], 'require');
      // 先拿到麦克风再协商，视频段和通道在 createOffer 之前
      expect(alice.log, [
        'open cam1',
        'mic',
        'addTrack mic',
        'addTransceiver RTCRtpMediaTypeVideo',
        'createDataChannel bt-ctl',
        'createOffer',
      ]);
      // 只在本机预览
      expect(alice.video.localCamera, CallCameraState.starting);
      expect(alice.call.localVideo.value, isNotNull);
      expect(alice.attached, isEmpty);
      // 被叫没接听就不建连接、不碰设备
      expect(bob.pcs, isEmpty);
      expect(bob.log, isEmpty);
    });

    test('拨过视频之后，明文语音来电仍能接通', () async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      alice.call.hangup();
      await settle();
      await bob.call.makeCall(aliceId);
      await settle();
      expect(alice.call.state, CallState.incoming);
      expect(alice.video.intent, CallMedia.voice);
      await alice.call.answerCall();
      await settle();
      expect(bob.call.state, CallState.connected);
    });

    test('明文语音：连接配置、SDP 参数、信令内容都和没有视频时一样', () async {
      await alice.call.makeCall(bobId);
      await settle();
      await bob.call.answerCall();
      await settle();
      expect(alice.pc.config.keys, ['iceServers', 'sdpSemantics']);
      expect(bob.pc.config.keys, ['iceServers', 'sdpSemantics']);
      for (final p in [alice, bob]) {
        expect(p.pc.sdpOptions.single,
            {'offerToReceiveAudio': true, 'offerToReceiveVideo': false});
        expect(p.video.availability, CallVideoAvailability.unavailable);
      }
      expect(alice.log, ['mic', 'addTrack mic', 'createOffer', 'setRemote']);
      expect(bob.log, ['mic', 'addTrack mic', 'setRemote', 'createAnswer']);
      final callId = server.sent('call_offer').single.metadata!['call_id'];
      expect([
        for (final m in server.log) (m.type, m.ciphertext, m.metadata)
      ].toString(), [
        ('call_offer', jsonEncode({'sdp': enc.sdpA, 'type': 'offer'}),
            {'call_id': callId}),
        ('call_ringing', null, {'call_id': callId}),
        ('call_answer', jsonEncode({'sdp': enc.sdpB, 'type': 'answer'}),
            {'call_id': callId}),
      ].toString());
    });

    for (final (error, notice) in [
      ('DOMException, NotAllowedError', CallVideoNotice.cameraDenied),
      ('NotFoundError', CallVideoNotice.cameraFailed),
    ]) {
      test('摄像头打不开（${notice.name}）：改拨语音，照常响铃', () async {
        alice.platform.cameraError = error;
        await alice.call.makeCall(bobId, video: true);
        await settle();
        expect(alice.call.state, CallState.ringing);
        expect(alice.call.videoNotice.value, notice);
        expect(alice.video.intent, CallMedia.voice);
        expect(bob.video.intent, CallMedia.voice);
        alice.call.hangup();
        await settle();
        expect(alice.ended.isVideoCall, isFalse);
      });
    }

    test('卡在摄像头权限框时挂断：迟到的摄像头当场停掉，不发 offer', () async {
      final gate = alice.platform.cameraGate = Completer<void>();
      unawaited(alice.call.makeCall(bobId, video: true));
      await settle();
      alice.call.hangup();
      await settle();
      gate.complete();
      await settle();
      expect(alice.log, ['open cam1', 'stop cam1-track', 'dispose cam1']);
      expect(server.sent('call_offer'), isEmpty);
      alice.expectReleased();
    });

    test('预览已经打开、麦克风被拒：摄像头也停掉', () async {
      final gate = alice.hold('mic');
      unawaited(alice.call.makeCall(bobId, video: true));
      await settle();
      expect(alice.platform.running, 1);
      gate.completeError('DOMException, NotAllowedError');
      await settle();
      expect(alice.ended.notice, CallNotice.microphoneDenied);
      expect(alice.ended.failure, isNull);
      alice.expectReleased();
    });

    for (final step in ['mic', 'createOffer', 'setLocal']) {
      test('停在 $step 时挂断再拨：旧的全部释放，新的不受影响', () async {
        final gate = alice.hold(step);
        unawaited(alice.call.makeCall(bobId, video: true));
        await settle();
        alice.call.hangup();
        alice.gates.clear();
        await alice.call.makeCall(bobId, video: true);
        gate.complete();
        await settle();
        expect(alice.call.state, CallState.ringing);
        expect(alice.platform.running, 1);
        expect(alice.mics.where((s) => !s.track.stopped), hasLength(1));
        expect(alice.pcs.where((p) => !p.closed), [alice.pc]);
        expect(server.sent('call_offer'), hasLength(1));
      });
    }

    test('结束时先停摄像头再关连接，记录标成视频，不带到下一通', () async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      alice.log.clear();
      alice.call.hangup();
      await settle();
      expect(alice.log, ['stop cam1-track', 'dispose cam1', 'pc close']);
      expect(alice.ended.isVideoCall, isTrue);
      await alice.call.makeCall(bobId);
      expect(alice.video.intent, CallMedia.voice);
      expect(alice.video.localCamera, CallCameraState.off);
    });
  });

  group('超时', () {
    /// 在假时钟里拨出，停在 [step]。真时钟里的公钥先备好。
    Future<void> stall(String step, CallFailure failure, Duration limit,
        {CallNotice? notice}) async {
      await alice.call.makeCall(bobId);
      alice.call.hangup();
      await settle();
      server.log.clear();
      final gate = alice.hold(step);
      final caller = alice.call;
      fakeAsync((async) {
        // 真时钟里留下的写入队尾在假时钟里不会执行
        alice.signal.contactKeys.resetForTest();
        unawaited(caller.makeCall(bobId));
        async.flushMicrotasks();
        expect(caller.state, CallState.outgoing);
        async.elapse(limit - const Duration(seconds: 1));
        expect(caller.state, CallState.outgoing);
        async.elapse(const Duration(seconds: 2));
        expect(caller.state, CallState.idle);
        gate.complete();
        async.flushMicrotasks();
      });
      alice.signal.contactKeys.resetForTest();
      await settle();
      expect(alice.ended.endReason, CallEndReason.error);
      expect(alice.ended.failure, failure);
      expect(alice.ended.notice, notice);
      expect(server.sent('call_offer'), isEmpty);
      alice.expectReleased();
    }

    test('麦克风一直没有结果：结束并说明，迟到的麦克风停掉', () => stall('mic',
        CallFailure.microphoneTimeout, kMediaAcquireTimeout,
        notice: CallNotice.microphoneDenied));
    for (final step in ['createOffer', 'setLocal']) {
      test('$step 卡住：20 秒后结束并释放', () =>
          stall(step, CallFailure.setupTimeout, kCallNegotiationTimeout));
    }
  });
}
