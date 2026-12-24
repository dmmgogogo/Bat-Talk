// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// CallService 接视频（docs/calls-video-desktop-plan.md 3、6、9.2）：两个 CallService 经假服务器互通，
// 控制通道也接在一起。假连接的回调字段只能这样覆盖。
// ignore_for_file: overridden_fields
//假服务器和身份用 call_encryption_test 的，假设备用 call_media_test 的。
import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/api_service.dart' show redactTokens;
import 'package:bat_talk/services/audio_service.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/desktop_bridge.dart';
import 'package:bat_talk/services/desktop_call_notifier.dart';
import 'package:bat_talk/services/ringtone_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_session_controller.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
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

class FakeDiag extends enc.FakeDiag {
  final List<(String callId, String event, bool important, Map? payload)>
      records = [];
  @override
  void record({
    required String callId,
    required String event,
    required String stage,
    bool important = false,
    String? networkType,
    String? publicIpHint,
    Map<String, dynamic>? payload,
  }) =>
      records.add((callId, event, important, payload));
}

/// 停不下来的轨。
class StuckTrack extends fake.FakeTrack {
  StuckTrack(super.log, [super.id = 'stuck']);
  bool stuck = true;

  /// 不为空就立刻报错，不用等超时。
  Object? error;
  @override
  set enabled(bool value) => log.add('enabled $value');
  @override
  Future<void> stop() {
    log.add('stop $id');
    if (!stuck) return Future.value();
    return error == null ? Completer<void>().future : Future.error(error!);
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
  Function(RTCTrackEvent event)? onTrack;

  @override
  Future<RTCRtpTransceiver> addTransceiver(
      {MediaStreamTrack? track,
      RTCRtpMediaType? kind,
      RTCRtpTransceiverInit? init}) async {
    if (phone.transceiverError case final error?) throw error;
    return super.addTransceiver(track: track, kind: kind, init: init);
  }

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
    if (phone.setRemoteError case final error?) throw error;
    remote = description;
    if (description.type == 'offer') {
      all.addAll([
        fake.FakeTransceiver(phone.log, 'audio'),
        if (phone.offerHasVideo) fake.FakeTransceiver(phone.log, 'video'),
      ]);
    }
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    if (phone.candidateError case final error?) throw error;
  }
  @override
  Future<RTCRtpSender> addTrack(MediaStreamTrack track,
      [MediaStream? stream]) async {
    phone.log.add('addTrack ${track.id}');
    return enc.FakeSender();
  }

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async => [
        StatsReport('p', 'candidate-pair', 0, {
          'type': 'candidate-pair',
          'state': 'succeeded',
          'localCandidateId': 'l',
          'remoteCandidateId': 'r',
        }),
        for (final (id, type, ip) in [
          ('l', 'local-candidate', '203.0.113.7'),
          ('r', 'remote-candidate', '198.51.100.9'),
        ])
          StatsReport(id, type, 0, {
            'type': type,
            'id': id,
            'candidateType': 'srflx',
            'protocol': 'udp',
            'address': ip,
            'port': 45678,
          }),
      ];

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
      diagService: diag,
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
  final diag = FakeDiag();
  late final fake.FakePlatform platform;
  late final CallService call;
  final List<FakePc> pcs = [];
  final List<enc.FakeStream> mics = [];
  final List<CallStateEvent> events = [];
  final List<CallVideoNotice?> notices = [];
  bool offerHasVideo = true;
  Object? transceiverError, setRemoteError, candidateError;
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

class _Silent implements RingtoneService {
  @override
  Future<void> stopAll() async {}
  @override
  Future<void> stopRingtone() async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late enc.Server server;
  late FakeKeySource keys;
  late Person alicePerson, bobPerson;
  late VideoPhone alice, bob;
  late Box box;
  final platformCalls = <String>[];

  void mockPlugins() {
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
  }

  setUpAll(mockPlugins);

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

  /// 拨打、接听，停在媒体还没连通。
  Future<void> callThrough({bool video = true}) async {
    await alice.call.makeCall(bobId, video: video);
    await settle();
    await bob.call.answerCall();
    await settle();
    expect(alice.call.state, CallState.connected);
    expect(bob.call.state, CallState.connected);
  }

  /// 媒体连通，控制通道两头打开。
  Future<void> openControl() async {
    alice.pc.mediaUp();
    bob.pc.mediaUp();
    final a = alice.pc.created! as LinkedChannel;
    final b = LinkedChannel(bob.log,
        state: RTCDataChannelState.RTCDataChannelOpen);
    a.peer = b;
    b.peer = a;
    bob.pc.onDataChannel!(b);
    a.open();
    await settle();
  }

  group('A5b 接听与应答', () {
    test('正在录语音消息：响铃时不动它，接听后先停录音再开麦克风', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const record = MethodChannel('com.llfbandit.record/messages');
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(paths, (_) async => '/tmp');
      messenger.setMockMethodCallHandler(record, (call) async {
        if (call.method == 'stop') bob.log.add('停录音');
        return call.method == 'hasPermission' ? true : null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(record, null);
        messenger.setMockMethodCallHandler(paths, null);
      });
      // 主叫也在这个进程里，拨出时会停录音，所以响铃后才开始录
      await alice.call.makeCall(bobId);
      await settle();
      expect(await AudioService().startRecording(), isTrue);
      expect(bob.call.state, CallState.incoming);
      expect(bob.log, isNot(contains('停录音')));
      await bob.call.answerCall();
      await settle();
      expect(bob.log.where((l) => l == '停录音' || l == 'mic'), ['停录音', 'mic']);
      expect(AudioService.microphoneInUse, isFalse);
    });

    test('拨视频接通：控制通道打开后主叫画面才发出，被叫摄像头一直没碰过', () async {
      await callThrough();
      expect(alice.attached, isEmpty);
      expect(bob.pc.all.last.direction, TransceiverDirection.SendRecv);
      await openControl();
      expect(alice.attached, ['replace cam1-track']);
      expect(alice.video.localCamera, CallCameraState.on);
      expect(bob.video.remoteCamera, isTrue);
      expect(bob.video.localCamera, CallCameraState.off);
      expect(bob.platform.constraints, isEmpty);
      expect(bob.attached, isEmpty);
    });

    test('对方不支持视频：摄像头从没挂上，在设置 answer 之前就停掉，通话继续', () async {
      bob.offerHasVideo = false;
      await callThrough();
      expect(alice.availabilityAtSetRemote, CallVideoAvailability.unavailable);
      alice.pc.mediaUp();
      (alice.pc.created! as LinkedChannel).open();
      await settle();
      expect(alice.attached, isEmpty);
      expect(alice.platform.running, 0);
      expect(alice.call.videoNotice.value, CallVideoNotice.peerUnsupported);
      expect(alice.video.intent, CallMedia.voice);
      expect(alice.call.state, CallState.connected);
    });

    test('接通后媒体没连通不计时；连通 5 秒通道没打开为暂不可用，打开后恢复', () async {
      await callThrough();
      fakeAsync((async) {
        async.elapse(const Duration(seconds: 20));
        expect(alice.video.availability, CallVideoAvailability.unknown);
        alice.pc.mediaUp();
        bob.pc.onIceConnectionState!(
            RTCIceConnectionState.RTCIceConnectionStateConnected);
        async.elapse(const Duration(milliseconds: 4900));
        expect(alice.video.availability, CallVideoAvailability.unknown);
        async.elapse(const Duration(milliseconds: 200));
        for (final p in [alice, bob]) {
          expect(p.video.availability,
              CallVideoAvailability.temporarilyUnavailable);
          expect(p.attached, isEmpty);
        }
      });
      // 超时时预览已经关掉，之后通道打开也不会自动发出去，要用户重新点
      expect(alice.platform.running, 0);
      await openControl();
      expect(alice.video.availability, CallVideoAvailability.available);
      expect(alice.video.localCamera, CallCameraState.off);
      expect(alice.attached, isEmpty);
      expect(bob.video.availability, CallVideoAvailability.available);
    });

    test('对方的视频轨进渲染器，不会当成声音；结束时释放', () async {
      await callThrough();
      final streams = <MediaStream?>[];
      final sub = alice.call.remoteStreamStream.listen(streams.add);
      alice.pc.onTrack!(RTCTrackEvent(
          track: fake.FakeTrack(alice.log, 'far-video'), streams: []));
      await settle();
      expect(alice.call.remoteVideo.value, isNotNull);
      expect(streams, isEmpty);
      final voice = enc.FakeStream();
      alice.pc.onTrack!(RTCTrackEvent(
          track: fake.FakeTrack(alice.log, 'far-voice', kind: 'audio'),
          streams: [voice]));
      await settle();
      expect(streams, [voice]);
      expect(voice.track.enabled, isTrue);
      await sub.cancel();
      bob.call.hangup();
      await settle();
      alice.expectReleased();
    });

    for (final step in ['mic', 'setRemote', 'createAnswer', 'setLocal']) {
      test('接听停在 $step 时对方挂断：不发 answer，两边全部释放', () async {
        await alice.call.makeCall(bobId, video: true);
        await settle();
        final gate = bob.hold(step);
        unawaited(bob.call.answerCall());
        await settle();
        alice.call.hangup();
        await settle();
        gate.complete();
        await settle();
        expect(server.sent('call_answer'), isEmpty);
        alice.expectReleased();
        bob.expectReleased();
      });
    }

    test('主叫收到 answer 途中挂断：不会接通，摄像头不会发出去', () async {
      final gate = alice.hold('setRemote');
      await alice.call.makeCall(bobId, video: true);
      await settle();
      await bob.call.answerCall();
      await settle();
      alice.call.hangup();
      gate.complete();
      await settle();
      expect(alice.attached, isEmpty);
      expect(alice.events.map((e) => e.state),
          isNot(contains(CallState.connected)));
      alice.expectReleased();
    });
  });

  group('A5d 通话中控制', () {
    void lifecycle(List<AppLifecycleState> states) {
      for (final s in states) {
        TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(s);
      }
    }

    tearDown(() =>
        lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]));

    test('被叫开关摄像头：对方跟着变，关掉时先通知再卸轨再停', () async {
      await callThrough();
      expect(await bob.call.setCameraEnabled(true),
          CallCameraResult.unavailable);
      await openControl();
      expect(await bob.call.setCameraEnabled(true), CallCameraResult.ok);
      await settle();
      expect(bob.video.localCamera, CallCameraState.on);
      expect(alice.video.remoteCamera, isTrue);
      bob.log.clear();
      expect(await bob.call.setCameraEnabled(false), CallCameraResult.ok);
      await settle();
      expect(bob.log, [
        'send {"t":"cam","on":false,"n":2}',
        'replace null',
        'stop cam1-track',
        'dispose cam1',
      ]);
      expect(alice.video.remoteCamera, isFalse);
    });

    test('语音来电（密文）里也能开视频，记录标成视频', () async {
      // 用密文拨语音
      alice.call.dispose();
      alice = VideoPhone(server, aliceId, alice.signal, enc.sdpA,
          encrypted: true);
      await callThrough(video: false);
      await openControl();
      expect(await bob.call.setCameraEnabled(true), CallCameraResult.ok);
      await settle();
      bob.call.hangup();
      await settle();
      expect(alice.ended.isVideoCall, isTrue);
      expect(bob.ended.isVideoCall, isTrue);
    });

    test('明文通话和没有通话时开不了，不碰摄像头', () async {
      expect(await alice.call.setCameraEnabled(true),
          CallCameraResult.unavailable);
      await callThrough(video: false);
      expect(await alice.call.setCameraEnabled(true),
          CallCameraResult.unavailable);
      expect(await alice.call.switchCamera(), CallCameraResult.unavailable);
      expect(alice.platform.constraints, isEmpty);
    });

    test('快速连按：只认最后一次，不留开着的摄像头', () async {
      await callThrough();
      await openControl();
      await Future.wait([
        for (final on in [true, false, true, true, false, true, false])
          bob.call.setCameraEnabled(on)
      ]);
      await settle();
      expect(bob.video.localCamera, CallCameraState.off);
      expect(bob.platform.running, 0);
      expect(alice.video.remoteCamera, isFalse);
      await Future.wait(
          [for (final on in [true, false, true]) bob.call.setCameraEnabled(on)]);
      await settle();
      expect(bob.video.localCamera, CallCameraState.on);
      expect(bob.platform.running, 1);
      expect(alice.video.remoteCamera, isTrue);
    });

    /// 被叫点了「视频接听」，接通、控制通道打开。
    Future<void> videoAnswer() async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      bob.call.openCameraOnConnect(bob.call.callId);
      await bob.call.answerCall();
      await settle();
    }

    test('视频接听：接通而且视频可用才放行，只放行一次', () async {
      await videoAnswer();
      expect(bob.call.state, CallState.connected);
      expect(bob.call.takeCameraRequest(), isFalse, reason: '控制通道还没打开');
      await openControl();
      expect(bob.platform.constraints, isEmpty, reason: '服务自己不去开');
      expect(bob.call.takeCameraRequest(), isTrue);
      expect(bob.call.takeCameraRequest(), isFalse);
      expect(alice.call.takeCameraRequest(), isFalse);
      await bob.call.setCameraEnabled(true);
      expect(alice.video.remoteCamera, isTrue);
    });

    test('不放行：语音接听、语音来电、明文来电、编号对不上、不在响铃', () async {
      Future<void> expectClosed(String how) async {
        await bob.call.answerCall();
        await settle();
        expect(bob.call.state, CallState.connected, reason: how);
        if (how != '明文来电') await openControl();
        expect(bob.call.takeCameraRequest(), isFalse, reason: how);
        alice.call.hangup();
        await settle();
      }

      bob.call.openCameraOnConnect(null);
      bob.call.openCameraOnConnect('还没有来电');
      for (final how in ['语音接听', '编号对不上', '没有编号', '接通后才登记']) {
        await alice.call.makeCall(bobId, video: true);
        await settle();
        if (how == '编号对不上') bob.call.openCameraOnConnect('别的');
        if (how == '没有编号') bob.call.openCameraOnConnect(null);
        if (how == '接通后才登记') {
          await bob.call.answerCall();
          await settle();
          bob.call.openCameraOnConnect(bob.call.callId);
        }
        await expectClosed(how);
      }
      await alice.call.makeCall(bobId);
      await settle();
      bob.call.openCameraOnConnect(bob.call.callId);
      await expectClosed('明文来电');

      // 密文的语音来电
      alice = VideoPhone(server, aliceId, alice.signal, enc.sdpA,
          encrypted: true);
      await alice.call.makeCall(bobId);
      await settle();
      bob.call.openCameraOnConnect(bob.call.callId);
      await expectClosed('语音来电');
    });

    test('视频接听后作废：切到后台、挂断后的下一通、控制通道迟迟不开', () async {
      await videoAnswer();
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await openControl();
      expect(bob.call.takeCameraRequest(), isFalse);
      expect(bob.call.videoNotice.value, CallVideoNotice.cameraClosedOnHide);
      alice.call.hangup();
      await settle();

      await videoAnswer();
      alice.call.hangup();
      await settle();
      await callThrough();
      await openControl();
      expect(bob.call.takeCameraRequest(), isFalse, reason: '上一通登记的');
      alice.call.hangup();
      await settle();

      await alice.call.makeCall(bobId, video: true);
      await settle();
      bob.call.openCameraOnConnect(bob.call.callId);
      await bob.call.answerCall();
      await settle();
      fakeAsync((async) {
        bob.pc.mediaUp();
        async.elapse(kCallControlOpenTimeout + const Duration(seconds: 1));
      });
      expect(bob.video.availability,
          CallVideoAvailability.temporarilyUnavailable);
      expect(bob.call.takeCameraRequest(), isFalse);
      await openControl();
      expect(bob.video.availability, CallVideoAvailability.available);
      expect(bob.call.takeCameraRequest(), isFalse, reason: '恢复后要自己点');
    });

    /// 真实的界面控制器接在被叫这边，和通话页一样。
    CallSessionController attach(Future<bool> Function() confirm) {
      final c = CallSessionController(
        contactId: aliceId,
        isOutgoing: false,
        callService: bob.call,
        ringtoneService: _Silent(),
        onConfirmCamera: confirm,
        keepAwake: (_) async {},
      )..start();
      addTearDown(c.dispose);
      return c;
    }

    test('真实服务加控制器：点视频接听后自动打开，对方看得到，只开一次', () async {
      var asked = 0;
      final c = attach(() async {
        asked++;
        return true;
      });
      await videoAnswer();
      expect(asked, 0);
      await openControl();
      await settle();
      expect(asked, 1);
      expect(c.video.localCamera, CallCameraState.on);
      expect(alice.video.remoteCamera, isTrue);
      // 自己关掉之后不会又打开
      await c.toggleCamera();
      await settle();
      expect(bob.platform.running, 0);
      expect(bob.platform.captures, hasLength(1));
      expect(asked, 1);
    });

    test('真实服务加控制器：语音接听不开；看说明时切后台、挂断都不开', () async {
      var answer = Completer<bool>();
      var asked = 0;
      Future<bool> confirm() {
        asked++;
        return answer.future;
      }

      attach(confirm);
      await callThrough();
      await openControl();
      await settle();
      expect(asked, 0);
      alice.call.hangup();
      await settle();

      const text = AppText(AppLanguage.zh);
      for (final how in ['切后台', '挂断']) {
        answer = Completer<bool>();
        final c = attach(confirm);
        await videoAnswer();
        await openControl();
        await settle();
        if (how == '切后台') {
          lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
          lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
        } else {
          alice.call.hangup();
          await settle();
        }
        answer.complete(true);
        await settle();
        expect(bob.platform.constraints, isEmpty, reason: how);
        if (how == '切后台') {
          expect(c.noticeText(text), text.t('call_camera_turned_off'));
        }
        alice.call.hangup();
        await settle();
      }
      expect(asked, 2);
    });

    test('Mac：点视频接听后、接通前关窗口，接通后不打开', () async {
      bob.platform.desktop = true;
      DesktopLayout.debugOverride = true;
      addTearDown(() => DesktopLayout.debugOverride = null);
      final notifier = DesktopCallNotifier(
          service: bob.call, ringtone: _Silent(), nameOf: (_) => 'Alice')
        ..start();
      addTearDown(notifier.stop);
      var asked = 0;
      attach(() async {
        asked++;
        return true;
      });
      await alice.call.makeCall(bobId, video: true);
      await settle();
      bob.call.openCameraOnConnect(bob.call.callId);
      expect(bob.call.state, CallState.incoming);
      DesktopBridge.dispatchMenuCommand(DesktopBridge.windowHidden);
      await settle();
      await bob.call.answerCall();
      await settle();
      await openControl();
      await settle();
      expect(bob.video.availability, CallVideoAvailability.available);
      expect(asked, 0);
      expect(bob.platform.constraints, isEmpty);
    });

    for (final video in [true, false]) {
      test('来电没有视频段，点${video ? '视频' : '语音'}接听：${video ? '提示已转为语音' : '不提示'}',
          () async {
        bob.offerHasVideo = false;
        await alice.call.makeCall(bobId, video: true);
        await settle();
        if (video) bob.call.openCameraOnConnect(bob.call.callId);
        await bob.call.answerCall();
        await settle();
        expect(bob.call.state, CallState.connected);
        expect(bob.call.videoNotice.value,
            video ? CallVideoNotice.peerUnsupported : isNull);
        expect(bob.call.takeCameraRequest(), isFalse);
      });
    }

    for (final how in ['自己挂断', '对方挂断', '切到后台']) {
      test('视频接听，等摄像头权限时$how：迟到的摄像头当场停掉', () async {
        await videoAnswer();
        await openControl();
        final gate = bob.platform.cameraGate = Completer<void>();
        expect(bob.call.takeCameraRequest(), isTrue);
        final opening = bob.call.setCameraEnabled(true);
        await settle();
        switch (how) {
          case '自己挂断':
            bob.call.hangup();
          case '对方挂断':
            alice.call.hangup();
          default:
            lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
        }
        await settle();
        gate.complete();
        await settle();
        expect(await opening, CallCameraResult.cancelled);
        expect(bob.platform.captures, hasLength(1));
        expect(bob.platform.running, 0);
        expect(bob.attached, isEmpty);
        if (how == '切到后台') {
          expect(bob.call.state, CallState.connected);
          lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
        }
      });
    }

    test('对方的任何消息都打不开本机摄像头', () async {
      await callThrough();
      await openControl();
      final channel = bob.pc;
      final toBob = (alice.pc.created! as LinkedChannel).peer!;
      for (final text in [
        '{"t":"cam","on":true,"n":50}',
        '{"t":"cam","on":true,"n":51,"to":"you"}',
        '{"t":"open","on":true,"n":52}',
        '{"t":"req","on":true,"n":53}',
        'x' * 5000,
      ]) {
        toBob.receive(text);
      }
      // 信令也一样
      for (final type in ['call_ringing', 'call_answer', 'call_ice']) {
        server.deliver(WsMessage(
            type: type,
            fromUserId: aliceId,
            toUserId: bobId,
            ciphertext: '{"video":true}',
            metadata: {'video': 1},
            timestamp: 0));
      }
      await settle();
      expect(channel.closed, isFalse);
      expect(bob.video.localCamera, CallCameraState.off);
      expect(bob.platform.constraints, isEmpty);
    });

    test('通话中摄像头被拒：返回原因，通话继续', () async {
      await callThrough();
      await openControl();
      bob.platform.cameraError = 'NotAllowedError';
      expect(await bob.call.setCameraEnabled(true),
          CallCameraResult.permissionDenied);
      expect(bob.video.localCamera, CallCameraState.off);
      expect(bob.call.state, CallState.connected);
    });

    test('进后台：关摄像头并通知对方，回前台不自动打开；自己再开提示消失', () async {
      await callThrough();
      await openControl();
      // 权限框、控制中心
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await settle();
      expect(alice.video.localCamera, CallCameraState.on);
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
      await settle();
      expect(alice.platform.running, 0);
      expect(bob.video.remoteCamera, isFalse);
      expect(alice.call.videoNotice.value, CallVideoNotice.cameraClosedOnHide);
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await settle();
      expect(alice.video.localCamera, CallCameraState.off);
      expect(alice.call.state, CallState.connected);
      expect(await alice.call.setCameraEnabled(true), CallCameraResult.ok);
      expect(alice.call.videoNotice.value, isNull);
    });

    test('拨视频准备期间进后台：预览不会在后台打开，照常拨视频', () async {
      final key = Completer<String>();
      keys.onCurrent =
          (id) => id == bobId ? key.future : Future.value(keys.current[id]);
      unawaited(alice.call.makeCall(bobId, video: true));
      await settle();
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
      key.complete(bobPerson.key.base64);
      await settle();
      expect(alice.platform.constraints, isEmpty);
      expect(bob.video.intent, CallMedia.video);
    });

    test('Mac：窗口被挡住不关摄像头，关窗口时外面调用才关', () async {
      alice.platform.desktop = true;
      await callThrough();
      await openControl();
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
      await settle();
      expect(alice.video.localCamera, CallCameraState.on);
      alice.call.closeCameraOnHide();
      await settle();
      expect(alice.platform.running, 0);
      expect(bob.video.remoteCamera, isFalse);
    });

    test('Mac 设备：能列出、能选，下一通清空', () async {
      alice.platform.desktop = true;
      alice.platform.devices = [
        MediaDeviceInfo(deviceId: 'm1', label: '麦克风', kind: 'audioinput'),
      ];
      await callThrough();
      await alice.call.watchDevices();
      expect(alice.call.devices.value.microphones, hasLength(1));
      expect(await alice.call.selectMicrophone('m1'), isTrue);
      expect(alice.call.devices.value.microphoneId, 'm1');
      alice.call.hangup();
      expect(alice.call.devices.value.microphones, isEmpty);
      expect(alice.platform.deviceChanged, isNull);
      expect(await alice.call.selectMicrophone('m1'), isFalse);
    });

    test('静音、外放是真实状态：等麦克风时按的静音有效，拨出默认外放，结束复位', () async {
      final states = <CallAudioState>[];
      alice.call.audioState
          .addListener(() => states.add(alice.call.audioState.value));
      alice.call.toggleMute(); // 没有通话时按的不带进下一通
      final gate = alice.hold('mic');
      unawaited(alice.call.makeCall(bobId));
      await settle();
      expect(states.last, const CallAudioState(speakerOn: true));
      alice.call.toggleMute();
      gate.complete();
      await settle();
      expect(alice.mics.single.track.enabled, isFalse);
      expect(states.last, const CallAudioState(muted: true, speakerOn: true));
      alice.call.toggleMute();
      expect(alice.mics.single.track.enabled, isTrue);
      alice.call.hangup();
      expect(states.last, const CallAudioState());
    });

    test('外放：连按时实际结果和显示一致；切换失败退回原来的', () async {
      await callThrough(video: false);
      final applied = <bool>[];
      final gates = <Completer<void>>[];
      var fail = false;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('FlutterWebRTC.Method');
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'enableSpeakerphone') return null;
        if (fail) throw PlatformException(code: 'x');
        final enable = (call.arguments as Map)['enable'] as bool;
        final gate = Completer<void>();
        gates.add(gate);
        await gate.future;
        applied.add(enable);
        return null;
      });
      addTearDown(mockPlugins);
      Future<void> release() async {
        while (gates.any((g) => !g.isCompleted)) {
          gates.firstWhere((g) => !g.isCompleted).complete();
          await settle();
        }
      }

      expect(alice.call.isSpeakerOn, isTrue);
      alice.call.toggleSpeaker();
      await settle();
      alice.call.toggleSpeaker();
      await settle();
      await release();
      expect(alice.call.isSpeakerOn, isTrue);
      expect(applied.last, isTrue);
      fail = true;
      alice.call.toggleSpeaker();
      expect(alice.call.isSpeakerOn, isFalse);
      await settle();
      expect(alice.call.isSpeakerOn, isTrue);
    });
  });

  group('A5e 断线与 Mac', () {
    const disconnected =
        RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
    const failed = RTCPeerConnectionState.RTCPeerConnectionStateFailed;

    for (final video in [false, true]) {
      test('${video ? "视频" : "明文语音"}：连续断线 30 秒结束，转成 failed 不重新计时', () async {
        await callThrough(video: video);
        if (video) await openControl();
        fakeAsync((async) {
          alice.pc.state(disconnected);
          async.elapse(const Duration(seconds: 15));
          alice.pc.state(failed);
          async.elapse(const Duration(seconds: 14));
          expect(alice.call.state, CallState.connected);
          async.elapse(const Duration(seconds: 2));
          expect(alice.call.state, CallState.idle);
        });
        await settle();
        expect(alice.ended.failure, CallFailure.networkLost);
        expect(alice.ended.endReason, CallEndReason.error);
        expect(alice.ended.wasConnected, isTrue);
        // 对方还连着服务器，按正常挂断结束
        expect(bob.ended.endReason, CallEndReason.hangup);
        expect(bob.ended.failure, isNull);
        alice.expectReleased();
        bob.expectReleased();
      });
    }

    test('不经过 disconnected 直接 failed，也是 30 秒', () async {
      await callThrough(video: false);
      fakeAsync((async) {
        alice.pc.state(failed);
        async.elapse(const Duration(seconds: 29));
        expect(alice.call.state, CallState.connected);
        async.elapse(const Duration(seconds: 2));
        expect(alice.call.state, CallState.idle);
      });
      await settle();
      expect(alice.ended.failure, CallFailure.networkLost);
    });

    test('期间恢复就取消；再断重新算 30 秒', () async {
      await callThrough(video: false);
      fakeAsync((async) {
        alice.pc.state(failed);
        async.elapse(const Duration(seconds: 29));
        alice.pc.mediaUp();
        async.elapse(const Duration(minutes: 5));
        expect(alice.call.state, CallState.connected);
        alice.pc.state(disconnected);
        async.elapse(const Duration(seconds: 29));
        alice.pc.mediaUp();
        async.elapse(const Duration(minutes: 5));
        expect(alice.call.state, CallState.connected);
      });
    });

    test('断线期间报正在重连：只有连接恢复或结束才取消，下一通不带着', () async {
      await callThrough(video: false);
      final seen = <bool>[];
      alice.call.reconnecting.addListener(
          () => seen.add(alice.call.reconnecting.value));
      alice.pc.mediaUp();
      expect(seen, isEmpty);
      alice.pc.state(disconnected);
      alice.pc.state(failed);
      expect(seen, [true]);
      // 只有 ICE 通了，加密通道没恢复，仍然没有声音
      alice.pc.onIceConnectionState!(
          RTCIceConnectionState.RTCIceConnectionStateConnected);
      expect(seen, [true]);
      alice.pc.mediaUp();
      expect(seen, [true, false]);
      alice.pc.state(disconnected);
      alice.call.hangup();
      expect(seen, [true, false, true, false]);
      expect(bob.call.reconnecting.value, isFalse);
    });

    test('接通之前连接就断了：接通后马上报正在重连', () async {
      final answer = alice.hold('setRemote');
      await alice.call.makeCall(bobId);
      await settle();
      await bob.call.answerCall();
      await settle();
      alice.pc.state(disconnected);
      expect(alice.call.reconnecting.value, isFalse);
      answer.complete();
      await settle();
      expect(alice.call.state, CallState.connected);
      expect(alice.call.reconnecting.value, isTrue);
    });

    test('等麦克风时是准备中，发出 offer 才算拨出；接听同理', () async {
      alice.platform.microphonePrompt = true;
      final mic = alice.hold('mic');
      unawaited(alice.call.makeCall(bobId));
      expect(alice.call.preparation.value, CallPreparation.preparing);
      await settle();
      expect(alice.call.preparation.value, CallPreparation.awaitingMicrophone);
      expect(bob.rang, isFalse);
      mic.complete();
      await settle();
      expect(bob.rang, isTrue);
      expect(alice.call.preparation.value, CallPreparation.none);

      // 权限已经决定过：只是准备中
      expect(bob.call.preparation.value, CallPreparation.none);
      final answering = bob.hold('mic');
      unawaited(bob.call.answerCall());
      await settle();
      expect(bob.call.preparation.value, CallPreparation.preparing);
      answering.complete();
      await settle();
      expect(bob.call.state, CallState.connected);
      expect(bob.call.preparation.value, CallPreparation.none);
    });

    test('等麦克风时挂断：准备状态清掉', () async {
      alice.platform.microphonePrompt = true;
      final mic = alice.hold('mic');
      unawaited(alice.call.makeCall(bobId));
      await settle();
      alice.call.hangup();
      expect(alice.call.preparation.value, CallPreparation.none);
      mic.complete();
      await settle();
      expect(alice.call.preparation.value, CallPreparation.none);
    });

    test('断线中挂断再拨：旧的计时不会结束新的一通', () async {
      await callThrough(video: false);
      fakeAsync((async) {
        alice.pc.state(failed);
        async.elapse(const Duration(seconds: 20));
      });
      alice.call.hangup();
      await settle();
      await callThrough(video: false);
      fakeAsync((async) => async.elapse(const Duration(seconds: 60)));
      expect(alice.call.state, CallState.connected);
    });

    test('Mac：不碰音频会话和外放；手机上照常', () async {
      alice.platform.desktop = bob.platform.desktop = true;
      platformCalls.clear();
      await callThrough(video: false);
      alice.call.toggleSpeaker();
      await alice.call.ensureInCallAudioReady();
      expect(alice.call.isSpeakerOn, isTrue);
      alice.call.hangup();
      await settle();
      expect(platformCalls, isEmpty);

      alice.platform.desktop = bob.platform.desktop = false;
      await callThrough(video: false);
      expect(platformCalls, contains('enableSpeakerphone'));
      expect(platformCalls.length, greaterThan(2));
    });
  });

  group('审查修正', () {
    const failed = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
    MediaDeviceInfo device(String id, String kind) =>
        MediaDeviceInfo(deviceId: id, label: id, kind: kind);

    test('Mac：选过的声音设备带到下一通并如实显示；不在了就换回系统默认', () async {
      alice.platform.desktop = true;
      alice.platform.devices = [
        for (final k in ['audioinput', 'audiooutput']) ...[
          device('default', k),
          device('usb', k),
        ],
      ];
      await callThrough(video: false);
      await alice.call.watchDevices();
      await alice.call.selectMicrophone('usb');
      await alice.call.selectSpeaker('usb');
      alice.call.hangup();
      await settle();

      await callThrough(video: false);
      expect(alice.call.devices.value.microphoneId, 'usb');
      expect(alice.call.devices.value.speakerId, 'usb');
      expect(alice.log, isNot(contains('mic default')));
      alice.call.hangup();
      await settle();

      alice.platform.devices = [
        for (final k in ['audioinput', 'audiooutput']) device('default', k),
      ];
      await callThrough(video: false);
      expect(alice.call.devices.value.microphoneId, isNull);
      expect(alice.call.devices.value.speakerId, isNull);
      expect(alice.log, containsAll(['mic default', 'speaker default']));
    });

    test('诊断和本机日志里没有候选地址、端口和中继凭证', () async {
      DebugLogBuffer.instance.clear();
      await callThrough(video: false);
      alice.pc.onIceCandidate!(RTCIceCandidate(
          'candidate:1 1 udp 1 203.0.113.7 45678 typ srflx raddr 10.0.0.8',
          '0',
          0));
      alice.pc.onIceConnectionState!(
          RTCIceConnectionState.RTCIceConnectionStateConnected);
      await settle();
      bob.candidateError = 'candidate:1 1 udp 1 203.0.113.7 45678';
      alice.pc.onIceCandidate!(RTCIceCandidate(
          'candidate:2 1 udp 1 203.0.113.7 45678 typ host', '0', 0));
      await settle();
      final pair = alice.diag.records
          .singleWhere((r) => r.$2 == 'selected_candidate_pair');
      expect(pair.$4, {
        'local_candidate': {'candidate_type': 'srflx', 'protocol': 'udp'},
        'remote_candidate': {'candidate_type': 'srflx', 'protocol': 'udp'},
      });
      expect(bob.diag.records.map((r) => r.$2),
          contains('remote_candidate_add_failed'));
      final logs = DebugLogBuffer.instance.entries.map((e) => e.message);
      expect(logs.where((l) => l.contains('候选')), isNotEmpty);
      for (final text in [
        ...logs,
        for (final p in [alice, bob]) ...p.diag.records.map((r) => '$r'),
      ]) {
        for (final secret in ['203.0.113', '198.51.100', '10.0.0.8', '45678']) {
          expect(text, isNot(contains(secret)));
        }
      }
      expect(
          '${redactTokens({
                'ice_servers': [
                  {'urls': 'turn:x', 'username': 'u1', 'credential': 'c1'}
                ],
                'username': 'jerry',
              })}',
          allOf(isNot(contains('u1')), isNot(contains('c1')),
              contains('jerry')));
    });

    test('第一条振铃丢了：补投的回执也说明支持视频，不误提示', () async {
      var dropped = false;
      server.intercept = (m) {
        if (m.type != 'call_ringing' || dropped) return [m];
        dropped = true;
        return [];
      };
      await alice.call.makeCall(bobId, video: true);
      await settle();
      server.deliver(server.sent('call_offer').single);
      await settle();
      expect(alice.call.state, CallState.ringing);
      expect(alice.call.videoNotice.value, isNull);
    });

    test('关摄像头：先让画面变黑；停不下来就提示，下次打开前再停，停下后提示消失', () async {
      await callThrough();
      await openControl();
      final track = StuckTrack(alice.log, 'cam1-track');
      alice.platform.captures.single.tracks
        ..clear()
        ..add(track);
      alice.log.clear();
      await alice.call.setCameraEnabled(false);
      expect(alice.log.first, 'enabled false');
      expect(alice.log, contains('stop cam1-track'));
      expect(alice.call.videoNotice.value, CallVideoNotice.cameraStopFailed);
      track.stuck = false;
      alice.log.clear();
      expect(await alice.call.setCameraEnabled(true), CallCameraResult.ok);
      expect(alice.log.first, 'stop cam1-track');
      expect(alice.call.videoNotice.value, isNull);
    });

    test('上一通没停下来的摄像头，下一通打开前再停', () async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      final track = StuckTrack(alice.log, 'cam1-track')..error = 'x';
      alice.platform.captures.single.tracks
        ..clear()
        ..add(track);
      alice.call.hangup();
      await settle();
      track.stuck = false;
      alice.log.clear();
      await alice.call.makeCall(bobId, video: true);
      expect(alice.log.take(2), ['stop cam1-track', 'open cam2']);
    });

    test('结束时，视频状态复位之前通话状态已经是空闲', () async {
      await callThrough();
      await openControl();
      final seen = <CallState>[];
      void listener() => seen.add(alice.call.state);
      alice.call.videoState.addListener(listener);
      alice.call.hangup();
      alice.call.videoState.removeListener(listener);
      expect(seen, isNotEmpty);
      expect(seen, everyElement(CallState.idle));
    });

    for (final up in [false, true]) {
      test('接通后 45 秒媒体${up ? "连通过，不结束" : "没连通，结束；被叫不发挂断，免得误伤抢先接听的设备"}',
          () async {
        await alice.call.makeCall(bobId, video: true);
        await settle();
        fakeAsync((async) {
          unawaited(bob.call.answerCall());
          async.flushMicrotasks();
          expect(bob.call.state, CallState.connected);
          if (up) bob.pc.mediaUp();
          async.elapse(const Duration(seconds: 44));
          expect(bob.call.state, CallState.connected);
          async.elapse(const Duration(seconds: 2));
          expect(bob.call.state, up ? CallState.connected : CallState.idle);
        });
        await settle();
        if (up) return;
        expect(bob.ended.failure, CallFailure.networkLost);
        expect(server.sent('call_hangup', from: bobId), isEmpty);
      });
    }

    test('主叫没连通就断线：照常通知对方挂断', () async {
      await callThrough(video: false);
      fakeAsync((async) {
        alice.pc.state(failed);
        async.elapse(kCallReconnectTimeout);
      });
      await settle();
      expect(server.sent('call_hangup', from: aliceId), hasLength(1));
      expect(bob.call.state, CallState.idle);
    });

    test('断线计时只认连接恢复：只有 ICE 报连通，仍然会结束', () async {
      await callThrough(video: false);
      fakeAsync((async) {
        alice.pc.state(failed);
        async.elapse(const Duration(seconds: 10));
        alice.pc.onIceConnectionState!(
            RTCIceConnectionState.RTCIceConnectionStateConnected);
        async.elapse(const Duration(seconds: 21));
        expect(alice.call.state, CallState.idle);
      });
      await settle();
    });

    test('主叫设置 answer 出错：通知已接通的对方', () async {
      alice.setRemoteError = StateError('x');
      await alice.call.makeCall(bobId);
      await settle();
      await bob.call.answerCall();
      await settle();
      expect(alice.ended.endReason, CallEndReason.error);
      expect(bob.call.state, CallState.idle);
    });

    test('明文来电里多出来的视频段不收不发，数据通道一律关掉', () async {
      await callThrough(video: false);
      final [audio, video] = bob.pc.all;
      expect(audio.direction, TransceiverDirection.RecvOnly);
      expect(video.direction, TransceiverDirection.Inactive);
      for (final p in [alice, bob]) {
        final channel = fake.FakeChannel(p.log);
        p.pc.onDataChannel!(channel);
        expect(channel.closed, isTrue);
      }
    });

    test('接听、拒接只对弹窗里那一通有效', () async {
      await alice.call.makeCall(bobId);
      await settle();
      final first = bob.call.callId;
      expect(first, isNotNull);
      expect(bob.events.last.callId, first);
      alice.call.hangup();
      await settle();
      expect(bob.ended.callId, first);
      await alice.call.makeCall(bobId);
      await settle();
      expect(bob.call.callId, isNot(first));
      await bob.call.answerIncoming(first);
      bob.call.rejectIncoming(first);
      expect(bob.call.state, CallState.incoming);
      await bob.call.answerIncoming(bob.call.callId);
      expect(bob.call.state, CallState.connected);
    });
  });

  group('A5c 振铃标记与陌生人', () {
    void ring({int? from = bobId, Object? video, Object? offline}) => server.deliver(WsMessage(
          type: 'call_ringing',
          fromUserId: from,
          toUserId: aliceId,
          metadata: {
            'call_id': server.sent('call_offer').last.metadata!['call_id'],
            if (video != null) 'video': video,
            if (offline != null) 'callee_offline': offline,
          },
          timestamp: 0,
        ));

    test('只看带发送方的振铃；有一台声明支持提示就消失，不再出现', () async {
      server.intercept = (m) => m.type == 'call_ringing' ? [] : [m];
      await alice.call.makeCall(bobId, video: true);
      await settle();
      ring(from: null);
      expect(alice.call.state, CallState.ringing);
      expect(alice.call.videoNotice.value, isNull);
      ring();
      expect(alice.call.videoNotice.value, CallVideoNotice.peerMayNotSupport);
      ring(video: 1);
      expect(alice.call.videoNotice.value, isNull);
      ring();
      expect(alice.call.videoNotice.value, isNull);
      await settle();
      expect(alice.events.where((e) => e.state == CallState.ringing),
          hasLength(1));
    });

    test('对方没有设备在线：先标明可能不在线，有设备响铃后撤掉，不再出现', () async {
      server.intercept = (m) => m.type == 'call_ringing' ? [] : [m];
      await alice.call.makeCall(bobId);
      await settle();
      ring(from: null, offline: 1);
      ring(from: null);
      ring();
      ring();
      ring(from: null, offline: 1);
      await settle();
      expect(
          alice.events
              .where((e) => e.state == CallState.ringing)
              .map((e) => e.peerMayBeOffline),
          [true, false]);
      alice.call.hangup();
      await settle();

      // 上一通停在「可能不在线」，不能带到下一通；设备不能自称不在线
      for (final from in [null, bobId]) {
        await alice.call.makeCall(bobId);
        await settle();
        alice.events.clear();
        ring(from: from, offline: from);
        await settle();
        expect(alice.events.single.peerMayBeOffline, isFalse);
        alice.call.hangup();
        await settle();
      }
    });

    test('提示不影响结果：没有标记但 answer 声明支持，照常视频', () async {
      server.intercept = (m) => m.type == 'call_ringing' ? [] : [m];
      await alice.call.makeCall(bobId, video: true);
      await settle();
      ring();
      await bob.call.answerCall();
      await settle();
      expect(alice.call.videoNotice.value, isNull);
      await openControl();
      expect(alice.video.localCamera, CallCameraState.on);
    });

    test('新版之间不出现提示；拨语音、已降为语音的不提示', () async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      expect(server.sent('call_ringing').single.metadata!['video'], 1);
      expect(alice.notices, isEmpty);
      // 补投的回执也带标记
      server.deliver(server.sent('call_offer').single);
      await settle();
      expect(server.sent('call_ringing').map((m) => m.metadata!['video']),
          [1, 1]);
      expect(alice.notices, isEmpty);
      alice.call.hangup();
      await settle();

      await alice.call.makeCall(bobId);
      await settle();
      ring();
      expect(alice.call.videoNotice.value, isNull);
      alice.call.hangup();
      await settle();

      alice.platform.cameraError = 'NotAllowedError';
      await alice.call.makeCall(bobId, video: true);
      await settle();
      ring();
      expect(alice.call.videoNotice.value, CallVideoNotice.cameraDenied);
    });

    test('没有公钥记录、也取不到公钥的陌生人：不响铃也不回应', () async {
      keys.onCurrent = (id) async =>
          id == aliceId ? throw Exception('没有公钥') : keys.current[id]!;
      await alice.call.makeCall(bobId, video: true);
      await settle();
      expect(bob.rang, isFalse);
      expect(server.log.where((m) => m.fromUserId == bobId), isEmpty);
    });

    // 现状：首次联系会自动取公钥并响铃，语音也是这样，否则换新手机后谁都打不进来。
    // 与方案 9.2 的「不响铃」不同，这里钉住的是：接听之前不建连接、不碰设备
    test('没有公钥记录但能取到：会响铃，接听之前不建连接、不碰设备', () async {
      expect(bob.signal.contactKeys.hasRecord(aliceId), isFalse);
      await alice.call.makeCall(bobId, video: true);
      await settle();
      expect(bob.rang, isTrue);
      expect(bob.pcs, isEmpty);
      expect(bob.log, isEmpty);
    });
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
      expect(bob.log, [
        'mic',
        'addTrack mic',
        'setRemote',
        'getTransceivers',
        'createAnswer'
      ]);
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

    test('停摄像头卡住：麦克风和连接照样马上关掉，诊断记在这一通名下', () async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      alice.platform.captures.single.tracks.add(StuckTrack(alice.log));
      alice.log.clear();
      alice.call.hangup();
      expect(alice.log, ['enabled false', 'stop cam1-track', 'pc close']);
      expect(alice.mics.single.track.stopped, isTrue);
      await settle();
      expect(alice.log, contains('stop stuck'));
      expect(alice.call.state, CallState.idle);
      // 迟到的诊断不能记到下一通
      final first = server.sent('call_offer').single.metadata!['call_id'];
      await alice.call.makeCall(bobId);
      // 卡住的步骤逐个超时之后，渲染器才会释放
      for (var i = 0;
          i < 50 && alice.platform.renderers.any((r) => !r.disposed);
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(
          alice.diag.records
              .where((r) => r.$2.startsWith('camera_stop'))
              .toString(),
          [
            (first, 'camera_stop_failed', true, {}),
            (first, 'camera_stop_retried', true, {'stopped': false}),
          ].toString().replaceAll('[', '(').replaceAll(']', ')'));
    });

    for (final how in ['拒接', '忙线', '离线', '振铃超时']) {
      test('预览开着时$how：摄像头停掉', () async {
        await alice.call.makeCall(bobId, video: true);
        await settle();
        expect(alice.platform.running, 1);
        if (how == '拒接') {
          bob.call.rejectCall();
        } else {
          server.deliver(WsMessage(
              type: how == '振铃超时' ? 'call_reject' : 'call_busy',
              fromUserId: bobId,
              toUserId: aliceId,
              metadata: {
                if (how == '离线') 'reason': 'offline',
                if (how == '振铃超时') 'reason': 'timeout',
              },
              timestamp: 0));
        }
        await settle();
        alice.expectReleased();
        expect(alice.ended.isVideoCall, isTrue);
      });
    }

    test('视频段建不起来：结束并释放，不发 offer', () async {
      alice.transceiverError = StateError('addTransceiver 失败');
      await alice.call.makeCall(bobId, video: true);
      await settle();
      expect(alice.ended.endReason, CallEndReason.error);
      expect(server.sent('call_offer'), isEmpty);
      alice.expectReleased();
    });

    test('结束时先停摄像头再关连接，记录标成视频，不带到下一通', () async {
      await alice.call.makeCall(bobId, video: true);
      await settle();
      alice.log.clear();
      alice.call.hangup();
      await settle();
      expect(alice.log, ['stop cam1-track', 'pc close', 'dispose cam1']);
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

    for (final step in ['mic', 'setRemote', 'createAnswer', 'setLocal']) {
      test('接听时 $step 卡住：超时后释放，回绝只代表这台', () async {
        await alice.call.makeCall(bobId, video: true);
        await settle();
        final gate = bob.hold(step);
        fakeAsync((async) {
          unawaited(bob.call.answerCall());
          async.flushMicrotasks();
          async.elapse(const Duration(seconds: 19));
          expect(bob.call.state, CallState.incoming);
          async.elapse(const Duration(seconds: 12));
          expect(bob.call.state, CallState.idle);
          gate.complete();
          async.flushMicrotasks();
        });
        await settle();
        expect(
            bob.ended.failure,
            step == 'mic'
                ? CallFailure.microphoneTimeout
                : CallFailure.setupTimeout);
        expect(server.sent('call_answer'), isEmpty);
        expect(server.sent('call_hangup', from: bobId), isEmpty);
        expect(server.sent('call_reject').single.metadata!['reason'],
            CallRejectReason.deviceError);
        bob.expectReleased();
      });
    }

    test('主叫设置 answer 卡住：超时后结束，并通知已接通的对方', () async {
      server.intercept = (m) => m.type == 'call_answer' ? [] : [m];
      final gate = alice.hold('setRemote');
      await alice.call.makeCall(bobId, video: true);
      await settle();
      await bob.call.answerCall();
      await settle();
      fakeAsync((async) {
        alice.call.initialize(); // 让回调跑在假时钟里
        server.deliver(server.sent('call_answer').single);
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 19));
        expect(alice.call.state, CallState.ringing);
        async.elapse(const Duration(seconds: 2));
        expect(alice.call.state, CallState.idle);
        gate.complete();
        async.flushMicrotasks();
      });
      alice.call.initialize();
      await settle();
      expect(alice.ended.failure, CallFailure.setupTimeout);
      expect(bob.call.state, CallState.idle);
      alice.expectReleased();
    });
  });
}
