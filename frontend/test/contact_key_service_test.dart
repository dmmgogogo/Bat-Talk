// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 联系人公钥固定（规格 1.3）：服务器换公钥、旧缓存、记录损坏、离线、升级比对。
// 公钥来源是假的，整个文件不联网。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/api_service.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/e2ee/e2ee_flags.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/identity_key_record.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

void main() {
  const bobId = 900;
  final signal = SignalProtocolService();
  final contacts = signal.contactKeys;
  final changed = throwsA(isA<IdentityKeyChangedException>());
  final unconfirmed = throwsA(isA<UnconfirmedKeyException>());
  late Box keys, sessions;
  late FakeKeySource server;
  late Person me, bob, mallory;
  var uid = 5000;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('contact_keys')).path);
    keys = await Hive.openBox(AppConfig.keysBox);
    sessions = await Hive.openBox(AppConfig.sessionsBox);
  });

  Future<void> login(int userId, Person person) async {
    await keys.put('${prefixOf(userId)}local_keypair', await person.storedJson());
    await signal.initialize(
        userId: userId, deviceId: AppConfig.defaultDeviceId);
  }

  setUp(() async {
    await keys.clear();
    await sessions.clear();
    uid++;
    me = await Person.create();
    bob = await Person.create();
    mallory = await Person.create();
    server = FakeKeySource()..current[bobId] = bob.key.base64;
    contacts.source = server;
    await login(uid, me);
  });

  IdentityKeyRecord stored() =>
      IdentityKeyRecord.fromJson(keys.get(recordKey(uid, bobId)) as String);
  Future<String> encrypt([String text = 'hi']) =>
      signal.encryptMessage(plaintext: text, recipientUserId: bobId);
  Future<DecryptedMessage> decrypt(String content, {bool localOnly = false}) =>
      signal.decryptMessage(
          encryptedContent: content,
          contactUserId: bobId,
          senderUserId: bobId,
          messageType: 1,
          messageId: 1,
          messageKey: 'k',
          localOnly: localOnly);
  Future<String> wrap({bool requireVerified = false}) =>
      signal.encryptGroupKeyForMember(
          groupKey: Uint8List(32),
          groupId: 1,
          keyVersion: 1,
          memberUserId: bobId,
          requireVerified: requireVerified);

  Future<String> opened(String wrapped) => bob.unwrapFrom(me.key, wrapped,
      groupId: 1, keyVersion: 1, from: uid, to: bobId);

  group('发送', () {
    test('第一次见到：记下完整公钥，对方能解开，默认是 v3', () async {
      final content = await encrypt('你好');
      expect(await bob.openFrom(me.key, content), '你好');
      final json = jsonDecode(utf8.decode(base64Decode(content))) as Map;
      expect((json['v'], json['sfp'], json['rfp']), (3, me.fp, bob.fp));
      expect(stored().current, bob.key);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
    });

    test('服务器换公钥：不加密、不包裹群密钥，抛异常时 pending 已落盘', () async {
      await encrypt();
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
      expect(stored().current, bob.key);
      expect(stored().pending, mallory.key);
      await expectLater(wrap(), changed);
      await expectLater(contacts.currentSession(bobId), changed);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.changed);
    });

    test('第一次就包裹群密钥之后换公钥，同样停止', () async {
      final wrapped = await wrap();
      expect(await opened(wrapped), base64Encode(Uint8List(32)));
      server.current[bobId] = mallory.key.base64;
      await expectLater(wrap(), changed);
    });

    test('服务器换回原来的公钥：恢复发送，保留曾变更的提示', () async {
      await encrypt();
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
      server.current[bobId] = bob.key.base64;
      expect(await bob.openFrom(me.key, await encrypt('ok')), 'ok');
      expect(stored().pending, isNull);
      expect(stored().changeSeen, isTrue);
    });

    test('旧会话密钥缓存不能绕过记录', () async {
      await encrypt();
      await sessions.put(legacyKey(uid, bobId),
          legacyCache(await me.sessionWith(mallory.key)));
      await sessions.put(legacyFpKey(uid, bobId, bob.fp),
          legacyCache(await me.sessionWith(mallory.key)));
      expect(await bob.openFrom(me.key, await encrypt('x')), 'x');
      expect(await opened(await wrap()), base64Encode(Uint8List(32)));
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
    });

    test('新的会话密钥不写进旧缓存', () async {
      await encrypt();
      await decrypt(await bob.sealTo(me.key, 'a'));
      await wrap();
      expect(sessions.toMap(), isEmpty);
    });

    test('全零共享密钥的公钥被拒绝，不进记录', () async {
      for (final low in [Uint8List(32), Uint8List(32)..[0] = 1]) {
        server.current[bobId] = base64Encode(low);
        await expectLater(encrypt(), throwsA(isA<E2eeMalformedException>()));
        expect(keys.get(recordKey(uid, bobId)), isNull);
      }
      server.current[bobId] = bob.key.base64;
      await encrypt();
      server.current[bobId] = base64Encode(Uint8List(32));
      await expectLater(encrypt(), throwsA(isA<E2eeMalformedException>()));
      expect(stored().pending, isNull);
    });

    test('查不到公钥时不用记录里的盲发', () async {
      await encrypt();
      server.offline = true;
      await expectLater(encrypt(), throwsException);
    });

    test('并发的首次记录看到两把钥：后一把进 pending，不会互相覆盖', () async {
      final replies = [bob.key.base64, mallory.key.base64];
      server.onCurrent = (_) async => replies.removeAt(0);
      final a = contacts.sessionForSending(bobId);
      final b = contacts.sessionForSending(bobId);
      final results = await Future.wait([
        a.then<Object>((s) => s, onError: (Object e) => e),
        b.then<Object>((s) => s, onError: (Object e) => e),
      ]);
      expect(results.whereType<IdentityKeyChangedException>(), hasLength(1));
      expect(stored().pending, isNotNull);
      expect(stored().current, isNot(stored().pending));
    });

    test('取公钥期间切换账号：中止，两个账号都不写', () async {
      final alice = await Person.create();
      server.onCurrent = (_) async {
        await login(uid + 100000, alice);
        return bob.key.base64;
      };
      await expectLater(
          encrypt(), throwsA(isA<IdentityAccountChangedException>()));
      expect(keys.keys.where((k) => '$k'.contains('contact_identity')), isEmpty);
    });
  });

  group('记录损坏', () {
    for (final raw in <Object>['', 'not json', '{}', '{"v":2}', 7]) {
      test('$raw：拒绝，不当成第一次见到，也不用旧缓存', () async {
        await keys.put(recordKey(uid, bobId), raw);
        final session = legacyCache(await me.sessionWith(bob.key));
        await sessions.put(legacyFpKey(uid, bobId, bob.fp), session);
        final e2ee = throwsA(isA<E2eeException>());
        await expectLater(encrypt(), e2ee);
        await expectLater(wrap(), e2ee);
        await expectLater(decrypt(await bob.sealTo(me.key, 'a')), e2ee);
        expect(keys.get(recordKey(uid, bobId)), raw);
        expect(contacts.stateOf(bobId).status, ContactKeyStatus.unreadable);
        expect(contacts.stateOf(bobId).blocked, isTrue);
      });
    }

    test('用户重建后仍要再确认一次', () async {
      await keys.put(recordKey(uid, bobId), 'broken');
      await contacts.rebuildUnreadableRecord(bobId);
      await expectLater(encrypt(), changed);
      await contacts.confirmChange(bobId, shownKey: bob.key);
      await encrypt();
    });

    test('没有损坏时重建不起作用', () async {
      await encrypt();
      server.current[bobId] = mallory.key.base64;
      final before = keys.get(recordKey(uid, bobId));
      await contacts.rebuildUnreadableRecord(bobId);
      expect(keys.get(recordKey(uid, bobId)), before);
    });
  });

  group('确认和验证', () {
    test('确认时公钥又变了：拒绝，记录不变', () async {
      await encrypt();
      server.current[bobId] = mallory.key.base64;
      await contacts.refresh(bobId);
      final shown = contacts.stateOf(bobId).record!.pending!;
      final third = await Person.create();
      server.current[bobId] = third.key.base64;
      await contacts.refresh(bobId);
      await expectLater(contacts.confirmChange(bobId, shownKey: shown),
          throwsA(isA<IdentityKeyMismatchException>()));
      expect(stored().pending, third.key);
      expect(stored().current, bob.key);
    });

    test('确认后用新钥发送，旧钥进历史，验证失效', () async {
      await encrypt();
      await contacts.markVerified(bobId, verifiedKey: bob.key);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.verified);
      expect((await contacts.sessionForSending(bobId)).verified, isTrue);
      server.current[bobId] = mallory.key.base64;
      await contacts.refresh(bobId);
      // 有待确认的变更时绝不显示为已验证
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.changed);
      await expectLater(contacts.markVerified(bobId, verifiedKey: bob.key),
          throwsA(isA<IdentityKeyMismatchException>()));

      await contacts.confirmChange(bobId, shownKey: mallory.key);
      expect(stored().history, [bob.key]);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
      expect(await mallory.openFrom(me.key, await encrypt('new')), 'new');
      expect((await decrypt(await bob.sealTo(me.key, 'old'))).text, 'old');
    });

    test('要求已验证时，未验证的不包裹群密钥', () async {
      await expectLater(wrap(requireVerified: true),
          throwsA(isA<ContactNotVerifiedException>()));
      await contacts.markVerified(bobId, verifiedKey: bob.key);
      await wrap(requireVerified: true);
    });

    test('相同的公钥不重复写盘、不重复通知', () async {
      await encrypt();
      server.current[bobId] = mallory.key.base64;
      await contacts.refresh(bobId);
      final events = <int>[];
      final sub = contacts.changes.listen(events.add);
      await contacts.refresh(bobId);
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty);
      await sub.cancel();
    });
  });

  group('清除「曾出现过变更」', () {
    setUp(() async {
      await contacts.refresh(bobId);
      await contacts.markVerified(bobId, verifiedKey: bob.key);
      server.current[bobId] = mallory.key.base64;
      await contacts.refresh(bobId);
    });
    final mismatch = throwsA(isA<IdentityKeyMismatchException>());

    test('只清提示，仍是已验证，其他不变', () async {
      server.current[bobId] = bob.key.base64;
      await contacts.refresh(bobId);
      expect(stored().changeSeen, isTrue);
      await contacts.dismissChangeSeen(bobId, shownKey: bob.key);
      expect(stored().changeSeen, isFalse);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.verified);
      expect(stored().current, bob.key);
    });

    test('有未确认的变更、钥对不上、没有验证过：都不清', () async {
      await expectLater(
          contacts.dismissChangeSeen(bobId, shownKey: bob.key), mismatch);
      server.current[bobId] = bob.key.base64;
      await contacts.refresh(bobId);
      await expectLater(
          contacts.dismissChangeSeen(bobId, shownKey: mallory.key), mismatch);
      final json = jsonDecode(stored().toJson()) as Map;
      await keys.put(
          recordKey(uid, bobId), jsonEncode({...json, 'verified': null}));
      await expectLater(
          contacts.dismissChangeSeen(bobId, shownKey: bob.key), mismatch);
      expect(stored().changeSeen, isTrue);
    });
  });

  group('解密', () {
    test('有记录时离线解密 v2、v1 和自己发的，不联网', () async {
      signal.sendV3 = false; // 自己以前发的旧格式
      addTearDown(() => signal.sendV3 = kSendV3);
      final mine = await encrypt('mine');
      server
        ..offline = true
        ..currentCalls.clear();
      await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
      expect((await decrypt(await bob.sealTo(me.key, 'v2'))).text, 'v2');
      expect(
          (await decrypt(await bob.sealTo(me.key, 'v1', v2: false))).text, 'v1');
      expect((await decrypt(mine)).text, 'mine');
      expect(server.calls, 0);
    });

    test('指纹对不上记录：不联网、不自动解开；主动查看只解这条，不改记录', () async {
      await encrypt();
      server
        ..currentCalls.clear()
        ..byFingerprint[mallory.fp] = mallory.key.base64;
      final content = await mallory.sealTo(me.key, 'who?');
      final before = keys.get(recordKey(uid, bobId));
      await expectLater(decrypt(content), unconfirmed);
      expect(server.calls, 0);

      final viewed = await signal.decryptWithUnconfirmedKey(
          encryptedContent: content, contactUserId: bobId, senderUserId: bobId, messageType: 1);
      expect((viewed.text, viewed.unconfirmedKey), ('who?', true));
      expect(server.fingerprintCalls, [mallory.fp]);
      expect(keys.get(recordKey(uid, bobId)), before);
      // 看过之后仍不算已记录
      await expectLater(decrypt(content), unconfirmed);
      expect(await bob.openFrom(me.key, await encrypt('x')), 'x');
    });

    test('待确认的公钥不算已记录；确认后能解开', () async {
      await encrypt();
      server.current[bobId] = mallory.key.base64;
      await contacts.refresh(bobId);
      final content = await mallory.sealTo(me.key, 'new key');
      await expectLater(decrypt(content), unconfirmed);
      await contacts.confirmChange(bobId, shownKey: mallory.key);
      expect((await decrypt(content)).unconfirmedKey, isFalse);
    });

    test('服务器按指纹给了别的公钥：拒绝', () async {
      await encrypt();
      final content = await mallory.sealTo(me.key, 'x');
      server.byFingerprint[mallory.fp] = bob.key.base64;
      await expectLater(
          signal.decryptWithUnconfirmedKey(
              encryptedContent: content, contactUserId: bobId, senderUserId: bobId, messageType: 1),
          throwsA(isA<E2eeMalformedException>()));
    });

    test('没有记录：首次记录后解开；localOnly 时不联网', () async {
      final content = await bob.sealTo(me.key, 'first');
      await expectLater(decrypt(content, localOnly: true), throwsStateError);
      expect(server.calls, 0);
      expect((await decrypt(content)).text, 'first');
      expect(stored().current, bob.key);
    });

    test('没有记录、有旧缓存：能取到公钥就先记录，与记录一致的不带标记', () async {
      await sessions.put(legacyFpKey(uid, bobId, bob.fp),
          legacyCache(await me.sessionWith(bob.key)));
      final content = await bob.sealTo(me.key, 'old');
      final local = await decrypt(content, localOnly: true);
      expect((local.text, local.unconfirmedKey), ('old', true));
      expect(server.calls, 0);
      final m = await decrypt(content);
      expect((m.text, m.unconfirmedKey), ('old', false));
      expect(stored().current, bob.key);
    });

    test('旧的指纹缓存只解旧消息：离线可用；只要对不上记录就带标记', () async {
      await sessions.put(legacyFpKey(uid, bobId, mallory.fp),
          legacyCache(await me.sessionWith(mallory.key)));
      final content = await mallory.sealTo(me.key, 'old');
      server.offline = true;
      final offline = await decrypt(content);
      expect((offline.text, offline.unconfirmedKey), ('old', true));
      expect(keys.get(recordKey(uid, bobId)), isNull);

      server.offline = false;
      // 服务器给的公钥和指纹缓存对不上，要先确认
      await expectLater(encrypt(), changed);
      await contacts.confirmChange(bobId, shownKey: bob.key);
      final again = await decrypt(content);
      expect((again.text, again.unconfirmedKey), ('old', true));
    });
  });

  group('没有记录且取公钥失败', () {
    late DateTime time;
    setUp(() {
      time = DateTime(2026);
      contacts.now = () => time;
      server.offline = true;
    });
    tearDown(() => contacts.now = DateTime.now);

    test('30 秒内的消息不再各联网一次，过后再试', () async {
      final content = await bob.sealTo(me.key, 'hi');
      await expectLater(decrypt(content), throwsException);
      server.offline = false;
      time = time.add(const Duration(seconds: 29));
      for (var i = 0; i < 3; i++) {
        await expectLater(decrypt(content), throwsException);
      }
      expect(server.calls, 1);
      time = time.add(const Duration(seconds: 1));
      expect((await decrypt(content)).text, 'hi');
      expect(server.calls, 2);
    });

    test('发送和主动刷新不受限', () async {
      final content = await bob.sealTo(me.key, 'hi');
      await expectLater(decrypt(content), throwsException);
      await expectLater(encrypt(), throwsException);
      await expectLater(contacts.refresh(bobId), throwsException);
      expect(server.calls, 3);
      server.offline = false;
      await encrypt();
      expect(server.calls, 4);
      expect((await decrypt(content)).text, 'hi');
    });

    test('只限这个联系人；重新登录后重来；时间被调回去不会一直拦着', () async {
      server.current[901] = mallory.key.base64;
      await expectLater(contacts.recordedSessions(bobId), throwsException);
      server.offline = false;
      expect(await contacts.recordedSessions(901), hasLength(1));
      time = time.subtract(const Duration(days: 1));
      expect(await contacts.recordedSessions(bobId), hasLength(1));

      await keys.delete(recordKey(uid, bobId));
      server.offline = true;
      await expectLater(contacts.recordedSessions(bobId), throwsException);
      server.offline = false;
      await login(uid, me);
      expect(await contacts.recordedSessions(bobId), hasLength(1));
    });
  });

  group('升级后第一次记录', () {
    Future<void> seedLegacy(Person person) async => sessions.put(
        legacyKey(uid, bobId), legacyCache(await me.sessionWith(person.key)));

    test('与旧缓存一致：直接记为当前钥', () async {
      await seedLegacy(bob);
      await encrypt();
      expect(stored().current, bob.key);
    });

    test('与旧缓存不一致：直接待确认，不能发送', () async {
      await seedLegacy(bob);
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
      expect(stored().current, isNull);
      expect(stored().pending, mallory.key);
      // 升级前的 v1 消息仍能看，但带标记
      final old = await decrypt(await bob.sealTo(me.key, 'v1', v2: false));
      expect((old.text, old.unconfirmedKey), ('v1', true));
    });

    Future<void> seedFingerprint(Person person, {int contactId = bobId}) async =>
        sessions.put(legacyFpKey(uid, contactId, person.fp),
            legacyCache(await me.sessionWith(person.key)));

    test('只剩指纹缓存：对上其中一把就记为当前钥，全对不上就待确认', () async {
      final old = await Person.create();
      await seedFingerprint(old);
      await seedFingerprint(bob);
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
      expect((stored().current, stored().pending), (null, mallory.key));

      await keys.delete(recordKey(uid, bobId));
      server.current[bobId] = bob.key.base64;
      await encrypt();
      expect(stored().current, bob.key);
      expect(stored().changeSeen, isFalse);
    });

    test('指纹名字对得上、内容对不上：待确认', () async {
      await sessions.put(legacyFpKey(uid, bobId, mallory.fp),
          legacyCache(await me.sessionWith(bob.key)));
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
    });

    test('无指纹缓存对不上时，指纹缓存里有这把旧钥也不放行', () async {
      await seedLegacy(bob);
      await seedFingerprint(mallory);
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
      expect(stored().pending, mallory.key);
    });

    test('指纹缓存读不出来按不一致处理；别的联系人的不算', () async {
      await seedFingerprint(mallory, contactId: 9001);
      await seedFingerprint(mallory, contactId: 90);
      await encrypt();
      expect(stored().current, bob.key);

      await keys.delete(recordKey(uid, bobId));
      await sessions.put(legacyFpKey(uid, bobId, bob.fp), 'broken');
      await expectLater(encrypt(), changed);
    });

    test('信任第一把公钥时同样比对指纹缓存', () async {
      await seedFingerprint(bob);
      await expectLater(
          contacts.trustFirstKey(bobId, shownKey: mallory.key), changed);
      expect(stored().pending, mallory.key);
    });

    test('旧缓存读不出来：按不一致处理', () async {
      await sessions.put(legacyKey(uid, bobId), 'broken');
      await expectLater(encrypt(), changed);
    });

    test('服务器谎报一次指纹再改回来，不能清掉用来比对的旧缓存', () async {
      await seedLegacy(bob);
      await signal.markIdentityMismatch(userId: uid, localFingerprint: me.fp);
      await signal.confirmIdentityKeyOnServer(
          userId: uid, localFingerprint: me.fp);
      await signal.invalidateIdentityKeyCaches();
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
    });

    test('本机重置身份后，没换过钥的联系人不误报成已变更；没重置过的照样比对', () async {
      await seedFingerprint(bob);
      await signal.archiveIdentityKey(userId: uid);
      await signal.generateIdentityKey(
          userId: uid, expectedFingerprint: '', reset: false);
      await encrypt();
      expect((stored().current, stored().pending), (bob.key, null));

      // 又恢复成算出缓存的那把钥：缓存重新有效
      await keys.delete(recordKey(uid, bobId));
      await signal.archiveIdentityKey(userId: uid);
      await signal.restoreArchivedIdentityKey(userId: uid, fingerprint: me.fp);
      server.current[bobId] = mallory.key.base64;
      await expectLater(encrypt(), changed);
    });

    test('本机身份钥真的换掉时，旧缓存清掉', () async {
      await seedLegacy(bob);
      await signal.archiveIdentityKey(userId: uid);
      expect(sessions.toMap(), isEmpty);
    });
  });

  test('日志去掉 token，不改原数据', () {
    final data = {
      'code': 200,
      'data': {
        'token': 'aaa',
        'refresh_token': 'bbb',
        'list': [
          {'token': 'ccc', 'name': 'n'}
        ],
      },
    };
    final text = '${redactTokens(data)}';
    for (final secret in ['aaa', 'bbb', 'ccc']) {
      expect(text, isNot(contains(secret)));
    }
    expect(text, contains('name: n'));
    expect((data['data'] as Map)['token'], 'aaa');
  });
}
