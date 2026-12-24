// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 桌面的设置页、登录闸门页：页面在左栏的嵌套导航里时，命名路由和关弹窗都走
// 根导航；赞助、拍照、重置身份不显示；左栏宽 340 排得下。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/user_profile.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/user_provider.dart';
import 'package:bat_talk/services/device_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/desktop/desktop_logout_dialog.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/key_gate_screen.dart';
import 'package:bat_talk/ui/screens/auth/migration_prompt_screen.dart';
import 'package:bat_talk/ui/screens/auth/set_password_screen.dart';
import 'package:bat_talk/ui/screens/debug/debug_log_screen.dart';
import 'package:bat_talk/ui/screens/devices/device_list_screen.dart';
import 'package:bat_talk/ui/screens/devices/pairing_authorize_screen.dart';
import 'package:bat_talk/ui/screens/groups/create_group_screen.dart';
import 'package:bat_talk/ui/screens/help/help_feedback_screen.dart';
import 'package:bat_talk/ui/screens/profile/appearance_screen.dart';
import 'package:bat_talk/ui/screens/profile/language_screen.dart';
import 'package:bat_talk/ui/screens/profile/my_profile_screen.dart';
import 'package:bat_talk/ui/screens/profile/profile_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/update_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Profile extends UserProfileNotifier {
  _Profile() {
    loadProfile();
  }

  @override
  Future<void> loadProfile() async => state = AsyncValue.data(UserProfile(
        userId: 1,
        username: 'alice_with_a_rather_long_name',
        nickname: '名字很长很长很长很长很长很长很长很长',
        avatarUrl: '',
        phoneNumber: '13800138000',
        createdAt: 1700000000,
        lastLoginAt: 1700000000,
      ));

  @override
  Future<void> updateProfile({String? nickname, String? avatarUrl}) async {}
}

class _Devices extends DeviceListApi {
  @override
  Future<List<LoginDevice>> list() async => [
        for (final (id, current, legacy) in [
          ('a', true, false),
          ('b', false, false),
          ('', false, true),
        ])
          LoginDevice.fromJson({
            'device_id': id,
            'device_name': 'MacBook Pro (macOS 27.2.0)',
            'device_type': 'macos',
            'is_current': current,
            'is_online': current,
            'is_legacy': legacy,
            'authorized': current,
            'last_seen_at': '2026-12-22T09:00:00Z',
          }),
      ];
}

void main() {
  const zh = AppText(AppLanguage.zh);

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('bat_talk_dp')).path);
  });

  setUp(() async {
    DesktopLayout.debugOverride = true;
    mockPlugins();
    final settings = await openMemoryBox(AppConfig.settingsBox);
    await settings.put('app_language', 'zh');
    final user = await openMemoryBox(AppConfig.userBox);
    await user.put('has_password', true);
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    await Hive.close();
  });

  /// [nested] 时与桌面左栏一样，页面在根导航首页里的另一个导航中。
  Future<void> show(WidgetTester tester, Widget page,
      {ThemeData? theme,
      bool nested = true,
      double width = 340,
      double height = 2600}) async {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      overrides: [userProfileProvider.overrideWith((ref) => _Profile())],
      child: MaterialApp(
        theme: theme ?? AppSkin.classicBlueTheme(),
        routes: {
          '/login': (_) => const Text('LOGIN'),
          '/home': (_) => const Text('HOME'),
        },
        home: nested
            ? Navigator(
                onGenerateRoute: (_) =>
                    MaterialPageRoute<void>(builder: (_) => page))
            : page,
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('我的页在左栏里登出：专用确认文案，确认后整窗回到登录页', (tester) async {
    await show(tester, const ProfileScreen());
    Future<void> openDialog() async {
      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      expect(find.text(zh.t('desktop_logout_confirm')), findsOneWidget);
      expect(find.text(zh.t('desktop_logout_disk_note')), findsOneWidget);
    }

    await openDialog();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(ProfileScreen), findsOneWidget);

    await openDialog();
    await tester.tap(find.text('清除并退出'));
    await waitFor(tester, find.text('LOGIN'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('LOGIN'), findsOneWidget);
    expect(find.byType(ProfileScreen), findsNothing);
    await close(tester);
  });

  testWidgets('闸门页登出：同一个确认框，回到登录页', (tester) async {
    await show(tester, const VerifyDeviceScreen());
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    expect(find.text(zh.t('desktop_logout_confirm')), findsOneWidget);
    await tester.tap(find.text('清除并退出'));
    await waitFor(tester, find.text('LOGIN'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('LOGIN'), findsOneWidget);
    await close(tester);
  });

  testWidgets('强制设密码页登出：桌面写明会清密钥并保留原有警告，手机照旧', (tester) async {
    final warning = find.text(zh.t('set_password_logout_warning_body'));
    final wipes = find.text(zh.t('desktop_logout_confirm'));
    DesktopLayout.debugOverride = false;
    await show(tester, const SetPasswordScreen(isForced: true));
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    expect(warning, findsOneWidget);
    expect(wipes, findsNothing);

    DesktopLayout.debugOverride = true;
    await show(tester, const SetPasswordScreen(isForced: true));
    await tester.tap(find.text('退出登录'));
    await tester.pumpAndSettle();
    expect(warning, findsOneWidget);
    expect(wipes, findsOneWidget);
    await tester.tap(find.text('清除并退出'));
    await waitFor(tester, find.text('LOGIN'));
    await tester.pumpAndSettle();
    expect(find.text('LOGIN'), findsOneWidget);
    await close(tester);
  });

  testWidgets('保存昵称：关掉的是加载框，不是本页', (tester) async {
    await show(tester, const MyProfileScreen());
    await tester.tap(find.text('昵称'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text(zh.t('nickname_updated')), findsOneWidget);
    expect(find.byType(MyProfileScreen), findsOneWidget);
    await close(tester);
  });

  for (final desktop in [true, false]) {
    for (final (name, theme) in [
      ('经典蓝', AppSkin.classicBlueTheme()),
      ('现代商务', AppSkin.modernBusinessLightTheme()),
      ('声呐', AppSkin.sonarDarkTheme()),
    ]) {
      testWidgets('设置页 ${desktop ? '桌面' : '手机'} $name：赞助、换头像、检查更新',
          (tester) async {
        DesktopLayout.debugOverride = desktop;
        await show(tester, const ProfileScreen(), theme: theme);
        expect(find.text(zh.t('support_me')),
            desktop ? findsNothing : findsOneWidget);
        expect(find.text(zh.t('help_feedback')), findsOneWidget);
        expect(find.byType(UpdateTile, skipOffstage: false), findsOneWidget);

        final picks = <Object?>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/image_picker'),
            (call) async {
          picks.add((call.arguments as Map)['source']);
          return null;
        });
        // 单栏和手机一样，头像下面有单独一行
        await tester.tap(find.text(zh.t('settings_change_photo')));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        // 电脑没有拍照，只剩一种来源，不再多问一次
        final asks = desktop ? findsNothing : findsOneWidget;
        expect(find.text(zh.t('pick_from_gallery')), asks);
        expect(find.text(zh.t('take_photo')), asks);
        if (!desktop) {
          await tester.tap(find.text(zh.t('pick_from_gallery')));
          await tester.pumpAndSettle();
        }
        expect(picks, [1], reason: '从相册选');
        expect(tester.takeException(), isNull);
        await close(tester);
      });
    }
  }

  testWidgets('询问页：桌面不显示重置身份，提示到手机上操作；手机照旧', (tester) async {
    await show(tester, const MigrationPromptScreen(), nested: false);
    expect(find.text(zh.t('migration_prompt_reset')), findsNothing);
    expect(find.text(zh.t('desktop_reset_identity_on_phone')), findsOneWidget);
    expect(find.text(zh.t('md_prompt_authorize')), findsOneWidget);
    expect(find.text(zh.t('md_prompt_scan_migration')), findsNothing);
    expect(find.text('这台电脑还没有你的密钥'), findsOneWidget);
    expect(find.textContaining('这台手机'), findsNothing);
    expect(find.textContaining('可以重置身份'), findsNothing);

    DesktopLayout.debugOverride = false;
    await show(tester, const MigrationPromptScreen(), nested: false);
    expect(find.text(zh.t('md_prompt_scan_migration')), findsOneWidget);
    expect(find.text('这台手机还没有你的密钥'), findsOneWidget);
    expect(find.textContaining('可以重置身份'), findsOneWidget);
    expect(find.text(zh.t('migration_prompt_reset')), findsOneWidget);
    expect(find.text(zh.t('desktop_reset_identity_on_phone')), findsNothing);
    await close(tester);
  });

  testWidgets('设备列表：能扫码时显示授权入口', (tester) async {
    for (final desktop in [true, false]) {
      DesktopLayout.debugOverride = desktop;
      expect(DesktopCaps.scan, isTrue);
      await show(tester, DeviceListScreen(api: _Devices()));
      expect(find.text(zh.t('md_auth_entry')), findsOneWidget);
    }
    await close(tester);
  });

  /// 测试字体每个字都是方块，英文比实际宽一倍，窄栏里会误报溢出。换成 Flutter 自带的
  /// Roboto；它没有中文和日文，仍按方块算，与实际宽度一致。
  Future<void> loadLatinFont() async {
    final file = File('${Platform.environment['FLUTTER_ROOT']}'
        '/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf');
    final bytes = ByteData.sublistView(await file.readAsBytes());
    // macOS 默认的两个字体名，和现代商务皮肤指定的
    for (final family in [
      '.AppleSystemUIFont',
      'CupertinoSystemText',
      'Avenir Next',
    ]) {
      await (FontLoader(family)..addFont(Future.value(bytes))).load();
    }
  }

  testWidgets('280 到 460 宽：注册时间、最后登录完整显示，字号不变', (tester) async {
    await tester.runAsync(loadLatinFont);
    await tester.runAsync(() => SignalProtocolService()
        .initialize(userId: 1, deviceId: AppConfig.defaultDeviceId));
    DesktopLayout.debugOverride = true;
    addTearDown(() => DesktopLayout.debugOverride = null);
    final date = RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d$');
    for (final skin in [
      AppSkin.classicBlueTheme(),
      AppSkin.modernBusinessLightTheme(),
    ]) {
      for (final lang in ['zh', 'en', 'ja']) {
        for (final width in [280.0, 340.0, 460.0]) {
          await tester.runAsync(
              () => Hive.box(AppConfig.settingsBox).put('app_language', lang));
          tester.view.physicalSize = Size(width, 2400);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          await tester.pumpWidget(ProviderScope(
            key: UniqueKey(),
            overrides: [
              userProfileProvider.overrideWith((ref) => _Profile())
            ],
            child: MaterialApp(theme: skin, home: const MyProfileScreen()),
          ));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          final dates = find.byWidgetPredicate(
              (w) => w is Text && date.hasMatch(w.data ?? ''));
          expect(dates, findsNWidgets(2), reason: '$lang $width');
          for (final e in dates.evaluate()) {
            final p = tester.renderObject<RenderParagraph>(find.descendant(
                of: find.byWidget(e.widget), matching: find.byType(RichText)));
            expect(p.didExceedMaxLines, isFalse, reason: '$lang $width');
            expect(p.size.width,
                greaterThanOrEqualTo(p.getMaxIntrinsicWidth(double.infinity)),
                reason: '$lang $width：要在一行里显示完整');
            expect(p.text.style!.fontSize, greaterThanOrEqualTo(13));
          }
          expect(tester.takeException(), isNull);
        }
      }
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  // 平台设为 macOS：滚动条、控件密度都按桌面的来
  testWidgets('左栏 280 到 460 宽：设置类页面三种语言都没有溢出', (tester) async {
    await tester.runAsync(loadLatinFont);
    final probe = TextPainter(
        text: TextSpan(
            text: 'i' * 10,
            style: AppSkin.classicBlueTheme().textTheme.bodyMedium),
        textDirection: TextDirection.ltr)
      ..layout();
    expect(probe.width, lessThan(70), reason: '字体没有换成功');
    await tester.runAsync(() => SignalProtocolService()
        .initialize(userId: 1, deviceId: AppConfig.defaultDeviceId));
    final pages = <String, Widget Function()>{
      '我的': () => const ProfileScreen(),
      '密码': () => const SetPasswordScreen(isForced: false),
      '设备': () => DeviceListScreen(api: _Devices()),
      '授权新设备': () => const PairingAuthorizeScreen(),
      '建群': () => const CreateGroupScreen(),
      '调试日志': () => const DebugLogScreen(),
      '我的资料': () => const MyProfileScreen(),
      '外观': () => const AppearanceScreen(),
      '语言': () => const LanguageScreen(),
      '帮助': () => const HelpFeedbackScreen(),
      '询问页': () => const MigrationPromptScreen(),
      '登出确认': () => Builder(builder: (context) {
            WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(
                showDesktopLogoutDialog(
                    context, AppText(AppLanguageNotifier.currentLanguage()))));
            return const Scaffold();
          }),
    };
    for (final lang in AppLanguage.values) {
      await tester.runAsync(
          () => Hive.box(AppConfig.settingsBox).put('app_language', lang.code));
      for (final theme in [
        AppSkin.classicBlueTheme(),
        AppSkin.modernBusinessLightTheme(),
      ]) {
        for (final (page, width) in [
          for (final page in pages.entries)
            for (final width in [280.0, 320.0, 340.0, 430.0, 460.0])
              (page, width),
        ]) {
          await show(tester, page.value(),
              theme: theme, width: width, height: 560);
          final list = find.byType(Scrollable);
          if (page.key == '我的') {
            for (var i = 0; i < 8; i++) {
              await tester.drag(list.first, const Offset(0, -300));
              await tester.pump();
            }
          }
          expect(tester.takeException(), isNull,
              reason: '${page.key} ${lang.code} $width');
        }
      }
    }
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  test('静态检查：命名路由都从根导航走', () {
    final call = RegExp(r'\b\w*[pP]ush\w*Named\w*(<[^>]*>)?\(');
    var checked = 0;
    final bad = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final code = f
          .readAsLinesSync()
          .map((l) => l.trimLeft().startsWith('//') ? '' : l)
          .join('\n');
      for (final m in call.allMatches(code)) {
        checked++;
        // 从语句开头到调用处
        final start = code.lastIndexOf(RegExp(r'[;{}]'), m.start) + 1;
        var receiver = code.substring(start, m.start);
        final local = RegExp(r'(\w+)\??\.\s*$').firstMatch(receiver)?.group(1);
        if (local != null) {
          // 先存进局部变量的，看它是怎么来的
          final from = code
              .substring(0, start)
              .lastIndexOf(RegExp('final $local\\s*='));
          if (from >= 0) {
            receiver += code.substring(from, code.indexOf(';', from));
          }
        }
        if (!receiver.contains('rootNavigator: true') &&
            !receiver.contains('navigatorKey')) {
          final line = '\n'.allMatches(code.substring(0, m.start)).length + 1;
          bad.add('${f.path}:$line');
        }
      }
    }
    expect(bad, isEmpty);
    expect(checked, greaterThanOrEqualTo(9));
  });
}
