// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 电脑上列表的菜单从点的地方弹出，不跑到窗口中间。
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'list_edges_test.dart'
    show
        closeListBoxes,
        listOverrides,
        openListBoxes,
        prepareLists,
        settleLists;

void main() {
  setUpAll(prepareLists);
  setUp(openListBoxes);
  tearDown(closeListBoxes);

  testWidgets('右键、按住：聊天、联系人、通话的菜单都贴着点的位置', (tester) async {
    DesktopLayout.debugOverride = true;
    tester.view.physicalSize = const Size(1100, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
        overrides: listOverrides(),
        child: MaterialApp(
            theme: AppSkin.classicBlueTheme(), home: const HomeScreen())));
    await settleLists(tester);

    // 菜单左上角在 [at]，看完点空白处关掉
    Future<void> expectMenuAt(Offset at, String item, String reason) async {
      await settleLists(tester);
      final card = find
          .ancestor(
              of: find.widgetWithText(ListTile, item),
              matching: find.byWidgetPredicate(
                  (w) => w is Material && w.elevation == 8))
          .first;
      final corner = tester.getTopLeft(card);
      expect(corner.dx, moreOrLessEquals(at.dx, epsilon: 1), reason: reason);
      expect(corner.dy, moreOrLessEquals(at.dy, epsilon: 1), reason: reason);
      await tester.tapAt(const Offset(1090, 790));
      await settleLists(tester);
      expect(find.widgetWithText(ListTile, item), findsNothing,
          reason: reason);
    }

    Future<void> rowMenus(Finder row, String item, String page) async {
      final at = tester.getCenter(row);
      await tester.tapAt(at, buttons: kSecondaryButton);
      await expectMenuAt(at, item, '$page 右键');
      await tester.longPressAt(at);
      await expectMenuAt(at, item, '$page 按住');
    }

    Finder tab(String s) =>
        find.byWidgetPredicate((w) => w is Tooltip && w.message == s);
    Future<void> open(String s) async {
      final byTip = tab(s);
      await tester
          .tap(byTip.evaluate().isEmpty ? find.bySemanticsLabel(s) : byTip);
      await settleLists(tester);
    }

    await rowMenus(find.text('小红').hitTestable().first, '归档', '聊天');

    await open('通话');
    await rowMenus(find.text('小红').hitTestable().first, '打开聊天', '通话');

    await open('联系人');
    await rowMenus(find.text('小红').hitTestable().first, '删除好友', '联系人');
    expect(find.byIcon(Icons.more_horiz), findsNothing, reason: '电脑上用右键，不放「…」');

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  });
}
