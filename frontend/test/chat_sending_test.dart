// 聊天页发送和群状态刷新：排队发送、失败放回、会话预览、等待群密钥提示、入群提示去重。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_key_distributor.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/identity_record_sync_service.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/services/sync/sync_models.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/groups/group_chat_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'contact_key_test_helpers.dart';
import 'sync_test_helpers.dart';

const _gid = 77, _bob = 900, _carol = 901, _conv = 55;

/// 一次发送请求，测试决定什么时候返回、成功还是失败。
class _Request {
  _Request(this.content);
  final String content;
  final done = Completer<int>();
}

class _Messages implements MessageService {
  final requests = <_Request>[];

  @override
  Future<Map<String, dynamic>> sendMessage({
    required int recipientUserId,
    required String encryptedContent,
    required int messageType,
    String? recipientDeviceId,
    bool isPreKeyMessage = false,
  }) async {
    final request = _Request(encryptedContent);
    requests.add(request);
    final id = await request.done.future;
    return {
      'message_id': id,
      'message_key': 'k$id',
      'sent_at': 1000 + id,
      'conversation_id': _conv,
    };
  }

  @override
  Stream<int> get contactKeyChanges => const Stream.empty();
  @override
  Future<Message> redecryptLocally(Message message, int contactUserId) =>
      MessageService().redecryptLocally(message, contactUserId);
  @override
  Future<void> markConversationRead(int conversationId) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Conversations extends ConversationsNotifier {
  _Conversations(super.service);

  @override
  Future<List<Conversation>> fetchConversations() async => [
        for (final (id, contact) in [(54, _carol), (_conv, _bob)])
          Conversation(
            id: id,
            contactUserId: contact,
            contactUsername: 'u$contact',
            contactDisplayName: 'U$contact',
            lastMessage: '旧消息',
            lastMessageType: 1,
            lastActiveAt: 500,
            unreadCount: 0,
          ),
      ];
}

class _Groups extends GroupService {
  final requests = <_Request>[];
  List<Map<String, dynamic>> messages = [];
  Set<int> waiting = {};
  int statusCalls = 0, listLoads = 0;

  /// 设置后，下一次查名单等它完成才返回（返回的是发出请求时的名单）
  Completer<void>? slowStatus;

  @override
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async => null;
  Group _group(int id) => Group(
        id: id,
        groupName: 'G',
        ownerId: 1,
        memberCount: 2,
        maxMembers: 500,
        isPrivate: false,
        myRole: GroupRole.admin,
        createdAt: DateTime(2026),
      );
  @override
  Future<Group> getGroup(int groupId) async => _group(groupId);
  @override
  Future<List<Group>> getUserGroups() async {
    listLoads++;
    return [_group(_gid)];
  }

  @override
  Future<List<GroupMember>> getGroupMembers(int groupId) async => [];
  @override
  Future<Map<String, dynamic>> getGroupKeyStatus(int groupId) async {
    statusCalls++;
    final result = {'members_without_key': waiting.toList()};
    final slow = slowStatus;
    slowStatus = null;
    await slow?.future;
    return result;
  }

  @override
  Future<Map<int, String>> distributeGroupKey({
    required int groupId,
    required int keyVersion,
    required List<Map<String, dynamic>> keys,
  }) async {
    waiting = {};
    return {};
  }

  @override
  Future<List<GroupMessage>> getGroupMessages(
          {required int groupId,
          int limit = 20,
          int offset = 0,
          int? afterMessageId}) async =>
      [
        for (final m in messages.reversed)
          if ((m['id'] as int) > (afterMessageId ?? 0)) GroupMessage.fromJson(m)
      ];
  @override
  Future<int> sendGroupMessage({
    required int groupId,
    required int messageType,
    required String ciphertext,
    required String messageKey,
    String? encryptedMetadata,
  }) {
    final request = _Request(ciphertext);
    requests.add(request);
    return request.done.future;
  }

  @override
  Future<void> markAllGroupMessagesRead(int groupId) async {}
}

/// 私聊历史恒为空，群消息从 [_Groups] 取。
class _SyncApi extends GroupServiceSyncApi {
  _SyncApi(super.service);

  @override
  Future<SyncPage<Message>> privateMessages({
    required int conversationId,
    required int contactUserId,
    required int limit,
    int? before,
    int? after,
  }) async =>
      pageOf(const <Message>[], (m) => m.id, limit: limit);
}

class _NoFriends extends FriendService {
  @override
  Future<List<Friend>> getFriendList() async => [];
}

class _Channel implements WebSocketChannel {
  final incoming = StreamController<dynamic>();
  @override
  Stream<dynamic> get stream => incoming.stream;
  @override
  Future<void> get ready async {}
  @override
  WebSocketSink get sink => _Sink();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Sink implements WebSocketSink {
  @override
  void add(dynamic data) {}
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  final signal = SignalProtocolService();
  const t = AppText(AppLanguage.zh);
  final groupKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
  late Box keys;
  late _Groups groups;
  late _Messages messages;
  late _Channel channel;
  late Person me, bob;
  var uid = 31000;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('sending')).path);
    keys = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    String seg(Object m) => base64Url.encode(utf8.encode(jsonEncode(m)));
    await (await openMemoryBox(AppConfig.userBox)).put(
        'token', '${seg({'a': 1})}.${seg({'exp': 9999999999})}.signature');
    await openMemoryBox('chat_local_state');
    await openMemoryBox('sync_state');
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> show(WidgetTester tester, Widget screen) async {
    await tester.runAsync(() async {
      await keys.clear();
      uid++;
      await openMemoryBox('chat_msg_${prefixOf(uid)}$_conv');
      await openMemoryBox('group_msg_${prefixOf(uid)}$_gid');
      await openMemoryBox(MessageIdLedger.boxName(prefixOf(uid)));
      me = await Person.create();
      bob = await Person.create();
      IdentityRecordSyncService().dispose();
      signal.contactKeys
        ..resetForTest()
        ..source = (FakeKeySource()..current[_bob] = bob.key.base64);
      await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
      await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
      await Hive.box(AppConfig.userBox).delete('user_id');
      await signal.contactKeys.refresh(_bob);
      await signal.saveGroupKey(_gid, groupKey, 1);
    });
    messages = _Messages();
    final ws = WebSocketService()..resetForTest();
    channel = _Channel();
    ws.channelFactory = (_) => channel;
    addTearDown(ws.resetForTest);
    await tester.runAsync(ws.connect);
    // 连接之后再写：真的单例服务看到登录态完整就会去联网，在假时钟里永远完成不了
    await tester
        .runAsync(() => Hive.box(AppConfig.userBox).put('user_id', uid));
    mockPlugins();
    tester.view.physicalSize = const Size(400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        groupServiceProvider.overrideWithValue(groups),
        messageServiceProvider.overrideWithValue(messages),
        syncCoordinatorProvider.overrideWithValue(SyncCoordinator.test(
            api: _SyncApi(groups),
            currentAccount: () => (prefix: prefixOf(uid), userId: uid))),
        friendServiceProvider.overrideWithValue(_NoFriends()),
        conversationsProvider.overrideWith((ref) => _Conversations(messages)),
      ],
      // 首页平时一直开着，两个列表不会随聊天页释放
      child: Consumer(builder: (_, ref, child) {
        ref.listen(conversationsProvider, (_, __) {});
        ref.listen(groupListProvider, (_, __) {});
        return child!;
      }, child: MaterialApp(theme: AppSkin.classicBlueTheme(), home: screen)),
    ));
    await settle(tester);
  }

  setUp(() => groups = _Groups());

  Future<void> close(WidgetTester tester) async {
    WebSocketService().disconnect();
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));

  final input = find.byType(TextField);
  String typed(WidgetTester tester) =>
      tester.widget<TextField>(input).controller!.text;

  /// 输入后马上点发送，不等上一条。
  Future<void> send(WidgetTester tester, String text) async {
    await tester.enterText(input, text);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
  }

  Future<void> push(WidgetTester tester, String type,
      Map<String, Object?> metadata, {int timestamp = 1700000000}) async {
    channel.incoming.add(jsonEncode(
        {'type': type, 'timestamp': timestamp, 'metadata': metadata}));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump();
  }

  const chat =
      ChatScreen(conversationId: _conv, contactId: _bob, contactName: 'Bob');
  const group = GroupChatScreen(groupId: _gid);
  Future<String> opened(WidgetTester tester, _Request r) async =>
      (await tester.runAsync(() => bob.openFrom(me.key, r.content)))!;

  testWidgets('私聊慢网络连发三条、中间一条失败：按顺序各发一次，正在输入的不丢', (tester) async {
    await show(tester, chat);
    for (final s in ['一', '二', '三']) {
      await send(tester, s);
      expect(typed(tester), '', reason: '点了发送就清空');
    }
    await tester.enterText(input, '正在写');
    await settle(tester);
    expect(messages.requests, hasLength(1), reason: '上一条没回来，下一条不发');
    messages.requests[0].done.complete(1);
    await settle(tester);
    expect(typed(tester), '正在写');
    messages.requests[1].done.completeError(Exception('断网'));
    await settle(tester);
    expect(typed(tester), '正在写');
    expect(find.textContaining(t.t('send_failed')), findsOneWidget);
    final unsent = find.textContaining('\n二');
    expect(unsent, findsOneWidget, reason: '没放回去的原文在提示里');
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 1));
    expect(unsent, findsOneWidget, reason: '不会自己消失');
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.text(t.t('copy')));
    await settle(tester);
    expect(copied, '二');
    expect(unsent, findsNothing);
    messages.requests[2].done.complete(3);
    await settle(tester);
    expect(messages.requests, hasLength(3));
    expect([for (final r in messages.requests) await opened(tester, r)],
        ['一', '二', '三']);
    final shown =
        container(tester).read(messagesProvider(const ChatKey(_conv, _bob)));
    expect(shown.value!.map((m) => m.decryptedContent), ['三', '一']);
    await close(tester);
  });

  testWidgets('私聊失败：输入框空着就放回，接连失败的依次接上，用户改过就不动', (tester) async {
    await show(tester, chat);
    for (final s in ['一', '二', '三']) {
      await send(tester, s);
    }
    for (final (i, expected) in ['一', '一\n二'].indexed) {
      await settle(tester);
      messages.requests[i].done.completeError(Exception('断网'));
      await settle(tester);
      expect(typed(tester), expected);
    }
    await tester.enterText(input, '改过了');
    messages.requests[2].done.completeError(Exception('断网'));
    await settle(tester);
    expect(typed(tester), '改过了');
    await close(tester);
  });

  testWidgets('还没有会话时连发两条并接着输入：发完才换页面，输入的带过去', (tester) async {
    await show(tester, const ChatScreen(contactId: _bob, contactName: 'Bob'));
    await send(tester, '一');
    await send(tester, '二');
    await tester.enterText(input, '正在写');
    await settle(tester);
    messages.requests[0].done.complete(1);
    await settle(tester);
    ChatScreen page() => tester.widget(find.byType(ChatScreen));
    expect(page().conversationId, isNull);
    messages.requests[1].done.complete(2);
    await settle(tester);
    expect(page().conversationId, _conv);
    expect(typed(tester), '正在写');
    expect(messages.requests, hasLength(2));
    await close(tester);
  });

  Future<void> leave(WidgetTester tester) async {
    unawaited(tester.state<NavigatorState>(find.byType(Navigator)).pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const Scaffold())));
    await settle(tester);
    expect(find.byType(TextField), findsNothing);
  }

  testWidgets('响应回来前就离开：会话列表照样更新、不算未读；排着的发完，失败有提示',
      (tester) async {
    await show(tester, chat);
    for (final s in ['一', '二', '三']) {
      await send(tester, s);
    }
    await settle(tester);
    await leave(tester);
    messages.requests[0].done.complete(1);
    await settle(tester);
    messages.requests[1].done.complete(2);
    await settle(tester);
    final list = container(tester).read(conversationsProvider).value!;
    expect(list.map((c) => c.contactUserId), [_bob, _carol]);
    expect((list[0].lastMessage, list[0].lastActiveAt, list[0].unreadCount),
        ('二', 1002, 0));
    messages.requests[2].done.completeError(Exception('断网'));
    await settle(tester);
    expect(find.textContaining('\n三'), findsOneWidget);
    await close(tester);
  });

  testWidgets('排队期间换了账号：剩下的不再发', (tester) async {
    await show(tester, chat);
    await send(tester, '一');
    await send(tester, '二');
    await settle(tester);
    await tester.runAsync(() async {
      await keys.put(
          '${prefixOf(uid + 5000)}local_keypair', await bob.storedJson());
      await signal.initialize(
          userId: uid + 5000, deviceId: AppConfig.defaultDeviceId);
    });
    messages.requests[0].done.complete(1);
    await settle(tester);
    expect(messages.requests, hasLength(1));
    final list = container(tester).read(conversationsProvider).value!;
    expect(list.map((c) => c.lastMessage), everyElement('旧消息'));
    await close(tester);
  });

  // 登录另一个账号时，token 先换掉，加密服务稍后才切换
  for (final (name, screen) in [('私聊', chat), ('群聊', group)]) {
    for (final (how, change) in <(String, void Function(Box))>[
      ('正在登录另一个账号', (user) => user.put('user_id', uid + 7000)),
      ('已经退出', (user) => user.delete('user_id')),
    ]) {
      testWidgets('$name排队期间$how，加密服务还没切换：剩下的不再发', (tester) async {
        await show(tester, screen);
        await send(tester, '一');
        await send(tester, '二');
        await settle(tester);
        expect(signal.currentUserId, uid);
        change(Hive.box(AppConfig.userBox));
        if (screen == chat) {
          messages.requests[0].done.complete(1);
        } else {
          groups.requests[0].done.complete(1);
        }
        await settle(tester);
        expect(messages.requests.length + groups.requests.length, 1);
        await close(tester);
      });
    }
  }

  testWidgets('群聊慢网络连发三条、中间一条失败，离开后剩下的照样发', (tester) async {
    await show(tester, group);
    for (final s in ['一', '二', '三', '四']) {
      await send(tester, s);
      expect(typed(tester), '');
    }
    await settle(tester);
    expect(groups.requests, hasLength(1));
    groups.requests[0].done.complete(1);
    await settle(tester);
    groups.requests[1].done.completeError(Exception('断网'));
    await settle(tester);
    expect(typed(tester), '二');
    await tester.enterText(input, '正在写');
    groups.requests[2].done.complete(3);
    await settle(tester);
    expect(typed(tester), '正在写');
    await leave(tester);
    groups.requests[3].done.complete(4);
    await settle(tester);
    expect(groups.requests, hasLength(4));
    expect({for (final r in groups.requests) r.content}, hasLength(4));
    await close(tester);
  });

  final waitingBanner =
      find.text(t.t('group_pending_banner').replaceAll('{count}', '1'));

  testWidgets('等待群密钥提示：分发成功后消失，分发前发出的慢查询晚到也不会带回来',
      (tester) async {
    groups.waiting = {_bob};
    await show(tester, group);
    expect(waitingBanner, findsOneWidget);
    final slow = groups.slowStatus = Completer<void>();
    await push(tester, WsMessageType.groupMemberJoined, {
      'group_id': _gid,
      'new_user_ids': [_bob],
      'new_usernames': {'$_bob': 'Bob'},
      'join_reason': 'invited',
      'inviter_username': 'Me',
    });
    await tester.pump(const Duration(milliseconds: 400));
    expect(groups.slowStatus, isNull, reason: '慢查询已发出');
    unawaited(GroupKeyDistributor(groups).distribute(
        groupId: _gid, memberIds: {_bob}, requireVerified: false));
    await settle(tester);
    expect(groups.waiting, isEmpty);
    expect(waitingBanner, findsNothing);
    slow.complete();
    await settle(tester);
    expect(waitingBanner, findsNothing);
    await close(tester);
  });

  testWidgets('等待群密钥提示：别的管理员分发的，回到前台或收到密钥通知时重新查', (tester) async {
    groups.waiting = {_bob};
    await show(tester, group);
    groups.waiting = {};
    backgroundAndResume(tester);
    await settle(tester);
    expect(waitingBanner, findsNothing);

    groups.waiting = {_bob};
    await push(tester, WsMessageType.groupKeyDistributed, {'group_id': _gid});
    await settle(tester);
    expect(waitingBanner, findsOneWidget);

    // 短时间内多次触发只查一次
    groups.waiting = {};
    groups.statusCalls = 0;
    for (var i = 0; i < 4; i++) {
      await push(tester, WsMessageType.groupMemberRemoved,
          {'group_id': _gid, 'removed_user_id': 5 + i});
    }
    await settle(tester);
    expect(groups.statusCalls, 1);
    expect(waitingBanner, findsNothing);
    await close(tester);
  });

  // 数据照后端实际返回的样子：推送的时间是秒，消息列表的是 RFC3339 字符串
  for (final serverFirst in [false, true]) {
    testWidgets('邀请入群的提示只显示一条（${serverFirst ? '先同步到' : '先收到推送'}）',
        (tester) async {
      await show(tester, group);
      final at = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      Future<void> sync() async {
        groups.messages = [
          {
            'id': 9,
            'group_id': _gid,
            'from_user_id': 0,
            'from_username': '',
            'from_display_name': '',
            'message_type': 6,
            'ciphertext': 'x',
            'message_key': 'sys-$_gid-1',
            'is_recalled': false,
            'sent_at': at
                .add(const Duration(seconds: 1))
                .toUtc()
                .toIso8601String(),
            'system_notice':
                '{"action":"invited","inviter":"Me","names":["Bob","Carol"]}',
          }
        ];
        unawaited(container(tester)
            .read(groupMessagesProvider(_gid).notifier)
            .syncNewMessages());
        await settle(tester);
      }

      final notice = find.text(t
          .t('group_notice_invited')
          .replaceAll('{name}', 'Bob、Carol')
          .replaceAll('{inviter}', 'Me'));
      if (serverFirst) await sync();
      await push(tester, WsMessageType.groupMemberJoined, {
        'group_id': _gid,
        'group_name': 'G',
        'new_user_ids': [_bob, _carol],
        'new_usernames': {'$_bob': 'Bob', '$_carol': 'Carol'},
        'is_self_added': false,
        'join_reason': 'invited',
        'inviter_username': 'Me',
      });
      await settle(tester);
      expect(notice, findsOneWidget);
      if (!serverFirst) await sync();
      expect(notice, findsOneWidget);
      final shown = container(tester).read(groupMessagesProvider(_gid)).value!;
      expect(shown.map((m) => m.id), [9]);
      await close(tester);
    });
  }

  testWidgets('首页：另一台设备建的群、成员变化都刷新群列表，短时间内合并成一次', (tester) async {
    await show(tester, const HomeScreen());
    Future<int> loads(List<(String, Map<String, Object?>)> pushes) async {
      groups.listLoads = 0;
      for (final (type, metadata) in pushes) {
        await push(tester, type, metadata);
      }
      await settle(tester);
      return groups.listLoads;
    }

    expect(
        await loads([
          (WsMessageType.selfSync, {'kind': 'group_key', 'group_id': 78})
        ]),
        1);
    expect(
        await loads([
          (WsMessageType.selfSync, {'kind': 'group_key', 'group_id': _gid})
        ]),
        0,
        reason: '已经在列表里');
    expect(
        await loads([
          for (var i = 0; i < 3; i++)
            (
              WsMessageType.groupMemberJoined,
              {'group_id': _gid, 'new_user_ids': [i], 'is_self_added': false}
            ),
          (WsMessageType.groupMemberRemoved, {'group_id': _gid}),
        ]),
        1);
    await close(tester);
  });
}
