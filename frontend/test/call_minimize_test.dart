// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 手机通话页收成小窗：通话不断、别的页面能操作、点小窗回去、结束后收干净。
import 'dart:async';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/chat_visibility.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_mini_window.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/call_video_view.dart';
import 'package:bat_talk/ui/screens/call/phone_call.dart';
import 'package:bat_talk/ui/screens/chat/widgets/voice_message_bubble.dart';
import 'package:bat_talk/ui/screens/chat/widgets/voice_recorder_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Service implements CallService {
  final states = StreamController<CallStateEvent>.broadcast();
  int hangups = 0;
  @override
  CallState state = CallState.connected;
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
      ValueNotifier(const CallSecurity(CallSecurityPhase.pending));
  @override
  final ValueNotifier<CallAudioState> audioState =
      ValueNotifier(const CallAudioState());
  @override
  final ValueNotifier<CallVideoState> videoState =
      ValueNotifier(CallVideoState.none);
  @override
  final ValueNotifier<CallVideoNotice?> videoNotice = ValueNotifier(null);
  @override
  final ValueNotifier<RTCVideoRenderer?> localVideo = ValueNotifier(null);
  @override
  final ValueNotifier<RTCVideoRenderer?> remoteVideo = ValueNotifier(null);
  @override
  int get callDuration => 65;
  @override
  Future<double?> readAudioLevel() async => null;
  @override
  Future<void> ensureInCallAudioReady() async {}
  @override
  bool takeCameraRequest() => false;
  @override
  void hangup() => hangups++;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  final nav = GlobalKey<NavigatorState>();
  final window = find.byType(CallMiniWindow);
  final card = find.byKey(const ValueKey('call_mini_window'));
  final back = find.byKey(const ValueKey('call_back'));
  late _Service service;
  late PhoneCall call;
  late bool closed;
  var taps = 0;

  setUp(() async {
    service = _Service();
    closed = false;
    taps = 0;
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
  });
  tearDown(() async {
    debugCallActive = null;
    await Hive.close();
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
  }

  void openNew() {
    call = PhoneCall(
        contactId: 9, contactName: 'Bob', isOutgoing: false, service: service);
    unawaited(call.open(nav.currentState!).$2.then((_) => closed = true));
  }

  Future<void> start(WidgetTester tester, {Size size = const Size(390, 844)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        navigatorKey: nav,
        home: Scaffold(
          body: SizedBox.expand(
            child: TextButton(
                onPressed: () => taps++, child: const Text('home')),
          ),
        ),
      ),
    ));
    openNew();
    await settle(tester);
    service.states.add(CallStateEvent(state: CallState.connected));
    await tester.idle();
    await tester.pump(const Duration(seconds: 1));
  }

  /// 结束并等界面收掉。
  Future<void> end(WidgetTester tester) async {
    service.state = CallState.idle;
    service.states.add(CallStateEvent(state: CallState.ended));
    await tester.idle();
    await tester.pump(const Duration(milliseconds: 1600));
    await settle(tester);
    await tester.pump(const Duration(seconds: 5));
  }

  testWidgets('点返回收成小窗：不挂断、不停计时，下面的页面能操作，点小窗回去还是同一通',
      (tester) async {
    await start(tester);
    expect(ChatVisibility.currentCovered, isTrue);
    await tester.tap(back);
    await settle(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(window, findsOneWidget);
    expect(PhoneCall.minimized.value, call);
    expect(service.hangups, 0);
    expect(closed, isFalse, reason: '收成小窗不算通话界面收掉');
    expect(ChatVisibility.currentCovered, isFalse, reason: '聊天已经看得见');
    expect(find.text('01:05'), findsOneWidget);

    await tester.tapAt(const Offset(100, 700));
    expect(taps, 1);
    // 之后打开的页面也盖不住它
    unawaited(nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('chat')))));
    await settle(tester);
    expect(card.hitTestable(), findsOneWidget);

    await tester.tap(card);
    await settle(tester);
    expect(window, findsNothing);
    expect(PhoneCall.minimized.value, isNull);
    expect(find.byType(CallScreen), findsOneWidget);
    expect(find.text('01:05'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.call_end_rounded));
    expect(service.hangups, 1);
    await end(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(find.text('chat'), findsOneWidget);
    expect(closed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('系统返回键也是收成小窗；还在退场就点小窗，通话照常', (tester) async {
    await start(tester);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    call.expand();
    await settle(tester);
    expect(find.byType(CallScreen), findsOneWidget);
    expect(window, findsNothing);
    // 控制器没有被退场的那一页释放
    service.audioState.value = const CallAudioState(muted: true);
    await tester.pump();
    expect(call.controller.isMuted, isTrue);
    expect(find.byIcon(Icons.mic_off_rounded), findsOneWidget);
    await end(tester);
    expect(closed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('小窗时对方挂断：停一下自己消失，返回的 Future 完成', (tester) async {
    await start(tester);
    await tester.tap(back);
    await settle(tester);
    service.state = CallState.idle;
    service.states.add(CallStateEvent(
        state: CallState.ended, endReason: CallEndReason.timeout));
    await tester.idle();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('无人接听'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pump();
    expect(window, findsNothing);
    expect(PhoneCall.minimized.value, isNull);
    expect(closed, isTrue);
    await tester.pump(const Duration(seconds: 5));
    await settle(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('小窗停在结果上时来了下一通：先收掉旧的', (tester) async {
    await start(tester);
    final first = call;
    await tester.tap(back);
    await settle(tester);
    service.states.add(CallStateEvent(state: CallState.ended));
    await tester.idle();
    await tester.pump();
    expect(window, findsOneWidget);
    openNew();
    await settle(tester);
    expect(window, findsNothing);
    expect(first.controller.ended, isTrue);
    expect(find.byType(CallScreen), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(CallScreen), findsOneWidget, reason: '旧的计时器不能关掉新的');
    await end(tester);
  });

  testWidgets('结束后点返回直接关掉，不留小窗', (tester) async {
    await start(tester);
    service.states.add(CallStateEvent(state: CallState.ended));
    await tester.idle();
    await tester.pump();
    await tester.tap(back);
    await settle(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(window, findsNothing);
    expect(closed, isTrue);
    await tester.pump(const Duration(seconds: 2));
  });

  for (final size in const [Size(320, 568), Size(844, 390)]) {
    testWidgets('$size：小窗拖到哪都不出屏幕，松手靠边', (tester) async {
      await start(tester, size: size);
      await tester.tap(back);
      await settle(tester);
      for (final by in const [
        Offset(-2000, 2000),
        Offset(2000, -2000),
        Offset(2000, 2000)
      ]) {
        await tester.drag(card, by);
        await settle(tester);
        final r = tester.getRect(card);
        expect((Offset.zero & size).expandToInclude(r), Offset.zero & size);
        expect(r.left == 8 || r.right == size.width - 8, isTrue, reason: '$r');
      }
      await tester.tap(card);
      await settle(tester);
      expect(find.byType(CallScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
      await end(tester);
    });
  }

  testWidgets('按钮收起后返回也跟着收起，点一下画面再出现；名字很长不压到它', (tester) async {
    CallViewState state(bool remote) => CallViewState(
        contactId: 9,
        contactName: '名字特别特别特别特别特别特别特别特别特别长的一位朋友',
        callState: CallState.connected,
        statusText: '01:05',
        isVideoCall: true,
        remoteCameraOn: remote);
    await tester.pumpWidget(MaterialApp(
      home: CallVideoView(
        state: state(true),
        actions: CallViewActions(onHangup: () {}, onBack: () => taps++),
        text: const AppText(AppLanguage.zh),
        remoteVideo: const ColoredBox(color: Colors.green),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 500));
    final name = tester.getRect(find.textContaining('名字特别'));
    expect(name.left, greaterThanOrEqualTo(tester.getRect(back).right));
    await tester.pump(CallVideoView.hideAfter);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tapAt(tester.getCenter(back));
    await tester.pump(const Duration(milliseconds: 400));
    expect(taps, 0, reason: '收起时点到的是画面');
    await tester.tap(back);
    expect(taps, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('通话中不能录音、听语音，提示一声；没有通话时照常', (tester) async {
    var active = true;
    debugCallActive = () => active;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(children: [
          VoiceRecorderButton(onTap: () => taps++),
          const VoiceMessageBubble(
              audioUrl: '/a.m4a', duration: 3, isMine: false),
        ]),
      ),
    ));
    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    await tester.pump(const Duration(milliseconds: 500));
    expect(taps, 0);
    final hint = find.text('正在通话，结束后才能录音或听语音');
    expect(hint, findsOneWidget);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(hint, findsNothing);
    await tester.tap(find.byType(VoiceMessageBubble));
    await tester.pump(const Duration(milliseconds: 500));
    expect(hint, findsOneWidget, reason: '点语音也要拦');
    active = false;
    await tester.tap(find.byIcon(Icons.mic_none_rounded));
    expect(taps, 1);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
  });
}
