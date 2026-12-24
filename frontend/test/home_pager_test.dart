// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 手机首页四个标签左右滑动：顺序、跟手、底栏同步、状态保留、和页面内手势不冲突。
import 'dart:async';

import 'dart:io';

import 'package:bat_talk/ui/screens/call/phone_call.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/call_mini_window.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/ui/screens/friends/friends_screen.dart';
import 'package:bat_talk/ui/screens/home/calls_tab.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/screens/home/home_pager.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/screens/profile/profile_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_bottom_nav.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'chat_home_test_helpers.dart';

const _width = 390.0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final net = NetworkRecorder();
  late HomeData data;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('home_pager')).path);
    await initializeDateFormatting('zh_CN');
  });
  setUp(() async {
    HttpOverrides.global = net;
    await seedHome();
    data = HomeData();
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    MessageCacheService.debugAccount = null;
    await Hive.close();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<ProviderContainer> show(WidgetTester tester,
      {Size size = const Size(_width, 844)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: homeOverrides(data),
      child: MaterialApp(
          theme: AppSkin.classicBlueTheme(), home: const HomeScreen()),
    ));
    await settle(tester);
    return ProviderScope.containerOf(tester.element(find.byType(HomeScreen)));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  }

  SonarBottomNav nav(WidgetTester tester) =>
      tester.widget(find.byType(SonarBottomNav));
  double left(WidgetTester tester, Type page) =>
      tester.getTopLeft(find.byType(page, skipOffstage: false)).dx;

  testWidgets('有通话小窗时，安卓在首页按返回回到通话页，不退出应用；没有时照常', (tester) async {
    await show(tester);
    final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    bool canLeave() => tester
        .widgetList<PopScope>(find.ancestor(
            of: find.byType(HomePages),
            matching: find.byWidgetPredicate((w) => w is PopScope)))
        .every((w) => w.canPop);
    expect(canLeave(), isTrue);
    final call = PhoneCall(contactId: 9, contactName: 'Bob', isOutgoing: false);
    unawaited(call.open(nav).$2);
    await settle(tester);
    CallService().debugEmit(CallStateEvent(state: CallState.connected));
    await settle(tester);
    call.minimize();
    await settle(tester);
    expect(find.byType(CallMiniWindow), findsOneWidget);
    expect(canLeave(), isFalse);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(CallScreen), findsOneWidget);
    expect(find.byType(CallMiniWindow), findsNothing);
    CallService().debugEmit(CallStateEvent(state: CallState.ended));
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(canLeave(), isTrue);
    await close(tester);
  });

  testWidgets('按底栏的顺序一页一页滑，两头滑不动；滑动时四页都不重新请求', (tester) async {
    await show(tester);
    expect(find.byType(ConversationsTab), findsOneWidget);
    final before = (data.chatFetches, data.groupFetches, data.friendFetches);
    net.requests.clear();
    Future<void> swipe(double dx) async {
      await tester.flingFrom(const Offset(_width / 2, 500), Offset(dx, 0), 900);
      await settle(tester);
    }

    for (final (dx, page, index) in [
      (-200.0, ProfileScreen, 3),
      (-200.0, ProfileScreen, 3),
      (200.0, ConversationsTab, 2),
      (200.0, CallsTab, 1),
      (200.0, FriendsScreen, 0),
      (200.0, FriendsScreen, 0),
      (-200.0, CallsTab, 1),
      (-200.0, ConversationsTab, 2),
    ]) {
      await swipe(dx);
      expect(find.byType(page), findsOneWidget, reason: '$page');
      expect(nav(tester).currentIndex, index);
      expect(nav(tester).position, isNull, reason: '停下之后不再跟手');
      expect(left(tester, page), 0);
    }
    expect((data.chatFetches, data.groupFetches, data.friendFetches), before);
    expect(net.requests, isEmpty);
    await close(tester);
  });

  testWidgets('跟手：页面和选中块都按手指走的比例移动；不到一半松手弹回', (tester) async {
    await show(tester);
    final finger = await tester.startGesture(const Offset(300, 500));
    await finger.moveBy(const Offset(-30, 0)); // 过了起滑的距离才开始算
    await tester.pump();
    final start = nav(tester).position ?? 2;
    await finger.moveBy(const Offset(-_width / 4, 0));
    await tester.pump();
    expect(nav(tester).position, closeTo(start + 0.25, 0.001));
    expect(left(tester, ConversationsTab),
        closeTo(-(nav(tester).position! - 2) * _width, 0.5));
    expect(left(tester, ProfileScreen),
        closeTo((3 - nav(tester).position!) * _width, 0.5));
    await tester.pump(const Duration(milliseconds: 300));
    await finger.up();
    await settle(tester);
    expect(nav(tester).currentIndex, 2);
    expect(left(tester, ConversationsTab), 0);
    await close(tester);
  });

  testWidgets('松手后动画没停又拖回原页：页面和底栏一致，也不算到过那一页', (tester) async {
    await show(tester);
    for (final (dx, back) in [(-200.0, 2), (200.0, 2)]) {
      await tester.flingFrom(const Offset(_width / 2, 500), Offset(dx, 0), 900);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60)); // 还没停
      expect(nav(tester).position, isNotNull);
      await tester.flingFrom(
          const Offset(_width / 2, 500), Offset(-dx, 0), 900);
      await settle(tester);
      expect(nav(tester).position, isNull);
      expect(nav(tester).currentIndex, back);
      expect(left(tester, ConversationsTab), 0);
      expect(find.byType(ProfileScreen), findsNothing);
      expect(find.byType(CallsTab), findsNothing);
    }
    await close(tester);
  });

  testWidgets('反向拖回时不通知到过别的页，停下才通知', (tester) async {
    final seen = <int>[];
    final pager = HomePager(
        vsync: tester, initial: 1, count: 4, onSelected: seen.add);
    addTearDown(pager.dispose);
    pager
      ..dragStart()
      ..dragBy(0.6)
      ..dragEnd(900); // 往第 0 页去
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(pager.page, lessThan(0.5));
    expect(seen, isEmpty, reason: '还没停下');
    pager
      ..dragStart()
      ..dragBy(-0.6)
      ..dragEnd(-900);
    await tester.pumpAndSettle();
    expect(pager.page, 1);
    expect(seen, isEmpty);
    pager
      ..dragStart()
      ..dragBy(0.6)
      ..dragEnd(900);
    await tester.pumpAndSettle();
    expect(seen, [0]);
  });

  testWidgets('翻页途中点一下屏幕：接着翻完，不弹回去', (tester) async {
    await show(tester);
    await tester.flingFrom(const Offset(150, 500), const Offset(130, 0), 900);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    await tester.tapAt(const Offset(200, 600));
    await settle(tester);
    expect(nav(tester).currentIndex, 1);
    expect(left(tester, CallsTab), 0);
    await close(tester);
  });

  testWidgets('点底栏直接切换；滚动位置留着', (tester) async {
    data.chats = [
      for (var i = 0; i < 4; i++) ...HomeData().chats.map((c) => c.copyWith(
            id: c.id + i * 100,
            contactUserId: c.contactUserId + i * 100,
          ))
    ];
    await show(tester);
    await tester.dragFrom(const Offset(200, 600), const Offset(0, -300));
    await settle(tester);
    double offset() => tester
        .state<ScrollableState>(find
            .descendant(
                of: find.byType(ConversationsTab, skipOffstage: false),
                matching: find.byType(Scrollable, skipOffstage: false))
            .first)
        .position
        .pixels;
    final was = offset();
    expect(was, greaterThan(100));
    await tester.tap(find.descendant(
        of: find.byType(SonarBottomNav), matching: find.text('联系人')));
    await tester.pump();
    expect(left(tester, FriendsScreen), 0, reason: '不从中间几页滑过去');
    await settle(tester);
    await tester.tap(find.descendant(
        of: find.byType(SonarBottomNav), matching: find.text('聊天')));
    await settle(tester);
    expect(offset(), was);
    await close(tester);
  });

  testWidgets('手势不冲突：上下滚动、长按不会翻页；好友请求页右滑先回好友列表，左滑到通话',
      (tester) async {
    await show(tester);
    await tester.dragFrom(const Offset(200, 600), const Offset(12, -200));
    await settle(tester);
    expect(nav(tester).currentIndex, 2);
    await tester.longPress(find.byType(ChatListRow).last);
    await settle(tester);
    expect(find.byKey(const ValueKey('chat_preview_menu')), findsOneWidget);
    // 弹层开着时滑不动后面的页
    await tester.dragFrom(const Offset(4, 300), const Offset(300, 0));
    await settle(tester);
    expect(nav(tester).currentIndex, 2);
    if (find.byKey(const ValueKey('chat_preview_menu')).evaluate().isNotEmpty) {
      await tester.tapAt(const Offset(4, 400));
      await settle(tester);
    }

    await tester.tap(find.text('联系人'));
    await settle(tester);
    Future<void> openRequests() async {
      await tester.tap(find.text('新的好友').first);
      await settle(tester);
      expect(find.byTooltip('Back'), findsOneWidget);
    }

    await openRequests();
    await tester.dragFrom(const Offset(100, 500), const Offset(250, 0));
    await settle(tester);
    expect(nav(tester).currentIndex, 0);
    expect(find.byTooltip('Back'), findsNothing);
    await openRequests();
    await tester.dragFrom(const Offset(350, 500), const Offset(-300, 0));
    await settle(tester);
    expect(nav(tester).currentIndex, 1);
    expect(find.byType(CallsTab), findsOneWidget);
    await close(tester);
  });

  testWidgets('电脑上不能滑动切页', (tester) async {
    DesktopLayout.debugOverride = true;
    await show(tester, size: const Size(1100, 720));
    await tester.flingFrom(const Offset(200, 500), const Offset(-150, 0), 900);
    await settle(tester);
    expect(find.byType(ConversationsTab), findsOneWidget);
    expect(find.byType(ProfileScreen), findsNothing);
    await close(tester);
  });
}
