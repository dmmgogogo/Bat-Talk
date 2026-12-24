// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 聊天列表长按：预览和菜单。预览只读本机缓存，不发请求、不动未读和草稿。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/chat_list_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/services/chat_drafts.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/home/archived_conversations_screen.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/chat_preview_menu.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/unread_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'chat_home_test_helpers.dart';
import 'contact_key_test_helpers.dart';

final _menu = find.byKey(const ValueKey('chat_preview_menu'));
final _card = find.byKey(const ValueKey('chat_preview_card'));
Finder _inMenu(String label) =>
    find.descendant(of: _menu, matching: find.text(label));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final net = NetworkRecorder();
  late HomeData data;
  late Box local;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('chat_preview')).path);
    await initializeDateFormatting('zh_CN');
  });
  setUp(() async {
    HttpOverrides.global = net;
    await seedHome();
    local = Hive.box('chat_local_state');
    data = HomeData();
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    MessageCacheService.debugAccount = null;
    ChatDrafts.clear();
    await Hive.close();
  });

  Future<ProviderContainer> show(WidgetTester tester,
      {Size size = const Size(390, 844),
      double scale = 1,
      ThemeData? theme,
      Widget home = const ConversationsTab()}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(ProviderScope(
      overrides: homeOverrides(data),
      child: MaterialApp(theme: theme ?? AppSkin.classicBlueTheme(), home: home),
    ));
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.byWidget(home)));
  }

  Finder row(DetailTarget target) => find.byWidgetPredicate(
      (w) => w is ChatListRow && w.target == target,
      description: '$target 这一行');

  /// 解群消息、写盘要真实的异步，和测试时钟交替着走。
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester, DetailTarget target) async {
    await tester.longPress(row(target));
    await settle(tester);
  }

  Future<void> tapReal(WidgetTester tester, Finder finder) async {
    await tester.runAsync(() async {
      await tester.tap(finder);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  }

  testWidgets('长按有震动，松手后停留；里面是真实气泡，停在最新处，能往上滑；点空白收回',
      (tester) async {
    final haptics = <Object?>[];
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') haptics.add(call.arguments);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await show(tester);
    final finger = await tester.startGesture(tester.getCenter(row(kAlice)));
    await tester.pump(const Duration(milliseconds: 600));
    await settle(tester);
    expect(_menu, findsOneWidget);
    expect(haptics, isNotEmpty);
    await finger.up();
    await tester.pumpAndSettle();
    expect(_menu, findsOneWidget, reason: '松手后停留');

    final newest = find.descendant(of: _card, matching: find.text('那我先把车票订了'));
    expect(newest.hitTestable(), findsNothing, reason: '气泡点不了，点到的是卡片');
    expect(tester.getRect(_card).contains(tester.getCenter(newest)), isTrue);
    expect(find.descendant(of: _card, matching: find.byType(ChatMessageBubble)),
        findsWidgets);
    final before = tester.getCenter(newest).dy;
    await tester.drag(_card, const Offset(0, 40));
    await tester.pumpAndSettle();
    expect(tester.getCenter(newest).dy, greaterThan(before + 15));

    await tester.tapAt(const Offset(4, 400));
    await tester.pumpAndSettle();
    expect(_menu, findsNothing);
    expect(find.byType(ChatScreen), findsNothing);
    await close(tester);
  });

  testWidgets('预览期间没有任何请求，不清未读、不动草稿、不算正在看；进聊天才会', (tester) async {
    final container = await show(tester);
    final draft = ChatDrafts.of(SignalProtocolService().currentUserId,
        isGroup: false, id: 7)
      ..edit('没写完的');
    net.requests.clear();
    data.sync.calls.clear();
    final fetches = (data.chatFetches, data.groupFetches, data.friendFetches);
    for (final target in [kAlice, kHike, kBob]) {
      final unread = container.read(chatRowProvider(target))!.unread;
      final box = Hive.box(target.isGroup
          ? 'group_msg_${prefixOf(kMe)}${target.id}'
          : 'chat_msg_${prefixOf(kMe)}${target.id}');
      final cached = '${box.get('messages')}';
      await open(tester, target);
      expect(_card, findsOneWidget);
      // 图片、语音、文件上面点一遍方向：滑到底再滑回来
      await tester.drag(_card, const Offset(0, 600));
      await tester.pumpAndSettle();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(net.requests, isEmpty, reason: '$target');
      expect(data.sync.calls, isEmpty, reason: '没有同步消息');
      expect((data.chatFetches, data.groupFetches, data.friendFetches), fetches);
      expect(container.read(chatRowProvider(target))!.unread, unread);
      expect('${box.get('messages')}', cached);
      expect(WebSocketService().activeContactId, isNull);
      expect(WebSocketService().activeGroupId, isNull);
      await tester.tapAt(const Offset(4, 400));
      await tester.pumpAndSettle();
    }
    expect(draft.text, '没写完的');

    // 对照：同一套记录，真的进聊天时能记到请求、未读也清掉
    await open(tester, kAlice);
    await tester.tap(_card);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(ChatScreen), findsOneWidget);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump(const Duration(seconds: 1));
    expect(net.requests, isNotEmpty);
    expect(data.sync.calls, isNotEmpty);
    expect(container.read(chatRowProvider(kAlice))!.unread, 0);
    await close(tester);
  });

  testWidgets('群聊：密文在本机解开，带发送者；清除过的和「仅为我删除」的不出现', (tester) async {
    await tester.runAsync(() => local.putAll({
          'group_cleared_before_${kMe}_7': 51,
          '${prefixOf(kMe)}hidden_msgs_conv_7': ['k9'],
        }));
    await show(tester);
    await open(tester, kHike);
    Finder inCard(String s) =>
        find.descendant(of: _card, matching: find.text(s));
    expect(inCard('我带头灯和急救包'), findsOneWidget);
    expect(inCard('老周'), findsWidgets);
    expect(inCard('6 人'), findsOneWidget);
    await tester.drag(_card, const Offset(0, 600));
    await tester.pumpAndSettle();
    expect(inCard('山顶风大，大家多带一件外套'), findsOneWidget);
    expect(inCard('天气预报说周日是晴天'), findsNothing);
    await tester.tapAt(const Offset(4, 400));
    await tester.pumpAndSettle();

    await open(tester, kAlice);
    expect(inCard('好呀，早上八点在南门见'), findsOneWidget);
    expect(inCard('那我先把车票订了'), findsNothing);
    await close(tester);
  });

  testWidgets('密钥有风险时预览里有警告，没有问题时没有', (tester) async {
    await tester.runAsync(
        () => Hive.box(AppConfig.keysBox).put(recordKey(kMe, 8), 'bad'));
    final container = await show(tester);
    final warning =
        find.descendant(of: _card, matching: find.byIcon(Icons.gpp_maybe_outlined));
    await open(tester, kAlice);
    expect(warning, findsNothing);
    await tester.tapAt(const Offset(4, 400));
    await tester.pumpAndSettle();
    await open(tester, kBob);
    expect(warning, findsOneWidget);
    await tester.tapAt(const Offset(4, 400));
    await tester.pumpAndSettle();
    container.read(groupKeyNeedsTrustProvider.notifier).state = {7};
    await tester.pumpAndSettle();
    await open(tester, kHike);
    expect(warning, findsOneWidget);
    expect(find.descendant(of: _card, matching: find.text('群密钥等待你确认')),
        findsOneWidget);
    await close(tester);
  });

  testWidgets('本机没有群密钥：不显示正常小锁，说明真实原因', (tester) async {
    await tester.runAsync(() async {
      final keys = Hive.box(AppConfig.keysBox);
      await keys.deleteAll([
        for (final k in keys.keys)
          if ('$k'.contains('group_key')) k
      ]);
    });
    final container = await show(tester);
    container.listen(groupKeyIssueProvider, (_, __) {});
    Finder inCard(Finder f) => find.descendant(of: _card, matching: f);
    await open(tester, kHike);
    expect(inCard(find.byIcon(Icons.lock_rounded)), findsNothing);
    expect(inCard(find.byIcon(Icons.warning_rounded)), findsOneWidget);
    expect(inCard(find.text('群密钥未就绪，点击重试')), findsOneWidget);
    container.read(groupKeyIssueProvider.notifier).state = {
      7: 'group_key_waiting'
    };
    await settle(tester);
    expect(inCard(find.text('等待群主或管理员确认')), findsOneWidget);
    await close(tester);
  });

  testWidgets('会话没了预览自动关；处理通知前能先关掉', (tester) async {
    final container = await show(tester);
    await open(tester, kHike);
    data.groups.removeWhere((g) => g.id == 7);
    await container.read(groupListProvider.notifier).refresh();
    await settle(tester);
    expect(_menu, findsNothing);
    expect(row(kHike), findsNothing);

    await open(tester, kAlice);
    closeChatPreview();
    await settle(tester);
    expect(_menu, findsNothing);
    closeChatPreview(); // 没开着时无害
    expect(find.byType(ConversationsTab), findsOneWidget);
    await close(tester);
  });

  testWidgets('看着的时候缓存变了：只补新的，已经解开的不重解', (tester) async {
    await show(tester);
    await open(tester, kHike);
    // 删掉密钥，旧消息还显示得出来说明用的是已解开的
    await tester.runAsync(() async {
      final keys = Hive.box(AppConfig.keysBox);
      await keys.deleteAll([
        for (final k in keys.keys)
          if ('$k'.contains('group_key')) k
      ]);
      await MessageCacheService().updateGroupMessages(
          7,
          (current) => [
                {...current.first, 'id': 57, 'message_key': 'g57'},
                ...current
              ]);
    });
    await settle(tester);
    expect(find.descendant(of: _card, matching: find.text('我带头灯和急救包')),
        findsOneWidget);
    expect(find.descendant(of: _card, matching: find.text('[加密消息]')),
        findsOneWidget);
    await close(tester);
  });

  testWidgets('旧菜单和侧滑里的功能都在：私聊、群、自己的群；读屏操作是同一份', (tester) async {
    await show(tester);
    List<String> labels() => [
          for (final t in tester.widgetList<Text>(
              find.descendant(of: _menu, matching: find.byType(Text))))
            t.data!
        ];
    for (final (target, want) in [
      (kAlice, ['标记为已读', '置顶', '归档', '删除']),
      (kBob, ['标记为未读', '置顶', '归档', '删除']),
      (kHike, ['标记为已读', '置顶', '静音', '归档', '清除历史记录', '退出群组']),
      (kMine, ['标记为未读', '置顶', '静音', '归档', '清除历史记录']),
    ]) {
      final actions = tester
          .widget<Semantics>(find.ancestor(
              of: row(target),
              matching: find.byWidgetPredicate((w) =>
                  w is Semantics &&
                  w.properties.customSemanticsActions != null)))
          .properties
          .customSemanticsActions!;
      expect([for (final CustomSemanticsAction a in actions.keys) a.label], want);
      await open(tester, target);
      expect(labels(), want);
      await tester.tapAt(const Offset(4, 400));
      await tester.pumpAndSettle();
    }
    await close(tester);
  });

  testWidgets('静音、置顶、归档、清记录、退群都接在原来的处理上', (tester) async {
    final container = await show(tester);
    await open(tester, kHike);
    await tapReal(tester, _inMenu('静音'));
    expect(container.read(groupMuteProvider), {7});
    await open(tester, kHike);
    await tapReal(tester, _inMenu('取消静音'));
    expect(container.read(groupMuteProvider), isEmpty);
    await open(tester, kHike);
    await tapReal(tester, _inMenu('置顶'));
    expect(container.read(groupPinProvider), {7});
    await open(tester, kHike);
    await tester.tap(_inMenu('清除历史记录'));
    await tester.pumpAndSettle();
    expect(find.text('取消'), findsOneWidget, reason: '先确认');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await open(tester, kHike);
    await tester.tap(_inMenu('退出群组'));
    await tester.pumpAndSettle();
    expect(find.text('取消'), findsOneWidget, reason: '先确认');
    await close(tester);
  });

  testWidgets('归档页同样能长按，归档换成取消归档', (tester) async {
    await tester.runAsync(
        () => local.put('${prefixOf(kMe)}archived_conversations', [8]));
    final container =
        await show(tester, home: const ArchivedConversationsScreen());
    await open(tester, kBob);
    expect(_card, findsOneWidget);
    expect(_inMenu('归档'), findsNothing);
    expect(_inMenu('置顶'), findsNothing, reason: '归档着的不能置顶');
    await tapReal(tester, _inMenu('取消归档'));
    expect(container.read(archivedChatsProvider).items, isEmpty);
    await close(tester);
  });

  testWidgets('手动未读：显示没有数字的圆点，计入未读和角标，打开聊天就清掉；按账号存', (tester) async {
    final container = await show(tester);
    int marks() => container.read(unreadMarkCountProvider);
    container.listen(unreadMarkCountProvider, (_, __) {});
    final others = container.read(otherUnreadProvider(kNew));
    net.requests.clear();
    await open(tester, kBob);
    await tapReal(tester, _inMenu('标记为未读'));
    expect(net.requests, isEmpty, reason: '只存在本机');
    final badge = tester.widget<UnreadBadge>(
        find.descendant(of: row(kBob), matching: find.byType(UnreadBadge)));
    expect(badge.count, 0);
    expect(find.descendant(of: row(kBob), matching: find.text('0')), findsNothing);
    expect(marks(), 1);
    expect(container.read(otherUnreadProvider(kNew)), others + 1);
    expect(container.read(unreadTargetsProvider),
        contains(kBob));
    expect(local.get('${prefixOf(kMe)}unread_mark_chats'), [8]);

    // 免打扰的群标了不进角标
    await open(tester, kMine);
    await tapReal(tester, _inMenu('标记为未读'));
    expect(marks(), 2);
    await tester
        .runAsync(() => container.read(groupMuteProvider.notifier).toggle(9));
    await tester.pumpAndSettle();
    expect(marks(), 1);

    await tester.runAsync(() async {
      await tester.tap(row(kBob));
      await tester.pump(const Duration(milliseconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(marks(), 0);
    expect(local.get('${prefixOf(kMe)}unread_mark_chats'), isEmpty);
    await close(tester);
  });

  for (final (name, theme) in [
    ('经典蓝', AppSkin.classicBlueTheme()),
    ('夜间', AppSkin.classicNightTheme()),
  ]) {
    testWidgets('小屏、横屏、大字号都不溢出，菜单完整可见：$name', (tester) async {
      for (final (size, scale) in [
        (const Size(375, 667), 1.0),
        (const Size(320, 568), 1.0),
        (const Size(320, 568), 2.0),
        (const Size(375, 667), 3.0),
        (const Size(667, 375), 1.0),
        (const Size(844, 390), 1.0),
      ]) {
        await show(tester, size: size, scale: scale, theme: theme);
        for (final target in [kHike, kNew]) {
          await tester.dragUntilVisible(row(target),
              find.byType(CustomScrollView), const Offset(0, -40));
          await Scrollable.ensureVisible(tester.element(row(target)),
              alignment: 0.5);
          await tester.pumpAndSettle();
          await open(tester, target);
          expect(tester.takeException(), isNull, reason: '$size $scale $target');
          final screen = Offset.zero & size;
          final menu = tester.getRect(_menu);
          expect(screen.contains(menu.topLeft), isTrue);
          expect(screen.contains(menu.bottomRight), isTrue);
          final scroll = tester.state<ScrollableState>(find.descendant(
              of: _menu, matching: find.byType(Scrollable)));
          expect(scroll.position.maxScrollExtent, 0, reason: '$size $scale');
          if (_card.evaluate().isNotEmpty) {
            expect(tester.getRect(_card).overlaps(menu), isFalse);
          }
          Navigator.of(tester.element(_menu)).pop();
          await tester.pumpAndSettle();
        }
        await close(tester);
      }
    });
  }

  testWidgets('电脑不变：右键仍是原来的菜单，没有预览', (tester) async {
    DesktopLayout.debugOverride = true;
    await show(tester, size: const Size(1100, 720));
    await tester.tap(row(kAlice), buttons: 2);
    await tester.pumpAndSettle();
    expect(_menu, findsNothing);
    expect(find.text('置顶会话'), findsOneWidget);
    expect(find.text('删除对话'), findsOneWidget);
    expect(find.text('标记为未读'), findsNothing);
    await close(tester);
  });
}
