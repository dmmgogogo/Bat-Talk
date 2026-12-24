// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 视频通话方案的探针页（docs/calls-video-desktop-plan.md 第 9.1 节 T0a），不进正式入口。
//
//   flutter run -t lib/dev/webrtc_probe_main.dart
//
// 同一进程里建两条连接互相对接，不经过服务器。启动后自动跑完，日志前缀是 T0A|。
// 摄像头和麦克风：安卓默认使用；其他平台默认不碰，免得弹系统权限框，要用时加
//   --dart-define=PROBE_MEDIA=true
// 不用摄像头时，若原生端注册了 battalk/webrtc_probe 通道（只在本地临时加），用它产生的合成画面。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
// 合成画面的轨由原生端创建，插件没有公开的构造入口
// ignore: implementation_imports
import 'package:flutter_webrtc/src/native/media_stream_track_impl.dart';

import '../services/call_media.dart';
import '../services/call_video_stats.dart';

const _mediaDefine = String.fromEnvironment('PROBE_MEDIA');
final bool _useMedia =
    _mediaDefine.isEmpty ? Platform.isAndroid : _mediaDefine == 'true';
const _native = MethodChannel('battalk/webrtc_probe');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: _ProbePage()));
}

/// 一段采集。[stop] 必须真的停掉采集。
class _Capture {
  _Capture(this.track, this.stop);
  final MediaStreamTrack track;
  final Future<void> Function() stop;
}

class _Peer {
  _Peer(this.name, this.pc);
  final String name;
  final RTCPeerConnection pc;
  final candidates = <RTCIceCandidate>[];
  final received = <String>[];
  RTCDataChannel? channel;
  RTCRtpTransceiver? video;
  MediaStreamTrack? remoteVideo;
  MediaStream? remoteStream;
  bool remoteSet = false;
}

class _Pair {
  _Pair(this.caller, this.callee);
  final _Peer caller;
  final _Peer callee;

  Future<void> close() async {
    for (final peer in [caller, callee]) {
      await peer.channel?.close();
      await peer.pc.close();
      await peer.pc.dispose();
    }
  }
}

class _ProbePage extends StatefulWidget {
  const _ProbePage();

  @override
  State<_ProbePage> createState() => _ProbePageState();
}

class _ProbePageState extends State<_ProbePage> with WidgetsBindingObserver {
  final _lines = <String>[];
  final _callerView = RTCVideoRenderer();
  final _calleeView = RTCVideoRenderer();
  MediaStream? _mic;

  void _log(String line) {
    // ignore: avoid_print
    print('T0A|$line');
    if (mounted) setState(() => _lines.insert(0, line));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_run());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _log('lifecycle ${state.name}');

  Future<bool> _step(String name, Future<bool?> Function() body,
      {int timeout = 90}) async {
    _log('--- $name');
    try {
      final ok = await body().timeout(Duration(seconds: timeout));
      _log('${ok == null ? 'INFO' : ok ? 'PASS' : 'FAIL'} $name');
      return ok ?? true;
    } catch (e) {
      _log('ERROR $name: $e');
      return false;
    }
  }

  Future<void> _run() async {
    _log('START pid=$pid ${Platform.operatingSystem} '
        '${Platform.operatingSystemVersion} media=$_useMedia');
    await const CallMediaPlatform().initialize();
    await _callerView.initialize();
    await _calleeView.initialize();
    await _step('enumerate', _enumerate);
    if (_useMedia) {
      await _step('microphone', () async {
        _mic = await navigator.mediaDevices
            .getUserMedia({'audio': true, 'video': false});
        return true;
      }, timeout: 20);
    }

    // 对照：被叫不改方向
    await _step('A callee keeps default direction', () async {
      final pair = await _connect(calleeSendRecv: false);
      final up = await _cycles(pair.caller, pair.callee, 1);
      final down = await _cycles(pair.callee, pair.caller, 1);
      _log('A result caller->callee=$up callee->caller=$down');
      await pair.close();
      return null;
    });

    // 新旧版本互通时两个方向实际用什么格式，画面都要能动
    for (final (caller, callee) in [
      (true, true),
      (true, false),
      (false, true),
      (false, false),
    ]) {
      await _step('codec caller=${caller ? 'new' : 'old'} '
          'callee=${callee ? 'new' : 'old'}', () async {
        final p = await _connect(
            calleeSendRecv: true, callerVp8: caller, calleeVp8: callee);
        // 没有摄像头也能看出两边各用什么格式发
        for (final peer in [p.caller, p.callee]) {
          _log('codec ${peer.name} sends '
              '${videoStatsOf(await peer.pc.getStats())?['out']?['codec']}');
        }
        // 一次只开一个方向：同一个摄像头不能同时采集两路
        var ok = true;
        for (final (from, to) in [(p.caller, p.callee), (p.callee, p.caller)]) {
          final capture = await _capture();
          await from.video!.sender.replaceTrack(capture.track);
          final moving = await _waitFrames(to.pc);
          ok = ok && moving;
          _log('codec ${from.name}->${to.name} moving=$moving '
              '${videoStatsOf(await to.pc.getStats())?['in']}');
          await from.video!.sender.replaceTrack(null);
          await capture.stop();
        }
        await p.close();
        return ok;
      });
    }

    _Pair? pair;
    final ok = await _step('B trackless negotiate + replaceTrack x3', () async {
      final p = pair = await _connect(calleeSendRecv: true);
      final up = await _cycles(p.caller, p.callee, 3);
      final down = await _cycles(p.callee, p.caller, 3);
      _log('B result caller->callee=$up callee->caller=$down');
      return up && down;
    }, timeout: 150);
    if (!ok) {
      await _step('C positive control: negotiate with track', () async {
        final capture = await _capture();
        final p = await _connect(calleeSendRecv: true, track: capture.track);
        final grew = await _waitFrames(p.callee.pc);
        await capture.stop();
        await p.close();
        return grew;
      });
    }
    final p = pair;
    if (p != null) {
      if (_useMedia) await _step('constraints', () => _constraints(p));
      await _step('maxBitrate', () => _bitrate(p));
      await _step('render', () => _render(p), timeout: 150);
      await p.close();
    }
    // 放在最后：插件在主线程上同步切设备，设备没有响应时整个界面会卡死
    if (Platform.isMacOS) await _step('select audio device', _selectDevices);
    _log('DONE');
  }

  Future<bool?> _enumerate() async {
    final devices = await navigator.mediaDevices.enumerateDevices();
    final counts = <String, int>{};
    for (final d in devices) {
      counts.update(d.kind ?? '?', (n) => n + 1, ifAbsent: () => 1);
    }
    _log('devices $counts');
    try {
      _log('authorization ${await _native.invokeMethod('authorization')}');
    } on MissingPluginException {
      _log('no native probe channel');
    }
    return null;
  }

  Future<bool?> _selectDevices() async {
    // 选麦克风会立刻开始录音，只在允许用媒体时试
    for (final d in await navigator.mediaDevices.enumerateDevices()) {
      if (d.kind == 'videoinput' || (d.kind == 'audioinput' && !_useMedia)) {
        continue;
      }
      _log('select ${d.kind} "${d.label}"');
      final watch = Stopwatch()..start();
      d.kind == 'audiooutput'
          ? await Helper.selectAudioOutput(d.deviceId)
          : await Helper.selectAudioInput(d.deviceId);
      _log('selected in ${watch.elapsedMilliseconds}ms');
    }
    return null;
  }

  Future<_Capture> _capture([Map<String, dynamic>? video]) async {
    if (!_useMedia) {
      final id = await _native.invokeMethod<String>('create');
      return _Capture(MediaStreamTrackNative(id!, id, 'video', true, ''),
          () => _native.invokeMethod('stop', id));
    }
    final stream = await navigator.mediaDevices.getUserMedia({
      'audio': false,
      'video': video ??
          {
            'width': 640,
            'height': 480,
            'frameRate': 24,
            'facingMode': 'user',
          },
    });
    final track = stream.getVideoTracks().first;
    return _Capture(track, () async {
      await track.stop();
      await stream.dispose();
    });
  }

  Future<_Peer> _peer(String name) async {
    final peer = _Peer(
        name,
        await createPeerConnection({
          'iceServers': <Map<String, dynamic>>[],
          'sdpSemantics': 'unified-plan',
          'bundlePolicy': 'max-bundle',
          'rtcpMuxPolicy': 'require',
        }));
    peer.pc.onTrack = (event) {
      _log('$name onTrack ${event.track.kind} streams=${event.streams.length}');
      if (event.track.kind == 'video') {
        peer.remoteVideo = event.track;
        if (event.streams.isNotEmpty) peer.remoteStream = event.streams.first;
      }
    };
    return peer;
  }

  void _listen(_Peer peer, RTCDataChannel channel) {
    peer.channel = channel;
    channel.onMessage = (message) => peer.received.add(message.text);
  }

  Future<_Pair> _connect(
      {required bool calleeSendRecv,
      MediaStreamTrack? track,
      bool callerVp8 = false,
      bool calleeVp8 = false}) async {
    final a = await _peer('caller');
    final b = await _peer('callee');
    void trickle(_Peer from, _Peer to) {
      from.pc.onIceCandidate = (candidate) {
        if (candidate.candidate == null) return;
        to.remoteSet
            ? to.pc.addCandidate(candidate)
            : to.candidates.add(candidate);
      };
    }

    trickle(a, b);
    trickle(b, a);
    b.pc.onDataChannel = (channel) {
      _log('callee onDataChannel ${channel.label}');
      _listen(b, channel);
    };

    Future<void> addAudio(_Peer peer) async {
      final mic = _mic;
      if (mic != null) await peer.pc.addTrack(mic.getAudioTracks().first, mic);
    }

    if (_mic != null) {
      await addAudio(a);
    } else {
      // 不协商声音：Mac 上没有麦克风权限时，启动音频设备会把插件卡住
      await a.pc.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
          init:
              RTCRtpTransceiverInit(direction: TransceiverDirection.Inactive));
    }
    final init =
        RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv);
    a.video = track == null
        ? await a.pc.addTransceiver(
            kind: RTCRtpMediaType.RTCRtpMediaTypeVideo, init: init)
        : await a.pc.addTransceiver(track: track, init: init);
    _listen(
        a,
        await a.pc
            .createDataChannel('bt-ctl', RTCDataChannelInit()..ordered = true));

    final offer = await a.pc.createOffer();
    if (callerVp8) offer.sdp = preferVp8(offer.sdp!);
    await a.pc.setLocalDescription(offer);
    _describe('offer', offer.sdp!);

    Future<void> remote(_Peer peer, RTCSessionDescription sdp) async {
      await peer.pc.setRemoteDescription(sdp);
      peer.remoteSet = true;
      for (final candidate in peer.candidates) {
        await peer.pc.addCandidate(candidate);
      }
    }

    await remote(
        b,
        calleeVp8
            ? RTCSessionDescription(preferVp8(offer.sdp!), offer.type)
            : offer);
    for (final t in await b.pc.getTransceivers()) {
      if (t.receiver.track?.kind == 'video') b.video = t;
    }
    _log('callee video direction before=${await b.video!.getDirection()}');
    if (calleeSendRecv) {
      await b.video!.setDirection(TransceiverDirection.SendRecv);
      _log('callee video direction after=${await b.video!.getDirection()}');
    }
    await addAudio(b);
    final answer = await b.pc.createAnswer();
    await b.pc.setLocalDescription(answer);
    _describe('answer', answer.sdp!);
    await remote(a, answer);
    _log('fingerprints offer==answer: '
        '${_fingerprints(offer.sdp!).first == _fingerprints(answer.sdp!).first}'
        '（两条连接各自的证书，预期不同）');

    await _until(
        () =>
            a.pc.connectionState ==
                RTCPeerConnectionState.RTCPeerConnectionStateConnected &&
            b.pc.connectionState ==
                RTCPeerConnectionState.RTCPeerConnectionStateConnected,
        15,
        'connected');
    await _until(
        () =>
            a.channel?.state == RTCDataChannelState.RTCDataChannelOpen &&
            b.channel?.state == RTCDataChannelState.RTCDataChannelOpen,
        10,
        'bt-ctl open');
    for (var n = 1; n <= 3; n++) {
      await a.channel!
          .send(RTCDataChannelMessage('{"t":"cam","on":true,"n":$n}'));
      await b.channel!
          .send(RTCDataChannelMessage('{"t":"cam","on":false,"n":$n}'));
    }
    await _until(() => a.received.length == 3 && b.received.length == 3, 5,
        'bt-ctl echo');
    _log('bt-ctl caller got ${a.received} callee got ${b.received}');
    for (final peer in [a, b]) {
      // 安卓插件里 addTransceiver 返回的对象会被之后的 getTransceivers 释放，要重新取
      final fresh = (await peer.pc.getTransceivers())
          .firstWhere((t) => t.receiver.track?.kind == 'video');
      _log(
          '${peer.name} video currentDirection=${await fresh.getCurrentDirection()}');
      final local = (await peer.pc.getLocalDescription())!.sdp!;
      _log('${peer.name} local SDP with candidates '
          '${utf8.encode(local).length} bytes');
    }
    return _Pair(a, b);
  }

  Future<void> _until(bool Function() test, int seconds, String what) async {
    final watch = Stopwatch()..start();
    while (!test()) {
      if (watch.elapsed.inSeconds >= seconds) {
        throw '$what: timeout ${seconds}s';
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    _log('$what after ${watch.elapsedMilliseconds}ms');
  }

  List<String> _fingerprints(String sdp) => const LineSplitter()
      .convert(sdp)
      .where((l) => l.startsWith('a=fingerprint:'))
      .toList();

  void _describe(String name, String sdp) {
    final lines = const LineSplitter().convert(sdp);
    final sections = <String>[];
    final mids = <String>[];
    String? media, mid, direction;
    void flush() {
      if (media != null) sections.add('$media mid=$mid $direction');
    }

    for (final line in lines) {
      if (line.startsWith('m=')) {
        flush();
        media = line.split(' ').take(2).join(' ');
        mid = direction = null;
      } else if (line.startsWith('a=mid:')) {
        mids.add(mid = line.substring(6));
      } else if (const {'a=sendrecv', 'a=sendonly', 'a=recvonly', 'a=inactive'}
          .contains(line)) {
        direction = line;
      }
    }
    flush();
    final prints = _fingerprints(sdp);
    final groups = lines.where((l) => l.startsWith('a=group:BUNDLE')).toList();
    final covers = groups.length == 1 &&
        groups.first.split(' ').skip(1).toSet().containsAll(mids);
    _log('$name ${utf8.encode(sdp).length} bytes sections=$sections');
    final video = lines.where((l) => l.startsWith('m=video')).join();
    final order = [
      for (final pt in video.split(' ').skip(3))
        for (final l in lines)
          if (l.startsWith('a=rtpmap:$pt ')) l.split(' ').last.split('/').first
    ];
    _log('$name video codecs=$order');
    _log(
        '$name fingerprints=${prints.length} distinct=${prints.toSet().length} '
        'groups=$groups coversAll=$covers');
  }

  Future<Map<dynamic, dynamic>> _rtp(RTCPeerConnection pc, String type) async {
    for (final report in await pc.getStats()) {
      if (report.type == type &&
          (report.values['kind'] ?? report.values['mediaType']) == 'video') {
        return report.values;
      }
    }
    return const {};
  }

  Future<num> _decoded(RTCPeerConnection pc) async =>
      (await _rtp(pc, 'inbound-rtp'))['framesDecoded'] as num? ?? 0;

  /// 10 秒内解码帧数至少再涨 20 帧才算出画面。
  Future<bool> _waitFrames(RTCPeerConnection pc) async {
    final start = await _decoded(pc);
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (await _decoded(pc) - start >= 20) return true;
    }
    return false;
  }

  Future<bool> _cycles(_Peer from, _Peer to, int rounds) async {
    var ok = true;
    for (var i = 1; i <= rounds; i++) {
      final before = await _decoded(to.pc);
      final capture = await _capture();
      await from.video!.sender.replaceTrack(capture.track);
      final grew = await _waitFrames(to.pc);
      final on = await _decoded(to.pc);
      await from.video!.sender.replaceTrack(null);
      await capture.stop();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final off = await _decoded(to.pc);
      await Future<void>.delayed(const Duration(seconds: 2));
      final later = await _decoded(to.pc);
      final stopped = later == off;
      _log('${from.name}->${to.name} round $i framesDecoded '
          '$before -> $on, after null $off -> $later '
          'grew=$grew stopped=$stopped');
      ok = ok && grew && stopped;
    }
    return ok;
  }

  Future<bool?> _constraints(_Pair p) async {
    const size = {'width': 640, 'height': 480, 'frameRate': 24};
    final variants = <String, Map<String, dynamic>>{
      'plain user': {...size, 'facingMode': 'user'},
      'plain environment': {...size, 'facingMode': 'environment'},
      'mandatory': {
        'mandatory': {'minWidth': 640, 'minHeight': 480, 'minFrameRate': 24},
        'facingMode': 'user',
      },
      'mandatory string': {
        'mandatory': {
          'minWidth': '640',
          'minHeight': '480',
          'minFrameRate': '24'
        },
        'facingMode': 'user',
      },
      'ideal': {
        for (final e in size.entries) e.key: {'ideal': e.value},
        'facingMode': 'user',
      },
    };
    for (final entry in variants.entries) {
      try {
        final capture = await _capture(entry.value);
        await p.caller.video!.sender.replaceTrack(capture.track);
        await Future<void>.delayed(const Duration(seconds: 5));
        final source = await _rtp(p.caller.pc, 'media-source');
        final inbound = await _rtp(p.callee.pc, 'inbound-rtp');
        _log('capture "${entry.key}" settings=${capture.track.getSettings()} '
            'source=${source['width']}x${source['height']}'
            '@${source['framesPerSecond']} '
            'received=${inbound['frameWidth']}x${inbound['frameHeight']}'
            '@${inbound['framesPerSecond']}');
        await p.caller.video!.sender.replaceTrack(null);
        await capture.stop();
      } catch (e) {
        _log('capture "${entry.key}" failed: $e');
      }
    }
    return null;
  }

  Future<bool?> _bitrate(_Pair p) async {
    final capture = await _capture();
    await p.caller.video!.sender.replaceTrack(capture.track);
    for (final limit in [null, 50000, 800000]) {
      if (limit != null) {
        final sender = (await p.caller.pc.getSenders())
            .firstWhere((s) => s.senderId == p.caller.video!.sender.senderId);
        final parameters = sender.parameters;
        for (final e in parameters.encodings ?? <RTCRtpEncoding>[]) {
          e.maxBitrate = limit;
        }
        final result = await sender.setParameters(parameters);
        // 重新取一次，读到的是原生端的值
        final again = (await p.caller.pc.getSenders())
            .firstWhere((s) => s.senderId == sender.senderId);
        _log('setParameters($limit) -> $result, native maxBitrate='
            '${again.parameters.encodings?.map((e) => e.maxBitrate).toList()}');
      }
      await Future<void>.delayed(const Duration(seconds: 8));
      final before = await _rtp(p.caller.pc, 'outbound-rtp');
      final watch = Stopwatch()..start();
      await Future<void>.delayed(const Duration(seconds: 5));
      final after = await _rtp(p.caller.pc, 'outbound-rtp');
      final bits =
          ((after['bytesSent'] as num) - (before['bytesSent'] as num)) * 8;
      _log('limit=$limit sent=${bits * 1000 ~/ watch.elapsedMilliseconds}bps '
          'target=${after['targetBitrate']} '
          '${after['frameWidth']}x${after['frameHeight']}'
          '@${after['framesPerSecond']} '
          'limitedBy=${after['qualityLimitationReason']} '
          'encoder=${after['encoderImplementation']}');
    }
    await p.caller.video!.sender.replaceTrack(null);
    await capture.stop();
    return null;
  }

  Future<bool?> _render(_Pair p) async {
    final capture = await _capture();
    await p.caller.video!.sender.replaceTrack(capture.track);
    await p.callee.video!.sender.replaceTrack(capture.track);
    final views = {p.caller: _callerView, p.callee: _calleeView};
    for (final MapEntry(key: peer, value: view) in views.entries) {
      // 收发器没有关联流时 onTrack 不带流，渲染器又只收流，要自己包一个
      var stream = peer.remoteStream;
      if (stream == null) {
        stream = await createLocalMediaStream('probe-${peer.name}');
        await stream.addTrack(peer.remoteVideo!);
      }
      view.srcObject = stream;
    }
    setState(() {});
    _log('BACKGROUND_NOW');
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(seconds: 2));
      _log(
          'render t=${(i + 1) * 2}s decoded caller=${await _decoded(p.caller.pc)} '
          'callee=${await _decoded(p.callee.pc)} '
          'view=${_callerView.videoWidth}x${_callerView.videoHeight} '
          '${_calleeView.videoWidth}x${_calleeView.videoHeight}');
    }
    await p.caller.video!.sender.replaceTrack(null);
    await p.callee.video!.sender.replaceTrack(null);
    await capture.stop();
    for (final view in views.values) {
      view.srcObject = null;
      await view.dispose();
    }
    for (var i = 0; i < 5; i++) {
      final view = RTCVideoRenderer();
      await view.initialize();
      await view.dispose();
    }
    _log('renderers disposed');
    return null;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          child: Column(children: [
            SizedBox(
              height: 200,
              child: Row(children: [
                for (final view in [_callerView, _calleeView])
                  Expanded(
                      child: view.textureId == null
                          ? const SizedBox()
                          : RTCVideoView(view)),
              ]),
            ),
            Expanded(
              child: ListView(children: [
                for (final line in _lines)
                  Text(line, style: const TextStyle(fontSize: 10)),
              ]),
            ),
          ]),
        ),
      );
}
