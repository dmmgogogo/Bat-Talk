// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 设置页：各行右侧的文字、箭头、开关都贴着同一条右边线。
import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/user_profile.dart';
import 'package:bat_talk/providers/user_provider.dart';
import 'package:bat_talk/ui/screens/profile/profile_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Profile extends UserProfileNotifier {
  @override
  Future<void> loadProfile() async => state = AsyncValue.data(UserProfile(
        userId: 1,
        username: 'alice',
        nickname: 'A',
        avatarUrl: '',
        phoneNumber: '13800138000',
        createdAt: 1700000000,
        lastLoginAt: 1700000000,
      ));
}

void main() {
  setUp(() async {
    await openMemoryBox(AppConfig.settingsBox);
    await (await openMemoryBox(AppConfig.userBox)).put('has_password', true);
  });
  tearDown(Hive.close);

  for (final (name, theme) in [
    ('现代商务', AppSkin.modernBusinessLightTheme()),
    ('经典蓝', AppSkin.classicBlueTheme()),
  ]) {
    for (final lang in ['zh', 'en', 'ja']) {
      testWidgets('$name $lang：右侧对齐，没有溢出', (tester) async {
        await tester.runAsync(
            () => Hive.box(AppConfig.settingsBox).put('app_language', lang));
        mockPlugins();
        tester.view.physicalSize = const Size(375, 2400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(ProviderScope(
          overrides: [userProfileProvider.overrideWith((ref) => _Profile())],
          child: MaterialApp(theme: theme, home: const ProfileScreen()),
        ));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final arrows = find.byIcon(Icons.chevron_right_rounded);
        expect(arrows, findsAtLeastNWidgets(7));
        Set<double> rightsOf(Finder f) => {
              for (final e in f.evaluate())
                tester.getRect(find.byWidget(e.widget)).right
            };
        expect(rightsOf(arrows), hasLength(1));
        // 右侧的值离箭头图标 5
        final language = {'zh': '简体中文', 'en': 'English', 'ja': '日本語'}[lang]!;
        final value = tester.getRect(find.text(language)).right;
        expect(value, moreOrLessEquals(rightsOf(arrows).single - 29));
        expect(
            tester
                .getRect(find.text(AppConfig.appVersion.split('+').first))
                .right,
            moreOrLessEquals(value));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 10));
      });
    }
  }
}
