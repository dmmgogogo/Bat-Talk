// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/screens/auth/dial_codes.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/screens/profile/language_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('login_row');
    Hive.init(dir.path);
    await Hive.openBox(AppConfig.settingsBox);
    await Hive.openBox(AppConfig.userBox);
    await Hive.openBox(AppConfig.keysBox);
  });
  tearDown(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  testWidgets('语言菜单在任何界面语言下都用各语言自己的名称', (tester) async {
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
          theme: AppSkin.classicBlueTheme(), home: const LoginScreen()),
    ));
    await tester.pump();
    tester.takeException();
    final container = ProviderScope.containerOf(
        tester.element(find.byType(LoginScreen)));
    for (final language in AppLanguage.values) {
      // 写设置是真的磁盘操作
      await tester.runAsync(() => container
          .read(appLanguageProvider.notifier)
          .setLanguage(language));
      await tester.pump();
      tester.takeException();
      await tester.tap(find.byIcon(Icons.language));
      // 光标一直在闪，不能等它静止
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      for (final name in ['English', '简体中文', '日本語']) {
        expect(find.text(name), findsOneWidget, reason: '$language');
      }
      // 勾只在当前语言那一行，菜单整个在圆钮下面
      final check = tester.getCenter(find.byIcon(Icons.check_rounded));
      final current = tester.getCenter(find.text(languageNativeName(language)));
      expect(check.dy, closeTo(current.dy, 1), reason: '$language');
      expect(tester.getTopLeft(find.text('English')).dy,
          greaterThan(tester.getBottomLeft(find.byIcon(Icons.language)).dy));
      await tester.tapAt(Offset.zero);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }
    await tester.pump(const Duration(seconds: 5)); // AuthService 的启动计时器
  });

  test('每个区号都有国旗和三种语言的名字，区号不重复', () {
    expect({for (final d in kDialCodes) d.code}, hasLength(kDialCodes.length));
    for (final d in kDialCodes) {
      expect(d.region, matches(RegExp(r'^[A-Z]{2}$')), reason: d.code);
      expect(d.flag.runes, hasLength(2), reason: d.code);
      expect([d.en, d.zh, d.ja], everyElement(isNotEmpty), reason: d.code);
    }
    final sg = kDialCodes.firstWhere((d) => d.code == '+65');
    expect(sg.flag, '🇸🇬');
  });

  test('地区对应的区号', () {
    for (final (region, code) in const [
      ('SG', '+65'), ('sg', '+65'), ('CN', '+86'), ('US', '+1'), ('CA', '+1'),
      ('KZ', '+7'), ('HK', '+852'), ('ZZ', null), ('', null), (null, null),
    ]) {
      expect(dialCodeForRegion(region), code, reason: '$region');
    }
  });

  testWidgets('区号默认跟随手机地区；安卓以所在网络为准，自己选过的不再改', (tester) async {
    final platform = tester.platformDispatcher;
    addTearDown(platform.clearAllTestValues);
    const channel = MethodChannel('secure_chat/push');
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> open(String key) async {
      await tester.pumpWidget(ProviderScope(
        key: ValueKey(key),
        child: MaterialApp(
            theme: AppSkin.classicBlueTheme(), home: const LoginScreen()),
      ));
      await tester.pump();
      tester.takeException();
    }

    platform.localeTestValue = const Locale('zh', 'SG');
    await open('手机地区');
    expect(find.text('+65'), findsOneWidget);
    platform.localeTestValue = const Locale('zh', 'ZZ');
    await open('不认识的地区');
    expect(find.text('+1'), findsOneWidget);

    platform.localeTestValue = const Locale('zh', 'CN');
    for (final (reply, code) in [('sg', '+65'), ('', '+86')]) {
      messenger.setMockMethodCallHandler(
          channel, (call) async => call.method == 'deviceRegion' ? reply : null);
      await open('网络在 $reply');
      expect(find.text(code), findsOneWidget, reason: reply);
    }

    // 还没问到就自己选了
    final answer = Completer<String>();
    messenger.setMockMethodCallHandler(channel,
        (call) => call.method == 'deviceRegion' ? answer.future : Future.value());
    await open('先选');
    await tester.tap(find.text('+86'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.text('🇷🇺'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    answer.complete('sg');
    await tester.pump();
    expect(find.text('+7'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5)); // AuthService 的启动计时器
  });

  testWidgets('选区号：显示国旗和当前语言的国家名，三种语言都能搜，选中的打勾', (tester) async {
    await tester.runAsync(() =>
        Hive.box(AppConfig.settingsBox).put('app_language', 'zh'));
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
          theme: AppSkin.classicBlueTheme(), home: const LoginScreen()),
    ));
    await tester.pump();
    tester.takeException();
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      tester.takeException();
    }

    await tester.tap(find.text('+1'));
    await settle();
    expect(find.text('🇺🇸'), findsOneWidget);
    expect(find.text('美国 / 加拿大'), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    for (final query in ['新加坡', 'singap', 'シンガ', '65']) {
      await tester.enterText(find.byType(TextField).last, query);
      await settle();
      expect(find.text('新加坡'), findsAtLeastNWidgets(1), reason: query);
      expect(find.text('🇸🇬'), findsOneWidget, reason: query);
      expect(find.text('🇺🇸'), findsNothing, reason: query);
    }
    await tester.tap(find.text('🇸🇬'));
    await settle();
    expect(find.text('🇸🇬'), findsNothing, reason: '选了就关掉');
    expect(find.text('+65'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5)); // AuthService 的启动计时器
  });

  final skins = {
    '经典蓝': AppSkin.classicBlueTheme,
    '夜间': AppSkin.classicNightTheme,
    '另一套布局': AppSkin.modernBusinessLightTheme,
  };
  for (final MapEntry(key: name, value: theme) in skins.entries) {
    testWidgets('$name：手机号有 0000 0000 占位，区号居中，两个框同高对齐', (tester) async {
      await tester.pumpWidget(ProviderScope(
        // 主题要在平台设好之后才建，控件密度是建主题时按平台定的
        child: MaterialApp(theme: theme(), home: const LoginScreen()),
      ));
      await tester.pump();
      // 测试字体是等宽方块，比真实字体宽，有的行会溢出，与这里无关
      tester.takeException();

      expect(find.text('0000 0000'), findsOneWidget);
      final code = find.textContaining(RegExp(r'^\+\d+$')).first;
      final codeBox = tester.getRect(
          find.ancestor(of: code, matching: find.byType(InkWell)).first);
      expect(tester.getCenter(code).dx, closeTo(codeBox.center.dx, 0.5));

      // InputDecorator 会被外层撑到 52，要量真正画出来的边框
      Rect border(Finder field) => tester.getRect(find.descendant(
          of: field,
          matching: find.byWidgetPredicate(
              (w) => w.runtimeType.toString() == '_BorderContainer')));
      final phone = border(find.byType(TextField).first);
      expect(phone.top, closeTo(codeBox.top, 0.5));
      expect(phone.bottom, closeTo(codeBox.bottom, 0.5));
      expect(border(find.byType(TextField).last).height,
          closeTo(phone.height, 0.5),
          reason: '密码框也一样高');

      await tester.pump(const Duration(seconds: 5)); // AuthService 的启动计时器
    },
        variant: const TargetPlatformVariant(
            {TargetPlatform.iOS, TargetPlatform.android, TargetPlatform.macOS}));
  }
}
