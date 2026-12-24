// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 在几种手机尺寸下，有没有键盘，对话框的每个按钮都整个在安全区内、点得到。
/// 对话框要已经打开。[keyboard] 为 false 时不试弹出键盘。
Future<void> expectDialogButtonsReachable(WidgetTester tester,
    {bool keyboard = true}) async {
  final buttons = find.byType(TgDialogButton);
  expect(buttons, findsWidgets);
  for (final (size, top, bottom) in [
    (const Size(390, 844), 59.0, 34.0),
    (const Size(375, 667), 20.0, 0.0),
  ]) {
    for (final inset in [0.0, if (keyboard) 291.0]) {
      tester.view.physicalSize = size;
      tester.view.viewPadding = FakeViewPadding(top: top, bottom: bottom);
      tester.view.padding =
          FakeViewPadding(top: top, bottom: inset > 0 ? 0 : bottom);
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final reason = '$size 键盘 $inset';
      expect(tester.takeException(), isNull, reason: reason);
      expect(buttons.hitTestable(), findsNWidgets(buttons.evaluate().length),
          reason: reason);
      for (final e in buttons.evaluate()) {
        final box = e.renderObject! as RenderBox;
        final rect = box.localToGlobal(Offset.zero) & box.size;
        expect(rect.top, greaterThanOrEqualTo(top), reason: reason);
        expect(rect.bottom,
            lessThanOrEqualTo(size.height - (inset > 0 ? inset : bottom)),
            reason: reason);
      }
    }
  }
}
