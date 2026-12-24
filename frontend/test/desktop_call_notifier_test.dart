// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Mac 来电的系统通知和 Dock 跳动、通话中隐藏窗口的提醒、退出前先挂断。
import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/desktop_bridge.dart';
import 'package:bat_talk/services/desktop_call_notifier.dart';
import 'package:bat_talk/services/desktop_prefs.dart';
import 'package:bat_talk/services/ringtone_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Service implements CallService {
  final List<String> log;
  _Service(this.log);
  final states = StreamController<CallStateEvent>.broadcast(sync: true);
  @override
  CallState state = CallState.idle;
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  final ValueNotifier<CallVideoState> videoState =
      ValueNotifier(CallVideoState.none);

  void go(CallState s) {
    state = s;
    states.add(CallStateEvent(state: s, remoteUserId: 9));
  }

  @override
  void closeCameraOnHide() => log.add('关摄像头');
  @override
  void endForDeviceRemoval() {
    log.add('结束(${state.name})');
    if (state != CallState.idle) go(CallState.ended);
    state = CallState.idle;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Ringtone implements RingtoneService {
  final List<String> log;
  _Ringtone(this.log);
  @override
  Future<void> stopRingtone() async => log.add('停铃');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// 和系统一样逐级变化：前台、失去焦点、隐藏。
void window(AppLifecycleState target) {
  const order = [
    AppLifecycleState.resumed,
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
  ];
  final binding = TestWidgetsFlutterBinding.instance;
  var at = order.indexOf(binding.lifecycleState ?? AppLifecycleState.resumed);
  final to = order.indexOf(target);
  while (at != to) {
    at += to > at ? 1 : -1;
    binding.handleAppLifecycleStateChanged(order[at]);
  }
}

void main() {
  late List<String> log;
  late _Service service;
  late DesktopCallNotifier notifier;

  setUp(() async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    final settings = await openMemoryBox(AppConfig.settingsBox);
    await settings.put('app_language', AppLanguage.zh.code);
    DesktopLayout.debugOverride = true;
    log = [];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('secure_chat/push'), (call) async {
      final a = call.arguments;
      log.add(switch (call.method) {
        'showNotification' =>
          '通知 ${a['id']} ${a['title']} ${a['body']} ${jsonEncode(a['payload'])}',
        'cancelNotification' => '撤回 $a',
        'setCallActive' => '通话中 $a',
        _ => call.method,
      });
      return null;
    });
    service = _Service(log);
    notifier = DesktopCallNotifier(
        service: service, ringtone: _Ringtone(log), nameOf: (id) => '用户$id');
    if (binding.lifecycleState == null) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
  });
  tearDown(() {
    notifier.stop();
    DesktopLayout.debugOverride = null;
    window(AppLifecycleState.resumed);
  });


  List<String> take() {
    final out = [...log];
    log.clear();
    return out;
  }

  const voice = '通知 call-1 用户9 语音来电 {"type":"call","from_user_id":9}';

  for (final state in [
    AppLifecycleState.inactive, // 切到别的应用
    AppLifecycleState.hidden, // 关窗口、最小化、被挡住
  ]) {
    test('${state.name} 时来电：发通知、Dock 跳动；结束后停铃并撤回', () async {
      notifier.start();
      window(state);
      service.go(CallState.incoming);
      expect(take(), ['通话中 true', voice, 'requestAttention']);
      // 手机上接听或拒接、对方挂断、超时，都是直接结束
      service.go(CallState.ended);
      expect(take(),
          ['通话中 false', '停铃', '撤回 call-1', 'cancelAttention']);
    });
  }

  test('关掉新消息通知、提示音和未读数：来电照样通知、Dock 照样跳', () async {
    addTearDown(() => Hive.box(AppConfig.settingsBox)
        .deleteAll([for (final pref in DesktopPref.values) pref.key]));
    for (final pref in [
      DesktopPref.notifications,
      DesktopPref.sound,
      DesktopPref.dockBadge,
    ]) {
      await Hive.box(AppConfig.settingsBox).put(pref.key, false);
      expect(pref.isOn, isFalse);
    }
    notifier.start();
    window(AppLifecycleState.hidden);
    service.go(CallState.incoming);
    expect(take(), ['通话中 true', voice, 'requestAttention']);
  });

  test('前台来电不发通知；响铃途中切走再补发，回来就撤回', () async {
    notifier.start();
    service.go(CallState.incoming);
    expect(take(), ['通话中 true']);
    window(AppLifecycleState.inactive);
    window(AppLifecycleState.hidden);
    expect(take(), [voice, 'requestAttention']);
    window(AppLifecycleState.resumed);
    expect(take(), ['撤回 call-1', 'cancelAttention']);
    service.go(CallState.connected);
    expect(take(), ['停铃']);
  });

  test('视频来电写明类型；下一通用新的通知标识', () async {
    notifier.start();
    window(AppLifecycleState.hidden);
    service.go(CallState.incoming);
    service.go(CallState.ended);
    take();
    service.videoState.value = CallVideoState.start(
        encrypted: true, isOutgoing: false, intent: CallMedia.video);
    service.go(CallState.incoming);
    expect(take()[1],
        '通知 call-2 用户9 视频来电 {"type":"call","from_user_id":9}');
  });

  test('响铃时关窗口：告诉通话服务，不提示通话仍在进行', () async {
    notifier.start();
    service.go(CallState.incoming);
    take();
    DesktopBridge.dispatchMenuCommand(DesktopBridge.windowHidden);
    await Future<void>.delayed(Duration.zero);
    expect(take(), ['关摄像头']);
  });

  test('通话中关窗口：关摄像头并提醒，回来或结束时撤回；只是被挡住不算', () async {
    Future<void> hide() async {
      DesktopBridge.dispatchMenuCommand(DesktopBridge.windowHidden);
      await Future<void>.delayed(Duration.zero);
    }

    const active =
        '通知 call-active-1 用户9 通话仍在进行 {"type":"call","from_user_id":9}';
    notifier.start();
    await hide();
    expect(take(), isEmpty, reason: '没有通话');
    service.go(CallState.connected);
    take();
    window(AppLifecycleState.hidden);
    expect(take(), isEmpty, reason: '被别的窗口挡住也报 hidden');
    await hide();
    expect(take(), ['关摄像头', active]);
    window(AppLifecycleState.resumed);
    expect(take(), ['撤回 call-active-1']);
    await hide();
    expect(take(), ['关摄像头', active]);
    service.go(CallState.ended);
    expect(take(), ['通话中 false', '撤回 call-active-1']);
  });

  testWidgets('请求退出：先挂断，等信令发出去再确认', (tester) async {
    notifier.start();
    service.go(CallState.connected);
    take();
    DesktopBridge.dispatchMenuCommand(DesktopBridge.quitRequested);
    DesktopBridge.dispatchMenuCommand(DesktopBridge.quitRequested);
    await tester.pump();
    expect(take(), ['结束(connected)', '通话中 false']);
    await tester.pump(DesktopCallNotifier.quitDelay);
    expect(take(), ['confirmQuit']);

    // 响铃中、没有通话：马上确认
    service.go(CallState.incoming);
    take();
    DesktopBridge.dispatchMenuCommand(DesktopBridge.quitRequested);
    await tester.pump();
    expect(take(), ['结束(incoming)', '通话中 false', '停铃', 'confirmQuit']);
    DesktopBridge.dispatchMenuCommand('settings');
    await tester.pump();
    expect(take(), isEmpty);
  });

  test('手机上什么都不做', () {
    DesktopLayout.debugOverride = false;
    notifier.start();
    window(AppLifecycleState.hidden);
    service.go(CallState.incoming);
    expect(take(), isEmpty);
  });

  testWidgets('窗口隐藏时也强制画帧，来电框能建立、能关闭', (tester) async {
    notifier.start();
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: key, home: const Text('home')));
    window(AppLifecycleState.hidden);
    await tester.pump(); // 切换前已经排上的一帧
    expect(tester.binding.framesEnabled, isFalse);
    unawaited(showDialog<void>(
        context: key.currentContext!, builder: (_) => const Text('来电框')));
    expect(tester.binding.hasScheduledFrame, isFalse);
    service.go(CallState.incoming);
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(find.text('来电框'), findsOneWidget);
    service.go(CallState.ended);
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
  });
}
