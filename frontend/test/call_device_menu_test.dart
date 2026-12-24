// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// Mac 的设备菜单：切换时有反馈、不会卡住，失败和拔掉设备都有提示。
import 'dart:async';

import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_device_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaDeviceInfo;

const _text = AppText(AppLanguage.zh);

MediaDeviceInfo _device(String kind, String id, String label) =>
    MediaDeviceInfo(kind: kind, deviceId: id, label: label);

final _mic = _device('audioinput', 'm1', '内置麦克风');
final _headsetMic = _device('audioinput', 'h', '耳机');
final _speaker = _device('audiooutput', 's1', '内置扬声器');
final _headset = _device('audiooutput', 'h', '耳机');
final _camera = _device('videoinput', 'c1', '内置摄像头');

class _Service implements CallService {
  final states = StreamController<CallStateEvent>.broadcast();
  final selected = <String>[];
  /// 在用例里建：在 setUp 里建的不走假时钟。
  late Completer<bool> pending;
  int watched = 0;

  @override
  CallState state = CallState.connected;
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  final ValueNotifier<CallDevices> devices = ValueNotifier(CallDevices(
    microphones: [_mic, _headsetMic],
    speakers: [_speaker, _headset],
    cameras: [_camera],
  ));
  @override
  final ValueNotifier<CallVideoState> videoState = ValueNotifier(
      CallVideoState.start(
              encrypted: true, isOutgoing: false, intent: CallMedia.voice)
          .channelOpened());
  @override
  Future<void> watchDevices() async => watched++;
  @override
  Future<bool> selectMicrophone(String id) {
    selected.add('麦克风 $id');
    return pending.future;
  }

  @override
  Future<bool> selectSpeaker(String id) {
    selected.add('扬声器 $id');
    return pending.future;
  }

  @override
  Future<CallCameraResult> selectCamera(String id) async {
    selected.add('摄像头 $id');
    return CallCameraResult.failed;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late _Service service;
  late List<String> messages;

  setUp(() {
    DesktopLayout.debugOverride = true;
    service = _Service();
    messages = [];
  });
  tearDown(() => DesktopLayout.debugOverride = null);

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => showCallDeviceMenu(context,
              service: service, text: _text, onMessage: messages.add),
          child: const Text('打开'),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  final menu = find.byType(CallDeviceMenu);
  final busy = find.byType(CircularProgressIndicator);

  testWidgets('先画出「正在切换」再调原生，等待时能关菜单、不重复切换', (tester) async {
    await open(tester);
    expect(service.watched, 1);
    // 没选过：麦克风、扬声器、摄像头各显示系统默认
    expect(find.text('系统默认'), findsNWidgets(3));

    service.pending = Completer();
    await tester.tap(find.text('耳机').last);
    expect(service.selected, isEmpty, reason: '还没画出来就调用，界面会先卡住');
    await tester.pump();
    expect(busy, findsOneWidget);
    await tester.pump();
    expect(service.selected, ['扬声器 h']);
    expect(find.text('正在切换…'), findsOneWidget);

    await tester.tap(find.text('内置麦克风'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(service.selected, hasLength(1));

    await tester.tapAt(const Offset(5, 5));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(menu, findsNothing);
    service.pending.complete(false);
    await tester.pump();
    expect(messages, ['没有切换成功，请重试或换一个设备'], reason: '菜单关了也要知道没成功');
  });

  testWidgets('原生一直不返回：到时间提示，可以再选', (tester) async {
    service.pending = Completer();
    await open(tester);
    await tester.tap(find.text('耳机').first);
    await tester.pump();
    await tester.pump(kDeviceSwitchTimeout - const Duration(seconds: 1));
    expect(busy, findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(busy, findsNothing);
    expect(find.text('没有切换成功，请重试或换一个设备'), findsOneWidget);
    await tester.tap(find.text('内置扬声器'));
    await tester.pump();
    await tester.pump();
    expect(service.selected, ['麦克风 h', '扬声器 s1']);
    service.pending.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('没有切换成功，请重试或换一个设备'), findsNothing);
    expect(messages, isEmpty);
  });

  testWidgets('麦克风还没打开时不能换声音设备', (tester) async {
    service.pending = Completer();
    service.state = CallState.outgoing;
    await open(tester);
    await tester.tap(find.text('内置麦克风'));
    await tester.tap(find.text('内置扬声器'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(service.selected, isEmpty);
    // 响铃之后可以
    service.state = CallState.ringing;
    service.states.add(CallStateEvent(state: CallState.ringing));
    await tester.pumpAndSettle();
    await tester.tap(find.text('内置麦克风'));
    await tester.pump();
    await tester.pump();
    expect(service.selected, ['麦克风 m1']);
    service.pending.complete(true);
    await tester.pumpAndSettle();
  });

  testWidgets('系统默认那一项用界面语言，没选过时打勾', (tester) async {
    service.devices.value = CallDevices(microphones: [
      _device('audioinput', 'default', 'default (内置麦克风)'),
      _mic,
    ]);
    await open(tester);
    expect(find.text('系统默认（内置麦克风）'), findsOneWidget);
    expect(find.textContaining('default'), findsNothing);
    expect(find.text('系统默认'), findsNothing);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
  });

  testWidgets('明文通话没有摄像头一组；通话结束菜单自己关闭', (tester) async {
    service.videoState.value = CallVideoState.none;
    await open(tester);
    expect(find.text('麦克风'), findsOneWidget);
    expect(find.text('摄像头'), findsNothing);
    service.states.add(CallStateEvent(state: CallState.ended));
    await tester.pumpAndSettle();
    expect(menu, findsNothing);
    expect(find.text('打开'), findsOneWidget);
  });

  test('拔掉设备提示一次；通话结束清空列表不算', () {
    final lost = <String>[];
    final watcher = CallDeviceLossWatcher(service.devices, lost.add);
    service.devices.value = CallDevices(
        microphones: [_mic], speakers: [_speaker], cameras: [_camera]);
    expect(lost, ['耳机']);
    service.devices.value = const CallDevices();
    expect(lost, hasLength(1));
    watcher.dispose();
    service.devices.value = CallDevices(microphones: [_mic]);
    service.devices.value = CallDevices(speakers: [_speaker]);
    expect(lost, hasLength(1));
  });
}
