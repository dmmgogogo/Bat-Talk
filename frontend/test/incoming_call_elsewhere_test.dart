// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 来电弹窗：标明语音还是视频；接听后交给谁显示；在其他设备接听后关掉弹窗并提示；通话页推入前来电已结束，就不再推入。
// 走真实的单例，信令从假的 WebSocket 通道进来。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/incoming_call_overlay.dart';
import 'package:bat_talk/ui/screens/call/start_call.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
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
  void add(dynamic event) {
    final message = jsonDecode(event as String) as Map<String, dynamic>;
    // 接听前会先发心跳确认连接，这里只看别的
    if (message['type'] != 'ping') sent.add(message);
  }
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

/// 只记下来电框调用了什么。
class _Calls implements CallService {
  final log = <String>[];
  final states = StreamController<CallStateEvent>.broadcast(sync: true);
  @override
  CallState state = CallState.idle;
  @override
  String? callId = 'v1';
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  Stream<RefusedCall> get noticeStream => const Stream.empty();
  @override
  final ValueNotifier<CallSecurity> security =
      ValueNotifier(const CallSecurity(CallSecurityPhase.pending));
  @override
  final ValueNotifier<CallVideoState> videoState = ValueNotifier(
      CallVideoState.start(
          encrypted: true, isOutgoing: false, intent: CallMedia.video));
  @override
  void openCameraOnConnect(String? callId) => log.add('开摄像头 $callId');
  @override
  Future<void> answerIncoming(String? callId) async => log.add('接听 $callId');
  @override
  void rejectIncoming(String? callId) => log.add('拒绝 $callId');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// just_audio 会起一个本机 HTTP 服务放铃声，它的空闲定时器会留到测试结束之后。
final class _NoServer extends IOOverrides {
  @override
  Future<ServerSocket> serverSocketBind(dynamic address, int port,
          {int backlog = 0, bool v6Only = false, bool shared = false}) =>
      Completer<ServerSocket>().future;
}

String _jwt() {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400 * 365;
  return '${seg({'alg': 'none'})}.${seg({'exp': exp, 'user_id': 2})}.sig';
}

void main() {
  final navigatorKey = GlobalKey<NavigatorState>();
  late _Channel channel;
  late AppText t;
  final alerts = <String>[];
  final sessionCalls = <String>[];

  setUpAll(() {
    final messenger =
        TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    IOOverrides.global = _NoServer();
    // 播放器的初始化停住不返回，铃声就不会真的去放
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.ryanheise.just_audio.methods'),
        (call) async => call.method == 'init'
            ? await Completer<Object?>().future
            : <String, dynamic>{});
    messenger.setMockMethodCallHandler(
        const MethodChannel('secure_chat/ringtone'), (call) async {
      alerts.add(call.method);
      return true;
    });
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.av_audio_session',
      'com.ryanheise.android_audio_manager',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        sessionCalls.add(call.method);
        return null;
      });
    }
  });
  late TestCaller caller;
  setUp(() async {
    alerts.clear();
    // 测试字体是等宽方块，英文文案会超出弹窗宽度
    final settings = await openMemoryBox(AppConfig.settingsBox);
    await settings.put('app_language', AppLanguage.zh.code);
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    final user = await openMemoryBox(AppConfig.userBox);
    await user.put('token', _jwt());
    WebSocketService().resetForTest();
    caller = await TestCaller.setUp();
    t = AppText(AppLanguageNotifier.currentLanguage());
  });
  tearDown(() async {
    await Hive.close();
  });
  tearDownAll(() => IOOverrides.global = null);

  // 诊断上传和铃声的本地服务都会留下周期定时器，放在真实时区里，不算测试的残留
  Future<void> deliver(
          WidgetTester tester, String type, Map<String, dynamic> metadata,
          [String? content]) =>
      tester.runAsync(() async {
        channel.incoming.add(jsonEncode({
          'type': type,
          'from_user_id': 1,
          'to_user_id': 2,
          'ciphertext': content,
          'metadata': metadata,
          'timestamp': 0,
        }));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });

  /// [name] 只在用例里好认，实际的通话号是 [callIdOf] 算出来的。
  Future<void> offer(WidgetTester tester, String name) async {
    final callId = callIdOf(name);
    final content = await tester.runAsync(() => caller.offer(callId));
    await deliver(tester, 'call_offer', {'call_id': callId}, content);
    // 等解密，机器忙时要久一点
    for (var i = 0; i < 150 && CallService().callId != callId; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
    }
  }

  Future<void> ring(WidgetTester tester, String callId) async {
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        navigatorKey: navigatorKey,
        home: const Scaffold(body: Text('home')),
      ),
    ));
    channel = _Channel();
    final ws = WebSocketService()..channelFactory = (_) => channel;
    await tester.runAsync(() async {
      await ws.connect();
      CallService().initialize();
      IncomingCallManager().initialize(navigatorKey);
    });
    await offer(tester, callId);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byIcon(Icons.call_end_rounded), findsOneWidget);
  }

  Future<void> finish(WidgetTester tester) async {
    CallService().hangup();
    WebSocketService().disconnect();
    IncomingCallManager().dispose();
    await tester.pumpWidget(const SizedBox());
    // 挂断、拒接会等长连接恢复好补发
    await tester.pump(kCallHangupResendTimeout);
  }

  // 必须是第一个：全局音频会话在一个进程里只配置一次
  testWidgets('iOS 第一次用音频就是来电：结束时不把会话配置成播放类别', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await ring(tester, 'first');
    await deliver(tester, 'call_hangup', {'call_id': callIdOf('first')});
    expect(CallService().state, CallState.idle);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 300));
    }
    await finish(tester);
    debugDefaultTargetPlatformOverride = null;
    expect(alerts, containsAllInOrder(['startAlert', 'stopAlert']));
    expect(sessionCalls, isNot(contains('setConfiguration')));
  });

  for (final (reason, shown) in [
    ('answered', true),
    ('rejected', false),
    ('timeout', false),
  ]) {
    testWidgets('$reason：弹窗关闭，${shown ? '有' : '没有'}「已在其他设备接听」', (tester) async {
      await ring(tester, reason);
      channel.sent.clear();
      await deliver(tester, 'call_handled_elsewhere',
          {'call_id': callIdOf(reason), 'reason': reason});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byIcon(Icons.call_end_rounded), findsNothing);
      expect(find.text('home'), findsOneWidget);
      expect(find.text(t.t('md_call_answered_elsewhere')),
          shown ? findsOneWidget : findsNothing);
      expect(channel.sent, isEmpty);
      await finish(tester);
    });
  }

  // 响铃途中切到后台就不再画帧，弹窗关不掉，所以都不 pump
  for (final (name, end) in <(String, Future<void> Function(WidgetTester))>[
    ('接听', (tester) => tester.tap(find.byIcon(Icons.call_rounded))),
    ('拒接', (tester) => tester.tap(find.byIcon(Icons.call_end_rounded))),
    ('对方取消', (tester) => deliver(tester, 'call_hangup', {'call_id': callIdOf('对方取消')})),
    (
      '其他设备接听',
      (tester) => deliver(tester, 'call_handled_elsewhere',
          {'call_id': callIdOf('其他设备接听'), 'reason': 'answered'})
    ),
    (
      '响铃超时',
      (tester) async => CallService().debugEmit(CallStateEvent(
          state: CallState.ended, endReason: CallEndReason.timeout))
    ),
    // 登出、被踢下线、切换账号都调用它
    ('登出', (tester) async => CallService().endForDeviceRemoval()),
  ]) {
    testWidgets('$name：不等下一帧就停铃、停震动', (tester) async {
      presentCall = (_, __, {onReady}) async {};
      addTearDown(() => presentCall = pushCallScreen);
      await ring(tester, name);
      expect(alerts, ['startAlert']);
      await end(tester);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      expect(alerts, ['startAlert', 'stopAlert']);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(alerts, ['startAlert', 'stopAlert'], reason: '不会又响起来');
      await finish(tester);
    });
  }

  // 安卓在后台没有帧：第一通结束后它的弹窗还留着
  for (final how in ['接听', '拒绝', '第二通也结束']) {
    testWidgets('没有帧时连续两通来电：第二通照样响铃，恢复后只剩第二通的弹窗（$how）', (tester) async {
      // 弹窗是在真实时区里推入的，动画结束的回调也要回到那里才执行
      Future<void> frames() async {
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 300));
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        }
      }

      // 处理过的编号会被当成重复来电，每条用例各用各的
      final first = '$how-1', second = '$how-2';
      final shown = <CallTarget>[];
      VoidCallback? ready;
      presentCall = (_, call, {onReady}) async {
        shown.add(call);
        ready = onReady;
      };
      addTearDown(() => presentCall = pushCallScreen);
      await ring(tester, first);
      await deliver(tester, 'call_hangup', {'call_id': callIdOf(first)});
      await offer(tester, second);
      expect(alerts, ['startAlert', 'stopAlert', 'startAlert']);

      if (how == '第二通也结束') {
        await deliver(tester, 'call_hangup', {'call_id': callIdOf(second)});
      }
      await frames();
      if (how == '第二通也结束') {
        expect(alerts.last, 'stopAlert');
        expect(find.byIcon(Icons.call_end_rounded), findsNothing);
        await finish(tester);
        return;
      }
      expect(alerts, ['startAlert', 'stopAlert', 'startAlert'],
          reason: '第一通的弹窗关闭时不能停掉第二通的铃');
      expect(find.byIcon(Icons.call_end_rounded), findsOneWidget);

      channel.sent.clear();
      await tester.tap(find.byIcon(
          how == '接听' ? Icons.call_rounded : Icons.call_end_rounded));
      await frames();
      expect(alerts.last, 'stopAlert');
      expect(find.byIcon(Icons.call_end_rounded), findsNothing);
      if (how == '接听') {
        expect(shown, hasLength(1));
        // 没有原生插件，接听会失败并回绝，说明确实去接了
        await tester.runAsync(() async {
          ready!();
          for (var i = 0; i < 100 && channel.sent.isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
      }
      expect(channel.sent.single['type'], 'call_reject');
      expect(channel.sent.single['metadata']['call_id'], callIdOf(second));
      await finish(tester);
    });
  }

  testWidgets('响铃时设备被移除：弹窗关闭，不发任何通话信令', (tester) async {
    AuthService();
    await ring(tester, 'removed');
    channel.sent.clear();
    await deliver(tester, 'device_removed', {});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    expect(CallService().state, CallState.idle);
    expect(find.byIcon(Icons.call_end_rounded), findsNothing);
    expect(channel.sent, isEmpty);
    await finish(tester);
  });

  testWidgets('换了显示方式：接听后交给它，不推整页；界面就位才接听', (tester) async {
    CallTarget? shown;
    VoidCallback? ready;
    presentCall = (_, call, {onReady}) async {
      shown = call;
      ready = onReady;
    };
    addTearDown(() => presentCall = pushCallScreen);
    await ring(tester, 'present');
    await tester.tap(find.byIcon(Icons.call_rounded));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect((shown!.contactId, shown!.isOutgoing, shown!.video),
        (1, false, false));
    expect(find.byType(CallScreen), findsNothing);
    expect(CallService().state, CallState.incoming, reason: '还没有接听');
    channel.sent.clear();
    // 测试里没有原生的通话插件，接听会失败并回绝，说明确实去接了
    await tester.runAsync(() async {
      ready!();
      for (var i = 0; i < 100 && channel.sent.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    expect(channel.sent.single['type'], 'call_reject');
    await finish(tester);
  });

  for (final desktop in [false, true]) {
    testWidgets('${desktop ? '电脑' : '手机'}视频来电：只有点「视频接听」才登记开摄像头；窄屏三种语言放得下',
        (tester) async {
      DesktopLayout.debugOverride = desktop;
      addTearDown(() => DesktopLayout.debugOverride = null);
      final shown = <CallTarget>[];
      presentCall = (_, call, {onReady}) async {
        shown.add(call);
        onReady!();
      };
      addTearDown(() => presentCall = pushCallScreen);
      addTearDown(() => IncomingCallManager().callService = CallService());
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final (language, icon, expected) in [
        (AppLanguage.zh, Icons.videocam_rounded, ['开摄像头 v1', '接听 v1']),
        (AppLanguage.en, Icons.call_rounded, ['接听 v1']),
        (AppLanguage.ja, Icons.call_end_rounded, ['拒绝 v1']),
      ]) {
        await tester.runAsync(() => Hive.box(AppConfig.settingsBox)
            .put('app_language', language.code));
        final calls = _Calls();
        await tester.pumpWidget(ProviderScope(
          child: MaterialApp(
              navigatorKey: navigatorKey, home: const Scaffold()),
        ));
        IncomingCallManager()
          ..callService = calls
          ..initialize(navigatorKey);
        calls.state = CallState.incoming;
        calls.states.add(CallStateEvent(
            state: CallState.incoming, remoteUserId: 9, callId: 'v1'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        final text = AppText(language);
        for (final key in [
          'call_reject', 'call_answer_voice', 'call_answer_video' //
        ]) {
          expect(find.text(text.t(key)), findsOneWidget);
        }
        await tester.tap(find.byIcon(icon));
        await tester.tap(find.byIcon(icon), warnIfMissed: false);
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 300));
        }
        expect(calls.log, expected);
        expect(find.byIcon(Icons.call_end_rounded), findsNothing);
        IncomingCallManager().dispose();
        await tester.pumpWidget(const SizedBox());
      }
      expect(shown.map((c) => c.video), [true, true]);
      await tester.pump(const Duration(seconds: 10));
    });
  }

  testWidgets('导航还没挂载时来电：先响铃，挂载后补弹；返回键关不掉', (tester) async {
    final calls = _Calls();
    final manager = IncomingCallManager()..callService = calls;
    addTearDown(() => manager.callService = CallService());
    await tester.pumpWidget(const SizedBox());
    manager.initialize(navigatorKey);
    calls.state = CallState.incoming;
    calls.states.add(CallStateEvent(
        state: CallState.incoming, remoteUserId: 9, callId: 'v1'));
    await tester.pump();
    await tester.pump();
    expect(alerts, ['startAlert']);
    await tester.pumpWidget(ProviderScope(
      child:
          MaterialApp(navigatorKey: navigatorKey, home: const Scaffold()),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byIcon(Icons.call_end_rounded), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byIcon(Icons.call_end_rounded), findsOneWidget);
    expect(alerts, ['startAlert']);

    calls.states.add(CallStateEvent(state: CallState.ended));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byIcon(Icons.call_end_rounded), findsNothing);
    manager.dispose();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('点了接听、通话页还没推入时被抢先：不推入通话页，照样提示', (tester) async {
    await ring(tester, 'race');
    await tester.tap(find.byIcon(Icons.call_rounded));
    await deliver(tester, 'call_handled_elsewhere',
        {'call_id': callIdOf('race'), 'reason': 'answered'});
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(find.byType(CallScreen), findsNothing);
    expect(find.text('home'), findsOneWidget);
    expect(find.text(t.t('md_call_answered_elsewhere')), findsOneWidget);
    await finish(tester);
  });

  final video = CallService().videoState as ValueNotifier<CallVideoState>;
  final security = CallService().security as ValueNotifier<CallSecurity>;

  for (final (skin, theme) in [
    ('现代商务', AppSkin.modernBusinessLightTheme()),
    ('声呐', AppSkin.sonarDarkTheme()),
  ]) {
    for (final media in CallMedia.values) {
      testWidgets('$skin 来电框标明类型：${media.name}', (tester) async {
        await tester.pumpWidget(ProviderScope(
          child: MaterialApp(
              navigatorKey: navigatorKey,
              theme: theme,
              home: const Scaffold(body: Text('home'))),
        ));
        await tester.runAsync(
            () async => IncomingCallManager().initialize(navigatorKey));
        security.value = const CallSecurity(CallSecurityPhase.pending);
        video.value = CallVideoState.start(
            encrypted: true, isOutgoing: false, intent: media);
        CallService().debugEmit(
            CallStateEvent(state: CallState.incoming, remoteUserId: 9));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final isVideo = media == CallMedia.video;
        expect(find.text('视频来电'), isVideo ? findsOneWidget : findsNothing);
        expect(find.text('语音来电'), isVideo ? findsNothing : findsOneWidget);
        expect(find.textContaining('加密语音'), findsNothing);
        expect(find.byIcon(Icons.videocam_rounded),
            isVideo ? findsOneWidget : findsNothing);
        for (final label in ['视频接听', '语音接听']) {
          expect(find.text(label), isVideo ? findsOneWidget : findsNothing);
        }
        expect(find.text('接听'), isVideo ? findsNothing : findsOneWidget);
        expect(find.text('拒绝'), findsOneWidget);

        video.value = CallVideoState.none;
        security.value = const CallSecurity(CallSecurityPhase.none);
        CallService().debugEmit(CallStateEvent(state: CallState.ended));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.byIcon(Icons.call_end_rounded), findsNothing);
        expect(find.byType(CallScreen), findsNothing);
        IncomingCallManager().dispose();
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 10));
      });
    }
  }
}
