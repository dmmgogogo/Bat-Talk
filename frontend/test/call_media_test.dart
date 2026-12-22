// 视频部分：假连接记录每一次原生调用，按顺序断言。
import 'dart:async';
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
  FakeTrack(this.log, this.id, {this.kind = 'video'});
  final List<String> log;
  @override
  final String id;
  @override
  final String kind;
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

class FakeSender extends _Fake implements RTCRtpSender {
  FakeSender(this.log);
  final List<String> log;
  Object? replaceError;
  Completer<void>? replaceGate;
  bool parametersFail = false;
  int? maxBitrate;

  @override
  Future<void> replaceTrack(MediaStreamTrack? track) async {
    log.add('replace ${track?.id}');
    await replaceGate?.future;
    if (track != null && replaceError != null) throw replaceError!;
  }

  @override
  Future<bool> setParameters(RTCRtpParameters parameters) async {
    if (parametersFail) throw 'setParameters 失败';
    maxBitrate = parameters.encodings!.single.maxBitrate;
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
      : sender = FakeSender(log),
        receiver = FakeReceiver(FakeTrack(log, 'remote-$kind', kind: kind));
  final List<String> log;
  @override
  final FakeSender sender;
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

  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async {
    log.add('getTransceivers');
    return all;
  }
}

class FakeRenderer extends _Fake implements RTCVideoRenderer {
  bool initialized = false, disposed = false;
  Completer<void>? gate;
  @override
  MediaStream? srcObject;
  @override
  Future<void> initialize() async {
    await gate?.future;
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

  @override
  Future<MediaStream> createStream(String label) async {
    final stream = FakeStream(log, label);
    created.add(stream);
    return stream;
  }

  @override
  RTCVideoRenderer createRenderer() {
    final renderer = FakeRenderer()..gate = rendererGate;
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
    );
  }

  final List<String> log = [];
  late final FakePc pc;
  late final FakePlatform platform;
  late final CallMediaController media;

  CallVideoState get state => media.state.value;
  FakeSender get sender => pc.all.last.sender;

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
    test('明文通话：不碰连接，配置和参数与原来相同', () async {
      for (final outgoing in [true, false]) {
        final side = Side(encrypted: false, outgoing: outgoing);
        expect(side.media.connectionOptions, isEmpty);
        expect(side.media.sdpOptions,
            {'offerToReceiveAudio': true, 'offerToReceiveVideo': false});
        await side.media.prepareOffer(side.pc);
        await side.media.prepareAnswer(side.pc);
        side.media.peerAnswered(supportsVideo: true);
        side.media.mediaConnected();
        expect(side.log, isEmpty);
        expect(side.pc.onDataChannel, isNull);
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
      expect(side.state.availability, CallVideoAvailability.unknown);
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
      final side = Side();
      final stream = FakeStream(side.log, 'theirs');
      expect(side.media.handleTrack(event(side, [stream])), isTrue);
      await settle();
      expect(side.media.remoteView.value!.srcObject, stream);
      expect(side.platform.created, isEmpty);

      final bare = Side();
      expect(bare.media.handleTrack(event(bare, [])), isTrue);
      await settle();
      final wrapped = bare.platform.created.single;
      expect(bare.media.remoteView.value!.srcObject, wrapped);
      expect(wrapped.tracks.single.id, 'remote');
    });

    test('明文通话里的视频轨不显示', () async {
      final side = Side(encrypted: false);
      side.media.handleTrack(event(side, [FakeStream(side.log, 's')]));
      await settle();
      expect(side.media.remoteView.value, isNull);
      expect(side.platform.renderers, isEmpty);
    });

    test('准备期间通话结束：渲染器照样释放，不再显示', () async {
      final side = Side();
      side.platform.rendererGate = Completer();
      side.media.handleTrack(event(side, [FakeStream(side.log, 's')]));
      await settle();
      await side.media.dispose();
      side.platform.rendererGate!.complete();
      await settle();
      expect(side.platform.renderers.single.disposed, isTrue);
      expect(side.media.remoteView.value, isNull);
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
