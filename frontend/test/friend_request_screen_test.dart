// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 好友申请、添加好友：窄屏、三种语言、两套皮肤都放得下；同意、拒绝、加好友的请求不变。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/friends/friends_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/screens/friends/new_contact_screen.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/ui/widgets/unread_badge.dart';
import 'package:bat_talk/utils/dialogs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

class _Service extends FriendService {
  _Service([this.friends = _none]);
  static Future<List<Friend>> _none() async => [];

  final Future<List<Friend>> Function() friends;
  final List<String> calls = [];
  Completer<void>? slow;

  @override
  Future<List<Friend>> getFriendList() => friends();

  @override
  Future<List<Friend>> getPendingRequests() async => [
        for (final (id, status, mine) in [
          (1, FriendStatus.pending, false),
          (2, FriendStatus.pending, true),
          (3, FriendStatus.rejected, true),
        ])
          Friend(
            userId: id,
            username: 'user$id' * 6,
            nickname: '名字很长很长很长很长很长$id',
            status: status,
            isInitiator: mine,
            message: '你好' * 40,
            createdAt: DateTime(2026),
          ),
      ];

  @override
  Future<void> acceptFriendRequest(int friendId) async {
    calls.add('accept $friendId');
    await slow?.future;
  }

  @override
  Future<void> rejectFriendRequest(int friendId) async =>
      calls.add('reject $friendId');

  @override
  Future<void> sendFriendRequestByUsername(
      {required String username, String? message}) async {
    calls.add('add $username $message');
    throw Exception('用户不存在');
  }
}

void main() {
  // 测试字体每个字都是方块，英文比实际宽一倍，会误报溢出
  setUpAll(() async {
    final bytes = await File('${Platform.environment['FLUTTER_ROOT']}'
            '/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf')
        .readAsBytes();
    for (final family in ['Roboto', '.AppleSystemUIFont', 'CupertinoSystemText']) {
      await (FontLoader(family)
            ..addFont(Future.value(ByteData.sublistView(bytes))))
          .load();
    }
  });

  setUp(() async {
    Hive.init((await Directory.systemTemp.createTemp('friend_req')).path);
    mockPlugins();
    for (final box in [
      AppConfig.settingsBox,
      AppConfig.userBox,
      AppConfig.keysBox,
      AppConfig.sessionsBox,
      'chat_local_state',
    ]) {
      await openMemoryBox(box);
    }
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    await Hive.close();
  });

  Future<_Service> show(WidgetTester tester, AppLanguage lang, ThemeData theme,
      {double width = 320}) async {
    final service = _Service();
    await tester.runAsync(() =>
        Hive.box(AppConfig.settingsBox).put('app_language', lang.code));
    tester.view.physicalSize = Size(width, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      overrides: [friendServiceProvider.overrideWithValue(service)],
      child: MaterialApp(theme: theme, home: const FriendsScreen()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(AppText(lang).t('friends_tab_new')));
    await tester.pumpAndSettle();
    return service;
  }

  testWidgets('等待途中来电页盖上来：处理完只关等待框，来电页还在', (tester) async {
    for (final fail in [false, true]) {
      final service =
          await show(tester, AppLanguage.zh, AppSkin.classicBlueTheme());
      service.slow = Completer();
      await tester.tap(find.text('接受'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TgLoading), findsOneWidget);
      unawaited(Navigator.of(tester.element(find.byType(TgLoading)))
          .push(MaterialPageRoute<void>(builder: (_) => const Text('来电'))));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      fail ? service.slow!.completeError(Exception('断网')) : service.slow!.complete();
      await tester.pumpAndSettle();
      expect(find.text('来电'), findsOneWidget);
      expect(find.byType(TgLoading, skipOffstage: false), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    }
  });

  testWidgets('手机 320、电脑左栏 280：三种语言两套皮肤都没有溢出', (tester) async {
    for (final desktop in [false, true]) {
      DesktopLayout.debugOverride = desktop;
      for (final lang in AppLanguage.values) {
        for (final theme in [
          AppSkin.classicBlueTheme(),
          AppSkin.classicNightTheme(),
        ]) {
          final t = AppText(lang).t;
          await show(tester, lang, theme, width: desktop ? 280 : 320);
          expect(find.text(t('friends_accept')), findsOneWidget);
          expect(find.text(t('friends_waiting')), findsOneWidget);
          expect(find.text(t('friends_resend')), findsOneWidget);
          await tester.tap(find.byIcon(Icons.add_rounded));
          await tester.pumpAndSettle();
          expect(find.text(t('new_contact')), findsWidgets);
          expect(tester.takeException(), isNull, reason: '$desktop $lang');
        }
      }
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  });

  testWidgets('加好友：空用户名、对方不存在都在输入框下提示，回车提交', (tester) async {
    final service =
        await show(tester, AppLanguage.zh, AppSkin.classicBlueTheme());
    await tester.tap(find.byIcon(Icons.add_rounded));
    await tester.pumpAndSettle();
    TgButton send() => tester.widget<TgButton>(find.widgetWithIcon(TgButton, Icons.check_rounded));
    expect(send().onPressed, isNull, reason: '没填用户名时不能发');
    // 直接在验证消息里回车，仍然会提示
    await tester.showKeyboard(find.descendant(
        of: find.byType(NewContactScreen), matching: find.byType(TextField)).last);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('请输入用户名'), findsOneWidget);
    expect(service.calls, isEmpty);

    final fields =
        find.descendant(of: find.byType(NewContactScreen), matching: find.byType(TextField));
    await tester.enterText(fields.first, 'nobody');
    await tester.pump();
    expect(find.text('请输入用户名'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    await tester.enterText(fields.last, '你好');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(service.calls, ['add nobody 你好']);
    expect(find.text('用户不存在'), findsOneWidget);
    // 红字下面要留空，不能贴着卡片底边
    expect(
        tester
                .getRect(find
                    .ancestor(of: fields.first, matching: find.byType(TgCard))
                    .first)
                .bottom -
            tester.getRect(find.text('用户不存在')).bottom,
        inInclusiveRange(10, 16));
    expect(send().onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  });

  testWidgets('好友加载中、失败、搜索时都能进「新的好友」，圆标只数等我处理的', (tester) async {
    tester.view.physicalSize = const Size(375, 667);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(
        () => Hive.box(AppConfig.settingsBox).put('app_language', 'zh'));
    Friend friend() => Friend(
        userId: 9,
        username: 'zoe',
        status: FriendStatus.accepted,
        isInitiator: true,
        createdAt: DateTime(2026));
    for (final (name, friends, query) in <(
      String,
      Future<List<Friend>> Function(),
      String
    )>[
      ('加载中', () => Completer<List<Friend>>().future, ''),
      ('失败', () async => throw Exception('断网'), ''),
      ('一个好友都没有', () async => [], ''),
      ('搜到人', () async => [friend()], 'z'),
      ('搜不到人', () async => [friend()], 'q'),
    ]) {
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [friendServiceProvider.overrideWithValue(_Service(friends))],
        child: MaterialApp(
            theme: AppSkin.classicBlueTheme(), home: const FriendsScreen()),
      ));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      if (query.isNotEmpty) {
        await tester.enterText(find.byType(TextField), query);
        await tester.pump();
      }
      final row = find.widgetWithText(TgActionRow, '新的好友');
      expect(row, findsOneWidget, reason: name);
      // 一共 3 条：对方发来的、我发的、被拒绝的
      expect(
          tester
              .widget<UnreadBadge>(
                  find.descendant(of: row, matching: find.byType(UnreadBadge)))
              .count,
          1);
      final pill = tester.widget<Container>(find.descendant(
          of: find.descendant(of: row, matching: find.byType(UnreadBadge)),
          matching: find.byType(Container)));
      expect((pill.decoration! as BoxDecoration).color, const Color(0xFFFF3B30),
          reason: '和底栏角标一样的红色');
      await tester.tap(row);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byTooltip('Back'), findsOneWidget, reason: name);
      expect(tester.takeException(), isNull, reason: name);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  });

  testWidgets('接受、拒绝各自发对应的请求', (tester) async {
    for (final (label, call) in [('接受', 'accept 1'), ('拒绝', 'reject 1')]) {
      final service =
          await show(tester, AppLanguage.zh, AppSkin.classicBlueTheme());
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(service.calls, [call]);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  });
}
