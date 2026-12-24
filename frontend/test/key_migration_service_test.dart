// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 换机密钥迁移 S3：导出计划与导入（服务层）。
//
// 不连任何服务器：服务器指纹由测试替身注入；generateIdentityKey 的上传会因为没打开
// userBox 在发请求前就失败（与 identity_key_load_test.dart 相同的做法）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/key_migration/key_migration_service.dart';
import 'package:bat_talk/services/key_migration/migration_codec.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const _envName =
    AppConfig.currentEnvironment == AppEnvironment.production ? 'prod' : 'dev';
const _env = AppConfig.currentEnvironment;
const _otherEnv = _env == AppEnvironment.production
    ? AppEnvironment.development
    : AppEnvironment.production;

String _prefix(int uid) => '${_envName}_u${uid}_';
String _idKey(int uid) => '${_prefix(uid)}local_keypair';
String _listKey(int uid, int gid) => '${_prefix(uid)}group_keys_$gid';
String _curKey(int uid, int gid) => '${_prefix(uid)}group_key_$gid';

String _fp(List<int> pub) => crypto.sha256
    .convert(pub)
    .bytes
    .sublist(0, 8)
    .map((b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

Uint8List _key(int seed, [int len = 32]) =>
    Uint8List.fromList(List.generate(len, (i) => (seed * 31 + i) & 0xFF));

class _Identity {
  final Uint8List privateKey;
  final List<int> publicKey;
  String get fp => _fp(publicKey);
  _Identity(this.privateKey, this.publicKey);
}

Future<_Identity> _newIdentity() async {
  final kp = await X25519().newKeyPair();
  return _Identity(Uint8List.fromList(await kp.extractPrivateKeyBytes()),
      (await kp.extractPublicKey()).bytes);
}

void main() {
  final signal = SignalProtocolService();
  late KeyMigrationService service;
  late Box keys;
  late Box sessions;
  var nextUid = 5000;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_key_migration');
    Hive.init(dir.path);
    keys = await Hive.openBox(AppConfig.keysBox);
    sessions = await Hive.openBox(AppConfig.sessionsBox);
  });

  setUp(() async {
    await keys.clear();
    await sessions.clear();
    service = KeyMigrationService();
  });

  /// 服务是单例并缓存密钥对：每个用例换一个 uid 重新初始化
  Future<int> freshUser() async {
    final uid = nextUid++;
    await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
    return uid;
  }

  Future<void> seedIdentity(int uid, _Identity id) => keys.put(
      _idKey(uid),
      jsonEncode({
        'publicKey': base64Encode(id.publicKey),
        'privateKey': base64Encode(id.privateKey),
      }));

  Future<void> seedGroup(int uid, int gid, Map<int, Uint8List> versions,
      {bool withCurrent = true}) async {
    await keys.put(
        _listKey(uid, gid),
        jsonEncode([
          for (final e in versions.entries)
            {'key': base64Encode(e.value), 'version': e.key, 'created_at': 'x'}
        ]));
    if (withCurrent && versions.isNotEmpty) {
      final maxV = versions.keys.reduce((a, b) => a > b ? a : b);
      await keys.put(
          _curKey(uid, gid),
          jsonEncode({
            'key': base64Encode(versions[maxV]!),
            'version': maxV,
            'created_at': 'x'
          }));
    }
  }

  Map<dynamic, dynamic> snapshot() => Map<dynamic, dynamic>.from(keys.toMap());

  test('存盘私钥 newKeyPairFromSeed 推出的公钥等于存盘公钥', () async {
    final kp = await X25519().newKeyPair();
    final priv = await kp.extractPrivateKeyBytes();
    final pub = (await kp.extractPublicKey()).bytes;
    final derived = await X25519().newKeyPairFromSeed(priv);
    expect((await derived.extractPublicKey()).bytes, pub);
  });

  group('导出', () {
    test('群主的群在前，各自按活跃度排序；不在活跃列表的排最后', () async {
      final uid = await freshUser();
      await seedIdentity(uid, await _newIdentity());
      for (final gid in [1, 2, 3, 4, 5, 6]) {
        await seedGroup(uid, gid, {0: _key(gid)});
      }
      final plan = await service.buildExportPlan(
        isOwnerByGroupId: {5: true, 2: true, 6: true},
        groupIdsByRecentActivity: [3, 5, 1, 2, 999],
      );
      // 群主：5(名次1) 2(名次3) 6(无名次)；成员：3(0) 1(2) 4(无)
      expect(plan.included, [5, 2, 6, 3, 1, 4]);
      expect(plan.notIncluded, isEmpty);
      expect(plan.skipped, isEmpty);
      expect(plan.payload.groups.map((g) => g.groupId), plan.included);
      expect(fitsInSingleQr(plan.payload), isTrue);
    });

    test('装不下的群跳过（其后的群照样尝试），没带上的群按群主/成员分类', () async {
      final uid = await freshUser();
      await seedIdentity(uid, await _newIdentity());
      final owners = <int, bool>{};
      for (var gid = 1; gid <= kMaxGroupsInQr + 2; gid++) {
        await seedGroup(uid, gid, {0: _key(gid)});
        owners[gid] = true;
      }
      for (final gid in [101, 102, 103]) {
        await seedGroup(uid, gid, {0: _key(gid)});
      }
      final plan = await service.buildExportPlan(
          isOwnerByGroupId: owners, groupIdsByRecentActivity: const []);
      expect(plan.included.length, kMaxGroupsInQr);
      expect(plan.included, List.generate(kMaxGroupsInQr, (i) => i + 1));
      final lost = plan.notIncluded
          .where((g) => g.reason == NotIncludedReason.ownerLost)
          .map((g) => g.groupId);
      final maybe = plan.notIncluded
          .where((g) => g.reason == NotIncludedReason.memberMaybeRecoverable)
          .map((g) => g.groupId);
      expect(lost, [kMaxGroupsInQr + 1, kMaxGroupsInQr + 2]);
      expect(maybe, [101, 102, 103]);
      expect(plan.losesOwnerGroups, isTrue);
      expect(fitsInSingleQr(plan.payload), isTrue);
    });

    test('排在前面的群单独就超长时跳过它，后面的群照常带上', () async {
      final uid = await freshUser();
      await seedIdentity(uid, await _newIdentity());
      // 群 1 是群主的群、排在最前，但带 150 个版本，单独就装不进一张码
      await seedGroup(uid, 1, {for (var v = 0; v < 150; v++) v: _key(v)});
      await seedGroup(uid, 2, {0: _key(2)});
      await seedGroup(uid, 3, {0: _key(3)});
      final plan = await service.buildExportPlan(
          isOwnerByGroupId: {1: true}, groupIdsByRecentActivity: const [2, 3]);
      expect(plan.included, [2, 3]);
      expect(plan.notIncluded.map((g) => (g.groupId, g.reason)),
          [(1, NotIncludedReason.ownerLost)]);
      expect(plan.losesOwnerGroups, isTrue);
    });

    test('不合规的群被跳过，其余照常带上；旧数据只有当前键的群也带上', () async {
      final uid = await freshUser();
      await seedIdentity(uid, await _newIdentity());
      await seedGroup(uid, 1, {0: _key(1), 3: _key(13)});
      await seedGroup(uid, 2, {70000: _key(2)}); // 版本号越界
      await seedGroup(uid, 3, {1: _key(3, 31)}); // 密钥 31 字节
      await seedGroup(uid, 4, {for (var v = 0; v < 256; v++) v: _key(v)});
      await keys.put(_listKey(uid, 5), 'not json');
      await seedGroup(uid, 6, {2: _key(6)});
      // 旧数据：只有 group_key_
      await keys.put(
          _curKey(uid, 7),
          jsonEncode(
              {'key': base64Encode(_key(7)), 'version': 4, 'created_at': 'x'}));

      final plan = await service.buildExportPlan(
          isOwnerByGroupId: {2: true}, groupIdsByRecentActivity: const []);
      expect(plan.included, [1, 6, 7]);
      final reasons = {for (final s in plan.skipped) s.groupId: s.reason};
      expect(reasons, {
        2: SkippedReason.versionOutOfRange,
        3: SkippedReason.badKeyLength,
        4: SkippedReason.tooManyVersions,
        5: SkippedReason.unreadable,
      });
      expect(plan.skipped.firstWhere((s) => s.groupId == 2).isOwner, isTrue);
      final g1 = plan.payload.groups.firstWhere((g) => g.groupId == 1);
      expect(g1.versions.map((v) => v.version), [0, 3]);
      expect(g1.versions[1].key, _key(13));
      final g7 = plan.payload.groups.firstWhere((g) => g.groupId == 7);
      expect(g7.versions.single.version, 4);
    });

    test('导出不改 keys box；wipe 后服务缓存的私钥不受影响', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      await seedIdentity(uid, id);
      await seedGroup(uid, 1, {0: _key(1)});
      await signal.loadKeyPair(); // 先进缓存，确认 wipe 不会清到缓存对象
      final before = snapshot();

      final plan = await service.buildExportPlan(
          isOwnerByGroupId: const {}, groupIdsByRecentActivity: const [1]);
      expect(plan.payload.identityPrivateKey, id.privateKey);
      plan.wipe();
      expect(plan.payload.identityPrivateKey.every((b) => b == 0), isTrue);
      expect(plan.payload.groups.single.versions.single.key.every((b) => b == 0),
          isTrue);

      expect(snapshot(), before);
      final kp = await signal.loadKeyPair();
      expect(await kp.extractPrivateKeyBytes(), id.privateKey);
      // 群密钥存储也未被清零
      expect(await signal.getGroupKey(1), _key(1));
    });
  });

  group('导入拒绝：本机不改', () {
    late int uid;
    late _Identity id;
    late MigrationPayload payload;
    late Map<dynamic, dynamic> before;

    setUp(() async {
      uid = await freshUser();
      id = await _newIdentity();
      payload = MigrationPayload(
          env: _env,
          userId: uid,
          identityPrivateKey: id.privateKey,
          groups: [
            MigrationGroup(groupId: 9, versions: [
              MigrationGroupKeyVersion(version: 1, key: _key(9))
            ])
          ]);
      // 本机已有一个别的群，用来证明拒绝时什么都没改
      await seedGroup(uid, 3, {0: _key(3)});
      before = snapshot();
    });

    Future<void> expectRejected(ImportRejectionReason reason,
        Future<ImportResult> Function() call) async {
      await expectLater(
          call(),
          throwsA(isA<ImportRejectedException>()
              .having((e) => e.reason, 'reason', reason)));
      expect(snapshot(), before);
    }

    test('env 不符', () async {
      await expectRejected(
          ImportRejectionReason.envMismatch,
          () => service.importPayload(
              MigrationPayload(
                  env: _otherEnv,
                  userId: uid,
                  identityPrivateKey: id.privateKey,
                  groups: payload.groups),
              currentUserId: uid,
              fetchServerFingerprint: () async => id.fp));
    });

    test('uid 不符', () async {
      await expectRejected(
          ImportRejectionReason.accountMismatch,
          () => service.importPayload(payload,
              currentUserId: uid + 1,
              fetchServerFingerprint: () async => id.fp));
    });

    test('服务器指纹不符 / 服务器无钥', () async {
      final other = await _newIdentity();
      await expectRejected(
          ImportRejectionReason.serverFingerprintMismatch,
          () => service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async => other.fp));
      await expectRejected(
          ImportRejectionReason.serverFingerprintMismatch,
          () => service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async => null));
    });

    test('服务器不可达', () async {
      await expectRejected(
          ImportRejectionReason.serverUnreachable,
          () => service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async =>
                  throw const SocketException('down')));
    });

    test('本机已有不同的钥（即使服务器指纹等于载荷）', () async {
      final local = await _newIdentity();
      await seedIdentity(uid, local);
      before = snapshot();
      await expectRejected(
          ImportRejectionReason.localKeyDiffers,
          () => service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async => id.fp));
      final kp = await signal.loadKeyPair();
      expect(_fp((await kp.extractPublicKey()).bytes), local.fp);
    });

    test('本机钥损坏：按不同拒绝，且不去查服务器', () async {
      await keys.put(_idKey(uid), 'not json');
      before = snapshot();
      var fetched = 0;
      await expectRejected(
          ImportRejectionReason.localKeyDiffers,
          () => service.importPayload(payload, currentUserId: uid,
                  fetchServerFingerprint: () async {
                fetched++;
                return id.fp;
              }));
      expect(fetched, 0, reason: '注定被拒时不该查服务器（会消耗一次性 PreKey）');
    });

    test('等服务器期间切了账号', () async {
      await expectRejected(ImportRejectionReason.accountMismatch, () {
        return service.importPayload(payload,
            currentUserId: uid, fetchServerFingerprint: () async {
          await signal.initialize(
              userId: uid + 100000, deviceId: AppConfig.defaultDeviceId);
          return id.fp;
        });
      });
    });
  });

  group('导入成功', () {
    test('新机无钥：身份钥与全部群钥版本落盘，指纹等于载荷', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      final payload = MigrationPayload(
          env: _env,
          userId: uid,
          identityPrivateKey: id.privateKey,
          groups: [
            MigrationGroup(groupId: 9, versions: [
              MigrationGroupKeyVersion(version: 1, key: _key(91)),
              MigrationGroupKeyVersion(version: 3, key: _key(93)),
            ]),
            MigrationGroup(groupId: 10, versions: [
              MigrationGroupKeyVersion(version: 0, key: _key(100)),
            ]),
          ]);
      final r = await service.importPayload(payload,
          currentUserId: uid,
          fetchServerFingerprint: () async => id.fp.toUpperCase());
      expect(r.identityKeyWritten, isTrue);
      expect(r.fingerprint, id.fp);
      expect(r.addedVersions, {
        9: [1, 3],
        10: [0]
      });

      final kp = await signal.loadKeyPair();
      expect(_fp((await kp.extractPublicKey()).bytes), id.fp);
      expect(await kp.extractPrivateKeyBytes(), id.privateKey);
      expect(await signal.getAllGroupKeys(9), [_key(91), _key(93)]);
      expect(await signal.getGroupKey(9), _key(93));
      expect(await signal.getGroupKeyVersion(9), 3);
      expect(await signal.getGroupKey(10), _key(100));
    });

    test('本机同指纹：身份钥不动，只合并群钥，冲突以本机为准', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      await seedIdentity(uid, id);
      await seedGroup(uid, 9, {1: _key(1)});
      await seedGroup(uid, 11, {5: _key(55)});
      final identityBefore = keys.get(_idKey(uid));
      final g11Before = (keys.get(_listKey(uid, 11)), keys.get(_curKey(uid, 11)));

      final payload = MigrationPayload(
          env: _env,
          userId: uid,
          identityPrivateKey: id.privateKey,
          groups: [
            MigrationGroup(groupId: 9, versions: [
              MigrationGroupKeyVersion(version: 1, key: _key(2)), // 冲突
              MigrationGroupKeyVersion(version: 2, key: _key(3)),
            ]),
            MigrationGroup(groupId: 11, versions: [
              MigrationGroupKeyVersion(version: 5, key: _key(55)), // 相同
            ]),
          ]);
      final r = await service.importPayload(payload,
          currentUserId: uid,
          fetchServerFingerprint: () async => id.fp);
      expect(r.identityKeyWritten, isFalse);
      expect(keys.get(_idKey(uid)), identityBefore);
      expect(r.conflicts.map((c) => (c.groupId, c.version)), [(9, 1)]);
      expect(r.addedVersions, {
        9: [2]
      });
      expect(await signal.getAllGroupKeys(9), [_key(1), _key(3)]);
      expect(await signal.getGroupKeyVersion(9), 2);
      expect((keys.get(_listKey(uid, 11)), keys.get(_curKey(uid, 11))),
          g11Before);
    });

    MigrationPayload payloadFor(int uid, _Identity id, int gid,
            Map<int, Uint8List> versions) =>
        MigrationPayload(
            env: _env,
            userId: uid,
            identityPrivateKey: id.privateKey,
            groups: [
              MigrationGroup(groupId: gid, versions: [
                for (final e in versions.entries)
                  MigrationGroupKeyVersion(version: e.key, key: e.value)
              ])
            ]);

    Future<void> putCurrent(int uid, int gid, int version, Uint8List key) =>
        keys.put(
            _curKey(uid, gid),
            jsonEncode({
              'key': base64Encode(key),
              'version': version,
              'created_at': 'x'
            }));

    test('旧数据只有当前键：载荷带来新版本时，旧版本并进列表不丢', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      await seedIdentity(uid, id);
      await putCurrent(uid, 9, 4, _key(4)); // 没有 group_keys_9
      final r = await service.importPayload(payloadFor(uid, id, 9, {6: _key(6)}),
          currentUserId: uid, fetchServerFingerprint: () async => id.fp);
      expect(r.addedVersions, {
        9: [6]
      });
      expect(await signal.getAllGroupKeys(9), [_key(4), _key(6)]);
      expect(await signal.getGroupKeyVersion(9), 6);
    });

    test('列表缺了当前键那一版：重写列表时把它并进去', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      await seedIdentity(uid, id);
      await seedGroup(uid, 9, {1: _key(1)}, withCurrent: false);
      await putCurrent(uid, 9, 3, _key(3)); // 列表里没有 v3
      await service.importPayload(payloadFor(uid, id, 9, {5: _key(5)}),
          currentUserId: uid, fetchServerFingerprint: () async => id.fp);
      final all = await signal.getAllGroupKeys(9);
      expect(all, containsAll([_key(1), _key(3), _key(5)]));
      expect(all.length, 3);
      expect(await signal.getGroupKeyVersion(9), 5);
    });

    test('载荷没给旧数据群带来新版本：这个群一个键都不改', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      await seedIdentity(uid, id);
      await putCurrent(uid, 9, 4, _key(4));
      final before = snapshot();
      final r = await service.importPayload(payloadFor(uid, id, 9, {4: _key(4)}),
          currentUserId: uid, fetchServerFingerprint: () async => id.fp);
      expect(r.addedVersions, isEmpty);
      expect(snapshot(), before);
    });

    test('当前指针：载荷只带来更低版本时不动，带来更高版本时指向最高版本', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      await seedIdentity(uid, id);
      // 群 9：列表有 v3、v5，当前指针停在 v3（旧版 saveGroupKey 先收到 v5、后收到 v3 会这样）
      await seedGroup(uid, 9, {3: _key(3), 5: _key(5)}, withCurrent: false);
      await putCurrent(uid, 9, 3, _key(3));
      // 群 10：指针 v1，载荷带 v2
      await seedGroup(uid, 10, {1: _key(1)});
      final payload = MigrationPayload(
          env: _env,
          userId: uid,
          identityPrivateKey: id.privateKey,
          groups: [
            MigrationGroup(groupId: 9, versions: [
              MigrationGroupKeyVersion(version: 1, key: _key(11))
            ]),
            MigrationGroup(groupId: 10, versions: [
              MigrationGroupKeyVersion(version: 2, key: _key(12))
            ]),
          ]);
      await service.importPayload(payload,
          currentUserId: uid, fetchServerFingerprint: () async => id.fp);
      // 导入不改指针；发送时不看指针，用列表里的最高版本
      expect(jsonDecode(keys.get(_curKey(uid, 9)) as String)['version'], 3);
      expect(await signal.getGroupKeyVersion(9), 5);
      expect(await signal.getGroupKey(9), _key(5));
      expect(await signal.getAllGroupKeys(9), [_key(3), _key(5), _key(11)]);
      expect(await signal.getGroupKeyVersion(10), 2);
      expect(await signal.getGroupKey(10), _key(12));
    });

    test('本机群存储无法解析：不动这个群，其余照常导入', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      await keys.put(_listKey(uid, 9), 'not json');
      final payload = MigrationPayload(
          env: _env,
          userId: uid,
          identityPrivateKey: id.privateKey,
          groups: [
            MigrationGroup(groupId: 9, versions: [
              MigrationGroupKeyVersion(version: 1, key: _key(9))
            ]),
            MigrationGroup(groupId: 10, versions: [
              MigrationGroupKeyVersion(version: 1, key: _key(10))
            ]),
          ]);
      final r = await service.importPayload(payload,
          currentUserId: uid, fetchServerFingerprint: () async => id.fp);
      expect(r.untouchedUnreadableGroups, [9]);
      expect(r.addedVersions, {
        10: [1]
      });
      expect(keys.get(_listKey(uid, 9)), 'not json');
      expect(keys.containsKey(_curKey(uid, 9)), isFalse);
      expect(await signal.getGroupKey(10), _key(10));
    });
  });

  group('写入中途失败回滚', () {
    late int uid;
    late _Identity id;
    late MigrationPayload payload;

    setUp(() async {
      uid = await freshUser();
      id = await _newIdentity();
      // 群 9 本机已有（键已存在），群 10 本机没有（键原本不存在）
      await seedGroup(uid, 9, {1: _key(1)});
      payload = MigrationPayload(
          env: _env,
          userId: uid,
          identityPrivateKey: id.privateKey,
          groups: [
            MigrationGroup(groupId: 9, versions: [
              MigrationGroupKeyVersion(version: 2, key: _key(2))
            ]),
            MigrationGroup(groupId: 10, versions: [
              MigrationGroupKeyVersion(version: 0, key: _key(10))
            ]),
          ]);
    });

    test('putAll 写到一半失败', () async {
      final before = snapshot();
      service.debugPutAll = (box, entries) async {
        // 先把全部键写进去，再失败
        await box.putAll(entries);
        throw StateError('disk full');
      };
      await expectLater(
          service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async => id.fp),
          throwsA(isA<StateError>()));
      expect(snapshot(), before);
      expect(keys.containsKey(_listKey(uid, 10)), isFalse);
      expect(keys.containsKey(_idKey(uid)), isFalse);
      await expectLater(
          signal.loadKeyPair(), throwsA(isA<NoIdentityKeyException>()));
    });

    test('自检读回的指纹不符（缓存已被填入错误的钥）', () async {
      final before = snapshot();
      final wrong = await _newIdentity();
      service.debugPutAll = (box, entries) async {
        // 写入的身份钥与载荷不符：自检时 loadKeyPair 会把它放进缓存
        final mutated = Map<String, String>.from(entries);
        mutated[_idKey(uid)] = jsonEncode({
          'publicKey': base64Encode(wrong.publicKey),
          'privateKey': base64Encode(wrong.privateKey),
        });
        await box.putAll(mutated);
      };
      await expectLater(
          service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async => id.fp),
          throwsA(isA<StateError>()));
      expect(snapshot(), before);
      // 回滚后内存缓存也必须清掉，不能还拿着错误的钥
      await expectLater(
          signal.loadKeyPair(), throwsA(isA<NoIdentityKeyException>()));
    });

    test('公钥写对了、私钥写坏了：重算公钥发现不符，回滚', () async {
      final before = snapshot();
      service.debugPutAll = (box, entries) => box.putAll({
            ...entries,
            _idKey(uid): jsonEncode({
              'publicKey': base64Encode(id.publicKey),
              'privateKey': base64Encode(Uint8List(32)),
            }),
          });
      await expectLater(
          service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async => id.fp),
          throwsA(isA<StateError>()));
      expect(snapshot(), before);
      await expectLater(
          signal.loadKeyPair(), throwsA(isA<NoIdentityKeyException>()));
    });

    test('自检失败', () async {
      final before = snapshot();
      service.debugBeforeSelfCheck = () async => throw StateError('self check');
      await expectLater(
          service.importPayload(payload,
              currentUserId: uid,
              fetchServerFingerprint: () async => id.fp),
          throwsA(isA<StateError>()));
      expect(snapshot(), before);
      await expectLater(
          signal.loadKeyPair(), throwsA(isA<NoIdentityKeyException>()));
    });
  });

  test('并发：导入与 generateIdentityKey 同时进行，身份钥只写一次且一致', () async {
    final uid = await freshUser();
    final id = await _newIdentity();
    final payload = MigrationPayload(
        env: _env, userId: uid, identityPrivateKey: id.privateKey, groups: []);

    final writes = <dynamic>[];
    final sub = keys.watch(key: _idKey(uid)).listen((e) => writes.add(e.value));

    Future<void>? init;
    service.debugAfterLocalCheck = () async {
      // 导入已确认本机无钥、还没写盘：此时让 generateIdentityKey 插进来
      init = signal
          .generateIdentityKey(
              userId: uid, expectedFingerprint: '', reset: false)
          .catchError((_) {}); // 导入先写了钥，生成会被拒绝
      await Future<void>.delayed(const Duration(milliseconds: 200));
    };

    final r = await service.importPayload(payload,
        currentUserId: uid,
        fetchServerFingerprint: () async => id.fp);
    expect(init, isNotNull);
    await init;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();

    expect(r.identityKeyWritten, isTrue);
    expect(writes.length, 1, reason: '身份钥被写了不止一次（被后写覆盖）');
    final stored = jsonDecode(keys.get(_idKey(uid)) as String) as Map;
    expect(_fp(base64Decode(stored['publicKey'] as String)), id.fp);
    final kp = await signal.loadKeyPair();
    expect(_fp((await kp.extractPublicKey()).bytes), id.fp);
  });

  group('从 /keys/status 取服务器指纹', () {
    test('有指纹：转小写返回', () {
      expect(
          KeyMigrationService.parseServerFingerprint(
              {'has_identity_key': true, 'identity_key_fingerprint': 'A5022B02B78AC636'}),
          'a5022b02b78ac636');
    });

    test('空串：服务器没有在用的钥，返回 null', () {
      expect(
          KeyMigrationService.parseServerFingerprint(
              {'has_identity_key': false, 'identity_key_fingerprint': ''}),
          isNull);
    });

    test('后端没有这个字段（旧版本）：抛错，不能当成没有钥', () {
      expect(
          () => KeyMigrationService.parseServerFingerprint(
              {'has_identity_key': true, 'remaining_prekeys': 80}),
          throwsFormatException);
    });

    test('字段类型不对：抛错', () {
      expect(
          () => KeyMigrationService.parseServerFingerprint(
              {'identity_key_fingerprint': null}),
          throwsFormatException);
    });

    test('取指纹抛错时导入按「不可达」拒绝，本机不改', () async {
      final uid = await freshUser();
      final id = await _newIdentity();
      final before = snapshot();
      await expectLater(
          service.importPayload(
              MigrationPayload(
                  env: _env,
                  userId: uid,
                  identityPrivateKey: id.privateKey,
                  groups: const []),
              currentUserId: uid,
              fetchServerFingerprint: () async =>
                  KeyMigrationService.parseServerFingerprint(const {})),
          throwsA(isA<ImportRejectedException>().having((e) => e.reason,
              'reason', ImportRejectionReason.serverUnreachable)));
      expect(snapshot(), before);
    });
  });
}
