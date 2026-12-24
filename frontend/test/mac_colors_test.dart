// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 电脑版的颜色参照 Telegram Mac 版；手机不变。
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_composer.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_mac_metrics.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => DesktopLayout.debugOverride = null);

  test('经典蓝：电脑的主色和选中行更柔和，手机还是原来的蓝', () {
    DesktopLayout.debugOverride = false;
    expect(AppSkin.classicBlueTheme().colorScheme.primary,
        const Color(0xFF0088FF));
    final night = AppSkin.classicNightTheme().colorScheme.primary;
    DesktopLayout.debugOverride = true;
    final light = AppSkin.classicBlueTheme();
    expect(light.colorScheme.primary, const Color(0xFF2481CC));
    expect(TgMac.selectedRow(light), const Color(0xFF4C90C7));
    final dark = AppSkin.classicNightTheme();
    expect(dark.colorScheme.primary, night, reason: '夜间不变');
    expect(TgMac.selectedRow(dark), night);
  });

  // 背景取 Telegram 截图里胶囊旁边的颜色，它的胶囊是 #E9F6DB
  Future<Color> glass(WidgetTester tester, {required bool desktop}) async {
    DesktopLayout.debugOverride = desktop;
    tester.view.physicalSize = const Size(300, 200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    await tester.pumpWidget(MaterialApp(
        theme: AppSkin.classicBlueTheme(),
        home: RepaintBoundary(
            key: key,
            child: const ColoredBox(
                color: Color(0xFFA7C48D),
                child: Center(
                    child: GlassSurface(
                        child: SizedBox(width: 200, height: 44)))))));
    await tester.pumpAndSettle();
    final data = await tester.runAsync(() async =>
        (await (key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary)
                .toImage())
            .toByteData());
    int at(int k) => data!.getUint8((100 * 300 + 150) * 4 + k);
    return Color.fromARGB(255, at(0), at(1), at(2));
  }

  testWidgets('电脑的玻璃胶囊透出背景的颜色，手机不变', (tester) async {
    final mac = await glass(tester, desktop: true);
    for (final (got, want) in [(mac.r, 0xE9), (mac.g, 0xF6), (mac.b, 0xDB)]) {
      expect(got * 255, closeTo(want, 6), reason: '$mac');
    }
    final phone = await glass(tester, desktop: false);
    expect(phone.r * 255, closeTo(0xED, 2), reason: '$phone');
    expect((phone.g - phone.b) * 255, lessThan(13), reason: '手机还是偏白');
  });
}
