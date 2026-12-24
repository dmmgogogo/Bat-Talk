// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:bat_talk/ui/screens/echo/echo_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> open(WidgetTester tester, {bool still = false}) async {
    await tester.pumpWidget(MediaQuery(
      data: MediaQueryData(disableAnimations: still),
      child: MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(EchoScreen.route()),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pump();
  }

  double authorOpacity(WidgetTester tester) => tester
      .widget<Opacity>(find
          .ancestor(
              of: find.text(EchoScreen.author), matching: find.byType(Opacity))
          .first)
      .opacity;

  testWidgets('先有回声，静下来以后才出现署名，点一下离开', (tester) async {
    await open(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(authorOpacity(tester), 0);
    await tester.pumpAndSettle();
    expect(authorOpacity(tester), 1);
    expect(find.text(EchoScreen.handle), findsOneWidget);
    expect(EchoScreen.handle, startsWith('X @'));
    await tester.tap(find.byType(EchoScreen));
    await tester.pumpAndSettle();
    expect(find.byType(EchoScreen), findsNothing);
  });

  testWidgets('减少动态效果时直接显示结尾；动画中途离开不报错', (tester) async {
    await open(tester, still: true);
    await tester.pump(const Duration(milliseconds: 600));
    expect(authorOpacity(tester), 1);
    await tester.tap(find.byType(EchoScreen));
    await tester.pumpAndSettle();

    await open(tester);
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byType(EchoScreen));
    await tester.pumpAndSettle();
    expect(find.byType(EchoScreen), findsNothing);
  });
}
