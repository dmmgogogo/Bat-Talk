// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 不依赖界面的启动路径（docs/background-call-ringing-plan.md 5.3）。
// 登录态、身份钥、密码都用真的服务和内存 box，只换掉长连接和原生通道。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/call_alert_coordinator.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_wake.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/push_token_service.dart';
import 'package:bat_talk/services/system_call_alert.dart';
import 'package:bat_talk/services/update/update_coordinator.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:bat_talk/services/update_service.dart' show UpdateStatus;
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/widgets/upgrade_dialog.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

const id = '00112233445566778899aabbccddeeff';
const pushChannel = MethodChannel('secure_chat/push');

class FakeAlert extends NoSystemCallAlert {
  final controller = StreamController<SystemCallEvent>.broadcast();
  final List<String> log = [];
  PendingSystemCalls pending = const PendingSystemCalls();
  Completer<void>? holdCapabilities;
  SystemCallCapabilities capability = const SystemCallCapabilities(system: true);
  final List<String> acked = [];
  final List<int?> readyUsers = [];
  @override
  Future<void> ackPending(String callId) async => acked.add(callId);

  @override
  Stream<SystemCallEvent> get events => controller.stream;
  @override
  Future<SystemCallCapabilities> capabilities() async {
    await holdCapabilities?.future;
    return capability;
  }

  @override
  Future<void> setReady(bool ready, {int? userId}) async {
    log.add('ready $ready');
    readyUsers.add(userId);
  }
  @override
  Future<bool> show(String callId, int fromUserId, int expMs) async {
    log.add('show $callId');
    return true;
  }
  @override
  Future<void> end(String callId, SystemCallEndReason reason) async =>
      log.add('end $callId ${reason.wire}');
  @override
  Future<PendingSystemCalls> takePending() async {
    final taken = pending;
    pending = const PendingSystemCalls();
    return taken;
  }
}

class FakeWs implements WebSocketService {
  int alive = 0, closed = 0;
  @override
  bool isConnected = false;
  @override
  Stream<void> get onConnected => const Stream.empty();
  @override
  Future<void> ensureAlive(
      {Duration timeout = const Duration(seconds: 2)}) async {
    alive++;
    isConnected = true;
  }

  @override
  void disconnect() {
    closed++;
    isConnected = false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeCalls implements CallService {
  final states = StreamController<CallStateEvent>.broadcast();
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
  Stream<RefusedCall> get noticeStream => const Stream.empty();
  @override
  Future<void> answerIncoming(String? callId) async => log.add('answer $callId');
  @override
  void useSystemAudio(String callId) {}
  @override
  void endForDeviceRemoval() => log.add('end');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  void ring() {
    state = CallState.incoming;
    callId = id;
    remoteUserId = 7;
    states.add(CallStateEvent(state: state, callId: id, remoteUserId: 7));
  }
}

SystemCallIncoming incoming() => SystemCallIncoming(
    id, 7, DateTime.now().millisecondsSinceEpoch + 40000);

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;

  group('ensureStarted', () {
    late FakeAlert alert;
    late FakeWs ws;
    late FakeCalls calls;
    late CallWake wake;
    late int started, failed;
    late Box user, keys;

    setUpAll(() {
      // 创建 5 秒后会补报推送，会落到用例结束之后。放进假时钟，不让它触发
      fakeAsync((_) => AuthService());
    });
    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      mockPlugins();
      await openMemoryBox(AppConfig.settingsBox);
      user = await openMemoryBox(AppConfig.userBox);
      keys = await openMemoryBox(AppConfig.keysBox);
      await openMemoryBox(AppConfig.sessionsBox);
      await user.putAll({
        'token': 't',
        'user_id': 42,
        'auth_state': AuthSession.stateFull,
        'has_password': true,
      });
      await keys.put('${prefixOf(42)}local_keypair',
          await (await Person.create()).storedJson());
      AuthService().passwordSetupPending = false;
      alert = FakeAlert();
      ws = FakeWs();
      calls = FakeCalls();
      started = failed = 0;
      wake = CallWake.withDependencies(
        alert: alert,
        callService: calls,
        wsService: ws,
        startCalls: () {
          if (started == 0) {
            expect(ws.alive, 0, reason: '先订阅再连接，补投的来电才不会漏');
          }
          started++;
        },
      )
        ..onAnswerFailed = ((_, __) => failed++)
        ..attach();
    });
    tearDown(() async {
      wake.debugReset();
      AuthService().passwordSetupPending = false;
      debugDefaultTargetPlatformOverride = null;
      await Hive.close();
    });

    void expectBlocked() {
      expect(started, 0);
      expect(ws.alive, 0, reason: '不连长连接');
      expect(alert.log, contains('ready false'));
      expect(alert.log, isNot(contains('ready true')));
    }

    final blocked = <String, Future<void> Function()>{
      '未登录': () => user.delete('token'),
      '身份钥未就绪': () => keys.delete('${prefixOf(42)}local_keypair'),
      '待设密码': () async => AuthService().passwordSetupPending = true,
      '缓存是没有密码': () => user.put('has_password', false),
      '不知道有没有密码': () => user.delete('has_password'),
      '只读（服务器上已换了钥）': () =>
          keys.put('${prefixOf(42)}identity_mismatch', true),
      '会话待授权': () => user.put('auth_state', 'pending'),
    };
    for (final MapEntry(key: name, value: arrange) in blocked.entries) {
      test('$name：不启动，点了接听也不接，系统来电以失败结束', () async {
        await arrange();
        alert.pending = PendingSystemCalls(
            incoming: [incoming()], actions: const [SystemCallAnswer(id, 7)]);
        calls.ring();
        expect(await wake.ensureStarted(), isFalse);
        expectBlocked();
        expect(alert.log.where((l) => l.startsWith('end')), ['end $id failed']);
        alert.controller.add(const SystemCallAnswer(id, 7));
        await pumpEventQueue();
        expectBlocked();
        expect(calls.log, isEmpty);
        expect(failed, 2, reason: '每次点接听都有提示');
        expect(alert.acked, [id, id]);
      });
    }

    test('正常打开和被推送拉起先后、同时发生：只初始化一次，每次都确认长连接', () async {
      alert.controller.add(incoming());
      alert.controller.add(const SystemCallAnswer(id, 7));
      await Future.wait([
        wake.startIfPending(),
        wake.ensureStarted(passwordChecked: true),
        wake.ensureStarted(),
      ]);
      expect(await wake.ensureStarted(passwordChecked: true), isTrue);
      expect(started, 1);
      expect(ws.alive, greaterThanOrEqualTo(4));
      expect(alert.log.toSet(), {'ready true'});
      expect(alert.readyUsers.toSet(), {42});
      expect(wake.hasPendingAnswer, isTrue);
      expect(calls.log, isEmpty, reason: 'offer 还没到');
      calls.ring();
      await pumpEventQueue();
      expect(calls.log, ['answer $id']);
    });

    group('强制升级', () {
      final updates = UpdateCoordinator.instance;
      final dialog = find.byType(UpgradeDialog);

      /// 真实的顺序：升级先订阅通话状态，[CallWake] 启动时协调器后订阅。
      Future<void> follow(WidgetTester tester) async {
        // setUp 里建的走真实时钟，这里要跟着用例的时钟走
        wake.debugReset();
        wake = CallWake.withDependencies(
            alert: alert, callService: calls, wsService: ws, startCalls: () {})
          ..onAnswerFailed = ((_, __) => failed++)
          ..attach();
        final stop = followCallsForUpdate(wake: wake, calls: calls);
        addTearDown(() {
          stop();
          updates.debugReset();
        });
        updates.runCheck = (_) async => const UpdateStatus(
            force: true,
            latest: ReleaseInfo(
                platform: ReleasePlatform.ios,
                version: '1.10.0+99',
                buildNumber: 99));
        await tester.pumpWidget(
            MaterialApp(navigatorKey: navigatorKey, home: const Scaffold()));
      }

      Future<void> check(WidgetTester tester) async {
        await updates.checkOnLaunch();
        updates.onCallChanged();
        await tester.pumpAndSettle();
      }

      Future<void> answer(WidgetTester tester) async {
        alert.controller.add(const SystemCallAnswer(id, 7));
        for (var i = 0; i < 20 && !wake.started; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        await tester.pump();
        expect(wake.started, isTrue);
        expect(wake.pendingAnswer.value, isTrue);
      }

      void end() {
        calls.state = CallState.idle;
        calls.states.add(CallStateEvent(
            state: CallState.ended, callId: id, remoteUserId: 7));
      }

      testWidgets('从系统界面接听的通话：途中不弹，结束后补弹', (tester) async {
        await follow(tester);
        await answer(tester);
        calls.ring();
        await tester.pump();
        calls.state = CallState.connected;
        await check(tester);
        expect(dialog, findsNothing);
        end();
        await tester.pumpAndSettle();
        expect(wake.hasPendingAnswer, isFalse);
        expect(dialog, findsOneWidget);
        expect(find.text('Later'), findsNothing);
        wake.debugReset();
        debugDefaultTargetPlatformOverride = null;
      });

      testWidgets('已经弹着时从系统界面接听：通话中可以关，结束后又关不掉', (tester) async {
        await follow(tester);
        await check(tester);
        expect(find.text('Later'), findsNothing);
        await answer(tester);
        calls.ring();
        await tester.pumpAndSettle();
        expect(find.text('Later'), findsOneWidget);
        end();
        await tester.pumpAndSettle();
        expect(dialog, findsOneWidget);
        expect(find.text('Later'), findsNothing);
        wake.debugReset();
        debugDefaultTargetPlatformOverride = null;
      });

      testWidgets('点了接听却等不到来电，没有任何通话事件：放弃后补弹', (tester) async {
        await follow(tester);
        await answer(tester);
        await check(tester);
        expect(dialog, findsNothing);
        await tester.pump(const Duration(seconds: 11));
        await tester.pumpAndSettle();
        expect(failed, 1);
        expect(dialog, findsOneWidget);
        wake.debugReset();
        debugDefaultTargetPlatformOverride = null;
      });
    });

    test('没有待办：不抢在界面前面启动', () async {
      await wake.startIfPending();
      expect(started, 0);
      expect(ws.alive, 0);
      expect(alert.log, isEmpty);
    });

    test('冷启动时原生已经在响、已点接听', () async {
      alert.pending = PendingSystemCalls(
          incoming: [incoming()], actions: const [SystemCallAnswer(id, 7)]);
      await wake.startIfPending();
      expect(started, 1);
      expect(wake.presentationFor(id), CallPresentation.system);
      final presented = <String>[];
      wake.presentAnsweredCall =
          (callId, from) async => presented.add('$callId $from');
      calls.ring();
      await pumpEventQueue();
      expect(presented, ['$id 7']);
      expect(calls.log, isEmpty);
    });

    test('本机数据没打开：不启动也不打开，事件留着，打开后处理', () async {
      await Hive.close();
      alert.controller.add(incoming());
      alert.controller.add(const SystemCallAnswer(id, 7));
      await pumpEventQueue();
      expect(await wake.ensureStarted(), isFalse);
      expect(Hive.isBoxOpen(AppConfig.userBox), isFalse);
      expect(Hive.isBoxOpen(AppConfig.keysBox), isFalse);
      expect(alert.log, isEmpty);
      expect(wake.hasPendingAnswer, isTrue);
    });

    test('先被拦下，登录或设好密码后还能启动', () async {
      await user.put('has_password', false);
      expect(await wake.ensureStarted(), isFalse);
      // 界面问过服务器，查不到而放行
      expect(await wake.ensureStarted(passwordChecked: true), isTrue);
      expect(started, 1);
      expect(await wake.ensureStarted(), isTrue);
      expect(started, 1);
    });

    test('启动途中登出：不启动', () async {
      alert.holdCapabilities = Completer();
      final result = wake.ensureStarted();
      await pumpEventQueue();
      await user.delete('token');
      alert.holdCapabilities!.complete();
      expect(await result, isFalse);
      expectBlocked();
    });

    test('没问到系统界面的能力（超时一次）：iOS 仍按有来处理，不会两边一起响', () async {
      alert.capability = const SystemCallCapabilities(
          system: false, reason: SystemCallCapabilities.unavailable);
      await wake.ensureStarted();
      expect(wake.presentationFor(id), CallPresentation.system);
      wake.debugReset();
      alert.capability =
          const SystemCallCapabilities(system: false, reason: 'region');
      wake.attach();
      await wake.ensureStarted();
      expect(wake.presentationFor(id), CallPresentation.inApp);
    });

    test('被闸门停掉后恢复就绪：重建协调器，系统来电照样能接', () async {
      await wake.ensureStarted();
      final key = '${prefixOf(42)}identity_mismatch';
      await keys.put(key, true);
      expect(await wake.syncReady(), isFalse);
      expect(wake.coordinator, isNull);
      await keys.delete(key);
      expect(await wake.syncReady(), isTrue);
      expect(wake.coordinator, isNotNull);
      alert.controller.add(incoming());
      alert.controller.add(const SystemCallAnswer(id, 7));
      await pumpEventQueue();
      calls.ring();
      await pumpEventQueue();
      expect(calls.log, ['answer $id']);
    });

    test('从没启动过、或已经登出的，syncReady 不负责启动', () async {
      expect(await wake.syncReady(), isTrue);
      expect(wake.started, isFalse);
      await wake.ensureStarted();
      wake.sessionEnded();
      expect(await wake.syncReady(), isTrue);
      expect(wake.started, isFalse);
    });

    test('联网核对没通过：停掉，来电以失败结束，断开长连接', () async {
      await wake.ensureStarted();
      calls.ring();
      await pumpEventQueue();
      await keys.put('${prefixOf(42)}identity_mismatch', true);
      await wake.gateClosed();
      expect(alert.log.skip(1), ['show $id', 'ready false', 'end $id failed']);
      expect(calls.log, ['end']);
      expect(ws.closed, 1);
      expect(wake.started, isFalse);
      alert.controller.add(const SystemCallAnswer(id, 7));
      await pumpEventQueue();
      expect(calls.log, ['end'], reason: '不能再接');
    });

    test('没启动过时核对没通过：只告诉原生', () async {
      await wake.gateClosed();
      expect(alert.log, ['ready false']);
      expect(ws.closed, 0);
      expect(calls.log, isEmpty);
    });
  });

  group('iOS 重启后没解锁过', () {
    late Directory dir;
    late Object? answer;
    late int asked;

    setUp(() async {
      asked = 0;
      dir = await Directory.systemTemp.createTemp('protected');
      UpdateCoordinator.instance.runCheck = (_) async => const UpdateStatus();
      messenger.setMockMethodCallHandler(pushChannel, (call) async {
        if (call.method != 'isProtectedDataAvailable') return null;
        asked++;
        final a = answer;
        if (a is Exception) throw a;
        return a;
      });
    });
    tearDown(() async {
      messenger.setMockMethodCallHandler(pushChannel, null);
      UpdateCoordinator.instance.debugReset();
      CallWake().debugReset();
      await Hive.close();
      await dir.delete(recursive: true);
    });

    /// 上次运行留下的数据，内容随便写：打开它就会被当成损坏而截断。
    Map<String, List<int>> seed() {
      final files = <String, List<int>>{};
      for (final name in [AppConfig.keysBox, AppConfig.userBox]) {
        files[name] = List.generate(64, (i) => 255 - i);
        File('${dir.path}/$name.hive').writeAsBytesSync(files[name]!);
      }
      return files;
    }

    /// 在等的时候来了电话、点了通知，都不能去碰数据。
    Future<void> waitLocked(Map<String, List<int>> files) async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await CallWake().ensureStarted();
      debugOpenNotification({'type': 'message', 'from_user_id': 7});
      await Future<void>.delayed(const Duration(milliseconds: 900));
      expect(asked, greaterThan(1), reason: '事件丢了也会再问');
      for (final MapEntry(key: name, value: bytes) in files.entries) {
        expect(Hive.isBoxOpen(name), isFalse);
        expect(File('${dir.path}/$name.hive').readAsBytesSync(), bytes);
      }
      expect(dir.listSync(), hasLength(files.length));
    }

    Future<void> unlock() => messenger.handlePlatformMessage(
        pushChannel.name,
        pushChannel.codec
            .encodeMethodCall(const MethodCall('onProtectedDataAvailable')),
        (_) {});

    for (final (name, value) in [
      ('明确说不可读', false),
      ('没有回答', null),
      ('原生出错', PlatformException(code: 'x')),
      ('原生没有实现', MissingPluginException()),
    ]) {
      test('$name：不初始化、不打开、不改动任何本机数据', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        Hive.init(dir.path);
        answer = value;
        final files = seed();
        var inits = 0;
        // 走到初始化就停，不启动界面
        final done = expectLater(openLocalDataAndLaunch(initHive: () async {
          inits++;
          throw const FormatException('stop');
        }), throwsFormatException);
        await waitLocked(files);
        expect(inits, 0);
        answer = true;
        await unlock();
        await done;
        expect(inits, 1);
      });
    }

    testWidgets('解锁后走完启动', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      tester.platformDispatcher.textScaleFactorTestValue = 0.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      answer = false;
      Hive.init(dir.path);
      await tester.runAsync(() async {
        unawaited(openLocalDataAndLaunch(initHive: () async {}));
        await waitLocked(const {});
      });
      expect(find.byType(SecureChatApp), findsNothing);
      answer = true;
      await tester.runAsync(unlock);
      for (var i = 0;
          i < 500 && find.byType(LoginScreen).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.byType(LoginScreen), findsOneWidget);
      // 没登录启动的，之后登录时推送 token 也要转得过去
      final tokens = <String?>[];
      final sub = PushTokenService()
          .tokenRefreshStream
          .listen((r) => tokens.add(r.token));
      await tester.runAsync(() async {
        await messenger.handlePlatformMessage(
            pushChannel.name,
            pushChannel.codec.encodeMethodCall(
                const MethodCall('onPushTokenRefresh', 'tok')),
            (_) {});
        await pumpEventQueue();
      });
      expect(tokens, ['tok']);
      unawaited(sub.cancel());
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 1));
      UpdateCoordinator.instance.debugReset();
      debugDefaultTargetPlatformOverride = null;
    });

    test('只要没有明确说可读，事件到了也要再问一次', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      answer = false;
      final gate = ProtectedData();
      var open = false;
      final done = gate.wait().then((_) => open = true);
      await pumpEventQueue();
      gate.onAvailable();
      await pumpEventQueue();
      expect((open, asked), (false, 2));
      answer = true;
      gate.onAvailable();
      await done;
      expect(asked, 3);
      debugDefaultTargetPlatformOverride = null;
    });

    test('安卓不用等', () async {
      answer = false;
      await ProtectedData().wait();
      expect(asked, 0);
    });
  });
}
