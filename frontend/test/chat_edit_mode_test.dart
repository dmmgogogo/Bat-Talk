// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 手机聊天列表、归档页的多选编辑：进出、勾选、批量已读/归档/删除、部分失败。
import 'dart:async';
import 'dart:io';

import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/chat_list_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/services/chat_drafts.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/home/archived_conversations_screen.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_bottom_nav.dart';
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'chat_home_test_helpers.dart';
import 'contact_key_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final net = NetworkRecorder();
  late HomeData data;
  late Box local;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('chat_edit')).path);
    await initializeDateFormatting('zh_CN');
  });
  setUp(() async {
    HttpOverrides.global = net;
    net.requests.clear();
    await seedHome();
    local = Hive.box('chat_local_state');
    data = HomeData();
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    MessageCacheService.debugAccount = null;
    await Hive.close();
  });

  /// 落盘、清缓存要真实的异步，和测试时钟交替着走。
  Future<void> settle(WidgetTester tester, [int rounds = 8]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<ProviderContainer> show(WidgetTester tester,
      {Size size = const Size(390, 844),
      double scale = 1,
      ThemeData? theme}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(ProviderScope(
      overrides: homeOverrides(data),
      child: MaterialApp(
          theme: theme ?? AppSkin.classicBlueTheme(),
          home: const HomeScreen()),
    ));
    await settle(tester);
    return ProviderScope.containerOf(tester.element(find.byType(HomeScreen)));
  }

  Finder row(DetailTarget target) => find.byWidgetPredicate(
      (w) => w is ChatListRow && w.target == target,
      description: '$target 这一行');
  Finder pill(String label) => find.widgetWithText(TgButton, label);
  bool enabled(WidgetTester tester, String label) =>
      tester.widget<TgButton>(pill(label)).onPressed != null;

  Future<void> tap(WidgetTester tester, Finder finder, [int rounds = 8]) async {
    await tester.tap(finder);
    await settle(tester, rounds);
  }

  Future<void> edit(WidgetTester tester, List<DetailTarget> chosen) async {
    await tap(tester, pill('编辑'));
    for (final target in chosen) {
      await tap(tester, row(target), 1);
    }
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  }

  testWidgets('进出编辑：左上变完成、右上收起、底栏换成三个胶囊；点行是勾选；长按、切页、下拉停用',
      (tester) async {
    await tester.runAsync(
        () => local.put('${prefixOf(kMe)}archived_conversations', [11]));
    final container = await show(tester);
    final before = tester.getTopLeft(find.text('周远'));
    await tap(tester, pill('编辑'));
    expect(pill('编辑'), findsNothing);
    expect(pill('完成'), findsOneWidget);
    expect(find.byIcon(Icons.add_rounded).hitTestable(), findsNothing);
    expect(find.byIcon(Icons.photo_camera_outlined), findsNothing);
    expect(find.byType(SonarBottomNav), findsNothing);
    expect(enabled(tester, '全部已读'), isTrue);
    expect(enabled(tester, '归档'), isFalse);
    expect(enabled(tester, '删除'), isFalse);
    // 行往右让出圆圈，高度位置不动
    expect(tester.getTopLeft(find.text('周远')), before + const Offset(40, 0));
    expect(find.byType(TgCheck), findsNWidgets(5), reason: '归档行没有圆圈');

    await tap(tester, row(kBob));
    expect(find.byType(ChatScreen), findsNothing);
    expect(container.read(chatSelectionProvider(false)), {kBob});
    expect(enabled(tester, '已读'), isFalse, reason: '勾上的没有未读');
    expect(enabled(tester, '归档'), isTrue);
    await tap(tester, row(kAlice));
    expect(enabled(tester, '已读'), isTrue);
    await tap(tester, row(kAlice));
    expect(container.read(chatSelectionProvider(false)), {kBob});

    // 期间来了新消息，已选的不变
    container.read(conversationsProvider.notifier).onNewMessage(
        fromUserId: 7, lastMessage: '在吗', timestamp: 4000000000);
    await settle(tester);
    expect(container.read(chatSelectionProvider(false)), {kBob});

    await tester.longPress(row(kBob));
    await settle(tester);
    expect(find.byKey(const ValueKey('chat_preview_menu')), findsNothing);
    await tester.flingFrom(const Offset(200, 500), const Offset(-200, 0), 900);
    await settle(tester);
    expect(find.byType(ConversationsTab), findsOneWidget);
    final fetches = data.chatFetches;
    await tester.dragFrom(const Offset(200, 400), const Offset(0, 300));
    await settle(tester, 12);
    expect(find.text('搜索'), findsNothing);
    expect(data.chatFetches, fetches, reason: '下拉不刷新');
    await tester.tap(find.text('已归档的聊天'), warnIfMissed: false);
    await settle(tester);
    expect(find.byType(HomeScreen), findsOneWidget);

    // 安卓返回键先退出编辑
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(pill('编辑'), findsOneWidget);
    expect(container.read(chatSelectionProvider(false)), isNull);
    expect(find.byType(SonarBottomNav), findsOneWidget);
    expect(find.byType(TgCheck), findsNothing);
    await close(tester);
  });

  testWidgets('已读：没选时是全部，选了只处理选中的；手动标记的一起清', (tester) async {
    final container = await show(tester);
    int unread(DetailTarget t) => container.read(chatRowProvider(t))!.unread;
    await edit(tester, [kAlice]);
    await tap(tester, pill('已读'));
    expect(unread(kAlice), 0);
    expect(unread(kHike), 5);
    expect(net.requests.where((r) => r.contains('read')), hasLength(1));
    expect(container.read(chatSelectionProvider(false)), isNull, reason: '做完退出');

    await container
        .read(chatFlagsProvider.notifier)
        .setUnreadMark(kBob, true);
    await settle(tester);
    await tap(tester, pill('编辑'));
    await tap(tester, pill('全部已读'));
    expect(container.read(unreadTargetsProvider), isEmpty);
    expect(data.calls, ['read g7']);
    expect(net.requests.where((r) => r.contains('read')), hasLength(1),
        reason: '手动标记的不用上报');
    await close(tester);
  });

  testWidgets('在另一台设备上读过：未读归零时手动标记也去掉', (tester) async {
    final container = await show(tester);
    final flags = container.read(chatFlagsProvider.notifier);
    for (final target in [kAlice, kHike, kBob]) {
      await flags.setUnreadMark(target, true);
    }
    await settle(tester);
    data
      ..chats = [for (final c in data.chats) c.copyWith(unreadCount: 0)]
      ..groups = [
        for (final g in data.groups)
          Group.fromJson({...g.toJson(), 'unread_count': 0})
      ];
    await container.read(conversationsProvider.notifier).refreshQuietly();
    await container.read(groupListProvider.notifier).refreshQuietly();
    await settle(tester);
    // 周远本来就没有未读消息，标记是用户自己加的，留着
    expect(container.read(chatFlagsProvider).unreadMarks, {kBob});
    await close(tester);
  });

  testWidgets('归档几个，归档页里同样多选，换成取消归档', (tester) async {
    final container = await show(tester);
    await edit(tester, [kBob, kHike]);
    await tap(tester, pill('归档'));
    expect(container.read(archivedChatsProvider).items.toSet(), {kBob, kHike});
    await tap(tester, find.text('已归档的聊天'));
    await tap(tester, pill('编辑').hitTestable());
    expect(pill('归档'), findsNothing);
    await tap(tester, row(kBob));
    await tap(tester, pill('取消归档'));
    expect(container.read(archivedChatsProvider).items, [kHike]);
    await close(tester);
  });

  testWidgets('删除私聊：能为双方删除，也能只为我删除；取消什么都不做', (tester) async {
    await show(tester);
    await edit(tester, [kBob, kLong]);
    await tap(tester, pill('删除'));
    expect(find.text('删除 2 个聊天？'), findsOneWidget);
    await tap(tester, find.text('取消'));
    expect(data.calls, isEmpty);
    expect(pill('完成'), findsOneWidget, reason: '还在编辑，勾选没丢');
    await tap(tester, pill('删除'));
    await tester.tap(find.text('为双方删除'));
    await tester.tap(find.text('为双方删除'), warnIfMissed: false); // 连点
    await settle(tester, 30);
    expect(data.calls, ['both 8', 'both 10']);
    expect(row(kBob), findsNothing);
    expect(row(kLong), findsNothing);
    expect(pill('编辑'), findsOneWidget);

    await edit(tester, [kNew]);
    await tap(tester, pill('删除'));
    await tap(tester, find.text('为我删除'), 30);
    expect(data.calls.last, 'me 11');
    await close(tester);
  });

  testWidgets('含群聊：说清会发生什么，退群只退不是我建的，自己的群绝不解散', (tester) async {
    await show(tester);
    await edit(tester, [kBob, kHike, kMine]);
    await tap(tester, pill('删除'));
    expect(find.text('为双方删除'), findsNothing);
    expect(find.textContaining('1 个私聊只为你删除'), findsOneWidget);
    expect(find.textContaining('1 个群可以退出'), findsOneWidget);
    expect(find.textContaining('不会解散也不会退出'), findsOneWidget);
    await tap(tester, find.text('删除并退出群组'), 40);
    expect(data.calls, containsAll(['me 8', 'leave 7']));
    expect(data.calls, isNot(contains('leave 9')));
    expect(data.calls.where((c) => c.startsWith('dissolve')), isEmpty);
    expect(row(kHike), findsNothing);
    expect(row(kMine), findsOneWidget);
    await close(tester);
  });

  testWidgets('含群聊，选不退群：群留在列表里，只清除记录', (tester) async {
    await show(tester);
    await edit(tester, [kHike]);
    await tap(tester, pill('删除'));
    await tap(tester, find.text('删除，不退群'), 40);
    expect(data.calls.where((c) => c.startsWith('leave')), isEmpty);
    expect(local.get('group_cleared_before_${kMe}_7'), 56);
    expect(row(kHike), findsOneWidget);
    await close(tester);
  });

  testWidgets('部分失败：说明是哪几个，成功的不回滚，失败的留着勾选', (tester) async {
    data
      ..failing.add(8)
      ..failingGroups.add(7);
    final container = await show(tester);
    await edit(tester, [kBob, kLong, kHike]);
    await tap(tester, pill('删除'));
    await tap(tester, find.text('删除并退出群组'), 40);
    expect(find.text('2 个聊天没有删除成功'), findsOneWidget);
    expect(find.textContaining('周末登山小队、周远'), findsOneWidget);
    await tap(tester, find.text('好'));
    expect(row(kLong), findsNothing);
    expect(container.read(chatSelectionProvider(false)), {kBob, kHike});
    await close(tester);
  });

  testWidgets('删除途中点通知去了别的页，又有失败的：不重新打开编辑，底栏还在', (tester) async {
    data
      ..hold = Completer<void>()
      ..failing.add(8);
    final container = await show(tester);
    await edit(tester, [kBob, kLong]);
    await tap(tester, pill('删除'));
    await tap(tester, find.text('为我删除'));
    container.read(friendsTabIntentProvider.notifier).state =
        FriendsTabIntent(FriendsTab.list);
    await settle(tester);
    expect(container.read(chatSelectionProvider(false)), isNull);
    data.hold!.complete();
    await settle(tester, 30);
    await tap(tester, find.text('好'));
    expect(container.read(chatSelectionProvider(false)), isNull);
    expect(find.byType(SonarBottomNav), findsOneWidget);
    await tap(tester, find.text('聊天'));
    expect(pill('编辑'), findsOneWidget);
    await close(tester);
  });

  testWidgets('滑走的动画中点「编辑」不算；在别的页上底栏一直在', (tester) async {
    final container = await show(tester);
    // 往右滑去通话页，「编辑」跟着页面往右走，还在屏幕里
    await tester.flingFrom(const Offset(150, 500), const Offset(130, 0), 900);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    final at = tester.getCenter(pill('编辑'));
    expect(at.dx, inExclusiveRange(50, 390));
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 10));
    expect(container.read(chatSelectionProvider(false)), isNull);
    await settle(tester);
    expect(find.byType(SonarBottomNav), findsOneWidget);
    expect(find.byType(ConversationsTab), findsNothing);
    // 就算状态被别处打开，别的页上也不收底栏
    container.read(chatSelectionProvider(false).notifier).state = {kBob};
    await settle(tester);
    expect(find.byType(SonarBottomNav), findsOneWidget);
    await close(tester);
  });

  testWidgets('勾上的会话都没了：「已读」禁用，不变成全部已读', (tester) async {
    final container = await show(tester);
    await edit(tester, [kAlice]);
    expect(enabled(tester, '已读'), isTrue);
    data.chats.removeWhere((c) => c.id == 7);
    await container.read(conversationsProvider.notifier).refreshQuietly();
    await settle(tester);
    expect(pill('全部已读'), findsNothing);
    expect(enabled(tester, '已读'), isFalse);
    expect(enabled(tester, '删除'), isFalse);
    expect(container.read(chatRowProvider(kHike))!.unread, 5);
    await close(tester);
  });

  testWidgets('请求没回来时重复点无效；显示进度，停止后剩下的留着勾选', (tester) async {
    data.hold = Completer<void>();
    final container = await show(tester);
    await edit(tester, [kBob, kLong, kNew]);
    final at = tester.getCenter(pill('删除'));
    await tap(tester, pill('删除'));
    await tap(tester, find.text('为我删除'));
    expect(find.text('1/3'), findsOneWidget);
    await tester.tapAt(at);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.text('1/3'), findsOneWidget, reason: '点外面、返回键都关不掉');
    expect(data.calls, ['me 8']);
    await tap(tester, find.text('停止'));
    expect(find.text('正在停止…'), findsOneWidget);
    data.hold!.complete();
    await settle(tester, 30);
    expect(data.calls, ['me 8'], reason: '停止后不再发');
    expect(container.read(chatSelectionProvider(false)), {kLong, kNew});
    expect(find.text('已处理 1 个聊天'), findsOneWidget);
    // 提示条在胶囊上面
    expect(tester.getRect(find.text('已处理 1 个聊天')).bottom,
        lessThan(tester.getRect(pill('删除')).top));
    await close(tester);
  });

  testWidgets('断网：第一个连接错误就停，剩下的算失败留着勾选；群列表只刷新一次', (tester) async {
    data.offlineFrom = 1;
    final container = await show(tester);
    await edit(tester, [kBob, kLong, kHike, kNew]);
    await tap(tester, pill('删除'));
    final fetches = data.groupFetches;
    await tap(tester, find.text('删除并退出群组'), 40);
    expect(data.calls, hasLength(2));
    expect(find.text('3 个聊天没有删除成功'), findsOneWidget);
    expect(container.read(chatSelectionProvider(false)), hasLength(3));
    expect(data.groupFetches, fetches + 1);
    await close(tester);
  });

  testWidgets('批量途中登出：不再往下删，不报错', (tester) async {
    data.hold = Completer<void>();
    await show(tester);
    await edit(tester, [kBob, kLong]);
    await tap(tester, pill('删除'));
    await tap(tester, find.text('为我删除'));
    await tester.pumpWidget(const SizedBox());
    MessageCacheService.debugAccount = null;
    data.hold!.complete();
    await settle(tester, 20);
    expect(data.calls, ['me 8']);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('归档页里删除途中退出这一页：草稿、缓存、归档标记照样清', (tester) async {
    await tester.runAsync(
        () => local.put('${prefixOf(kMe)}archived_conversations', [8]));
    data.hold = Completer<void>();
    final container = await show(tester);
    final draft = ChatDrafts.of(SignalProtocolService().currentUserId,
        isGroup: false, id: 8)
      ..edit('写了一半');
    await tap(tester, find.text('已归档的聊天'));
    await tester.longPress(row(kBob));
    await settle(tester);
    await tap(tester, find.text('删除'));
    await tap(tester, find.text('仅为我删除'));
    await tester.pageBack();
    await settle(tester, 20);
    expect(find.byType(ArchivedConversationsScreen), findsNothing);
    data.hold!.complete();
    await settle(tester, 30);
    expect(draft.text, isEmpty);
    expect(container.read(chatFlagsProvider).archivedConversations, isEmpty);
    expect(await tester.runAsync(() => MessageCacheService().getChatMessages(8)),
        isEmpty);
    await close(tester);
  });

  testWidgets('读屏能听到勾没勾上', (tester) async {
    final handle = tester.ensureSemantics();
    await show(tester);
    await edit(tester, [kBob]);
    for (final (target, checked) in [(kBob, true), (kAlice, false)]) {
      expect(
          tester.getSemantics(row(target)),
          isSemantics(
              hasCheckedState: true, isChecked: checked, hasTapAction: true),
          reason: '$target');
    }
    handle.dispose();
    await close(tester);
  });

  testWidgets('小屏、大字号、夜间不溢出', (tester) async {
    for (final theme in [
      AppSkin.classicBlueTheme(),
      AppSkin.classicNightTheme()
    ]) {
      for (final (size, scale) in [
        (const Size(375, 667), 1.0),
        (const Size(320, 568), 2.0),
        (const Size(667, 375), 1.0),
      ]) {
        await show(tester, size: size, scale: scale, theme: theme);
        await edit(tester, [kAlice, kHike].where((t) => row(t).hitTestable().evaluate().isNotEmpty).toList());
        await tap(tester, pill('删除'));
        expect(tester.takeException(), isNull, reason: '$size $scale');
        await close(tester);
      }
    }
  });

  testWidgets('电脑没有编辑', (tester) async {
    DesktopLayout.debugOverride = true;
    await show(tester, size: const Size(1100, 720));
    expect(find.text('编辑'), findsNothing);
    expect(find.byIcon(Icons.edit_square), findsOneWidget);
    await close(tester);
  });
}
