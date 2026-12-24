// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 一通电话的视频部分：连接配置、视频收发器、控制通道、换轨、摄像头和 Mac 的设备选择
/// （docs/calls-video-desktop-plan.md 3.2、3.4、3.7、5.3、6）。
///
/// 语音仍由 `CallService` 负责。每通电话新建一个 [CallMediaController]，明文通话也建，
/// 这时所有方法都不碰连接，SDP 与没有视频的版本相同。`CallService` 的接法：
///
/// 0. 先拿到麦克风再协商。Mac 上麦克风权限未决定时就设置 offer、answer，原生调用会卡
///    90 秒以上（方案 9.1.1 第 4 条）。取麦克风用 [acquireMedia]，超时后才到的流它会
///    停掉；失败或超时就结束这通，不能带着空麦克风往下走。
/// 1. 建连接时把 [CallMediaController.connectionOptions] 并进配置。
/// 2. 主叫：挂上麦克风 → [CallMediaController.prepareOffer] → `createOffer`。
///    被叫：`setRemoteDescription` → [CallMediaController.prepareAnswer] →
///    `createAnswer`，answer 的 `video` 填 [CallMediaController.canSendVideo]。
///    `createOffer`、`createAnswer` 的参数都用 [CallMediaController.sdpOptions]。
/// 3. `pc.onTrack` 先交给 [CallMediaController.handleTrack]。
/// 4. 主叫接受 answer 之后、`setRemoteDescription` 之前调
///    [CallMediaController.peerAnswered]。
/// 5. 媒体连通时调 [CallMediaController.mediaConnected]。
/// 6. 开关摄像头都走 [CallMediaController.setCameraEnabled]。主叫拨视频时在建连接之前
///    调一次，只在本机预览，控制通道打开后自动发给对方；失败就调
///    [CallMediaController.downgradeToVoice] 再照常拨打。进后台、关窗口时关掉即可。
///    等控制通道超时会自动关掉预览，之后要用户重新点；按钮置灰时「关闭」仍要可用。
/// 7. 通话结束调 [CallMediaController.dispose]，要在关闭连接之前。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:logger/logger.dart';

import '../platform/desktop_caps.dart';
import '../utils/debug_log_buffer.dart';
import 'desktop_bridge.dart';
import 'call_control.dart';

/// 视频发送码率上限（bps）。
const int kMaxVideoBitrate = 800000;

/// 清理时单个原生调用最多等多久。插件有的调用在出错时不返回，不能因此停不掉摄像头。
const Duration kCallMediaCleanupTimeout = Duration(seconds: 2);

/// 取麦克风、摄像头最多等多久，包括用户在权限框上犹豫的时间。
const Duration kMediaAcquireTimeout = Duration(seconds: 30);

/// 取麦克风或摄像头，超过 [timeout] 抛 [TimeoutException]。
///
/// 原生端取消不了，超时之后可能仍会打开设备，这时到的流当场停止并释放。
Future<MediaStream> acquireMedia(Future<MediaStream> Function() open,
    {Duration timeout = kMediaAcquireTimeout}) {
  final opening = open();
  return opening.timeout(timeout, onTimeout: () {
    unawaited(opening.then((late) async {
      for (final track in [...late.getTracks()]) {
        try {
          await track.stop();
        } catch (_) {
          // 其余的照样停
        }
      }
      await late.dispose();
    }).catchError((Object _) {}));
    throw TimeoutException('打开麦克风或摄像头超时', timeout);
  });
}

/// 翻转摄像头最多等多久。iOS 上插件找不到采集器时不返回。
const Duration kSwitchCameraTimeout = Duration(seconds: 5);

/// 对方画面准备失败后隔多久再试、一共试几次。
const Duration kRemoteViewRetryDelay = Duration(seconds: 1);
const int kMaxRemoteViewAttempts = 3;

/// 挂断后摄像头还没停下来，隔多久再试一次。
const Duration kCameraStopRetryDelay = Duration(seconds: 5);

/// 用到的 flutter_webrtc 全局函数，测试里换掉。
class CallMediaPlatform {
  const CallMediaPlatform();

  bool get isDesktop => DesktopCaps.isDesktop;

  /// 安卓上 VP8 用软件编解码，不碰厂商的硬件编解码，原因见 [preferVp8]。插件只认第一次
  /// 初始化，要在用到视频库的任何功能之前调用；之后再调没有作用。
  Future<void> initialize() async {
    if (!Platform.isAndroid) return;
    // VP9 是插件原来的默认值
    await WebRTC.initialize(options: {
      'forceSWCodecList': ['VP8', 'VP9'],
    });
  }

  Future<MediaStream> getUserMedia(Map<String, dynamic> constraints) =>
      navigator.mediaDevices.getUserMedia(constraints);

  /// 麦克风权限还没决定，马上会弹系统窗口。只有电脑上查，查不到算不是。
  Future<bool> microphoneUndetermined() async =>
      isDesktop && await DesktopBridge.microphoneUndetermined();

  /// 翻转前后摄像头，返回翻转后是不是前置。
  Future<bool> switchCamera(MediaStreamTrack track) =>
      Helper.switchCamera(track);

  /// 切换外放。iOS 插件切换时会直接往事件通道发通知，还没有人监听过就闪退
  /// （flutter_webrtc 0.12.11 enableSpeakerphone），取一次 mediaDevices 会先开始监听。
  /// 拿到麦克风之前就能点扬声器，不能指望 getUserMedia 先取过。
  Future<void> setSpeakerphoneOn(bool on) async {
    navigator.mediaDevices;
    await Helper.setSpeakerphoneOn(on);
  }

  Future<List<MediaDeviceInfo>> enumerateDevices() =>
      navigator.mediaDevices.enumerateDevices();

  Future<void> selectAudioInput(String deviceId) =>
      Helper.selectAudioInput(deviceId);

  Future<void> selectAudioOutput(String deviceId) =>
      Helper.selectAudioOutput(deviceId);

  /// 监听设备插拔，返回取消函数。插件只有一个全局回调，取消时还原成原来的。
  void Function() listenDeviceChanges(void Function() onChange) {
    final devices = navigator.mediaDevices;
    final previous = devices.ondevicechange;
    void handler(dynamic _) => onChange();
    devices.ondevicechange = handler;
    return () {
      if (devices.ondevicechange == handler) devices.ondevicechange = previous;
    };
  }

  Future<MediaStream> createStream(String label) =>
      createLocalMediaStream(label);

  RTCVideoRenderer createRenderer() => RTCVideoRenderer();
}

/// 把 SDP 里视频的 VP8（和它的重传格式）排到最前，双方就会优先用它；其余格式按原来的
/// 顺序留在后面，对方只会 H264 时照样能通。没有视频段或没有 VP8 时原样返回。
///
/// H264 在安卓上走厂商的硬件解码，有的机型解出第一帧之后就一直停在那张画面。
///
/// 主叫改自己的 offer（加密和 setLocalDescription 之前），被叫改收到的 offer（只在
/// setRemoteDescription 时），answer 会跟着 offer 的顺序。不用插件的 setCodecPreferences：
/// 协商之前收发器还没有编号，iOS、Mac 上会设到声音的收发器上，也不报错
/// （flutter_webrtc 0.12.11 transceiverToMap）。
String preferVp8(String sdp) {
  final lines = sdp.split('\n');
  final start = lines.indexWhere((l) => l.startsWith('m=video '));
  if (start < 0) return sdp;
  var end = lines.indexWhere((l) => l.startsWith('m='), start + 1);
  if (end < 0) end = lines.length;
  // m=video 端口 协议 格式…
  final parts = lines[start].trimRight().split(' ');
  final formats = parts.skip(3).toList();
  final vp8 = <String>{}, retransmits = <String, String>{};
  // 内容由对方决定，只扫一遍
  for (final line in lines.getRange(start + 1, end)) {
    if (_rtpmapVp8.firstMatch(line)?.group(1) case final format?) {
      vp8.add(format);
    } else if (_fmtpApt.firstMatch(line) case final match?) {
      retransmits[match.group(1)!] = match.group(2)!;
    }
  }
  bool first(String format) =>
      vp8.contains(format) || vp8.contains(retransmits[format]);
  if (!formats.any(vp8.contains)) return sdp;
  final tail = lines[start].endsWith('\r') ? '\r' : '';
  lines[start] = [
        ...parts.take(3),
        ...formats.where(first),
        ...formats.where((f) => !first(f)),
      ].join(' ') +
      tail;
  return lines.join('\n');
}

final _rtpmapVp8 = RegExp(r'^a=rtpmap:(\d+) VP8/', caseSensitive: false);
final _fmtpApt = RegExp(r'^a=fmtp:(\d+) apt=(\d+)');

/// 开摄像头的结果。
enum CallCameraResult {
  /// 已打开。主叫在接通之前表示正在本机预览。
  ok,

  /// 打开途中又被关掉，或通话已结束。
  cancelled,

  /// 这通电话现在不能开视频，原因看 [CallVideoState.availability]。
  unavailable,

  /// 没有摄像头权限。
  permissionDenied,

  /// 没有摄像头，或摄像头打不开。
  failed,
}

/// Mac 上的设备列表和用户选中的设备。没选过的为 null，用系统默认。
class CallDevices {
  final List<MediaDeviceInfo> microphones, speakers, cameras;
  final String? microphoneId, speakerId, cameraId;

  const CallDevices({
    this.microphones = const [],
    this.speakers = const [],
    this.cameras = const [],
    this.microphoneId,
    this.speakerId,
    this.cameraId,
  });

  CallDevices _select({
    String? Function()? microphoneId,
    String? Function()? speakerId,
    String? Function()? cameraId,
  }) =>
      CallDevices(
        microphones: microphones,
        speakers: speakers,
        cameras: cameras,
        microphoneId: microphoneId == null ? this.microphoneId : microphoneId(),
        speakerId: speakerId == null ? this.speakerId : speakerId(),
        cameraId: cameraId == null ? this.cameraId : cameraId(),
      );
}

/// 采集参数：640×480、24 帧。指定了设备就按设备，否则按前后摄像头。
///
/// 必须写成纯数字：0.12.11 的安卓不认 `ideal`，会变成 1280×720、30 帧（方案 6.2）。
@visibleForTesting
Map<String, dynamic> cameraConstraints(
        {CallCameraFacing? facing, String? deviceId}) =>
    {
      'audio': false,
      'video': {
        if (deviceId != null)
          'deviceId': deviceId
        else if (facing != null)
          'facingMode':
              facing == CallCameraFacing.front ? 'user' : 'environment',
        'width': 640,
        'height': 480,
        'frameRate': 24,
      },
    };

class CallMediaController {
  CallMediaController({
    required this.encrypted,
    required this.isOutgoing,
    CallMedia intent = CallMedia.voice,
    CallMediaPlatform platform = const CallMediaPlatform(),
    CallControlReceiver? receiver,
    this.onDiagnostic,
    String? microphoneId,
    String? speakerId,
    List<MediaStreamTrack>? unstoppedCameras,
  })  : _platform = platform,
        _devices = ValueNotifier(
            CallDevices(microphoneId: microphoneId, speakerId: speakerId)),
        _unstopped = unstoppedCameras ?? [],
        _receiver = receiver ?? CallControlReceiver(),
        _state = ValueNotifier(CallVideoState.start(
          encrypted: encrypted,
          isOutgoing: isOutgoing,
          intent: intent,
        )) {
    // 每通电话最先建的就是它。原生调用按顺序执行，后面的不用等
    unawaited(_quietly('初始化视频库', _platform.initialize));
  }

  /// 密文信令的通话才有视频。
  final bool encrypted;
  final bool isOutgoing;

  /// 写诊断：事件名和附加内容。`CallService` 接到 `CallDiagnosticsService`。
  final void Function(String event, Map<String, dynamic> payload)? onDiagnostic;

  final CallMediaPlatform _platform;
  final Logger _logger = createLogger();
  final CallControlSender _sender = CallControlSender();
  final CallControlReceiver _receiver;

  final ValueNotifier<CallVideoState> _state;
  final ValueNotifier<RTCVideoRenderer?> _remoteView = ValueNotifier(null);
  final ValueNotifier<RTCVideoRenderer?> _localView = ValueNotifier(null);

  /// 声音设备的选择在原生端一直有效，所以上一通选过的要带进来，菜单才和实际一致。
  final ValueNotifier<CallDevices> _devices;

  /// 正在采集的摄像头。不为空就是摄像头开着。
  MediaStream? _capture;
  RTCVideoRenderer? _localRenderer;

  /// 每次开、关加一。异步步骤回来后编号变了，说明用户已经改了主意。
  int _cameraRequest = 0;

  /// 打开、翻转、换设备依次执行。关闭不排队，马上执行，后面的操作等它做完。
  Future<void> _cameraQueue = Future.value();
  Future<CallCameraResult>? _opening;
  void Function()? _stopWatchingDevices;
  int _deviceRefresh = 0;

  /// 只留发送端的标识，用时经 [_currentSender] 重新取：安卓插件会在下一次取列表时
  /// 释放旧的收发器对象，再用就报已释放。
  RTCPeerConnection? _pc;
  String? _videoSenderId;
  RTCDataChannel? _channel;
  Timer? _openTimer;
  bool _mediaConnected = false;
  bool _trackAttached = false;
  bool _disposed = false;

  /// 收到的视频轨不带流时自己包的那个。
  MediaStream? _wrappedRemoteStream;
  RTCTrackEvent? _remoteEvent;
  MediaStream? _remoteStream;
  /// 安卓插件每次取收发器（`getTransceivers`、`setDirection`）都会释放之前取到的轨道，
  /// 已经包进流里的就再也不出画面。被叫在 `setRemoteDescription` 途中就会收到对方的轨，
  /// 要等 [prepareAnswer] 做完才能用。
  bool _transceiversSettled = false;
  bool _preparingRemote = false;
  int _remoteAttempts = 0;
  Timer? _remoteRetryTimer;

  /// 没能确认停下的摄像头轨。下次开摄像头前、挂断时、挂断后 [kCameraStopRetryDelay]
  /// 各再停一次。由 `CallService` 传入同一个列表，下一通也能接着停。
  final List<MediaStreamTrack> _unstopped;

  /// 视频状态。[dispose] 之后变成 [CallVideoState.none]，要写通话记录的先取。
  ValueListenable<CallVideoState> get state => _state;

  /// 对方画面，收到视频轨之后才有。要不要显示看 [CallVideoState.remoteCamera]。
  ValueListenable<RTCVideoRenderer?> get remoteView => _remoteView;

  /// 本机画面，只在采集期间有。
  ValueListenable<RTCVideoRenderer?> get localView => _localView;

  /// Mac 的设备菜单，[watchDevices] 之后才有内容。
  ValueListenable<CallDevices> get devices => _devices;

  // ============= 协商 =============
  //
  // 「怎么协商视频」只在这一节。0.12.11 上不带轨的发送端之后换轨不可用的话，
  // 退回「拨打时定类型」：在 prepareOffer、prepareAnswer 里直接带轨，其余不变。

  /// 并进连接配置的选项。明文通话为空，SDP 不变。
  Map<String, dynamic> get connectionOptions => encrypted
      ? const {'bundlePolicy': 'max-bundle', 'rtcpMuxPolicy': 'require'}
      : const {};

  /// `createOffer`、`createAnswer` 的参数。
  ///
  /// 密文通话由收发器的方向决定收发，不能再写 `offerToReceiveVideo: false`，
  /// 它的意思是去掉视频的接收方向。明文通话与原来相同。
  Map<String, dynamic> get sdpOptions => encrypted
      ? const {}
      : const {'offerToReceiveAudio': true, 'offerToReceiveVideo': false};

  /// 主叫在挂上麦克风之后、`createOffer` 之前调用：加一个不带轨的视频收发器和控制通道。
  Future<void> prepareOffer(RTCPeerConnection pc) async {
    if (_disposed) return;
    // 通道只由主叫建，对方建的一律不要；明文通话没有通道
    pc.onDataChannel = _refuseChannel;
    if (!encrypted) return;
    final transceiver = await pc.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv),
    );
    if (_disposed) return;
    _setSender(pc, transceiver.sender);
    _settleTransceivers();
    final channel = await pc.createDataChannel(
        kCallControlLabel, RTCDataChannelInit()..ordered = true);
    if (_disposed) return _refuseChannel(channel);
    _bindChannel(channel);
  }

  /// 被叫在 `setRemoteDescription` 之后、`createAnswer` 之前调用：把对方建出来的视频
  /// 收发器改成可收可发（不挂轨），并等对方的控制通道。
  ///
  /// offer 里没有视频段（对方版本不支持视频）时什么都不改，之后也不接受控制通道。
  ///
  /// 明文通话只有声音：offer 是服务器能改的，里面多出来的媒体段一律不收不发。
  Future<void> prepareAnswer(RTCPeerConnection pc) async {
    try {
      await _prepareAnswer(pc);
    } finally {
      _settleTransceivers();
    }
  }

  Future<void> _prepareAnswer(RTCPeerConnection pc) async {
    if (_disposed) return;
    if (!encrypted) {
      pc.onDataChannel = _refuseChannel;
      for (final transceiver in await pc.getTransceivers()) {
        if (transceiver.receiver.track?.kind == 'audio') continue;
        await transceiver.setDirection(TransceiverDirection.Inactive);
      }
      return;
    }
    pc.onDataChannel = (channel) {
      if (_disposed ||
          !canSendVideo ||
          _channel != null ||
          channel.label != kCallControlLabel) {
        _refuseChannel(channel);
      } else {
        _bindChannel(channel);
      }
    };
    for (final transceiver in await pc.getTransceivers()) {
      if (transceiver.receiver.track?.kind != 'video') continue;
      await transceiver.setDirection(TransceiverDirection.SendRecv);
      if (!_disposed) _setSender(pc, transceiver.sender);
      return;
    }
    if (!_disposed) _update(_state.value.videoNotOffered());
  }

  /// 之后不再取收发器，可以用对方的轨了，见 [_transceiversSettled]。
  void _settleTransceivers() {
    _transceiversSettled = true;
    unawaited(_prepareRemote());
  }

  /// 本机这通电话能不能发视频。被叫用它填 answer 的 `video`。
  bool get canSendVideo => _videoSenderId != null;

  void _setSender(RTCPeerConnection pc, RTCRtpSender sender) {
    _pc = pc;
    _videoSenderId = sender.senderId;
  }

  Future<RTCRtpSender> _currentSender() async {
    final id = _videoSenderId;
    final senders = await _pc?.getSenders() ?? const <RTCRtpSender>[];
    return senders.firstWhere((s) => s.senderId == id,
        orElse: () => throw StateError('找不到视频发送端'));
  }

  // ============= 通话进展 =============

  /// 主叫收到 answer。[supportsVideo] 为假时本通电话不会再有视频。
  void peerAnswered({required bool supportsVideo}) {
    if (_disposed) return;
    _update(_state.value.peerAnswered(supportsVideo: supportsVideo));
    if (supportsVideo) {
      _sendPreview();
    } else {
      unawaited(_closeCamera());
    }
  }

  /// 摄像头被拒或没有摄像头时，这通改拨语音。要在 `createOffer` 之前。
  void downgradeToVoice() {
    if (_disposed) return;
    _update(_state.value.downgradedToVoice());
    unawaited(_closeCamera());
  }

  /// 媒体连通，从这里开始等控制通道。可以重复调用，只有第一次算。
  void mediaConnected() {
    if (!encrypted || _disposed || _mediaConnected) return;
    _mediaConnected = true;
    _openTimer = Timer(kCallControlOpenTimeout, _onOpenTimeout);
  }

  /// 等不到控制通道。预览也关掉：通道之后打开时，没有用户新的操作不能自动开始发送。
  void _onOpenTimeout() {
    _update(_state.value.channelOpenTimedOut());
    if (_state.value.availability != CallVideoAvailability.available &&
        _state.value.localCamera == CallCameraState.starting) {
      unawaited(_closeCamera());
    }
  }

  /// 主叫接通前只在本机预览，可用了才发给对方。用户已经关掉、或等控制通道超时而
  /// 关掉的，这里什么都不做。
  void _sendPreview() {
    if (_state.value.availability != CallVideoAvailability.available ||
        _state.value.localCamera != CallCameraState.starting) {
      return;
    }
    final request = _cameraRequest;
    unawaited(_serial(() => _sendCapture(request)));
  }

  /// 收到对方的轨。视频轨由这里处理并返回 true，音频返回 false。
  bool handleTrack(RTCTrackEvent event) {
    if (event.track.kind != 'video') return false;
    if (!encrypted || _disposed || _remoteEvent != null) return true;
    _remoteEvent = event;
    unawaited(_prepareRemote());
    return true;
  }

  /// 准备对方画面的渲染器。失败就隔一会儿再试，次数用完后等对方下次开摄像头。
  Future<void> _prepareRemote() async {
    final event = _remoteEvent;
    if (event == null || _disposed || _preparingRemote) return;
    if (_remoteView.value != null || !_transceiversSettled) return;
    _preparingRemote = true;
    _remoteRetryTimer?.cancel();
    try {
      await _createRemoteView(event);
      _remoteAttempts = 0;
    } catch (e) {
      _logger.w('[Call] 显示对方画面失败: $e');
      if (!_disposed && ++_remoteAttempts < kMaxRemoteViewAttempts) {
        _remoteRetryTimer =
            Timer(kRemoteViewRetryDelay, () => unawaited(_prepareRemote()));
      }
    } finally {
      _preparingRemote = false;
    }
  }

  Future<void> _createRemoteView(RTCTrackEvent event) async {
    var stream = _remoteStream;
    if (stream == null) {
      if (event.streams.isNotEmpty) {
        stream = event.streams.first;
      } else {
        // 对方的收发器没有关联流时事件里不带流，渲染器又只收流，要自己包一个
        final wrapped = await _platform.createStream('call-remote-video');
        try {
          if (!_disposed) await wrapped.addTrack(event.track);
        } catch (_) {
          await _quietly('释放远端流', wrapped.dispose);
          rethrow;
        }
        if (_disposed) {
          await _quietly('释放远端流', wrapped.dispose);
          return;
        }
        _wrappedRemoteStream = wrapped;
        stream = wrapped;
      }
      _remoteStream = stream;
    }
    final renderer = _platform.createRenderer();
    try {
      await renderer.initialize();
    } catch (_) {
      await _quietly('释放对方画面', renderer.dispose);
      rethrow;
    }
    if (_disposed) return renderer.dispose();
    if (_state.value.remoteCamera) renderer.srcObject = stream;
    _remoteView.value = renderer;
  }

  /// 状态只从这里改。对方摄像头关着时清掉渲染源，再开时不会先闪出旧画面。
  void _update(CallVideoState next) {
    final before = _state.value.remoteCamera;
    if (next.remoteCamera != before) {
      final renderer = _remoteView.value;
      if (renderer != null) {
        renderer.srcObject = next.remoteCamera ? _remoteStream : null;
      } else if (next.remoteCamera) {
        _remoteAttempts = 0;
        unawaited(_prepareRemote());
      }
    }
    _state.value = next;
  }

  // ============= 控制通道 =============

  void _refuseChannel(RTCDataChannel channel) {
    _logger.w('[Call] 关闭不认识的数据通道');
    unawaited(_quietly('关闭数据通道', channel.close));
  }

  void _bindChannel(RTCDataChannel channel) {
    _channel = channel;
    channel.onDataChannelState =
        (state) => _channelStateChanged(channel, state);
    channel.onMessage = (message) {
      if (_disposed || _channel != channel || message.isBinary) return;
      final on = _receiver.receive(message.text);
      if (on != null) _update(_state.value.remoteCameraChanged(on));
    };
    // 被叫拿到的通道一开始就是打开的，不会再有状态事件
    final state = channel.state;
    if (state != null) _channelStateChanged(channel, state);
  }

  void _channelStateChanged(RTCDataChannel channel, RTCDataChannelState state) {
    if (_disposed || _channel != channel) return;
    switch (state) {
      case RTCDataChannelState.RTCDataChannelOpen:
        _update(_state.value.channelOpened());
        _sendPreview();
      case RTCDataChannelState.RTCDataChannelClosing ||
            RTCDataChannelState.RTCDataChannelClosed:
        _update(_state.value.channelClosed());
        // 没法告诉对方摄像头关了，就不能再继续发
        unawaited(_closeCamera());
      case RTCDataChannelState.RTCDataChannelConnecting:
        break;
    }
  }

  Future<void> _sendCamera({required bool on}) async =>
      _channel?.send(RTCDataChannelMessage(_sender.camera(on: on)));

  // ============= 换轨 =============

  /// 把摄像头轨挂到发送端并告诉对方。只有 [CallVideoAvailability.available] 才挂：
  /// 对方没有声明支持，或控制通道没打开时，摄像头画面不能发出去。
  /// 返回是否挂上。[isCurrent] 在挂上之后再问一次，已经不要了就不告诉对方。
  @visibleForTesting
  Future<bool> attachTrack(MediaStreamTrack track,
      {bool Function()? isCurrent}) async {
    bool allowed() =>
        !_disposed &&
        canSendVideo &&
        _state.value.availability == CallVideoAvailability.available &&
        (isCurrent?.call() ?? true);
    if (!allowed()) return false;
    final sender = await _currentSender();
    // 取发送端期间可能已经关掉或断开。从这里到 replaceTrack 之间不能有 await
    if (!allowed()) return false;
    // 先记下：换轨途中失败或被取消，也要去卸
    _trackAttached = true;
    await sender.replaceTrack(track);
    await _quietly('设置视频码率', _limitBitrate);
    if (!allowed()) return false;
    await _sendCamera(on: true);
    return true;
  }

  /// 先告诉对方摄像头关了，再把轨从发送端卸下。没挂过就什么都不做，出错也不抛。
  @visibleForTesting
  Future<void> detachTrack() async {
    if (!_trackAttached) return;
    _trackAttached = false;
    await _quietly('通知摄像头关闭', () => _sendCamera(on: false));
    await _quietly(
        '卸下摄像头', () async => (await _currentSender()).replaceTrack(null));
  }

  /// 参数要接通后重新取，协商前拿到的那份是旧的。
  Future<void> _limitBitrate() async {
    final sender = await _currentSender();
    final parameters = sender.parameters;
    final encodings = parameters.encodings ?? const <RTCRtpEncoding>[];
    for (final encoding in encodings) {
      encoding.maxBitrate = kMaxVideoBitrate;
    }
    if (encodings.isEmpty || !await sender.setParameters(parameters)) {
      _logger.w('[Call] 视频码率上限没有生效');
    }
  }

  // ============= 摄像头 =============

  /// 开关本机摄像头。只能由用户的操作触发，对方的消息走不到这里。
  ///
  /// 主叫拨视频时，接通之前可以打开，这时只在本机预览。其余情况要等
  /// [CallVideoAvailability.available]。关闭会停止采集并释放摄像头。
  Future<CallCameraResult> setCameraEnabled(bool enabled) async {
    if (!enabled) {
      await _closeCamera();
      return CallCameraResult.ok;
    }
    final now = _state.value;
    final canPreview = now.availability == CallVideoAvailability.unknown &&
        isOutgoing &&
        now.intent == CallMedia.video;
    if (_disposed ||
        !(canPreview || now.availability == CallVideoAvailability.available)) {
      return CallCameraResult.unavailable;
    }
    if (now.localCamera != CallCameraState.off) {
      return await _opening ?? CallCameraResult.ok;
    }
    final request = ++_cameraRequest;
    _update(now.localCameraChanged(CallCameraState.starting));
    return _opening = _serial(() => _openCamera(request));
  }

  bool _isCurrent(int request) => !_disposed && request == _cameraRequest;

  Future<CallCameraResult> _openCamera(int request) async {
    if (!_isCurrent(request)) return CallCameraResult.cancelled;
    if (_unstopped.isNotEmpty) {
      await _stopAgain();
      if (!_isCurrent(request)) return CallCameraResult.cancelled;
    }
    final MediaStream stream;
    try {
      stream = await acquireMedia(() => _platform.getUserMedia(_constraints()));
    } catch (e) {
      _logger.w('[Call] 打开摄像头失败: $e');
      if (!_isCurrent(request)) return CallCameraResult.cancelled;
      await _closeCamera();
      return '$e'.contains('NotAllowedError')
          ? CallCameraResult.permissionDenied
          : CallCameraResult.failed;
    }
    // 等权限框时可能已经关掉或挂断，拿到的摄像头要当场停掉
    if (!_isCurrent(request)) {
      await _releaseStream(stream);
      return CallCameraResult.cancelled;
    }
    if (stream.getVideoTracks().isEmpty) {
      await _releaseStream(stream);
      await _closeCamera();
      return CallCameraResult.failed;
    }
    _capture = stream;
    await _quietly('显示本机画面', () => _showLocal(stream));
    return _sendCapture(request);
  }

  /// 把正在采集的画面发给对方。还没到可用时留在本机预览。
  Future<CallCameraResult> _sendCapture(int request) async {
    final stream = _capture;
    if (!_isCurrent(request) || stream == null) {
      return CallCameraResult.cancelled;
    }
    if (_trackAttached ||
        _state.value.availability != CallVideoAvailability.available) {
      return CallCameraResult.ok;
    }
    try {
      final sent = await attachTrack(stream.getVideoTracks().first,
          isCurrent: () => _isCurrent(request));
      if (!sent || !_isCurrent(request)) return CallCameraResult.cancelled;
      _update(_state.value.localCameraChanged(CallCameraState.on));
      return CallCameraResult.ok;
    } catch (e) {
      _logger.w('[Call] 发送摄像头画面失败: $e');
      if (!_isCurrent(request)) return CallCameraResult.cancelled;
      await _closeCamera();
      return CallCameraResult.failed;
    }
  }

  /// 画面先变黑 → 通知对方 → 卸轨 → 停止采集。不排队：前面的操作可能正卡在权限框上。不抛异常。
  Future<void> _closeCamera() {
    _cameraRequest++;
    _opening = null;
    _update(_state.value.localCameraChanged(CallCameraState.off));
    final stream = _takeCapture();
    final closing = () async {
      await detachTrack();
      if (stream != null) await _releaseStream(stream);
    }();
    _cameraQueue = _cameraQueue.then((_) => closing);
    return closing;
  }

  /// 取走正在采集的流，界面同时放手。之后由调用方释放。
  ///
  /// 先禁用轨：后面卸轨、停止采集哪一步卡住，对方都看不到画面了。
  MediaStream? _takeCapture() {
    final stream = _capture;
    stream?.getVideoTracks().forEach((track) => track.enabled = false);
    _capture = null;
    _localView.value = null;
    return stream;
  }

  /// 停止采集并释放。要先停轨再释放流：iOS、Mac 上换过摄像头之后，插件的
  /// `streamDispose` 会等一个已经不在的采集器，永远不返回。
  /// 返回是否有轨没停下来。
  Future<bool> _releaseStream(MediaStream stream) async {
    var failed = false;
    for (final track in [...stream.getTracks()]) {
      if (await _quietly('停止摄像头', track.stop)) continue;
      failed = true;
      _unstopped.add(track);
      onDiagnostic?.call('camera_stop_failed', {'track_id': track.id});
    }
    if (failed && _disposed) await _stopAfterCall();
    await _quietly('释放摄像头', stream.dispose);
    return failed;
  }

  /// 通话已经结束：当场再停一次，还不行就隔一会儿再停一次。
  Future<void> _stopAfterCall() async {
    await _stopAgain();
    if (_unstopped.isNotEmpty) {
      Timer(kCameraStopRetryDelay, () => unawaited(_stopAgain()));
    }
  }

  Future<void> _stopAgain() async {
    for (final track in [..._unstopped]) {
      final stopped = await _quietly('再次停止摄像头', track.stop);
      if (stopped) _unstopped.remove(track);
      onDiagnostic?.call(
          'camera_stop_retried', {'track_id': track.id, 'stopped': stopped});
    }
  }

  Future<void> _showLocal(MediaStream stream) async {
    var renderer = _localRenderer;
    if (renderer == null) {
      renderer = _platform.createRenderer();
      await renderer.initialize();
      if (_disposed) return renderer.dispose();
      _localRenderer = renderer;
    }
    if (_capture != stream) return;
    renderer.srcObject = stream;
    _localView.value = renderer;
  }

  /// 翻转前后摄像头（手机）。摄像头关着时只记下，下次打开生效。
  Future<CallCameraResult> switchCamera() async {
    if (_platform.isDesktop || !encrypted || _disposed) {
      return CallCameraResult.unavailable;
    }
    return _serial(() async {
      if (_disposed) return CallCameraResult.cancelled;
      final track = _capture?.getVideoTracks().firstOrNull;
      var front = _state.value.cameraFacing != CallCameraFacing.front;
      if (track != null) {
        try {
          front =
              await _platform.switchCamera(track).timeout(kSwitchCameraTimeout);
        } catch (e) {
          _logger.w('[Call] 翻转摄像头失败: $e');
          return CallCameraResult.failed;
        }
        if (_disposed) return CallCameraResult.cancelled;
      }
      _update(_state.value.facingChanged(
          front ? CallCameraFacing.front : CallCameraFacing.back));
      return CallCameraResult.ok;
    });
  }

  Map<String, dynamic> _constraints() => _platform.isDesktop
      // 电脑的摄像头不分前后，不指定就用系统默认
      ? cameraConstraints(deviceId: _devices.value.cameraId)
      : cameraConstraints(facing: _state.value.cameraFacing);

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = _cameraQueue.then((_) => action());
    _cameraQueue = result.then((_) {}, onError: (_) {});
    return result;
  }

  // ============= 设备（Mac） =============

  /// 列出设备并跟踪插拔。手机上什么都不做。
  Future<void> watchDevices() async {
    if (!_platform.isDesktop || _disposed || _stopWatchingDevices != null) {
      return;
    }
    _stopWatchingDevices =
        _platform.listenDeviceChanges(() => unawaited(_refreshDevices()));
    await _refreshDevices();
  }

  Future<void> _refreshDevices() async {
    final refresh = ++_deviceRefresh;
    final List<MediaDeviceInfo> all;
    try {
      all = await _platform.enumerateDevices();
    } catch (e) {
      _logger.w('[Call] 列出设备失败: $e');
      return;
    }
    if (_disposed || refresh != _deviceRefresh) return;
    List<MediaDeviceInfo> of(String kind) =>
        List.unmodifiable(all.where((d) => d.kind == kind));
    bool lost(String? id, List<MediaDeviceInfo> list) =>
        id != null && !list.any((d) => d.deviceId == id);

    final old = _devices.value;
    final microphones = of('audioinput');
    final speakers = of('audiooutput');
    final cameras = of('videoinput');
    // 选中的声音设备不在了：原生端还记着它，要明确换回系统默认
    if (lost(old.microphoneId, microphones)) {
      unawaited(_useDefault('麦克风', microphones, _platform.selectAudioInput));
    }
    if (lost(old.speakerId, speakers)) {
      unawaited(_useDefault('扬声器', speakers, _platform.selectAudioOutput));
    }
    _devices.value = CallDevices(
      microphones: microphones,
      speakers: speakers,
      cameras: cameras,
      microphoneId:
          lost(old.microphoneId, microphones) ? null : old.microphoneId,
      speakerId: lost(old.speakerId, speakers) ? null : old.speakerId,
      cameraId: lost(old.cameraId, cameras) ? null : old.cameraId,
    );

    // 正在用的摄像头被拔掉：画面已经停了，按关闭处理并告诉对方
    final inUse =
        _capture?.getVideoTracks().firstOrNull?.getSettings()['deviceId'];
    if (inUse is String && lost(inUse, cameras)) await _closeCamera();
  }

  /// Mac 的设备列表里有一项标识是 default，就是跟随系统。
  Future<void> _useDefault(String name, List<MediaDeviceInfo> devices,
      Future<void> Function(String) select) async {
    if (!devices.any((d) => d.deviceId == 'default')) return;
    try {
      await select('default');
    } catch (e) {
      _logger.w('[Call] $name换回系统默认失败: $e');
    }
  }

  /// 换麦克风，返回是否成功。
  Future<bool> selectMicrophone(String deviceId) => _selectAudio(
      '麦克风',
      () => _platform.selectAudioInput(deviceId),
      (d) => d._select(microphoneId: () => deviceId));

  /// 换扬声器，返回是否成功。
  Future<bool> selectSpeaker(String deviceId) => _selectAudio(
      '扬声器',
      () => _platform.selectAudioOutput(deviceId),
      (d) => d._select(speakerId: () => deviceId));

  Future<bool> _selectAudio(String name, Future<void> Function() select,
      CallDevices Function(CallDevices) update) async {
    if (!_platform.isDesktop || _disposed) return false;
    try {
      await select();
    } catch (e) {
      _logger.w('[Call] 切换$name失败: $e');
      return false;
    }
    if (_disposed) return false;
    _devices.value = update(_devices.value);
    return true;
  }

  /// 换摄像头（Mac）。关着时只记下；开着时重新采集一条再换轨，换不成就继续用原来的。
  Future<CallCameraResult> selectCamera(String deviceId) async {
    if (!_platform.isDesktop || _disposed) return CallCameraResult.unavailable;
    if (_state.value.localCamera == CallCameraState.off) {
      _devices.value = _devices.value._select(cameraId: () => deviceId);
      return CallCameraResult.ok;
    }
    final request = _cameraRequest;
    return _serial(() async {
      if (!_isCurrent(request) || _capture == null) {
        return CallCameraResult.cancelled;
      }
      final MediaStream next;
      try {
        next = await acquireMedia(() =>
            _platform.getUserMedia(cameraConstraints(deviceId: deviceId)));
      } catch (e) {
        _logger.w('[Call] 换摄像头失败: $e');
        return CallCameraResult.failed;
      }
      final track = next.getVideoTracks().firstOrNull;
      if (!_isCurrent(request) || track == null) {
        await _releaseStream(next);
        return track == null
            ? CallCameraResult.failed
            : CallCameraResult.cancelled;
      }
      final old = _takeCapture();
      _capture = next;
      _devices.value = _devices.value._select(cameraId: () => deviceId);
      var result = CallCameraResult.ok;
      try {
        if (_trackAttached) {
          final sender = await _currentSender();
          // 期间关掉了就不能再挂上去
          if (_isCurrent(request)) await sender.replaceTrack(track);
        }
        await _quietly('显示本机画面', () => _showLocal(next));
      } catch (e) {
        _logger.w('[Call] 换摄像头失败: $e');
        if (_isCurrent(request)) unawaited(_closeCamera());
        result = CallCameraResult.failed;
      }
      if (old != null) await _releaseStream(old);
      return result;
    });
  }

  // ============= 结束 =============

  /// 通话结束。可以重复调用，出错也不抛。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _openTimer?.cancel();
    _remoteRetryTimer?.cancel();
    _cameraRequest++;
    _opening = null;
    _stopWatchingDevices?.call();
    _stopWatchingDevices = null;
    final capture = _takeCapture();
    final channel = _channel;
    _channel = null;
    _pc = null;
    _videoSenderId = null;
    _state.value = CallVideoState.none;
    // 先让界面放手再释放
    final remote = _remoteView.value;
    _remoteView.value = null;
    // 最先停摄像头，后面哪一步出错都不影响
    final retried = capture != null && await _releaseStream(capture);
    if (!retried && _unstopped.isNotEmpty) await _stopAfterCall();
    if (channel != null) {
      channel.onDataChannelState = null;
      channel.onMessage = null;
      await _quietly('关闭数据通道', channel.close);
    }
    if (remote != null) await _quietly('释放对方画面', remote.dispose);
    final local = _localRenderer;
    _localRenderer = null;
    if (local != null) await _quietly('释放本机画面', local.dispose);
    final wrapped = _wrappedRemoteStream;
    _wrappedRemoteStream = null;
    if (wrapped != null) await _quietly('释放远端流', wrapped.dispose);
  }

  /// 执行一步不影响通话的操作，失败或超时只记日志并返回 false。
  Future<bool> _quietly(String what, FutureOr<void> Function() action) async {
    try {
      await Future.sync(action).timeout(kCallMediaCleanupTimeout);
      return true;
    } catch (e) {
      _logger.w('[Call] $what失败: $e');
      return false;
    }
  }
}
