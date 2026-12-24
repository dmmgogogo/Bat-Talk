// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 录语音消息时来电：响铃不影响录音，接听才丢弃，不留下还在录的状态，也不会发出去。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/services/audio_service.dart';
import 'package:bat_talk/services/ringtone_service.dart';
import 'package:bat_talk/ui/screens/chat/widgets/voice_recorder_button.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final audio = AudioService();
  final log = <String>[];
  Completer<void>? starting;
  Object? ringingWith;
  late Directory dir;
  String? path;

  setUp(() {
    log.clear();
    starting = null;
    dir = Directory.systemTemp.createTempSync('voice_interrupt');
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'), (call) async {
      switch (call.method) {
        case 'hasPermission':
          return true;
        case 'start':
          log.add('开始');
          path = call.arguments['path'] as String;
          File(path!).writeAsStringSync('x');
          await starting?.future;
        case 'stop':
          log.add('停止');
          return path;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('secure_chat/ringtone'), (call) async {
      if (call.method != 'startAlert') return null;
      ringingWith = call.arguments;
      return call.arguments != true;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => dir.path);
  });
  tearDown(() async {
    await audio.cancelRecording();
    dir.deleteSync(recursive: true);
  });

  test('接听时丢弃录音：停下、删文件、之后拿不到结果', () async {
    var told = 0;
    final sub = audio.interruptedStream.listen((_) => told++);
    expect(await audio.startRecording(), isTrue);
    expect(AudioService.microphoneInUse, isTrue);
    await AudioService.interruptRecording();
    await pumpEventQueue();
    expect(log, ['开始', '停止']);
    expect((audio.isRecording, AudioService.microphoneInUse, told),
        (false, false, 1));
    expect(File(path!).existsSync(), isFalse);
    expect(await audio.stopRecording(), isNull);
    await AudioService.interruptRecording();
    expect(log, hasLength(2), reason: '没在录时什么都不做');
    await sub.cancel();
  });

  test('录音器还在启动时接听：启动完马上停下', () async {
    starting = Completer();
    final started = audio.startRecording();
    while (log.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await AudioService.interruptRecording();
    starting!.complete();
    expect(await started, isFalse);
    expect(log, ['开始', '停止']);
    expect((audio.isRecording, AudioService.microphoneInUse), (false, false));
    expect(File(path!).existsSync(), isFalse);
  });

  test('只响铃不碰录音，并告诉原生正在录；录完后恢复', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await audio.startRecording();
    await RingtoneService().playRingtone();
    expect(ringingWith, isTrue);
    await RingtoneService().stopRingtone();
    expect(audio.isRecording, isTrue);
    expect(log, ['开始']);

    await audio.stopRecording();
    expect(AudioService.microphoneInUse, isFalse);
  });

  testWidgets('录音面板：被通话打断后收起，不发送', (tester) async {
    var sent = 0, closed = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: VoiceRecordingPanel(
            onSend: (_) => sent++, onCancel: () => closed++),
      ),
    ));
    // 面板里的后续步骤要 pump 才会执行，文件操作要真实时间，两样交替
    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 1000 && !done(); i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(done(), isTrue);
      await tester.pump();
    }

    await until(() => audio.isRecording);
    await tester.runAsync(AudioService.interruptRecording);
    await until(() => closed > 0);
    expect((sent, closed), (0, 1));
    await tester.pumpWidget(const SizedBox());
  });
}
