// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Mac 主窗口里的通话浮层和通话条：收起展开、切换会话、宽窄和全屏、键盘、结束后消失。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/contact_avatar_seed.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/ringtone_service.dart';
import 'package:bat_talk/ui/desktop/desktop_call_overlay.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/desktop/desktop_shell.dart';
import 'package:bat_talk/ui/desktop/window_hit.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/call_video_view.dart';
import 'package:bat_talk/ui/screens/call/start_call.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Service implements CallService {
  final log = <String>[];
  final states = StreamController<CallStateEvent>.broadcast(sync: true);
  CallCameraResult camera = CallCameraResult.ok;

  @override
  CallState state = CallState.idle;
  @override
  int callDuration = 5;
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
  final ValueNotifier<CallVideoState> videoState =
      ValueNotifier(CallVideoState.none);
  @override
  final ValueNotifier<CallAudioState> audioState =
      ValueNotifier(const CallAudioState());
  @override
  final videoNotice = ValueNotifier<CallVideoNotice?>(null);
  @override
  final localVideo = ValueNotifier<RTCVideoRenderer?>(null);
  @override
  final remoteVideo = ValueNotifier<RTCVideoRenderer?>(null);
  @override
  final ValueNotifier<CallDevices> devices =
      ValueNotifier(const CallDevices());

  void go(CallState s, {CallFailure? failure, CallNotice? notice}) {
    state = s;
    states.add(CallStateEvent(state: s, failure: failure, notice: notice));
  }

  @override
  Future<void> makeCall(int userId, {bool video = false}) async =>
      log.add('拨打 $userId${video ? ' 视频' : ''}');
  @override
  void hangup() {
    log.add('挂断');
    go(CallState.ended);
  }

  @override
  void endForDeviceRemoval() => log.add('结束');
  @override
  void toggleMute() {
    log.add('静音');
    audioState.value = CallAudioState(muted: !audioState.value.muted);
  }

  @override
  Future<CallCameraResult> setCameraEnabled(bool enabled) async {
    log.add('摄像头 $enabled');
    return camera;
  }

  @override
  Future<void> watchDevices() async => log.add('列设备');
  @override
  Future<double?> readAudioLevel() async => null;
  @override
  Future<void> ensureInCallAudioReady() async {}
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
  @override
  Future<void> playRingback() async {}
  @override
  Future<void> stopAll() async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Conversations extends ConversationsNotifier {
  _Conversations() : super(MessageService());
  @override
  Future<List<Conversation>> fetchConversations() async => [
        Conversation(
          id: 1,
          contactUserId: 9,
          contactUsername: 'lin',
          contactDisplayName: '备注名',
          lastMessage: '',
          lastMessageType: 1,
          lastActiveAt: 1,
          unreadCount: 0,
        ),
      ];
}

/// 代替首页。
class _Host extends StatefulWidget {
  const _Host({super.key});
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  var tab = DesktopTab.chats;
  @override
  Widget build(BuildContext context) => DesktopShell(
        currentTab: tab,
        onSelectTab: (t) => setState(() => tab = t),
        master: Scaffold(
          body: Column(children: [
            Text('标签 ${tab.name}'),
            const TextField(key: ValueKey('left')),
          ]),
        ),
      );
}

Widget _page(int id) => Scaffold(
      body: Column(children: [
        Text('聊天 $id'),
        TextField(key: ValueKey('page$id'), autofocus: true),
      ]),
    );

void main() {
  late _Service service;

  setUp(() async {
    DesktopLayout.debugOverride = true;
    final settings = await openMemoryBox(AppConfig.settingsBox);
    await settings.put('app_language', AppLanguage.zh.code);
    service = _Service();
    DesktopCallOverlay.serviceFactory = () => service;
    DesktopCallOverlay.debugRingtone = _Ringtone();
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    DesktopCallOverlay.serviceFactory = CallService.new;
    DesktopCallOverlay.debugRingtone = null;
    await Hive.close();
  });
  setUpAll(() async => Hive.init(
      (await Directory.systemTemp.createTemp('desktop_call_overlay')).path));

  final panel = find.byType(DesktopCallPanel);
  final bar = find.byType(DesktopCallBar);
  final left = find.byKey(const ValueKey('left'));
  Finder composer(int id) =>
      find.byKey(ValueKey('page$id'), skipOffstage: false);
  Finder button(String label) =>
      find.descendant(of: panel, matching: find.bySemanticsLabel(label));

  void resize(WidgetTester tester, double width) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 720);
    addTearDown(tester.view.reset);
  }

  /// 头像的起伏动画一直在，不能用 pumpAndSettle。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester, {double width = 1100, Key? key}) async {
    resize(tester, width);
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(navigatorKey: navigatorKey, home: _Host(key: key)),
    ));
    await settle(tester);
  }

  Future<void> chat(WidgetTester tester, int id) async {
    unawaited(openChatRoute<void>(null,
        target: DetailTarget.chat(id), builder: (_) => _page(id)));
    await settle(tester);
  }

  Future<void>? call({bool outgoing = true, bool video = false, VoidCallback? onReady}) =>
      DesktopCallOverlay.open(
        contactId: 9,
        contactName: '林小满',
        isOutgoing: outgoing,
        video: video,
        onReady: onReady,
      );

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
    expect(DesktopCallOverlay.current.value, isNull);
  }

  Future<void> press(WidgetTester tester, List<LogicalKeyboardKey> keys) async {
    for (final k in keys) {
      await tester.sendKeyDownEvent(k, platform: 'macos');
    }
    for (final k in keys.reversed) {
      await tester.sendKeyUpEvent(k, platform: 'macos');
    }
    await settle(tester);
  }

  testWidgets('盖住右栏；收起后聊天能打字；点别的会话、设置都自动收起；结束后消失', (tester) async {
    await show(tester);
    await chat(tester, 1);
    var closed = false;
    unawaited(call(video: true)!.then((_) => closed = true));
    await settle(tester);
    expect(service.log, ['拨打 9 视频']);
    expect(tester.getRect(panel), const Rect.fromLTRB(332, 8, 1092, 712),
        reason: '和左栏一样四周留 8');
    expect(find.text('聊天 1'), findsNothing, reason: '空隙里不能露出聊天页');
    final controller = DesktopCallOverlay.current.value!.controller;
    service.go(CallState.connected);
    await settle(tester);

    await tester.tap(button('收起'));
    await settle(tester);
    expect(panel, findsNothing);
    expect(tester.getRect(bar), const Rect.fromLTRB(336, 8, 1088, 56),
        reason: '和聊天顶栏的胶囊左右对齐，不贴着边');
    expect(tester.getRect(find.text('聊天 1')).top, 56);
    await tester.enterText(composer(1), '边打电话边聊');
    expect(find.text('边打电话边聊'), findsOneWidget);

    await tester.tap(find.descendant(of: bar, matching: find.text('林小满')));
    await settle(tester);
    expect(panel, findsOneWidget);
    await chat(tester, 2);
    expect(panel, findsNothing);
    expect(bar, findsOneWidget);
    expect(find.text('聊天 2'), findsOneWidget);

    // 同一个会话再点一次
    DesktopCallOverlay.current.value!.expand();
    await settle(tester);
    await chat(tester, 2);
    expect(bar, findsOneWidget);

    for (var i = 0; i < 2; i++) {
      DesktopCallOverlay.current.value!.expand();
      await settle(tester);
      expect(panel, findsOneWidget);
      unawaited(openSettingsRoute<void>(tester.element(left),
          page: 'help', builder: (_) => const Text('帮助页')));
      await settle(tester);
      expect(bar, findsOneWidget, reason: '第 ${i + 1} 次点设置');
      expect(find.text('帮助页'), findsOneWidget);
    }
    expect(DesktopCallOverlay.current.value!.controller, same(controller));
    expect(service.log.where((l) => l.startsWith('拨打')), hasLength(1));

    service.go(CallState.ended);
    await settle(tester);
    expect(bar, findsOneWidget);
    expect(closed, isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(bar, findsNothing);
    expect(closed, isTrue);
    expect(tester.getRect(find.text('帮助页')).top, 0);
    await finish(tester);
  });

  testWidgets('单栏：浮层铺满，通话条在列表和聊天上都有；变宽后还在', (tester) async {
    await show(tester, width: 600);
    call();
    await settle(tester);
    expect(tester.getSize(panel).width, 600);
    expect(button('全屏'), findsNothing);
    await tester.tap(button('收起'));
    await settle(tester);
    expect(tester.getRect(bar), const Rect.fromLTRB(0, 32, 600, 80));
    expect(left.hitTestable(), findsOneWidget);
    expect(tester.getRect(find.text('标签 chats')).top, 80);
    await chat(tester, 1);
    expect(tester.getRect(find.text('聊天 1')).top, 80);
    expect(bar, findsOneWidget);
    resize(tester, 1100);
    await settle(tester);
    expect(tester.getRect(bar).left, 336);
    expect(tester.getRect(find.text('标签 chats')).top, 8,
        reason: '中栏是悬浮卡片');
    // 展开着变窄，再变宽
    DesktopCallOverlay.current.value!.expand();
    resize(tester, 600);
    await settle(tester);
    expect(tester.getSize(panel).width, 600);
    resize(tester, 1100);
    await settle(tester);
    expect(tester.getRect(panel).left, 332);
    await finish(tester);
  });

  testWidgets('全屏铺满窗口，Esc 退出，切标签时收起', (tester) async {
    await show(tester);
    call();
    await settle(tester);
    await press(tester, [LogicalKeyboardKey.escape]);
    expect(tester.getRect(panel).left, 332, reason: '没全屏时不管 Esc');
    await tester.tap(button('全屏'));
    await settle(tester);
    expect(tester.getRect(panel), const Rect.fromLTRB(0, 0, 1100, 720));
    await press(tester, [LogicalKeyboardKey.escape]);
    expect(tester.getRect(panel).left, 332);

    await tester.tap(button('全屏'));
    await settle(tester);
    await press(tester, [LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit1]);
    expect(find.text('标签 contacts').hitTestable(), findsOneWidget);
    expect(bar, findsOneWidget);
    await finish(tester);
  });

  testWidgets('空格不会误静音；展开时按键不落进被盖住的输入框；⇧⌘M 静音', (tester) async {
    await show(tester);
    await chat(tester, 1);
    call();
    service.go(CallState.connected);
    await settle(tester);
    bool focused(int id) => tester
        .state<EditableTextState>(find.descendant(
            of: composer(id),
            matching: find.byType(EditableText, skipOffstage: false),
            skipOffstage: false))
        .widget
        .focusNode
        .hasFocus;
    expect(focused(1), isFalse, reason: '字会打进看不见的输入框');

    int mutes() => service.log.where((l) => l == '静音').length;
    await tester.tap(button('静音'));
    await settle(tester);
    expect(mutes(), 1);
    for (var i = 0; i < 12; i++) {
      await press(tester, [LogicalKeyboardKey.tab]);
      await press(tester, [LogicalKeyboardKey.space]);
      await press(tester, [LogicalKeyboardKey.enter]);
    }
    expect(mutes(), 1);
    expect(service.log, isNot(contains('挂断')));
    expect(panel, findsOneWidget);

    await tester.tap(button('收起'));
    await settle(tester);
    await tester.tap(composer(1));
    await tester.tap(find.descendant(of: bar, matching: find.byTooltip('静音')));
    await settle(tester);
    expect(mutes(), 2);
    for (var i = 0; i < 8; i++) {
      await press(tester, [LogicalKeyboardKey.space]);
      await press(tester, [LogicalKeyboardKey.tab]);
    }
    expect(mutes(), 2);
    expect(bar, findsOneWidget);

    await tester.tap(composer(1));
    await press(tester, [
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.shiftLeft,
      LogicalKeyboardKey.keyM,
    ]);
    expect(mutes(), 3);
    await finish(tester);
  });

  testWidgets('浮层、通话条的头像和聊天列表同色，只看用户名不看显示名', (tester) async {
    resize(tester, 1100);
    final list = _Conversations();
    await tester.pumpWidget(ProviderScope(
      overrides: [conversationsProvider.overrideWith((ref) => list)],
      child: MaterialApp(
        navigatorKey: navigatorKey,
        home: Consumer(builder: (_, ref, __) {
          ref.watch(conversationsProvider);
          return const _Host();
        }),
      ),
    ));
    await settle(tester);
    call();
    await settle(tester);
    String seed() => tester.widget<SkinAvatar>(find.byType(SkinAvatar)).seed;
    expect(seed(), '9-lin');
    expect(seed(), contactAvatarSeed(9, 'lin'));
    DesktopCallOverlay.current.value!.collapse();
    await settle(tester);
    expect(bar, findsOneWidget);
    expect(seed(), '9-lin');
    await finish(tester);
  });

  testWidgets('来电：浮层画出来之后才接听；没有首页时不处理', (tester) async {
    expect(call(outgoing: false), isNull);
    await show(tester);
    var ready = 0;
    // 和 main.dart 接到来电框、startCall 的是同一个方法
    unawaited(DesktopCallOverlay.present(
        navigatorKey.currentState!,
        const CallTarget(contactId: 9, contactName: '林小满', isOutgoing: false),
        onReady: () {
      expect(panel, findsOneWidget);
      ready++;
    }));
    expect(ready, 0);
    await settle(tester);
    expect(ready, 1);
    expect(service.log, isEmpty, reason: '接听由调用方做');
    expect(find.byType(CallScreen), findsNothing);
    expect(File('lib/main.dart').readAsStringSync(),
        contains('presentCall = DesktopCallOverlay.present;'));
    await finish(tester);
  });

  testWidgets('换成新的首页时通话接着显示，首页没了就结束通话', (tester) async {
    await show(tester, key: const ValueKey('旧'));
    call();
    await settle(tester);
    final session = DesktopCallOverlay.current.value;
    await show(tester, key: const ValueKey('新'));
    expect(DesktopCallOverlay.current.value, same(session));
    expect(panel, findsOneWidget);
    expect(service.log, isNot(contains('结束')));
    unawaited(navigatorKey.currentState!.pushAndRemoveUntil(
        MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('登录页'))),
        (_) => false));
    await settle(tester);
    await settle(tester);
    expect(service.log.last, '结束');
    await finish(tester);
  });

  testWidgets('断线：浮层和通话条都提示；麦克风被拒给出打开系统设置的按钮', (tester) async {
    final opened = <String>[];
    const channel = MethodChannel('secure_chat/push');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      opened.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await show(tester);
    call();
    service.go(CallState.connected);
    service.reconnecting.value = true;
    await settle(tester);
    expect(find.text('正在重新连接…'), findsOneWidget);
    DesktopCallOverlay.current.value!.collapse();
    await settle(tester);
    expect(
        find.descendant(of: bar, matching: find.text('正在重新连接…')),
        findsOneWidget);
    service.reconnecting.value = false;
    await settle(tester);
    expect(find.text('正在重新连接…'), findsNothing);

    service.go(CallState.ended, notice: CallNotice.microphoneDenied);
    await settle(tester);
    final denied = find.textContaining('隐私与安全性 → 麦克风');
    expect(denied, findsOneWidget);
    // 浮层自己收起后还留着，打下一通才收掉
    await tester.pump(const Duration(minutes: 2));
    await settle(tester);
    expect(DesktopCallOverlay.current.value, isNull);
    expect(denied, findsOneWidget);
    call();
    await settle(tester);
    expect(denied, findsNothing);
    service.go(CallState.ended, notice: CallNotice.microphoneDenied);
    await settle(tester);
    expect(denied, findsOneWidget);
    await tester.tap(find.text('打开系统设置'));
    await settle(tester);
    expect(opened, contains('openMicrophoneSettings'));
    await finish(tester);
  });

  testWidgets('通话小窗：拖动归它自己，不拖主窗口；这次按下作废时不跳', (tester) async {
    answerWindowHits();
    Future<Object?> ask(String method, [Object? arguments]) async {
      Object? answer;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'bat_talk/window',
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall(method, arguments)),
          (data) =>
              answer = const StandardMethodCodec().decodeEnvelope(data!));
      return answer;
    }

    final window = find.byKey(const ValueKey('call_small_window'));
    await show(tester);
    call(outgoing: false, video: true);
    service.videoState.value = CallVideoState.start(
            encrypted: true, isOutgoing: false, intent: CallMedia.video)
        .channelOpened();
    service.go(CallState.connected);
    await settle(tester);
    // 停到最上面
    await tester.timedDrag(
        window, const Offset(0, -600), const Duration(seconds: 1));
    await settle(tester);
    final rect = tester.getRect(window);
    final at = rect.topCenter + const Offset(0, 4);
    expect(await ask('target', [at.dx, at.dy]), 'drag');

    final gesture = await tester.startGesture(at);
    await tester.pump(const Duration(milliseconds: 50));
    await ask('cancel');
    await gesture.up();
    await settle(tester);
    expect(tester.getRect(window), rect);
    await finish(tester);
  });

  testWidgets('互换和停靠的角：收起再展开还在，下一通恢复默认', (tester) async {
    final window = find.byKey(const ValueKey('call_small_window'));
    Future<void> start() async {
      call(outgoing: false, video: true);
      service.videoState.value = CallVideoState.start(
              encrypted: true, isOutgoing: false, intent: CallMedia.video)
          .channelOpened();
      service.go(CallState.connected);
      await settle(tester);
    }

    Size peer() =>
        tester.getSize(find.byKey(const ValueKey('call_pane_peer')));
    await show(tester);
    await start();
    final corner = tester.getRect(window);
    await tester.timedDrag(
        window, const Offset(-600, -500), const Duration(seconds: 1));
    await settle(tester);
    await tester.tap(window);
    await settle(tester);
    final moved = tester.getRect(window);
    expect(moved.left, lessThan(corner.left));
    expect(peer().width, lessThan(300));
    await tester.tap(button('收起'));
    await settle(tester);
    DesktopCallOverlay.current.value!.expand();
    await settle(tester);
    expect(tester.getRect(window), moved);
    expect(peer().width, lessThan(300));

    service.go(CallState.ended);
    await tester.pump(const Duration(seconds: 2));
    await start();
    expect(tester.getRect(window), corner);
    expect(peer().width, greaterThan(300));
    await finish(tester);
  });

  testWidgets('视频接听：浮层上先说明再开；没权限给出原因，通话不断；双画面', (tester) async {
    await show(tester);
    call(outgoing: false, video: true);
    service.cameraRequested = true;
    service.camera = CallCameraResult.permissionDenied;
    service.videoState.value = CallVideoState.start(
            encrypted: true, isOutgoing: false, intent: CallMedia.video)
        .channelOpened();
    service.go(CallState.connected);
    await settle(tester);
    expect(find.byKey(const ValueKey('call_small_window')), findsOneWidget);
    expect(find.text('开启摄像头？'), findsOneWidget);
    await tester.tap(find.text('开启'));
    await settle(tester);
    expect(service.log.last, '摄像头 true');
    expect(find.textContaining('隐私与安全性'), findsOneWidget);
    expect(service.state, CallState.connected);
    await finish(tester);
  });

  testWidgets('摄像头：先看说明；没权限给出原因；设备拔掉、断网都有提示', (tester) async {
    await show(tester);
    call(outgoing: false);
    service.videoState.value =
        CallVideoState.start(encrypted: true, isOutgoing: false)
            .channelOpened();
    service.go(CallState.connected);
    await settle(tester);
    expect(service.log, ['列设备']);
    await tester.tap(button('摄像头'));
    await settle(tester);
    expect(find.text('开启摄像头？'), findsOneWidget);
    expect(service.log, ['列设备']);
    service.camera = CallCameraResult.permissionDenied;
    await tester.tap(find.text('开启'));
    await settle(tester);
    expect(service.log.last, '摄像头 true');
    expect(find.textContaining('隐私与安全性'), findsOneWidget);

    service.devices.value = CallDevices(
        speakers: [MediaDeviceInfo(kind: 'audiooutput', deviceId: 'h', label: '耳机'),
          MediaDeviceInfo(kind: 'audiooutput', deviceId: 's', label: '内置')]);
    service.devices.value = CallDevices(speakers: [
      MediaDeviceInfo(kind: 'audiooutput', deviceId: 's', label: '内置')
    ]);
    await settle(tester);
    expect(find.textContaining('“耳机”已断开'), findsOneWidget);

    service.go(CallState.ended, failure: CallFailure.networkLost);
    await settle(tester);
    expect(find.text('网络中断，通话已结束'), findsOneWidget);
    expect(find.byType(CallVideoView), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(panel, findsNothing);
    await finish(tester);
  });
}
