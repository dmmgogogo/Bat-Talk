// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/settings/settings_dialogs.dart';
import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:bat_talk/ui/widgets/toast.dart';
import 'package:bat_talk/utils/dialogs.dart' 
    hide ToastAction, ToastKind, ToastPriority, showToastOn;
import 'package:flutter/cupertino.dart' show CupertinoTextField;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'dialog_test_helpers.dart';

const _long = '发送失败: 网络连接不稳定，请检查网络后重试。这条提示故意写得很长，用来看换行和最宽的宽度';

/// 直接构造系统对话框、提示条的地方，注释不算。
List<String> _raw(String source) => [
      for (final line in source.split('\n'))
        if (!line.trimLeft().startsWith('//'))
          for (final m in RegExp(
                  r'\b(AlertDialog|CupertinoAlertDialog|SimpleDialog|SnackBar|SnackBarAction)\(')
              .allMatches(line))
            m[1]!,
    ];

void main() {
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('toast_test');
    Hive.init(dir.path);
    await Hive.openBox(AppConfig.settingsBox);
  });
  setUp(() => Hive.box(AppConfig.settingsBox).put('app_language', 'zh'));
  tearDown(() => DesktopLayout.debugOverride = null);
  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  final capsule = find.byType(ToastCapsule);
  final inputKey = GlobalKey();
  var under = 0;

  Widget page({double input = 50}) => Scaffold(
        body: Column(children: [
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => under++,
              child: const SizedBox.expand(child: Text('页面')),
            ),
          ),
          ToastObstacle(
              child: SizedBox(
                  key: inputKey, height: input, child: const TextField())),
        ]),
      );

  Future<void> show(WidgetTester tester, Widget home,
      {bool mac = false, ThemeData? theme, double scale = 1}) async {
    DesktopLayout.debugOverride = mac;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize =
        mac ? const Size(1298, 779) : const Size(390, 844);
    addTearDown(tester.view.reset);
    under = 0;
    await tester.pumpWidget(MaterialApp(
      theme: theme ?? AppSkin.classicBlueTheme(),
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!),
      home: home,
    ));
  }

  BuildContext context(WidgetTester tester, [String text = '页面']) =>
      tester.element(find.text(text));

  group('轻提示', () {
    testWidgets('短文字：宽度随文字、居中、在输入框上面，到时间自己消失', (tester) async {
      for (final mac in [false, true]) {
        await show(tester, page(), mac: mac);
        showSnackBar(context(tester), '已保存', kind: ToastKind.success);
        await tester.pumpAndSettle();
        final rect = tester.getRect(capsule);
        expect(rect.width, lessThan(140));
        expect(rect.center.dx, tester.view.physicalSize.width / 2);
        expect(rect.bottom, tester.getRect(find.byKey(inputKey)).top - 12);
        expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        expect(capsule, findsNothing);
      }
    });

    testWidgets('长文字换行，最宽 360；大字号也不溢出', (tester) async {
      for (final mac in [false, true]) {
        for (final scale in [1.0, 2.0]) {
          await show(tester, page(), mac: mac, scale: scale);
          showToastOn(ScaffoldMessenger.of(context(tester)), _long,
              kind: ToastKind.error,
              action: ToastAction('打开系统设置里的麦克风权限', () {}));
          await tester.pumpAndSettle();
          final size = tester.getSize(capsule);
          expect(size.width, lessThanOrEqualTo(360));
          expect(size.height, greaterThan(50));
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
        }
      }
    });

    testWidgets('按钮：点了执行一次并收掉；不点到时间也消失', (tester) async {
      await show(tester, page());
      var opened = 0;
      void toast() => showToastOn(
          ScaffoldMessenger.of(context(tester)), '没有权限',
          action: ToastAction('打开设置', () => opened++));
      toast();
      await tester.pumpAndSettle();
      expect(tester.getCenter(find.text('打开设置')).dx,
          greaterThan(tester.getCenter(find.text('没有权限')).dx));
      await tester.tap(find.text('打开设置'));
      await tester.pumpAndSettle();
      expect(opened, 1);
      expect(capsule, findsNothing);
      toast();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(capsule, findsNothing);
    });

    testWidgets('连着弹三条：只留最后一条，不排队', (tester) async {
      await show(tester, page());
      showSnackBar(context(tester), '第一条');
      await tester.pump(const Duration(milliseconds: 100));
      showSnackBar(context(tester), '第二条');
      showSnackBar(context(tester), '第三条');
      await tester.pumpAndSettle();
      expect(capsule, findsOneWidget);
      expect(find.text('第三条'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(capsule, findsNothing);
    });

    testWidgets('键盘弹出、输入框变高时跟着往上让', (tester) async {
      await show(tester, page());
      showToastOn(ScaffoldMessenger.of(context(tester)), '提示');
      await tester.pumpAndSettle();
      final before = tester.getRect(capsule).bottom;
      tester.view.viewInsets = const FakeViewPadding(bottom: 336);
      await tester.pump();
      await tester.pump();
      expect(tester.getRect(capsule).bottom, before - 336);
      await tester.pumpWidget(MaterialApp(
          theme: AppSkin.classicBlueTheme(),
          builder: (context, child) =>
              MediaQuery(data: MediaQuery.of(context), child: child!),
          home: page(input: 120)));
      await tester.pump();
      await tester.pump();
      expect(tester.getRect(capsule).bottom,
          tester.getRect(find.byKey(inputKey)).top - 12);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('在底栏上面；两侧空白处能点到下面，胶囊本身挡住', (tester) async {
      await show(
          tester,
          Scaffold(
            extendBody: true,
            body: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => under++,
                child: const SizedBox.expand(child: Text('页面'))),
            bottomNavigationBar: const SizedBox(height: 80),
          ));
      showSnackBar(context(tester), '提示');
      await tester.pumpAndSettle();
      final rect = tester.getRect(capsule);
      expect(rect.bottom, 844 - 80 - 12);
      await tester.tapAt(Offset(30, rect.center.dy));
      expect(under, 1);
    });

    testWidgets('两栏：只在所在的一栏显示一次并居中；那一栏关掉不报错', (tester) async {
      Widget pane(String name, double width) => SizedBox(
          width: width,
          child: ScaffoldMessenger(child: Scaffold(body: Text(name))));
      await show(
          tester,
          Scaffold(
              body: Row(children: [pane('左栏', 324), pane('右栏', 974)])),
          mac: true);
      showSnackBar(context(tester, '右栏'), '右边的');
      await tester.pumpAndSettle();
      expect(capsule, findsOneWidget);
      expect(tester.getCenter(capsule).dx, 324 + 974 / 2);
      showSnackBar(context(tester, '左栏'), '左边的');
      await tester.pumpAndSettle();
      expect(tester.getCenter(find.text('左边的')).dx, 162);
      await show(tester, pane('左栏', 324), mac: true);
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('页面已经关掉时调用不报错', (tester) async {
      await show(tester, page());
      final gone = context(tester);
      await tester.pumpWidget(const SizedBox());
      showSnackBar(gone, '提示');
      showErrorToast(gone, '失败', Exception('x'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('按钮连点只执行一次', (tester) async {
      await show(tester, page());
      var opened = 0;
      showToastOn(ScaffoldMessenger.of(context(tester)), '没有权限',
          action: ToastAction('打开设置', () => opened++));
      await tester.pumpAndSettle();
      final at = tester.getCenter(find.text('打开设置'));
      await tester.tapAt(at);
      await tester.pump(const Duration(milliseconds: 20));
      await tester.tapAt(at);
      await tester.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('被登出的原因在自己的时长里不被普通提示顶掉，反过来可以', (tester) async {
      await show(tester, page());
      final messenger = ScaffoldMessenger.of(context(tester));
      showSnackBar(context(tester), '普通');
      await tester.pumpAndSettle();
      showToastOn(messenger, '设备已被移除',
          duration: const Duration(seconds: 6),
          priority: ToastPriority.critical);
      await tester.pumpAndSettle();
      expect(find.text('普通'), findsNothing);
      expect(showToastOn(messenger, '普通'), isNull);
      expect(
          showToastOn(messenger, '通话结束', priority: ToastPriority.important),
          isNull);
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('设备已被移除'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(capsule, findsNothing);
      showSnackBar(context(tester), '普通');
      await tester.pumpAndSettle();
      expect(find.text('普通'), findsOneWidget);
    });

    testWidgets('切换页面途中只有一份，到了新页还在', (tester) async {
      await show(tester, page());
      showToastOn(ScaffoldMessenger.of(context(tester)), '已保存');
      await tester.pumpAndSettle();
      final navigator = Navigator.of(context(tester));
      unawaited(navigator.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('第二页')))));
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('已保存'), findsOneWidget, reason: '进 $i');
      }
      await tester.pumpAndSettle();
      expect(find.text('第二页'), findsOneWidget);
      expect(find.text('已保存'), findsOneWidget);
      navigator.pop();
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('已保存'), findsOneWidget, reason: '退 $i');
      }
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('读屏能念出来', (tester) async {
      final handle = tester.ensureSemantics();
      await show(tester, page());
      showSnackBar(context(tester), '已保存');
      await tester.pumpAndSettle();
      expect(
          tester.getSemantics(find.text('已保存')),
          isSemantics(label: '已保存', isLiveRegion: true));
      handle.dispose();
    });
  });

  group('对话框', () {
    for (final mac in [false, true]) {
      final device = mac ? '电脑' : '手机';
      testWidgets('$device确认框：取消、确认、点外面', (tester) async {
        await show(tester, page(), mac: mac);
        Future<bool?> open() => showConfirmDialog(
            context(tester), '标题', '说明', destructive: true);
        for (final (tap, result) in [('确定', true), ('取消', false)]) {
          final future = open();
          await tester.pumpAndSettle();
          expect(tester.getCenter(find.text('确定')).dy,
              lessThan(tester.getCenter(find.text('取消')).dy));
          expect(tester.widget<Text>(find.text('确定')).style!.color,
              const Color(0xFFEB4034));
          expect(tester.widget<Text>(find.text('取消')).style!.color,
              isNot(const Color(0xFFEB4034)));
          await tester.tap(find.text(tap));
          await tester.pumpAndSettle();
          expect(await future, result);
        }
        final future = open();
        await tester.pumpAndSettle();
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
        expect(await future, isNull);
        expect(find.byType(TgDialog), findsNothing);
      });

      testWidgets('$device closeOn：完成时只关自己', (tester) async {
        await show(tester, page(), mac: mac);
        final done = Completer<void>();
        final future = showConfirmDialog(context(tester), '标题', '说明',
            closeOn: done.future);
        await tester.pumpAndSettle();
        showErrorDialog(context(tester), '上面的', 'Exception: 原因');
        await tester.pumpAndSettle();
        done.complete();
        await tester.pumpAndSettle();
        expect(await future, isNull);
        expect(find.text('标题'), findsNothing);
        expect(find.text('原因'), findsOneWidget);
        await tester.tap(find.text('好'));
        await tester.pumpAndSettle();
        expect(find.byType(TgDialog), findsNothing);
      });

      testWidgets('$device要输入 DELETE 的：不一致时点不了，回车也不行', (tester) async {
        await show(tester, page(), mac: mac);
        String? typed;
        unawaited(showSettingsInput(context(tester),
                title: '删除账号',
                mustEqual: 'DELETE',
                confirmText: '永久删除',
                cancelText: '取消',
                destructive: true)
            .then((v) => typed = v));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(CupertinoTextField), 'delete');
        await tester.pump();
        await tester.tap(find.text('永久删除'));
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(find.byType(TgDialog), findsOneWidget);
        await tester.enterText(find.byType(CupertinoTextField), 'DELETE');
        await tester.pump();
        await tester.tap(find.text('永久删除'));
        await tester.pumpAndSettle();
        expect(typed, 'DELETE');
      });

      testWidgets('$device加载框：点外面、返回键关不掉，只能由返回的函数关', (tester) async {
        await show(tester, page(), mac: mac);
        for (final message in [null, '正在处理...']) {
          final close = showLoadingDialog(context(tester), message: message);
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tapAt(const Offset(5, 5));
          await tester.binding.handlePopRoute();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(TgLoading), findsOneWidget);
          close();
          close();
          await tester.pumpAndSettle();
          expect(find.byType(TgLoading), findsNothing);
          expect(find.text('页面'), findsOneWidget);
        }
      });
    }

    testWidgets('长文案、安全区、键盘弹出：按钮都看得到点得到', (tester) async {
      final actions = [
        for (final label in ['为我和对方删除', '仅为我删除', '取消'])
          TgConfirmAction<int>(label, 1),
      ];
      await show(tester, page());
      unawaited(showTgConfirm<int>(context(tester),
          title: '标题写得很长很长很长很长很长很长很长', message: _long * 30, actions: actions));
      await tester.pumpAndSettle();
      await expectDialogButtonsReachable(tester);
    });

    testWidgets('电脑危险操作的确认框：焦点在取消上，回车等于取消；普通的不抢焦点', (tester) async {
      await show(tester, page(), mac: true);
      for (final open in <Future<Object?> Function(bool)>[
        (red) => showConfirmDialog(context(tester), '标题', '说明',
            destructive: red),
        (red) => showTgConfirm<bool>(context(tester),
                title: '标题',
                message: '说明',
                actions: [
                  TgConfirmAction('删除', true, destructive: red),
                  const TgConfirmAction('取消', null),
                ]),
      ]) {
        final future = open(true);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.byType(TgDialog), findsNothing);
        expect(await future, isNot(true));
        final plain = open(false);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.byType(TgDialog), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        await plain;
      }
    });

    testWidgets('电脑退出登录这类确认：焦点在取消上，回车不会执行', (tester) async {
      await show(tester, page(), mac: true);
      final future = showSettingsConfirm(context(tester),
          title: '退出登录',
          messages: ['会清除密钥'],
          confirmText: '退出',
          cancelText: '取消',
          destructive: true);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(TgDialog), findsNothing);
      expect(await future, isNot(true));
    });

    testWidgets('三种语言的默认按钮；各皮肤、大字号、键盘弹出都不溢出', (tester) async {
      final skins = [
        AppSkin.classicBlueTheme,
        AppSkin.classicNightTheme,
        AppSkin.sonarDarkTheme,
        AppSkin.creamTheme,
      ];
      for (final (i, (language, confirm, ok)) in [
        (AppLanguage.zh, '确定', '好'),
        (AppLanguage.en, 'Confirm', 'OK'),
        (AppLanguage.ja, '確認', 'OK'),
      ].indexed) {
        await tester.runAsync(() => Hive.box(AppConfig.settingsBox)
            .put('app_language', language.code));
        for (final mac in [false, true]) {
          DesktopLayout.debugOverride = mac;
          await show(tester, page(),
              mac: mac, theme: skins[i](), scale: 2);
          tester.view.viewInsets = const FakeViewPadding(bottom: 336);
          unawaited(showConfirmDialog(context(tester), '标题', _long * 8));
          await tester.pumpAndSettle();
          expect(find.text(confirm), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
          await show(tester, page(), mac: mac, theme: skins[i]());
          showErrorDialog(context(tester), '标题', _long);
          await tester.pumpAndSettle();
          expect(find.text(ok), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
        }
      }
    });
  });

  test('lib 里不再直接用系统的对话框和提示条', () {
    expect(_raw('  // AlertDialog(\n  showSnackBar(x);'), isEmpty);
    expect(_raw('x = const SnackBar(content: y);'), ['SnackBar']);
    expect(_raw('return CupertinoAlertDialog('), ['CupertinoAlertDialog']);
    final found = {
      for (final file in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart')))
        if (_raw(file.readAsStringSync()) case final raw
            when raw.isNotEmpty)
          file.path: raw,
    };
    expect(found, isEmpty);
  });

  test('两个聊天页的输入框、多选按钮都告诉了轻提示要让开', () {
    for (final (file, child) in [
      ('chat/chat_screen', '_buildInputArea(theme, text)'),
      ('groups/group_chat_screen', '_buildInputArea(theme, text)'),
      ('home/conversations_tab', 'selectionBar(targets)'),
    ]) {
      expect(File('lib/ui/screens/$file.dart').readAsStringSync(),
          contains('ToastObstacle(child: $child)'),
          reason: file);
    }
  });
}
