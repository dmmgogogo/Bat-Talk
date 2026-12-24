// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/desktop_bridge.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:bat_talk/services/update/update_coordinator.dart';
import 'package:bat_talk/services/update_service.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/screens/auth/migration_prompt_screen.dart';
import 'package:bat_talk/ui/screens/local_store_error_screen.dart';
import 'package:bat_talk/ui/screens/unfinished_logout_screen.dart';
import 'package:bat_talk/ui/widgets/upgrade_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

/// 打开 box 是真实的文件读写，轮询到启动流程走完、显示登录页为止。
///
/// 不能只等 SecureChatApp 出现：那时启动页还在等升级检查，等到之后要读
/// userBox。用例先结束并关掉 Hive，它就会报 Box not found。
Future<void> waitForLogin(WidgetTester tester) =>
    waitForScreen(tester, find.byType(LoginScreen));

Future<void> waitForScreen(WidgetTester tester, Finder screen) async {
  // 测试字体每个字都是方块，登录页的英文按原字号会排不下
  tester.platformDispatcher.textScaleFactorTestValue = 0.5;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  for (var i = 0; i < 1500; i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
    if (screen.evaluate().isNotEmpty) return;
  }
}

void main() {
  setUp(() => UpdateCoordinator.instance.runCheck =
      (_) async => const UpdateStatus()); // 不联网
  tearDown(UpdateCoordinator.instance.debugReset);

  testWidgets('桌面分支在后续任务填写之前也能启动', (tester) async {
    final dir = (await tester
        .runAsync(() => Directory.systemTemp.createTemp('launch_desktop')))!;
    Hive.init(dir.path);
    DesktopLayout.debugOverride = true;
    addTearDown(() async {
      DesktopLayout.debugOverride = null;
      await Hive.close();
      await dir.delete(recursive: true);
    });
    await tester.runAsync(launchApp);
    await waitForLogin(tester);
    expect(find.byType(SecureChatApp), findsOneWidget);
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
    UpdateCoordinator.instance.debugReset(); // 停掉定时检查
  });

  testWidgets('取不到主钥：显示错误页，不打开任何 box；重试成功后进入应用', (tester) async {
    final dir = (await tester
        .runAsync(() => Directory.systemTemp.createTemp('launch_app')))!;
    Hive.init(dir.path);
    addTearDown(() async {
      LocalStore.debugInit = null;
      await Hive.close();
      await dir.delete(recursive: true);
    });
    var calls = 0;
    var ready = false;
    LocalStore.debugInit = () async {
      calls++;
      if (!ready) throw const LocalStoreUnavailable('test');
    };

    await tester.runAsync(launchApp);
    await tester.pumpAndSettle();
    expect(find.byType(LocalStoreErrorScreen), findsOneWidget);
    expect(find.byType(SecureChatApp), findsNothing);
    expect(Hive.isBoxOpen(AppConfig.settingsBox), isFalse);
    expect(dir.listSync(), isEmpty);

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('Still cannot be read. Make sure your Mac is unlocked, then try again.'),
        findsOneWidget);
    expect(dir.listSync(), isEmpty);

    ready = true;
    // 在 runAsync 里点，后续的文件读写才不会落进假时钟
    await tester.runAsync(() => tester.tap(find.byType(FilledButton)));
    await waitForLogin(tester);
    expect(find.byType(SecureChatApp), findsOneWidget);
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byType(LocalStoreErrorScreen), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
    UpdateCoordinator.instance.debugReset(); // 停掉定时检查
  });

  testWidgets('清除本机数据：确认后才清除，清除失败时不重试', (tester) async {
    var wipes = 0;
    var retries = 0;
    var wipeFails = true;
    await tester.pumpWidget(LocalStoreErrorScreen(
      keyLost: true,
      onRetry: () async => retries++,
      onWipe: () async {
        wipes++;
        if (wipeFails) throw Exception('test');
      },
    ));
    Future<void> wipe(String button) async {
      await tester.tap(find.text('Erase Local Data and Sign In Again'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();
    }

    await wipe('Cancel');
    expect((wipes, retries), (0, 0));
    await wipe('Erase');
    expect((wipes, retries), (1, 0));
    expect(find.textContaining('not fully erased'), findsOneWidget);
    wipeFails = false;
    await wipe('Erase');
    expect((wipes, retries), (2, 1));
  });

  testWidgets('读取出错不给「清除」；重试后确定主钥没了才给', (tester) async {
    const wipe = 'Erase Local Data and Sign In Again';
    Object error = const LocalStoreUnavailable('锁定');
    await tester.pumpWidget(LocalStoreErrorScreen(
        onRetry: () async => throw error, onWipe: () async {}));
    expect(find.text(wipe), findsNothing);
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text(wipe), findsNothing);
    error = const LocalStoreUnavailable('没有', keyLost: true);
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text(wipe), findsOneWidget);
    error = const LocalStoreUnavailable('又锁定了');
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(find.text(wipe), findsNothing);
  });

  testWidgets('上次登出没清完：启动先问，选保留后进入应用，不再问', (tester) async {
    final dir = (await tester
        .runAsync(() => Directory.systemTemp.createTemp('unfinished')))!;
    Hive.init(dir.path);
    DesktopLayout.debugOverride = true;
    addTearDown(() async {
      DesktopLayout.debugOverride = null;
      await Hive.close();
      LocalStore.debugReset();
      await dir.delete(recursive: true);
    });
    await tester.runAsync(() async {
      LocalStore.debugReset();
      await LocalStore.init();
      await (await LocalStore.openBox(AppConfig.settingsBox))
          .put('account_wipe_pending', ['prod_u42_']);
      await (await LocalStore.openBox(AppConfig.userBox))
          .putAll({'token': 't', 'user_id': 42});
      await launchApp();
    });
    await tester.pumpAndSettle();
    expect(find.byType(UnfinishedLogoutScreen), findsOneWidget);
    expect(find.byType(SecureChatApp), findsNothing);
    await tester.runAsync(() => tester.tap(find.text('Keep and Continue')));
    await waitForScreen(tester, find.byType(MigrationPromptScreen));
    expect(find.byType(SecureChatApp), findsOneWidget);
    expect(LocalContentCleaner.unfinishedLogout, isFalse);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
    UpdateCoordinator.instance.debugReset(); // 停掉定时检查
  });

  testWidgets('启动途中登录失效，启动页被登录页换掉：强制升级照样弹出，菜单「检查更新…」可用',
      (tester) async {
    final dir = (await tester
        .runAsync(() => Directory.systemTemp.createTemp('launch_expired')))!;
    Hive.init(dir.path);
    DesktopLayout.debugOverride = true;
    addTearDown(() async {
      DesktopLayout.debugOverride = null;
      await Hive.close();
      await dir.delete(recursive: true);
    });
    var checks = 0;
    final replaced = Completer<void>();
    var status = const UpdateStatus(
        force: true,
        latest: ReleaseInfo(
            platform: ReleasePlatform.android,
            version: '1.10.0+99',
            buildNumber: 99));
    UpdateCoordinator.instance.runCheck = (_) async {
      if (checks++ == 0) await replaced.future;
      return status;
    };
    // 先画一帧：启动页的动画从上一帧的时间算起，那可能还是上一个用例的
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(launchApp);
    await waitForScreen(tester, find.byType(AuthCheck));
    expect(find.byType(AuthCheck), findsOneWidget);
    unawaited(navigatorKey.currentState!
        .pushNamedAndRemoveUntil('/login', (_) => false));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(AuthCheck), findsNothing);
    replaced.complete();
    await waitForScreen(tester, find.byType(UpgradeDialog));
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byType(AuthCheck), findsNothing);
    expect(find.byType(UpgradeDialog), findsOneWidget);
    expect(find.text('Later'), findsNothing);

    status = const UpdateStatus();
    DesktopBridge.dispatchMenuCommand(DesktopBridge.checkUpdates);
    await tester.pump();
    expect(checks, 2);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
    UpdateCoordinator.instance.debugReset(); // 停掉定时检查
  });

  testWidgets('升级弹窗：没有新版不弹；强制时没有「稍后」，点外面也关不掉', (tester) async {
    final dir = (await tester
        .runAsync(() => Directory.systemTemp.createTemp('upgrade')))!;
    Hive.init(dir.path);
    await tester.runAsync(() => Hive.openBox(AppConfig.settingsBox));
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    UpdateCoordinator.instance.debugReset();
    addTearDown(UpdateCoordinator.instance.debugReset);

    UpdateCoordinator.instance.promptIfNeeded(context, const UpdateStatus());
    await tester.pumpAndSettle();
    expect(find.byType(UpgradeDialog), findsNothing);

    UpdateCoordinator.instance.debugReset();
    UpdateCoordinator.instance.promptIfNeeded(
        context,
        const UpdateStatus(
            force: true,
            latest: ReleaseInfo(
                platform: ReleasePlatform.android,
                version: '1.10.0+20',
                buildNumber: 20)));
    await tester.pumpAndSettle();
    expect(find.text('Bat Talk 1.10.0'), findsOneWidget);
    expect(find.text('Please update to continue using the app.'), findsOneWidget);
    expect(find.text('Later'), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(UpgradeDialog), findsOneWidget);
  });

  test('main.dart 不直接打开 box', () {
    expect(File('lib/main.dart').readAsStringSync(),
        isNot(contains('Hive.openBox(')));
  });
}
