// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 收到消息的提示音：连着来消息时不抛错，响完后下一条还能响。
// 只替换 just_audio 的原生通道，Dart 部分是真实的，才能测到它切换平台时的行为。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/desktop_prefs.dart';
import 'package:bat_talk/services/message_sound_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart' show openMemoryBox;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const root = 'com.ryanheise.just_audio';
  var inits = 0, plays = 0, disposed = 0;
  var loadFails = false;

  /// 原生调用都要花一点时间，和真机一样。
  Future<void> native() =>
      Future<void>.delayed(const Duration(milliseconds: 10));

  void mockPlayer(String id) {
    MockStreamHandlerEventSink? events;
    void emit(int state) => events?.success({
          'processingState': state,
          'updateTime': DateTime.now().millisecondsSinceEpoch,
          'updatePosition': 0,
          'bufferedPosition': 0,
          'duration': 100000,
          'currentIndex': 0,
        });
    messenger.setMockStreamHandler(
        EventChannel('$root.data.$id'),
        MockStreamHandler.inline(onListen: (_, __) {}));
    messenger.setMockStreamHandler(
        EventChannel('$root.events.$id'),
        MockStreamHandler.inline(onListen: (_, sink) => events = sink));
    messenger.setMockMethodCallHandler(MethodChannel('$root.methods.$id'),
        (call) async {
      await native();
      if (call.method == 'load') {
        if (loadFails) throw PlatformException(code: 'load');
        emit(3); // ready
        return {'duration': 100000};
      }
      if (call.method == 'play') {
        plays++;
        // 播放结束才返回
        await Future<void>.delayed(const Duration(milliseconds: 60));
        emit(4); // completed
      }
      return <String, Object?>{};
    });
  }

  setUp(() {
    inits = plays = disposed = 0;
    loadFails = false;
    messenger.setMockMethodCallHandler(const MethodChannel('$root.methods'),
        (call) async {
      final id = (call.arguments as Map?)?['id'] as String?;
      if (call.method == 'init') {
        inits++;
        mockPlayer(id!);
      }
      await native();
      if (call.method == 'disposePlayer') disposed++;
      return <String, Object?>{};
    });
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.android_audio_manager',
      'com.ryanheise.av_audio_session',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async =>
          call.method == 'requestAudioFocus' ? true : null);
    }
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => Directory.systemTemp.path);
  });

  /// 跑 [body]，返回没有人接住的异常。
  Future<List<Object>> uncaught(Future<void> Function() body) async {
    final errors = <Object>[];
    final done = Completer<void>();
    runZonedGuarded(() async {
      await body();
      done.complete();
    }, (e, _) => errors.add(e));
    await done.future;
    return errors;
  }

  Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

  test('连着来消息：没有未捕获异常，播放器都释放，之后还能再响', () async {
    final sound = MessageSoundService();
    final errors = await uncaught(() async {
      // 间隔从同时到一声播到一半都有
      for (final gap in [0, 0, 5, 15, 30, 50, 80, 0, 110, 20, 60]) {
        sound.playReceiveSound();
        await wait(gap);
      }
      await wait(600);
    });
    expect(errors, isEmpty);
    expect(plays, greaterThanOrEqualTo(1));
    expect(disposed, inits);

    final before = plays;
    expect(
        await uncaught(() async {
          sound.playReceiveSound();
          await wait(600);
        }),
        isEmpty);
    expect(plays, before + 1);
    expect(disposed, inits);
  });

  test('Mac 关掉提示音后不响，打开后照常；手机不受影响', () async {
    Hive.init(Directory.systemTemp.createTempSync('sound').path);
    final box = await openMemoryBox(AppConfig.settingsBox);
    addTearDown(() async {
      DesktopLayout.debugOverride = null;
      await Hive.close();
    });
    Future<int> played(bool mac, bool on) async {
      DesktopLayout.debugOverride = mac;
      await box.put(DesktopPref.sound.key, on);
      final before = plays;
      MessageSoundService().playReceiveSound();
      await wait(600);
      return plays - before;
    }

    expect(await played(true, false), 0);
    expect(await played(true, true), 1);
    expect(await played(false, false), 1);
  });

  test('加载失败：不抛错，下一条照常响', () async {
    final sound = MessageSoundService();
    loadFails = true;
    final errors = await uncaught(() async {
      sound.playReceiveSound();
      await wait(600);
      expect(plays, 0);
      loadFails = false;
      sound.playReceiveSound();
      await wait(600);
    });
    expect(errors, isEmpty);
    expect(plays, 1);
    expect(disposed, inits);
  });
}
