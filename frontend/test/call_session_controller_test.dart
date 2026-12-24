// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 一通电话的界面逻辑（铃声、计时、结束提示、通话记录），不经过任何页面。
import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/ringtone_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_session_controller.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCVideoRenderer;

class _Service implements CallService {
  final List<String> log;
  final states = StreamController<CallStateEvent>.broadcast();
  _Service(this.log);

  @override
  int callDuration = 0;
  @override
  CallState state = CallState.idle;
  @override
  int? remoteUserId;
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  final ValueNotifier<CallPreparation> preparation =
      ValueNotifier(CallPreparation.none);
  @override
  final ValueNotifier<bool> reconnecting = ValueNotifier(false);
  @override
  final ValueNotifier<CallSecurity> security =
      ValueNotifier(const CallSecurity(CallSecurityPhase.none));
  @override
  Future<void> makeCall(int userId, {bool video = false}) async =>
      log.add('拨打 $userId${video ? ' 视频' : ''} 已监听=${states.hasListener}');
  @override
  final ValueNotifier<CallAudioState> audioState = ValueNotifier(const CallAudioState());
  @override
  final ValueNotifier<CallVideoState> videoState = ValueNotifier(CallVideoState.none);
  @override
  final ValueNotifier<CallVideoNotice?> videoNotice = ValueNotifier(null);
  @override
  final ValueNotifier<RTCVideoRenderer?> localVideo = ValueNotifier(null);
  @override
  final ValueNotifier<RTCVideoRenderer?> remoteVideo = ValueNotifier(null);
  CallCameraResult cameraResult = CallCameraResult.ok;
  @override
  Future<CallCameraResult> setCameraEnabled(bool enabled) async {
    log.add('摄像头 $enabled');
    return cameraResult;
  }
  @override
  Future<void> answerCall() async => log.add('接听');
  @override
  void rejectCall() => log.add('拒接');
  @override
  void hangup() => log.add('挂断');
  @override
  void toggleMute() {
    log.add('静音');
    audioState.value = CallAudioState(
        muted: !audioState.value.muted, speakerOn: audioState.value.speakerOn);
  }
  @override
  void toggleSpeaker() => log.add('扬声器');
  @override
  Future<void> ensureInCallAudioReady() async => log.add('音频就绪');
  /// 用户点过「视频接听」，视频也可用了。
  bool cameraRequested = false;
  @override
  bool takeCameraRequest() {
    final requested = cameraRequested;
    cameraRequested = false;
    return requested;
  }

  /// 看说明期间没有切过后台。
  bool cameraStillWanted = true;
  @override
  bool confirmCameraRequest() => cameraStillWanted;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Ringtone implements RingtoneService {
  final List<String> log;
  _Ringtone(this.log);
  @override
  Future<void> playRingback() async => log.add('回铃音');
  @override
  Future<void> stopAll() async => log.add('停铃');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late List<String> log;
  late _Service service;
  late List<(int, String)> records;
  late List<int> synced;
  late List<bool> awake;
  Object? recordError;
  Completer<void>? sending;
  Future<bool> Function()? confirmCamera;

  setUp(() {
    log = [];
    service = _Service(log);
    records = [];
    synced = [];
    awake = [];
    recordError = null;
    sending = null;
    confirmCamera = null;
  });

  CallSessionController create(
          {bool outgoing = true, bool ringback = true, bool video = false}) =>
      CallSessionController(
        contactId: 9,
        isOutgoing: outgoing,
        video: video,
        callService: service,
        ringtoneService: _Ringtone(log),
        playsRingback: ringback,
        sendRecord: (id, content) async {
          await sending?.future;
          if (recordError != null) throw recordError!;
          records.add((id, content));
        },
        syncChat: (id) => synced.add(id),
        keepAwake: (on) async => awake.add(on),
        onConfirmCamera: confirmCamera,
        onEnded: (e) => log.add('结束 ${e.endReason?.name}'),
        onClose: () => log.add('收起'),
        onRecordSent: () => log.add('记录已发'),
      );

  void emit(FakeAsync async, CallStateEvent event) {
    service.states.add(event);
    async.flushMicrotasks();
  }

  CallStateEvent ended({
    CallEndReason reason = CallEndReason.hangup,
    bool outgoing = true,
    bool rang = true,
    bool connected = true,
    int? remote = 9,
    bool video = false,
    CallFailure? failure,
  }) =>
      CallStateEvent(
        state: CallState.ended,
        remoteUserId: remote,
        endReason: reason,
        durationSeconds: connected ? 65 : null,
        wasConnected: connected,
        isOutgoing: outgoing,
        peerRang: rang,
        isVideoCall: video,
        failure: failure,
      );

  test('主叫：先监听再拨打，放回铃音；接通停铃并开始计时；结束发一条记录', () {
    fakeAsync((async) {
      final c = create()..start();
      expect(log, ['拨打 9 已监听=true', '回铃音']);
      log.clear();

      emit(async, CallStateEvent(state: CallState.ringing));
      expect(log, isEmpty, reason: '振铃时回铃音继续');
      emit(async, CallStateEvent(state: CallState.connected));
      expect(log, ['停铃', '音频就绪']);
      log.clear();

      var notified = 0;
      c.addListener(() => notified++);
      service.callDuration = 65;
      expect(c.duration, 0);
      async.elapse(const Duration(seconds: 1));
      expect(c.duration, 65);
      expect(notified, 1);

      emit(async, ended());
      expect(c.ended, isTrue);
      expect(log, ['停铃', '结束 hangup', '记录已发']);
      expect(records.single.$1, 9);
      expect(synced, [9], reason: '自己发的记录要拉回本机，通话页才看得到');
      expect(records.single.$2,
          '{"duration":65,"reason":"hangup","connected":true}');

      notified = 0;
      async.elapse(const Duration(milliseconds: 1499));
      expect(log, isNot(contains('收起')));
      async.elapse(const Duration(milliseconds: 1));
      expect(log.last, '收起');
      async.elapse(const Duration(seconds: 5));
      expect(notified, 0, reason: '计时停了');
      c.dispose();
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('对方可能不在线时照实显示，真的响铃后改过来；三种语言都有', () {
    fakeAsync((async) {
      final c = create()..start();
      emit(async,
          CallStateEvent(state: CallState.ringing, peerMayBeOffline: true));
      expect([
        for (final l in [AppLanguage.zh, AppLanguage.en, AppLanguage.ja])
          c.statusText(AppText(l))
      ], [
        '正在呼叫，对方可能不在线',
        'Calling... They may be offline',
        '発信中... 相手はオフラインの可能性があります',
      ]);
      emit(async, CallStateEvent(state: CallState.ringing));
      expect(c.statusText(const AppText(AppLanguage.zh)), '对方振铃中...');
      c.dispose();
    });
  });

  test('打开页面时已经接通（锁屏上接的）：显示通话中并继续计时；别人的通话不算', () {
    fakeAsync((async) {
      service
        ..state = CallState.connected
        ..remoteUserId = 9
        ..callDuration = 42;
      final page = create(outgoing: false)..start();
      expect((page.state, page.duration), (CallState.connected, 42));
      service.callDuration = 43;
      async.elapse(const Duration(seconds: 1));
      expect(page.duration, 43);
      page.dispose();
      service.remoteUserId = 8;
      final other = create(outgoing: false)..start();
      expect(other.state, CallState.idle);
      other.dispose();
    });
  });

  test('被叫不拨打、不放回铃音、不发记录；iOS 主叫不放回铃音', () {
    fakeAsync((async) {
      final callee = create(outgoing: false)..start();
      expect(log, isEmpty);
      callee.accept();
      callee.reject();
      expect(log, ['接听', '拒接']);
      emit(async, ended(outgoing: false));
      expect(records, isEmpty);
      expect(synced, isEmpty);
      callee.dispose();

      log.clear();
      create(ringback: false)
        ..start()
        ..dispose();
      expect(log, ['拨打 9 已监听=true', '停铃']);
    });
  });

  test('视频接听：接通且视频可用后只开一次；没点过的、主叫的都不开', () {
    fakeAsync((async) {
      Iterable<String> opened() => log.where((l) => l.startsWith('摄像头'));
      confirmCamera = () async => true;
      final c = create(outgoing: false)..start();
      service.cameraRequested = true;
      service.videoState.value =
          CallVideoState.start(encrypted: true, isOutgoing: false);
      async.flushMicrotasks();
      expect(opened(), isEmpty, reason: '还没接通');
      emit(async, CallStateEvent(state: CallState.connected));
      expect(opened(), ['摄像头 true']);
      service.reconnecting.value = true;
      service.reconnecting.value = false;
      async.flushMicrotasks();
      expect(opened(), hasLength(1));
      c.dispose();

      log.clear();
      final voice = create(outgoing: false)..start();
      emit(async, CallStateEvent(state: CallState.connected));
      final outgoing = create()..start();
      service.cameraRequested = true;
      voice.dispose();
      emit(async, CallStateEvent(state: CallState.connected));
      expect(opened(), isEmpty);
      outgoing.dispose();
    });
  });

  test('视频接听：说明没同意、看说明时通话结束或界面没了，都不开；没权限时提示，不挂断', () {
    fakeAsync((async) {
      const text = AppText(AppLanguage.zh);
      for (final how in ['不同意', '结束', '释放', '切过后台', '没权限']) {
        log.clear();
        final answer = Completer<bool>();
        confirmCamera = () => answer.future;
        service.cameraRequested = true;
        final c = create(outgoing: false)..start();
        emit(async, CallStateEvent(state: CallState.connected));
        if (how == '结束') emit(async, ended(outgoing: false));
        if (how == '释放') c.dispose();
        service.cameraStillWanted = how != '切过后台';
        if (how == '没权限') {
          service.cameraResult = CallCameraResult.permissionDenied;
        }
        answer.complete(how != '不同意');
        async.flushMicrotasks();
        expect(log.where((l) => l.startsWith('摄像头')),
            how == '没权限' ? ['摄像头 true'] : isEmpty,
            reason: how);
        if (how == '切过后台') {
          expect(c.noticeText(text), text.t('call_camera_turned_off'));
        }
        if (how == '没权限') {
          expect(c.noticeText(text), text.t('call_camera_denied'));
          expect(c.state, CallState.connected);
          expect(log, isNot(contains('挂断')));
        }
        if (how != '释放') c.dispose();
      }
    });
  });

  test('记录：对方没响过铃的取消不发，无人接听照发；没有对方也不发', () {
    fakeAsync((async) {
      for (final (event, sent) in [
        (ended(rang: false, connected: false), false),
        (ended(remote: null), false),
        (
          ended(reason: CallEndReason.timeout, rang: false, connected: false),
          true
        ),
      ]) {
        records.clear();
        final c = create()..start();
        emit(async, event);
        expect(records, hasLength(sent ? 1 : 0));
        if (sent) {
          expect(jsonDecode(records.single.$2),
              {'duration': 0, 'reason': 'timeout', 'connected': false});
        }
        c.dispose();
      }
    });
  });

  test('记录发送失败不抛出，照常收起', () {
    fakeAsync((async) {
      recordError = StateError('offline');
      final c = create()..start();
      emit(async, ended());
      async.elapse(const Duration(seconds: 2));
      expect(log, isNot(contains('记录已发')));
      expect(log.last, '收起');
      c.dispose();
    });
  });

  test('记录发得慢：界面先关掉，发完仍然通知', () {
    fakeAsync((async) {
      sending = Completer();
      final c = create()..start();
      emit(async, ended());
      c.dispose();
      expect(log, isNot(contains('记录已发')));
      sending!.complete();
      async.flushMicrotasks();
      expect(log.last, '记录已发');
    });
  });

  test('结束后：不理会别的来电，按钮不再碰通话，挂断只收起，释放不停别人的铃', () {
    fakeAsync((async) {
      final c = create()..start();
      emit(async, ended());
      log.clear();
      emit(async, CallStateEvent(state: CallState.incoming));
      expect(c.state, CallState.ended);
      c
        ..toggleMute()
        ..toggleSpeaker()
        ..hangup();
      expect(log, ['收起']);
      expect(c.isMuted || c.isSpeakerOn, isFalse);
      async.elapse(const Duration(seconds: 3));
      expect(log, ['收起'], reason: '手动收起后不再自动收起一次');
      c.dispose();
      expect(log, ['收起']);
    });
  });

  test('没结束就释放：停铃，不挂断，之后的事件不再处理', () {
    fakeAsync((async) {
      final c = create()..start();
      emit(async, CallStateEvent(state: CallState.connected));
      log.clear();
      c.dispose();
      expect(log, ['停铃']);
      emit(async, ended());
      async.elapse(const Duration(seconds: 3));
      expect(log, ['停铃']);
      expect(records, isEmpty);
    });
  });

  test('一个控制器给两处界面用：换掉界面不影响通话，两处状态相同', () {
    fakeAsync((async) {
      final c = create()..start();
      final expanded = <String>[], bar = <String>[];
      const text = AppText(AppLanguage.zh);
      void onExpanded() => expanded.add('${c.isMuted} ${c.statusText(text)}');
      void onBar() => bar.add('${c.isMuted} ${c.statusText(text)}');
      c.addListener(onExpanded);
      emit(async, CallStateEvent(state: CallState.connected));
      c.removeListener(onExpanded);
      c.addListener(onBar);
      log.clear();
      c.toggleMute();
      service.callDuration = 3601;
      async.elapse(const Duration(seconds: 1));
      expect(expanded, ['false 00:00']);
      expect(bar, ['true 00:00', 'true 60:01']);
      expect(log, ['静音']);
      c.hangup();
      expect(log, ['静音', '挂断']);
      c.dispose();
    });
  });

  const text = AppText(AppLanguage.zh);
  // 两边都支持视频、通道已打开的一通
  final ready = CallVideoState.start(encrypted: true, isOutgoing: false)
      .channelOpened();

  test('拨视频：拨出和记录都标明；语音记录不加字段', () {
    fakeAsync((async) {
      final c = create(video: true)..start();
      expect(log.first, '拨打 9 视频 已监听=true');
      emit(async, ended(video: true));
      expect(jsonDecode(records.single.$2)['media'], 'video');
      c.dispose();
      // 拨的是视频，但降成了语音：看结束时的实际类型
      records.clear();
      final downgraded = create(video: true)..start();
      emit(async, ended());
      expect(records.single.$2, isNot(contains('media')));
      downgraded.dispose();
    });
  });

  test('静音和外放读服务的真实状态：没点过就已经是外放', () {
    fakeAsync((async) {
      final c = create()..start();
      expect(c.isSpeakerOn, isFalse);
      var notified = 0;
      c.addListener(() => notified++);
      service.audioState.value =
          const CallAudioState(muted: true, speakerOn: true);
      expect((c.isMuted, c.isSpeakerOn, notified), (true, true, 1));
      c.dispose();
    });
  });

  test('亮屏：摄像头开着或在看对方画面时保持，都关了、结束、释放都放开', () {
    fakeAsync((async) {
      final c = create()..start();
      expect(awake, isEmpty, reason: '语音通话不保持');
      service.videoState.value =
          ready.localCameraChanged(CallCameraState.on);
      service.videoState.value =
          service.videoState.value.remoteCameraChanged(true);
      service.videoState.value = ready.remoteCameraChanged(true);
      expect(awake, [true]);
      service.videoState.value = ready;
      expect(awake, [true, false]);
      service.videoState.value = ready.remoteCameraChanged(true);
      emit(async, ended());
      expect(awake, [true, false, true, false]);
      c.dispose();
      expect(awake, hasLength(4));

      final closed = create()..start();
      closed.dispose();
      expect(awake, [true, false, true, false, true, false]);
    });
  });

  test('结束后不显示下一通的视频和提示，摄像头按钮也不起作用', () {
    fakeAsync((async) {
      final c = create()..start();
      emit(async, ended());
      log.clear();
      service.videoState.value = ready.remoteCameraChanged(true);
      service.videoNotice.value = CallVideoNotice.peerUnsupported;
      service.security.value = const CallSecurity(CallSecurityPhase.plain);
      expect(c.video, CallVideoState.none);
      expect(c.noticeText(text), isNull);
      expect(c.security.phase, CallSecurityPhase.none);
      expect(awake, isEmpty);
      c.toggleCamera();
      async.flushMicrotasks();
      expect(log, isEmpty);
      c.dispose();
    });
  });

  test('视频提示：每种都有文字，几秒后收起；「可能不支持」「摄像头没停下」等服务撤掉', () {
    fakeAsync((async) {
      final c = create(video: true)..start();
      final shown = <String>{};
      for (final notice in CallVideoNotice.values) {
        service.videoNotice.value = notice;
        shown.add(c.noticeText(text)!);
        async.elapse(CallSessionController.noticeDuration);
        expect(c.noticeText(text) != null,
            notice == CallVideoNotice.peerMayNotSupport ||
                notice == CallVideoNotice.cameraStopFailed,
            reason: notice.name);
        service.videoNotice.value = null;
        expect(c.noticeText(text), isNull);
      }
      expect(shown, hasLength(CallVideoNotice.values.length));
      expect(shown.where((s) => s.contains('_')), isEmpty);
      expect(shown, contains('对方的版本不支持视频，已转为语音通话'));
      c.dispose();
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('摄像头打不开：提示原因；取消的不提示', () {
    fakeAsync((async) {
      final c = create()..start();
      service.videoState.value = ready;
      for (final (result, message) in [
        (CallCameraResult.cancelled, null),
        (CallCameraResult.ok, null),
        (CallCameraResult.failed, '摄像头打开失败'),
        (CallCameraResult.unavailable, '视频暂不可用'),
        (
          CallCameraResult.permissionDenied,
          text.t('call_camera_denied')
        ),
      ]) {
        service.cameraResult = result;
        c.toggleCamera();
        async.flushMicrotasks();
        expect(c.noticeText(text), message);
      }
      c.dispose();
    });
  });

  test('准备中不说「正在呼叫」；等麦克风时另有一句；断线只报状态，计时照走', () {
    fakeAsync((async) {
      final c = create();
      const text = AppText(AppLanguage.zh);
      var changes = 0;
      service.preparation.value = CallPreparation.preparing;
      c.start();
      c.addListener(() => changes++);
      emit(async, CallStateEvent(state: CallState.outgoing));
      expect(c.statusText(text), '正在准备…');
      expect(c.noticeText(text), isNull);
      changes = 0;
      service.preparation.value = CallPreparation.awaitingMicrophone;
      expect(changes, 1);
      expect(c.statusText(text), '正在准备…');
      expect(c.noticeText(text), '请在系统弹窗里允许使用麦克风');
      service.preparation.value = CallPreparation.none;
      expect(c.statusText(text), '正在呼叫...');
      expect(c.noticeText(text), isNull);

      emit(async, CallStateEvent(state: CallState.connected));
      changes = 0;
      service.reconnecting.value = true;
      expect(changes, 1);
      expect(c.reconnecting, isTrue);
      service.callDuration = 7;
      async.elapse(const Duration(seconds: 1));
      expect(c.statusText(text), '00:07');
      emit(async, ended());
      expect(c.reconnecting, isFalse);
      c.dispose();
      async.flushTimers();
    });
  });

  test('结束提示：断线、准备超时和一般失败分得开', () {
    String? message(CallStateEvent e) =>
        CallSessionController.endMessage(e, text)?.message;
    expect(message(ended(reason: CallEndReason.error)), '通话失败');
    expect(
        message(ended(
            reason: CallEndReason.error, failure: CallFailure.networkLost)),
        '网络中断，通话已结束');
    // 真实的事件同时带「没有麦克风权限」，不能显示成那个
    expect(
        message(CallStateEvent(
            state: CallState.ended,
            endReason: CallEndReason.error,
            notice: CallNotice.microphoneDenied,
            failure: CallFailure.microphoneTimeout)),
        '麦克风没有响应，请重试');
    expect(message(ended(reason: CallEndReason.error, connected: false)),
        '通话失败');
    expect(
        message(ended(
            reason: CallEndReason.error,
            connected: false,
            failure: CallFailure.setupTimeout)),
        '连接超时，请重试');
    expect(message(ended()), isNull);
  });
}
