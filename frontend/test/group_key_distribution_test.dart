// 群密钥分发（规格 1.3）：只给用户亲手选的人，服务器塞进来的成员一律不自动分发。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_key_distributor.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/identity_mismatch_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/voice_recorder_button.dart';
import 'package:bat_talk/ui/screens/groups/create_group_screen.dart';
import 'package:bat_talk/ui/screens/groups/group_chat_screen.dart';
import 'package:bat_talk/ui/screens/groups/invite_friends_screen.dart';
import 'package:bat_talk/ui/screens/groups/pending_members_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'contact_key_test_helpers.dart';

const _gid = 77, _bob = 900, _fake = 666;

class _FakeGroups extends GroupService {
  GroupRole role = GroupRole.owner;
  List<int> withoutKey = [];
  Map<String, dynamic>? myKey;
  int fetches = 0;
  final List<Map<String, dynamic>> uploads = [];
  int version = 0;
  final List<List<int>> invites = [];
  final List<String> created = [];

  @override
  Future<int> createGroup(
      {required String groupName,
      String? description,
      String? avatar,
      bool isPrivate = false}) async {
    created.add(groupName);
    return 79;
  }

  Iterable<Object?> get recipients => uploads.map((k) => k['user_id']);

  @override
  Future<Group> getGroup(int groupId) async => Group(
        id: groupId,
        groupName: 'G',
        ownerId: 1,
        memberCount: 3,
        maxMembers: 500,
        isPrivate: false,
        myRole: role,
        createdAt: DateTime(2026),
      );

  @override
  Future<List<Group>> getUserGroups() async => [await getGroup(_gid)];

  @override
  Future<List<GroupMember>> getGroupMembers(int groupId) async => [
        for (final id in [1, _bob, _fake])
          GroupMember(
            userId: id,
            username: 'u$id',
            displayName: 'User$id',
            role: GroupRole.member,
            joinedAt: DateTime(2026),
            isMuted: false,
          ),
      ];

  @override
  Future<Map<String, dynamic>> getGroupKeyStatus(int groupId) async =>
      {'key_version': 1, 'members_without_key': withoutKey};

  @override
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async {
    fetches++;
    return myKey;
  }

  @override
  Future<int> distributeGroupKey({
    required int groupId,
    required int keyVersion,
    required List<Map<String, dynamic>> keys,
  }) async {
    version = keyVersion;
    uploads.addAll(keys);
    return keys.length;
  }

  @override
  Future<void> inviteMember(
      {required int groupId, required List<int> userIds}) async {
    invites.add(userIds);
  }

  @override
  Future<List<GroupMessage>> getGroupMessages(
          {required int groupId,
          int limit = 20,
          int offset = 0,
          int? afterMessageId}) async =>
      [];

  @override
  Future<void> markAllGroupMessagesRead(int groupId) async {}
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

String _jwt() {
  String seg(Object m) => base64Url.encode(utf8.encode(jsonEncode(m)));
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 999999;
  return '${seg({'alg': 'none'})}.${seg({'exp': exp, 'user_id': 1})}.x';
}

void main() {
  final signal = SignalProtocolService();
  final contacts = signal.contactKeys;
  const t = AppText(AppLanguage.zh);
  final groupKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
  late Box keys, sessions;
  late FakeKeySource server;
  late _FakeGroups groups;
  late GroupKeyDistributor distributor;
  late Person me, bob, mallory;
  var uid = 7000;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('group_keys')).path);
    keys = await openMemoryBox(AppConfig.keysBox);
    sessions = await openMemoryBox(AppConfig.sessionsBox);
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    await (await openMemoryBox(AppConfig.userBox)).put('token', _jwt());
    await openMemoryBox('chat_local_state');
    await openMemoryBox('group_msg_$_gid');
  });

  Future<void> prepare() async {
    await keys.clear();
    await sessions.clear();
    uid++;
    me = await Person.create();
    bob = await Person.create();
    mallory = await Person.create();
    server = FakeKeySource()
      ..current[_bob] = bob.key.base64
      ..current[_fake] = mallory.key.base64;
    contacts
      ..resetForTest()
      ..source = server;
    await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
    await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
    groups = _FakeGroups();
    distributor = GroupKeyDistributor(groups);
  }

  Future<void> verifyBob() async {
    await contacts.refresh(_bob);
    await contacts.markVerified(_bob, verifiedKey: bob.key);
  }

  Future<void> contactBob() => contacts.markContacted([_bob], asUserId: uid);

  Future<Map<String, dynamic>> wrappedBy(Person person,
          {int from = _bob, Uint8List? key}) async =>
      {
        'encrypted_key': await person
            .sealTo(me.key, base64Encode(key ?? groupKey), v2: false),
        'distributor_user_id': from,
        'key_version': 1,
      };

  test('谁能分发给谁', () {
    GroupKeyGrant of(GroupRole? role, {bool hasKey = true}) =>
        GroupKeyGrant.of(myRole: role, hasKey: hasKey);
    expect(of(GroupRole.owner), GroupKeyGrant.anyMember);
    expect(of(GroupRole.admin), GroupKeyGrant.anyMember);
    expect(of(GroupRole.member), GroupKeyGrant.verifiedOnly);
    expect(of(null), GroupKeyGrant.verifiedOnly);
    expect(of(GroupRole.owner, hasKey: false), GroupKeyGrant.none);
    Set<ContactKeyStatus> allowed(GroupKeyGrant g) =>
        ContactKeyStatus.values.where(g.allows).toSet();
    expect(allowed(GroupKeyGrant.none), isEmpty);
    expect(allowed(GroupKeyGrant.verifiedOnly), {ContactKeyStatus.verified});
    expect(allowed(GroupKeyGrant.anyMember), {
      ContactKeyStatus.unknown,
      ContactKeyStatus.unverified,
      ContactKeyStatus.verified,
    });
  });

  group('分发', () {
    setUp(() async {
      await prepare();
      await signal.saveGroupKey(_gid, groupKey, 1);
    });

    test('只给选中的人，旧格式不变；不给自己', () async {
      final failures = await distributor.distribute(
          groupId: _gid, memberIds: {_bob, uid}, requireVerified: false);
      expect(failures, isEmpty);
      expect(groups.recipients, [_bob]);
      expect(contacts.hasContacted(_bob), isTrue);
      expect(groups.version, 1);
      final wrapped = groups.uploads.single['encrypted_key'] as String;
      expect(await bob.openFrom(me.key, wrapped), base64Encode(groupKey));
      expect((jsonDecode(utf8.decode(base64Decode(wrapped))) as Map).keys,
          ['iv', 'ciphertext']);
    });

    test('服务器换了公钥的成员分不到，其他人不受影响', () async {
      await contacts.refresh(_bob);
      server.current[_bob] = mallory.key.base64;
      final failures = await distributor.distribute(
          groupId: _gid, memberIds: {_bob, _fake}, requireVerified: false);
      expect(failures[_bob], isA<IdentityKeyChangedException>());
      expect(contacts.hasContacted(_bob), isFalse);
      expect(groups.recipients, [_fake]);
    });

    test('普通成员：选中的人在分发时已不是「已验证」就不发', () async {
      final failures = await distributor.distribute(
          groupId: _gid, memberIds: {_bob}, requireVerified: true);
      expect(failures[_bob], isA<ContactNotVerifiedException>());
      expect(groups.uploads, isEmpty);
      await verifyBob();
      await distributor.distribute(
          groupId: _gid, memberIds: {_bob}, requireVerified: true);
      expect(groups.recipients, [_bob]);
    });
  });

  group('领取', () {
    setUp(() async {
      await prepare();
      await contactBob();
    });

    test('还没有包裹：等待；有了就保存', () async {
      await contacts.refresh(_bob);
      expect(await distributor.receive(_gid), GroupKeyReceipt.waiting);
      groups.myKey = await wrappedBy(bob);
      expect(await distributor.receive(_gid), GroupKeyReceipt.ready);
      expect(await signal.getGroupKey(_gid), groupKey);
    });

    test('分发者的公钥已换：不用新公钥解，确认后才收', () async {
      await contacts.refresh(_bob);
      server.current[_bob] = mallory.key.base64;
      groups.myKey = await wrappedBy(mallory);
      for (var i = 0; i < 2; i++) {
        await expectLater(distributor.receive(_gid),
            throwsA(isA<GroupKeyDistributorChangedException>()));
      }
      expect(await signal.getGroupKey(_gid), isNull);
      await contacts.confirmChange(_bob, shownKey: mallory.key);
      expect(await distributor.receive(_gid), GroupKeyReceipt.ready);
    });

    test('公钥没变但解不开：单独的异常，不保存', () async {
      await contacts.refresh(_bob);
      groups.myKey = await wrappedBy(mallory);
      await expectLater(distributor.receive(_gid),
          throwsA(isA<GroupKeyUnwrapFailedException>()));
      expect(await signal.getGroupKey(_gid), isNull);
    });

    test('旧的会话密钥缓存不能用来解包裹', () async {
      await contacts.refresh(_bob);
      await sessions.put(legacyKey(uid, _bob),
          legacyCache(await me.sessionWith(mallory.key)));
      groups.myKey = await wrappedBy(mallory);
      await expectLater(distributor.receive(_gid),
          throwsA(isA<GroupKeyUnwrapFailedException>()));
    });

    test('把甲群的包裹重放到乙群：拒绝', () async {
      await contacts.refresh(_bob);
      groups.myKey = await wrappedBy(bob);
      await distributor.receive(_gid);
      await expectLater(distributor.receive(_gid + 1),
          throwsA(isA<GroupKeyReusedException>()));
      expect(await signal.getGroupKey(_gid + 1), isNull);
    });
  });

  Future<GroupKeyOffer> offer([int groupId = _gid]) async {
    try {
      await distributor.receive(groupId);
    } on GroupKeyNeedsTrustException catch (e) {
      return e.offer;
    }
    fail('没有要求确认');
  }

  group('分发者有公钥记录', () {
    setUp(() async {
      await prepare();
      await contacts.refresh(_bob);
      groups.myKey = await wrappedBy(bob);
      server.currentCalls.clear();
    });
    final changed = throwsA(isA<GroupKeyDistributorChangedException>());

    test('没验证也没主动联系过：要询问，用记录里的钥，不联网；只对这个群有效', () async {
      final o = await offer();
      expect((o.distributorUserId, o.distributorKey), (_bob, bob.key));
      expect(await signal.getGroupKey(_gid), isNull);
      await distributor.acceptOffer(o);
      expect(await signal.getGroupKey(_gid), groupKey);
      expect(server.calls, 0);
      expect(contacts.hasContacted(_bob), isFalse);
      groups.myKey = await wrappedBy(bob, key: Uint8List(32)..[0] = 5);
      await offer(_gid + 1);
    });

    test('已验证的不询问', () async {
      await verifyBob();
      expect(await distributor.receive(_gid), GroupKeyReceipt.ready);
    });

    test('主动联系过的不询问，但只对当时的账号有效', () async {
      await contacts.markContacted([_bob], asUserId: uid + 1);
      await offer();
      final record = keys.get(recordKey(uid, _bob));
      await contactBob();
      await keys.put('${prefixOf(uid + 1)}local_keypair', await me.storedJson());
      await signal.initialize(
          userId: uid + 1, deviceId: AppConfig.defaultDeviceId);
      await keys.put(recordKey(uid + 1, _bob), record);
      await offer();
      await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
      expect(await distributor.receive(_gid), GroupKeyReceipt.ready);
    });

    test('已验证的是新钥，包裹用以前的钥：要询问，同意后能解开', () async {
      server.current[_bob] = mallory.key.base64;
      await contacts.refresh(_bob);
      await contacts.confirmChange(_bob, shownKey: mallory.key);
      await contacts.markVerified(_bob, verifiedKey: mallory.key);
      final o = await offer();
      expect(o.distributorKey, bob.key);
      await distributor.acceptOffer(o);
      expect(await signal.getGroupKey(_gid), groupKey);
      expect(contacts.stateOf(_bob).record!.current, mallory.key);
    });

    test('有未确认的变更：按变更处理，已经在询问的也不接受', () async {
      final o = await offer();
      server.current[_bob] = mallory.key.base64;
      await contacts.refresh(_bob);
      await expectLater(distributor.receive(_gid), changed);
      await expectLater(distributor.acceptOffer(o),
          throwsA(isA<IdentityKeyChangedException>()));
      expect(await signal.getGroupKey(_gid), isNull);
    });
  });

  group('不接受的包裹', () {
    setUp(prepare);
    final rejected = throwsA(isA<GroupKeyRejectedException>());

    test('分发者写成我自己：不询问、不联网、不建记录', () async {
      server.current[uid] = me.key.base64;
      groups.myKey = await wrappedBy(me, from: uid);
      final before = keys.toMap();
      await expectLater(distributor.receive(_gid), rejected);
      expect(keys.toMap(), before);
      expect(server.calls, 0);
    });

    test('版本不是 1：认识的人给的也拒绝，不保存', () async {
      await verifyBob();
      await contactBob();
      final before = keys.toMap();
      for (final version in [0, 2, 99]) {
        groups.myKey = {...await wrappedBy(bob), 'key_version': version};
        await expectLater(distributor.receive(_gid), rejected);
      }
      expect(keys.toMap(), before);
    });
  });

  group('两个群的密钥相同', () {
    const a = _gid, b = _gid + 1;
    final reused = throwsA(isA<GroupKeyReusedException>());
    final other = Uint8List(32)..[0] = 5;
    Future<String> send(int groupId) => signal.encryptGroupMessage(
        plaintext: 'x', groupId: groupId, messageType: 1);

    setUp(() async {
      await prepare();
      await contacts.refresh(_bob);
      await contactBob();
      await signal.saveGroupKey(a, groupKey, 1);
      groups.myKey = await wrappedBy(bob);
      await expectLater(distributor.receive(b), reused);
    });

    test('两个群都停止发送和分发，不再自动领取；历史仍能读；按账号隔离', () async {
      expect(signal.groupKeyConflicts, {a, b});
      await expectLater(send(a), reused);
      await expectLater(
          distributor.distribute(
              groupId: a, memberIds: {_bob}, requireVerified: false),
          reused);
      expect(groups.uploads, isEmpty);
      groups
        ..myKey = await wrappedBy(bob, key: other)
        ..fetches = 0;
      await expectLater(distributor.receive(b), reused);
      await expectLater(distributor.receive(a), reused);
      expect(groups.fetches, 0);
      expect(await signal.getGroupKey(a), groupKey);
      final another = ++uid;
      await keys.put('${prefixOf(another)}local_keypair', await me.storedJson());
      await signal.initialize(
          userId: another, deviceId: AppConfig.defaultDeviceId);
      expect(signal.groupKeyConflicts, isEmpty);
    });

    test('处理后：先有的群恢复；后来的群再收到同一把仍拒绝，且不再连累先有的群', () async {
      expect(signal.groupKeyConflictOf(a)!.later, b);
      await signal.discardLaterGroupKey(b);
      expect(await signal.getGroupKey(a), groupKey);
      await send(a);
      await expectLater(distributor.receive(b), reused);
      expect(await signal.getGroupKey(b), isNull);
      await send(a);
      groups.myKey = await wrappedBy(bob, key: other);
      expect(await distributor.receive(b), GroupKeyReceipt.ready);
      await send(b);
    });

    test('期间后来的群有了自己的密钥（迁移）：处理时不清', () async {
      await signal.saveGroupKey(b, other, 1);
      await signal.discardLaterGroupKey(b);
      expect(await signal.getGroupKey(b), other);
    });

    test('后来的群存着同一把密钥：处理时清掉', () async {
      await keys.put('${prefixOf(uid)}group_key_$b',
          jsonEncode({'key': base64Encode(groupKey), 'version': 1}));
      await signal.discardLaterGroupKey(b);
      expect(await signal.getGroupKey(b), isNull);
      expect(await signal.getGroupKey(a), groupKey);
    });
  });

  group('分发者没有公钥记录', () {
    setUp(prepare);

    test('不自动记录、不保存，重复领取也一样；同意后才记录、解开并保存', () async {
      groups.myKey = await wrappedBy(mallory, from: _fake);
      final before = keys.toMap();
      await offer();
      final o = await offer();
      expect(keys.toMap(), before);
      expect((o.distributorUserId, o.distributorKey, o.groupId),
          (_fake, mallory.key, _gid));

      await distributor.acceptOffer(o);
      expect(await signal.getGroupKey(_gid), groupKey);
      expect(contacts.stateOf(_fake).record!.current, mallory.key);
      expect(contacts.stateOf(_fake).status, ContactKeyStatus.unverified);
      expect(await distributor.receive(_gid), GroupKeyReceipt.ready);
    });

    test('底层解包入口同样不做首次记录', () async {
      final wrapped = await wrappedBy(mallory, from: _fake);
      await expectLater(
          signal.decryptGroupKey(
              encryptedGroupKey: wrapped['encrypted_key'] as String,
              distributorUserId: _fake,
              groupId: _gid,
              keyVersion: 1),
          throwsA(isA<GroupKeyDistributorUnknownException>()));
      expect(contacts.hasRecord(_fake), isFalse);
      expect(server.calls, 0);
    });

    test('询问之后服务器换了分发者、包裹和公钥：只认询问时的那一份', () async {
      groups.myKey = await wrappedBy(bob);
      final o = await offer();
      server.current[_bob] = mallory.key.base64;
      groups.myKey = await wrappedBy(mallory, from: _fake);
      server.currentCalls.clear();
      await distributor.acceptOffer(o);
      expect(contacts.stateOf(_bob).record!.current, bob.key);
      expect(contacts.hasRecord(_fake), isFalse);
      expect(await signal.getGroupKey(_gid), groupKey);
      expect(server.calls, 0);
    });

    test('询问期间这个人已记下另一把公钥：不接受，记录不变', () async {
      groups.myKey = await wrappedBy(mallory);
      server.current[_bob] = mallory.key.base64;
      final o = await offer();
      server.current[_bob] = bob.key.base64;
      await contacts.refresh(_bob);
      await expectLater(distributor.acceptOffer(o),
          throwsA(isA<IdentityKeyMismatchException>()));
      expect(contacts.stateOf(_bob).record!.current, bob.key);
      expect(await signal.getGroupKey(_gid), isNull);
    });

    test('与升级前的缓存不一致：进待确认，不接受', () async {
      groups.myKey = await wrappedBy(mallory, from: _fake);
      final o = await offer();
      await sessions.put(legacyKey(uid, _fake),
          legacyCache(await me.sessionWith(bob.key)));
      await expectLater(distributor.acceptOffer(o),
          throwsA(isA<IdentityKeyChangedException>()));
      expect(contacts.stateOf(_fake).status, ContactKeyStatus.changed);
      expect(await signal.getGroupKey(_gid), isNull);
    });

    test('服务器给的公钥解不开包裹：不询问', () async {
      groups.myKey = await wrappedBy(bob, from: _fake);
      await expectLater(distributor.receive(_gid),
          throwsA(isA<GroupKeyUnwrapFailedException>()));
      expect(contacts.hasRecord(_fake), isFalse);
    });

    test('询问期间切了账号：不接受，两个账号都不写', () async {
      groups.myKey = await wrappedBy(mallory, from: _fake);
      final o = await offer();
      final other = ++uid;
      await keys.put('${prefixOf(other)}local_keypair', await bob.storedJson());
      await signal.initialize(
          userId: other, deviceId: AppConfig.defaultDeviceId);
      final before = keys.toMap();
      await expectLater(distributor.acceptOffer(o),
          throwsA(isA<IdentityAccountChangedException>()));
      expect(keys.toMap(), before);
    });
  });

  group('本机群密钥', () {
    setUp(prepare);
    Uint8List k(int fill) => Uint8List(32)..fillRange(0, 32, fill);

    test('已有的版本不被覆盖，「当前」也不动', () async {
      await signal.saveGroupKey(_gid, k(1), 1);
      final before = keys.toMap();
      await signal.saveGroupKey(_gid, k(2), 1);
      expect(keys.toMap(), before);
      expect(await signal.getGroupKey(_gid), k(1));
    });

    test('只存在「当前」里的旧数据同样不被覆盖', () async {
      await keys.put('${prefixOf(uid)}group_key_$_gid',
          jsonEncode({'key': base64Encode(k(1)), 'version': 1}));
      await signal.saveGroupKey(_gid, k(2), 1);
      expect(await signal.getGroupKey(_gid), k(1));
      await signal.saveGroupKey(_gid, k(2), 2);
      expect(await signal.getAllGroupKeys(_gid), [k(1), k(2)]);
    });

    test('发送用见过的最高版本，收到旧版本不降级', () async {
      await signal.saveGroupKey(_gid, k(3), 3);
      await signal.saveGroupKey(_gid, k(2), 2);
      expect(await signal.getGroupKey(_gid), k(3));
      expect(await signal.getGroupKeyVersion(_gid), 3);
      expect(await signal.getAllGroupKeys(_gid), hasLength(2));
      // 旧代码可能把「当前」指到了低版本
      await keys.put('${prefixOf(uid)}group_key_$_gid',
          jsonEncode({'key': base64Encode(k(2)), 'version': 2}));
      expect(await signal.getGroupKeyVersion(_gid), 3);
    });
  });

  group('界面', () {
    late _Channel channel;

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 12; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    Future<void> show(WidgetTester tester, Widget screen,
        {ThemeData? theme}) async {
      mockPlugins();
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          groupServiceProvider.overrideWithValue(groups),
          userIdProvider.overrideWithValue(uid),
          friendServiceProvider.overrideWithValue(_FakeFriends()),
        ],
        child: MaterialApp(
            theme: theme ?? AppSkin.classicBlueTheme(), home: screen),
      ));
      await settle(tester);
    }

    Future<void> connect(WidgetTester tester) async {
      final ws = WebSocketService()..resetForTest();
      channel = _Channel();
      ws.channelFactory = (_) => channel;
      await tester.runAsync(ws.connect);
    }

    /// 关掉页面，让请求超时和心跳定时器都结束。
    Future<void> close(WidgetTester tester) async {
      WebSocketService().disconnect();
      await tester.pumpWidget(const SizedBox());
      // 群聊页 dispose 里读 ref 会抛错，是改动前就有的
      tester.takeException();
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(seconds: 10));
      }
    }

    void fakeMemberJoins() => channel.incoming.add(jsonEncode({
          'type': WsMessageType.groupMemberJoined,
          'timestamp': 1,
          'metadata': {
            'group_id': _gid,
            'new_user_ids': [_fake],
            'new_user_id': _fake,
            'new_username': 'fake',
          },
        }));

    testWidgets('群聊页：名单里有没钥的人、又推来新成员，都不自动分发，只提示',
        (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
      groups.withoutKey = [_fake, _bob, uid, 1];
      await connect(tester);
      await show(tester, const GroupChatScreen(groupId: _gid));
      fakeMemberJoins();
      await settle(tester);
      expect(groups.uploads, isEmpty);
      expect(server.calls, 0);
      expect(find.text('2 位成员在等待群密钥'), findsOneWidget);
      expect(find.text(t.t('group_roster_notice')), findsOneWidget);
      await close(tester);
    });

    testWidgets('首页：推来新成员不自动分发', (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
      await connect(tester);
      await show(tester, const HomeScreen());
      fakeMemberJoins();
      await settle(tester);
      expect(server.calls, 0);
      await close(tester);
    });

    final untrusted =
        t.t('group_key_untrusted').replaceAll('{name}', 'User$_fake');

    testWidgets('群聊页：陌生人给的群密钥先询问；暂不就保持没有，信任后才能用',
        (tester) async {
      await tester.runAsync(prepare);
      groups.myKey =
          await tester.runAsync(() => wrappedBy(mallory, from: _fake));
      await connect(tester);
      await show(tester, const GroupChatScreen(groupId: _gid));
      expect(find.text(untrusted), findsOneWidget);

      await tester.tap(find.text(untrusted));
      await settle(tester);
      await tester.tap(find.text(t.t('group_key_trust_later')));
      await settle(tester);
      expect(contacts.hasRecord(_fake), isFalse);
      expect(await signal.getGroupKey(_gid), isNull);

      await tester.tap(find.text(untrusted));
      await settle(tester);
      // 弹窗打开后服务器换人、换钥，页面也重新领取了一次：仍按弹窗里的那份
      groups.myKey = await tester.runAsync(() => wrappedBy(bob));
      server.current[_fake] = bob.key.base64;
      channel.incoming.add(jsonEncode({
        'type': WsMessageType.groupKeyDistributed,
        'timestamp': 1,
        'metadata': {'group_id': _gid},
      }));
      await settle(tester);
      await tester.tap(find.text(t.t('group_key_trust')));
      await settle(tester);
      expect(contacts.stateOf(_fake).record!.current, mallory.key);
      expect(contacts.hasRecord(_bob), isFalse);
      expect(await signal.getGroupKey(_gid), groupKey);
      expect(find.text(untrusted), findsNothing);
      await close(tester);
    });

    testWidgets('群聊页：另一个群收到相同的密钥后停止发送，没有重试；用户处理后恢复',
        (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() async {
        await contacts.refresh(_bob);
        await contactBob();
        await signal.saveGroupKey(_gid, groupKey, 1);
        groups.myKey = await wrappedBy(bob);
      });
      final banner = find.text(t.t('group_key_reused_banner'));
      await connect(tester);
      await show(tester, const GroupChatScreen(groupId: _gid));
      expect(banner, findsNothing);
      unawaited(distributor
          .receive(78)
          .then<void>((_) {}, onError: (Object _) {}));
      await settle(tester);
      expect(banner, findsOneWidget);
      expect(find.text(t.t('group_key_unavailable')), findsNothing);

      DebugLogBuffer.instance.clear();
      await tester.tap(find.byIcon(Icons.add_rounded));
      await settle(tester);
      expect(find.text(t.t('attach_file')), findsNothing);

      groups.fetches = 0;
      await tester.tap(banner);
      await settle(tester);
      expect(groups.fetches, 0);
      expect(find.textContaining('78'), findsWidgets);
      await tester.tap(find.text(t.t('group_key_reused_discard')));
      await settle(tester);
      expect(groups.fetches, 1);
      expect(banner, findsNothing);
      expect(signal.groupKeyConflicts, isEmpty);
      await close(tester);
    });

    testWidgets('群列表：密钥相同的群有标记', (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() async {
        await contacts.refresh(_bob);
        await contactBob();
        await signal.saveGroupKey(_gid, groupKey, 1);
        groups.myKey = await wrappedBy(bob);
      });
      await connect(tester);
      await show(tester, const HomeScreen());
      final mark = find.byIcon(Icons.gpp_maybe_outlined, skipOffstage: false);
      expect(mark, findsNothing);
      unawaited(distributor
          .receive(78)
          .then<void>((_) {}, onError: (Object _) {}));
      await settle(tester);
      expect(mark, findsOneWidget);
      await close(tester);
    });

    testWidgets('首页：陌生人给的群密钥只在群列表标记，不接受', (tester) async {
      await tester.runAsync(prepare);
      groups.myKey =
          await tester.runAsync(() => wrappedBy(mallory, from: _fake));
      await connect(tester);
      await show(tester, const HomeScreen());
      expect(find.byIcon(Icons.key_off, skipOffstage: false), findsNothing);
      channel.incoming.add(jsonEncode({
        'type': WsMessageType.groupKeyDistributed,
        'timestamp': 1,
        'metadata': {'group_id': _gid},
      }));
      await settle(tester);
      expect(find.byIcon(Icons.key_off, skipOffstage: false), findsOneWidget);
      expect(contacts.hasRecord(_fake), isFalse);
      expect(await signal.getGroupKey(_gid), isNull);
      await close(tester);
    });

    group('只读', () {
      testWidgets('群聊页：不上报已读，附件、语音在入口拦下；平时会上报',
          (tester) async {
        for (final readOnly in [false, true]) {
          await tester.runAsync(prepare);
          await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
          if (readOnly) await tester.runAsync(() => makeReadOnly(uid));
          DebugLogBuffer.instance.clear();
          await show(tester, const GroupChatScreen(groupId: _gid));
          expect(requestCount('/groups/messages/mark-all-read'), readOnly ? 0 : 1);
          if (readOnly) {
            await tester.tap(find.byIcon(Icons.add_rounded));
            await tester.pump(const Duration(milliseconds: 500));
            expect(find.text(t.t('attach_file')), findsNothing);
            expect(find.text(t.t('identity_read_only')), findsOneWidget);
            await tester.tap(find.byType(VoiceRecorderButton));
            await tester.pump();
            expect(find.byType(VoiceRecordingPanel), findsNothing);
          }
          await close(tester);
        }
      });

      testWidgets('群聊页：选文件期间变成只读，不上传；平时会上传',
          (tester) async {
        final file = (await tester.runAsync(() async {
          final dir = await Directory.systemTemp.createTemp('pick');
          return File('${dir.path}/a.txt').writeAsString('x');
        }))!;
        for (final readOnly in [false, true]) {
          await tester.runAsync(prepare);
          await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
          FilePicker.platform =
              FakeFilePicker(file.path, beforeReturn: () async {
            // 不走写入锁：在假时钟里排过队，之后的用例会一直等它
            if (readOnly) {
              await keys.put('${prefixOf(uid)}identity_mismatch', true);
            }
          });
          DebugLogBuffer.instance.clear();
          await show(tester, const GroupChatScreen(groupId: _gid));
          await tester.tap(find.byIcon(Icons.add_rounded));
          await settle(tester);
          await tester.tap(find.text(t.t('attach_file')));
          await settle(tester);
          expect(requestCount('/messages/upload'), readOnly ? 0 : 1);
          await close(tester);
        }
      });

      for (final readOnly in [true, false]) {
        testWidgets(readOnly ? '建群：请求发出之前就拦下' : '建群：平时能建', (tester) async {
          await tester.runAsync(prepare);
          if (readOnly) await tester.runAsync(() => makeReadOnly(uid));
          await show(
              tester,
              Builder(
                  builder: (context) => TextButton(
                        onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute(
                                builder: (_) => const CreateGroupScreen())),
                        child: const Text('open'),
                      )));
          await tester.tap(find.text('open'));
          await settle(tester);
          await tester.enterText(find.byType(TextFormField).first, 'G');
          await tester.tap(find.byIcon(Icons.check));
          await settle(tester);
          expect(groups.created, readOnly ? isEmpty : ['G']);
          expect(find.text(t.t('identity_read_only')),
              readOnly ? findsOneWidget : findsNothing);
          await close(tester);
        });
      }

      testWidgets('邀请：请求发出之前就拦下', (tester) async {
        await tester.runAsync(prepare);
        await tester.runAsync(
            () => signal.saveGroupKey(78, Uint8List(32)..[0] = 9, 1));
        await tester.runAsync(() => makeReadOnly(uid));
        await show(tester, const InviteFriendsScreen(groupId: 78));
        await tester.tap(find.text('Carol'));
        await tester.pump();
        await tester.tap(find.byIcon(Icons.check));
        await settle(tester);
        expect(groups.invites, isEmpty);
        expect(find.text(t.t('identity_read_only')), findsOneWidget);
        await close(tester);
      });

      testWidgets('首页：显示提示条，回前台不连 WebSocket，点提示条进说明页',
          (tester) async {
        await tester.runAsync(prepare);
        await tester.runAsync(() => makeReadOnly(uid));
        var connects = 0;
        final ws = WebSocketService()..resetForTest();
        ws.channelFactory = (_) {
          connects++;
          return _Channel();
        };
        await show(tester, const HomeScreen());
        backgroundAndResume(tester);
        await settle(tester);
        expect(connects, 0);
        await tester.tap(find.text(t.t('identity_mismatch_banner')));
        await settle(tester);
        expect(find.byType(IdentityMismatchScreen), findsOneWidget);
        await close(tester);
      });
    });

    testWidgets('新成员没有密钥时显示等待提示', (tester) async {
      await tester.runAsync(prepare);
      groups.role = GroupRole.member;
      await connect(tester);
      await show(tester, const GroupChatScreen(groupId: _gid));
      expect(find.text(t.t('group_key_waiting')), findsOneWidget);
      await close(tester);
    });

    final sendButton = find.textContaining(
        t.t('group_pending_send').split('（').first);
    Finder box(String name) => find.descendant(
        of: find.widgetWithText(ListTile, name), matching: find.byType(Checkbox));

    for (final theme in {
      '经典蓝': AppSkin.classicBlueTheme(),
      '声呐': AppSkin.sonarDarkTheme(),
    }.entries) {
      testWidgets('${theme.key}：群主的待确认成员默认不选，只发给勾选的人',
          (tester) async {
        await tester.runAsync(prepare);
        await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
        groups.withoutKey = [_fake, _bob];
        await show(tester, const PendingMembersScreen(groupId: _gid),
            theme: theme.value);
        for (final c in tester.widgetList<Checkbox>(find.byType(Checkbox))) {
          expect(c.value, isFalse);
        }
        expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
            isNull);
        expect(find.text('不是好友 · 未验证'), findsOneWidget);
        expect(find.text('好友 · 未验证'), findsOneWidget);

        await tester.tap(box('User$_bob'));
        await tester.pump();
        await tester.tap(sendButton);
        await settle(tester);
        final warning = find.textContaining('对方身份未经核对，成员名单和好友关系由服务器提供');
        expect(warning, findsOneWidget);
        expect(groups.uploads, isEmpty);
        await tester.tap(find.widgetWithText(TextButton, t.t('cancel')));
        await settle(tester);
        expect(groups.uploads, isEmpty);
        expect(tester.widget<Checkbox>(box('User$_bob')).value, isTrue);

        await tester.tap(sendButton);
        await settle(tester);
        await tester.tap(find.widgetWithText(FilledButton, t.t('confirm')));
        await settle(tester);
        expect(groups.recipients, [_bob]);
        expect(tester.takeException(), isNull);
        await close(tester);
      });
    }

    testWidgets('群主发给已验证的成员：不再询问', (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
      await tester.runAsync(verifyBob);
      groups.withoutKey = [_bob];
      await show(tester, const PendingMembersScreen(groupId: _gid));
      await tester.tap(box('User$_bob'));
      await tester.pump();
      await tester.tap(sendButton);
      await settle(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(groups.recipients, [_bob]);
      await close(tester);
    });

    testWidgets('普通成员：勾选后验证状态没了、页面还没刷新，点发送也不分发',
        (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
      await tester.runAsync(verifyBob);
      groups
        ..role = GroupRole.member
        ..withoutKey = [_bob];
      await show(tester, const PendingMembersScreen(groupId: _gid));
      await tester.tap(box('User$_bob'));
      await tester.pump();
      // 直接改记录，不发通知
      final record = jsonDecode(keys.get(recordKey(uid, _bob)) as String) as Map;
      record['verified'] = null;
      await tester.runAsync(
          () => keys.put(recordKey(uid, _bob), jsonEncode(record)));
      await tester.tap(sendButton);
      await settle(tester);
      expect(find.byType(AlertDialog), findsNothing);
      expect(server.currentCalls, contains(_bob));
      expect(groups.uploads, isEmpty);
      expect(find.text(t.t('group_key_partial').replaceAll('{count}', '1')),
          findsOneWidget);
      await close(tester);
    });

    testWidgets('普通成员只能勾选已验证的；公钥有变更的谁都不能勾选',
        (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
      await tester.runAsync(verifyBob);
      groups
        ..role = GroupRole.member
        ..withoutKey = [_fake, _bob];
      await show(tester, const PendingMembersScreen(groupId: _gid));
      expect(tester.widget<Checkbox>(box('User$_fake')).onChanged, isNull);
      expect(tester.widget<Checkbox>(box('User$_bob')).onChanged, isNotNull);

      await tester.tap(box('User$_bob'));
      await tester.pump();
      server.current[_bob] = mallory.key.base64;
      await tester.runAsync(() => contacts.refresh(_bob));
      await settle(tester);
      final checkbox = tester.widget<Checkbox>(box('User$_bob'));
      expect((checkbox.value, checkbox.onChanged), (false, null));
      expect(find.text('好友 · 密钥已变更'), findsOneWidget);
      await close(tester);
    });

    testWidgets('邀请好友：邀请后直接分发给勾选的人', (tester) async {
      await tester.runAsync(prepare);
      await tester.runAsync(() => signal.saveGroupKey(_gid, groupKey, 1));
      await show(
          tester,
          Builder(
              builder: (context) => TextButton(
                    onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                            builder: (_) =>
                                const InviteFriendsScreen(groupId: 78))),
                    child: const Text('open'),
                  )));
      await tester.runAsync(
          () => signal.saveGroupKey(78, Uint8List(32)..[0] = 9, 1));
      await tester.tap(find.text('open'));
      await settle(tester);
      // 好友 bob 已在群 78 的假成员名单里，用另一个好友
      await tester.tap(find.text('Carol'));
      await tester.pump();
      server.current[901] = mallory.key.base64;
      await tester.tap(find.byIcon(Icons.check));
      await settle(tester);
      expect(groups.invites, [
        [901]
      ]);
      expect(groups.recipients, [901]);
      await close(tester);
    });

    testWidgets('邀请好友：没能分发密钥，也算主动联系过', (tester) async {
      await tester.runAsync(prepare);
      await show(tester, const InviteFriendsScreen(groupId: 78));
      await tester.tap(find.text('Carol'));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.check));
      await settle(tester);
      expect(groups.recipients, isEmpty);
      expect(contacts.hasContacted(901), isTrue);
      tester.takeException();
      await close(tester);
    });
  });
}

class _FakeFriends extends FriendService {
  @override
  Future<List<Friend>> getFriendList() async => [
        for (final (id, name) in [(_bob, 'Bob'), (901, 'Carol')])
          Friend(
            userId: id,
            username: name,
            status: FriendStatus.accepted,
            isInitiator: true,
            createdAt: DateTime(2026),
          ),
      ];

  @override
  Future<List<Friend>> getPendingRequests() async => [];
}
