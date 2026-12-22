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
import 'package:bat_talk/ui/screens/groups/group_chat_screen.dart';
import 'package:bat_talk/ui/screens/groups/invite_friends_screen.dart';
import 'package:bat_talk/ui/screens/groups/pending_members_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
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
  final List<Map<String, dynamic>> uploads = [];
  int version = 0;
  final List<List<int>> invites = [];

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
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async => myKey;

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

  Future<Map<String, dynamic>> wrappedBy(Person person, {int from = _bob}) async =>
      {
        'encrypted_key': await person.sealTo(me.key, base64Encode(groupKey),
            v2: false),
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
    setUp(prepare);

    test('还没有包裹：等待；有了就保存', () async {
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
      groups.myKey = await wrappedBy(bob);
      await distributor.receive(_gid);
      await expectLater(distributor.receive(_gid + 1),
          throwsA(isA<GroupKeyReusedException>()));
      expect(await signal.getGroupKey(_gid + 1), isNull);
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

    testWidgets('新成员没有密钥时显示等待提示', (tester) async {
      await tester.runAsync(prepare);
      groups.role = GroupRole.member;
      await connect(tester);
      await show(tester, const GroupChatScreen(groupId: _gid));
      expect(find.text(t.t('group_key_waiting')), findsOneWidget);
      await close(tester);
    });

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
        await tester.tap(find.byType(FilledButton));
        await settle(tester);
        expect(groups.recipients, [_bob]);
        expect(tester.takeException(), isNull);
        await close(tester);
      });
    }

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
