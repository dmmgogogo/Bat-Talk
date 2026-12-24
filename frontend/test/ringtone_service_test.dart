// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 来电铃声和震动：安卓用铃声用途，按系统模式决定出不出声；什么时候停都停得掉。
// 只替换原生通道，just_audio 的 Dart 部分是真实的。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/services/message_sound_service.dart';
import 'package:bat_talk/services/ringtone_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const root = 'com.ryanheise.just_audio';
  final ringtone = RingtoneService();
  final log = <String>[];

  /// startAlert 的回答，为 null 时抛异常。
  bool? audible;
  Completer<void>? starting, loading;

  void mockPlayer(String id) {
    MockStreamHandlerEventSink? events;
    messenger.setMockStreamHandler(EventChannel('$root.data.$id'),
        MockStreamHandler.inline(onListen: (_, __) {}));
    messenger.setMockStreamHandler(EventChannel('$root.events.$id'),
        MockStreamHandler.inline(onListen: (_, sink) => events = sink));
    messenger.setMockMethodCallHandler(MethodChannel('$root.methods.$id'),
        (call) async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      switch (call.method) {
        case 'setAndroidAudioAttributes':
          log.add('用途 ${call.arguments['usage']}');
        case 'load':
          log.add('加载');
          await loading?.future;
          events?.success({
            'processingState': 3,
            'updateTime': DateTime.now().millisecondsSinceEpoch,
            'updatePosition': 0,
            'bufferedPosition': 0,
            'duration': 100000,
            'currentIndex': 0,
          });
          return {'duration': 100000};
        case 'play':
          log.add('播放');
          // 循环播放，不会自己结束
          return Completer<Object?>().future;
      }
      return <String, Object?>{};
    });
  }

  setUp(() {
    log.clear();
    audible = true;
    starting = loading = null;
    messenger.setMockMethodCallHandler(const MethodChannel('$root.methods'),
        (call) async {
      if (call.method == 'init') mockPlayer(call.arguments['id'] as String);
      if (call.method == 'disposePlayer') log.add('释放');
      return <String, Object?>{};
    });
    for (final name in [
      'com.ryanheise.audio_session',
      'com.ryanheise.android_audio_manager',
      'com.ryanheise.av_audio_session',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        if (call.method == 'setConfiguration') log.add('改全局会话');
        return call.method == 'requestAudioFocus' ? true : null;
      });
    }
    messenger.setMockMethodCallHandler(
        const MethodChannel('secure_chat/ringtone'), (call) async {
      log.add(call.method);
      if (call.method != 'startAlert') return null;
      await starting?.future;
      if (audible == null) throw PlatformException(code: 'alert');
      return audible;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => Directory.systemTemp.path);
  });
  tearDown(() async {
    await ringtone.stopAll();
    debugDefaultTargetPlatformOverride = null;
  });

  /// 用来确认「没有再发生什么」。等某件事发生用 [until]，机器忙时才不会误报。
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 250));

  Future<void> until(String entry, {int times = 1}) async {
    for (var i = 0; i < 2000; i++) {
      if (log.where((l) => l == entry).length >= times) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('没有等到「$entry」$times 次：$log');
  }

  // iOS 的会话由原生设置。放在最前：全局会话只在第一次播放时配置
  test('iOS：不改全局音频会话；停震动不等播放器，铃声停了才还原会话', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    unawaited(ringtone.playRingtone());
    await until('播放');
    expect(log, containsAllInOrder(['startAlert', '加载', '播放']));
    expect(log, isNot(contains('改全局会话')));
    log.clear();
    await ringtone.stopRingtone();
    expect(log, ['stopAlert', '释放', 'releaseAudio']);
    await ringtone.stopRingtone();
    expect(log, hasLength(3), reason: '重复停不再还原一次');
  });

  test('安卓：加载之前设成铃声用途（6）；停铃时停震动并释放', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    unawaited(ringtone.playRingtone());
    await until('播放');
    expect(log.where((l) => l != '改全局会话'),
        ['startAlert', '用途 6', '加载', '播放']);
    log.clear();
    await ringtone.stopAll();
    expect(log, ['stopAlert', '释放']);
  });

  test('震动、静音、勿扰时不建播放器，照样停得掉；问不到就播', () async {
    audible = false;
    unawaited(ringtone.playRingtone());
    await until('startAlert');
    await settle();
    await ringtone.stopRingtone();
    expect(log, ['startAlert', 'stopAlert']);

    audible = null;
    unawaited(ringtone.playRingtone());
    await until('播放');
  });

  test('还在准备就停铃：之后不会再响', () async {
    starting = Completer();
    unawaited(ringtone.playRingtone());
    await until('startAlert');
    await ringtone.stopRingtone();
    starting!.complete();
    await settle();
    expect(log, ['startAlert', 'stopAlert']);
  });

  for (final finishes in [true, false]) {
    test('加载途中停铃，之后加载${finishes ? '完成' : '一直没完成'}：不再响，没有未捕获异常',
        () async {
      final errors = <Object>[];
      final done = Completer<void>();
      runZonedGuarded(() async {
        loading = Completer();
        unawaited(ringtone.playRingtone());
        await until('加载');
        unawaited(ringtone.stopRingtone());
        await until('stopAlert');
        if (finishes) loading!.complete();
        await until('释放');
        await settle();
        done.complete();
      }, (e, _) {
        errors.add(e);
        if (!done.isCompleted) done.complete();
      });
      await done.future;
      expect(errors, isEmpty);
      expect(log, isNot(contains('播放')));

      // 下一次来电照常
      loading = null;
      log.clear();
      unawaited(ringtone.playRingtone());
      await until('播放');
    });
  }

  test('响铃时不播消息提示音，停铃后恢复；加载途中来电的也不播', () async {
    audible = false; // 只震动也算响铃
    unawaited(ringtone.playRingtone());
    MessageSoundService().playReceiveSound();
    await until('startAlert');
    await settle();
    expect(log, ['startAlert']);
    await ringtone.stopRingtone();

    log.clear();
    loading = Completer();
    MessageSoundService().playReceiveSound();
    await until('加载');
    unawaited(ringtone.playRingtone());
    loading!.complete();
    // 提示音的播放器释放了，说明它已经走完，不会再播
    await until('释放');
    expect(log, isNot(contains('播放')));
    await ringtone.stopRingtone();

    log.clear();
    loading = null;
    MessageSoundService().playReceiveSound();
    await until('播放');
    // 播放最多等 3 秒就放弃，等它释放，不把计时器留给下一条用例
    await until('释放');
  });

  test('连着两次来电：先停掉前一个播放器，最后全部停下', () async {
    unawaited(ringtone.playRingtone());
    await until('播放');
    unawaited(ringtone.playRingtone());
    await until('播放', times: 2);
    await ringtone.stopRingtone();
    await until('释放', times: 2);
    expect(log.where((l) => l == '播放'), hasLength(2));
    expect(log.where((l) => l == '释放'), hasLength(2));
    expect(log.lastIndexOf('stopAlert'), greaterThan(log.lastIndexOf('startAlert')));
  });

  test('Mac：照常播放，不碰手机的震动', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    unawaited(ringtone.playRingtone());
    await until('播放');
    await ringtone.stopRingtone();
    expect(log, containsAllInOrder(['加载', '播放', '释放']));
    expect(log.where((l) => l.endsWith('Alert') || l == 'releaseAudio'),
        isEmpty);
  });

  test('回铃音：不震动、不设铃声用途', () async {
    unawaited(ringtone.playRingback());
    await until('播放');
    await ringtone.stopRingback();
    expect(log, containsAllInOrder(['加载', '播放', '释放']));
    expect(log, isNot(contains('用途 6')));
    expect(log, isNot(contains('startAlert')));
  });
}
