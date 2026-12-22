import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('login_row');
    Hive.init(dir.path);
    await Hive.openBox(AppConfig.settingsBox);
    await Hive.openBox(AppConfig.userBox);
    await Hive.openBox(AppConfig.keysBox);
  });
  tearDown(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  testWidgets('手机号有 0000 0000 占位，区号居中，两个框一样高', (tester) async {
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        theme: AppSkin.classicBlueTheme(),
        home: const LoginScreen(),
      ),
    ));
    await tester.pump();
    // 测试字体是等宽方块，比真实字体宽，「还没有账号」那行会溢出，与这里无关
    tester.takeException();

    expect(find.text('0000 0000'), findsOneWidget);
    final code = find.textContaining(RegExp(r'^\+\d+$')).first;
    final codeRect = tester.getRect(
        find.ancestor(of: code, matching: find.byType(InkWell)).first);
    expect(tester.getCenter(code).dx, closeTo(codeRect.center.dx, 0.5));

    final phone = find.byType(TextField).first;
    // InputDecorator 会被外层撑到 52，要量真正画出来的边框
    final border = tester.getSize(find.descendant(
        of: phone,
        matching: find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_BorderContainer')));
    final codeBox = tester.getSize(
        find.ancestor(of: code, matching: find.byType(InkWell)).first);
    expect(border.height, closeTo(codeBox.height, 1));

    await tester.pump(const Duration(seconds: 5)); // AuthService 的启动计时器
  });
}
