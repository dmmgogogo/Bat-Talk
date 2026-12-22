// 「我的」页：各行右侧的文字、箭头、开关都贴着同一条右边线。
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

  for (final (name, theme, icon) in [
    ('现代商务', AppSkin.modernBusinessLightTheme(), 20.0),
    ('声呐', AppSkin.sonarDarkTheme(), 18.0),
  ]) {
    for (final (lang, change) in [
      ('zh', '修改密码'),
      ('en', 'Change Password'),
    ]) {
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

        final arrows = find.byWidgetPredicate((w) =>
            w is Icon && w.icon == Icons.chevron_right && w.size == icon);
        expect(arrows, findsAtLeastNWidgets(5));
        final rights = {
          for (final e in arrows.evaluate())
            tester.getRect(find.byWidget(e.widget)).right
        };
        expect(rights, hasLength(1), reason: '箭头：$rights');
        final right = rights.single;
        if (name == '声呐') {
          // 没有箭头的行，文字自己贴右边
          final value = find.textContaining('2023-11-1').first;
          expect(tester.getRect(value).right, moreOrLessEquals(right));
          expect(tester.widget<Text>(value).textAlign, TextAlign.right);
        } else {
          expect(tester.getRect(find.text(change)).right,
              moreOrLessEquals(right));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 10));
      });
    }
  }
}
