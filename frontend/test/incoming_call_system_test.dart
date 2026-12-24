// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 系统来电界面和应用内来电框的交接（docs/background-call-ringing-plan.md 5.2、5.4）。
// 走真实的 CallWake、协调器、CallService 和来电管理器，信令从假的 WebSocket 进来，原生只有通道。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_wake.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/incoming_call_overlay.dart';
import 'package:bat_talk/ui/screens/call/start_call.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'call_offer_test_helper.dart';
import 'contact_key_test_helpers.dart';

class _Sink implements WebSocketSink {
  final List<Map<String, dynamic>> sent;
  _Sink(this.sent);
  @override
  void add(dynamic event) =>
      sent.add(jsonDecode(event as String) as Map<String, dynamic>);
  @override
  Future close([int? closeCode, String? closeReason]) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Channel implements WebSocketChannel {
  final incoming = StreamController<dynamic>(sync: true);
  final List<Map<String, dynamic>> sent = [];
  @override
  Stream get stream => incoming.stream;
  @override
  late final WebSocketSink sink = _Sink(sent);
  @override
  Future<void> get ready => Future.value();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _NoServer extends IOOverrides {
  @override
  Future<ServerSocket> serverSocketBind(dynamic address, int port,
          {int backlog = 0, bool v6Only = false, bool shared = false}) =>
      Completer<ServerSocket>().future;
}

/// 已经在响的一通视频来电，接听立刻成功。
class _Calls implements CallService {
  final states = StreamController<CallStateEvent>.broadcast();
  final List<String> log = [];
  @override
  CallState state = CallState.incoming;
  @override
  String? callId = 'v1';
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  Stream<RefusedCall> get noticeStream => const Stream.empty();
  @override
  final ValueNotifier<CallVideoState> videoState = ValueNotifier(
      CallVideoState.start(
          encrypted: true, isOutgoing: false, intent: CallMedia.video));
  @override
  void openCameraOnConnect(String? callId) => log.add('开摄像头 $callId');
  @override
  Future<void> answerIncoming(String? callId) async {
    log.add('接听 $callId');
    state = CallState.connected;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

String _jwt() {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400 * 365;
  return '${seg({'alg': 'none'})}.${seg({'exp': exp, 'user_id': 2})}.sig';
}

const alertChannel = MethodChannel('secure_chat/call_alert');

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late _Channel channel;
  late AppText t;

  /// 应用内铃声、原生收到的调用、推出来的通话页。
  final rings = <String>[], native = <String>[];
  final shown = <CallTarget>[];
  late bool systemRings;
  var serial = 0;
  late String id;
  String nextId() => (++serial).toRadixString(16).padLeft(32, '0');

  setUpAll(() {
    IOOverrides.global = _NoServer();
    // 它的定时器不落到用例里。连接前的换证也留在了那个时区，去掉
    fakeAsync((_) => AuthService());
    WebSocketService().beforeConnect = null;
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.ryanheise.just_audio.methods'),
        (call) async => call.method == 'init'
            ? await Completer<Object?>().future
            : <String, dynamic>{});
    messenger.setMockMethodCallHandler(
        const MethodChannel('secure_chat/ringtone'), (call) async {
      rings.add(call.method);
      return true;
    });
    messenger.setMockMethodCallHandler(alertChannel, (call) async {
      final args = call.arguments;
      native.add([
        call.method,
        if (args is Map && args['callId'] != null) args['callId'],
        if (args is Map && args['reason'] != null) args['reason'],
        if (call.method == 'setFriendNames') args,
        if (args is String) args,
      ].join(' '));
      return switch (call.method) {
        'capabilities' => {'system': true},
        'show' => systemRings,
        _ => null,
      };
    });
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.av_audio_session',
      'com.ryanheise.android_audio_manager',
    ]) {
      messenger.setMockMethodCallHandler(
          MethodChannel(name), (_) async => null);
    }
  });
  late TestCaller caller;
  setUp(() async {
    id = nextId();
    systemRings = true;
    final settings = await openMemoryBox(AppConfig.settingsBox);
    await settings.put('app_language', AppLanguage.zh.code);
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    final user = await openMemoryBox(AppConfig.userBox);
    await user.putAll({
      'token': _jwt(),
      'user_id': 2,
      'auth_state': AuthSession.stateFull,
      'has_password': true,
    });
    AuthService().passwordSetupPending = false;
    WebSocketService().resetForTest();
    caller = await TestCaller.setUp();
    t = AppText(AppLanguageNotifier.currentLanguage());
    shown.clear();
    presentCall = (_, call, {onReady}) async {
      shown.add(call);
      onReady?.call();
    };
  });
  tearDown(() async {
    presentCall = pushCallScreen;
    debugDefaultTargetPlatformOverride = null;
    await Hive.close();
  });
  tearDownAll(() => IOOverrides.global = null);

  Future<void> wait(WidgetTester tester) => tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));

  /// 最多等 3 秒，等不到也返回，由后面的断言报错。
  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 150 && !done(); i++) {
      await wait(tester);
    }
  }

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 300));
      await wait(tester);
    }
  }

  void lifecycle(WidgetTester tester, AppLifecycleState state) {
    const order = [
      AppLifecycleState.resumed,
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];
    final from = order.indexOf(
        tester.binding.lifecycleState ?? AppLifecycleState.resumed);
    final to = order.indexOf(state);
    for (var i = from; i != to; i += to > from ? 1 : -1) {
      tester.binding
          .handleAppLifecycleStateChanged(order[i + (to > from ? 1 : -1)]);
    }
    if (from == to) tester.binding.handleAppLifecycleStateChanged(state);
  }

  /// 应用已经起来，长连接已连上。
  Future<void> start(WidgetTester tester, TargetPlatform platform,
      {AppLifecycleState state = AppLifecycleState.resumed}) async {
    debugDefaultTargetPlatformOverride = platform;
    // 用例中途失败时不影响后面的
    addTearDown(CallWake().debugReset);
    lifecycle(tester, AppLifecycleState.resumed);
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        navigatorKey: navigatorKey,
        home: const Scaffold(body: Text('home')),
      ),
    ));
    channel = _Channel();
    WebSocketService().channelFactory = (_) => channel;
    await tester.runAsync(() async {
      CallWake().attach();
      expect(await CallWake().ensureStarted(), isTrue);
      for (var i = 0; i < 100 && !WebSocketService().isConnected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(WebSocketService().isConnected, isTrue);
    });
    lifecycle(tester, state);
    await wait(tester);
    rings.clear();
    native.clear();
  }

  Future<void> finish(WidgetTester tester) async {
    lifecycle(tester, AppLifecycleState.resumed);
    CallService().endForDeviceRemoval();
    CallWake().debugReset();
    IncomingCallManager().dispose();
    WebSocketService().disconnect();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
    debugDefaultTargetPlatformOverride = null;
  }

  Future<void> deliver(WidgetTester tester, String type,
          Map<String, dynamic> metadata, [String? content]) =>
      tester.runAsync(() async {
        channel.incoming.add(jsonEncode({
          'type': type,
          'from_user_id': 1,
          'to_user_id': 2,
          'ciphertext': content,
          'metadata': metadata,
          'timestamp': 0,
        }));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
  Future<void> offer(WidgetTester tester, String callId) async {
    final content = await tester.runAsync(() => caller.offer(callId));
    await deliver(tester, 'call_offer', {'call_id': callId}, content);
    // 等解密，机器忙时要久一点
    await waitFor(tester, () => CallService().callId == callId);
    await wait(tester);
  }

  Future<void> fromNative(WidgetTester tester, String method, Object? args) =>
      tester.runAsync(() async {
        await messenger.handlePlatformMessage(alertChannel.name,
            alertChannel.codec.encodeMethodCall(MethodCall(method, args)),
            (_) {});
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
  Future<void> push(WidgetTester tester, String callId, {int ttl = 40000}) =>
      fromNative(tester, 'onIncoming', {
        'callId': callId,
        'fromUserId': 1,
        'expMs': DateTime.now().millisecondsSinceEpoch + ttl,
      });
  Future<void> answer(WidgetTester tester, String callId) => fromNative(
      tester, 'onAnswer', {'callId': callId, 'fromUserId': 1});

  final dialog = find.byIcon(Icons.call_end_rounded);
  List<String> calls(String method) =>
      native.where((l) => l.startsWith('$method ')).toList();

  testWidgets('系统已经在响，来的却是明文 offer：每次都收掉系统界面，应用内不响', (tester) async {
    await start(tester, TargetPlatform.iOS, state: AppLifecycleState.paused);
    for (final callId in [id, nextId()]) {
      native.clear();
      await fromNative(tester, 'onIncoming', {
        'callId': callId,
        'fromUserId': 1,
        'expMs': DateTime.now().millisecondsSinceEpoch + 40000,
      });
      await deliver(tester, 'call_offer', {'call_id': callId},
          jsonEncode({'sdp': 'x', 'type': 'offer'}));
      await waitFor(tester, () => native.toString().contains('failed'));
      expect(native.toString(), contains('failed'));
      expect(CallService().state, CallState.idle);
    }
    expect(rings, isEmpty);
    await finish(tester);
  });

  testWidgets('iOS 前台来电：只有系统在响，不弹框；接听后推入一次通话页，不开摄像头', (tester) async {
    await start(tester, TargetPlatform.iOS);
    await offer(tester, id);
    await frames(tester);
    expect(calls('show'), ['show $id']);
    expect(rings, isEmpty);
    expect(dialog, findsNothing);
    await answer(tester, id);
    await answer(tester, id);
    await frames(tester);
    expect(shown, hasLength(1));
    expect((shown.single.contactId, shown.single.isOutgoing), (1, false));
    expect(calls('ackPending').toSet(), {'ackPending $id'});
    // 没有原生的通话插件，接听会失败并回绝，说明确实去接了
    expect(channel.sent.map((m) => m['type']), contains('call_reject'));
    expect(rings.where((r) => r == 'startAlert'), isEmpty);
    await finish(tester);
  });

  testWidgets('默认的推入方式：真的出现通话页', (tester) async {
    presentCall = pushCallScreen;
    await start(tester, TargetPlatform.android,
        state: AppLifecycleState.paused);
    await push(tester, id);
    await answer(tester, id);
    lifecycle(tester, AppLifecycleState.resumed);
    await offer(tester, id);
    var pages = 0;
    for (var i = 0; i < 20 && pages == 0; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      pages = find.byType(CallScreen).evaluate().length;
    }
    expect(pages, 1);
    await finish(tester);
  });

  testWidgets('安卓：后台由系统响；切到前台换成应用内，切回后台再换回去，始终只有一边响', (tester) async {
    await start(tester, TargetPlatform.android,
        state: AppLifecycleState.paused);
    await offer(tester, id);
    expect(calls('show'), ['show $id']);
    expect(rings, isEmpty);
    lifecycle(tester, AppLifecycleState.resumed);
    await wait(tester);
    await frames(tester);
    expect(calls('end'), ['end $id answered_elsewhere']);
    expect(rings, ['startAlert']);
    expect(dialog, findsOneWidget);
    lifecycle(tester, AppLifecycleState.paused);
    await wait(tester);
    expect(calls('show'), ['show $id', 'show $id']);
    expect(rings, ['startAlert', 'stopAlert']);
    lifecycle(tester, AppLifecycleState.resumed);
    await wait(tester);
    await frames(tester);
    expect(rings, ['startAlert', 'stopAlert', 'startAlert']);
    expect(dialog, findsOneWidget, reason: '旧的弹窗关掉，只剩新的');
    await finish(tester);
  });

  testWidgets('安卓前台收到推送（原生不响）：应用内响', (tester) async {
    await start(tester, TargetPlatform.android);
    await push(tester, id);
    expect(rings, isEmpty);
    await offer(tester, id);
    await frames(tester);
    expect(calls('show'), isEmpty);
    expect(rings, ['startAlert']);
    expect(dialog, findsOneWidget);
    await finish(tester);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    final quiet = platform == TargetPlatform.iOS;
    testWidgets(
        '${platform.name}：系统没能响铃，${quiet ? '后台安静，到前台才由应用内响' : '由应用内响'}',
        (tester) async {
      systemRings = false;
      await start(tester, platform, state: AppLifecycleState.paused);
      await offer(tester, id);
      expect(rings, quiet ? isEmpty : ['startAlert']);
      lifecycle(tester, AppLifecycleState.resumed);
      await wait(tester);
      await frames(tester);
      expect(dialog, findsOneWidget);
      expect(rings, ['startAlert'], reason: '不重新响');
      await finish(tester);
    });
  }

  testWidgets('点接听时已经过期：提示未能接通，不推页面', (tester) async {
    await start(tester, TargetPlatform.iOS);
    await push(tester, id, ttl: -1000);
    await answer(tester, id);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(t.t('call_answer_failed')), findsOneWidget);
    expect(shown, isEmpty);
    await finish(tester);
  });

  testWidgets('点接听时应用还没就绪（要先设密码）：提示未能接通，来了 offer 也不接', (tester) async {
    await start(tester, TargetPlatform.iOS);
    AuthService().passwordSetupPending = true;
    await push(tester, id);
    await answer(tester, id);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(t.t('call_answer_failed')), findsOneWidget);
    await offer(tester, id);
    await tester.pump();
    expect(shown, isEmpty);
    expect(channel.sent.map((m) => m['type']), isNot(contains('call_answer')));
    AuthService().passwordSetupPending = false;
    await finish(tester);
  });

  testWidgets('冷启动被闸门拦下、来电管理器从没初始化过：也提示未能接通', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(CallWake().debugReset);
    IncomingCallManager.navigatorKey = null;
    AuthService().passwordSetupPending = true;
    await tester.runAsync(() async {
      CallWake().attach();
    });
    await push(tester, id);
    await answer(tester, id);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: navigatorKey, home: const Scaffold(body: Text('启动'))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text(t.t('call_answer_failed')), findsOneWidget);
    AuthService().passwordSetupPending = false;
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('锁屏上接听失败：不等画面就去接，解锁后提示，不留下关不掉的通话页', (tester) async {
    await start(tester, TargetPlatform.iOS, state: AppLifecycleState.paused);
    await offer(tester, id);
    await answer(tester, id);
    await tester.runAsync(() async {
      for (var i = 0;
          i < 100 && CallService().state != CallState.idle;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    expect(channel.sent.map((m) => m['type']), contains('call_reject'),
        reason: '没有帧也去接了');
    expect(shown, isEmpty);
    lifecycle(tester, AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(shown, isEmpty);
    expect(find.text(t.t('call_answer_failed')), findsOneWidget);
    await finish(tester);
  });

  testWidgets('锁屏上接通：解锁后推入通话页，不再接一次；视频来电不开摄像头', (tester) async {
    await start(tester, TargetPlatform.iOS, state: AppLifecycleState.paused);
    final fake = _Calls();
    final manager = IncomingCallManager()..callService = fake;
    addTearDown(() => manager.callService = CallService());
    await manager.openAnsweredCall('别的', 9);
    expect(fake.log, isEmpty);
    await manager.openAnsweredCall('v1', 9);
    expect(fake.log, ['接听 v1']);
    expect(shown, isEmpty);
    lifecycle(tester, AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect((shown.single.contactId, shown.single.video), (9, true));
    expect(fake.log, ['接听 v1']);
    await finish(tester);
  });

  testWidgets('连续两通：第一通取消后第二通照样由系统响，接的是第二通', (tester) async {
    final second = nextId();
    await start(tester, TargetPlatform.iOS, state: AppLifecycleState.paused);
    await offer(tester, id);
    await deliver(tester, 'call_hangup', {'call_id': id});
    await offer(tester, second);
    expect(calls('show'), ['show $id', 'show $second']);
    expect(calls('end'), ['end $id remote_ended']);
    // 迟到的点击属于第一通
    await answer(tester, id);
    expect(CallService().state, CallState.incoming);
    lifecycle(tester, AppLifecycleState.resumed);
    await answer(tester, second);
    await frames(tester);
    expect(shown, hasLength(1));
    expect(
        channel.sent
            .where((m) => m['type'] == 'call_reject')
            .map((m) => m['metadata']['call_id']),
        [second]);
    expect(rings.where((r) => r == 'startAlert'), isEmpty);
    await finish(tester);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('${platform.name}：别处接听，系统和应用内都停，不推页面', (tester) async {
      await start(tester, platform);
      await push(tester, id);
      await offer(tester, id);
      await frames(tester);
      await deliver(tester, 'call_handled_elsewhere',
          {'call_id': id, 'reason': 'answered'});
      await frames(tester);
      expect(calls('end').last, 'end $id answered_elsewhere');
      expect(dialog, findsNothing);
      if (platform == TargetPlatform.android) {
        expect(rings, ['startAlert', 'stopAlert']);
      } else {
        expect(rings.where((r) => r == 'startAlert'), isEmpty);
      }
      await answer(tester, id);
      await frames(tester);
      expect(shown, isEmpty);
      await finish(tester);
    });
  }

  testWidgets('好友名同步给原生；登出后才到的列表不写', (tester) async {
    await start(tester, TargetPlatform.iOS);
    Friend friend(String name) => Friend.fromJson(
        {'user_id': 7, 'username': name, 'display_name': name});
    IncomingCallManager.updateFriendCache([friend('小明')]);
    IncomingCallManager.updateFriendCache([friend('小红')]);
    await wait(tester);
    expect(calls('setFriendNames'), hasLength(2));
    expect(calls('setFriendNames').last, contains('小红'));
    CallWake().sessionEnded();
    await wait(tester);
    expect(calls('setFriendNames').last, 'setFriendNames {}');
    IncomingCallManager.updateFriendCache([friend('小明')]);
    await wait(tester);
    expect(calls('setFriendNames').last, 'setFriendNames {}');
    await finish(tester);
  });
}
