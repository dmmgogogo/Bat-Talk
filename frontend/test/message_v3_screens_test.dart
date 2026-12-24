// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// v3 接入后的界面：群里的明文不当普通消息、重放不显示、附件不可信不加载、标注。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/attachment_service.dart';
import 'package:bat_talk/services/e2ee/message_codec_v3.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/identity_record_sync_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/encrypted_image.dart';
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

const _gid = 77, _bob = 900, _conv = 55;

class _Groups extends GroupService {
  List<GroupMessage> messages = [];
  final keyRequests = <int>[];
  List<Group> list = [];

  @override
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async {
    keyRequests.add(groupId);
    return null;
  }

  @override
  Future<Group> getGroup(int groupId) async => Group(
        id: groupId,
        groupName: 'G',
        ownerId: 1,
        memberCount: 2,
        maxMembers: 500,
        isPrivate: false,
        myRole: GroupRole.member,
        createdAt: DateTime(2026),
      );
  @override
  Future<List<Group>> getUserGroups() async {
    listLoads.add(readReports);
    return list;
  }

  /// 每次拉群列表时已经上报过几次已读
  final listLoads = <int>[];
  @override
  Future<List<GroupMember>> getGroupMembers(int groupId) async => [];
  @override
  Future<Map<String, dynamic>> getGroupKeyStatus(int groupId) async => {};
  @override
  Future<List<GroupMessage>> getGroupMessages(
          {required int groupId,
          int limit = 20,
          int offset = 0,
          int? afterMessageId}) async =>
      [
        for (final m in messages.reversed)
          if (m.id > (afterMessageId ?? 0)) m
      ];
  @override
  Future<void> markAllGroupMessagesRead(int groupId) async => readReports++;
  int readReports = 0;
}

class _MutedGroup extends LocalGroupSetNotifier {
  _MutedGroup() : super('muted_groups', userId: 1) {
    state = {_gid};
  }
}

class _NoFriends extends FriendService {
  @override
  Future<List<Friend>> getFriendList() async => [];
}

class _Conversations extends ConversationsNotifier {
  _Conversations() : super(MessageService());
  String preview = '';

  @override
  Future<List<Conversation>> fetchConversations() async => [
        Conversation(
          id: _conv,
          contactUserId: _bob,
          contactUsername: 'bob',
          contactDisplayName: 'Bob',
          lastMessage: preview,
          lastMessageType: 1,
          lastActiveAt: 1,
          unreadCount: 0,
        ),
      ];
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

final class _NoServer extends IOOverrides {
  @override
  Future<ServerSocket> serverSocketBind(address, int port,
          {int backlog = 0, bool v6Only = false, bool shared = false}) async =>
      throw const SocketException('测试里不开服务器');
}

/// 搜索用：返回固定的历史消息。
class _History implements MessageService {
  _History(this.messages);
  final List<Message> messages;

  @override
  Future<List<Message>> getMessages(
          {required int conversationId,
          required int contactUserId,
          int? beforeMessageId,
          int? afterMessageId,
          int limit = 20}) async =>
      messages;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final signal = SignalProtocolService();
  const t = AppText(AppLanguage.zh);
  final groupKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
  late Box keys;
  late _Groups groups;
  late Person me, bob;
  late _Conversations conversations;
  final fetched = <Uri>[];
  var uid = 21000;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('v3_ui')).path);
    keys = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    String seg(Object m) => base64Url.encode(utf8.encode(jsonEncode(m)));
    await (await openMemoryBox(AppConfig.userBox)).put(
        'token', '${seg({'a': 1})}.${seg({'exp': 9999999999})}.signature');
    await openMemoryBox('chat_local_state');
    await openMemoryBox('sync_state');
  });

  Future<void> prepare(WidgetTester tester) async {
    await tester.runAsync(() async {
      await keys.clear();
      uid++;
      await openMemoryBox('chat_msg_${prefixOf(uid)}$_conv');
      await openMemoryBox('group_msg_${prefixOf(uid)}$_gid');
      await openMemoryBox(MessageIdLedger.boxName(prefixOf(uid)));
      me = await Person.create();
      bob = await Person.create();
      IdentityRecordSyncService().dispose(); // 单例，下次 sync 重新接上
      signal.contactKeys
        ..resetForTest()
        ..source = (FakeKeySource()..current[_bob] = bob.key.base64);
      await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
      await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
      await signal.contactKeys.refresh(_bob);
      await signal.saveGroupKey(_gid, groupKey, 1);
    });
    groups = _Groups();
    fetched.clear();
    AttachmentService.fetch = (uri) async {
      fetched.add(uri);
      throw Exception('no network');
    };
    addTearDown(
        () => AttachmentService.fetch = AttachmentService.fetchWithoutRedirect);
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> show(WidgetTester tester, Widget screen,
      {List<Override> overrides = const [], double height = 1600}) async {
    mockPlugins();
    tester.view.physicalSize = Size(400, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        groupServiceProvider.overrideWithValue(groups),
        syncCoordinatorProvider
            .overrideWithValue(groupSync(groups, userId: uid, prefix: prefixOf(uid))),
        userIdProvider.overrideWithValue(uid),
        friendServiceProvider.overrideWithValue(_NoFriends()),
        conversationsProvider
            .overrideWith((ref) => conversations = _Conversations()),
        ...overrides,
      ],
      child: MaterialApp(theme: AppSkin.classicBlueTheme(), home: screen),
    ));
    await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    WebSocketService().disconnect();
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  GroupMessage groupMsg(int id, String content, {int type = 1, String? notice}) =>
      GroupMessage(
        id: id,
        groupId: _gid,
        fromUserId: notice == null ? _bob : 0,
        fromUsername: 'bob',
        messageType: type,
        ciphertext: content,
        messageKey: 'k$id',
        isRecalled: false,
        sentAt: DateTime.fromMillisecondsSinceEpoch(1700000000000 + id * 1000),
        systemNotice: notice,
      );

  testWidgets('群聊：明文插进来只显示未加密；系统通知照常；重放只显示一条', (tester) async {
    await prepare(tester);
    await tester.runAsync(() async {
      Future<String> seal(String text) => encryptGroupV3(
          plaintext: text,
          groupKey: groupKey,
          groupId: _gid,
          senderId: _bob,
          messageType: 1,
          mid: newMessageId(),
          keyVersion: 1);
      final replayed = await seal('真消息');
      // 原消息以前看过、不在这一页，这次只来了重放
      final seenBefore = await seal('以前看过');
      await signal.openGroupMessage(groupMsg(1, seenBefore));
      String plain(String s) => base64Encode(utf8.encode(s));
      groups.messages = [
        groupMsg(1, replayed),
        groupMsg(2, plain('看 https://evil.example')),
        groupMsg(3, plain('{"url":"/uploads/messages/a.jpg"}'), type: 2),
        groupMsg(4, plain('{"url":"/uploads/messages/a.pdf"}'), type: 4),
        groupMsg(5, '', type: 6, notice: '{"action":"joined","name":"carol"}'),
        groupMsg(6, replayed),
        groupMsg(7, seenBefore),
      ];
    });
    await show(tester, const GroupChatScreen(groupId: _gid));
    expect(find.text('真消息'), findsOneWidget);
    // 重放的那条整个不出现，也不留占位
    expect(find.text(t.t('preview_encrypted_message')), findsNothing);
    expect(find.text(t.t('msg_unencrypted')), findsNWidgets(3));
    expect(find.textContaining('evil.example'), findsNothing);
    expect(find.byType(EncryptedImage), findsNothing);
    expect(find.text(t.t('group_notice_joined').replaceAll('{name}', 'carol')),
        findsOneWidget);
    expect(fetched, isEmpty);
    await close(tester);
  });

  testWidgets('群聊文件气泡和文字气泡同色，与私聊一致', (tester) async {
    await prepare(tester);
    await tester.runAsync(() => Hive.box(AppConfig.userBox).put('user_id', uid));
    await tester.runAsync(() async {
      groups.messages = [
        for (final (i, (sender, type, body)) in [
          (_bob, 1, '周末的安排我写好了'),
          (_bob, 4, '{"url":"/uploads/messages/a.pdf","name":"plan.pdf","size":2048}'),
          (uid, 1, '收到'),
          (uid, 4, '{"url":"/uploads/messages/b.zip","name":"mine.zip","size":4096}'),
        ].indexed)
          GroupMessage(
            id: i + 1,
            groupId: _gid,
            fromUserId: sender,
            fromUsername: 'bob',
            messageType: type,
            ciphertext: await encryptGroupV3(
                plaintext: body,
                groupKey: groupKey,
                groupId: _gid,
                senderId: sender,
                messageType: type,
                mid: newMessageId(),
                keyVersion: 1),
            messageKey: 'k$i',
            isRecalled: false,
            sentAt: DateTime.fromMillisecondsSinceEpoch(1700000000000 + i * 1000),
          ),
      ];
    });
    await show(tester, const GroupChatScreen(groupId: _gid));
    final meta = AppSkin.classicBlueTheme().extension<ChatBubbleMeta>()!;
    Set<Color?> around(String text) => {
          for (final c in tester.widgetList<Container>(find.ancestor(
              of: find.text(text), matching: find.byType(Container))))
            if (c.decoration case ShapeDecoration(:final color)) color
        };
    expect(around('mine.zip'), contains(meta.sentBgColor));
    expect(around('plan.pdf'), contains(meta.receivedBgColor));
    expect(tester.widget<Text>(find.text('mine.zip')).style?.color,
        meta.sentTextColor);
    await tester.runAsync(() => Hive.box(AppConfig.userBox).delete('user_id'));
    await close(tester);
  });

  testWidgets('私聊附件：不可信的不加载，无密钥的点开才加载，字段乱写不崩，后缀看得见',
      (tester) async {
    await prepare(tester);
    const good = '/uploads/messages/a.bin';
    const keyed = {'file_key': 'AAAA', 'file_iv': 'AAAA'};
    final payloads = [
      (2, {'url': 'https://evil.example/uploads/messages/a.jpg', ...keyed}),
      (5, {'url': 'https://evil.example/a.m4a', ...keyed}),
      (4, {'url': 'https://evil.example/a.pdf', ...keyed}),
      (2, {'url': good}),
      (5, {'url': good, 'duration': 'x', 'name': 1, 'file_key': 3}),
      (4, {'url': good, 'size': 'x', 'name': '发票.pdf${'长' * 90}.exe', ...keyed}),
      (10, {'duration': 'x', 'reason': 5, 'connected': 1}),
    ];
    await tester.runAsync(() => MessageCacheService().saveChatMessages(_conv, [
          for (final (i, p) in payloads.indexed)
            Message(
              id: i + 1,
              messageKey: 'm$i',
              senderUserId: _bob,
              senderDeviceId: 'd',
              encryptedContent: 'x',
              messageType: p.$1,
              isPreKeyMessage: false,
              sentAt: 1000 + i,
              decryptedContent: jsonEncode(p.$2),
            ).toJson(),
        ]));
    await show(
        tester,
        const ChatScreen(
            conversationId: _conv, contactId: _bob, contactName: 'Bob'));
    expect(tester.takeException(), isNull);
    expect(find.text(t.t('attachment_untrusted')), findsNWidgets(3));
    expect(find.text(t.t('attachment_unencrypted')), findsNWidgets(2));
    expect(find.byType(EncryptedImage), findsOneWidget);
    expect(fetched, isEmpty);

    final name = find.textContaining('.exe');
    expect(name, findsOneWidget);
    final box = tester.renderObject<RenderBox>(name);
    final painter = TextPainter(
      text: TextSpan(
          text: tester.widget<Text>(name).data,
          style: DefaultTextStyle.of(tester.element(name))
              .style
              .merge(tester.widget<Text>(name).style)),
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: box.size.width);
    expect(box.size.height, greaterThanOrEqualTo(painter.height));
    expect(tester.widget<Text>(name).maxLines, isNull);

    await tester.tap(find.byType(EncryptedImage));
    await settle(tester);
    expect(fetched.map((u) => u.path).toSet(), {good});
    await close(tester);
  });

  // 对方能写的任意内容。首尾两条是正常文字，用来确认整个列表都构建了。
  const urls = [
    'http://[192.168./uploads/messages/a.jpg',
    'http://192.168.1.1:99999999/uploads/messages/a.jpg',
    'http://localhost:8080:x/uploads/messages/a.jpg',
    'https://bat-talk.example.com:x/uploads/messages/a.jpg',
    'http://192.168.%/%',
    '/uploads/messages/%',
    '/uploads/messages/%ff',
    '/uploads/messages/..',
    '::::',
    '\u0000',
  ];
  const good = '/uploads/messages/a.bin';
  final hostile = <String>[
    for (final u in urls) jsonEncode({'url': u}),
    '',
    'null',
    '[]',
    '{',
    '1e400',
    '{"url":{}}',
    '{"url":"\\ud800"}',
    '[' * 3000,
    '{"url":"$good","name":"\\ud800.pdf\\udfff","size":1e400,"duration":1e400}',
    '{"url":"$good","name":"${'\\ud83d' * 60}","size":1e300,"duration":1e300}',
    '{"url":"$good","name":[],"size":-1,"duration":{},"file_key":"%","file_iv":"%"}',
    '{"url":"$good","size":9223372036854775807,"duration":9223372036854775807,'
        '"file_key":"","file_iv":1}',
    '{"connected":true,"duration":1e300,"reason":[]}',
    '{"connected":"x","duration":"x","reason":{}}',
    '[贴纸] ../../x',
    '[贴纸] bat/none',
  ];
  final hostileRows = [
    (1, '最早一条'),
    for (final type in const [0, 1, 2, 3, 4, 5, 7, 10, 99])
      for (final p in hostile) (type, p.length > 200 && type != 2 ? '{' : p),
    (1, '最新一条'),
  ];

  Future<void> expectAllBuilt(WidgetTester tester) async {
    for (var i = 0; i < 20 && find.text('最早一条').evaluate().isEmpty; i++) {
      await settle(tester);
    }
    expect(tester.takeException(), isNull);
    expect(find.text('最早一条'), findsOneWidget);
    expect(find.text('最新一条'), findsOneWidget);
    expect(find.byType(ErrorWidget), findsNothing);
  }

  testWidgets('私聊：任意内容都不会让气泡构建报错', (tester) async {
    await prepare(tester);
    // 缓存最多 200 条，分两批
    for (final half in [0, 1]) {
      final rows = [
        hostileRows.first,
        for (final (i, r) in hostileRows.indexed)
          if (i > 0 && i < hostileRows.length - 1 && i % 2 == half) r,
        hostileRows.last,
      ];
      await tester.runAsync(() => MessageCacheService().saveChatMessages(_conv, [
            for (final (i, r) in rows.indexed)
              Message(
                id: i + 1,
                messageKey: 'h$half-$i',
                senderUserId: i.isEven ? _bob : uid,
                senderDeviceId: 'd',
                encryptedContent: 'x',
                messageType: r.$1,
                isPreKeyMessage: false,
                // 时间由服务器给，也可能乱写
                sentAt: i == 0
                    ? -(1 << 50)
                    : i == rows.length - 1
                        ? 1 << 50
                        : 1000 + i,
                decryptedContent: r.$2,
              ).toJson(),
          ].reversed.toList()));
      await show(
          tester,
          ChatScreen(
              key: ValueKey(half),
              conversationId: _conv,
              contactId: _bob,
              contactName: 'Bob'),
          height: 60000);
      await expectAllBuilt(tester);
      await close(tester);
    }
  });

  testWidgets('群聊：任意内容都不会让气泡构建报错', (tester) async {
    await prepare(tester);
    // 第一次进群只拉最近 200 条，分两批
    for (final half in [0, 1]) {
      await tester.runAsync(() async {
        await Hive.box('group_msg_${prefixOf(uid)}$_gid').clear();
        final rows = [
          hostileRows.first,
          for (final (i, r) in hostileRows.indexed)
            if (i > 0 && i < hostileRows.length - 1 && i % 2 == half) r,
          hostileRows.last,
        ];
        groups.messages = [
          for (final (i, r) in rows.indexed)
            groupMsg(
                half * 1000 + i + 1,
                await encryptGroupV3(
                    plaintext: r.$2,
                    groupKey: groupKey,
                    groupId: _gid,
                    senderId: _bob,
                    messageType: r.$1,
                    mid: newMessageId(),
                    keyVersion: 1),
                type: r.$1),
        ];
      });
      await show(tester, GroupChatScreen(key: ValueKey(half), groupId: _gid),
          height: 60000);
      await expectAllBuilt(tester);
      await close(tester);
    }
  });

  testWidgets('首页：推送的重放不改预览，类型不符不显示内容', (tester) async {
    await prepare(tester);
    final ws = WebSocketService()..resetForTest();
    final channel = _Channel();
    ws.channelFactory = (_) => channel;
    addTearDown(ws.resetForTest);
    await tester.runAsync(ws.connect);
    await show(tester, const HomeScreen());
    // 正停在这个会话里：不响提示音（测试环境没有播放器），也不计未读
    ws.activeContactId = _bob;
    addTearDown(() => ws.activeContactId = null);
    Future<String> seal(String text) async => encryptPrivateV3(
          plaintext: text,
          sessionKey: await bob.sessionWith(me.key),
          senderId: _bob,
          recipientId: uid,
          messageType: 1,
          mid: newMessageId(),
          senderFingerprint: bob.fp,
          recipientFingerprint: me.fp,
        );
    final first = (await tester.runAsync(() => seal('第一条')))!;
    final second = (await tester.runAsync(() => seal('第二条')))!;
    Future<Conversation> push(String content, String key, {int type = 1}) async {
      channel.incoming.add(jsonEncode({
        'type': WsMessageType.message,
        'from_user_id': _bob,
        'ciphertext': content,
        'message_key': key,
        'chat_message_type': type,
        'timestamp': 5,
      }));
      await settle(tester);
      return conversations.state.value!.single;
    }

    await push(first, 'a');
    var c = await push(second, 'b');
    expect(c.lastMessage, '第二条');
    c = await push(first, 'c');
    expect(c.lastMessage, '第二条');
    // 沿用原来的 message_key 重放
    c = await push(first, 'a');
    expect(c.lastMessage, '第二条');
    final third = (await tester.runAsync(() => seal('第三条')))!;
    c = await push(third, 'd', type: 2);
    expect(c.lastMessage, t.t('preview_encrypted_message'));

    // 旧缓存能解开、但密钥对不上记录：不显示内容
    final unconfirmed = (await tester.runAsync(() async {
      final stranger = await Person.create();
      await Hive.box(AppConfig.sessionsBox).put(
          legacyFpKey(uid, _bob, stranger.fp),
          legacyCache(await me.sessionWith(stranger.key)));
      return stranger.sealTo(me.key, 'secret');
    }))!;
    c = await push(unconfirmed, 'e');
    expect(c.lastMessage, t.t('msg_unconfirmed_key'));
    await close(tester);
  });

  SyncCoordinator syncWith(FakeSyncServer server) => SyncCoordinator.test(
      api: server,
      currentAccount: () => (prefix: prefixOf(uid), userId: uid));

  Message plain(int id, String text, {required int sender}) => Message(
        id: id,
        messageKey: 'k$id',
        senderUserId: sender,
        senderDeviceId: 'd',
        encryptedContent: 'c',
        messageType: 1,
        isPreKeyMessage: false,
        sentAt: id,
        decryptedContent: text,
      );

  testWidgets('聊天页静止后不再有帧和重建；未接来电的文案分双方', (tester) async {
    await prepare(tester);
    Message record(int id, int sender, String reason) => Message(
          id: id,
          messageKey: 'c$id',
          senderUserId: sender,
          senderDeviceId: 'd',
          encryptedContent: 'x',
          messageType: AppConfig.messageTypeCall,
          isPreKeyMessage: false,
          sentAt: 1000 + id,
          decryptedContent:
              jsonEncode({'duration': 0, 'reason': reason, 'connected': false}),
        );
    await tester.runAsync(() => MessageCacheService().saveChatMessages(_conv, [
          record(6, uid, 'hangup').toJson(),
          record(5, _bob, 'error').toJson(),
          record(4, _bob, 'hangup').toJson(),
          record(3, _bob, 'offline').toJson(),
          record(2, _bob, 'timeout').toJson(),
          record(1, uid, 'timeout').toJson(),
        ]));
    await show(
        tester,
        const ChatScreen(
            conversationId: _conv, contactId: _bob, contactName: 'Bob'));
    expect(find.text('语音通话 · 未接来电'), findsNWidgets(4));
    expect(find.text('语音通话 · 未接听'), findsOneWidget);
    expect(find.text('语音通话 · 已取消'), findsOneWidget);

    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    var frames = 0, rebuilds = 0;
    debugOnRebuildDirtyWidget = (_, __) => rebuilds++;
    for (var i = 0; i < 60; i++) {
      if (tester.binding.hasScheduledFrame) frames++;
      await tester.pump(const Duration(microseconds: 16667));
    }
    debugOnRebuildDirtyWidget = null;
    debugPrint('聊天页静止 1 秒：$frames 帧，重建 $rebuilds 次');
    expect(frames, 0);
    expect(rebuilds, 0);
    await close(tester);
  });

  testWidgets('聊天页：推送被判为重放、列表里却没有这条时，补拉出来', (tester) async {
    await prepare(tester);
    final ws = WebSocketService()..resetForTest();
    final channel = _Channel();
    ws.channelFactory = (_) => channel;
    addTearDown(ws.resetForTest);
    await tester.runAsync(ws.connect);
    final server = FakeSyncServer();
    await show(
        tester,
        const ChatScreen(
            conversationId: _conv, contactId: _bob, contactName: 'Bob'),
        overrides: [
          syncCoordinatorProvider.overrideWithValue(syncWith(server))
        ]);
    // 会话列表预览先登记过这条，聊天页还没有
    final content = (await tester.runAsync(() async {
      final content = await encryptPrivateV3(
          plaintext: '新消息',
          sessionKey: await bob.sessionWith(me.key),
          senderId: _bob,
          recipientId: uid,
          messageType: 1,
          mid: newMessageId(),
          senderFingerprint: bob.fp,
          recipientFingerprint: me.fp);
      await signal.decryptMessage(
          encryptedContent: content,
          contactUserId: _bob,
          senderUserId: _bob,
          messageType: 1,
          messageId: 3,
          messageKey: null);
      return content;
    }))!;
    server.private[_conv] = [plain(3, '新消息', sender: _bob)];
    expect(find.text('新消息'), findsNothing);
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.message,
      'from_user_id': _bob,
      'ciphertext': content,
      'message_key': 'k3',
      'chat_message_type': 1,
      'timestamp': 5,
    }));
    await settle(tester);
    expect(find.text('新消息'), findsOneWidget);
    await close(tester);
  });

  testWidgets('首页：没打开过的群，别人入群和新消息的推送都更新群列表的预览，不上报已读',
      (tester) async {
    await prepare(tester);
    groups.list = [await groups.getGroup(_gid)];
    final ws = WebSocketService()..resetForTest();
    final channel = _Channel();
    ws.channelFactory = (_) => channel;
    addTearDown(ws.resetForTest);
    await tester.runAsync(ws.connect);
    final server = FakeSyncServer();
    await show(tester, const HomeScreen(), overrides: [
      syncCoordinatorProvider.overrideWithValue(syncWith(server)),
      // 静音：测试环境没有播放器
      groupMuteProvider.overrideWith((ref) => _MutedGroup()),
    ]);
    Finder row(String text) => find.text(text, skipOffstage: false);
    expect(row('2 人 • 成员'), findsOneWidget);
    final keyRequests = groups.keyRequests.length;

    server.groups[_gid] = [
      groupMsg(1, '', type: 6, notice: '{"action":"joined","name":"小红"}')
    ];
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.groupMemberJoined,
      'timestamp': 0,
      'metadata': {'group_id': _gid, 'new_user_id': 5, 'is_self_added': false},
    }));
    await settle(tester);
    expect(row('小红 加入了群组'), findsOneWidget);

    final sealed = (await tester.runAsync(() => encryptGroupV3(
        plaintext: '新消息',
        groupKey: groupKey,
        groupId: _gid,
        senderId: _bob,
        messageType: 1,
        mid: newMessageId(),
        keyVersion: 1)))!;
    server.groups[_gid]!.add(groupMsg(2, sealed));
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.groupMessage,
      'timestamp': 0,
      'metadata': {'group_id': _gid, 'message_id': 2, 'from_username': 'bob'},
    }));
    await settle(tester);
    expect(row('bob'), findsOneWidget);
    expect(row('新消息'), findsOneWidget);
    expect((groups.readReports, groups.keyRequests.length), (0, keyRequests));

    // 自己被移出：不再拉这个群
    final calls = server.calls.length;
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.groupMemberRemoved,
      'timestamp': 0,
      'metadata': {'group_id': _gid, 'removed_user_id': uid},
    }));
    await settle(tester);
    expect(server.calls.skip(calls).where((c) => c.startsWith('g')), isEmpty);
    await close(tester);
  });

  testWidgets('首页：自己在另一台设备发的，拉消息、更新预览，不响提示音不加未读',
      (tester) async {
    await prepare(tester);
    final ws = WebSocketService()..resetForTest();
    final channel = _Channel();
    ws.channelFactory = (_) => channel;
    addTearDown(ws.resetForTest);
    await tester.runAsync(ws.connect);
    final server = FakeSyncServer();
    await show(tester, const HomeScreen(), overrides: [
      syncCoordinatorProvider.overrideWithValue(syncWith(server))
    ]);
    // 首次记录联系人之前会先拉其他设备的公钥记录
    expect(signal.contactKeys.beforeFirstRecord, isNotNull);
    // 挂载前就连上了，也要补拉一遍
    expect(server.calls, ['events init', 'p$_conv latest=100']);

    server.private[_conv] = [plain(1, '电脑发的', sender: uid)];
    conversations.preview = '电脑发的';
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.selfSync,
      'timestamp': 0,
      'metadata': {'kind': 'private', 'conversation_id': _conv, 'message_id': 1},
    }));
    await settle(tester);
    // 测试环境没有播放器，响提示音会抛异常
    expect(tester.takeException(), isNull);
    final c = conversations.state.value!.single;
    expect((c.lastMessage, c.unreadCount), ('电脑发的', 0));
    final cached = await tester
        .runAsync(() => MessageCacheService().getChatMessages(_conv));
    expect(cached!.single['message_id'], 1);

    // 另一台设备传了群密钥自包：没开群聊页也去领
    const newGroup = 78;
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.selfSync,
      'timestamp': 0,
      'metadata': {'kind': 'group_key', 'group_id': newGroup},
    }));
    await settle(tester);
    expect(groups.keyRequests, [newGroup]);
    await close(tester);
  });

  testWidgets('群聊前台已读：2 秒内的多条合并成一次，离开时把待上报的发出去',
      (tester) async {
    await prepare(tester);
    // 测试环境没有播放器：调用一直不返回，也不让它在本机开服务器
    IOOverrides.global = _NoServer();
    addTearDown(() => IOOverrides.global = null);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.ryanheise.just_audio.methods'),
        (_) => Completer<Object?>().future);
    final ws = WebSocketService()..resetForTest();
    final channel = _Channel();
    ws.channelFactory = (_) => channel;
    addTearDown(ws.resetForTest);
    await tester.runAsync(ws.connect);
    await show(tester, const GroupChatScreen(groupId: _gid));
    final opened = groups.readReports;
    Future<void> push(int id) async {
      channel.incoming.add(jsonEncode({
        'type': WsMessageType.groupMessage,
        'from_user_id': _bob,
        'ciphertext': 'x',
        'message_key': 'n$id',
        'chat_message_type': 1,
        'timestamp': 5,
        'metadata': {'group_id': _gid, 'message_id': id},
      }));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }

    for (var id = 1; id <= 5; id++) {
      await push(id);
    }
    expect(groups.readReports, opened);
    await tester.pump(const Duration(seconds: 2));
    expect(groups.readReports, opened + 1);
    await push(6);
    expect(groups.readReports, opened + 1);
    // 首页平时一直开着，列表不会随群聊页释放
    final list = ProviderScope.containerOf(
            tester.element(find.byType(GroupChatScreen)))
        .listen(groupListProvider, (_, __) {});
    groups.listLoads.clear();
    unawaited(tester.state<NavigatorState>(find.byType(Navigator)).pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const SizedBox())));
    await settle(tester);
    expect(groups.readReports, opened + 2);
    expect(groups.listLoads, [opened + 2], reason: '先上报已读，再刷新群列表');
    list.close();
    await close(tester);
  });

  testWidgets('首页一挂载就开始同步公钥记录，不等 WebSocket；只读时不做', (tester) async {
    for (final writable in [true, false]) {
      await prepare(tester);
      WebSocketService().resetForTest();
      Object? atFirstLoad;
      await show(tester, const HomeScreen(), overrides: [
        syncCoordinatorProvider.overrideWithValue(SyncCoordinator.test(
            api: FakeSyncServer(),
            currentAccount: () =>
                writable ? (prefix: prefixOf(uid), userId: uid) : null)),
        conversationsProvider.overrideWith((ref) {
          atFirstLoad ??= signal.contactKeys.beforeFirstRecord ?? 'none';
          return conversations = _Conversations();
        }),
      ]);
      expect(atFirstLoad, writable ? isA<Function>() : 'none');
      await close(tester);
    }
  });

  testWidgets('搜索：密钥未确认的消息不出现在结果里', (tester) async {
    await prepare(tester);
    Message msg(int id, String text, {bool unconfirmed = false}) => Message(
          id: id,
          messageKey: 'k$id',
          senderUserId: _bob,
          senderDeviceId: 'd',
          encryptedContent: 'c',
          messageType: 1,
          isPreKeyMessage: false,
          sentAt: id,
          decryptedContent: text,
          unconfirmedKey: unconfirmed,
        );
    await show(tester, const HomeScreen(), overrides: [
      messageServiceProvider.overrideWithValue(_History(
          [msg(1, 'needle one'), msg(2, 'needle two', unconfirmed: true)])),
    ]);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 80));
    await settle(tester);
    await tester.tap(find.text(t.t('search')).hitTestable().first);
    await settle(tester);
    await tester.enterText(find.byType(TextField).last, 'needle');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await settle(tester);
    Finder hit(String s) => find.textContaining(s, findRichText: true);
    expect(hit('needle one'), findsOneWidget);
    expect(hit('needle two'), findsNothing);
    await close(tester);
  });
}
