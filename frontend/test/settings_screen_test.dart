// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 设置页：各入口打开对应页面、去掉的四项不在、主题和语言点选立即生效、删除账号要输入
// DELETE；电脑双栏在右栏打开并高亮，单栏整页推入。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/models/user_profile.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/user_provider.dart';
import 'package:bat_talk/services/patch_update_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/desktop/desktop_shell.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/set_password_screen.dart';
import 'package:bat_talk/ui/screens/debug/debug_log_screen.dart';
import 'package:bat_talk/ui/screens/devices/device_list_screen.dart';
import 'package:bat_talk/ui/screens/echo/echo_screen.dart';
import 'package:bat_talk/ui/screens/help/help_feedback_screen.dart';
import 'package:bat_talk/ui/screens/profile/appearance_screen.dart';
import 'package:bat_talk/ui/screens/profile/language_screen.dart';
import 'package:bat_talk/ui/screens/profile/my_profile_screen.dart';
import 'package:bat_talk/ui/screens/profile/profile_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/theme_skin_provider.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/ui/widgets/sonar/safety_waveform.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_bottom_nav.dart';
import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Profile extends UserProfileNotifier {
  @override
  Future<void> loadProfile() async => state = AsyncValue.data(UserProfile(
        userId: 1,
        username: 'alice',
        nickname: 'Alice',
        avatarUrl: '',
        phoneNumber: '13800138000',
        createdAt: 1700000000,
        lastLoginAt: 1700000000,
      ));
}

class _Themed extends ConsumerWidget {
  const _Themed(this.home);
  final Widget home;

  @override
  Widget build(BuildContext context, WidgetRef ref) => MaterialApp(
        navigatorKey: navigatorKey,
        theme: ref.watch(appThemeSkinProvider) == AppThemeSkin.classicNight
            ? AppSkin.classicNightTheme()
            : AppSkin.classicBlueTheme(),
        themeAnimationDuration: Duration.zero,
        home: home,
      );
}

void main() {
  const zh = AppText(AppLanguage.zh);

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('bat_talk_st')).path);
  });
  setUp(() async {
    mockPlugins();
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    await (await openMemoryBox(AppConfig.userBox)).put('has_password', true);
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    await Hive.close();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester, Size size, {bool desktop = false}) async {
    DesktopLayout.debugOverride = desktop;
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [userProfileProvider.overrideWith((ref) => _Profile())],
      child: _Themed(desktop
          ? DesktopShell(
              currentTab: DesktopTab.values.last,
              onSelectTab: (_) {},
              master: const ProfileScreen(),
            )
          : const ProfileScreen()),
    ));
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  // 右栏里可能有同样的字，只点设置列表里的
  Finder row(String title) => find.descendant(
      of: find.byType(ProfileScreen), matching: find.text(title));
  Future<void> tapRow(WidgetTester tester, String title) async {
    await tester.tap(row(title));
    await settle(tester);
  }

  const phone = Size(390, 1200), wide = Size(1100, 900), narrow = Size(600, 900);
  const entries = <String, Type>{
    '我的资料': MyProfileScreen,
    '修改密码': SetPasswordScreen,
    '所有设备': DeviceListScreen,
    '外观': AppearanceScreen,
    '语言': LanguageScreen,
    '帮助与反馈': HelpFeedbackScreen,
  };

  testWidgets('手机：每一行都整页推入对应页面，能返回', (tester) async {
    await show(tester, phone);
    for (final MapEntry(key: title, value: page) in entries.entries) {
      await tapRow(tester, title);
      expect(find.byType(page), findsOneWidget, reason: title);
      expect(ModalRoute.of(tester.element(find.byType(page))),
          isA<MaterialPageRoute<dynamic>>());
      expect(DesktopNav.settingsPage.value, isNull);
      navigatorKey.currentState!.pop();
      await settle(tester);
      expect(find.byType(page), findsNothing, reason: title);
    }
    await close(tester);
  });

  // 电脑右栏开着「通用」，只看设置列表
  Finder inList(Finder matching) => find.descendant(
      of: find.byType(ProfileScreen, skipOffstage: false),
      matching: matching,
      skipOffstage: false);
  for (final desktop in [false, true]) {
    testWidgets('${desktop ? '电脑' : '手机'}：去掉的四项不在，退出和删除账号在', (tester) async {
      await show(tester, desktop ? wide : phone, desktop: desktop);
      expect(find.byType(SafetyWaveform), findsNothing);
      for (final gone in ['波形', '心情', '迁移', '预览']) {
        expect(inList(find.textContaining(gone, skipOffstage: false)),
            findsNothing);
      }
      expect(inList(find.byType(TgSwitch, skipOffstage: false)), findsNothing);
      expect(row('退出登录'), findsOneWidget);
      expect(row('删除账号'), findsOneWidget);
      await close(tester);
    });
  }

  testWidgets('版本号后面跟着热更新的补丁号，没打过补丁就不显示', (tester) async {
    for (final (number, shown) in [(null, ''), (3, ' · 补丁 3')]) {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [userProfileProvider.overrideWith((ref) => _Profile())],
        child: _Themed(Scaffold(
            body: ProfileScreen(
                patches: PatchUpdateService(reader: _Patch(number))))),
      ));
      await settle(tester);
      await tester.drag(find.byType(ListView), const Offset(0, -2000));
      await settle(tester);
      expect(
          find.text(
              '${AppConfig.appName} v${AppConfig.appVersion}$shown'),
          findsOneWidget);
    }
    await close(tester);
  });

  testWidgets('长按版本号出现蝙蝠，点一下回到设置页', (tester) async {
    DesktopLayout.debugOverride = false;
    await tester.pumpWidget(ProviderScope(
      overrides: [userProfileProvider.overrideWith((ref) => _Profile())],
      child: const _Themed(Scaffold(body: ProfileScreen())),
    ));
    await settle(tester);
    final version = find.textContaining(AppConfig.appVersion);
    await tester.scrollUntilVisible(version, 300,
        scrollable: find.byType(Scrollable).first);
    await tester.longPress(version);
    await tester.pumpAndSettle();
    expect(find.text(EchoScreen.author), findsOneWidget);
    await tester.tap(find.byType(EchoScreen));
    await tester.pumpAndSettle();
    expect(find.byType(EchoScreen), findsNothing);
    expect(find.byType(ProfileScreen), findsOneWidget);
  });

  testWidgets('手机滚到底：删除账号和版本号都在底栏上方', (tester) async {
    DesktopLayout.debugOverride = false;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final (size, safe) in [
      (const Size(320, 568), 0.0),
      (const Size(390, 844), 34.0),
      (const Size(430, 932), 34.0),
    ]) {
      tester.view.physicalSize = size;
      tester.view.padding = FakeViewPadding(bottom: safe);
      tester.view.viewPadding = FakeViewPadding(bottom: safe);
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [userProfileProvider.overrideWith((ref) => _Profile())],
        // 与首页一样，底栏浮在内容上面
        child: _Themed(Scaffold(
          extendBody: true,
          body: const ProfileScreen(),
          bottomNavigationBar: SonarBottomNav(
            currentIndex: 0,
            onTap: (_) {},
            items: const [SonarNavItem(icon: Icons.settings, label: '设置')],
          ),
        )),
      ));
      await settle(tester);
      await tester.drag(find.byType(ListView), const Offset(0, -2000));
      await settle(tester);
      // 仓库里的配置就是正式环境：连点版本号不能打开调试日志
      expect(AppConfig.isProduction, isTrue);
      for (var i = 0; i < 12; i++) {
        await tester.tap(find.textContaining(AppConfig.appVersion),
            warnIfMissed: false);
      }
      await settle(tester);
      expect(find.byType(DebugLogScreen), findsNothing);
      final navTop = tester
          .getRect(find.descendant(
              of: find.byType(SonarBottomNav),
              matching: find.byType(BackdropFilter)))
          .top;
      final version = tester.getRect(find.textContaining('v${AppConfig.appVersion}'));
      expect(version.bottom, lessThanOrEqualTo(navTop - 24), reason: '$size');
      expect(row('删除账号').hitTestable(), findsOneWidget, reason: '$size');
    }
    await close(tester);
  });

  testWidgets('主题点选立即生效并保存，勾跟着走', (tester) async {
    await show(tester, phone);
    await tapRow(tester, '外观');
    Brightness brightness() =>
        Theme.of(tester.element(find.byType(AppearanceScreen))).brightness;
    expect(brightness(), Brightness.light);
    double checkX() => tester.getCenter(find.byIcon(Icons.check_rounded)).dx;
    final before = checkX();
    await tester.tap(find.text('夜间模式'));
    await settle(tester);
    expect(brightness(), Brightness.dark);
    expect(checkX(), greaterThan(before));
    expect(Hive.box(AppConfig.settingsBox).get('theme_skin'), 'classicNight');
    navigatorKey.currentState!.pop();
    await settle(tester);
    expect(row('夜间模式'), findsOneWidget);
    await close(tester);
  });

  testWidgets('语言点选立即生效并保存；名称用各自的文字，译名跟界面走', (tester) async {
    await show(tester, phone);
    await tapRow(tester, '语言');
    bool checked(String title) => tester
        .widget<SettingsChoiceRow>(find.ancestor(
            of: find.text(title).first,
            matching: find.byType(SettingsChoiceRow)))
        .selected;
    expect(checked('简体中文'), isTrue);
    expect(find.text('英语'), findsOneWidget);
    expect(find.text('简体中文'), findsOneWidget, reason: '译名相同时只显示一行');
    await tester.tap(find.text('日本語'));
    await settle(tester);
    expect(checked('日本語'), isTrue);
    expect(checked('简体中文'), isFalse);
    expect(find.text('英語'), findsOneWidget);
    expect(find.text('言語'), findsWidgets, reason: '标题');
    expect(Hive.box(AppConfig.settingsBox).get('app_language'), 'ja');
    navigatorKey.currentState!.pop();
    await settle(tester);
    // 从本机读语言的行也要跟着变
    expect(row('アップデートを確認'), findsOneWidget);
    expect(row('ログアウト'), findsOneWidget);
    await close(tester);
  });

  for (final desktop in [false, true]) {
    testWidgets('${desktop ? '电脑' : '手机'}删除账号：没输入 DELETE 不能确认', (tester) async {
      await show(tester, desktop ? wide : phone, desktop: desktop);
      await tapRow(tester, '删除账号');
      await tester.tap(find.text('继续'));
      await settle(tester);
      bool enabled() {
        final label = find.text('永久删除');
        return tester
                .widget<TgDialogButton>(find.ancestor(
                    of: label, matching: find.byType(TgDialogButton)))
                .onPressed !=
            null;
      }

      final input = find.byType(CupertinoTextField);
      expect(enabled(), isFalse);
      await tester.enterText(input, 'delete');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      expect(enabled(), isFalse);
      expect(input, findsOneWidget, reason: '回车也不能绕过');
      await tester.enterText(input, 'DELETE');
      await tester.pump();
      expect(enabled(), isTrue);
      await tester.tap(find.text('取消'));
      await settle(tester);
      expect(input, findsNothing);
      await close(tester);
    });
  }

  bool selected(WidgetTester tester, String title) => tester
      .widget<SettingsRow>(
          find.ancestor(of: row(title), matching: find.byType(SettingsRow)))
      .selected;

  testWidgets('电脑双栏：子页面在右栏，对应行高亮；下级页也在右栏；关掉后取消高亮', (tester) async {
    await show(tester, wide, desktop: true);
    for (final MapEntry(key: title, value: page) in entries.entries) {
      await tapRow(tester, title);
      expect(tester.getTopLeft(find.byType(page)).dx, greaterThan(300),
          reason: title);
      expect([for (final t in entries.keys) if (selected(tester, t)) t],
          [title]);
      expect(DesktopNav.current.value, isNull);
    }
    expect(DesktopNav.masterKey.currentState!.canPop(), isFalse);

    // 子页面里再推入，再点同一行回到第一层
    Navigator.of(tester.element(find.byType(HelpFeedbackScreen))).push(
        MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('下一层'))));
    await settle(tester);
    expect(tester.getTopLeft(find.text('下一层')).dx, greaterThan(300));
    await tapRow(tester, '帮助与反馈');
    expect(find.text('下一层'), findsNothing);
    expect(find.byType(HelpFeedbackScreen), findsOneWidget);

    await tapRow(tester, '语言');
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(find.byType(LanguageScreen), findsNothing);
    expect(find.byType(DesktopEmptyDetail), findsOneWidget);
    expect(selected(tester, '语言'), isFalse);
    await close(tester);
  });

  testWidgets('电脑：打开设置子页会关掉聊天，再开聊天就取消高亮', (tester) async {
    await show(tester, wide, desktop: true);
    const target = DetailTarget.chat(7);
    void openChat() => openChatRoute<void>(null,
        target: target, builder: (_) => const Scaffold(body: Text('聊天')));
    openChat();
    await settle(tester);
    await tapRow(tester, '语言');
    expect(find.text('聊天', skipOffstage: false), findsNothing);
    expect(DesktopNav.current.value, isNull);
    openChat();
    await settle(tester);
    expect(find.byType(LanguageScreen, skipOffstage: false), findsNothing);
    expect(DesktopNav.current.value, target);
    expect(selected(tester, '语言'), isFalse);
    await close(tester);
  });

  testWidgets('电脑单栏：整页推入、有返回键、不高亮；变窄前开着的子页变宽后还在', (tester) async {
    await show(tester, narrow, desktop: true);
    await tapRow(tester, '语言');
    expect(tester.getSize(find.byType(LanguageScreen)).width, 600);
    expect(DesktopNav.settingsPage.value, isNull);
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(find.byType(LanguageScreen), findsNothing);
    expect(selected(tester, '语言'), isFalse);

    tester.view.physicalSize = wide;
    await settle(tester);
    await tapRow(tester, '外观');
    tester.view.physicalSize = narrow;
    await settle(tester);
    expect(find.byType(AppearanceScreen), findsNothing);
    expect(selected(tester, '外观'), isFalse);
    tester.view.physicalSize = wide;
    await settle(tester);
    expect(find.byType(AppearanceScreen), findsOneWidget);
    expect(selected(tester, '外观'), isTrue);

    // 单栏里另开一页，右栏留着的那页关掉
    tester.view.physicalSize = narrow;
    await settle(tester);
    await tapRow(tester, '外观');
    expect(find.byType(AppearanceScreen, skipOffstage: false), findsOneWidget);
    await close(tester);
  });

  testWidgets('键盘：Tab 到行上按回车能打开', (tester) async {
    await show(tester, wide, desktop: true);
    final reached = <String?>[];
    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final at = FocusManager.instance.primaryFocus!.context!
          .findAncestorWidgetOfExactType<SettingsRow>();
      reached.add(at?.title);
      if (at?.title == '语言') break;
    }
    expect(reached, containsAllInOrder(['我的资料', '所有设备', '语言']));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(find.byType(LanguageScreen), findsOneWidget);
    await close(tester);
  });

  test('扫迁移码的提示：写明只适用于旧版手机', () {
    expect(zh.t('migration_import_scan_hint'), contains('1.9'));
    expect(zh.t('md_pair_qr_hint'), contains('设置 → ${zh.t('md_list_title')}'));
  });
}

class _Patch implements PatchReader {
  _Patch(this.number);
  final int? number;
  @override
  bool get isAvailable => true;
  @override
  Future<Patch?> readCurrentPatch() async =>
      number == null ? null : Patch(number: number!);
  @override
  Future<Patch?> readNextPatch() => readCurrentPatch();
}
