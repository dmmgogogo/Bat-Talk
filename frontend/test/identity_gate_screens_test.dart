// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 说明页、重置页、询问页：两种皮肤、三种语言都能完整显示，关键后果和入口都在。
//
// flutter_test 自带的 HttpOverrides 对所有请求返回 400，不会连服务器。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/identity_mismatch_screen.dart';
import 'package:bat_talk/ui/screens/auth/key_gate_screen.dart';
import 'package:bat_talk/ui/screens/auth/migration_prompt_screen.dart';
import 'package:bat_talk/ui/screens/auth/reset_identity_screen.dart';
import 'package:bat_talk/ui/screens/devices/pairing_request_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  late Box user;
  late Box settings;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_gate_screens');
    Hive.init(dir.path);
    user = await Hive.openBox(AppConfig.userBox);
    settings = await Hive.openBox(AppConfig.settingsBox);
    await Hive.openBox(AppConfig.keysBox);
    await Hive.openBox(AppConfig.sessionsBox);
    await SignalProtocolService()
        .initialize(userId: 8001, deviceId: AppConfig.defaultDeviceId);
  });

  Future<void> show(WidgetTester tester, Widget screen, ThemeData theme) async {
    tester.view.physicalSize = const Size(375, 667);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      child: MaterialApp(theme: theme, home: screen),
    ));
    await tester.pump();
  }

  // 重置页会查一次「是否已设密码」，等它的请求和超时定时器都结束
  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  test('闸门结果对应的页面', () {
    expect(keyGateScreen(KeyGateResult.ready), isNull);
    expect(keyGateScreen(KeyGateResult.needsMigrationPrompt),
        isA<MigrationPromptScreen>());
    expect(keyGateScreen(KeyGateResult.identityMismatch),
        isA<IdentityMismatchScreen>());
    expect(keyGateScreen(KeyGateResult.needsResetPassword),
        isA<ResetIdentityScreen>());
    expect(keyGateScreen(KeyGateResult.needsActivation),
        isA<VerifyDeviceScreen>());
  });

  final themes = {
    '经典蓝': AppSkin.classicBlueTheme(),
    '声呐': AppSkin.sonarDarkTheme(),
  };
  for (final theme in themes.entries) {
    testWidgets('${theme.key}：三种语言都完整显示', (tester) async {
      for (final lang in AppLanguage.values) {
        await tester
            .runAsync(() => settings.put('app_language', lang.code));
        await tester.runAsync(() => user.put('has_password', true));
        final t = AppText(lang).t;

        await show(tester, const IdentityMismatchScreen(), theme.value);
        expect(find.text(t('identity_mismatch_heading')), findsOneWidget);
        expect(find.text(t('identity_mismatch_continue')), findsOneWidget);
        expect(find.text(t('identity_mismatch_view_history')), findsOneWidget);
        expect(find.text(t('logout')), findsOneWidget);

        await show(tester, const ResetIdentityScreen(), theme.value);
        expect(find.text(t('reset_identity_body')), findsOneWidget);
        expect(find.byType(TextField), findsOneWidget);

        await show(tester, const MigrationPromptScreen(), theme.value);
        expect(
            find.widgetWithText(ElevatedButton, t('md_prompt_authorize')),
            findsOneWidget,
            reason: '默认项');
        expect(
            find.text(t('md_prompt_authorize_version')), findsOneWidget);
        expect(find.text(t('md_prompt_scan_migration')), findsOneWidget);
        expect(find.text(t('migration_prompt_reset')), findsOneWidget);
        expect(find.text(t('logout')), findsOneWidget);

        await show(tester, const VerifyDeviceScreen(), theme.value);
        expect(find.text(t('md_verify_body')), findsOneWidget);
        expect(find.text(t('md_verify_network_failed')), findsOneWidget);
        expect(find.text(t('md_verify_retry')), findsOneWidget);
        expect(find.text(t('logout')), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await drain(tester);
    });
  }

  testWidgets('继续前要确认，确认按钮是红字', (tester) async {
    final signal = SignalProtocolService();
    await tester.runAsync(() async {
      await settings.put('app_language', 'zh');
      await signal.generateIdentityKey(
          userId: 8001, expectedFingerprint: '', reset: false);
      await signal.markIdentityMismatch(
          userId: 8001, localFingerprint: signal.localIdentityFingerprint()!);
    });
    expect(signal.identityMismatch, isTrue);
    await show(tester, const IdentityMismatchScreen(), AppSkin.classicBlueTheme());
    await tester.tap(find.widgetWithText(ElevatedButton, '继续'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<TgDialogButton>(find.widgetWithText(TgDialogButton, '确定'))
            .destructive,
        isTrue);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(IdentityMismatchScreen), findsOneWidget);
    await tester.runAsync(() => signal.archiveIdentityKey(userId: 8001));
    await drain(tester);
  });

  testWidgets('说明页停留期间不一致已清除：点继续不再确认、不报错，直接进首页',
      (tester) async {
    final signal = SignalProtocolService();
    await tester.runAsync(() async {
      await settings.put('app_language', 'zh');
      await signal.generateIdentityKey(
          userId: 8001, expectedFingerprint: '', reset: false);
      await signal.confirmIdentityKeyOnServer(
          userId: 8001, localFingerprint: signal.localIdentityFingerprint()!);
    });
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: const IdentityMismatchScreen(),
        routes: {'/home': (_) => const Text('HOME')},
      ),
    ));
    await tester.tap(find.widgetWithText(ElevatedButton, '继续'));
    for (var i = 0; i < 20 && find.text('HOME').evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('HOME'), findsOneWidget);
    expect(signal.hasIdentityKey(), isTrue);
    await tester.runAsync(() => Hive.box(AppConfig.keysBox).clear());
    await signal.initialize(
        userId: 8001, deviceId: AppConfig.defaultDeviceId);
    await drain(tester);
  });

  testWidgets('询问页：默认项打开授权页', (tester) async {
    await tester.runAsync(() => settings.put('app_language', 'zh'));
    await show(tester, const MigrationPromptScreen(), themes['经典蓝']!);
    await tester.tap(find.text('用已登录的设备授权'));
    await tester.pumpAndSettle();
    expect(find.byType(PairingRequestScreen), findsOneWidget);
  });

  testWidgets('没有登录密码：不显示密码框，引导先设密码', (tester) async {
    await tester.runAsync(() => settings.put('app_language', 'zh'));
    await tester.runAsync(() => user.put('has_password', false));
    await show(tester, const ResetIdentityScreen(), themes['经典蓝']!);
    const t = AppText(AppLanguage.zh);
    expect(find.byType(TextField), findsNothing);
    expect(find.text(t.t('reset_identity_need_password')), findsOneWidget);
    expect(find.text(t.t('set_password_action')), findsOneWidget);
    await drain(tester);
  });

  testWidgets('不输密码不能提交', (tester) async {
    await tester.runAsync(() => settings.put('app_language', 'zh'));
    await tester.runAsync(() => user.put('has_password', true));
    await show(tester, const ResetIdentityScreen(), themes['声呐']!);
    final submit = find.widgetWithText(ElevatedButton, '重置身份');
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    expect(find.text('请输入密码'), findsOneWidget);
    expect(SignalProtocolService().hasIdentityKey(), isFalse);
    await drain(tester);
  });
}
