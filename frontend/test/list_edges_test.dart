// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 聊天、联系人、通话三个列表页：标题、搜索框、头像、时间、分隔线都贴着同一条左右边线。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/user_profile.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/call_history_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/group_preview_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/providers/user_provider.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_metrics.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_search_field.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'contact_key_test_helpers.dart';

final now = DateTime.now();
const names = ['产品讨论组', '城南读书会活动报名通知群名字很长很长', '周末爬山', '家人', '读书会', '新建的群'];
class FakeGroups extends GroupService {
  @override
  Future<List<Group>> getUserGroups() async => [
        for (var i = 0; i < 6; i++)
          Group(id: i + 1, groupName: names[i], ownerId: 1, memberCount: 2 + i, maxMembers: 500,
            isPrivate: false, unreadCount: [3, 14, 0, 128, 7, 0][i], myRole: GroupRole.member,
            createdAt: now.subtract(Duration(days: i)),
            lastMessageAt: i == 5 ? null : now.subtract(Duration(hours: [0, 1, 26, 80, 300][i]))),
      ];
}
class FakePreviews extends GroupPreviewNotifier {
  FakePreviews() {
    DateTime at(int h) => now.subtract(Duration(hours: h));
    state = {
      1: GroupPreview(sentAt: at(0), sender: '小明', text: '今天下午三点开会，记得带上昨天改好的那份原型文档，我们一起过'),
      2: GroupPreview(sentAt: at(1), sender: '小林', text: '活动安排 2026-12-22 23:40'),
      3: GroupPreview(sentAt: at(26), isMine: true, messageType: AppConfig.messageTypeImage, text: ''),
      4: GroupPreview(sentAt: at(80), sender: '阿青'),
      5: GroupPreview(sentAt: at(300), notice: '{"action":"joined","name":"阿青"}'),
      6: null,
    };
  }
}
class FakeMuted extends LocalGroupSetNotifier {
  FakeMuted() : super('muted_groups', userId: 1) { state = {2, 4}; }
}
class FakeConvs extends ConversationsNotifier {
  FakeConvs() : super(MessageService());
  @override
  Future<List<Conversation>> fetchConversations() async => [
        for (var i = 0; i < 6; i++)
          Conversation(id: i + 1, contactUserId: 100 + i, contactUsername: 'u$i',
            contactDisplayName: ['Alice', '小红', 'Bob', '名字很长很长很长很长很长很长的朋友', '阿青', '归档的人'][i],
            lastMessage: ['晚上一起吃饭吗？', '[图片]', '好的', '今天下午三点开会，记得带上昨天改好的那份原型文档', '[加密消息]', 'x'][i],
            lastMessageType: 1, unreadCount: [1, 23, 0, 100, 0, 5][i],
            lastActiveAt: now.subtract(Duration(hours: i * 20)).millisecondsSinceEpoch ~/ 1000),
      ];
}
class FakeCalls extends CallHistoryNotifier {
  FakeCalls() { state = data; }
  static final data = CallHistory(ready: true, records: [
    for (final (i, (who, incoming, outcome, seconds)) in const [
      (100, true, CallOutcome.noAnswer, 0), (100, true, CallOutcome.noAnswer, 0), (101, false, CallOutcome.connected, 754),
      (102, true, CallOutcome.connected, 63), (103, false, CallOutcome.noAnswer, 0), (101, true, CallOutcome.declined, 0),
    ].indexed)
      CallRecord(messageId: 100 - i, contactId: who, incoming: incoming, outcome: outcome, seconds: seconds,
        sentAt: now.subtract(Duration(minutes: i < 2 ? i : i * 600)).millisecondsSinceEpoch ~/ 1000),
  ]);
  @override
  set state(CallHistory v) => super.state = data;
}
class FakeProfile extends UserProfileNotifier {
  @override
  Future<void> loadProfile() async => state = AsyncValue.data(UserProfile(userId: 1, username: 'alice', nickname: '阿狸', avatarUrl: '', phoneNumber: '13800000000', createdAt: 1700000000, lastLoginAt: 1700000000));
}
class FakeFriends extends FriendService {
  @override
  Future<List<Friend>> getFriendList() async => [
        for (final (i, name) in const ['Alice', '小红', 'Bob', '周航'].indexed)
          Friend(
              userId: 100 + i,
              username: 'u$i',
              nickname: name,
              status: FriendStatus.accepted,
              isInitiator: false,
              isOnline: i == 0,
              lastSeenAt: now.subtract(Duration(hours: i * 3)),
              createdAt: now),
      ];
  @override
  Future<List<Friend>> getPendingRequests() async => [
        Friend(
            userId: 200,
            username: 'chenmo',
            nickname: '陈默',
            status: FriendStatus.pending,
            isInitiator: false,
            createdAt: now),
      ];
}
class FakePinned extends LocalGroupSetNotifier {
  FakePinned() : super('pinned_groups', userId: 1) { state = {1}; }
}

List<Override> listOverrides() => [
      groupServiceProvider.overrideWithValue(FakeGroups()),
      groupPreviewProvider.overrideWith((ref) => FakePreviews()),
      groupMuteProvider.overrideWith((ref) => FakeMuted()),
      groupPinProvider.overrideWith((ref) => FakePinned()),
      conversationsProvider.overrideWith((ref) => FakeConvs()),
      friendServiceProvider.overrideWithValue(FakeFriends()),
      userIdProvider.overrideWithValue(1),
      callHistoryProvider.overrideWith((ref) => FakeCalls()),
      userProfileProvider.overrideWith((ref) => FakeProfile()),
    ];

Future<void> prepareLists() async {
  Hive.init((await Directory.systemTemp.createTemp('bat_talk_edges')).path);
  await initializeDateFormatting('zh_CN');
  DesktopLayout.debugOverride = true;
  await LocalStore.init();
  DesktopLayout.debugOverride = null;
}

Future<void> openListBoxes() async {
  mockPlugins();
  MessageCacheService.debugAccount = 'dev_u1_';
  await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
  for (final b in [
    AppConfig.userBox,
    AppConfig.keysBox,
    AppConfig.sessionsBox,
    'chat_local_state',
    'sync_state'
  ]) {
    await openMemoryBox(b);
  }
  await Hive.box('chat_local_state').putAll({
    'dev_u1_archived_conversations': [6],
    'dev_u1_archived_groups': [5],
    'dev_u1_pinned_conversations': [2],
  });
}

Future<void> closeListBoxes() async {
  DesktopLayout.debugOverride = null;
  DesktopNav.current.value = null;
  MessageCacheService.debugAccount = null;
  await Hive.close();
}

Future<void> settleLists(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(prepareLists);
  setUp(openListBoxes);
  tearDown(closeListBoxes);

  for (final (name, theme) in [
    ('经典蓝', AppSkin.classicBlueTheme()),
    ('夜间', AppSkin.classicNightTheme()),
  ]) {
    // 列表一栏的左边、宽度，行的左右边距，顶栏按钮的右边距
    for (final (desktop, origin, width, side, headerSide) in [
      (false, 0.0, 390.0, 16.0, 16.0),
      (true, 8.0, 316.0, 10.0, 14.0),
    ]) {
      testWidgets('$name 桌面=$desktop：三个列表页对齐同一条边线', (tester) async {
        DesktopLayout.debugOverride = desktop;
        tester.view.physicalSize = Size(desktop ? 1100 : width, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(ProviderScope(
            overrides: listOverrides(),
            child: MaterialApp(theme: theme, home: const HomeScreen())));
        await settleLists(tester);
        final start = origin + side, right = origin + width - side;
        final buttonRight = origin + width - headerSide;

        void same(Finder f, {double? left, double? to}) {
          expect(f, findsWidgets);
          for (final e in f.evaluate()) {
            final rect = tester.getRect(find.byWidget(e.widget).first);
            if (left != null) {
              expect(rect.left, moreOrLessEquals(left, epsilon: 0.6),
                  reason: '${e.widget}');
            }
            if (to != null) {
              expect(rect.right, moreOrLessEquals(to, epsilon: 0.6),
                  reason: '${e.widget}');
            }
          }
        }

        /// [full] 是允许分隔线从左画到右的行，按名字认。
        void dividers([Set<String> full = const {}]) {
          final all = find.byType(Divider).hitTestable();
          expect(all, findsWidgets);
          final seen = <String>{};
          for (final e in all.evaluate()) {
            final d = e.widget as Divider;
            if (d.indent == 0) {
              expect(d.endIndent, 0);
              final row = e.findAncestorWidgetOfExactType<ChatRowFrame>();
              expect(row, isNotNull, reason: '只有聊天列表的行可以');
              seen.add(row!.name);
              continue;
            }
            expect(d.endIndent, desktop ? 0 : side);
            expect(d.indent, greaterThan(side));
          }
          // 电脑上没有置顶区的底色，每条都从文字开始
          expect(seen, desktop ? isEmpty : full);
        }

        // 名字左边第一个是头像；时间按字号认
        final times = find.byWidgetPredicate((w) =>
            w is Text &&
            w.style?.fontSize == Tg.chatTime &&
            w.style?.height == 1.2 &&
            RegExp(r'\d|天|周').hasMatch(w.data ?? ''));
        Finder avatarsIn(Finder rows) =>
            find.descendant(of: rows, matching: find.byType(SkinAvatar));
        // 标题居中
        void title(String s) => expect(
            tester
                .getCenter(find.descendant(
                    of: find.byType(TgHeader), matching: find.text(s)))
                .dx,
            moreOrLessEquals(origin + width / 2, epsilon: 1));
        Finder button(String tip) => desktop
            ? find.ancestor(
                of: find.byTooltip(tip), matching: find.byType(TgButton))
            : find.descendant(
                of: find.byTooltip(tip), matching: find.byType(Material));

        // 电脑的标签条只有图标
        Finder tab(String s) =>
            desktop ? find.byTooltip(s) : find.text(s).last;

        title('聊天');
        same(button('新建对话'), to: buttonRight);
        expect(find.byType(TgSegments), findsNothing,
            reason: '聊天列表没有筛选');
        if (!desktop) {
          // 手机上收在顶栏后面，拉出来
          await tester.drag(
              find.byType(CustomScrollView).first, const Offset(0, 80));
          await settleLists(tester);
        }
        same(find.byType(SonarSearchField), left: start, to: right);
        if (!desktop) {
          same(
              find.ancestor(
                  of: find.byIcon(Icons.archive_rounded),
                  matching: find.byType(Container)).first,
              left: start);
        }
        same(avatarsIn(find.byType(ChatListRow)), left: start);
        same(find.descendant(of: find.byType(ChatListRow), matching: times),
            to: right);
        // 归档行，和置顶区的最后一行
        final lastPinned = tester
            .widgetList<ChatRowFrame>(find.byType(ChatRowFrame))
            .lastWhere((r) => r.pinned)
            .name;
        dividers({'已归档的聊天', lastPinned});

        await tester.tap(find.text('已归档的聊天'));
        await settleLists(tester);
        final archived = tester.getRect(find.byType(ChatListRow).last);
        // 电脑边距比图标自带的留白还小 1
        same(find.byIcon(Icons.unarchive_outlined),
            to: archived.right - (desktop ? 11 : side));
        await tester.tap(find.byTooltip('Back'));
        await settleLists(tester);

        await tester.tap(tab('通话'));
        await settleLists(tester);
        same(button('新通话'), to: buttonRight);
        final calls = find.byIcon(Icons.info_outline);
        same(calls, to: desktop ? right - 1 : right);
        same(
            avatarsIn(find.ancestor(
                of: calls.first, matching: find.byType(InkWell)).last),
            left: origin + Tg.personLeft);
        dividers();

        await tester.tap(tab('联系人'));
        await settleLists(tester);
        title('联系人');
        same(find.byType(SonarSearchField), left: start, to: right);
        same(button('添加好友'), to: buttonRight);
        final more = find.byIcon(Icons.more_horiz);
        desktop ? expect(more, findsNothing) : same(more, to: right);
        same(
            avatarsIn(find.ancestor(
                of: find.text('小红'), matching: find.byType(InkWell)).first),
            left: origin + Tg.personLeft);
        dividers();
        await tester.tap(find.text('新的好友'));
        await settleLists(tester);
        if (desktop) {
          same(find.ancestor(of: find.text('陈'), matching: find.byType(SkinAvatar)),
              left: origin + 16);
        } else {
          same(find.byType(TgCard), left: side, to: right);
        }

        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 70));
      });
    }
  }
}
