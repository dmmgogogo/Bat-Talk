// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 聊天列表上的新版本提醒：位置、点击、关闭、编辑状态、搜索框、红点，手机和电脑。
// UPDATE_SHOTS=<目录> UPDATE_FONTS=<目录> 时出图。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/update/release_manifest.dart';
import 'package:bat_talk/services/update/update_coordinator.dart';
import 'package:bat_talk/services/update_service.dart';
import 'package:bat_talk/ui/desktop/desktop_tab_bar.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_metrics.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_bottom_nav.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_search_field.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/ui/widgets/update_banner.dart';
import 'package:bat_talk/ui/widgets/upgrade_dialog.dart';
import 'package:bat_talk/ui/widgets/bat_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'chat_home_test_helpers.dart';
import 'dialog_test_helpers.dart';

UpdateStatus _newer(
        [int build = 20, bool force = false, List<String>? notes]) =>
    UpdateStatus(
      force: force,
      latest: ReleaseInfo(
        platform: ReleasePlatform.android,
        version: '1.10.${build - 20}+$build',
        buildNumber: build,
        notes: {
          'zh': notes ?? const ['聊天列表支持多选', '修复回到前台时收不到来电'],
        },
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final coordinator = UpdateCoordinator.instance;
  final shot = GlobalKey();
  final net = NetworkRecorder();
  final banner = find.byType(UpdateBanner);
  final firstRow = find.byType(ChatListRow).first;
  late HomeData data;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('update_banner')).path);
    await initializeDateFormatting('zh_CN');
  });
  setUp(() async {
    HttpOverrides.global = net;
    await seedHome();
    data = HomeData();
  });
  tearDown(() async {
    coordinator.debugReset();
    DesktopLayout.debugOverride = null;
    MessageCacheService.debugAccount = null;
    await Hive.close();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> found(WidgetTester tester, UpdateStatus status) async {
    coordinator.runCheck = (_) async => status;
    await coordinator.checkOnLaunch();
    await settle(tester);
  }

  Future<void> show(WidgetTester tester,
      {bool mac = false, ThemeData? theme, double scale = 1}) async {
    DesktopLayout.debugOverride = mac;
    tester.view.physicalSize = mac ? const Size(1298, 779) : const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(ProviderScope(
      overrides: homeOverrides(data),
      child: RepaintBoundary(
        key: shot,
        child: MaterialApp(
            navigatorKey: navigatorKey,
            debugShowCheckedModeBanner: false,
            theme: theme ?? AppSkin.classicBlueTheme(),
            home: const HomeScreen()),
      ),
    ));
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  }

  testWidgets('手机：在顶栏下面、第一行之前；点它和「更新」都打开弹窗；点叉只关提醒，红点留着',
      (tester) async {
    await show(tester);
    bool dot() => tester
        .widget<SonarBottomNav>(find.byType(SonarBottomNav))
        .items
        .last
        .dot;
    expect(banner, findsNothing);
    expect(dot(), isFalse);
    final top = tester.getTopLeft(firstRow).dy;

    await found(tester, _newer());
    expect(find.text('新版本 1.10.0 可用'), findsOneWidget);
    expect(dot(), isTrue);
    expect(find.byType(UpgradeDialog), findsNothing);
    expect(tester.getTopLeft(banner).dy, top);
    expect(tester.getTopLeft(firstRow).dy, top + UpdateBanner.extent);

    for (final target in ['新版本 1.10.0 可用', '更新']) {
      await tester.tap(find.text(target));
      await settle(tester);
      expect(find.byType(UpgradeDialog), findsOneWidget);
      await tester.tap(find.text('以后再说'));
      await settle(tester);
      expect(banner, findsOneWidget);
    }

    await tester.tap(find.byTooltip('关闭提醒'));
    await settle(tester);
    expect(find.byType(UpgradeDialog), findsNothing);
    expect(banner, findsNothing);
    expect(dot(), isTrue);
    expect(tester.getTopLeft(firstRow).dy, top);
    await found(tester, _newer());
    expect(banner, findsNothing);
    await found(tester, _newer(21));
    expect(find.text('新版本 1.10.1 可用'), findsOneWidget);
    await found(tester, const UpdateStatus());
    expect(dot(), isFalse);
    await close(tester);
  });

  testWidgets('跟着列表滚动；下拉照常露出搜索框；编辑时隐藏，退出后回到原位', (tester) async {
    await show(tester);
    await found(tester, _newer());
    final bannerTop = tester.getTopLeft(banner).dy;
    final rowTop = tester.getTopLeft(firstRow).dy;

    await tester.tap(find.widgetWithText(TgButton, '编辑'));
    await settle(tester);
    expect(banner, findsNothing);
    expect(tester.getTopLeft(firstRow).dy, bannerTop);
    await tester.tap(find.widgetWithText(TgButton, '完成'));
    await settle(tester);
    expect(tester.getTopLeft(banner).dy, bannerTop);
    expect(tester.getTopLeft(firstRow).dy, rowTop);

    await tester.drag(firstRow, const Offset(0, 80));
    await settle(tester);
    expect(find.byType(SonarSearchField).hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(banner).dy, bannerTop + Tg.field + Tg.searchBottom);
    await close(tester);
  });

  testWidgets('强制升级不显示提醒', (tester) async {
    await show(tester);
    await found(tester, _newer(20, true));
    expect(banner, findsNothing);
    await close(tester);
  });

  testWidgets('电脑：在标签条上方，只在聊天页；点叉关掉', (tester) async {
    await show(tester, mac: true);
    await found(tester, _newer());
    int dot() => tester
        .widget<DesktopTabBar>(find.byType(DesktopTabBar))
        .items
        .last
        .badge;
    expect(dot(), 1);
    expect(tester.getBottomLeft(banner).dy,
        tester.getTopLeft(find.byType(DesktopTabBar)).dy);
    await tester.tap(find.byIcon(Icons.call));
    await settle(tester);
    expect(banner, findsNothing);
    await tester.tap(find.byIcon(BatIcons.chats));
    await settle(tester);
    await tester.tap(find.text('更新'));
    await settle(tester);
    expect(find.byType(UpgradeDialog), findsOneWidget);
    await tester.tap(find.text('以后再说'));
    await settle(tester);
    await tester.tap(find.byTooltip('关闭提醒'));
    await settle(tester);
    expect(banner, findsNothing);
    expect(dot(), 1);
    await close(tester);
  });

  testWidgets('更新说明很长：安全区内按钮都点得到', (tester) async {
    await show(tester);
    await found(tester,
        _newer(20, false, [for (var i = 1; i <= 40; i++) '第 $i 条说明']));
    await tester.tap(find.text('更新'));
    await settle(tester);
    expect(find.byType(UpgradeDialog), findsOneWidget);
    expect(find.textContaining('第 40 条'), findsOneWidget);
    await expectDialogButtonsReachable(tester, keyboard: false);
    await close(tester);
  });

  testWidgets('大字号、夜间不溢出', (tester) async {
    for (final mac in [false, true]) {
      await show(tester,
          mac: mac, theme: AppSkin.classicNightTheme(), scale: 2);
      await found(tester, _newer());
      expect(banner, findsOneWidget);
      expect(tester.takeException(), isNull);
      await close(tester);
      coordinator.debugReset();
    }
  });

  final shots = Platform.environment['UPDATE_SHOTS'];
  final fonts = Platform.environment['UPDATE_FONTS'];
  testWidgets('截图', (tester) async {
    await tester.runAsync(() async {
      Future<void> font(String family, List<String> files) async {
        final loader = FontLoader(family);
        for (final f in files) {
          loader.addFont(
              File(f).readAsBytes().then((b) => ByteData.sublistView(b)));
        }
        await loader.load();
      }

      for (final f in ['SF', 'PF']) {
        await font(f, [for (final w in [400, 500, 600]) '$fonts/$f$w.ttf']);
      }
      await font('MaterialIcons', [
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf'
      ]);
    });
    debugDisableShadows = false;
    Future<void> shoot(String name) => tester.runAsync(() async {
          final image = await (shot.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage(pixelRatio: 2);
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$shots/$name.png')
              .writeAsBytes(png!.buffer.asUint8List());
        });
    for (final mac in [false, true]) {
      for (final (skin, base) in [
        ('蓝', AppSkin.classicBlueTheme()),
        ('夜', AppSkin.classicNightTheme()),
      ]) {
        debugDefaultTargetPlatformOverride =
            mac ? TargetPlatform.macOS : null;
        final name = '${mac ? '电脑' : '手机'}-$skin';
        await show(tester,
            mac: mac,
            theme: base.copyWith(
                textTheme: base.textTheme
                    .apply(fontFamily: 'SF', fontFamilyFallback: ['PF']),
                primaryTextTheme: base.primaryTextTheme
                    .apply(fontFamily: 'SF', fontFamilyFallback: ['PF'])));
        await found(tester, _newer());
        await shoot(name);
        await tester.tap(find.text('更新'));
        await settle(tester);
        await shoot('$name-弹窗');
        await close(tester);
        coordinator.debugReset();
        debugDefaultTargetPlatformOverride = null;
      }
    }
    debugDisableShadows = true;
  }, skip: shots == null || fonts == null);
}
