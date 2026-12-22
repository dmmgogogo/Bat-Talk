// 一通电话的界面逻辑（铃声、计时、结束提示、通话记录），不经过任何页面。
import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/ringtone_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_session_controller.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _Service implements CallService {
  final List<String> log;
  final states = StreamController<CallStateEvent>.broadcast();
  _Service(this.log);

  @override
  int callDuration = 0;
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  final ValueNotifier<CallSecurity> security =
      ValueNotifier(const CallSecurity(CallSecurityPhase.none));
  @override
  Future<void> makeCall(int userId, {bool video = false}) async =>
      log.add('拨打 $userId 已监听=${states.hasListener}');
  @override
  Future<void> answerCall() async => log.add('接听');
  @override
  void rejectCall() => log.add('拒接');
  @override
  void hangup() => log.add('挂断');
  @override
  void toggleMute() => log.add('静音');
  @override
  void toggleSpeaker() => log.add('扬声器');
  @override
  Future<void> ensureInCallAudioReady() async => log.add('音频就绪');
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
  Object? recordError;
  Completer<void>? sending;

  setUp(() {
    log = [];
    service = _Service(log);
    records = [];
    recordError = null;
    sending = null;
  });

  CallSessionController create({bool outgoing = true, bool ringback = true}) =>
      CallSessionController(
        contactId: 9,
        isOutgoing: outgoing,
        callService: service,
        ringtoneService: _Ringtone(log),
        playsRingback: ringback,
        sendRecord: (id, content) async {
          await sending?.future;
          if (recordError != null) throw recordError!;
          records.add((id, content));
        },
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
  }) =>
      CallStateEvent(
        state: CallState.ended,
        remoteUserId: remote,
        endReason: reason,
        durationSeconds: connected ? 65 : null,
        wasConnected: connected,
        isOutgoing: outgoing,
        peerRang: rang,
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

  test('被叫不拨打、不放回铃音、不发记录；iOS 主叫不放回铃音', () {
    fakeAsync((async) {
      final callee = create(outgoing: false)..start();
      expect(log, isEmpty);
      callee.accept();
      callee.reject();
      expect(log, ['接听', '拒接']);
      emit(async, ended(outgoing: false));
      expect(records, isEmpty);
      callee.dispose();

      log.clear();
      create(ringback: false)
        ..start()
        ..dispose();
      expect(log, ['拨打 9 已监听=true', '停铃']);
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
}
