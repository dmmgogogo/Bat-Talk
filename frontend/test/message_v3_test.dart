// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 消息格式 v3 接入业务（规格 1.4）：核对发送者、类型、群、版本，识别重放，新旧互通。
// 服务器是本机回环上的假服务器，可以任意伪造响应。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/e2ee_flags.dart';
import 'package:bat_talk/services/e2ee/message_codec_v3.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/services/sync/sync_models.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

/// 发往正式域名的请求都改道到本机，测试不会碰到线上。
class _Loopback extends HttpOverrides {
  _Loopback(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, port);
}

void main() {
  const bobId = 900, carolId = 901, gid = 77;
  final signal = SignalProtocolService();
  final contacts = signal.contactKeys;
  final groupKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
  final duplicate = throwsA(isA<DuplicateMessageException>());
  Matcher mismatch(String field) => throwsA(isA<E2eeContextMismatchException>()
      .having((e) => e.field, 'field', field));

  late Directory hiveDir;
  late HttpServer http;
  late Box keys;
  late FakeKeySource source;
  late Person me, bob, mallory;
  var uid = 12000, convId = 300;
  var code = 200;
  var history = <Map<String, dynamic>>[];
  var conversations = <Map<String, dynamic>>[];

  setUpAll(() async {
    hiveDir = await Directory.systemTemp.createTemp('message_v3');
    Hive.init(hiveDir.path);
    keys = await Hive.openBox(AppConfig.keysBox);
    await Hive.openBox(AppConfig.sessionsBox);
    await Hive.openBox(AppConfig.userBox);
    await (await Hive.openBox(AppConfig.settingsBox)).put('app_language', 'zh');
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    HttpOverrides.global = _Loopback(http.port);
    http.listen((request) async {
      final query = request.uri.queryParameters;
      final before = int.tryParse(query['before_message_id'] ?? '');
      final after = int.tryParse(query['after_message_id'] ?? '');
      final rows = [
        for (final m in history)
          if ((before == null || m['message_id'] < before) &&
              (after == null || m['message_id'] > after))
            m
      ]..sort((a, b) => after == null
          ? b['message_id'].compareTo(a['message_id'])
          : a['message_id'].compareTo(b['message_id']));
      final limit = int.parse(query['limit'] ?? '20');
      final ids = [for (final r in rows.take(limit)) r['message_id'] as int];
      final size = int.parse(query['page_size'] ?? '20');
      final page = int.parse(query['page'] ?? '1');
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'code': code,
        'data': {
          'messages': rows.take(limit).toList(),
          'has_more': rows.length > limit,
          'next_after_id': ids.fold(0, (a, b) => a > b ? a : b),
          'min_available_id': 0,
          'conversations':
              conversations.skip((page - 1) * size).take(size).toList(),
        },
      }));
      await request.response.close();
    });
  });

  tearDownAll(() async {
    HttpOverrides.global = null;
    await http.close(force: true);
  });

  Future<void> login(int userId, Person person) async {
    await keys.put(
        '${prefixOf(userId)}local_keypair', await person.storedJson());
    await signal.initialize(
        userId: userId, deviceId: AppConfig.defaultDeviceId);
  }

  setUp(() async {
    await keys.clear();
    uid++;
    convId++;
    history = [];
    conversations = [];
    me = await Person.create();
    bob = await Person.create();
    mallory = await Person.create();
    source = FakeKeySource()..current[bobId] = bob.key.base64;
    contacts
      ..resetForTest()
      ..source = source;
    await login(uid, me);
    SyncCoordinator().currentAccount =
        () => (prefix: prefixOf(uid), userId: uid);
    await contacts.refresh(bobId);
  });

  tearDown(() => signal.sendV3 = kSendV3);

  /// [from] 发给 [to] 的 v3 私聊密文，默认是 bob 发给我。
  Future<String> seal(String text,
      {int type = 1,
      int sid = bobId,
      int? rid,
      Person? from,
      Person? to,
      Uint8List? mid}) async {
    final sender = from ?? bob, recipient = to ?? me;
    return encryptPrivateV3(
      plaintext: text,
      sessionKey: await sender.sessionWith(recipient.key),
      senderId: sid,
      recipientId: rid ?? uid,
      messageType: type,
      mid: mid ?? newMessageId(),
      senderFingerprint: sender.fp,
      recipientFingerprint: recipient.fp,
    );
  }

  Future<DecryptedMessage> open(String content,
          {int contact = bobId,
          int? sender = bobId,
          int type = 1,
          int? id = 1,
          String? key = 'k',
          bool localOnly = false}) =>
      signal.decryptMessage(
          encryptedContent: content,
          contactUserId: contact,
          senderUserId: sender,
          messageType: type,
          messageId: id,
          messageKey: key,
          localOnly: localOnly);

  Map<String, dynamic> row(int id, String content,
          {int sender = bobId, int type = 1}) =>
      {
        'message_id': id,
        'message_key': 'k$id',
        'sender_user_id': sender,
        'encrypted_content': content,
        'message_type': type,
        'sent_at': 1000 + id,
      };

  test('发送开关默认开', () => expect(signal.sendV3, isTrue));

  group('私聊', () {
    test('开关关：发 v2，旧版能解；开：发 v3，对方按 v3 能解；两种自己都能读', () async {
      signal.sendV3 = false;
      final old = await signal.encryptMessage(
          plaintext: '旧', recipientUserId: bobId, messageType: 1);
      expect(SignalProtocolService.messageVersion(old), 2);
      expect(await bob.openFrom(me.key, old), '旧');
      expect((await open(old, sender: uid)).text, '旧');

      signal.sendV3 = true;
      final content = await signal.encryptMessage(
          plaintext: '新', recipientUserId: bobId, messageType: 7);
      final e = parsePrivateV3(content);
      final opened = await decryptPrivateV3(
        envelope: e,
        sessionKey: await bob.sessionWith(me.key),
        expectedSenderId: uid,
        myUserId: bobId,
        peerUserId: uid,
        expectedMessageType: 7,
        expectedSenderFingerprint: me.fp,
        expectedRecipientFingerprint: bob.fp,
      );
      expect(opened.plaintext, '新');
      expect((await open(content, sender: uid, type: 7)).text, '新');
      // 开着时照样能读对方的旧格式
      expect((await open(await bob.sealTo(me.key, 'v2'))).text, 'v2');
    });

    test('开关关着也能读 v3', () async {
      signal.sendV3 = false;
      expect((await open(await seal('hi'))).text, 'hi');
    });

    test('通话记录不传类型：按通话记录的类型加密', () async {
      signal.sendV3 = true;
      final content =
          await signal.encryptMessage(plaintext: '{}', recipientUserId: bobId);
      expect(parsePrivateV3(content).messageType, AppConfig.messageTypeCall);
    });

    test('服务器把我发的消息说成对方发的，或反过来：拒绝', () async {
      signal.sendV3 = true;
      final mine = await signal.encryptMessage(
          plaintext: 'x', recipientUserId: bobId, messageType: 1);
      await expectLater(open(mine), mismatch('sid'));
      final his = await seal('x');
      await expectLater(open(his, sender: uid), mismatch('sid'));
      await expectLater(open(his, sender: carolId), mismatch('sid'));
    });

    test('换类型、搬到别人的会话：拒绝', () async {
      await expectLater(open(await seal('x'), type: 2), mismatch('t'));
      // carol 用同一把公钥，指纹也对得上，只能靠双方 ID 拦下
      source.current[carolId] = bob.key.base64;
      await contacts.refresh(carolId);
      final content = await seal('x');
      await expectLater(open(content, contact: carolId), mismatch('rid'));
      await expectLater(open(content, contact: carolId, sender: null),
          mismatch('rid'));
    });

    test('版本只看字段：改版本号解不开，不认识的版本拒绝', () async {
      String relabel(String content, Object? v) {
        final json = jsonDecode(utf8.decode(base64Decode(content))) as Map;
        return base64Encode(utf8.encode(jsonEncode({...json, 'v': v})));
      }

      await expectLater(open(relabel(await seal('x'), 2)), throwsA(anything));
      final v2 = await bob.sealTo(me.key, 'x');
      await expectLater(
          open(relabel(v2, 3)), throwsA(isA<E2eeMalformedException>()));
      await expectLater(open(relabel(v2, 4)),
          throwsA(isA<E2eeUnsupportedVersionException>()));
    });

    test('未确认的密钥：不自动解开；查看后带标记，也不能用它的 mid 顶掉真消息', () async {
      final mid = newMessageId();
      final fake = await seal('fake', from: mallory, mid: mid);
      await expectLater(open(fake), throwsA(isA<UnconfirmedKeyException>()));
      source.byFingerprint[mallory.fp] = mallory.key.base64;
      final viewed = await signal.decryptWithUnconfirmedKey(
          encryptedContent: fake,
          contactUserId: bobId,
          senderUserId: bobId,
          messageType: 1);
      expect((viewed.text, viewed.unconfirmedKey, viewed.mid),
          ('fake', true, null));
      expect((await open(await seal('real', mid: mid), id: 9)).text, 'real');
    });

    test('没有公钥记录时，localOnly 不联网', () async {
      await keys.delete(recordKey(uid, bobId));
      source.currentCalls.clear();
      await expectLater(
          open(await seal('x'), localOnly: true), throwsStateError);
      expect(source.calls, 0);
    });

  });

  group('去重', () {
    test('同一个 mid 只认 ID 最小的', () async {
      final content = await seal('x');
      await open(content, id: 10);
      await open(content, id: 10);
      await expectLater(open(content, id: 11), duplicate);
      await open(content, id: 5);
      await expectLater(open(content, id: 10), duplicate);
    });

    test('推送没有 ID：同一个 message_key 不算重放，换一个就算；之后能绑上 ID', () async {
      final content = await seal('x');
      await open(content, id: null, key: 'a');
      await open(content, id: null, key: 'a');
      await expectLater(open(content, id: null, key: 'b'), duplicate);
      await open(content, id: 7, key: 'a');
      await expectLater(open(content, id: null, key: 'c'), duplicate);
    });

    test('自己发出前已登记：推送回来的认不出，拉取到的认得', () async {
      signal.sendV3 = true;
      final content = await signal.encryptMessage(
          plaintext: 'x', recipientUserId: bobId, messageType: 1);
      await expectLater(open(content, sender: uid, id: null), duplicate);
      expect((await open(content, sender: uid, id: 3)).text, 'x');
    });

    test('清空聊天、退出再登录都不丢；按账号隔离', () async {
      final content = await seal('x');
      await open(content, id: 5);
      await MessageCacheService().clearChatMessages(convId);
      await Hive.box(AppConfig.userBox).clear();
      final other = uid + 5000;
      await login(other, me);
      await contacts.refresh(bobId);
      // 另一个账号的会话里同一个 mid 不受影响
      const ledger = MessageIdLedger();
      final mid = base64Encode(parsePrivateV3(content).mid);
      expect(
          await ledger.claim(prefixOf(other), 'c$bobId', bobId, mid,
              id: 9, messageKey: ''),
          isTrue);
      await login(uid, me);
      await expectLater(open(content, id: 6), duplicate);
    });

    test('别的群成员照抄 mid，压不掉原来那条', () async {
      const ledger = MessageIdLedger();
      Future<bool> claim(int sender, int id) =>
          ledger.claim(prefixOf(uid), 'g$gid', sender, 'm',
              id: id, messageKey: '');
      expect(await claim(carolId, 4), isTrue);
      expect(await claim(bobId, 5), isTrue);
      expect(await claim(bobId, 6), isFalse);
      final rows = [(5, bobId), (4, carolId)];
      expect(
          keepSmallestId(rows,
              midOf: (_) => 'm', senderOf: (r) => r.$2, idOf: (r) => r.$1),
          rows);
    });

    test('每个账号只有一个 box，不随会话增加', () async {
      const ledger = MessageIdLedger();
      for (var c = 0; c < 30; c++) {
        await ledger.claim(prefixOf(uid), 'c$c', c, 'm', id: 1, messageKey: '');
      }
      final name = MessageIdLedger.boxName(prefixOf(uid));
      expect(Hive.box(name).length, 30);
      final files = hiveDir.listSync().map((f) => f.path.split('/').last);
      expect(files.where((f) => f.startsWith(name) && f.endsWith('.hive')),
          ['$name.hive']);
    });

    test('批量：结束时才一起写，期间就能认出重放；中途出错也写', () async {
      const ledger = MessageIdLedger();
      Future<bool> claim(String mid, int id) => ledger
          .claim(prefixOf(uid), 'c1', bobId, mid, id: id, messageKey: '');
      await claim('first', 1);
      final box = Hive.box(MessageIdLedger.boxName(prefixOf(uid)));
      await expectLater(
          ledger.batch(() async {
            expect(await claim('a', 5), isTrue);
            expect(await claim('a', 6), isFalse);
            expect(await claim('b', 7), isTrue);
            expect(box.length, 1);
            throw StateError('x');
          }),
          throwsStateError);
      expect(box.length, 3);
      expect(await claim('a', 6), isFalse);
    });

    test('列表里同 mid 留最小 ID，临时 ID 让位给服务端 ID', () {
      List<int> kept(List<(int, String?)> rows) =>
          [
            for (final r in keepSmallestId(rows,
                midOf: (r) => r.$2, senderOf: (r) => 1, idOf: (r) => r.$1))
              r.$1
          ];
      expect(kept([(9, 'a'), (8, null), (5, 'a'), (5, 'b')]), [8, 5, 5]);
      expect(kept([(1766400000000, 'a'), (5, 'a')]), [5]);
      expect(kept([(-1, 'a'), (0, 'a')]), [-1]);
    });
  });

  group('消息列表', () {
    Future<List<Message>> settled(MessagesNotifier notifier) async {
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return (notifier.state as AsyncData<List<Message>>).value;
    }

    MessagesNotifier openChat() {
      final notifier = MessagesNotifier(MessageService(), convId, bobId);
      addTearDown(notifier.dispose);
      return notifier;
    }

    test('重放换了新 ID：只显示最早那条，重新进入也一样', () async {
      final content = await seal('x');
      history = [row(3, content), row(8, content)];
      expect((await settled(openChat())).map((m) => m.id), [3]);
      history.add(row(9, content));
      await MessageCacheService().clearChatMessages(convId);
      expect((await settled(openChat())).map((m) => m.id), [3]);
    });

    test('翻页时先看到较大的 ID：翻到原消息后换成它', () async {
      final content = await seal('x');
      history = [
        row(1, content),
        for (var i = 2; i <= 201; i++) row(i, await seal('m$i')),
        row(300, content),
      ];
      final notifier = openChat();
      expect((await settled(notifier)).map((m) => m.id), contains(300));
      await notifier.loadMore();
      final ids = (await settled(notifier)).map((m) => m.id);
      expect(ids, contains(1));
      expect(ids, isNot(contains(300)));
      expect(ids, hasLength(201));
    });

    test('先收到推送、再拉取到：合并成一条', () async {
      history = [row(1, await seal('first'))];
      final notifier = openChat();
      await settled(notifier);
      final content = await seal('pushed');
      final pushed = await MessageService().open(
          Message(
            id: DateTime.now().millisecondsSinceEpoch,
            messageKey: 'k2',
            senderUserId: bobId,
            senderDeviceId: '',
            encryptedContent: content,
            messageType: 1,
            isPreKeyMessage: false,
            sentAt: 1002,
          ),
          bobId);
      notifier.addMessage(pushed);
      history.add(row(2, content));
      await notifier.loadMessages();
      expect((await settled(notifier)).map((m) => m.id), [2, 1]);
    });

    test('自己发的：发出后登记 ID，服务器换 ID 重放不显示', () async {
      history = [row(1, await seal('first'))];
      final notifier = openChat();
      await settled(notifier);
      signal.sendV3 = true;
      final content = await signal.encryptMessage(
          plaintext: 'mine', recipientUserId: bobId, messageType: 1);
      final sent = Message.fromJson(row(4, content, sender: uid))
          .copyWith(decryptedContent: 'mine');
      notifier.addMessage(sent);
      await notifier.confirmSent(sent);
      history.addAll([row(4, content, sender: uid), row(6, content, sender: uid)]);
      await notifier.loadMessages();
      expect((await settled(notifier)).map((m) => m.id), [4, 1]);
    });

    test('响应里自带的明文、mid 一律不采用', () async {
      history = [
        {
          ...row(1, 'garbage'),
          'decrypted_content': 'forged',
          'mid': 'forged',
        }
      ];
      final m = (await settled(openChat())).single;
      expect((m.decryptedContent, m.mid), (null, null));
    });

    test('getMessages、pullNewMessages 都丢弃响应里的 decrypted_content', () async {
      history = [
        {...row(1, 'garbage'), 'decrypted_content': 'forged'}
      ];
      final loaded = await MessageService()
          .getMessages(conversationId: convId, contactUserId: bobId);
      expect(loaded.single.decryptedContent, isNull);
      final pulled = await MessageService().pullNewMessages();
      expect(pulled.single.decryptedContent, isNull);
    });

    test('会话列表预览：能解开但密钥未确认的不显示内容', () async {
      await Hive.box(AppConfig.sessionsBox).put(
          legacyFpKey(uid, bobId, mallory.fp),
          legacyCache(await me.sessionWith(mallory.key)));
      final content = await mallory.sealTo(me.key, 'secret');
      expect((await open(content)).text, 'secret');
      conversations = [
        {
          'conversation_id': 1,
          'contact_user_id': bobId,
          'last_message': content,
          'last_message_type': 1,
        }
      ];
      expect((await MessageService().getConversations()).single.lastMessage,
          const AppText(AppLanguage.zh).t('msg_unconfirmed_key'));
    });

    test('主动联系过：发送成功才算；收到消息、通话记录、发送失败、中途换账号都不算', () async {
      Future<void> send({int type = 1}) => MessageService().sendMessage(
          recipientUserId: bobId, encryptedContent: 'c', messageType: type);
      expect((await open(await seal('hi'))).text, 'hi');
      expect(contacts.hasContacted(bobId), isFalse);
      await send(type: AppConfig.messageTypeCall);
      expect(contacts.hasContacted(bobId), isFalse);
      code = 500;
      await expectLater(send(), throwsException);
      code = 200;
      expect(contacts.hasContacted(bobId), isFalse);

      final first = uid;
      final sending = send();
      await login(++uid, me);
      await sending;
      expect(contacts.hasContacted(bobId), isFalse);
      await login(first, me);
      expect(contacts.hasContacted(bobId), isFalse);

      await send();
      expect(contacts.hasContacted(bobId), isTrue);
      await login(uid, me);
      expect(contacts.hasContacted(bobId), isFalse);
    });

    test('mid 随缓存保存', () {
      final m = Message.fromJson(row(1, 'c'))
          .copyWith(decryptedContent: 'x', mid: 'm');
      expect(Message.fromJson(m.toJson()).mid, 'm');
    });

    test('getMessages、pullNewMessages 返回的就已去重（搜索直接用它）', () async {
      final content = await seal('x');
      // 按 ID 倒序返回：8 先登记，之后 3 更小也能登记，两条都解得开
      history = [row(3, content), row(8, content)];
      final loaded = await MessageService()
          .getMessages(conversationId: convId, contactUserId: bobId);
      expect(loaded.map((m) => m.id), [3]);
      final other = await seal('y');
      history = [row(13, other), row(18, other)];
      expect((await MessageService().pullNewMessages()).map((m) => m.id), [13]);
    });

    test('缓存里没解开的，重试时发现是重放：移除，不留占位', () async {
      final content = await seal('x');
      await open(content, id: 3);
      await expectLater(
          MessageService()
              .redecryptLocally(Message.fromJson(row(8, content)), bobId),
          duplicate);
      // 只读，不联网同步，只剩本机重试这一步
      SyncCoordinator().currentAccount = () => null;
      final other = await seal('y');
      await MessageCacheService().saveChatMessages(
          convId, [row(9, other), row(8, content)]);
      expect((await settled(openChat())).map((m) => (m.id, m.decryptedContent)),
          [(9, 'y')]);
      expect(await MessageCacheService().getChatMessages(convId), hasLength(1));
    });

    test('会话超过一页时全部拉回来，不只有前 20 个', () async {
      conversations = [
        for (var id = 1; id <= 230; id++)
          {'conversation_id': id, 'contact_user_id': id, 'last_message_id': id}
      ];
      final list = await MessageService().getConversations();
      expect([for (final c in list) c.id], [for (var i = 1; i <= 230; i++) i]);
      expect(list.last.lastMessageId, 230);
    });

    test('会话列表预览：多个没记录过的联系人，公钥合并成一次查，顺序不变', () async {
      final people = <int, Person>{};
      final batches = <List<int>>[];
      conversations = [];
      for (var id = 910; id < 914; id++) {
        final p = people[id] = await Person.create();
        conversations.add({
          'conversation_id': id,
          'contact_user_id': id,
          'last_message': await p.sealTo(me.key, 'hi$id'),
          'last_message_type': 1,
        });
      }
      contacts.source = ServerContactKeySource(lookup: (ids) async {
        batches.add(ids);
        return {for (final id in ids) id: people[id]!.key.base64};
      });
      final list = await MessageService().getConversations();
      expect([for (final c in list) c.lastMessage],
          ['hi910', 'hi911', 'hi912', 'hi913']);
      expect(batches, [
        [910, 911, 912, 913]
      ]);
    });

    test('能不能同步：正式登录、账号一致、身份可写，缺一不可', () async {
      final box = Hive.box(AppConfig.userBox);
      addTearDown(box.clear);
      SyncAccount? now() => SyncCoordinator.defaultAccount();
      Future<void> full() =>
          box.putAll({'token': 't', 'user_id': uid, 'auth_state': 'full'});
      final ok = (prefix: prefixOf(uid), userId: uid);
      expect(now(), isNull, reason: '没有登录');
      await full();
      expect(now(), ok);
      await AuthSession.markPending();
      expect(now(), isNull, reason: '待授权');
      await full();
      await box.put('user_id', uid + 1);
      expect(now(), isNull, reason: 'token 已是新账号，加密服务还是旧账号');
      await full();
      await keys.put('${prefixOf(uid)}identity_mismatch', true);
      expect(now(), isNull, reason: '身份只读');
      await keys.delete('${prefixOf(uid)}identity_mismatch');
      expect(now(), ok);
      await keys.delete('${prefixOf(uid)}local_keypair');
      expect(now(), isNull, reason: '本机没有身份钥');
    });

    test('会话列表预览：核对发送者和重放；旧后端没有这两个字段时照旧', () async {
      Future<String> preview(String content, {int? id, int? sender}) async {
        conversations = [
          {
            'conversation_id': 1,
            'contact_user_id': bobId,
            'last_message': content,
            'last_message_type': 1,
            if (id != null) 'last_message_id': id,
            if (sender != null) 'last_message_sender_id': sender,
          }
        ];
        return (await MessageService().getConversations()).single.lastMessage;
      }

      final content = await seal('hello');
      await open(content, id: 5);
      expect(await preview(content, id: 5, sender: bobId), 'hello');
      expect(await preview(content, id: 9, sender: bobId), '[加密消息]');
      expect(await preview(content, id: 5, sender: uid), '[加密消息]');
      expect(await preview(content), 'hello');
      expect(await preview(content, id: 0, sender: 0), 'hello');
      // 只在预览里见过的也登记：之后换个更大的 ID 就是重放
      final fresh = await seal('fresh');
      expect(await preview(fresh, id: 20, sender: bobId), 'fresh');
      await expectLater(open(fresh, id: 21), duplicate);
    });

    test('会话列表预览：v3 先核对类型和双方', () async {
      var id = 0;
      Map<String, dynamic> conv(String content, int type) => {
            'conversation_id': ++id,
            'contact_user_id': bobId,
            'last_message': content,
            'last_message_type': type,
          };
      conversations = [
        conv(await seal('hello'), 1),
        conv(await seal('{}', type: 2), 2),
        conv(await seal('hello'), 2),
        conv(await seal('hello', rid: carolId), 1),
        conv(await bob.sealTo(me.key, '{}'), 2),
      ];
      final list = await MessageService().getConversations();
      expect(list.map((c) => c.lastMessage),
          ['hello', '[图片]', '[加密消息]', '[加密消息]', '[图片]']);
    });
  });

  group('群聊', () {
    Future<String> sealGroup(String text,
            {int g = gid,
            int sid = bobId,
            int type = 1,
            int kv = 1,
            Uint8List? key,
            Uint8List? mid}) =>
        encryptGroupV3(
            plaintext: text,
            groupKey: key ?? groupKey,
            groupId: g,
            senderId: sid,
            messageType: type,
            mid: mid ?? newMessageId(),
            keyVersion: kv);

    Future<GroupMessageContent> read(String content,
            {int id = 1,
            int g = gid,
            int sender = bobId,
            int type = 1,
            String key = 'k',
            DateTime? sentAt}) =>
        signal.openGroupMessage(GroupMessage(
          id: id,
          groupId: g,
          fromUserId: sender,
          fromUsername: 'u',
          messageType: type,
          ciphertext: content,
          messageKey: key,
          isRecalled: false,
          sentAt: sentAt ?? DateTime(2026),
        ));

    setUp(() => signal.saveGroupKey(gid, groupKey, 1));

    void expectClosed(GroupMessageContent c) =>
        expect((c.text, c.unencrypted, c.duplicate), (null, false, false));

    test('开关关发旧格式，开发 v3，两种都能读', () async {
      for (final v3 in [false, true]) {
        signal.sendV3 = v3;
        final content = await signal.encryptGroupMessage(
            plaintext: 'hi', groupId: gid, messageType: 1);
        expect(SignalProtocolService.messageVersion(content), v3 ? 3 : 1);
        expect((await read(content, sender: uid)).text, 'hi');
      }
    });

    test('发送用本机见过的最高版本', () async {
      final newer = Uint8List(32)..fillRange(0, 32, 9);
      await signal.saveGroupKey(gid, newer, 4);
      signal.sendV3 = true;
      final content = await signal.encryptGroupMessage(
          plaintext: 'hi', groupId: gid, messageType: 1);
      expect(parseGroupV3(content).keyVersion, 4);
      expect((await read(content, sender: uid)).text, 'hi');
    });

    test('换发送者、换类型、换群、换版本：都不显示内容', () async {
      final content = await sealGroup('x');
      expectClosed(await read(content, sender: carolId));
      expectClosed(await read(content, type: 2));
      // 直接写进密钥库，模拟两个群同一把密钥
      await keys.put('${prefixOf(uid)}group_key_78',
          jsonEncode({'key': base64Encode(groupKey), 'version': 1}));
      expectClosed(await read(content, g: 78));
      expectClosed(await read(await sealGroup('x', kv: 2)));
      expect((await read(content)).text, 'x');
    });

    test('重放只认 ID 最小的', () async {
      final content = await sealGroup('x');
      expect((await read(content, id: 5)).text, 'x');
      expect((await read(content, id: 6)).duplicate, isTrue);
      expect((await read(content, id: 3)).text, 'x');
      expect((await read(content, id: 5)).duplicate, isTrue);
    });

    test('不是加密格式的一律标为未加密，不带内容', () async {
      for (final content in [
        '',
        'http://evil.example',
        base64Encode(utf8.encode('plain')),
        base64Encode(utf8.encode('{"url":"http://evil.example/a.jpg"}')),
        '{"url":"http://evil.example/a.jpg"}',
        '[]',
      ]) {
        final c = await read(content, type: 2);
        expect((c.unencrypted, c.text), (true, null), reason: content);
      }
      // 自称加密但解不开的，不算未加密
      for (final outer in [
        {'v': 3},
        {'v': 9, 'iv': 'AA==', 'ciphertext': 'AA=='},
        {'iv': 1, 'ciphertext': 2},
      ]) {
        expectClosed(await read(base64Encode(utf8.encode(jsonEncode(outer)))));
      }
    });

    test('有了更高版本之后还用旧版本发的带标注，之前的历史不带', () async {
      final v3 = await sealGroup('x');
      signal.sendV3 = false; // 历史消息是旧格式
      final v1 = await signal.encryptGroupMessage(
          plaintext: 'y', groupId: gid, messageType: 1);
      final later = DateTime.now().add(const Duration(minutes: 1));
      expect((await read(v3, sentAt: later)).oldKey, isFalse);
      await signal.saveGroupKey(gid, Uint8List(32), 2);
      for (final content in [v3, v1]) {
        expect((await read(content, sentAt: later)).oldKey, isTrue);
        expect((await read(content, sentAt: DateTime(2020))).oldKey, isFalse);
      }
    });
  });

  group('群密钥包裹', () {
    setUp(() => contacts.markContacted([bobId], asUserId: uid));

    Future<String> wrap({int g = gid, int kv = 1, int to = 0}) async =>
        wrapGroupKeyV3(
            groupKey: groupKey,
            sessionKey: await bob.sessionWith(me.key),
            groupId: g,
            keyVersion: kv,
            distributorId: bobId,
            recipientId: to == 0 ? uid : to);
    Future<Uint8List> unwrap(String content, {int g = gid, int kv = 1}) =>
        signal.decryptGroupKey(
            encryptedGroupKey: content,
            distributorUserId: bobId,
            groupId: g,
            keyVersion: kv);
    final failed = throwsA(isA<GroupKeyUnwrapFailedException>());

    test('开关关着也能收 v3；换群、换版本、不是给我的都解不开', () async {
      expect(await unwrap(await wrap()), groupKey);
      await expectLater(unwrap(await wrap(), g: gid + 1), failed);
      await expectLater(unwrap(await wrap(), kv: 2), failed);
      await expectLater(unwrap(await wrap(to: carolId)), failed);
    });

    test('发出的包裹随开关切换', () async {
      signal.sendV3 = false;
      Future<String> send() => signal.encryptGroupKeyForMember(
          groupKey: groupKey, groupId: gid, keyVersion: 2, memberUserId: bobId);
      expect(await bob.openFrom(me.key, await send()), base64Encode(groupKey));
      signal.sendV3 = true;
      expect(
          await unwrapGroupKeyV3(
              content: await send(),
              sessionKey: await bob.sessionWith(me.key),
              groupId: gid,
              keyVersion: 2,
              distributorId: uid,
              recipientId: bobId),
          groupKey);
    });

    test('旧格式包裹：开关打开后只有版本 1 接受', () async {
      signal.sendV3 = false;
      final old = await bob.sealTo(me.key, base64Encode(groupKey), v2: false);
      expect(await unwrap(old, kv: 2), groupKey);
      signal.sendV3 = true;
      expect(await unwrap(old), groupKey);
      await expectLater(
          unwrap(old, kv: 2), throwsA(isA<GroupKeyLegacyWrapException>()));
    });
  });
}
