// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/services/update/android_apk_installer.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:bat_talk/services/update/update_coordinator.dart';
import 'package:bat_talk/services/update_service.dart';
import 'package:bat_talk/services/desktop_bridge.dart';
import 'package:bat_talk/ui/route_stack.dart';
import 'package:bat_talk/ui/widgets/update_tile.dart';
import 'package:bat_talk/ui/widgets/upgrade_dialog.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

UpdateStatus _newer([int build = 20, bool force = false]) => UpdateStatus(
      force: force,
      storeUrl: 'https://chat.example.com/',
      latest: ReleaseInfo(
        platform: ReleasePlatform.android,
        version: '1.10.0+$build',
        buildNumber: build,
        file: 'BatTalk-1.10.0-$build.apk',
        size: 2000000,
        sha256: 'ab' * 32,
        notes: const {
          'en': ['Faster startup'],
        },
      ),
    );

final _forced = _newer(20, true);

/// 清单取不到，服务器说本机版本过低。
const _unverified = UpdateStatus(
    belowMinimum: true,
    checkFailed: true,
    storeUrl: 'https://chat.example.com/');

class _FakeInstaller implements AndroidApkInstaller {
  final result = Completer<ApkInstallResult>();
  void Function(double progress)? onProgress;
  CancelToken? cancelToken;
  int starts = 0;

  @override
  Future<ApkInstallResult> downloadAndInstall(ReleaseInfo release,
      {void Function(double progress)? onProgress, CancelToken? cancelToken}) {
    starts++;
    this.onProgress = onProgress;
    this.cancelToken = cancelToken;
    return result.future;
  }
}

void main() {
  final coordinator = UpdateCoordinator.instance;
  final launched = <String>[];
  var checks = 0;
  var next = const UpdateStatus();

  Future<void> start(WidgetTester tester,
      {Widget home = const Scaffold()}) async {
    // 放在内存里：假时钟下写文件不会完成
    await Hive.openBox(AppConfig.settingsBox, bytes: Uint8List(0));
    launched.clear();
    checks = 0;
    next = const UpdateStatus();
    coordinator.runCheck = (_) async {
      checks++;
      return next;
    };
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'), (call) async {
      launched.add((call.arguments as Map)['url'] as String);
      return true;
    });
    addTearDown(() async {
      coordinator.debugReset();
      UpgradeDialog.installer = const AndroidApkInstaller();
      await Hive.close();
    });
    await tester.pumpWidget(MaterialApp(
        navigatorKey: navigatorKey,
        navigatorObservers: [appRouteStack],
        home: home,
        routes: {'/login': (_) => const Scaffold(body: Text('登录页'))}));
  }

  Future<void> prompt(WidgetTester tester, UpdateStatus status) async {
    next = status;
    await coordinator.checkOnLaunch();
    unawaited(coordinator.promptIfNeeded(navigatorKey.currentContext!, status));
    await tester.pumpAndSettle();
  }

  /// 查一次并打开弹窗，相当于点了提醒。
  Future<void> open(WidgetTester tester, UpdateStatus status) async {
    next = status;
    await coordinator.checkOnLaunch();
    coordinator.openDialog(navigatorKey.currentContext!);
    await tester.pumpAndSettle();
  }

  final dialog = find.byType(UpgradeDialog);

  testWidgets('可选升级不弹窗，只出提醒；关掉后这个版本不再出现，红点还在，下个版本再出现',
      (tester) async {
    await start(tester);
    await prompt(tester, _newer());
    expect(dialog, findsNothing);
    expect(coordinator.banner.value?.version, '1.10.0+20');
    coordinator.closeBanner();
    expect(coordinator.banner.value, isNull);
    await prompt(tester, _newer());
    expect(coordinator.banner.value, isNull);
    expect(coordinator.status.value!.latest, isNotNull);
    await prompt(tester, _newer(21));
    expect(coordinator.banner.value?.buildNumber, 21);
    expect(dialog, findsNothing);
    // 已经是最新：提醒跟着消失
    await prompt(tester, const UpdateStatus());
    expect(coordinator.banner.value, isNull);
  });

  testWidgets('点提醒打开的弹窗显示版本和说明，重复点不叠第二个', (tester) async {
    await start(tester);
    await open(tester, _newer());
    expect(find.text('Bat Talk 1.10.0'), findsOneWidget);
    expect(find.text('Faster startup'), findsOneWidget);
    await open(tester, _newer(22));
    expect(dialog, findsOneWidget);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(coordinator.banner.value, isNotNull); // 「以后再说」不等于关掉提醒
  });

  testWidgets('离线、清单核对不了：不出提醒也不弹窗，已知的提醒留着', (tester) async {
    await start(tester);
    await prompt(tester, _unverified);
    expect(dialog, findsNothing);
    expect(coordinator.banner.value, isNull);
    await prompt(tester, _newer());
    await prompt(tester, _unverified);
    expect(coordinator.banner.value?.buildNumber, 20);
  });

  testWidgets('通话中查到强制升级不弹，结束后马上弹；弹着时来电可以关，结束后重新弹出',
      (tester) async {
    await start(tester);
    var calling = true;
    coordinator.isInCall = () => calling;
    await prompt(tester, _forced);
    expect(dialog, findsNothing);
    expect(coordinator.banner.value, isNull);
    await coordinator.checkManually(navigatorKey.currentContext!);
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);

    Future<void> change(bool value) async {
      calling = value;
      coordinator.onCallChanged();
      await tester.pumpAndSettle();
    }

    await change(false);
    expect(dialog, findsOneWidget);
    expect(find.text('Later'), findsNothing);
    await change(true);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    await change(false);
    expect(dialog, findsOneWidget);
    expect(find.text('Later'), findsNothing);
  });

  testWidgets('通话中从通知打开的整页，通话结束后不再盖着已经弹出的强制弹窗', (tester) async {
    await start(tester);
    var calling = false;
    coordinator.isInCall = () => calling;
    await prompt(tester, _forced);
    coordinator.start();
    calling = true;
    coordinator.onCallChanged();
    unawaited(navigatorKey.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('聊天页')))));
    await tester.pumpAndSettle();
    expect(dialog.hitTestable(), findsNothing); // 通话中不抢
    calling = false;
    coordinator.onCallChanged();
    await tester.pumpAndSettle();
    expect(dialog.hitTestable(), findsOneWidget);
    coordinator.debugReset();
  });

  testWidgets('强制升级时点通知打开了整页：弹窗回到最上面；可选的不抢', (tester) async {
    await start(tester);
    Future<void> push() async {
      unawaited(navigatorKey.currentState!.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('聊天页')))));
      await tester.pumpAndSettle();
    }

    await prompt(tester, _forced);
    coordinator.start();
    await push();
    expect(find.text('聊天页'), findsOneWidget);
    expect(dialog.hitTestable(), findsOneWidget);
    expect(find.text('Later'), findsNothing);

    await prompt(tester, _newer());
    await push();
    expect(dialog.hitTestable(), findsNothing);
    coordinator.debugReset();
  });

  testWidgets('强制升级：返回键和点外面都关不掉，每次都弹，页面栈被换掉后重新弹出', (tester) async {
    await start(tester);
    await prompt(tester, _forced);
    expect(find.text('Later'), findsNothing);
    final shown = tester.state(dialog);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(tester.state(dialog), same(shown)); // 一直是同一个，没有关掉重弹

    unawaited(navigatorKey.currentState!
        .pushNamedAndRemoveUntil('/login', (_) => false));
    await tester.pumpAndSettle();
    expect(find.text('登录页'), findsOneWidget);
    expect(dialog, findsOneWidget);
  });

  testWidgets('弹窗开着时查到强制升级，原地变成关不掉的；解除后又能关', (tester) async {
    await start(tester);
    await open(tester, _newer());
    final shown = tester.state(dialog);
    await prompt(tester, _forced);
    expect(find.text('Later'), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(tester.state(dialog), same(shown));
    await prompt(tester, _newer());
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
  });

  testWidgets('清单取不到：弹窗不强制、可关闭；立即更新先重查，核对到新版才下载', (tester) async {
    await start(tester);
    final installer = _FakeInstaller();
    UpgradeDialog.installer = installer;
    await open(tester, _unverified);
    const failed =
        'Cannot verify the new version right now. Please try again later.';
    expect(find.text(failed), findsOneWidget);
    final before = checks;
    await tester.tap(find.text('Update Now'));
    await tester.pumpAndSettle();
    expect(checks, before + 1);
    expect(find.text(failed), findsOneWidget);
    expect(installer.cancelToken, isNull);
    await tester.tap(find.text('Download in Browser'));
    await tester.pumpAndSettle();
    expect(launched, ['https://chat.example.com/']);

    next = _newer();
    await tester.tap(find.text('Update Now'));
    await tester.pump();
    await tester.pump();
    expect(installer.cancelToken, isNotNull);
    expect(find.text('Bat Talk 1.10.0'), findsOneWidget);
    installer.result.complete(ApkInstallResult.cancelled);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
  });

  testWidgets('清单取不到，重查后没有新版就显示已是最新', (tester) async {
    await start(tester);
    await open(tester, _unverified);
    next = const UpdateStatus(belowMinimum: true);
    await tester.tap(find.text('Update Now'));
    await tester.pumpAndSettle();
    expect(find.text('You are on the latest version'), findsOneWidget);
    expect(find.text('Update Now'), findsNothing);
    await tester.tap(find.text('Got it'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
  });

  testWidgets('重查时清单和服务器都连不上：不说已是最新，仍可下载、重试、关闭', (tester) async {
    await start(tester);
    await open(tester, _unverified);
    next = const UpdateStatus(
        checkFailed: true, storeUrl: 'https://chat.example.com/');
    await tester.tap(find.text('Update Now'));
    await tester.pumpAndSettle();
    expect(coordinator.status.value, same(next));
    expect(find.textContaining('latest version'), findsNothing);
    expect(
        find.text(
            'Cannot verify the new version right now. Please try again later.'),
        findsOneWidget);
    expect(find.text('Update Now'), findsOneWidget);
    await tester.tap(find.text('Download in Browser'));
    await tester.pumpAndSettle();
    expect(launched, ['https://chat.example.com/']);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
  });

  testWidgets('安卓弹窗写明不要先卸载、签名不一致就停止', (tester) async {
    await start(tester);
    await open(tester, _newer());
    expect(find.textContaining('Do not uninstall'), findsOneWidget);
    expect(find.textContaining('signatures do not match, stop installing'),
        findsOneWidget);
  });

  testWidgets('时机：每 6 小时一次；回到前台超过 1 小时才查；start 可以重复调用', (tester) async {
    await start(tester);
    var time = DateTime(2026, 12, 22);
    coordinator.now = () => time;
    coordinator.onResumed(); // 启动检查之前不查
    expect(checks, 0);
    await coordinator.checkOnLaunch();
    coordinator.start();
    coordinator.start();
    expect(checks, 1);

    time = time.add(const Duration(minutes: 59));
    coordinator.onResumed();
    await tester.pump();
    expect(checks, 1);
    time = time.add(const Duration(minutes: 2));
    next = _newer();
    coordinator.onResumed();
    await tester.pumpAndSettle();
    expect(checks, 2);
    expect(coordinator.banner.value, isNotNull);

    await tester.pump(const Duration(hours: 5, minutes: 59));
    expect(checks, 2);
    await tester.pump(const Duration(minutes: 2));
    expect(checks, 3);
    await tester.pump(const Duration(hours: 6));
    expect(checks, 4);
    coordinator.debugReset();
  });

  testWidgets('启动时没取到清单，进入应用后马上补查；断网不会丢掉已知的新版', (tester) async {
    await start(tester);
    next = const UpdateStatus(checkFailed: true);
    await coordinator.checkOnLaunch();
    next = _newer();
    coordinator.start();
    await tester.pumpAndSettle();
    expect(checks, 2);
    expect(coordinator.banner.value, isNotNull);
    next = const UpdateStatus(checkFailed: true);
    expect((await coordinator.checkOnLaunch()).latest, isNotNull);
    expect(coordinator.status.value!.available, isTrue);
    coordinator.debugReset();
  });

  testWidgets('检查更新行：已是最新、检查失败、有新版带红点且已提示过也弹', (tester) async {
    await start(tester, home: const Scaffold(body: UpdateTile()));
    final dot = find.byKey(const ValueKey('update_dot'));
    await tester.tap(find.byType(UpdateTile));
    await tester.pumpAndSettle();
    expect(find.text('You are on the latest version'), findsOneWidget);
    expect(dot, findsNothing);
    ScaffoldMessenger.of(tester.element(find.byType(UpdateTile)))
        .removeCurrentSnackBar();

    next = const UpdateStatus(checkFailed: true);
    await tester.tap(find.byType(UpdateTile));
    await tester.pumpAndSettle();
    expect(find.textContaining('latest version'), findsNothing);
    expect(find.text('Could not check for updates. Please try again later.'),
        findsOneWidget);

    next = _newer();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byType(UpdateTile));
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);
      expect(find.text('Check for Updates'), findsOneWidget);
      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();
      expect(dot, findsOneWidget);
    }
  });

  testWidgets('安卓下载：显示进度，下载中关不掉弹窗，可取消；校验失败有提示', (tester) async {
    await start(tester);
    var installer = _FakeInstaller();
    UpgradeDialog.installer = installer;
    await open(tester, _newer());
    await tester.tap(find.text('Update Now'));
    await tester.pump();
    installer.onProgress!(0.426);
    await tester.pump();
    expect(find.text('42%'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 1));
    expect(dialog, findsOneWidget);
    await tester.tap(find.text('Cancel Download'));
    expect(installer.cancelToken!.isCancelled, isTrue);
    installer.result.complete(ApkInstallResult.cancelled);
    await tester.pumpAndSettle();
    expect(find.text('Update Now'), findsOneWidget);

    UpgradeDialog.installer = installer = _FakeInstaller();
    await tester.tap(find.text('Update Now'));
    await tester.pump();
    installer.result.complete(ApkInstallResult.verifyFailed);
    await tester.pumpAndSettle();
    expect(find.text('The downloaded package failed verification'),
        findsOneWidget);
    await tester.tap(find.text('Download in Browser'));
    await tester.pumpAndSettle();
    expect(launched, ['https://chat.example.com/']);
  });

  testWidgets('强制升级：弹窗被盖住、页面栈被换掉后重弹，下载不停也不重复，接着显示进度',
      (tester) async {
    await start(tester);
    final installer = _FakeInstaller();
    UpgradeDialog.installer = installer;
    await prompt(tester, _forced);
    coordinator.start();
    await tester.tap(find.text('Update Now'));
    await tester.pump();
    installer.onProgress!(0.3);
    Future<void> frames() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
    }

    final shown = tester.state(dialog);
    unawaited(navigatorKey.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('聊天页')))));
    await frames();
    expect(tester.state(dialog), isNot(same(shown)));
    expect(dialog.hitTestable(), findsOneWidget);
    expect(find.text('30%'), findsOneWidget);
    unawaited(navigatorKey.currentState!
        .pushNamedAndRemoveUntil('/login', (_) => false));
    await frames();
    installer.onProgress!(0.5);
    await tester.pump();
    expect(find.text('50%'), findsOneWidget);
    expect(find.text('Update Now'), findsNothing);
    expect(installer.cancelToken!.isCancelled, isFalse);
    expect(installer.starts, 1);
    installer.result.complete(ApkInstallResult.verifyFailed);
    await tester.pumpAndSettle();
    expect(find.text('The downloaded package failed verification'),
        findsOneWidget);
    coordinator.debugReset();
  });

  testWidgets('强制升级下载中弹窗不在，又不再强制：取消下载', (tester) async {
    await start(tester);
    final installer = _FakeInstaller();
    UpgradeDialog.installer = installer;
    var calling = false;
    coordinator.isInCall = () => calling;
    await prompt(tester, _forced);
    await tester.tap(find.text('Update Now'));
    await tester.pump();
    calling = true;
    unawaited(navigatorKey.currentState!
        .pushNamedAndRemoveUntil('/login', (_) => false));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(dialog, findsNothing);
    expect(installer.cancelToken!.isCancelled, isFalse);
    next = _newer();
    await coordinator.checkOnLaunch();
    expect(installer.cancelToken!.isCancelled, isTrue);
  });

  testWidgets('可选升级：弹窗被移除时取消下载', (tester) async {
    await start(tester);
    final installer = _FakeInstaller();
    UpgradeDialog.installer = installer;
    await open(tester, _newer());
    await tester.tap(find.text('Update Now'));
    await tester.pump();
    unawaited(navigatorKey.currentState!
        .pushNamedAndRemoveUntil('/login', (_) => false));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(dialog, findsNothing);
    expect(installer.cancelToken!.isCancelled, isTrue);
  });

  testWidgets('iOS 打开 TestFlight', (tester) async {
    await start(tester);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await open(
        tester,
        UpdateStatus(
            latest: _newer().latest, storeUrl: AppConfig.testFlightUrl));
    expect(find.text('Download in Browser'), findsNothing);
    await tester.tap(find.text('Update Now'));
    await tester.pumpAndSettle();
    expect(launched, [AppConfig.testFlightUrl]);
    debugDefaultTargetPlatformOverride = null;
  });

  group('Mac', () {
    final bridge = <String>[];
    var accepts = true;

    Future<void> startMac(WidgetTester tester) async {
      await start(tester, home: const Scaffold(body: UpdateTile()));
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      bridge.clear();
      accepts = true;
      DesktopBridge.dispatchUpdatePhase({'phase': 'idle'});
      // 真的通道在假时钟下不会返回
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('secure_chat/push'), (call) async {
        bridge.add(call.arguments == null
            ? call.method
            : '${call.method} ${call.arguments}');
        return accepts;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('secure_chat/push'), null));
    }

    Future<void> phase(WidgetTester tester, String name, [int? percent]) async {
      DesktopBridge.dispatchUpdatePhase({'phase': name, 'percent': percent});
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('不自动弹窗也不碰原生；点更新才开始，显示进度，装好了等用户点', (tester) async {
      await startMac(tester);
      await prompt(tester, _newer());
      expect(dialog, findsNothing);
      expect(bridge, isEmpty);
      await tester.tap(find.byType(UpdateTile));
      await tester.pumpAndSettle();
      expect(dialog, findsOneWidget);
      expect(bridge, isEmpty);
      await tester.tap(find.text('Update Now'));
      await tester.pump();
      expect(bridge, ['startUpdate false']);
      await phase(tester, 'downloading', 42);
      expect(find.text('42%'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5)); // 下载中点外面关不掉
      await tester.pump(const Duration(milliseconds: 300));
      expect(dialog, findsOneWidget);
      await phase(tester, 'extracting');
      expect(find.text('Verifying…'), findsOneWidget);
      expect(find.text('Cancel Download'), findsNothing);
      await phase(tester, 'ready');
      expect(bridge, ['startUpdate false']);
      await tester.tap(find.text('Install and Reopen'));
      await tester.pump();
      expect(bridge, ['startUpdate false', 'installUpdate']);
      expect(launched, isEmpty);
      await phase(tester, 'idle');
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('取消、下载失败可重试或用浏览器；关掉弹窗后失败不带进下一次', (tester) async {
      await startMac(tester);
      await open(tester, _newer());
      await phase(tester, 'downloading', 3);
      await tester.tap(find.text('Cancel Download'));
      expect(bridge, ['cancelUpdate']);
      await phase(tester, 'idle');
      expect(find.text('Update Now'), findsOneWidget);
      await phase(tester, 'failed');
      expect(find.textContaining('Download failed'), findsOneWidget);
      await tester.tap(find.text('Download in Browser'));
      await tester.pump();
      expect(launched, ['https://chat.example.com/']);
      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();
      await open(tester, _newer());
      expect(find.textContaining('Download failed'), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('下载好后点「以后再说」或点外面关掉：放弃安装，还能再更新', (tester) async {
      await startMac(tester);
      for (final close in [
        () => tester.tap(find.text('Later')),
        () => tester.tapAt(const Offset(5, 5)),
      ]) {
        await open(tester, _newer());
        await tester.tap(find.text('Update Now'));
        await phase(tester, 'ready');
        expect(find.textContaining('nothing will be installed'), findsOneWidget);
        await close();
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
        expect(bridge, ['startUpdate false', 'discardUpdate']);
        bridge.clear();
        DesktopBridge.dispatchUpdatePhase({'phase': 'idle'});
      }
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('强制更新：没有「以后再说」；弹窗重弹不取消下载，下载好后不放弃', (tester) async {
      await startMac(tester);
      await prompt(tester, _forced);
      expect(find.text('Later'), findsNothing);
      await tester.tap(find.text('Update Now'));
      await phase(tester, 'downloading', 42);
      Future<void> replace() async {
        unawaited(navigatorKey.currentState!
            .pushNamedAndRemoveUntil('/login', (_) => false));
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 200));
        }
      }

      await replace();
      expect(find.text('42%'), findsOneWidget);
      await phase(tester, 'ready');
      await replace();
      expect(find.text('Later'), findsNothing);
      expect(find.textContaining('also be installed when you quit'),
          findsOneWidget);
      await tester.tap(find.text('Install and Reopen'));
      await tester.pump();
      expect(bridge, ['startUpdate true', 'installUpdate']);
      await phase(tester, 'idle');
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('没有配置更新地址：打开下载页', (tester) async {
      await startMac(tester);
      accepts = false;
      await open(tester, _newer());
      await tester.tap(find.text('Update Now'));
      await tester.pumpAndSettle();
      expect(launched, ['https://chat.example.com/']);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('应用菜单「检查更新…」走同一套：没有新版提示已是最新，有就弹窗', (tester) async {
      await startMac(tester);
      coordinator.start();
      Future<void> menu() async {
        DesktopBridge.dispatchMenuCommand(DesktopBridge.checkUpdates);
        await tester.pumpAndSettle();
      }

      await menu();
      expect(find.text('You are on the latest version'), findsOneWidget);
      next = _newer();
      await menu();
      expect(dialog, findsOneWidget);
      expect(bridge, isEmpty);
      coordinator.debugReset();
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
