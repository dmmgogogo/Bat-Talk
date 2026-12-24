// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 未读数样式（参照 Telegram）和群列表行：时间在上、未读数与第二行对齐。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/group_preview_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/unread_badge.dart';
import 'package:bat_talk/services/chat_drafts.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/theme/tg_metrics.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'contact_key_test_helpers.dart';

class _Groups extends GroupService {
  @override
  Future<List<Group>> getUserGroups() async => [
        for (final (id, unread) in [(1, 3), (2, 120), (3, 0)])
          Group(
            id: id,
            groupName: '群$id',
            ownerId: 1,
            memberCount: 2,
            maxMembers: 500,
            isPrivate: false,
            unreadCount: unread,
            createdAt: DateTime(2026, 1, id),
          ),
      ];
}

class _Previews extends GroupPreviewNotifier {
  _Previews() {
    state = {
      1: GroupPreview(sentAt: DateTime(2026, 3, 4), sender: '小明', text: '你好'),
      2: GroupPreview(sentAt: DateTime(2026, 3, 5), isMine: true, text: 'x' * 200),
      3: null,
    };
  }
}

class _Muted extends LocalGroupSetNotifier {
  _Muted() : super('muted_groups', userId: 1) {
    state = {2};
  }
}

class _NoChats extends ConversationsNotifier {
  _NoChats() : super(MessageService());
  @override
  Future<List<Conversation>> fetchConversations() async => [];
}

void main() {
  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('bat_talk_ub')).path);
    await initializeDateFormatting('zh_CN');
  });
  setUp(() async {
    mockPlugins();
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    await openMemoryBox(AppConfig.userBox);
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox('chat_local_state');
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    await Hive.close();
  });

  Finder pill(String label) =>
      find.ancestor(of: find.text(label), matching: find.byType(Container)).first;
  Color colorOf(WidgetTester tester, String label) =>
      (tester.widget<Container>(pill(label)).decoration! as BoxDecoration).color!;

  testWidgets('一位数正圆、多位数胶囊、99+、免打扰灰色、没有未读不占位', (tester) async {
    final theme = AppSkin.classicBlueTheme();
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: const Column(mainAxisSize: MainAxisSize.min, children: [
        UnreadBadge(count: 0),
        UnreadBadge(count: 3),
        UnreadBadge(count: 14, muted: true),
        UnreadBadge(count: 99),
        UnreadBadge(count: 100),
      ]),
    ));
    expect(tester.getSize(find.byType(UnreadBadge).first), Size.zero);
    expect(tester.getSize(pill('3')), const Size.square(UnreadBadge.size));
    expect(tester.getSize(pill('14')).width, greaterThan(UnreadBadge.size));
    expect(find.text('99'), findsOneWidget);
    expect(find.text('99+'), findsOneWidget);
    expect(colorOf(tester, '3'), theme.colorScheme.primary);
    expect(colorOf(tester, '14'), isNot(theme.colorScheme.primary));
    expect(tester.widget<Text>(find.text('3')).style!.color, Colors.white);
  });

  for (final desktop in [false, true]) {
    for (final (name, theme) in [
      ('经典蓝', AppSkin.classicBlueTheme()),
      ('夜间', AppSkin.classicNightTheme()),
      ('旧版式', AppSkin.modernBusinessLightTheme()),
    ]) {
      testWidgets('群列表行：$name，${desktop ? '电脑' : '手机'}', (tester) async {
        // 草稿按账号存，要有登录的账号
        await SignalProtocolService().initialize(userId: 1, deviceId: 'd');
        addTearDown(() => SignalProtocolService().endSession(1));
        DesktopLayout.debugOverride = desktop;
        tester.view.physicalSize = Size(desktop ? 340 : 390, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(ProviderScope(
          overrides: [
            conversationsProvider.overrideWith((ref) => _NoChats()),
            groupServiceProvider.overrideWithValue(_Groups()),
            groupPreviewProvider.overrideWith((ref) => _Previews()),
            groupMuteProvider.overrideWith((ref) => _Muted()),
            userIdProvider.overrideWithValue(1),
          ],
          child: MaterialApp(theme: theme, home: const ConversationsTab()),
        ));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);

        // 发送者一行，内容一行
        expect(find.text('小明'), findsOneWidget);
        expect(find.text('你好'), findsOneWidget);
        expect(tester.getRect(find.text('小明')).bottom,
            lessThanOrEqualTo(tester.getRect(find.text('你好')).top + 0.5));
        expect(find.text('2 人'), findsOneWidget); // 只有没有消息的那个群
        // 时间在上，未读数在下，对着发送者和内容两行的中间
        final badge = tester.getRect(pill('3'));
        expect(badge.top, greaterThan(tester.getRect(find.text('03-04')).bottom - 1));
        expect((badge.center.dy - tester.getRect(find.text('你好')).top).abs(),
            lessThan(2));
        expect(badge.right,
            moreOrLessEquals(tester.getRect(find.text('03-04')).right, epsilon: 1));
        expect(colorOf(tester, '3'), theme.colorScheme.primary);
        expect(colorOf(tester, '99+'), isNot(theme.colorScheme.primary));
        // 有草稿时不显示最后发言人，草稿占两行
        final draft = ChatDrafts.of(SignalProtocolService().currentUserId,
            isGroup: true, id: 1);
        addTearDown(ChatDrafts.clear);
        draft.edit('草稿' * 60);
        await tester.pump();
        await tester.pump();
        expect(find.text('小明'), findsNothing);
        expect(find.text('你好'), findsNothing);
        final shown = find.textContaining('草稿: ', findRichText: true);
        expect(tester.getSize(shown).height,
            moreOrLessEquals(Tg.chatLineHeight * 2, epsilon: 1));
        expect(tester.getSize(find.byType(ChatListRow).first).height,
            Tg.chatRowHeight);
        draft.edit('');
        await tester.pump();
        await tester.pump();
        expect(find.text('小明'), findsOneWidget);
        expect(find.byType(UnreadBadge), findsNWidgets(2), reason: '没有未读的行不放圆标');
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 10)); // AuthService 的定时器
      });
    }
  }
}
