// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 电脑上的字号按 TgMac 收紧，居中的窄表单滚动区铺满窗口；手机尺寸不变。
import 'dart:async';

import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/screens/auth/set_password_screen.dart';
import 'package:bat_talk/ui/screens/groups/create_group_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/screens/local_store_error_screen.dart';
import 'package:bat_talk/ui/screens/profile/profile_screen.dart';
import 'package:bat_talk/ui/screens/unfinished_logout_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_mac_metrics.dart';
import 'package:bat_talk/ui/widgets/settings/settings_dialogs.dart';
import 'package:bat_talk/ui/widgets/settings/settings_form.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:bat_talk/utils/dialogs.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'list_edges_test.dart' show closeListBoxes, listOverrides, openListBoxes, prepareLists;

/// 电脑上除白名单外的文字不超过对话框标题的字号。
const _limit = 15.0;

/// 允许更大的文字。头像里的字另外按 [SkinAvatar] 排除，它随头像大小变。
const _allowed = {
  'BAT TALK': 18.0, // 登录页的应用名，当标志用
  '阿狸': 16.0, // 资料页大头像下面的昵称，TgMac.infoName 实测值
};

/// 画出来的所有文字和字号，不含图标和头像里的字。
Map<String, double> _texts(WidgetTester tester) {
  final result = <String, double>{};
  void add(InlineSpan span, double? size) {
    if (span is! TextSpan || span.style?.fontFamily == 'MaterialIcons') return;
    final own = span.style?.fontSize ?? size;
    final text = span.text?.trim() ?? '';
    if (text.isNotEmpty) result[text] = own ?? 14;
    for (final child in span.children ?? const <InlineSpan>[]) {
      add(child, own);
    }
  }

  void visit(Element e) {
    if (e.widget is SkinAvatar) return;
    if (e is RenderObjectElement) {
      final object = e.renderObject;
      if (object is RenderParagraph) add(object.text, null);
      if (object is RenderEditable && object.text != null) {
        add(object.text!, null);
      }
    }
    e.visitChildren(visit);
  }

  tester.binding.rootElement!.visitChildren(visit);
  return result;
}

void main() {
  setUpAll(prepareLists);
  setUp(openListBoxes);
  tearDown(closeListBoxes);

  void run(String name, bool mac, Future<void> Function(WidgetTester) body) =>
      testWidgets(name, (tester) async {
        // 真的按平台走：按钮的紧凑密度、自动加的滚动条都跟平台有关
        debugDefaultTargetPlatformOverride =
            mac ? TargetPlatform.macOS : TargetPlatform.iOS;
        try {
          expect(DesktopLayout.enabled, mac);
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize =
              mac ? const Size(1100, 720) : const Size(390, 844);
          addTearDown(tester.view.reset);
          await body(tester);
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 70)); // 启动计时器
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester, Widget page) async {
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      overrides: listOverrides(),
      child: MaterialApp(theme: AppSkin.classicBlueTheme(), home: page),
    ));
    await settle(tester);
  }

  Future<void> register(WidgetTester tester) async {
    await show(tester, const LoginScreen());
    await tester.ensureVisible(find.byType(TextButton).last);
    await tester.tap(find.byType(TextButton).last);
    await settle(tester);
    expect(find.byType(TextField), findsNWidgets(4));
  }

  ScrollableState page(WidgetTester tester) => tester
      .stateList<ScrollableState>(find.byType(Scrollable))
      .firstWhere((s) =>
          s.position.axis == Axis.vertical &&
          s.context.findAncestorWidgetOfExactType<EditableText>() == null);

  Future<void> dialogs(
      WidgetTester tester, Future<void> Function(String) check) async {
    await show(tester, const Scaffold(body: Text('背景')));
    BuildContext context() => tester.element(find.text('背景'));
    for (final (name, open) in <(String, void Function())>[
      (
        '删除聊天',
        () => showTgConfirm<int>(context(),
            title: '标题',
            message: '正文',
            actions: const [TgConfirmAction('按钮', 1)])
      ),
      (
        '设置确认',
        () => showSettingsConfirm(context(),
            title: '标题',
            messages: ['正文'],
            note: '小字',
            confirmText: '按钮',
            cancelText: '取消')
      ),
      (
        '设置输入',
        () => showSettingsInput(context(),
            title: '标题', initial: '正文', confirmText: '按钮', cancelText: '取消')
      ),
      (
        '通用对话框',
        () => showConfirmDialog(context(), '标题', '正文', confirmText: '按钮')
      ),
    ]) {
      open();
      await settle(tester);
      expect(find.text('标题'), findsOneWidget, reason: name);
      await check(name);
      Navigator.of(context(), rootNavigator: true).pop();
      await settle(tester);
    }
  }

  run('电脑：各页文字不超过上限', true, (tester) async {
    void check(String name) {
      final texts = _texts(tester);
      expect(texts, isNotEmpty, reason: name);
      for (final MapEntry(key: text, value: size) in texts.entries) {
        final limit = _allowed.entries
                .where((e) => text.startsWith(e.key))
                .firstOrNull
                ?.value ??
            _limit;
        expect(size, lessThanOrEqualTo(limit), reason: '$name「$text」');
      }
    }

    await register(tester);
    check('注册');
    await show(tester, const SetPasswordScreen(isForced: true));
    check('强制设密码');
    await show(tester, const ProfileScreen());
    check('设置');
    await show(
        tester,
        const Scaffold(
          body: Column(children: [
            SettingsHero(
                icon: Icons.lock, color: Colors.blue, title: '页首', subtitle: '说明'),
            SettingsPrimaryButton(label: '主按钮', onPressed: null),
            SettingsSecondaryButton(label: '次按钮', onPressed: null),
            SettingsErrorNotice('出错'),
            SettingsTextCard('正文卡片'),
            ListTile(title: Text('行标题'), subtitle: Text('行说明')),
            TextField(decoration: InputDecoration(hintText: '提示')),
          ]),
        ));
    check('共享组件');
    await tester.pumpWidget(LocalStoreErrorScreen(
        key: UniqueKey(),
        keyLost: true,
        onRetry: () async {},
        onWipe: () async {}));
    await settle(tester);
    check('无法读取密钥库');
    await dialogs(tester, (name) async {
      check(name);
      expect(_texts(tester)['正文'], 13, reason: name);
      expect(_texts(tester)['按钮'], 13, reason: name);
    });
    showSnackBar(tester.element(find.text('背景')), '提示条');
    await settle(tester);
    expect(_texts(tester)['提示条'], 13);
  });

  run('手机：关键尺寸不变', false, (tester) async {
    await register(tester);
    var texts = _texts(tester);
    expect(texts['BAT TALK'], 23);
    expect(tester.getSize(find.byType(ElevatedButton)).height, 52);
    expect(tester.getSize(find.byType(TextField).last).height, 52);
    expect(_texts(tester).values, contains(14.5));

    await show(
        tester,
        const Scaffold(
          body: Column(children: [
            SettingsHero(
                icon: Icons.lock, color: Colors.blue, title: '页首', subtitle: '说明'),
            SettingsPrimaryButton(label: '主按钮', onPressed: null),
            SettingsTextCard('正文卡片'),
            ListTile(title: Text('行标题')),
          ]),
        ));
    texts = _texts(tester);
    expect(
        [for (final t in ['页首', '说明', '主按钮', '正文卡片', '行标题']) texts[t]],
        [20, 15, 16, 15, 16]);
    expect(tester.getSize(find.byType(ElevatedButton)).height, 50);

    final sizes = <String, List<double?>>{};
    await dialogs(tester, (name) async {
      final t = _texts(tester);
      sizes[name] = [t['标题'], t['正文'], t['按钮']];
    });
    expect(sizes['删除聊天'], [17, 15, 17]);
    expect(sizes['设置输入']![1], 16);
    expect(sizes['通用对话框'], [17, 15, 17]);
    showSnackBar(tester.element(find.text('背景')), '提示条');
    await settle(tester);
    expect(_texts(tester)['提示条'], 14);
  });

  run('电脑注册页：1100×720 放得下，窗口更矮才滚动', true, (tester) async {
    await register(tester);
    expect(page(tester).position.maxScrollExtent, 0);
    expect(tester.getSize(find.byType(TextField).last).height, 36);
    expect(tester.getSize(find.byType(ElevatedButton)).height, 36);
    // 报错多出一块也放得下
    await tester.tap(find.byType(ElevatedButton));
    await settle(tester);
    expect(page(tester).position.maxScrollExtent, 0);

    tester.view.physicalSize = const Size(1100, 420);
    await settle(tester);
    expect(page(tester).position.maxScrollExtent, greaterThan(0));
  });

  run('电脑：居中的窄页面滚动区和窗口一样宽，滚动条平时不显示', true, (tester) async {
    tester.view.physicalSize = const Size(1100, 160);
    Future<void> check(String name) async {
      final state = page(tester);
      expect(state.position.maxScrollExtent, greaterThan(0), reason: name);
      final box = state.context.findRenderObject()! as RenderBox;
      expect(box.localToGlobal(Offset.zero).dx, 0, reason: name);
      expect(box.size.width, 1100, reason: name);
      final bar = find.byType(Scrollbar);
      expect(bar, findsWidgets, reason: name);
      final theme = ScrollbarTheme.of(tester.element(bar.first));
      expect(theme.thumbVisibility!.resolve({}), isFalse, reason: name);
      expect(theme.thickness!.resolve({}), 6, reason: name);
    }

    await show(tester, const LoginScreen());
    await check('登录');
    await show(tester, const SetPasswordScreen(isForced: true));
    await check('强制设密码');
    for (final (name, screen) in <(String, Widget)>[
      (
        '无法读取密钥库',
        LocalStoreErrorScreen(
            keyLost: true, onRetry: () async {}, onWipe: () async {})
      ),
      (
        '未完成的退出',
        UnfinishedLogoutScreen(onErase: () async {}, onKeep: () async {})
      ),
    ]) {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(screen);
      await settle(tester);
      await check(name);
    }
  });

  run('电脑：搜索结果的头像是正圆，选人框的文字上下居中', true, (tester) async {
    await show(tester, const HomeScreen());
    await tester.tap(find.textContaining('搜索').first);
    await settle(tester);
    await tester.enterText(find.byType(TextField), '群');
    await settle(tester);
    final avatars = find.descendant(
        of: find.byType(ListTile), matching: find.byType(SkinAvatar));
    expect(avatars, findsWidgets);
    for (final e in avatars.evaluate()) {
      expect(e.size, const Size.square(TgMac.chatAvatar));
    }

    await show(tester, const CreateGroupScreen());
    final field = find.byType(TextField);
    final hint = find.descendant(of: field, matching: find.byType(Text)).first;
    // 外框 32，里面的输入区矮太多时文字就贴着上边
    expect(tester.getSize(field).height, greaterThan(TgMac.control - 5));
    expect(tester.getCenter(hint).dy,
        moreOrLessEquals(tester.getCenter(field).dy, epsilon: 1));
  });

  run('电脑对话框内容太长时，滚动条贴着对话框边', true, (tester) async {
    await show(tester, const Scaffold(body: Text('背景')));
    unawaited(showSettingsConfirm(tester.element(find.text('背景')),
        title: '标题',
        messages: ['很长的说明\n' * 80],
        confirmText: '按钮',
        cancelText: '取消'));
    await settle(tester);
    // 只有说明在滚，按钮留在外面一直看得到
    final state = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .singleWhere((s) => s.position.maxScrollExtent > 0);
    expect(find.text('按钮').hitTestable(), findsOneWidget);
    expect(find.text('取消').hitTestable(), findsOneWidget);
    final box = state.context.findRenderObject()! as RenderBox;
    final card = tester.getRect(find
        .descendant(of: find.byType(TgDialog), matching: find.byType(Material))
        .first);
    expect(box.localToGlobal(Offset(box.size.width, 0)).dx, card.right);
  });
}
