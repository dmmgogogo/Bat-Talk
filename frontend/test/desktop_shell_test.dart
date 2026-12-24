// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 桌面外壳：分栏导航、宽窄切换、焦点和快捷键、右键菜单卡片。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/desktop_bridge.dart';
import 'package:bat_talk/ui/desktop/adaptive_sheet.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/desktop/desktop_shell.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

/// 代替首页：一个输入框，显示当前标签。
class _Host extends StatefulWidget {
  const _Host();
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  var tab = DesktopTab.chats;
  @override
  Widget build(BuildContext context) => DesktopShell(
        currentTab: tab,
        onSelectTab: (t) => setState(() => tab = t),
        master: Scaffold(
          body: Column(children: [
            Text('标签 ${tab.name}'),
            const TextField(key: ValueKey('left')),
          ]),
        ),
      );
}

/// 代替聊天页：一个输入框，记录销毁。
class _Page extends StatefulWidget {
  const _Page(this.id);
  final int id;
  static final disposed = <int>[];
  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  @override
  void dispose() {
    _Page.disposed.add(widget.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(children: [
          Text('聊天 ${widget.id}'),
          if (DesktopNav.showBackButton(context))
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('返回')),
          TextField(key: ValueKey('page${widget.id}')),
        ]),
      );
}

void main() {
  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('desktop_shell')).path);
    await openMemoryBox(AppConfig.settingsBox);
  });

  setUp(() {
    DesktopLayout.debugOverride = true;
    _Page.disposed.clear();
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    await Hive.box(AppConfig.settingsBox).clear();
  });

  void resize(WidgetTester tester, double width) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 700);
    addTearDown(tester.view.reset);
  }

  Future<void> show(WidgetTester tester, {double width = 1080}) async {
    resize(tester, width);
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(navigatorKey: navigatorKey, home: const _Host())));
    await tester.pumpAndSettle();
  }

  Future<Object?> open(int id) => openChatRoute<Object?>(null,
      target: DetailTarget.chat(id), builder: (_) => _Page(id));

  final empty = find.byType(DesktopEmptyDetail);
  final left = find.byKey(const ValueKey('left'));

  Future<void> press(WidgetTester tester, List<LogicalKeyboardKey> keys) async {
    for (final k in keys) {
      await tester.sendKeyDownEvent(k);
    }
    for (final k in keys.reversed) {
      await tester.sendKeyUpEvent(k);
    }
    await tester.pumpAndSettle();
  }

  const meta = LogicalKeyboardKey.metaLeft;

  testWidgets('连开两个会话：只进右栏，前一个页面已销毁、它的 await 已返回', (tester) async {
    await show(tester);
    expect(empty, findsOneWidget);
    var firstDone = false;
    open(1).then((_) => firstDone = true);
    // 必须同步推入
    expect(DesktopNav.detailKey.currentState!.canPop(), isTrue);
    await tester.pump();
    expect(find.text('聊天 1'), findsOneWidget);
    expect(tester.getTopLeft(find.byType(_Page)).dx, greaterThan(300));
    expect(left, findsOneWidget);
    expect(find.text('返回'), findsNothing, reason: '双栏不显示返回');
    expect(firstDone, isFalse);

    // 聊天页上面还压着下级页时也一样
    DesktopNav.detailKey.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const Text('群资料')));
    await tester.pumpAndSettle();
    open(2);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(firstDone, isTrue);
    expect(_Page.disposed, [1]);
    expect(find.text('聊天 2'), findsOneWidget);
    expect(DesktopNav.current.value, const DetailTarget.chat(2));
    expect(DesktopNav.masterKey.currentState!.canPop(), isFalse);
    expect(navigatorKey.currentState!.canPop(), isFalse);

    // 再点同一个：不重开，只要求输入框取得焦点
    var focused = 0;
    void onFocus() => focused++;
    DesktopCommands.focusComposer.addListener(onFocus);
    addTearDown(() => DesktopCommands.focusComposer.removeListener(onFocus));
    await open(2);
    await tester.pumpAndSettle();
    expect(focused, 1);
    expect(_Page.disposed, [1]);

    DesktopNav.closeDetail();
    await tester.pumpAndSettle();
    expect(empty, findsOneWidget);
    expect(DesktopNav.current.value, isNull);
  });

  testWidgets('宽窄切换：两栏输入的内容都在，单栏有聊天时显示聊天、返回后显示列表',
      (tester) async {
    await show(tester);
    await tester.enterText(left, '左边');
    open(1);
    await tester.pumpAndSettle();
    final page = find.byKey(const ValueKey('page1'));
    await tester.enterText(page, '写到一半');

    resize(tester, 500);
    await tester.pumpAndSettle();
    expect(left, findsNothing);
    expect(page, findsOneWidget);
    expect(find.text('写到一半'), findsOneWidget);
    expect(tester.getSize(find.byType(_Page)).width, 500);
    expect(find.text('返回'), findsOneWidget);

    resize(tester, 1080);
    await tester.pumpAndSettle();
    expect(find.text('左边'), findsOneWidget);
    expect(find.text('写到一半'), findsOneWidget);
    expect(_Page.disposed, isEmpty);

    resize(tester, 500);
    await tester.pumpAndSettle();
    await tester.tap(find.text('返回'));
    await tester.pumpAndSettle();
    expect(find.text('左边'), findsOneWidget);
    expect(empty, findsNothing);
    expect(DesktopNav.current.value, isNull);
  });

  testWidgets('单栏时被盖住的一栏拿不到焦点，也收不到输入', (tester) async {
    await show(tester, width: 500);
    await tester.showKeyboard(left);
    expect(tester.testTextInput.isVisible, isTrue);
    final node = FocusManager.instance.primaryFocus!;
    open(1);
    await tester.pumpAndSettle();
    expect(node.hasFocus, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    node.requestFocus();
    await tester.pumpAndSettle();
    expect(node.hasFocus, isFalse);
  });

  testWidgets('快捷键：没有焦点也生效，收起左栏的下级页，有整窗弹窗时不生效', (tester) async {
    await show(tester);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    expect(find.text('标签 chats'), findsOneWidget);
    for (final (key, name) in [
      (LogicalKeyboardKey.digit1, 'contacts'),
      (LogicalKeyboardKey.digit2, 'calls'),
      (LogicalKeyboardKey.digit3, 'chats'),
      (LogicalKeyboardKey.digit4, 'settings'),
      (LogicalKeyboardKey.digit1, 'contacts'),
      (LogicalKeyboardKey.digit5, 'contacts'), // 没有第五个
    ]) {
      await press(tester, [meta, key]);
      expect(find.text('标签 $name'), findsOneWidget);
    }

    DesktopNav.masterKey.currentState!
        .push(MaterialPageRoute<void>(builder: (_) => const Text('设置页')));
    await tester.pumpAndSettle();
    var searches = 0;
    void onSearch() => searches++;
    DesktopCommands.search.addListener(onSearch);
    addTearDown(() => DesktopCommands.search.removeListener(onSearch));
    await press(tester, [meta, LogicalKeyboardKey.keyF]);
    expect(find.text('设置页'), findsNothing);
    expect(find.text('标签 chats'), findsOneWidget);
    expect(searches, 1);

    DesktopBridge.dispatchMenuCommand('settings');
    await tester.pumpAndSettle();
    expect(find.text('标签 settings'), findsOneWidget);

    showDialog<void>(
        context: navigatorKey.currentContext!,
        builder: (_) => const AlertDialog(title: Text('弹窗')));
    await tester.pumpAndSettle();
    await press(tester, [meta, LogicalKeyboardKey.digit1]);
    expect(find.text('标签 settings'), findsOneWidget);
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();

    // 单栏：切标签要让列表露出来
    resize(tester, 500);
    open(1);
    await tester.pumpAndSettle();
    await press(tester, [meta, LogicalKeyboardKey.digit2]);
    expect(find.text('标签 calls'), findsOneWidget);
  });

  testWidgets('分隔线：限制在 280 到 460，右栏至少 420，宽度记住', (tester) async {
    await show(tester);
    final divider = find.byKey(const ValueKey('desktop_divider'));
    double width() => tester.getSize(left).width;
    expect(width(), 316);
    await tester.timedDragFrom(tester.getCenter(divider), const Offset(300, 0),
        const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(width(), 460);
    expect(Hive.box(AppConfig.settingsBox).get('desktop_left_width'), 460);

    resize(tester, 760);
    await tester.pumpAndSettle();
    expect(width(), 332);
    await tester.timedDragFrom(tester.getCenter(divider), const Offset(-200, 0),
        const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(width(), 280);

    await tester.pumpWidget(const SizedBox());
    await show(tester);
    expect(width(), 280);
  });

  testWidgets('转场期间新旧两个外壳同时挂载：不冲突，旧会话不带过来', (tester) async {
    await show(tester);
    open(1);
    await tester.pumpAndSettle();
    navigatorKey.currentState!.pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const _Host()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
    expect(find.byType(DesktopShell), findsNWidgets(2));
    expect(DesktopNav.current.value, isNull);
    await tester.pumpAndSettle();
    expect(_Page.disposed, [1]);
    open(2);
    await tester.pumpAndSettle();
    expect(find.text('聊天 2'), findsOneWidget);
    expect(DesktopNav.current.value, const DetailTarget.chat(2));

    // 外壳卸载后退回根导航
    navigatorKey.currentState!.pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const Text('登录页')));
    await tester.pumpAndSettle();
    expect(DesktopNav.current.value, isNull);
    open(3);
    await tester.pumpAndSettle();
    expect(navigatorKey.currentState!.canPop(), isTrue);
    expect(find.text('返回'), findsOneWidget);
  });

  testWidgets('提示只在所在的一栏显示一次；用外层 context 也能弹', (tester) async {
    await show(tester);
    open(1);
    await tester.pumpAndSettle();
    ScaffoldMessenger.of(tester.element(left))
        .showSnackBar(const SnackBar(content: Text('左栏提示')));
    await tester.pumpAndSettle();
    expect(find.text('左栏提示'), findsOneWidget);
    ScaffoldMessenger.of(tester.element(find.byType(DesktopShell)))
        .showSnackBar(const SnackBar(content: Text('整窗提示')));
    await tester.pumpAndSettle();
    expect(find.text('整窗提示'), findsOneWidget);
  });

  testWidgets('右键卡片：贴着点击位置，放不下时翻转；菜单项、Esc、点外面都能关', (tester) async {
    await show(tester);
    Future<Object?> menu(Offset? anchor) => showAdaptiveSheet<Object?>(
        context: tester.element(left),
        anchor: anchor,
        builder: (context) => SafeArea(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                ListTile(
                    title: const Text('菜单项'),
                    onTap: () => Navigator.pop(context, 5)),
              ]),
            ));
    Rect card() => tester.getRect(find
        .ancestor(of: find.text('菜单项'), matching: find.byType(Material))
        .first);

    final picked = menu(const Offset(100, 200));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(card().topLeft, const Offset(100, 200));
    expect(card().width, 260);
    await tester.tap(find.text('菜单项'));
    await tester.pumpAndSettle();
    expect(await picked, 5);
    expect(left, findsOneWidget, reason: '只关卡片，左栏的页面还在');

    Object? closed = 1;
    menu(const Offset(1070, 690)).then((v) => closed = v);
    await tester.pumpAndSettle();
    expect(card().bottomRight, const Offset(1070, 690));
    await press(tester, [LogicalKeyboardKey.escape]);
    expect(find.text('菜单项'), findsNothing);
    expect(closed, isNull);

    menu(null);
    await tester.pumpAndSettle();
    expect(card().center, const Offset(540, 350));
    await tester.tapAt(const Offset(5, 5), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('菜单项'), findsNothing);
  });
}
