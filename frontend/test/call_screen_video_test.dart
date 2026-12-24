// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 手机通话页接上真实的服务状态：摄像头按钮、首次说明、对方画面。
import 'dart:async';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/providers/contact_avatar_seed.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/call_video_view.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Service implements CallService {
  final states = StreamController<CallStateEvent>.broadcast();
  final cameraCalls = <bool>[];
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
  final ValueNotifier<CallSecurity> security = ValueNotifier(const CallSecurity(CallSecurityPhase.pending));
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
  @override
  int get callDuration => 0;
  @override
  Future<double?> readAudioLevel() async => null;
  @override
  Future<void> ensureInCallAudioReady() async {}
  @override
  Future<CallCameraResult> setCameraEnabled(bool enabled) async {
    cameraCalls.add(enabled);
    return CallCameraResult.ok;
  }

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

class _Conversations extends ConversationsNotifier {
  _Conversations() : super(MessageService());
  @override
  Future<List<Conversation>> fetchConversations() async => [
        Conversation(
            id: 1,
            contactUserId: 9,
            contactUsername: 'bob',
            contactDisplayName: '备注名',
            lastMessage: '',
            lastMessageType: 1,
            lastActiveAt: 0,
            unreadCount: 0)
      ];
}

void main() {
  late _Service service;
  final ready = CallVideoState.start(encrypted: true, isOutgoing: false)
      .channelOpened();

  setUp(() async {
    service = _Service();
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
  });
  tearDown(Hive.close);

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: CallScreen(
            contactId: 9,
            contactName: 'Bob',
            isOutgoing: false,
            callService: service),
      ),
    ));
    service.states.add(CallStateEvent(state: CallState.connected));
    await tester.idle();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('明文通话没有摄像头按钮，密文通话有', (tester) async {
    await open(tester);
    expect(find.text('摄像头'), findsNothing);
    service.videoState.value = ready;
    await tester.pump();
    expect(find.text('摄像头'), findsOneWidget);
    await close(tester);
  });

  testWidgets('第一次开摄像头先说明，取消不开；关的时候不弹', (tester) async {
    service.videoState.value = ready;
    await open(tester);
    await tester.tap(find.byIcon(Icons.videocam_off_rounded));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('开启摄像头？'), findsOneWidget);
    expect(service.cameraCalls, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(service.cameraCalls, isEmpty);

    await tester.tap(find.byIcon(Icons.videocam_off_rounded));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('开启'));
    for (var i = 0; i < 20 && service.cameraCalls.isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(service.cameraCalls, [true]);

    await tester.runAsync(() => Hive.box(AppConfig.settingsBox)
        .delete('call_camera_intro_confirmed'));
    service.localVideo.value = RTCVideoRenderer();
    service.videoState.value = ready.localCameraChanged(CallCameraState.on);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byIcon(Icons.videocam_rounded));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('开启摄像头？'), findsNothing);
    expect(service.cameraCalls, [true, false]);
    await close(tester);
  });

  testWidgets('点了视频接听：第一次先说明，取消就以语音继续；同意过的直接打开', (tester) async {
    service.videoState.value = ready;
    service.cameraRequested = true;
    await open(tester);
    expect(find.text('开启摄像头？'), findsOneWidget);
    expect(service.cameraCalls, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(service.cameraCalls, isEmpty);
    expect(find.byIcon(Icons.call_end_rounded), findsOneWidget);
    await close(tester);

    await tester.runAsync(() => Hive.box(AppConfig.settingsBox)
        .put('call_camera_intro_confirmed', true));
    service.cameraRequested = true;
    await open(tester);
    expect(find.text('开启摄像头？'), findsNothing);
    expect(service.cameraCalls, [true]);
    await close(tester);
  });

  testWidgets('看说明时通话结束：说明跟着关掉，自动弹的和自己点的都一样', (tester) async {
    for (final auto in [true, false]) {
      service.videoState.value = ready;
      service.cameraRequested = auto;
      await open(tester);
      if (!auto) {
        await tester.tap(find.byIcon(Icons.videocam_off_rounded));
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(find.text('开启摄像头？'), findsOneWidget);
      service.states.add(CallStateEvent(state: CallState.ended));
      await tester.idle();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('开启摄像头？'), findsNothing, reason: '自动=$auto');
      expect(service.cameraCalls, isEmpty);
      await close(tester);
      await tester.pump(const Duration(seconds: 3));
    }
  });

  testWidgets('正在打开时也能点关闭；暂不可用时置灰，恢复后要自己再点', (tester) async {
    service.videoState.value =
        ready.localCameraChanged(CallCameraState.starting);
    await open(tester);
    await tester.tapAt(tester.getCenter(find
        .ancestor(
            of: find.text('摄像头'), matching: find.byType(CallRoundButton))
        .first));
    await tester.pump(const Duration(milliseconds: 300));
    expect(service.cameraCalls, isNotEmpty);
    expect(service.cameraCalls, everyElement(isFalse));

    service.cameraCalls.clear();
    service.videoState.value = ready.channelClosed();
    await tester.pump();
    expect(find.text('视频暂不可用'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.videocam_off_rounded));
    await tester.pump(const Duration(milliseconds: 300));
    service.videoState.value = ready;
    await tester.pump();
    expect(service.cameraCalls, isEmpty);
    expect(find.text('开启摄像头？'), findsNothing);
    await close(tester);
  });

  testWidgets('对方画面只看对方说没说开着；自己的前置画面是镜像', (tester) async {
    service.videoState.value = ready;
    final remote = service.remoteVideo.value = RTCVideoRenderer();
    await open(tester);
    expect(find.byType(RTCVideoView), findsNothing, reason: '有画面但对方没说开着');

    service.videoState.value = ready.remoteCameraChanged(true);
    await tester.pump(const Duration(milliseconds: 500));
    var view = tester.widget<RTCVideoView>(find.byType(RTCVideoView));
    expect((view.videoRenderer, view.mirror), (remote, false));
    service.videoState.value = ready;
    await tester.pump();
    expect(find.byType(RTCVideoView), findsNothing);

    final local = service.localVideo.value = RTCVideoRenderer();
    final on = ready.localCameraChanged(CallCameraState.on);
    service.videoState.value = on;
    await tester.pump(const Duration(milliseconds: 500));
    view = tester.widget<RTCVideoView>(find.byType(RTCVideoView));
    expect((view.videoRenderer, view.mirror), (local, true));
    service.videoState.value = on.facingChanged(CallCameraFacing.back);
    await tester.pump();
    view = tester.widget<RTCVideoView>(find.byType(RTCVideoView));
    expect(view.mirror, isFalse);
    await close(tester);
  });

  testWidgets('头像颜色按用户名取，和聊天列表一致，与备注名无关', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        conversationsProvider.overrideWith((ref) => _Conversations())
      ],
      child: MaterialApp(
        home: Consumer(builder: (context, ref, _) {
          if (!ref.watch(conversationsProvider).hasValue) {
            return const SizedBox();
          }
          return CallScreen(
              contactId: 9,
              contactName: '备注名',
              isOutgoing: false,
              callService: service);
        }),
      ),
    ));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<SkinAvatar>(find.byType(SkinAvatar)).seed,
        contactAvatarSeed(9, 'bob'));
    await close(tester);
  });
}
