// 通话页：接通前头像有脉动，接通后停下；安静时音量波形也不重绘。
import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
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
          home: const CallScreen(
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
      await tester.pump(const Duration(milliseconds: 500));
      final (frames, rebuilds) = await measure(tester);
      debugPrint('$name 通话页接通后 1 秒：$frames 帧，重建 $rebuilds 次');
      expect(frames, lessThanOrEqualTo(2));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  }
}
