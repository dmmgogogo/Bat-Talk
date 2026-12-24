// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 统一的通话入口：能不能拨、首次开摄像头的说明、交给谁显示。
import 'dart:async';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/start_call.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

void main() {
  const t = AppText(AppLanguage.zh);
  final nav = GlobalKey<NavigatorState>();
  late List<CallTarget> shown;
  /// 完成就是界面收起了。要在测试里面新建，不然等不到
  late Completer<void> closed;
  bool? result;

  setUp(() async {
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    shown = [];
    result = null;
    presentCall = (navigator, call, {onReady}) {
      shown.add(call);
      return closed.future;
    };
  });
  tearDown(() async {
    presentCall = pushCallScreen;
    DesktopLayout.debugOverride = null;
    await Hive.close();
  });

  Future<void> tapCall(WidgetTester tester, {required bool video}) async {
    result = null;
    await tester.pumpWidget(MaterialApp(
        navigatorKey: nav,
        theme: AppSkin.modernBusinessLightTheme(),
        home: const Scaffold(body: Text('home'))));
    unawaited(startCall(tester.element(find.text('home')), t,
            contactId: 9, contactName: 'Bob', contactAvatar: 'a', video: video)
        .then((v) => result = v));
    await tester.pumpAndSettle();
  }

  final intro = find.text(t.t('call_camera_intro_title'));

  testWidgets('语音直接拨，不弹摄像头说明；界面收起后才返回 true', (tester) async {
    closed = Completer();
    await tapCall(tester, video: false);
    expect(intro, findsNothing);
    final call = shown.single;
    expect((call.contactId, call.contactName, call.contactAvatar),
        (9, 'Bob', 'a'));
    expect((call.isOutgoing, call.video), (true, false));
    expect(result, isNull);
    closed.complete();
    await tester.pump();
    await tester.pump();
    expect(result, isTrue);
  });

  testWidgets('首次拨视频先说明：取消不拨、下次还弹；确认后拨出，以后不弹', (tester) async {
    closed = Completer()..complete();
    await tapCall(tester, video: true);
    expect(intro, findsOneWidget);
    expect(find.text(t.t('call_camera_intro_body')), findsOneWidget);
    expect(shown, isEmpty, reason: '确认之前不能开始，拨出就会请求权限');
    await tester.tap(find.text(t.t('cancel')));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(shown, isEmpty);

    await tapCall(tester, video: true);
    await tester.tap(find.text(t.t('call_camera_intro_confirm')));
    await tester.pumpAndSettle();
    // 记下「已确认」是真实的异步
    for (var i = 0; i < 20 && result == null; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(result, isTrue);
    expect(shown.single.video, isTrue);

    await tapCall(tester, video: true);
    expect(result, isTrue);
    expect(shown, hasLength(2));
    expect(intro, findsNothing);
  });

  testWidgets('电脑不支持通话时不拨', (tester) async {
    DesktopLayout.debugOverride = true;
    if (DesktopCaps.calls) return;
    await tapCall(tester, video: true);
    expect(result, isFalse);
    expect(shown, isEmpty);
    expect(intro, findsNothing);
  });
}
