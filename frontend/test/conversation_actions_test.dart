// 私聊会话行的本地操作：左滑（删除/归档）、长按菜单、删除对话（仅本机 / 为双方，参照 Telegram）。
//
// 重点回归的是「删不掉」那个 bug：旧实现只把行从内存里移掉，
// 重新拉一次会话列表就又回来了。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/hidden_conversation_store.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/ui/screens/home/conversations_tab.dart';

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
/// 内存版水位线存储，避免 widget 测试在假时钟里等真实磁盘 IO
class _MemoryHiddenStore implements HiddenConversationStore {
  Map<int, HiddenMark> marks = const {};

  @override
  Future<Map<int, HiddenMark>> load() async => marks;

  @override
  Future<void> save(Map<int, HiddenMark> value) async => marks = value;
}

class _FakeConversationsNotifier extends ConversationsNotifier {
  _FakeConversationsNotifier(this.items, HiddenConversationStore store)
      : super(MessageService(), store);

  final List<Conversation> items;
  int markReadCalls = 0;

  /// 「为我和 xx 删除」的调用记录。
  int serverDeleteCalls = 0;

  /// 删除请求「在服务端发生」的副作用，用来模拟服务端会话状态的变化。
  void Function()? onServerDelete;

  // 只替掉网络这一层，loadConversations / refresh / 隐藏过滤都走真实实现
  @override
  Future<List<Conversation>> fetchConversations() async => List.of(items);

  @override
  Future<void> deleteConversationForBoth(int conversationId) async {
    serverDeleteCalls++;
    onServerDelete?.call();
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

void main() {
  late Directory hiveDir;
  late _FakeConversationsNotifier notifier;

  setUp(() async {
    hiveDir = await Directory.systemTemp.createTemp('bat_talk_test');
    Hive.init(hiveDir.path);
    // 语言 provider 直接读 settings box，测试里固定成中文
    final settings = await Hive.openBox(AppConfig.settingsBox);
    await settings.put('app_language', 'zh');
    // 本机状态 box（置顶/归档/置顶消息）在真实异步里先打开：列表页在 widget 测试的假时钟里
    // 发起的 openBox 永远完成不了，删除、归档时的落盘也会跟着卡住。
    await Hive.openBox('chat_local_state');
    notifier = _FakeConversationsNotifier([
      _conversation(id: 1, name: 'Alice', unread: 3),
      _conversation(id: 2, name: 'Bob'),
    ], _MemoryHiddenStore());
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
        ],
        child: const MaterialApp(home: ConversationsTab()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('左滑会话行露出删除与归档按钮', (tester) async {
    await pumpTab(tester);

    expect(find.text('删除'), findsNothing);
    expect(find.text('归档'), findsNothing);

    await tester.drag(find.text('Alice'), const Offset(-200, 0));
    await tester.pumpAndSettle();

    expect(find.text('删除'), findsOneWidget);
    expect(find.text('归档'), findsOneWidget);
  });

  testWidgets('左滑「删除」弹出删除对话确认框，「为我和对方删除」默认不勾', (tester) async {
    await pumpTab(tester);

    await tester.drag(find.text('Alice'), const Offset(-200, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(find.text('确定要删除此对话吗？'), findsOneWidget);
    expect(find.text('为我和 Alice 删除'), findsOneWidget);
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isFalse);
    // 不勾选只是本机移走，要提示用户对方再发消息时会话会回来；勾上后提示消失
    expect(find.text('不勾选时，收到新消息后会话会重新出现'), findsOneWidget);
    await tester.tap(find.text('为我和 Alice 删除'));
    await tester.pumpAndSettle();
    expect(find.text('不勾选时，收到新消息后会话会重新出现'), findsNothing);
  });

  /// 长按会话 → 「删除对话」，弹出确认框
  Future<void> openDeleteDialog(WidgetTester tester) async {
    await tester.longPress(find.text('Alice'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除对话'));
    await tester.pumpAndSettle();
  }

  testWidgets('不勾选只在本机删除，重新拉取列表也不会再出现', (tester) async {
    await pumpTab(tester);

    await openDeleteDialog(tester);
    await tester.runAsync(() async {
      await tester.tap(find.text('删除'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsNothing);
    // 不勾选只删本机，不能动服务端
    expect(notifier.serverDeleteCalls, 0);

    // 关键回归点：切 tab / 下拉刷新会重新 loadConversations，
    // 旧实现在这一步会把已删除的会话又放回列表。
    // Alice 带着 3 条未读，删掉后同样不该回来。
    await notifier.loadConversations();
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsNothing);
    expect(find.text('Bob'), findsOneWidget);
  });

  testWidgets('本机删除后收到更新的消息，会话重新出现', (tester) async {
    await pumpTab(tester);

    await openDeleteDialog(tester);
    await tester.runAsync(() async {
      await tester.tap(find.text('删除'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsNothing);

    // 服务器侧来了条更新的消息（lastActiveAt 超过删除时的水位线）
    notifier.items[0] = notifier.items[0]
        .copyWith(lastActiveAt: notifier.items[0].lastActiveAt + 60);
    await notifier.loadConversations();
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsOneWidget);
  });

  /// 走一遍：长按会话 → 「删除对话」→ 勾上「为我和 xx 删除」→ 删除。
  ///
  /// 删除这一下必须在 runAsync 里点：删除流程中间要清本地消息缓存
  /// （Hive.deleteBoxFromDisk 是真实磁盘 IO），在 widget 测试的假时钟里
  /// 这个 future 永远不会完成，后面的 refresh / 提示全都跑不到。
  /// 放进 runAsync 让整条链走真实事件循环，回来再 pump 上屏。
  Future<void> deleteForBothSides(WidgetTester tester) async {
    await openDeleteDialog(tester);
    await tester.tap(find.text('为我和 Alice 删除'));
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      await tester.tap(find.text('删除'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    // 只推到提示入场结束就停：pumpAndSettle 会把展示时间也走完，断言时提示已经消失了。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('勾选「为我和对方删除」：调用服务端删除整段对话，会话行消失且重新拉取也不回来', (tester) async {
    // 服务端删掉双方全部消息后，会话列表不再返回这个会话
    notifier.onServerDelete = () => notifier.items.removeAt(0);

    await pumpTab(tester);
    await deleteForBothSides(tester);

    expect(notifier.serverDeleteCalls, 1);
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
    await tester.tapAt(const Offset(200, 60)); // 关掉 bottom sheet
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

    await tester.drag(find.text('Alice'), const Offset(-200, 0));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('归档'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsNothing);
    expect(find.text('已归档'), findsOneWidget);

    // 重新拉取也不该把归档会话放回主列表
    await notifier.loadConversations();
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsNothing);
  });
}
