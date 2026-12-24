// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 通话页：接通前头像有脉动，接通后停下；安静时音量波形也不重绘；结束后自己关掉。
import 'dart:async';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/call_video_view.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/utils/after_frame.dart';
import 'package:bat_talk/ui/widgets/toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

void main() {
  setUp(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'com.ryanheise.just_audio.methods',
      'com.ryanheise.audio_session',
      'com.ryanheise.av_audio_session',
      'com.ryanheise.android_audio_manager',
    ]) {
      messenger.setMockMethodCallHandler(
          MethodChannel(name), (_) async => <String, dynamic>{});
    }
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
  });
  tearDown(Hive.close);

  /// 1 秒内有多少帧、多少次重建。
  Future<(int, int)> measure(WidgetTester tester) async {
    var frames = 0, rebuilds = 0;
    debugOnRebuildDirtyWidget = (_, __) => rebuilds++;
    for (var i = 0; i < 60; i++) {
      final before = rebuilds, scheduled = tester.binding.hasScheduledFrame;
      await tester.pump(const Duration(microseconds: 16667));
      // 定时器触发的重建发生在 pump 里面，事先看不到排了帧
      if (scheduled || rebuilds > before) frames++;
    }
    debugOnRebuildDirtyWidget = null;
    return (frames, rebuilds);
  }

  for (final (name, theme) in [
    ('现代商务', AppSkin.modernBusinessLightTheme()),
    ('声呐', AppSkin.sonarDarkTheme()),
  ]) {
    testWidgets('$name：接通后只剩每秒一次的计时', (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          theme: theme,
          home: CallScreen(
              contactId: 9, contactName: 'Bob', isOutgoing: false),
        ),
      ));
      CallService().debugEmit(CallStateEvent(state: CallState.ringing));
      await tester.pump();
      await tester.pump();
      final (ringing, _) = await measure(tester);
      expect(ringing, 60);

      CallService().debugEmit(CallStateEvent(state: CallState.connected));
      await tester.pump();
      // 底色渐变和头像光晕收尾
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump(const Duration(milliseconds: 100));
      final (frames, rebuilds) = await measure(tester);
      debugPrint('$name 通话页接通后 1 秒：$frames 帧，重建 $rebuilds 次');
      expect(frames, lessThanOrEqualTo(2));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  }

  /// 时间前进，但不画帧：真机上界面静止时就是这样。
  Future<void> idle(WidgetTester tester, Duration time) async {
    await (tester.binding as AutomatedTestWidgetsFlutterBinding).delayed(time);
  }

  /// 只画请求过的帧，画完为止。
  Future<void> drawRequested(WidgetTester tester) async {
    for (var i = 0; i < 200 && tester.binding.hasScheduledFrame; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  final nav = GlobalKey<NavigatorState>();

  Future<void> openCall(WidgetTester tester, ThemeData theme) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
          navigatorKey: nav,
          theme: theme,
          home: const Scaffold(body: Text('home'))),
    ));
  }

  Future<void> pushCall(WidgetTester tester, String name) async {
    nav.currentState!.push(MaterialPageRoute<void>(
        builder: (_) =>
            CallScreen(contactId: 9, contactName: name, isOutgoing: false)));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  void emit(CallState state, [CallEndReason? reason]) =>
      CallService().debugEmit(CallStateEvent(state: state, endReason: reason));

  for (final (skin, theme) in [
    ('现代商务', AppSkin.modernBusinessLightTheme()),
    ('声呐', AppSkin.sonarDarkTheme()),
  ]) {
    for (final (name, connected, reason) in [
      ('接通后挂断', true, CallEndReason.hangup),
      ('接通后断线', true, CallEndReason.error),
      ('接通前取消', false, CallEndReason.hangup),
      ('无人接听', false, CallEndReason.timeout),
    ]) {
      testWidgets('$skin $name：没有别的帧时，通话页也会自己关掉', (tester) async {
        await openCall(tester, theme);
        await pushCall(tester, 'Bob');
        emit(CallState.ringing);
        await tester.pump();
        if (connected) {
          emit(CallState.connected);
          await tester.pump();
        }
        emit(CallState.ended, reason);
        await tester.idle();
        await drawRequested(tester);
        await idle(tester, const Duration(milliseconds: 1600));
        expect(tester.binding.hasScheduledFrame, isTrue, reason: '要主动请求一帧');
        await drawRequested(tester);
        expect(find.byType(CallScreen), findsNothing);
        expect(find.text('home'), findsOneWidget);
        await tester.pump(const Duration(seconds: 10));
      });
    }
  }

  testWidgets('连续两通：旧页面不接管新来电，只关自己，不碰上面的弹窗', (tester) async {
    await openCall(tester, AppSkin.sonarDarkTheme());
    await pushCall(tester, 'First');
    emit(CallState.connected);
    await tester.pump();
    emit(CallState.ended, CallEndReason.hangup);
    await tester.idle();
    await tester.pump();

    // 还没关掉时来了第二通
    emit(CallState.incoming);
    emit(CallState.connected);
    await tester.idle();
    unawaited(showDialog<void>(
        context: nav.currentContext!, builder: (_) => const Text('second')));
    await tester.pump();
    expect(find.text('通话已结束'), findsOneWidget, reason: '还是第一通的状态');
    expect(find.byIcon(Icons.call_rounded), findsNothing, reason: '没有变成来电');
    await idle(tester, const Duration(milliseconds: 1600));
    await drawRequested(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(find.text('second'), findsOneWidget);
    nav.currentState!.pop();
    await tester.pump(const Duration(seconds: 1));

    // 第二通的页面照常工作、照常关闭
    await pushCall(tester, 'Second');
    emit(CallState.connected);
    await tester.idle();
    await tester.pump();
    expect(find.text('00:00'), findsOneWidget);
    emit(CallState.ended, CallEndReason.hangup);
    await tester.idle();
    await drawRequested(tester);
    await idle(tester, const Duration(milliseconds: 1600));
    await drawRequested(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(find.text('home'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
  });

  // 以下两条固定拆分之前的外观和提示，页面换实现时不能变
  testWidgets('结束提示：文字、停留时间和原来一致', (tester) async {
    await openCall(tester, AppSkin.modernBusinessLightTheme());
    for (final (reason, notice, message) in [
      (CallEndReason.offline, null, '对方不在线'),
      (CallEndReason.busy, null, '对方忙线中'),
      (CallEndReason.rejected, null, '对方已拒绝'),
      (CallEndReason.timeout, null, '无人接听'),
      (CallEndReason.error, null, '通话失败'),
      (CallEndReason.hangup, null, null),
      (CallEndReason.error, CallNotice.answeredElsewhere, '已在其他设备接听'),
    ]) {
      await pushCall(tester, 'Bob');
      CallService().debugEmit(CallStateEvent(
          state: CallState.ended, endReason: reason, notice: notice));
      await tester.idle();
      await tester.pump();
      expect(find.text('通话已结束'), findsOneWidget);
      if (message == null) {
        expect(find.byType(ToastBar), findsNothing);
      } else {
        final bar = tester.widget<ToastBar>(find.byType(ToastBar).first);
        expect(bar.message, message);
        expect(bar.duration, Duration(seconds: notice == null ? 2 : 4));
        expect(bar.behavior, SnackBarBehavior.floating);
      }
      await tester.pump(const Duration(milliseconds: 1400));
      expect(find.byType(CallScreen), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(CallScreen), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(seconds: 1));
    }
  });

  testWidgets('按钮和状态文字和原来一致；结束后点挂断立刻关掉', (tester) async {
    await openCall(tester, AppSkin.modernBusinessLightTheme());
    await pushCall(tester, 'Bob');
    expect(find.text('正在准备…'), findsOneWidget);
    for (final (state, label) in [
      (CallState.outgoing, '正在呼叫...'),
      (CallState.ringing, '对方振铃中...'),
      (CallState.incoming, '来电...'),
      (CallState.connected, '00:00'),
    ]) {
      emit(state);
      await tester.idle();
      await tester.pump();
      expect(find.text(label), findsOneWidget);
      expect(find.text('接听'),
          state == CallState.incoming ? findsOneWidget : findsNothing);
    }
    // 按钮读服务的真实状态：没点过，接通后就是外放
    bool? active(String label) => tester
        .widget<CallRoundButton>(find.ancestor(
            of: find.text(label), matching: find.byType(CallRoundButton)))
        .active;
    final audio = CallService().audioState as ValueNotifier<CallAudioState>;
    expect((active('静音'), active('扬声器')), (false, false));
    audio.value = const CallAudioState(muted: true, speakerOn: true);
    await tester.pump();
    expect((active('静音'), active('扬声器')), (true, true));
    expect(find.byIcon(Icons.mic_off_rounded), findsOneWidget);
    audio.value = const CallAudioState();
    await tester.pump();

    // 返回手势不能丢下还在进行的通话：留下小窗，点它回来
    await nav.currentState!.maybePop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('call_mini_window')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CallScreen), findsOneWidget);

    emit(CallState.ended, CallEndReason.hangup);
    await tester.idle();
    await tester.pump();
    await tester.tap(find.byIcon(Icons.call_end_rounded));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CallScreen), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('afterNextFrame 会请求一帧', (tester) async {
    await tester.pumpWidget(const SizedBox());
    expect(tester.binding.hasScheduledFrame, isFalse);
    var ran = 0;
    afterNextFrame(() => ran++);
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(ran, 1);
  });
}
