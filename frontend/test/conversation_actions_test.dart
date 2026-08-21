// 私聊会话行的本地操作：左滑（删除/归档）、长按菜单、两种删除方式。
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

  // 只替掉网络这一层，loadConversations / refresh / 隐藏过滤都走真实实现
  @override
  Future<List<Conversation>> fetchConversations() async => List.of(items);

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

  testWidgets('左滑「删除」给出两种删除方式，文案已更新', (tester) async {
    await pumpTab(tester);

    await tester.drag(find.text('Alice'), const Offset(-200, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(find.text('仅在我的设备中删除'), findsOneWidget);
    expect(find.text('为我和Alice删除'), findsOneWidget);
  });

  testWidgets('仅在我的设备中删除后，重新拉取列表也不会再出现', (tester) async {
    await pumpTab(tester);

    await tester.longPress(find.text('Alice'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅在我的设备中删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsNothing);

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

    await tester.longPress(find.text('Alice'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅在我的设备中删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsNothing);

    // 服务器侧来了条更新的消息（lastActiveAt 超过删除时的水位线）
    notifier.items[0] = notifier.items[0]
        .copyWith(lastActiveAt: notifier.items[0].lastActiveAt + 60);
    await notifier.loadConversations();
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsOneWidget);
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
    await tester.tap(find.text('归档'));
    await tester.pumpAndSettle();

    expect(find.text('Alice'), findsNothing);
    expect(find.text('已归档'), findsOneWidget);

    // 重新拉取也不该把归档会话放回主列表
    await notifier.loadConversations();
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsNothing);
  });
}
