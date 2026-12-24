// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 公钥记录同步的流程（多端规格 5.3 到 5.5）：防回滚、冲突、上传条件、授权载荷。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/identity_key_record.dart';
import 'package:bat_talk/services/e2ee/identity_record_sync_codec.dart';
import 'package:bat_talk/services/identity_record_sync_service.dart';
import 'package:bat_talk/services/key_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

typedef _Row = ({int version, String identityFp, String blob});
const _Row _none = (version: 0, identityFp: '', blob: '');

class _Server extends RecordSyncNetwork {
  _Row row = _none;
  int? session;
  int fetches = 0;
  final List<int> uploads = [];

  /// 上传前执行一次，模拟别的设备抢先。
  Future<void> Function()? beforeUpload;
  Future<void> Function()? onFetch;

  @override
  int? get sessionUserId => session;

  @override
  Future<_Row> fetch() async {
    fetches++;
    await onFetch?.call();
    return row;
  }

  @override
  Future<void> upload(
      {required int baseVersion,
      required int version,
      required String identityFp,
      required String blob}) async {
    final hook = beforeUpload;
    beforeUpload = null;
    await hook?.call();
    if (baseVersion != row.version) {
      throw const RecordSyncException(
          RecordSyncException.codeVersionConflict, '');
    }
    expect(version, greaterThan(baseVersion));
    uploads.add(version);
    row = (version: version, identityFp: identityFp, blob: blob);
  }
}

void main() {
  const bobId = 900, carolId = 901;
  final signal = SignalProtocolService();
  final contacts = signal.contactKeys;
  late Box keys;
  late FakeKeySource source;
  late _Server server;
  late IdentityRecordSyncService service;
  late Person me, bob, mallory;
  late Uint8List priv;
  var uid = 8000;
  var alarms = 0;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('ikr')).path);
    keys = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
  });

  setUp(() async {
    await keys.clear();
    uid++;
    alarms = 0;
    me = await Person.create();
    bob = await Person.create();
    mallory = await Person.create();
    priv = Uint8List.fromList(await me.pair.extractPrivateKeyBytes());
    source = FakeKeySource()
      ..current[bobId] = bob.key.base64
      ..current[carolId] = mallory.key.base64;
    contacts
      ..resetForTest()
      ..source = source;
    await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
    await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
    server = _Server()..session = uid;
    service = IdentityRecordSyncService.forTest(server,
        onServerDataInvalid: () => alarms++);
    addTearDown(service.dispose);
  });

  Future<_Row> sealed(int version, SyncedIdentityRecords records,
          {Set<int> owned = const {}}) async =>
      (
        version: version,
        identityFp: me.fp,
        blob: await encryptIdentityRecords(
            data: (contacts: records, ownedGroups: owned),
            privateKey: priv,
            userId: uid,
            version: version,
            identityFingerprint: me.fp),
      );
  Future<SyncedIdentityData> onServerData() => decryptIdentityRecords(
      blob: server.row.blob,
      privateKey: priv,
      userId: uid,
      version: server.row.version,
      identityFingerprint: me.fp);
  Future<SyncedIdentityRecords> onServer() async =>
      (await onServerData()).contacts;
  SyncedIdentityRecord rec(Person p,
          {List<Person> history = const [],
          bool verified = false,
          int gen = 0}) =>
      SyncedIdentityRecord(
          current: p.key,
          history: [for (final h in history) h.key],
          verified: verified,
          gen: gen);
  Object? seen() => keys.get('${prefixOf(uid)}ikr_seen_${me.fp}');
  Object? hash() => keys.get('${prefixOf(uid)}ikr_hash_${me.fp}');
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 60));

  test('没有记录时不上传；有了上传，再同步不重复上传', () async {
    await service.sync();
    expect(server.uploads, isEmpty);
    await contacts.refresh(bobId);
    await service.sync();
    await service.sync();
    await settle();
    expect(server.uploads, [1]);
    expect(await onServer(), {bobId: rec(bob)});
    expect((seen(), hash()), (1, identityBlobHash(server.row.blob)));
  });

  test('拉到别的设备的记录：写进本机，不上传，监听方收到通知', () async {
    server.row = await sealed(4, {bobId: rec(bob, verified: true)});
    final changed = <int>[];
    final sub = contacts.changes.listen(changed.add);
    await service.sync();
    await settle();
    await sub.cancel();
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.verified);
    expect(server.uploads, isEmpty);
    expect(server.fetches, 1);
    expect(changed, [bobId]);
    expect(seen(), 4);
  });

  test('首次记录、确认、验证后各自上传；连续几次合并成一次', () async {
    await service.sync();
    await contacts.refresh(bobId);
    await contacts.refresh(carolId);
    await contacts.markVerified(bobId, verifiedKey: bob.key);
    await settle();
    expect((await onServer())[bobId], rec(bob, verified: true));
    final before = server.uploads.length;
    // 只是看到变更：不上传
    source.current[bobId] = mallory.key.base64;
    await contacts.refresh(bobId);
    await settle();
    expect(server.uploads.length, before);
    await contacts.confirmChange(bobId, shownKey: mallory.key);
    await settle();
    expect((await onServer())[bobId], rec(mallory, history: [bob], gen: 1));

    final slow = IdentityRecordSyncService.forTest(server,
        onServerDataInvalid: () {},
        uploadDelay: const Duration(milliseconds: 40));
    service.dispose();
    addTearDown(slow.dispose);
    await slow.sync();
    final count = server.uploads.length;
    await contacts.markVerified(bobId, verifiedKey: mallory.key);
    await contacts.markVerified(carolId, verifiedKey: mallory.key);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(server.uploads.length, count + 1);
  });

  test('首次记录之前先拉：服务器给的假钥与另一台设备的记录不同，进待确认', () async {
    await service.sync();
    server.row = await sealed(1, {bobId: rec(bob)});
    source.current[bobId] = mallory.key.base64;
    // 刚拉过就不再拉
    await contacts.refresh(carolId);
    expect(server.fetches, 1);
    service.dispose();
    service = IdentityRecordSyncService.forTest(server,
        onServerDataInvalid: () => alarms++);
    addTearDown(service.dispose);
    final gate = Completer<void>();
    server.onFetch = () => gate.future;
    final first = service.sync();
    final sending = contacts.sessionForSending(bobId);
    await settle();
    expect(contacts.hasRecord(bobId), isFalse);
    gate.complete();
    await first;
    await expectLater(sending, throwsA(isA<IdentityKeyChangedException>()));
    expect(contacts.stateOf(bobId).record!.current, bob.key);
  });

  test('拉不到：先按本机记录', () async {
    server.onFetch = () async => throw Exception('offline');
    await service.sync();
    expect((await contacts.sessionForSending(bobId)).contactKey, bob.key);
    expect(alarms, 0);
  });

  test('冲突：停止发送，不覆盖远端，也不反复上传；服务器给回原来的钥也不解除', () async {
    await contacts.refresh(bobId);
    server.row = await sealed(3, {bobId: rec(mallory)});
    await service.sync();
    await service.sync();
    expect(contacts.stateOf(bobId).conflictsWithOtherDevice, isTrue);
    await expectLater(contacts.sessionForSending(bobId),
        throwsA(isA<IdentityKeyChangedException>()));
    expect(server.uploads, isEmpty);
    // 别的联系人有变化时照常上传，冲突的那条仍是远端的
    await contacts.refresh(carolId);
    await settle();
    expect(await onServer(), {bobId: rec(mallory), carolId: rec(mallory)});
    await contacts.confirmChange(bobId, shownKey: mallory.key);
    await settle();
    expect((await onServer())[bobId], rec(mallory, history: [bob], gen: 1));
    expect(contacts.stateOf(bobId).conflictsWithOtherDevice, isFalse);
  });

  test('冲突时保留本机的：清冲突、恢复发送并上传；拒绝过的那把再出现要确认', () async {
    await contacts.refresh(bobId);
    server.row = await sealed(3, {bobId: rec(mallory)});
    await service.sync();
    await contacts.keepCurrentKey(bobId,
        shownKey: bob.key, rejectedKey: mallory.key);
    await settle();
    expect((await onServer())[bobId], rec(bob, history: [mallory], gen: 1));
    expect((await contacts.sessionForSending(bobId)).contactKey, bob.key);
    source.current[bobId] = mallory.key.base64;
    await expectLater(contacts.sessionForSending(bobId),
        throwsA(isA<IdentityKeyChangedException>()));
  });

  test('自己的群：取并集，本机新记下的触发上传，采用别的设备的不再上传', () async {
    await signal.markOwnGroup(9);
    server.row = await sealed(1, {bobId: rec(bob)}, owned: {5});
    await service.sync();
    expect(signal.isOwnGroup(5), isTrue);
    expect((await onServerData()).ownedGroups, {5, 9});
    expect(server.uploads, [2]);
    await settle();
    expect(server.uploads, [2]);

    await signal.markOwnGroup(3);
    await signal.markOwnGroup(3);
    await settle();
    expect(server.uploads, [2, 3]);
    expect((await onServerData()).ownedGroups, {3, 5, 9});
    // 远端少了也不删本机的，数据异常时照样带上
    server.row = await sealed(1, {});
    await service.sync();
    expect(signal.ownGroups, {3, 5, 9});
    expect((await onServerData()).ownedGroups, {3, 5, 9});
  });

  test('读不出来的本机记录：不动它，远端那条保留，其他照常', () async {
    await keys.put(recordKey(uid, bobId), 'broken');
    await contacts.refresh(carolId);
    server.row = await sealed(1, {bobId: rec(bob)});
    await service.sync();
    expect(keys.get(recordKey(uid, bobId)), 'broken');
    expect(await onServer(), {bobId: rec(bob), carolId: rec(mallory)});
  });

  test('上传冲突：重新拉取、合并、再传，最多 3 次', () async {
    await contacts.refresh(bobId);
    server.beforeUpload =
        () async => server.row = await sealed(7, {carolId: rec(mallory)});
    await service.sync();
    expect(server.uploads, [8]);
    expect(await onServer(), {bobId: rec(bob), carolId: rec(mallory)});

    server.row = await sealed(19, {carolId: rec(mallory)});
    server.fetches = 0;
    var version = 20;
    Future<void> race() async {
      server
        ..row = await sealed(version++, {carolId: rec(mallory)})
        ..beforeUpload = race;
    }

    server.beforeUpload = race;
    final before = seen();
    alarms = 0;
    await service.sync();
    expect(server.fetches, 3);
    expect(server.uploads, [8]);
    // 冲突时不写上传的版本，只写通过检查的拉取结果
    expect((before, seen()), (8, 21));
  });

  group('防回滚', () {
    late _Row old;
    setUp(() async {
      await contacts.refresh(bobId);
      old = await sealed(1, {bobId: rec(mallory, history: [bob], gen: 1)});
      server.row = await sealed(5, {bobId: rec(bob)});
      await service.sync();
      expect((seen(), alarms), (5, 0));
    });

    Future<void> rejects(_Row row, {required int next}) async {
      server.row = row;
      await service.sync();
      expect(alarms, 1);
      expect(contacts.stateOf(bobId).record!.synced, rec(bob));
      expect(contacts.stateOf(bobId).record!.pending, isNull);
      expect(server.uploads, [next]);
      expect(await onServer(), {bobId: rec(bob)});
      expect(seen(), next);
    }

    test('版本低于见过的', () => rejects(old, next: 6));
    test('见过版本却返回没有', () => rejects(_none, next: 6));
    test('版本相同、密文不同', () async => rejects(
        await sealed(5, {bobId: rec(mallory, history: [bob], gen: 1)}),
        next: 6));
    test('旧密文标成新版本：解密失败', () => rejects(
        (version: 9, identityFp: me.fp, blob: old.blob), next: 10));
    test('不是 Base64', () =>
        rejects((version: 9, identityFp: me.fp, blob: '*'), next: 10));
    test('指纹不是本机这把钥', () async {
      final row = await sealed(9, {bobId: rec(bob)});
      await rejects(
          (version: 9, identityFp: '0' * 16, blob: row.blob), next: 10);
    });
  });

  test('只读、待授权或别的账号的登录态、待上传：不联网', () async {
    await contacts.refresh(bobId);
    server.session = null;
    await service.sync();
    server.session = uid + 1;
    await service.sync();
    server.session = uid;
    await signal.markIdentityUploadPending(
        userId: uid, localFingerprint: me.fp);
    await service.sync();
    await makeReadOnly(uid);
    await service.sync();
    expect(server.fetches, 0);
    await expectLater(service.exportRecords(), throwsStateError);
  });

  test('拉取期间切换账号：两个账号都不写', () async {
    server.row = await sealed(1, {bobId: rec(bob)});
    server.onFetch = () async {
      await keys.put(
          '${prefixOf(uid + 1)}local_keypair', await bob.storedJson());
      await signal.initialize(
          userId: uid + 1, deviceId: AppConfig.defaultDeviceId);
      server.session = uid + 1;
    };
    await service.sync();
    uid++;
    expect(keys.keys.where((k) => '$k'.contains('contact_identity')), isEmpty);
    expect(keys.keys.where((k) => '$k'.contains('ikr_')), isEmpty);
    expect(alarms, 0);
  });

  test('授权载荷：导出再导入，新设备以它为起点，能发现服务器给旧版本', () async {
    await contacts.refresh(bobId);
    await contacts.markVerified(bobId, verifiedKey: bob.key);
    await signal.markOwnGroup(12);
    await service.sync();
    await contacts.refresh(carolId);
    await service.sync();
    final json = (await service.exportRecords()).toJson();
    expect(json['ikr_version'], 2);
    expect(json['owned_groups'], [12]);
    expect(json['ikr_hash'], identityBlobHash(server.row.blob));
    service.dispose();

    // 同一个账号的另一台手机
    await keys.clear();
    await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
    final data = IdentityRecordsExport.fromJson(
        {...json, 'identity_records': json['identity_records']});
    await expectLater(service.importRecords(data, userId: uid + 1),
        throwsA(isA<IdentityAccountChangedException>()));
    await service.importRecords(data, userId: uid);
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.verified);
    expect(contacts.hasRecord(carolId), isTrue);
    expect(signal.ownGroups, {12});
    expect(seen(), 2);
    server.row = await sealed(1, {bobId: rec(mallory)});
    await service.sync();
    expect(alarms, 1);
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.verified);

    for (final bad in [
      {'ikr_version': -1},
      {'ikr_version': 0},
      {'ikr_hash': ''},
      {'ikr_hash': 'X' * 64},
      {'identity_records': null},
      {'owned_groups': 1},
    ]) {
      expect(() => IdentityRecordsExport.fromJson({...json, ...bad}),
          throwsA(isA<E2eeMalformedException>()),
          reason: '$bad');
    }
  });

  group('查询公钥', () {
    test('同时查的合并成一次，一次最多 100 个；没返回的单独报错', () async {
      final batches = <List<int>>[];
      final lookup = ServerContactKeySource(lookup: (ids) async {
        batches.add(ids);
        return {for (final id in ids) if (id != 5) id: 'k$id'};
      });
      final results = await Future.wait([
        for (var id = 1; id <= 150; id++)
          lookup
              .currentIdentityKey(id)
              .then<Object>((v) => v, onError: (Object e) => e),
        lookup.currentIdentityKey(150),
      ]);
      expect(batches.map((b) => b.length), [100, 50]);
      expect(results[0], 'k1');
      expect(results[4], isA<ContactKeyUnavailableException>());
      expect(results.last, 'k150');
      expect(await lookup.currentIdentityKey(7), 'k7');
      expect(batches.length, 3);
    });

    test('请求失败时每个等待的都失败', () async {
      final lookup =
          ServerContactKeySource(lookup: (_) async => throw StateError('x'));
      await Future.wait([
        for (final id in [1, 2])
          expectLater(lookup.currentIdentityKey(id), throwsStateError),
      ]);
    });

    test('没返回不算换钥：已有的记录不变', () async {
      await contacts.refresh(bobId);
      source.onCurrent =
          (id) async => throw ContactKeyUnavailableException(id);
      await expectLater(contacts.sessionForSending(bobId),
          throwsA(isA<ContactKeyUnavailableException>()));
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
    });
  });
}
