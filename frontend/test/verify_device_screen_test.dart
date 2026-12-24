// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 「正在验证设备」页的重试（docs/multi-device-implementation.md 6.7）。
//
// 单独一个文件：闸门的操作排成一队，队列是静态的，别的用例的假时钟销毁后会把这里卡住。
// flutter_test 自带的 HttpOverrides 对所有请求返回 400，不会连服务器。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/key_gate_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  late Box user;
  late Box settings;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_verify');
    Hive.init(dir.path);
    user = await Hive.openBox(AppConfig.userBox);
    settings = await Hive.openBox(AppConfig.settingsBox);
    await Hive.openBox(AppConfig.keysBox);
    await Hive.openBox(AppConfig.sessionsBox);
    await settings.put(DeviceIdentity.installIdKey, 'a' * 32);
    await SignalProtocolService()
        .initialize(userId: 8001, deviceId: AppConfig.defaultDeviceId);
  });

  testWidgets('验证页：重试仍失败就停在原地，会话转正后才进首页', (tester) async {
    final signal = SignalProtocolService();
    await tester.runAsync(() async {
      await settings.put('app_language', 'zh');
      await signal.generateIdentityKey(
          userId: 8001, expectedFingerprint: '', reset: false);
      await signal.confirmIdentityKeyOnServer(
          userId: 8001, localFingerprint: signal.localIdentityFingerprint()!);
      await AuthSession.save(
        token: 'pending-token-0123456789',
        refreshToken: 'r',
        deviceId: 'a' * 32,
        authState: AuthSession.statePending,
        extra: {'user_id': 8001},
      );
    });
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: const VerifyDeviceScreen(),
        routes: {'/home': (_) => const Text('HOME')},
      ),
    ));
    Future<void> retry(bool Function() done) async {
      await tester.tap(find.widgetWithText(ElevatedButton, '重试'));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      for (var i = 0; i < 400 && !done(); i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(done(), isTrue);
    }

    const t = AppText(AppLanguage.zh);
    await retry(() =>
        find.text(t.t('md_verify_network_failed')).evaluate().isNotEmpty);
    expect(find.text('HOME'), findsNothing);

    await tester.runAsync(() => user.put('auth_state', 'full'));
    await retry(() => find.text('HOME').evaluate().isNotEmpty);

    // 等进首页时启动的后台请求和定时器都结束，不断开的话会一直重连
    await tester.pump(const Duration(milliseconds: 100));
    WebSocketService().disconnect();
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  });
}
