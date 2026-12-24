// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 启动动效：标志四周没有方框，也不会挡住后面扩散的圆环。
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:bat_talk/main.dart' show BootSplashScreen;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('标志四周只有纯黑和圆环，没有方框', (tester) async {
    const size = 390.0;
    tester.view.physicalSize = const Size.square(size);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    await tester.pumpWidget(MaterialApp(
        home: RepaintBoundary(key: key, child: const BootSplashScreen())));
    await tester.runAsync(() => precacheImage(
        const AssetImage('assets/icon/app_icon.png'),
        tester.element(find.byType(Image))));
    final out = Platform.environment['SPLASH_OUT'];

    var at = 0;
    for (final ms in [0, 60, 100, 200, 400, 300, 340]) {
      at += ms;
      await tester.pump(Duration(milliseconds: ms));
      final bytes = (await tester.runAsync(() async {
        final image = await (key.currentContext!.findRenderObject()!
                as RenderRepaintBoundary)
            .toImage();
        if (out != null) {
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$out/${tester.binding.clock.now().millisecondsSinceEpoch}.png')
              .writeAsBytes(png!.buffer.asUint8List());
        }
        return image.toByteData();
      }))!;
      int light(double x, double y) {
        final i = ((y.round() * size + x.round()) * 4).toInt();
        return [0, 1, 2].map((k) => bytes.getUint8(i + k)).reduce(
            (a, b) => a > b ? a : b);
      }

      const c = size / 2;
      final ring = tester
              .getRect(find.byWidgetPredicate((w) =>
                  w is Container &&
                  (w.decoration as BoxDecoration?)?.shape == BoxShape.circle))
              .width /
          2;
      // 蝙蝠和圆环以外全黑
      for (var y = 0.0; y < size; y++) {
        for (var x = 0.0; x < size; x++) {
          final dx = x - c, dy = y - c;
          if (dx.abs() < 56 && dy.abs() < 24) continue;
          if ((math.sqrt(dx * dx + dy * dy) - ring).abs() < 4) continue;
          if (light(x, y) > 2) fail('第 $at 毫秒 ($x, $y) 有亮度 ${light(x, y)}');
        }
      }
      // 圆环完整，没有被标志的黑底挡掉
      if (at > 1000) continue; // 后面淡到看不清
      for (var deg = 0; deg < 360; deg += 5) {
        final cos = math.cos(deg * math.pi / 180);
        final sin = math.sin(deg * math.pi / 180);
        final seen = [
          for (var r = ring - 4; r <= ring + 4; r += 0.25)
            // 斜着走会从两个像素中间穿过，旁边那个也算
            for (final side in [0, 1])
              light(c + r * cos + side, c + r * sin)
        ].reduce(math.max);
        expect(seen, greaterThan(5), reason: '第 $at 毫秒 $deg 度处圆环缺一段');
      }
    }
    await tester.pumpWidget(const SizedBox());
  });
}
