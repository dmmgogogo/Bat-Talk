// v3 接入后的界面：群里的明文不当普通消息、重放不显示、附件不可信不加载、标注。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/encrypted_image.dart';
import 'package:bat_talk/ui/screens/groups/group_chat_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'contact_key_test_helpers.dart';

const _gid = 77, _bob = 900, _conv = 55;

class _Groups extends GroupService {
  List<GroupMessage> messages = [];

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
  Future<List<Group>> getUserGroups() async => [];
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
  Future<void> markAllGroupMessagesRead(int groupId) async {}
}

class _NoFriends extends FriendService {
  @override
  Future<List<Friend>> getFriendList() async => [];
}

class _Conversations extends ConversationsNotifier {
  _Conversations() : super(MessageService());

  @override
  Future<List<Conversation>> fetchConversations() async => [
        Conversation(
          id: _conv,
          contactUserId: _bob,
          contactUsername: 'bob',
          contactDisplayName: 'Bob',
          lastMessage: '',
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
    await openMemoryBox('chat_msg_$_conv');
    await openMemoryBox('group_msg_$_gid');
  });

  Future<void> prepare(WidgetTester tester) async {
    await tester.runAsync(() async {
      await keys.clear();
      await Hive.box('chat_msg_$_conv').clear();
      await Hive.box('group_msg_$_gid').clear();
      uid++;
      for (final c in ['c$_bob', 'g$_gid']) {
        await openMemoryBox(MessageIdLedger.boxName(prefixOf(uid), c));
      }
      me = await Person.create();
      bob = await Person.create();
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
      {List<Override> overrides = const []}) async {
    mockPlugins();
    tester.view.physicalSize = const Size(400, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        groupServiceProvider.overrideWithValue(groups),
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
    // 群聊页 dispose 里读 ref 会抛错，是改动前就有的
    tester.takeException();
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
              legacyFormat: i == 6,
            ).toJson(),
        ]));
    await show(
        tester,
        const ChatScreen(
            conversationId: _conv, contactId: _bob, contactName: 'Bob'));
    expect(tester.takeException(), isNull);
    expect(find.text(t.t('attachment_untrusted')), findsNWidgets(3));
    expect(find.text(t.t('attachment_unencrypted')), findsNWidgets(2));
    expect(find.text(t.t('msg_legacy_format')), findsOneWidget);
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
    await tester.tap(find.text(t.t('search')).first);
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
