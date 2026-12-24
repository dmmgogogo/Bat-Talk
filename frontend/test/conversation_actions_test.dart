// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 私聊会话行的本地操作：长按菜单、删除对话（只为我 / 为双方，参照 Telegram）。
//
// 两种删除都由服务端完成，客户端只负责调对接口、清本机缓存和置顶、刷新列表。
// 重点回归的是「删不掉」那个 bug：旧实现只把行从内存里移掉，
// 重新拉一次会话列表就又回来了。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/chat_local_state.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/ui/screens/home/chat_list_row.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';

import 'sync_test_helpers.dart';

Conversation _conversation({
  required int id,
  required String name,
  int unread = 0,
}) {
  return Conversation(
    id: id,
    contactUserId: id * 100,
    contactUsername: name.toLowerCase(),
    contactDisplayName: name,
    contactAvatar: null,
    lastMessage: 'hello from $name',
    lastMessageType: 1,
    lastActiveAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    unreadCount: unread,
  );
}

/// 不走网络的会话列表：loadConversations/refresh 都只回放本地清单。
class _FakeConversationsNotifier extends ConversationsNotifier {
  _FakeConversationsNotifier(this.items) : super(MessageService());

  final List<Conversation> items;
  int markReadCalls = 0;

  /// 「为我和 xx 删除」的调用记录。
  int serverDeleteCalls = 0;

  /// 「仅为我删除」的调用记录。
  int serverClearCalls = 0;

  /// 删除请求「在服务端发生」的副作用，用来模拟服务端会话状态的变化（抛异常即模拟请求失败）。
  void Function()? onServerDelete;
  void Function()? onServerClear;

  // 只替掉网络这一层，loadConversations / refresh 都走真实实现
  @override
  Future<List<Conversation>> fetchConversations() async => List.of(items);

  @override
  Future<void> deleteConversationForBoth(int conversationId) async {
    serverDeleteCalls++;
    onServerDelete?.call();
  }

  @override
  Future<void> clearConversationForMe(int conversationId) async {
    serverClearCalls++;
    onServerClear?.call();
  }

  @override
  bool clearUnread(int contactUserId) {
    markReadCalls++;
    final current = state;
    if (current is! AsyncData<List<Conversation>>) return false;
    state = AsyncValue.data([
      for (final c in current.value)
        if (c.contactUserId == contactUserId) c.copyWith(unreadCount: 0) else c,
    ]);
    return true;
  }
}

class _NoGroups extends GroupService {
  @override
  Future<List<Group>> getUserGroups() async => [];
}

void main() {
  late Directory hiveDir;
  late _FakeConversationsNotifier notifier;
  late FakeSyncServer server;

  setUp(() async {
    hiveDir = await Directory.systemTemp.createTemp('bat_talk_test');
    Hive.init(hiveDir.path);
    MessageCacheService.debugAccount = 'dev_u42_';
    addTearDown(() => MessageCacheService.debugAccount = null);
    // 语言 provider 直接读 settings box，测试里固定成中文
    final settings = await Hive.openBox(AppConfig.settingsBox);
    await settings.put('app_language', 'zh');
    // 本机状态 box（置顶/归档/置顶消息）在真实异步里先打开：列表页在 widget 测试的假时钟里
    // 发起的 openBox 永远完成不了，删除、归档时的落盘也会跟着卡住。
    await Hive.openBox('chat_local_state');
    await Hive.openBox(AppConfig.userBox);
    await Hive.openBox(AppConfig.keysBox);
    // 长按的预览会读消息缓存，同样要先在真实异步里打开
    for (final id in [1, 2]) {
      await MessageCacheService().getChatMessages(id);
    }
    await Hive.openBox(AppConfig.sessionsBox);
    server = FakeSyncServer();
    notifier = _FakeConversationsNotifier([
      _conversation(id: 1, name: 'Alice', unread: 3),
      _conversation(id: 2, name: 'Bob'),
    ]);
  });

  tearDown(() async {
    await Hive.close();
    await hiveDir.delete(recursive: true);
  });

  Future<void> pumpTab(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          conversationsProvider.overrideWith((ref) => notifier),
          groupServiceProvider.overrideWithValue(_NoGroups()),
          syncCoordinatorProvider.overrideWithValue(SyncCoordinator.test(
              api: server,
              openState: (_) async => MemorySyncState(),
              currentAccount: () => (prefix: 'dev_u42_', userId: 42))),
        ],
        child: const MaterialApp(home: ConversationsTab()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10)); // AuthService 的定时器
  }

  testWidgets('升级前归档的会话，升级后仍在归档里', (tester) async {
    final box = Hive.box('chat_local_state');
    // 迁移要写盘，在真实异步里先做完；列表页打开时读的就是迁移后的键
    await tester.runAsync(() async {
      await box.put('archived_conversations', [1]);
      await ChatLocalState().open();
    });
    await pumpTab(tester);
    expect(find.widgetWithText(ChatListRow, 'Alice'), findsNothing);
    expect(find.text('Bob'), findsOneWidget);
    expect(box.get('dev_u42_archived_conversations'), [1]);
  });

  testWidgets('左右滑会话行不再露出操作按钮', (tester) async {
    await pumpTab(tester);
    final before = tester.getTopLeft(find.text('Alice'));
    for (final dx in [-200.0, 200.0]) {
      await tester.drag(find.text('Alice'), Offset(dx, 0));
      await tester.pumpAndSettle();
      expect(find.text('删除'), findsNothing);
      expect(find.text('归档'), findsNothing);
      expect(tester.getTopLeft(find.text('Alice')), before);
    }
  });

  testWidgets('菜单「删除」弹出删除对话确认框，默认不动任何一边', (tester) async {
    await pumpTab(tester);

    await tester.longPress(find.text('Alice'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(find.textContaining('确定要删除此对话吗？'), findsOneWidget);
    // 两种删除分开两个按钮，说明只为我删除时对方不受影响
    expect(find.text('为我和 Alice 删除'), findsOneWidget);
    expect(find.text('仅为我删除'), findsOneWidget);
    expect(find.textContaining('对方的聊天记录不受影响'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(notifier.serverClearCalls + notifier.serverDeleteCalls, 0);
    expect(find.text('Alice'), findsOneWidget);
  });

  /// 长按会话 → 「删除」，弹出确认框
  Future<void> openDeleteDialog(WidgetTester tester) async {
    await tester.longPress(find.text('Alice'));
    await tester.pumpAndSettle();
    // 等确认框结果的代码在哪个时钟里开始，后面的磁盘读写就在哪个时钟里
    await tester.runAsync(() => tester.tap(find.text('删除')));
    await tester.pumpAndSettle();
  }

  /// 点「仅为我删除」。和 [deleteForBothSides] 一样要在 runAsync 里点：
  /// 删除成功后清本地缓存是真实磁盘 IO。
  Future<void> deleteForMeOnly(WidgetTester tester) async {
    await openDeleteDialog(tester);
    await tester.runAsync(() async {
      await tester.tap(find.text('仅为我删除'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    // 只推到提示入场结束就停：pumpAndSettle 会把展示时间也走完，断言时提示已经消失了。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('仅为我删除：调用服务端「只为我删除」，会话行消失且重新拉取也不回来', (tester) async {
    // 服务端记下我的水位后，会话列表不再返回这个会话（水位之后没有消息）
    notifier.onServerClear = () => notifier.items.removeAt(0);

    await pumpTab(tester);
    await deleteForMeOnly(tester);

    expect(notifier.serverClearCalls, 1);
    // 在途的同步可能把删掉的消息写回来，要按事件再删一次
    for (var i = 0; i < 50 && server.calls.isEmpty; i++) {
      // 清缓存是真实磁盘 IO，之后的合并窗口按测试时钟走
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(SyncCoordinator.mergeWindow);
    }
    expect(server.calls, contains(startsWith('events')));
    // 仅为我删除不能删到对方那边
    expect(notifier.serverDeleteCalls, 0);
    expect(find.text('已删除对话'), findsOneWidget);
    expect(find.text('Alice'), findsNothing);

    // 关键回归点：切 tab / 下拉刷新会重新 loadConversations，
    // 旧实现在这一步会把已删除的会话又放回列表。
    await notifier.loadConversations();
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsNothing);
    expect(find.text('Bob'), findsOneWidget);
  });

  testWidgets('只为我删除后对方再发一条：会话回来，预览是新消息', (tester) async {
    notifier.onServerClear = () => notifier.items.removeAt(0);

    await pumpTab(tester);
    await deleteForMeOnly(tester);
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsNothing);

    // 服务端只返回水位之后的消息：会话带着新消息回来，未读只算新的 1 条
    notifier.items.insert(
      0,
      _conversation(id: 1, name: 'Alice', unread: 1)
          .copyWith(lastMessage: 'only the new one'),
    );
    await notifier.loadConversations();
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('only the new one'), findsOneWidget);
    expect(find.text('hello from Alice'), findsNothing);
  });

  testWidgets('只为我删除失败：提示删除失败，会话和本机状态都保留', (tester) async {
    notifier.onServerClear = () => throw Exception('网络错误');
    final box = Hive.box('chat_local_state');
    await tester.runAsync(() => box.put('dev_u42_pinned_msg_conv_1', {'id': 9}));

    await pumpTab(tester);
    await deleteForMeOnly(tester);

    expect(notifier.serverClearCalls, 1);
    expect(find.text('删除消息失败'), findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);
    // 服务端没删成，本机的置顶消息不能先清掉
    expect(box.get('dev_u42_pinned_msg_conv_1'), isNotNull);
  });

  testWidgets('只为我删除成功：清掉会话置顶和置顶消息，保留逐条「仅为我删除」的记录', (tester) async {
    notifier.onServerClear = () => notifier.items.removeAt(0);
    final box = Hive.box('chat_local_state');
    await tester.runAsync(() => box.putAll({
          'dev_u42_pinned_conversations': [1, 2],
          'dev_u42_pinned_msg_conv_1': {'id': 9},
          'dev_u42_hidden_msgs_conv_1': ['k-hidden'],
        }));

    await pumpTab(tester);
    await deleteForMeOnly(tester);
    await tester.pumpAndSettle();

    expect(notifier.serverClearCalls, 1);
    expect(box.get('dev_u42_pinned_conversations'), [2]);
    expect(box.get('dev_u42_pinned_msg_conv_1'), isNull);
    expect(box.get('dev_u42_hidden_msgs_conv_1'), ['k-hidden']);
  });

  /// 走一遍：长按会话 → 「删除」→「为我和 xx 删除」。
  ///
  /// 删除这一下必须在 runAsync 里点：删除流程中间要清本地消息缓存
  /// （Hive.deleteBoxFromDisk 是真实磁盘 IO），在 widget 测试的假时钟里
  /// 这个 future 永远不会完成，后面的 refresh / 提示全都跑不到。
  /// 放进 runAsync 让整条链走真实事件循环，回来再 pump 上屏。
  Future<void> deleteForBothSides(WidgetTester tester) async {
    await openDeleteDialog(tester);
    await tester.runAsync(() async {
      await tester.tap(find.text('为我和 Alice 删除'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    // 只推到提示入场结束就停：pumpAndSettle 会把展示时间也走完，断言时提示已经消失了。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('「为我和对方删除」：调用服务端删除整段对话，会话行消失且重新拉取也不回来', (tester) async {
    // 服务端删掉双方全部消息后，会话列表不再返回这个会话
    notifier.onServerDelete = () => notifier.items.removeAt(0);

    await pumpTab(tester);
    await deleteForBothSides(tester);

    expect(notifier.serverDeleteCalls, 1);
    expect(notifier.serverClearCalls, 0);
    expect(find.text('已为双方删除对话'), findsOneWidget);
    expect(find.text('Alice'), findsNothing);

    await notifier.loadConversations();
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsNothing);
    expect(find.text('Bob'), findsOneWidget);
  });

  testWidgets('长按菜单：有未读才出现「标记为已读」，点击后清零', (tester) async {
    await pumpTab(tester);

    // Bob 没有未读 → 不出现
    await tester.longPress(find.text('Bob'));
    await tester.pumpAndSettle();
    expect(find.text('标记为已读'), findsNothing);
    expect(find.text('标记为未读'), findsOneWidget);
    await tester.tapAt(const Offset(5, 300)); // 点空白处关掉
    await tester.pumpAndSettle();

    // Alice 有 3 条未读 → 出现并可点击
    await tester.longPress(find.text('Alice'));
    await tester.pumpAndSettle();
    expect(find.text('标记为已读'), findsOneWidget);

    await tester.tap(find.text('标记为已读'));
    await tester.pumpAndSettle();

    expect(notifier.markReadCalls, 1);
    expect(find.text('3'), findsNothing);
  });

  testWidgets('归档后移出主列表，并出现「已归档」入口', (tester) async {
    await pumpTab(tester);

    await tester.longPress(find.text('Alice'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('归档'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ChatListRow, 'Alice'), findsNothing);
    expect(find.text('已归档的聊天'), findsOneWidget);

    // 重新拉取也不该把归档会话放回主列表
    await notifier.loadConversations();
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ChatListRow, 'Alice'), findsNothing);
  });

  for (final (name, theme) in [
    ('经典蓝', AppSkin.classicBlueTheme()),
    ('现代商务', AppSkin.modernBusinessLightTheme()),
  ]) {
    testWidgets('搜索结果的头像和会话列表同色：$name', (tester) async {
      await tester.pumpWidget(ProviderScope(
        overrides: [
          conversationsProvider.overrideWith((ref) => notifier),
          groupServiceProvider.overrideWithValue(_NoGroups()),
          messageServiceProvider.overrideWithValue(_SearchMessages()),
        ],
        child: MaterialApp(theme: theme, home: const ConversationsTab()),
      ));
      await tester.pumpAndSettle();
      Object? colorOf(String letter) {
        final text = find.text(letter);
        final skin = find.ancestor(of: text, matching: find.byType(SkinAvatar));
        if (skin.evaluate().isEmpty) {
          return tester
              .widget<CircleAvatar>(
                  find.ancestor(of: text, matching: find.byType(CircleAvatar)))
              .backgroundColor;
        }
        final box = tester.widget<Container>(
            find.descendant(of: skin, matching: find.byType(Container)).first);
        return (box.decoration! as BoxDecoration).gradient;
      }

      final inList = [colorOf('A'), colorOf('B')];
      expect(inList, everyElement(isNotNull));
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 80));
      await tester.pumpAndSettle();
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '找');
      await tester.pumpAndSettle();
      expect(find.text('找到了'), findsNWidgets(2));
      expect([colorOf('A'), colorOf('B')], inList);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
    });
  }
}

/// 每个会话里都有一条能搜到的消息。
class _SearchMessages implements MessageService {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #getMessages) {
      return super.noSuchMethod(invocation);
    }
    return Future.value([
      Message(
        id: 1,
        messageKey: 'k',
        senderUserId: 1,
        senderDeviceId: 'd',
        encryptedContent: '',
        messageType: 1,
        isPreKeyMessage: false,
        sentAt: 1,
        decryptedContent: '找到了',
      ),
    ]);
  }
}
