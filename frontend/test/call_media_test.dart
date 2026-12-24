// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 视频部分：假连接记录每一次原生调用，按顺序断言。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

class _Fake {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class FakeTrack extends _Fake implements MediaStreamTrack {
  FakeTrack(this.log, this.id, {this.kind = 'video', this.deviceId});
  final String? deviceId;
  Object? stopError;
  Completer<void>? stopGate;
  final List<String> log;
  @override
  final String id;
  @override
  final String kind;
  @override
  Map<String, dynamic> getSettings() => {'deviceId': deviceId};
  @override
  Future<void> stop() async {
    log.add('stop $id');
    await stopGate?.future;
    if (stopError != null) throw stopError!;
  }
}

class FakeStream extends _Fake implements MediaStream {
  FakeStream(this.log, this.id, [List<MediaStreamTrack>? tracks])
      : tracks = [...?tracks];
  final List<String> log;
  @override
  final String id;
  final List<MediaStreamTrack> tracks;
  @override
  List<MediaStreamTrack> getTracks() => tracks;
  @override
  List<MediaStreamTrack> getVideoTracks() => tracks;
  @override
  Future<void> addTrack(MediaStreamTrack track,
          {bool addToNative = true}) async =>
      tracks.add(track);
  @override
  Future<void> dispose() async => log.add('dispose $id');
}

/// 原生端的发送端。Dart 侧每次取到的是新的 [FakeSender]，旧的随即失效。
class SenderState {
  SenderState(this.log, this.id);
  final List<String> log;
  final String id;
  Object? replaceError;
  Completer<void>? replaceGate;
  bool parametersFail = false;
  int? maxBitrate;
  int generation = 0;
}

class FakeSender extends _Fake implements RTCRtpSender {
  FakeSender(this.native) : generation = ++native.generation;
  final SenderState native;
  final int generation;

  void _check() {
    if (generation != native.generation) throw 'RtpSender has been disposed';
  }

  @override
  String get senderId => native.id;
  @override
  RTCRtpParameters get parameters =>
      RTCRtpParameters(encodings: [RTCRtpEncoding()]);

  @override
  Future<void> replaceTrack(MediaStreamTrack? track) async {
    _check();
    native.log.add('replace ${track?.id}');
    await native.replaceGate?.future;
    if (track != null && native.replaceError != null) {
      throw native.replaceError!;
    }
  }

  @override
  Future<bool> setParameters(RTCRtpParameters parameters) async {
    _check();
    if (native.parametersFail) throw 'setParameters 失败';
    native.maxBitrate = parameters.encodings!.single.maxBitrate;
    return true;
  }
}

class FakeReceiver extends _Fake implements RTCRtpReceiver {
  FakeReceiver(this.track);
  @override
  final MediaStreamTrack track;
}

class FakeTransceiver extends _Fake implements RTCRtpTransceiver {
  FakeTransceiver(this.log, String kind)
      : native = SenderState(log, 'sender-$kind'),
        receiver = FakeReceiver(FakeTrack(log, 'remote-$kind', kind: kind));
  final List<String> log;
  final SenderState native;
  @override
  FakeSender get sender => FakeSender(native);
  @override
  final FakeReceiver receiver;
  TransceiverDirection direction = TransceiverDirection.RecvOnly;
  @override
  Future<void> setDirection(TransceiverDirection direction) async =>
      this.direction = direction;
}

class FakeChannel extends _Fake implements RTCDataChannel {
  FakeChannel(this.log, {this.label = kCallControlLabel, this.state});
  final List<String> log;
  @override
  final String? label;
  @override
  RTCDataChannelState? state;
  bool closed = false;
  Object? sendError;
  @override
  Function(RTCDataChannelState state)? onDataChannelState;
  @override
  Function(RTCDataChannelMessage data)? onMessage;
  @override
  Future<void> send(RTCDataChannelMessage message) async {
    log.add('send ${message.text}');
    if (sendError != null) throw sendError!;
  }

  @override
  Future<void> close() async => closed = true;

  void change(RTCDataChannelState next) {
    state = next;
    onDataChannelState?.call(next);
  }

  void open() => change(RTCDataChannelState.RTCDataChannelOpen);
  void receive(String text) => onMessage?.call(RTCDataChannelMessage(text));
}

class FakePc extends _Fake implements RTCPeerConnection {
  FakePc(this.log);
  final List<String> log;
  final List<FakeTransceiver> all = [];
  final List<RTCRtpTransceiverInit?> inits = [];
  final List<bool> addedWithTrack = [];
  FakeChannel? created;
  RTCDataChannelInit? channelInit;
  @override
  Function(RTCDataChannel channel)? onDataChannel;

  @override
  Future<RTCRtpTransceiver> addTransceiver(
      {MediaStreamTrack? track,
      RTCRtpMediaType? kind,
      RTCRtpTransceiverInit? init}) async {
    log.add('addTransceiver ${kind?.name}');
    inits.add(init);
    addedWithTrack.add(track != null);
    final transceiver = FakeTransceiver(log, 'video');
    all.add(transceiver);
    return transceiver;
  }

  @override
  Future<RTCDataChannel> createDataChannel(
      String label, RTCDataChannelInit init) async {
    log.add('createDataChannel $label');
    channelInit = init;
    return created = FakeChannel(log, label: label);
  }

  Completer<void>? sendersGate;
  @override
  Future<List<RTCRtpSender>> getSenders() async {
    await sendersGate?.future;
    return [for (final t in all) t.sender];
  }

  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async {
    log.add('getTransceivers');
    return all;
  }
}

class FakeRenderer extends _Fake implements RTCVideoRenderer {
  bool initialized = false, disposed = false;
  Completer<void>? gate;
  Object? initError;
  @override
  MediaStream? srcObject;
  @override
  Future<void> initialize() async {
    await gate?.future;
    if (initError != null) throw initError!;
    initialized = true;
  }

  @override
  Future<void> dispose() async => disposed = true;
}

class FakePlatform extends CallMediaPlatform {
  FakePlatform(this.log);
  final List<String> log;
  final List<FakeRenderer> renderers = [];
  final List<FakeStream> created = [];
  Completer<void>? rendererGate;
  Object? rendererError;

  bool desktop = false;
  @override
  bool get isDesktop => desktop;

  bool microphonePrompt = false;
  @override
  Future<bool> microphoneUndetermined() async => microphonePrompt;

  final List<Map<String, dynamic>> constraints = [];
  final List<FakeStream> captures = [];
  Completer<void>? cameraGate;
  Object? cameraError;
  bool emptyCapture = false;
  int get running =>
      captures.where((s) => !log.contains('stop ${s.id}-track')).length;

  @override
  Future<MediaStream> getUserMedia(Map<String, dynamic> constraints) async {
    this.constraints.add(constraints);
    await cameraGate?.future;
    if (cameraError != null) throw cameraError!;
    final id = 'cam${captures.length + 1}';
    log.add('open $id');
    final video = constraints['video'] as Map;
    final stream = FakeStream(log, id, [
      if (!emptyCapture)
        FakeTrack(log, '$id-track',
            deviceId: video['deviceId'] as String? ?? 'default-cam'),
    ]);
    if (!emptyCapture) captures.add(stream);
    return stream;
  }

  Future<bool> Function()? onSwitch;
  @override
  Future<bool> switchCamera(MediaStreamTrack track) {
    log.add('switch ${track.id}');
    return onSwitch!();
  }

  List<MediaDeviceInfo> devices = [];
  @override
  Future<List<MediaDeviceInfo>> enumerateDevices() async => devices;
  Object? selectError;
  @override
  Future<void> selectAudioInput(String deviceId) async {
    if (selectError != null) throw selectError!;
    log.add('mic $deviceId');
  }

  @override
  Future<void> selectAudioOutput(String deviceId) async =>
      log.add('speaker $deviceId');
  void Function()? deviceChanged;
  @override
  void Function() listenDeviceChanges(void Function() onChange) {
    deviceChanged = onChange;
    return () => deviceChanged = null;
  }

  @override
  Future<MediaStream> createStream(String label) async {
    final stream = FakeStream(log, label);
    created.add(stream);
    return stream;
  }

  @override
  RTCVideoRenderer createRenderer() {
    final renderer = FakeRenderer()
      ..gate = rendererGate
      ..initError = rendererError;
    renderers.add(renderer);
    return renderer;
  }
}

/// 一侧的控制器和它的假连接。
class Side {
  Side({
    bool encrypted = true,
    bool outgoing = true,
    CallMedia intent = CallMedia.video,
  }) {
    pc = FakePc(log);
    platform = FakePlatform(log);
    media = CallMediaController(
      encrypted: encrypted,
      isOutgoing: outgoing,
      intent: intent,
      platform: platform,
      onDiagnostic: (event, payload) =>
          diagnostics.add('$event ${payload['stopped'] ?? ''}'.trim()),
    );
  }

  final List<String> log = [];
  final List<String> diagnostics = [];
  late final FakePc pc;
  late final FakePlatform platform;
  late final CallMediaController media;

  CallVideoState get state => media.state.value;
  SenderState get sender => pc.all.last.native;

  /// 主叫，协商完、控制通道已打开。
  static Future<Side> readyCaller({CallMedia intent = CallMedia.video}) async {
    final side = Side(intent: intent);
    await side.media.prepareOffer(side.pc);
    side.media.peerAnswered(supportsVideo: true);
    side.pc.created!.open();
    side.log.clear();
    return side;
  }

  /// 被叫，offer 里有音频段和视频段，还没收到控制通道。
  static Future<Side> callee({bool video = true}) async {
    final side = Side(outgoing: false);
    side.pc.all.addAll([
      FakeTransceiver(side.log, 'audio'),
      if (video) FakeTransceiver(side.log, 'video'),
    ]);
    await side.media.prepareAnswer(side.pc);
    return side;
  }

  FakeChannel deliver({String label = kCallControlLabel}) {
    // 插件给被叫的通道一开始就是打开的，不再发状态事件
    final channel = FakeChannel(log,
        label: label, state: RTCDataChannelState.RTCDataChannelOpen);
    pc.onDataChannel?.call(channel);
    return channel;
  }
}

Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const camOn = '{"t":"cam","on":true,"n":1}';
const camOff = '{"t":"cam","on":false,"n":2}';

void main() {
  group('协商', () {
    test('明文通话：不加媒体段和通道，配置和参数与原来相同', () async {
      for (final outgoing in [true, false]) {
        final side = Side(encrypted: false, outgoing: outgoing);
        expect(side.media.connectionOptions, isEmpty);
        expect(side.media.sdpOptions,
            {'offerToReceiveAudio': true, 'offerToReceiveVideo': false});
        await side.media.prepareOffer(side.pc);
        await side.media.prepareAnswer(side.pc);
        side.media.peerAnswered(supportsVideo: true);
        side.media.mediaConnected();
        // 只看一遍有没有多出来的媒体段
        expect(side.log, ['getTransceivers']);
        final channel = FakeChannel(side.log);
        side.pc.onDataChannel!(channel);
        expect(channel.closed, isTrue);
        side.log.clear();
        expect(side.media.canSendVideo, isFalse);
        expect(side.state.availability, CallVideoAvailability.unavailable);
        expect(side.state.intent, CallMedia.voice);
        expect(
            await side.media.attachTrack(FakeTrack(side.log, 'cam')), isFalse);
        await side.media.dispose();
      }
    });

    test('主叫：不带轨的可收可发视频收发器，加有序的 bt-ctl', () async {
      // 语音通话同样协商，接通后才能开视频
      final side = Side(intent: CallMedia.voice);
      expect(side.media.connectionOptions,
          {'bundlePolicy': 'max-bundle', 'rtcpMuxPolicy': 'require'});
      expect(side.media.sdpOptions, isEmpty);
      await side.media.prepareOffer(side.pc);
      expect(side.log, [
        'addTransceiver RTCRtpMediaTypeVideo',
        'createDataChannel bt-ctl',
      ]);
      expect(side.pc.addedWithTrack, [false]);
      expect(side.pc.inits.single!.direction, TransceiverDirection.SendRecv);
      expect(side.pc.channelInit!.ordered, isTrue);
      expect(side.media.canSendVideo, isTrue);
    });

    test('VP8 和它的重传格式排到最前，其余一个字都不变', () {
      const sdp = 'v=0\r\nm=audio 9 X 111 8\r\na=rtpmap:111 opus/48000/2\r\n'
          'm=video 9 X 96 97 98 99 100 101 102\r\na=mid:1\r\n'
          'a=rtpmap:96 H264/90000\r\na=rtpmap:97 rtx/90000\r\na=fmtp:97 apt=96\r\n'
          'a=rtpmap:98 VP9/90000\r\na=rtpmap:99 rtx/90000\r\na=fmtp:99 apt=98\r\n'
          'a=rtpmap:100 VP8/90000\r\na=rtpmap:101 rtx/90000\r\n'
          'a=fmtp:101 apt=100\r\na=rtpmap:102 red/90000\r\n'
          'm=application 9 Y webrtc-datachannel\r\na=mid:2\r\n';
      expect(
          preferVp8(sdp),
          sdp.replaceFirst('m=video 9 X 96 97 98 99 100 101 102',
              'm=video 9 X 100 101 96 97 98 99 102'));
      expect(preferVp8(preferVp8(sdp)), preferVp8(sdp));
      for (final untouched in [
        sdp.replaceAll('VP8', 'H265'),
        'v=0\r\nm=audio 9 X 111\r\na=rtpmap:111 opus/48000/2\r\n',
        '',
      ]) {
        expect(preferVp8(untouched), untouched);
      }
    });

    test('对方塞满格式行也不会卡住', () {
      final sdp = [
        'm=video 9 X 96 97',
        'a=rtpmap:96 H264/90000',
        'a=rtpmap:97 VP8/90000',
        for (var i = 0; i < 60000; i++) 'a=rtpmap:$i VP8/90000',
      ].join('\r\n');
      final watch = Stopwatch()..start();
      preferVp8(sdp);
      expect(watch.elapsedMilliseconds, lessThan(500));
    });

    test('真实的 iPhone、Mac、安卓 SDP：VP8 到最前，格式一个不少', () {
      final samples = jsonDecode(
          File('test/e2ee/call_sdp_samples.json').readAsStringSync()) as Map;
      var checked = 0;
      void walk(Object? value) {
        if (value is Map) return value.values.forEach(walk);
        if (value is! String || !value.contains('m=video')) return;
        final after = preferVp8(value);
        List<String> formats(String sdp) => RegExp(r'm=video \S+ \S+ ([\d ]+)')
            .firstMatch(sdp)!
            .group(1)!
            .trim()
            .split(' ');
        expect(after, contains('a=rtpmap:${formats(after).first} VP8/90000'));
        expect(formats(after).toSet(), formats(value).toSet());
        expect(after.length, value.length);
        checked++;
      }

      walk(samples);
      expect(checked, greaterThanOrEqualTo(3));
    });

    test('被叫：只改视频收发器的方向，不挂轨', () async {
      final side = await Side.callee();
      expect(side.pc.all.first.direction, TransceiverDirection.RecvOnly);
      expect(side.pc.all.last.direction, TransceiverDirection.SendRecv);
      expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
      expect(side.media.canSendVideo, isTrue);
    });

    test('被叫：offer 没有视频段时不声明支持，也不接受控制通道', () async {
      final side = await Side.callee(video: false);
      expect(side.media.canSendVideo, isFalse);
      expect(side.deliver().closed, isTrue);
      expect(side.state.availability, CallVideoAvailability.unavailable);
      expect(await side.media.setCameraEnabled(true),
          CallCameraResult.unavailable);
    });

    test('被叫只接受第一条 bt-ctl，其余关闭', () async {
      final side = await Side.callee();
      expect(side.deliver(label: 'other').closed, isTrue);
      expect(side.state.availability, CallVideoAvailability.unknown);
      final first = side.deliver();
      expect(first.closed, isFalse);
      expect(side.state.availability, CallVideoAvailability.available);
      final second = side.deliver();
      expect(second.closed, isTrue);
      second.receive(camOn);
      expect(side.state.remoteCamera, isFalse);
      first.receive(camOn);
      expect(side.state.remoteCamera, isTrue);
    });

    test('主叫不接受对方建的通道', () async {
      final side = await Side.readyCaller();
      expect(side.deliver().closed, isTrue);
    });
  });

  group('控制通道', () {
    test('主叫：answer 声明支持且通道打开才可用', () async {
      final side = Side();
      await side.media.prepareOffer(side.pc);
      side.media.peerAnswered(supportsVideo: true);
      expect(side.state.availability, CallVideoAvailability.unknown);
      side.pc.created!.open();
      expect(side.state.availability, CallVideoAvailability.available);
    });

    test('对方的 cam 只改对方摄像头；二进制和坏消息忽略', () async {
      final side = await Side.readyCaller();
      final channel = side.pc.created!;
      channel.receive(camOn);
      expect(side.state.remoteCamera, isTrue);
      expect(side.state.localCamera, CallCameraState.off);
      channel.receive('坏');
      channel.onMessage!(RTCDataChannelMessage.fromBinary(
          Uint8List.fromList(camOff.codeUnits)));
      expect(side.state.remoteCamera, isTrue);
      channel.receive(camOff);
      expect(side.state.remoteCamera, isFalse);
      expect(side.log, isEmpty);
    });

    test('从媒体连通算起 5 秒没打开：暂不可用，之后打开就恢复', () {
      fakeAsync((async) {
        final side = Side();
        side.media.prepareOffer(side.pc);
        async.flushMicrotasks();
        side.media.peerAnswered(supportsVideo: true);
        // 媒体还没连通，不计时
        async.elapse(const Duration(seconds: 60));
        expect(side.state.availability, CallVideoAvailability.unknown);
        side.media.mediaConnected();
        async.elapse(const Duration(seconds: 3));
        side.media.mediaConnected();
        async.elapse(const Duration(milliseconds: 1999));
        expect(side.state.availability, CallVideoAvailability.unknown);
        async.elapse(const Duration(milliseconds: 1));
        expect(side.state.availability,
            CallVideoAvailability.temporarilyUnavailable);
        side.pc.created!.open();
        expect(side.state.availability, CallVideoAvailability.available);
      });
    });

    test('通道断开：暂不可用', () async {
      final side = await Side.readyCaller();
      side.pc.created!
        ..receive(camOn)
        ..change(RTCDataChannelState.RTCDataChannelClosed);
      expect(side.state.availability,
          CallVideoAvailability.temporarilyUnavailable);
      expect(side.state.remoteCamera, isFalse);
    });
  });

  group('换轨', () {
    test('挂轨：先换轨再通知，码率上限 800 kbps', () async {
      final side = await Side.readyCaller();
      expect(await side.media.attachTrack(FakeTrack(side.log, 'cam')), isTrue);
      expect(side.log, ['replace cam', 'send $camOn']);
      expect(side.sender.maxBitrate, 800000);
    });

    test('卸轨：先通知再换成空轨；没挂过就不动', () async {
      final side = await Side.readyCaller();
      await side.media.detachTrack();
      expect(side.log, isEmpty);
      await side.media.attachTrack(FakeTrack(side.log, 'cam'));
      side.log.clear();
      await side.media.detachTrack();
      expect(side.log, ['send $camOff', 'replace null']);
    });

    test('没到可用时不挂：没收到 answer、对方不支持、通道没打开', () async {
      Future<void> refused(Side side) async {
        expect(
            await side.media.attachTrack(FakeTrack(side.log, 'cam')), isFalse);
        expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
      }

      final waiting = Side();
      await waiting.media.prepareOffer(waiting.pc);
      await refused(waiting);
      waiting.media.peerAnswered(supportsVideo: true);
      await refused(waiting);

      final old = Side();
      await old.media.prepareOffer(old.pc);
      old.media.peerAnswered(supportsVideo: false);
      old.pc.created!.open();
      expect(old.state.availability, CallVideoAvailability.unavailable);
      await refused(old);
    });

    test('码率设置失败不影响挂轨', () async {
      final side = await Side.readyCaller();
      side.sender.parametersFail = true;
      expect(await side.media.attachTrack(FakeTrack(side.log, 'cam')), isTrue);
    });

    test('通知发不出去也要卸轨', () async {
      final side = await Side.readyCaller();
      await side.media.attachTrack(FakeTrack(side.log, 'cam'));
      side.pc.created!.sendError = 'closed';
      await side.media.detachTrack();
      expect(side.log.last, 'replace null');
    });
  });

  group('对方画面', () {
    RTCTrackEvent event(Side side, List<MediaStream> streams,
            {String kind = 'video'}) =>
        RTCTrackEvent(
            streams: streams, track: FakeTrack(side.log, 'remote', kind: kind));

    test('音频不归这里管', () {
      final side = Side();
      expect(side.media.handleTrack(event(side, [], kind: 'audio')), isFalse);
    });

    test('事件带流就用它，不带流就自己包一个', () async {
      final side = await Side.readyCaller();
      final stream = FakeStream(side.log, 'theirs');
      expect(side.media.handleTrack(event(side, [stream])), isTrue);
      await settle();
      side.pc.created!.receive(camOn);
      expect(side.media.remoteView.value!.srcObject, stream);
      expect(side.platform.created, isEmpty);

      final bare = await Side.readyCaller();
      bare.pc.created!.receive(camOn);
      expect(bare.media.handleTrack(event(bare, [])), isTrue);
      await settle();
      final wrapped = bare.platform.created.single;
      expect(bare.media.remoteView.value!.srcObject, wrapped);
      expect(wrapped.tracks.single.id, 'remote');
    });

    test('对方关了就清掉渲染源，再开才放回；通道断开、消息超限同样清掉', () async {
      final side = await Side.readyCaller();
      final channel = side.pc.created!;
      side.media.handleTrack(event(side, [FakeStream(side.log, 's')]));
      await settle();
      final view = side.media.remoteView.value!;
      expect(view.srcObject, isNull);
      channel.receive(camOn);
      expect(view.srcObject, isNotNull);
      channel.receive(camOff);
      expect(view.srcObject, isNull);
      channel.receive('{"t":"cam","on":true,"n":3}');
      expect(view.srcObject, isNotNull);
      for (var n = 4; n <= 11; n++) {
        channel.receive('{"t":"cam","on":true,"n":$n}');
      }
      expect(side.state.remoteCamera, isFalse);
      expect(view.srcObject, isNull);

      final closed = await Side.readyCaller();
      closed.media.handleTrack(event(closed, [FakeStream(closed.log, 's')]));
      await settle();
      closed.pc.created!
        ..receive(camOn)
        ..change(RTCDataChannelState.RTCDataChannelClosed);
      expect(closed.media.remoteView.value!.srcObject, isNull);
    });

    test('准备失败：隔 1 秒再试，最多 3 次；对方重新开摄像头时再试', () {
      fakeAsync((async) {
        late Side side;
        Side.readyCaller().then((s) => side = s);
        async.flushMicrotasks();
        side.platform.rendererError = 'x';
        side.media.handleTrack(event(side, []));
        async.elapse(const Duration(seconds: 20));
        expect(side.platform.renderers, hasLength(3));
        expect(side.platform.renderers.every((r) => r.disposed), isTrue);
        expect(side.platform.created, hasLength(1));
        side.platform.rendererError = null;
        side.pc.created!.receive(camOn);
        async.flushMicrotasks();
        expect(side.media.remoteView.value!.srcObject, isNotNull);
      });
    });

    test('等着重试时通话结束：不再试', () {
      fakeAsync((async) {
        final side = Side()..platform.rendererError = 'x';
        side.media.prepareOffer(side.pc);
        side.media.handleTrack(event(side, []));
        async.flushMicrotasks();
        side.media.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(seconds: 10));
        expect(side.platform.renderers, hasLength(1));
      });
    });

    test('明文通话里的视频轨不显示', () async {
      final side = Side(encrypted: false);
      side.media.handleTrack(event(side, [FakeStream(side.log, 's')]));
      await settle();
      expect(side.media.remoteView.value, isNull);
      expect(side.platform.renderers, isEmpty);
    });

    test('被叫：对方的轨先到，等收发器都取完才包进流里', () async {
      // 安卓插件每次取收发器都会释放之前取到的轨道，先包好的不出画面
      final side = Side(outgoing: false);
      side.pc.all.add(FakeTransceiver(side.log, 'video'));
      side.media.handleTrack(event(side, []));
      await settle();
      expect(side.platform.created, isEmpty);
      await side.media.prepareAnswer(side.pc);
      expect(side.log, contains('getTransceivers'));
      await settle();
      expect(side.platform.created.single.tracks.single.id, 'remote');
      expect(side.media.remoteView.value, isNotNull);
    });

    test('准备期间通话结束：渲染器照样释放，不再显示', () async {
      final side = Side();
      side.platform.rendererGate = Completer();
      await side.media.prepareOffer(side.pc);
      side.media.handleTrack(event(side, [FakeStream(side.log, 's')]));
      await settle();
      await side.media.dispose();
      side.platform.rendererGate!.complete();
      await settle();
      expect(side.platform.renderers.single.disposed, isTrue);
      expect(side.media.remoteView.value, isNull);
    });
  });

  group('摄像头', () {
    test('通话中开关：对方先收到关闭，再卸轨，真的停止采集并释放', () async {
      final side = await Side.readyCaller(intent: CallMedia.voice);
      expect(await side.media.setCameraEnabled(true), CallCameraResult.ok);
      expect(side.state.localCamera, CallCameraState.on);
      expect(side.state.isVideoCall, isTrue);
      expect(
          side.media.localView.value!.srcObject, side.platform.captures.single);
      expect(side.log, ['open cam1', 'replace cam1-track', 'send $camOn']);
      side.log.clear();
      expect(await side.media.setCameraEnabled(false), CallCameraResult.ok);
      expect(side.log, [
        'send $camOff',
        'replace null',
        'stop cam1-track',
        'dispose cam1',
      ]);
      expect(side.state.localCamera, CallCameraState.off);
      expect(side.media.localView.value, isNull);
    });

    test('反复开关三次，每次都重新采集，不留下没停的', () async {
      final side = await Side.readyCaller();
      for (var i = 0; i < 3; i++) {
        await side.media.setCameraEnabled(true);
        expect(side.platform.running, 1);
        await side.media.setCameraEnabled(false);
        expect(side.platform.running, 0);
      }
      expect(side.platform.captures, hasLength(3));
      expect(side.platform.renderers, hasLength(1));
    });

    test('通知、卸轨、停轨出错，后面的步骤照样做', () async {
      final side = await Side.readyCaller();
      await side.media.setCameraEnabled(true);
      side.pc.created!.sendError = 'closed';
      (side.platform.captures.single.tracks.single as FakeTrack).stopError =
          'x';
      await side.media.setCameraEnabled(false);
      expect(side.log.reversed.take(3),
          ['dispose cam1', 'stop cam1-track', 'replace null']);
    });

    test('主叫拨视频：接通前只预览不发，控制通道打开后自动发', () async {
      final side = Side();
      expect(await side.media.setCameraEnabled(true), CallCameraResult.ok);
      expect(side.state.localCamera, CallCameraState.starting);
      expect(side.media.localView.value, isNotNull);
      await side.media.prepareOffer(side.pc);
      side.media.peerAnswered(supportsVideo: true);
      await settle();
      expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
      side.pc.created!.open();
      await settle();
      expect(side.state.localCamera, CallCameraState.on);
      expect(side.log.reversed.take(2), ['send $camOn', 'replace cam1-track']);
      expect(side.platform.captures, hasLength(1));
    });

    test('对方不支持视频：停止预览，从来没有挂过轨', () async {
      final side = Side();
      await side.media.setCameraEnabled(true);
      await side.media.prepareOffer(side.pc);
      side.media.peerAnswered(supportsVideo: false);
      side.pc.created!.open();
      await settle();
      expect(side.platform.running, 0);
      expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
      expect(side.state.localCamera, CallCameraState.off);
      expect(await side.media.setCameraEnabled(true),
          CallCameraResult.unavailable);
    });

    test('超时后关掉预览；通道再打开也不发，用户重新点才发', () {
      fakeAsync((async) {
        final side = Side();
        side.media.setCameraEnabled(true);
        side.media.prepareOffer(side.pc);
        async.flushMicrotasks();
        side.media.peerAnswered(supportsVideo: true);
        side.media.mediaConnected();
        async.elapse(const Duration(seconds: 5));
        expect(side.state.localCamera, CallCameraState.off);
        expect(side.platform.running, 0);
        side.pc.created!.open();
        side.media.peerAnswered(supportsVideo: true);
        async.elapse(const Duration(seconds: 5));
        expect(side.state.availability, CallVideoAvailability.available);
        expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
        expect(side.platform.captures, hasLength(1));
        side.media.setCameraEnabled(true);
        async.flushMicrotasks();
        expect(side.state.localCamera, CallCameraState.on);
      });
    });

    test('等权限框时超时：之后拿到的摄像头停掉，通道打开也不发', () {
      fakeAsync((async) {
        final side = Side()..platform.cameraGate = Completer();
        CallCameraResult? result;
        side.media.setCameraEnabled(true).then((r) => result = r);
        side.media.prepareOffer(side.pc);
        async.flushMicrotasks();
        side.media.peerAnswered(supportsVideo: true);
        side.media.mediaConnected();
        async.elapse(const Duration(seconds: 5));
        side.pc.created!.open();
        side.platform.cameraGate!.complete();
        async.flushMicrotasks();
        expect(result, CallCameraResult.cancelled);
        expect(side.platform.running, 0);
        expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
      });
    });

    test('通道已打开时，5 秒到了不影响正在打开的摄像头', () {
      fakeAsync((async) {
        late Side side;
        Side.readyCaller().then((s) => side = s);
        async.flushMicrotasks();
        side.media.mediaConnected();
        side.platform.cameraGate = Completer();
        side.media.setCameraEnabled(true);
        async.elapse(const Duration(seconds: 6));
        side.platform.cameraGate!.complete();
        async.flushMicrotasks();
        expect(side.state.localCamera, CallCameraState.on);
      });
    });

    test('answer 晚于通道打开：这时补发；用户已经关掉的不发', () async {
      for (final closed in [false, true]) {
        final side = Side();
        await side.media.setCameraEnabled(true);
        await side.media.prepareOffer(side.pc);
        side.pc.created!.open();
        await settle();
        expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
        if (closed) await side.media.setCameraEnabled(false);
        side.media.peerAnswered(supportsVideo: true);
        await settle();
        expect(side.state.localCamera,
            closed ? CallCameraState.off : CallCameraState.on);
        expect(side.log.contains('send $camOn'), !closed);
      }
    });

    test('停止超过 2 秒：先放弃并写诊断，挂断时再停一次', () {
      fakeAsync((async) {
        late Side side;
        Side.readyCaller().then((s) => side = s);
        async.flushMicrotasks();
        side.media.setCameraEnabled(true);
        async.flushMicrotasks();
        final track = side.platform.captures.single.tracks.single as FakeTrack
          ..stopGate = Completer();
        side.media.setCameraEnabled(false);
        async.elapse(const Duration(seconds: 2));
        expect(side.log.last, 'dispose cam1');
        expect(side.diagnostics, ['camera_stop_failed']);
        track.stopGate = null;
        side.media.dispose();
        async.flushMicrotasks();
        expect(side.log.where((l) => l == 'stop cam1-track'), hasLength(2));
        expect(side.diagnostics,
            ['camera_stop_failed', 'camera_stop_retried true']);
      });
    });

    test('挂断时停止失败：当场再试一次并写诊断', () async {
      final side = await Side.readyCaller();
      await side.media.setCameraEnabled(true);
      (side.platform.captures.single.tracks.single as FakeTrack).stopError =
          'x';
      await side.media.dispose();
      expect(side.log.where((l) => l == 'stop cam1-track'), hasLength(2));
      expect(side.diagnostics,
          ['camera_stop_failed', 'camera_stop_retried false']);
    });

    test('挂断后还没停下：隔 5 秒再试一次，成功后不再试', () {
      fakeAsync((async) {
        late Side side;
        unawaited(Side.readyCaller().then((s) => side = s));
        async.flushMicrotasks();
        unawaited(side.media.setCameraEnabled(true));
        async.flushMicrotasks();
        final track = side.platform.captures.single.tracks.single as FakeTrack
          ..stopError = 'x';
        unawaited(side.media.dispose());
        async.flushMicrotasks();
        expect(side.diagnostics,
            ['camera_stop_failed', 'camera_stop_retried false']);
        track.stopError = null;
        async.elapse(kCameraStopRetryDelay);
        expect(side.diagnostics.last, 'camera_stop_retried true');
        async.elapse(const Duration(minutes: 1));
        expect(side.diagnostics, hasLength(3));
      });
    });

    test('不能开的时候不碰摄像头', () async {
      final plain = Side(encrypted: false);
      final voice = Side(intent: CallMedia.voice);
      final callee = await Side.callee();
      for (final side in [plain, voice, callee]) {
        expect(await side.media.setCameraEnabled(true),
            CallCameraResult.unavailable);
        expect(side.platform.constraints, isEmpty);
      }
    });

    test('被叫：接听后摄像头关着，对方开了也不会打开', () async {
      final side = await Side.callee();
      side.deliver().receive(camOn);
      await settle();
      expect(side.state.remoteCamera, isTrue);
      expect(side.state.localCamera, CallCameraState.off);
      expect(side.platform.constraints, isEmpty);
    });

    test('等权限框时关掉：马上返回，之后拿到的摄像头当场停掉', () async {
      final side = await Side.readyCaller();
      side.platform.cameraGate = Completer();
      final opening = side.media.setCameraEnabled(true);
      await settle();
      expect(side.state.localCamera, CallCameraState.starting);
      await side.media.setCameraEnabled(false);
      expect(side.state.localCamera, CallCameraState.off);
      side.platform.cameraGate!.complete();
      expect(await opening, CallCameraResult.cancelled);
      expect(side.log, ['open cam1', 'stop cam1-track', 'dispose cam1']);
    });

    test('等权限框时挂断：之后拿到的摄像头当场停掉', () async {
      final side = await Side.readyCaller();
      side.platform.cameraGate = Completer();
      final opening = side.media.setCameraEnabled(true);
      await settle();
      await side.media.dispose();
      side.platform.cameraGate!.complete();
      expect(await opening, CallCameraResult.cancelled);
      expect(side.platform.running, 0);
      expect(side.media.localView.value, isNull);
    });

    test('换轨途中关掉：不通知打开，最后停在空轨', () async {
      final side = await Side.readyCaller();
      side.sender.replaceGate = Completer();
      final opening = side.media.setCameraEnabled(true);
      await settle();
      final closing = side.media.setCameraEnabled(false);
      await settle();
      side.sender.replaceGate!.complete();
      expect(await opening, CallCameraResult.cancelled);
      await closing;
      expect(side.log.where((l) => l.contains('"on":true')), isEmpty);
      expect(
          side.log.lastWhere((l) => l.startsWith('replace')), 'replace null');
      expect(side.state.localCamera, CallCameraState.off);
      expect(side.platform.running, 0);
    });

    test('关掉后马上再开：等关完才开，最后是开着的', () async {
      final side = await Side.readyCaller();
      await side.media.setCameraEnabled(true);
      side.log.clear();
      final closing = side.media.setCameraEnabled(false);
      final opening = side.media.setCameraEnabled(true);
      await closing;
      expect(await opening, CallCameraResult.ok);
      expect(side.log, [
        'send $camOff',
        'replace null',
        'stop cam1-track',
        'dispose cam1',
        'open cam2',
        'replace cam2-track',
        'send {"t":"cam","on":true,"n":3}',
      ]);
      expect(side.state.localCamera, CallCameraState.on);
    });

    test('取发送端途中关掉：不再挂轨', () async {
      final side = await Side.readyCaller();
      side.pc.sendersGate = Completer();
      final opening = side.media.setCameraEnabled(true);
      await settle();
      await side.media.setCameraEnabled(false);
      side.pc.sendersGate!.complete();
      expect(await opening, CallCameraResult.cancelled);
      expect(side.log.where((l) => l.startsWith('replace')), isEmpty);
      expect(side.platform.running, 0);
    });

    test('权限框一直没人点：30 秒后失败，之后才到的摄像头当场停掉，还能再开', () {
      fakeAsync((async) {
        late Side side;
        Side.readyCaller().then((s) => side = s);
        async.flushMicrotasks();
        final gate = side.platform.cameraGate = Completer();
        CallCameraResult? result;
        side.media.setCameraEnabled(true).then((r) => result = r);
        async.elapse(const Duration(milliseconds: 29999));
        expect(result, isNull);
        async.elapse(const Duration(milliseconds: 1));
        expect(result, CallCameraResult.failed);
        expect(side.state.localCamera, CallCameraState.off);
        gate.complete();
        async.flushMicrotasks();
        expect(side.log, ['open cam1', 'stop cam1-track', 'dispose cam1']);
        side.media.setCameraEnabled(true).then((r) => result = r);
        async.flushMicrotasks();
        expect(result, CallCameraResult.ok);
        expect(side.platform.running, 1);
      });
    });

    test('acquireMedia：按时到的原样返回，出错原样抛出', () async {
      final log = <String>[];
      final stream = FakeStream(log, 'mic', [FakeTrack(log, 'a')]);
      expect(await acquireMedia(() async => stream), stream);
      expect(log, isEmpty);
      await expectLater(acquireMedia(() async => throw 'NotAllowedError'),
          throwsA('NotAllowedError'));
    });

    test('连点两次打开只采集一次', () async {
      final side = await Side.readyCaller();
      final results = await Future.wait([
        side.media.setCameraEnabled(true),
        side.media.setCameraEnabled(true),
      ]);
      expect(results, [CallCameraResult.ok, CallCameraResult.ok]);
      expect(side.platform.captures, hasLength(1));
    });

    test('权限被拒、没有摄像头、换轨失败', () async {
      final side = await Side.readyCaller();
      side.platform.cameraError =
          'Unable to getUserMedia: DOMException, NotAllowedError';
      expect(await side.media.setCameraEnabled(true),
          CallCameraResult.permissionDenied);
      side.platform.cameraError = 'OverconstrainedError';
      expect(await side.media.setCameraEnabled(true), CallCameraResult.failed);
      side.platform
        ..cameraError = null
        ..emptyCapture = true;
      expect(await side.media.setCameraEnabled(true), CallCameraResult.failed);
      expect(side.log.last, 'dispose cam1');
      side.platform.emptyCapture = false;
      side.sender.replaceError = 'x';
      expect(await side.media.setCameraEnabled(true), CallCameraResult.failed);
      expect(side.platform.running, 0);
      expect(side.state.localCamera, CallCameraState.off);
    });

    test('拨视频时被拒：改拨语音', () async {
      final side = Side()..platform.cameraError = 'NotAllowedError';
      expect(await side.media.setCameraEnabled(true),
          CallCameraResult.permissionDenied);
      side.media.downgradeToVoice();
      expect(side.state.intent, CallMedia.voice);
      expect(side.state.isVideoCall, isFalse);
    });

    test('控制通道断开：停止采集', () async {
      final side = await Side.readyCaller();
      await side.media.setCameraEnabled(true);
      side.pc.created!.change(RTCDataChannelState.RTCDataChannelClosing);
      await settle();
      expect(side.platform.running, 0);
      expect(side.log.contains('replace null'), isTrue);
    });

    test('挂断：停止采集并释放本机画面', () async {
      final side = await Side.readyCaller();
      await side.media.setCameraEnabled(true);
      await side.media.dispose();
      expect(side.platform.running, 0);
      expect(side.log.last, 'dispose cam1');
      expect(side.platform.renderers.single.disposed, isTrue);
      expect(side.media.localView.value, isNull);
    });

    test('采集参数：手机按前后，电脑不写前后', () async {
      const size = {'width': 640, 'height': 480, 'frameRate': 24};
      final side = await Side.readyCaller();
      await side.media.setCameraEnabled(true);
      expect(side.platform.constraints.single, {
        'audio': false,
        'video': {'facingMode': 'user', ...size},
      });
      final mac = await Side.readyCaller();
      mac.platform.desktop = true;
      await mac.media.setCameraEnabled(true);
      expect(mac.platform.constraints.single, {
        'audio': false,
        'video': size,
      });
    });

    test('翻转：按插件返回的方向；失败不变；关着时下次生效；电脑不支持', () async {
      final side = await Side.readyCaller();
      await side.media.setCameraEnabled(true);
      side.platform.onSwitch = () async => false;
      expect(await side.media.switchCamera(), CallCameraResult.ok);
      expect(side.state.cameraFacing, CallCameraFacing.back);
      side.platform.onSwitch = () async => throw 'x';
      expect(await side.media.switchCamera(), CallCameraResult.failed);
      expect(side.state.cameraFacing, CallCameraFacing.back);
      await side.media.setCameraEnabled(false);
      await side.media.setCameraEnabled(true);
      expect((side.platform.constraints.last['video'] as Map)['facingMode'],
          'environment');
      await side.media.setCameraEnabled(false);
      expect(await side.media.switchCamera(), CallCameraResult.ok);
      expect(side.state.cameraFacing, CallCameraFacing.front);
      side.platform.desktop = true;
      expect(await side.media.switchCamera(), CallCameraResult.unavailable);
    });

    test('翻转没有返回：5 秒后放弃，之后还能关', () {
      fakeAsync((async) {
        late Side side;
        Side.readyCaller().then((s) => side = s);
        async.flushMicrotasks();
        side.media.setCameraEnabled(true);
        async.flushMicrotasks();
        side.platform.onSwitch = () => Completer<bool>().future;
        CallCameraResult? result;
        side.media.switchCamera().then((r) => result = r);
        async.elapse(const Duration(seconds: 5));
        expect(result, CallCameraResult.failed);
        side.media.switchCamera();
        async.flushMicrotasks();
        // 翻转还卡着，关闭也不等它
        side.media.setCameraEnabled(false);
        async.flushMicrotasks();
        expect(side.platform.running, 0);
        async.elapse(const Duration(seconds: 5));
      });
    });
  });

  group('设备（Mac）', () {
    MediaDeviceInfo device(String kind, String id) =>
        MediaDeviceInfo(kind: kind, deviceId: id, label: id);
    final all = [
      device('audioinput', 'mic1'),
      device('audioinput', 'mic2'),
      device('audiooutput', 'spk1'),
      device('audiooutput', 'spk2'),
      device('videoinput', 'default-cam'),
      device('videoinput', 'usb'),
    ];
    Future<Side> mac() async {
      final side = await Side.readyCaller();
      side.platform
        ..desktop = true
        ..devices = all;
      await side.media.watchDevices();
      return side;
    }

    CallDevices devices(Side side) => side.media.devices.value;

    test('按类别列出，切换后记下；切换失败不记', () async {
      final side = await mac();
      expect(
          devices(side).microphones.map((d) => d.deviceId), ['mic1', 'mic2']);
      expect(devices(side).speakers.map((d) => d.deviceId), ['spk1', 'spk2']);
      expect(devices(side).cameras, hasLength(2));
      expect(await side.media.selectMicrophone('mic2'), isTrue);
      expect(await side.media.selectSpeaker('spk2'), isTrue);
      expect(side.log, ['mic mic2', 'speaker spk2']);
      expect(devices(side).microphoneId, 'mic2');
      expect(devices(side).speakerId, 'spk2');
      side.platform.selectError = 'x';
      expect(await side.media.selectMicrophone('mic1'), isFalse);
      expect(devices(side).microphoneId, 'mic2');
    });

    test('拔掉选中的音频设备：只清掉选择，不自动切换', () async {
      final side = await mac();
      await side.media.selectMicrophone('mic2');
      side.log.clear();
      side.platform.devices = all
          .where((d) => d.deviceId != 'mic2' && d.deviceId != 'spk2')
          .toList();
      side.platform.deviceChanged!();
      await settle();
      expect(side.log, isEmpty);
      expect(devices(side).microphoneId, isNull);
      expect(devices(side).speakerId, isNull);
    });

    test('拔掉正在用的摄像头：关闭并告诉对方；拔别的不影响', () async {
      final side = await mac();
      await side.media.setCameraEnabled(true);
      side.platform.devices = all.where((d) => d.deviceId != 'usb').toList();
      side.platform.deviceChanged!();
      await settle();
      expect(side.state.localCamera, CallCameraState.on);
      side.platform.devices =
          all.where((d) => d.deviceId != 'default-cam').toList();
      side.platform.deviceChanged!();
      await settle();
      expect(side.state.localCamera, CallCameraState.off);
      expect(side.log, contains('send $camOff'));
      expect(side.platform.running, 0);
    });

    test('换摄像头：重新采集、换轨，再停掉旧的，不通知对方关闭', () async {
      final side = await mac();
      await side.media.setCameraEnabled(true);
      side.log.clear();
      expect(await side.media.selectCamera('usb'), CallCameraResult.ok);
      expect(side.log, [
        'open cam2',
        'replace cam2-track',
        'stop cam1-track',
        'dispose cam1',
      ]);
      expect(
          (side.platform.constraints.last['video'] as Map)['deviceId'], 'usb');
      expect(
          side.media.localView.value!.srcObject, side.platform.captures.last);
      expect(side.state.localCamera, CallCameraState.on);
      expect(devices(side).cameraId, 'usb');
    });

    test('换摄像头失败：继续用原来的', () async {
      final side = await mac();
      await side.media.setCameraEnabled(true);
      side.platform.cameraError = 'x';
      expect(await side.media.selectCamera('usb'), CallCameraResult.failed);
      expect(side.state.localCamera, CallCameraState.on);
      expect(side.platform.running, 1);
      expect(devices(side).cameraId, isNull);
    });

    test('换摄像头途中关掉：新旧都停', () async {
      final side = await mac();
      await side.media.setCameraEnabled(true);
      side.platform.cameraGate = Completer();
      final switching = side.media.selectCamera('usb');
      await settle();
      await side.media.setCameraEnabled(false);
      expect(side.platform.running, 0);
      side.platform.cameraGate!.complete();
      expect(await switching, CallCameraResult.cancelled);
      expect(side.platform.captures, hasLength(2));
      expect(side.platform.running, 0);
    });

    test('关着时选摄像头：不采集，下次打开用它', () async {
      final side = await mac();
      expect(await side.media.selectCamera('usb'), CallCameraResult.ok);
      expect(side.platform.constraints, isEmpty);
      await side.media.setCameraEnabled(true);
      expect((side.platform.constraints.single['video'] as Map)['deviceId'],
          'usb');
    });

    test('手机上不列设备；通话结束不再监听', () async {
      final phone = await Side.readyCaller();
      phone.platform.devices = all;
      await phone.media.watchDevices();
      expect(devices(phone).cameras, isEmpty);
      expect(phone.platform.deviceChanged, isNull);
      expect(
          await phone.media.selectCamera('usb'), CallCameraResult.unavailable);
      expect(await phone.media.selectMicrophone('mic1'), isFalse);
      final side = await mac();
      await side.media.dispose();
      expect(side.platform.deviceChanged, isNull);
    });
  });

  group('结束', () {
    test('关通道、释放渲染器、清状态，之后的事件都不起作用', () async {
      final side = await Side.readyCaller();
      final channel = side.pc.created!..receive(camOn);
      side.media.handleTrack(
          RTCTrackEvent(streams: [], track: FakeTrack(side.log, 'remote')));
      await settle();
      final views = <Object?>[];
      side.media.remoteView.addListener(() {
        // 界面先放手，之后才释放
        views.add(side.platform.renderers.single.disposed);
      });
      final onState = channel.onDataChannelState!;
      final onMessage = channel.onMessage!;
      await side.media.dispose();
      await side.media.dispose();
      expect(channel.closed, isTrue);
      expect(side.platform.renderers.single.disposed, isTrue);
      expect(views, [false]);
      expect(side.log.last, 'dispose call-remote-video');
      expect(side.state, CallVideoState.none);
      onState(RTCDataChannelState.RTCDataChannelOpen);
      onMessage(RTCDataChannelMessage('{"t":"cam","on":true,"n":9}'));
      side.media.peerAnswered(supportsVideo: true);
      expect(side.state, CallVideoState.none);
      expect(await side.media.attachTrack(FakeTrack(side.log, 'cam')), isFalse);
    });

    test('等待控制通道时结束，不留定时器', () {
      fakeAsync((async) {
        final side = Side()..media.mediaConnected();
        side.media.dispose();
        async.elapse(const Duration(seconds: 10));
        expect(side.state, CallVideoState.none);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('协商途中结束：建出来的通道关掉', () async {
      final side = Side();
      final preparing = side.media.prepareOffer(side.pc);
      await Future<void>.value();
      final disposing = side.media.dispose();
      await preparing;
      await disposing;
      expect(side.pc.created?.closed ?? true, isTrue);
      expect(side.media.canSendVideo, isFalse);
    });
  });
}
