// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 系统来电的协调器（docs/background-call-ringing-plan.md 5.2、7.1）。
// 状态机用假的 CallService 和假时钟；7.1 的反例用真的 CallService，数它开没开麦克风。
import 'dart:async';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/call_alert_coordinator.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/e2ee/call_signal_codec.dart';
import 'package:bat_talk/services/system_call_alert.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'call_encryption_test.dart' hide main;
import 'contact_key_test_helpers.dart';

const id = '00112233445566778899aabbccddeeff';
const otherId = 'ffeeddccbbaa99887766554433221100';

class FakeAlert extends NoSystemCallAlert {
  final List<String> log = [];
  @override
  Future<bool> show(String callId, int fromUserId, int expMs) async {
    log.add('show $callId $fromUserId');
    return shows;
  }

  bool shows = true;
  final List<String> acked = [];
  @override
  Future<void> ackPending(String callId) async => acked.add(callId);
  @override
  Future<void> end(String callId, SystemCallEndReason reason) async =>
      log.add('end $callId ${reason.wire}');
}

class FakeCalls implements CallService {
  final states = StreamController<CallStateEvent>.broadcast();
  final notices = StreamController<RefusedCall>.broadcast();
  final List<String> log = [];

  @override
  CallState state = CallState.idle;
  @override
  String? callId;
  @override
  int? remoteUserId;
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  Stream<RefusedCall> get noticeStream => notices.stream;

  void enter(CallState next, {String call = id, int from = 7}) {
    state = next;
    callId = call;
    remoteUserId = from;
    states.add(CallStateEvent(state: next, callId: call, remoteUserId: from));
  }

  void finish(
      {CallEndReason reason = CallEndReason.hangup,
      CallNotice? notice,
      CallFailure? failure}) {
    states.add(CallStateEvent(
        state: CallState.ended,
        callId: callId,
        remoteUserId: remoteUserId,
        endReason: reason,
        notice: notice,
        failure: failure));
    state = CallState.idle;
    callId = remoteUserId = null;
  }

  @override
  void rejectIncoming(String? callId) {
    log.add('reject $callId');
    finish(reason: CallEndReason.rejected);
  }

  @override
  void failIncoming(String callId) {
    log.add('fail $callId');
    finish(reason: CallEndReason.error);
  }

  final List<String> systemAudio = [];
  @override
  void useSystemAudio(String callId) => systemAudio.add(callId);
  @override
  void hangup() {
    log.add('hangup');
    finish();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    DesktopLayout.debugOverride = null;
  });

  group('状态机', () {
    late FakeCalls calls;
    late FakeAlert alert;
    late StreamController<void> connected;
    late List<String> answered, failed;
    late bool online;
    late int alive;
    late CallAlertCoordinator c;

    /// 默认是 iOS、CallKit 启用、长连接已连上。
    void run(void Function(FakeAsync async) body,
        {TargetPlatform platform = TargetPlatform.iOS,
        bool systemCalls = true,
        bool isOnline = true,
        AppLifecycleState? lifecycle,
        void Function()? before}) {
      debugDefaultTargetPlatformOverride = platform;
      fakeAsync((async) {
        calls = FakeCalls();
        alert = FakeAlert();
        connected = StreamController.broadcast();
        answered = [];
        failed = [];
        online = isOnline;
        alive = 0;
        before?.call();
        c = CallAlertCoordinator(
          callService: calls,
          alert: alert,
          systemCalls: systemCalls,
          ensureAlive: () async => alive++,
          isConnected: () => online,
          onConnected: connected.stream,
          presentAnsweredCall: (callId, from) async =>
              answered.add('$callId $from'),
          onAnswerFailed: (callId, from) => failed.add('$callId $from'),
          lifecycle: lifecycle,
          now: async.getClock(DateTime(2026)).now,
        );
        body(async);
        c.dispose();
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty, reason: '停用后不留定时器');
      });
    }

    SystemCallIncoming push({String call = id, int from = 7, int ttl = 40}) =>
        SystemCallIncoming(
            call, from, c.now().add(Duration(seconds: ttl)).millisecondsSinceEpoch);

    void pass(FakeAsync async, [int seconds = 0]) {
      async.elapse(Duration(seconds: seconds));
      async.flushMicrotasks();
    }

    test('先收到推送，offer 到了再点接听', () => run((async) {
          c.handle(push());
          pass(async, 3);
          expect(alive, 1);
          calls.enter(CallState.incoming);
          pass(async);
          expect(answered, isEmpty, reason: '用户还没点');
          pass(async, 10);
          expect(alert.log.where((l) => l.startsWith('end')), isEmpty,
              reason: 'offer 已到，8 秒的等待要停');
          c.handle(const SystemCallAnswer(id, 7));
          c.handle(const SystemCallAnswer(id, 7));
          pass(async);
          expect(answered, ['$id 7'], reason: '重复的事件只接一次');
          calls.enter(CallState.connected);
          pass(async, 200);
          expect(alert.log.where((l) => l.startsWith('end')), isEmpty);
          calls.finish();
          pass(async);
          expect(alert.log.last, 'end $id remote_ended');
        }));

    test('先点接听，offer 到了立刻接', () => run((async) {
          c.handle(push());
          c.handle(const SystemCallAnswer(id, 7));
          pass(async, 9);
          expect(c.hasPendingAnswer, isTrue);
          expect(c.presentationFor(id), CallPresentation.system);
          expect(answered, isEmpty);
          calls.enter(CallState.incoming);
          pass(async, 5);
          expect(answered, ['$id 7']);
          expect(failed, isEmpty);
        }));

    test('点了接听，10 秒没等到 offer：失败', () => run((async) {
          c.handle(push());
          c.handle(const SystemCallAnswer(id, 7));
          pass(async, 9);
          expect(alert.log, isEmpty);
          pass(async, 1);
          expect(alert.log, ['end $id failed']);
          expect(failed, ['$id 7']);
          expect(answered, isEmpty);
          expect(c.hasPendingAnswer, isFalse);
        }));

    test('8 秒没等到 offer，从长连接连上算起', () => run((async) {
          c.handle(push());
          pass(async, 20);
          expect(alert.log, isEmpty, reason: '还没连上');
          online = true;
          connected.add(null);
          pass(async, 7);
          expect(alert.log, isEmpty);
          pass(async, 1);
          expect(alert.log, ['end $id remote_ended']);
        }, isOnline: false));

    test('一直连不上：到期结束；已经过期的立刻结束', () => run((async) {
          c.handle(push());
          pass(async, 39);
          expect(alert.log, isEmpty);
          pass(async, 1);
          expect(alert.log, ['end $id unanswered']);
          c.handle(push(call: otherId, ttl: 0));
          pass(async);
          expect(alert.log.last, 'end $otherId unanswered');
        }, isOnline: false));

    test('响着到期没人接：结束', () => run((async) {
          c.handle(push());
          calls.enter(CallState.incoming);
          pass(async, 40);
          expect(alert.log.last, 'end $id unanswered');
        }));

    test('来电被拒绝：按主叫对应，别人的不影响', () => run((async) {
          c.handle(push());
          calls.notices.add(const RefusedCall(8, CallNotice.clockSkew));
          pass(async);
          expect(alert.log, isEmpty);
          calls.notices.add(const RefusedCall(7, CallNotice.clockSkew));
          pass(async);
          expect(alert.log, ['end $id failed']);
          expect(failed, isEmpty);
          c.handle(push(call: otherId));
          c.handle(const SystemCallAnswer(otherId, 7));
          calls.notices.add(const RefusedCall(7, CallNotice.clockSkew));
          pass(async);
          expect(failed, ['$otherId 7']);
        }));

    test('点挂断：已就绪的立刻拒接，没就绪的等到了再拒', () => run((async) {
          c.handle(push());
          calls.enter(CallState.incoming);
          pass(async);
          c.handle(const SystemCallDecline(id));
          pass(async);
          expect(calls.log, ['reject $id']);
          expect(alert.log.last, 'end $id declined');

          c.handle(push(call: otherId));
          c.handle(const SystemCallAnswer(otherId, 7));
          c.handle(const SystemCallDecline(otherId));
          pass(async, 2);
          expect(calls.log, hasLength(1));
          calls.enter(CallState.incoming, call: otherId);
          pass(async);
          expect(calls.log.last, 'fail $otherId',
              reason: '点过接听的不算用户拒接，别的设备继续响');
          expect(answered, isEmpty);
        }));

    test('接听进行中系统结束了它（接听超时）：按本机失败，不发手动拒接', () => run((async) {
          c.handle(push());
          calls.enter(CallState.incoming);
          c.handle(const SystemCallAnswer(id, 7));
          pass(async);
          expect(answered, ['$id 7']);
          c.handle(const SystemCallDecline(id));
          c.handle(const SystemCallDecline(id));
          pass(async);
          expect(calls.log, ['fail $id']);
          expect(alert.log.last, 'end $id failed');
        }));

    for (final (name, before, decline, times) in [
      ('交来两遍', true, const SystemCallDecline(id), 2),
      ('没来得及回执', false, const SystemCallDecline(id, answered: true), 1),
    ]) {
      test('offer 还没到，点过接听就被系统结束了（$name）：offer 到了按本机失败',
          () => run((async) {
                c.handle(push());
                if (before) c.handle(const SystemCallAnswer(id, 7));
                pass(async);
                for (var i = 0; i < times; i++) {
                  c.handle(decline);
                }
                pass(async);
                calls.enter(CallState.incoming);
                pass(async);
                expect(calls.log, ['fail $id']);
                expect(answered, isEmpty);
              }));
    }

    test('通话中在系统界面上挂断', () => run((async) {
          c.handle(push());
          calls.enter(CallState.incoming);
          c.handle(const SystemCallAnswer(id, 7));
          calls.enter(CallState.connected);
          pass(async);
          c.handle(const SystemCallDecline(otherId));
          expect(calls.log, isEmpty);
          c.handle(const SystemCallDecline(id));
          expect(calls.log, ['hangup']);
        }));

    test('收到推送时应用已经在响同一通：直接就绪', () => run((async) {
          calls.enter(CallState.incoming);
          pass(async);
          c.handle(push());
          pass(async, 9);
          expect(alert.log.where((l) => l.startsWith('end')), isEmpty);
          c.handle(const SystemCallAnswer(id, 7));
          expect(answered, ['$id 7']);
        }));

    test('启动协调器之前就在响', () => run((async) {
          expect(alert.log, ['show $id 7']);
          c.handle(const SystemCallAnswer(id, 7));
          expect(answered, ['$id 7']);
        }, before: () => calls.enter(CallState.incoming)));

    test('启动协调器之前已经接通：迟到的推送不能把它结束掉', () => run((async) {
          c.handle(push());
          pass(async, 60);
          expect(alert.log, isEmpty);
        }, before: () => calls.enter(CallState.connected)));

    test('待办每次都会返回：重复处理只接一次，处理完就回执', () => run((async) {
          void pending() {
            c.handle(push());
            c.handle(const SystemCallAnswer(id, 7));
          }

          pending();
          expect(alert.acked, [id], reason: '记下就回执，不等 offer');
          pending();
          calls.enter(CallState.incoming);
          pass(async);
          expect(alert.acked.toSet(), {id});
          expect(calls.systemAudio, [id]);
          pending();
          calls.finish();
          pass(async);
          pending();
          expect(answered, ['$id 7']);
          expect(failed, isEmpty, reason: '已经接过的不再提示失败');
          expect(alert.acked.toSet(), {id});
        }));

    test('点挂断的回执：等到 offer 拒接了，或没等到，才算处理完', () => run((async) {
          c.handle(push());
          c.handle(const SystemCallDecline(id));
          expect(alert.acked, isEmpty);
          calls.enter(CallState.incoming);
          pass(async);
          expect(calls.log, ['reject $id']);
          expect(alert.acked.toSet(), {id});
          c.handle(push(call: otherId));
          c.handle(const SystemCallDecline(otherId));
          pass(async, 8);
          expect(alert.acked.last, otherId);
        }));

    test('点接听时已经过期：提示一次', () => run((async) {
          for (var i = 0; i < 2; i++) {
            c.handle(push(ttl: 0));
            c.handle(const SystemCallAnswer(id, 7));
          }
          pass(async);
          expect(failed, ['$id 7']);
          expect(alert.acked, isNotEmpty);
          expect(answered, isEmpty);
        }));

    test('正在通话时又来一通推送：不动正在打的这通，也不提示', () => run((async) {
          calls.enter(CallState.connected);
          pass(async);
          c.handle(push(call: otherId, from: 9));
          pass(async, 60);
          expect(alert.log, ['end $otherId remote_ended']);
          expect(calls.log, isEmpty);
          expect(failed, isEmpty);
        }));

    test('主叫和推送里的不同：不接，走应用内', () => run((async) {
          c.handle(push());
          c.handle(const SystemCallAnswer(id, 7));
          calls.enter(CallState.incoming, from: 8);
          pass(async);
          expect(answered, isEmpty);
          expect(alert.log, ['end $id failed']);
          expect(failed, ['$id 7']);
          expect(c.presentationFor(id), CallPresentation.inApp);
          c.handle(const SystemCallAnswer(id, 7));
          c.handle(const SystemCallDecline(id));
          pass(async, 20);
          expect(answered, isEmpty);
          expect(calls.log, isEmpty, reason: '也不能替用户拒接');
        }));

    test('同一通先后报了两个主叫：按失败结束', () => run((async) {
          c.handle(push());
          c.handle(const SystemCallAnswer(id, 8));
          expect(alert.log, ['end $id failed']);
          calls.enter(CallState.incoming, from: 8);
          pass(async);
          expect(answered, isEmpty);
        }));

    test('别的通话的 offer 不继承接听', () => run((async) {
          c.handle(push());
          c.handle(const SystemCallAnswer(id, 7));
          calls.enter(CallState.incoming, call: otherId);
          pass(async, 10);
          expect(answered, isEmpty);
          expect(alert.log, ['show $otherId 7', 'end $id failed']);
        }));

    test('收掉以后 offer 才到：重新响', () => run((async) {
          c.handle(push());
          pass(async, 8);
          calls.enter(CallState.incoming);
          pass(async);
          expect(alert.log, ['end $id remote_ended', 'show $id 7']);
          expect(answered, isEmpty);
        }));

    test('结束的原因', () => run((async) {
          final want = <SystemCallEndReason>[];
          void end(SystemCallEndReason reason, void Function() finish) {
            final call = '${want.length}'.padLeft(32, '0');
            calls.enter(CallState.incoming, call: call);
            pass(async);
            finish();
            pass(async);
            want.add(reason);
            expect(alert.log.last, 'end $call ${reason.wire}');
            // 迟到的重复推送：系统界面又响了，也要停
            alert.log.clear();
            c.handle(push(call: call));
            expect(alert.log, ['end $call ${reason.wire}']);
          }

          end(SystemCallEndReason.answeredElsewhere,
              () => calls.finish(notice: CallNotice.answeredElsewhere));
          end(SystemCallEndReason.unanswered,
              () => calls.finish(reason: CallEndReason.timeout));
          end(SystemCallEndReason.declined,
              () => calls.finish(reason: CallEndReason.rejected));
          end(SystemCallEndReason.failed,
              () => calls.finish(reason: CallEndReason.error));
          end(SystemCallEndReason.failed,
              () => calls.finish(notice: CallNotice.contactKeyChanged));
          end(SystemCallEndReason.remoteEnded, calls.finish);
        }));

    test('最多留 4 份，先丢已结束的', () => run((async) {
          String call(int i) => '$i'.padLeft(32, '0');
          c.handle(push(call: call(0)));
          c.handle(push(call: call(1), ttl: 0));
          for (var i = 2; i < 5; i++) {
            c.handle(push(call: call(i)));
          }
          expect(alert.log, ['end ${call(1)} unanswered']);
          c.handle(push(call: call(5)));
          expect(alert.log.last, 'end ${call(0)} remote_ended');
        }, isOnline: false));

    test('全部作废：系统来电以失败结束，之后点接听无效', () => run((async) {
          c.handle(push());
          calls.enter(CallState.incoming);
          pass(async);
          c.failAll();
          expect(alert.log.last, 'end $id failed');
          c.handle(const SystemCallAnswer(id, 7));
          expect(answered, isEmpty);
        }));

    group('由谁呈现', () {
      test('iOS：CallKit 启用时一律系统，前台也一样；拨出的由 CallService 收掉', () => run((async) {
            calls.enter(CallState.incoming);
            pass(async);
            expect(c.presentationFor(id), CallPresentation.system);
            expect(alert.log, ['show $id 7']);
            calls.finish();
            calls.enter(CallState.outgoing, call: otherId);
            calls.finish();
            pass(async);
            expect(alert.log.where((l) => l.contains(otherId)), isEmpty);
          }, lifecycle: AppLifecycleState.resumed));

      test('iOS：CallKit 禁用时应用内', () => run((async) {
            calls.enter(CallState.incoming);
            calls.finish();
            pass(async);
            expect(c.presentationFor(id), CallPresentation.inApp);
            expect(alert.log.where((l) => l.startsWith('show')), isEmpty);
          }, systemCalls: false));

      test('安卓：前台应用内，切到后台转给系统，切回来撤掉通知', () => run((async) {
            final changes = <CallPresentation>[];
            c.presentationChanges.listen((e) => changes.add(e.presentation));
            calls.enter(CallState.incoming);
            pass(async);
            expect(c.presentationFor(id), CallPresentation.inApp);
            expect(alert.log, isEmpty);
            c.didChangeLifecycle(AppLifecycleState.inactive);
            expect(c.presentationFor(id), CallPresentation.inApp,
                reason: '下拉通知栏不算后台');
            c.didChangeLifecycle(AppLifecycleState.paused);
            expect(c.presentationFor(id), CallPresentation.system);
            pass(async);
            c.didChangeLifecycle(AppLifecycleState.resumed);
            expect(alert.log, ['show $id 7', 'end $id answered_elsewhere']);
            pass(async);
            expect(changes, [CallPresentation.system, CallPresentation.inApp]);
            pass(async, 60);
            expect(alert.log, hasLength(2), reason: '应用内响铃不归这里计时');
            c.didChangeLifecycle(AppLifecycleState.paused);
          },
              platform: TargetPlatform.android,
              lifecycle: AppLifecycleState.resumed));

      test('安卓：后台时系统；点了接听回到前台也不再弹应用内的', () => run((async) {
            expect(c.presentationFor(id), CallPresentation.system);
            c.handle(push());
            c.handle(const SystemCallAnswer(id, 7));
            c.didChangeLifecycle(AppLifecycleState.resumed);
            calls.enter(CallState.incoming);
            expect(c.presentationFor(id), CallPresentation.system);
            pass(async);
            expect(answered, ['$id 7']);
            expect(alert.log, isEmpty);
          }, platform: TargetPlatform.android));

      test('安卓：收到推送时在前台、offer 到时已在后台，补一次通知；反过来撤掉', () => run((async) {
            c.handle(push());
            c.didChangeLifecycle(AppLifecycleState.paused);
            calls.enter(CallState.incoming);
            pass(async);
            expect(alert.log, ['show $id 7']);
            calls.finish();
            pass(async);
            alert.log.clear();
            c.handle(push(call: otherId));
            c.didChangeLifecycle(AppLifecycleState.resumed);
            calls.enter(CallState.incoming, call: otherId);
            pass(async);
            expect(alert.log, ['end $otherId answered_elsewhere']);
          },
              platform: TargetPlatform.android,
              lifecycle: AppLifecycleState.resumed));

      test('iOS：系统没响起来（勿扰等），在后台保持安静，到了前台才由应用内响', () => run((async) {
            alert.shows = false;
            final changes = <CallPresentation>[];
            c.presentationChanges.listen((e) => changes.add(e.presentation));
            calls.enter(CallState.incoming);
            pass(async);
            expect(c.presentationFor(id), CallPresentation.system);
            expect(changes, isNot(contains(CallPresentation.inApp)));
            c.didChangeLifecycle(AppLifecycleState.resumed);
            pass(async);
            expect(c.presentationFor(id), CallPresentation.inApp);
            expect(changes.last, CallPresentation.inApp);
            c.didChangeLifecycle(AppLifecycleState.paused);
            pass(async);
            expect(changes.last, CallPresentation.system);
          }));

      test('iOS：系统没响起来、应用在前台：立刻由应用内响', () => run((async) {
            alert.shows = false;
            calls.enter(CallState.incoming);
            pass(async);
            expect(c.presentationFor(id), CallPresentation.inApp);
          }, lifecycle: AppLifecycleState.resumed));

      test('全部作废时，已经接通的那一通不收系统界面，否则会没有声音', () => run((async) {
            c.handle(push());
            c.handle(const SystemCallAnswer(id, 7));
            calls.enter(CallState.incoming);
            pass(async);
            calls.enter(CallState.connected);
            pass(async);
            c.failAll();
            expect(alert.log.where((l) => l.startsWith('end')), isEmpty);
          }));

      test('安卓：系统没响起来就改由应用内响；下次切到后台再试', () => run((async) {
              alert.shows = false;
              final changes = <CallPresentation>[];
              c.presentationChanges.listen((e) => changes.add(e.presentation));
              calls.enter(CallState.incoming);
              pass(async);
              expect(c.presentationFor(id), CallPresentation.inApp);
              expect(changes, [CallPresentation.inApp]);
              alert.shows = true;
              c.didChangeLifecycle(AppLifecycleState.resumed);
              c.didChangeLifecycle(AppLifecycleState.paused);
              pass(async);
              expect(c.presentationFor(id), CallPresentation.system);
              expect(changes.last, CallPresentation.system);
            }, platform: TargetPlatform.android));

      test('电脑：不变；通话号不是 32 位十六进制的也走应用内', () => run((async) {
            expect(c.presentationFor('123-456'), CallPresentation.inApp);
            DesktopLayout.debugOverride = true;
            calls.enter(CallState.incoming);
            pass(async);
            expect(c.presentationFor(id), CallPresentation.inApp);
            expect(alert.log, isEmpty);
          }));
    });
  });

  group('反例（7.1）：真的 CallService，校验通过且点了接听之前不开麦克风', () {
    late Server server;
    late FakeKeySource keys;
    late Person alicePerson, bobPerson;
    late Phone bob;
    late Uint8List sessionKey;
    late CallAlertCoordinator c;
    late FakeAlert alert;
    late int failed;

    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final name in [
        'com.ryanheise.audio_session',
        'com.ryanheise.av_audio_session',
        'com.ryanheise.android_audio_manager',
        'FlutterWebRTC.Method',
      ]) {
        messenger.setMockMethodCallHandler(
            MethodChannel(name), (_) async => null);
      }
      await openMemoryBox(AppConfig.keysBox);
      await openMemoryBox(AppConfig.sessionsBox);
      server = Server();
      alicePerson = await Person.create();
      bobPerson = await Person.create();
      sessionKey = await alicePerson.sessionWith(bobPerson.key);
      keys = FakeKeySource()
        ..current[aliceId] = alicePerson.key.base64
        ..current[bobId] = bobPerson.key.base64;
    });
    tearDown(() async {
      bob.call.hangup();
      await settle();
      await Hive.close();
    });

    void start() {
      bob = Phone(server, bobId, FakeSignal(bobId, bobPerson, keys), sdpB, true);
      alert = FakeAlert();
      failed = 0;
      c = CallAlertCoordinator(
        callService: bob.call,
        alert: alert,
        systemCalls: true,
        ensureAlive: () async {},
        isConnected: () => true,
        onConnected: const Stream.empty(),
        presentAnsweredCall: (callId, _) => bob.call.answerIncoming(callId),
        onAnswerFailed: (_, __) => failed++,
      );
    }

    /// Alice 的一条真 offer。[key] 不对就解不开。
    Future<WsMessage> offer({Uint8List? key, DateTime? at}) async {
      final session = CallerCallSession(
          sessionKey: key ?? sessionKey,
          callerUserId: aliceId,
          calleeUserId: bobId);
      return WsMessage(
        type: WsMessageType.callOffer,
        fromUserId: aliceId,
        toUserId: bobId,
        ciphertext: await session.createOffer(sdpA, now: at),
        metadata: {'call_id': session.callId},
        timestamp: 0,
      );
    }

    /// 系统界面在响，用户点了接听。
    void tapAnswer(String callId, {int from = aliceId}) {
      c.handle(SystemCallIncoming(callId, from,
          DateTime.now().millisecondsSinceEpoch + 40000));
      c.handle(SystemCallAnswer(callId, from));
    }

    void expectClosed() {
      expect(bob.streams, isEmpty, reason: '没有开麦克风');
      expect(bob.pcs, isEmpty, reason: '没有建连接');
      expect(server.sent('call_answer'), isEmpty);
    }

    test('对照：offer 合规，点了接听才开麦克风并接通', () async {
      start();
      final msg = await offer();
      final callId = msg.metadata!['call_id'] as String;
      c.handle(SystemCallIncoming(
          callId, aliceId, DateTime.now().millisecondsSinceEpoch + 40000));
      server.deliver(msg);
      await settle();
      expect(bob.call.state, CallState.incoming);
      expectClosed();
      c.handle(SystemCallAnswer(callId, aliceId));
      await settle();
      expect(bob.call.state, CallState.connected);
      expect(bob.streams, hasLength(1));
      expect(server.sent('call_answer'), hasLength(1));
      c.dispose();
    });

    test('1 点了接听但 offer 没到', () {
      fakeAsync((async) {
        start();
        tapAnswer(id);
        async.elapse(const Duration(seconds: 60));
        expectClosed();
        expect(alert.log, ['end $id failed']);
        expect(failed, 1);
        c.dispose();
      });
    });

    test('2 offer 的发送方和推送里的主叫不同', () async {
      start();
      final msg = await offer();
      final callId = msg.metadata!['call_id'] as String;
      tapAnswer(callId, from: 99);
      server.deliver(msg);
      await settle();
      expect(bob.call.state, CallState.incoming, reason: '来电本身有效，走应用内');
      expectClosed();
      expect(alert.log, ['end $callId failed']);
      expect(c.presentationFor(callId), CallPresentation.inApp);
      c.dispose();
    });

    test('3 offer 被拒绝，有提示：立刻结束', () async {
      start();
      final msg =
          await offer(at: DateTime.now().add(const Duration(hours: 1)));
      final callId = msg.metadata!['call_id'] as String;
      tapAnswer(callId);
      server.deliver(msg);
      await settle();
      expect(bob.notices, [CallNotice.clockSkew]);
      expectClosed();
      expect(alert.log, ['end $callId failed']);
      expect(failed, 1);
      c.dispose();
    });

    test('3 offer 解不开，没有任何提示：等满 10 秒结束', () async {
      final mallory = await Person.create();
      final msg = await offer(key: await mallory.sessionWith(bobPerson.key));
      final callId = msg.metadata!['call_id'] as String;
      fakeAsync((async) {
        start();
        tapAnswer(callId);
        server.deliver(msg);
        async.elapse(const Duration(seconds: 9));
        expect(bob.rang, isFalse);
        expect(alert.log, isEmpty);
        async.elapse(const Duration(seconds: 1));
        expect(alert.log, ['end $callId failed']);
        expectClosed();
        c.dispose();
      });
    });
  });
}
