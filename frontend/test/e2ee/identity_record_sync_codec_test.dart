// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 公钥记录同步的编解码和合并（多端规格 5.2、5.3）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/e2ee_primitives.dart';
import 'package:bat_talk/services/e2ee/identity_key_record.dart';
import 'package:bat_talk/services/e2ee/identity_record_sync_codec.dart';
import 'package:flutter_test/flutter_test.dart';

/// 由 tool/e2ee/gen_identity_record_sync_vectors.py 生成。
final v = jsonDecode(
    File('test/e2ee/identity_record_sync_vectors.json')
        .readAsStringSync()) as Map<String, dynamic>;

IdentityPublicKey k(int n) =>
    IdentityPublicKey(Uint8List.fromList(List.filled(32, n)));

SyncedIdentityRecord rec(int current,
        {List<int> history = const [], bool verified = false, int gen = 0}) =>
    SyncedIdentityRecord(
        current: k(current),
        history: history.map(k).toList(),
        verified: verified,
        gen: gen);

IdentityKeyRecord local(SyncedIdentityRecord r) =>
    IdentityKeyRecord.merged(null, r);

void main() {
  group('加解密', () {
    final uid = v['uid'] as int, version = v['version'] as int;
    final priv = base64Decode(v['priv'] as String);
    final fp = v['fp'] as String, blob = v['blob'] as String;
    final records = {
      1002: rec(3, history: [1, 2], verified: true, gen: 2),
      7: rec(1),
    };
    final data = (contacts: records, ownedGroups: {70000, 5});
    Future<SyncedIdentityData> decrypt(
            {String? content,
            Uint8List? key,
            int? userId,
            int? ver,
            String? finger}) =>
        decryptIdentityRecords(
            blob: content ?? blob,
            privateKey: key ?? priv,
            userId: userId ?? uid,
            version: ver ?? version,
            identityFingerprint: finger ?? fp);

    test('与 Python 向量逐字节一致', () async {
      expect(
          await encryptIdentityRecords(
              data: data,
              privateKey: priv,
              userId: uid,
              version: version,
              identityFingerprint: fp,
              fixedIv: FixedIv(base64Decode(v['iv'] as String))),
          blob);
      final opened = await decrypt();
      expect(opened.contacts, records);
      expect(opened.ownedGroups, v['owned_groups']);
      expect(identityBlobHash(blob), v['hash']);
      expect(jsonEncode(identityRecordsToJson(records)),
          jsonEncode(v['contacts']));
    });

    test('版本、账号、指纹、私钥、密文任一处不同都解不开', () async {
      final bad = throwsA(isA<E2eeAuthenticationException>());
      await expectLater(decrypt(ver: version - 1), bad);
      await expectLater(decrypt(userId: uid + 1), bad);
      await expectLater(decrypt(finger: '0' * 16), bad);
      await expectLater(decrypt(key: Uint8List(32)), bad);
      final outer = jsonDecode(utf8.decode(base64Decode(blob))) as Map;
      final ct = base64Decode(outer['ct'] as String)..[0] ^= 1;
      await expectLater(
          decrypt(
              content: base64Encode(
                  utf8.encode(jsonEncode({...outer, 'ct': base64Encode(ct)})))),
          bad);
    });

    test('owned_groups：缺失按空，写出时升序去重，不合法的拒绝', () {
      expect(ownedGroupsFromJson(null), isEmpty);
      expect(ownedGroupsToJson(ownedGroupsFromJson([9, 3, 9])), [3, 9]);
      for (final bad in <Object>[
        {},
        'x',
        [0],
        [-1],
        ['1'],
        [1.5],
        [null],
      ]) {
        expect(() => ownedGroupsFromJson(bad),
            throwsA(isA<E2eeMalformedException>()),
            reason: '$bad');
      }
    });

    test('不合法的记录整体拒绝', () {
      final good = (v['contacts'] as Map<String, dynamic>)['1002'] as Map;
      for (final json in <Object?>[
        null,
        [],
        {'0': good},
        {'-1': good},
        {'01': good},
        {'x': good},
        {'1': null},
        {'1': {...good, 'current': 'AA=='}},
        {'1': {...good, 'history': [good['current']]}},
        {'1': {...good, 'verified': 1}},
        {'1': {...good, 'gen': -1}},
        {'1': {...good}..remove('gen')},
      ]) {
        expect(() => identityRecordsFromJson(json is Map ? {...json} : json),
            throwsA(isA<E2eeMalformedException>()),
            reason: '$json');
      }
    });
  });

  group('合并表', () {
    void check(String name, SyncedIdentityRecord l, SyncedIdentityRecord r,
        SyncedIdentityRecord? expected) {
      test(name, () {
        final lr = mergeSyncedRecords(l, r), rl = mergeSyncedRecords(r, l);
        expect(lr, expected);
        expect(rl, expected);
        // 顺序也一致，否则两台设备存的内容不同
        expect(lr?.history, rl?.history);
      });
    }

    check('当前钥相同：历史并集，验证取或，gen 取大',
        rec(1, history: [2, 3], gen: 1), rec(1, history: [4], verified: true),
        rec(1, history: [2, 3, 4], verified: true, gen: 1));
    check('一边已确认换钥：采用新的，旧钥的验证不带过来',
        rec(1, history: [3], verified: true), rec(2, history: [1], gen: 1),
        rec(2, history: [1, 3], gen: 1));
    // gen 大的一边是旧钥：先比 gen 就会选错
    check('继承关系优先于 gen', rec(1, history: [3, 4], gen: 5),
        rec(2, history: [1], verified: true, gen: 1),
        rec(2, history: [1, 3, 4], verified: true, gen: 1));
    check('互相都在历史里：采用 gen 大的', rec(1, history: [2], gen: 2),
        rec(2, history: [1], gen: 1), rec(1, history: [2], gen: 2));
    check('互相都在历史里、gen 相等：冲突', rec(1, history: [2], gen: 1),
        rec(2, history: [1], gen: 1), null);
    check('互相都不在：冲突，gen 大也一样', rec(1, gen: 9), rec(2), null);
  });

  group('并进本机', () {
    test('只有一边有：采用有的那边', () {
      final r = rec(1, verified: true, gen: 1);
      final adopted = mergeIntoLocal(null, r);
      expect((adopted.record!.synced, adopted.upload), (r, r));
      final kept = mergeIntoLocal(local(r), null);
      expect((kept.record!.synced, kept.upload), (r, r));
    });

    test('冲突：当前钥不变，对方的进 pending；上传原样保留远端', () {
      final mine = local(rec(1, verified: true)), theirs = rec(2, gen: 3);
      final result = mergeIntoLocal(mine, theirs);
      expect(result.record!.synced, mine.synced);
      expect(result.record!.pending, k(2));
      expect(result.record!.syncConflict, k(2));
      expect(result.record!.requireUsableKey,
          throwsA(isA<IdentityKeyChangedException>()));
      expect(result.upload, theirs);
      // 存盘往返
      final again = IdentityKeyRecord.fromJson(result.record!.toJson());
      expect(again.toJson(), result.record!.toJson());
      // 远端没有这一条时仍是冲突，也不上传
      final alone = mergeIntoLocal(again, null);
      expect((alone.record!.pending, alone.upload), (k(2), null));
    });

    test('冲突不能由服务器换回当前钥解除', () {
      final conflict = mergeIntoLocal(local(rec(1)), rec(2)).record!;
      for (final first in [1, 2, 3]) {
        var (record, result) = observeIdentityKey(conflict, k(first));
        expect(result, IdentityKeyObservation.changed);
        (record, result) = observeIdentityKey(record, k(1));
        expect(record.pending, k(2), reason: '$first');
        expect(result, IdentityKeyObservation.changed);
      }
    });

    test('冲突由用户确认后 gen 加一，再合并就采用并上传本机这条', () {
      final theirs = rec(2);
      final conflict = mergeIntoLocal(local(rec(1)), theirs).record!;
      final confirmed = confirmIdentityKeyChange(conflict, shownKey: k(2));
      expect(confirmed.synced, rec(2, history: [1], gen: 1));
      expect(confirmed.syncConflict, isNull);
      final result = mergeIntoLocal(confirmed, theirs);
      expect(result.record!.pending, isNull);
      expect(result.upload, rec(2, history: [1], gen: 1));
      // 另一台设备（2）也不再冲突
      expect(mergeIntoLocal(local(theirs), result.upload).record!.pending,
          isNull);
    });

    test('冲突时保留本机那把：gen 加一、验证不变，另一台设备也改用它', () {
      for (final (mine, theirs) in [
        (rec(1, verified: true), rec(2, gen: 4)),
        (rec(1, history: [2], gen: 1), rec(2, history: [1], gen: 1)),
      ]) {
        final conflict = mergeIntoLocal(local(mine), theirs).record!;
        final kept = keepCurrentIdentityKey(conflict,
            shownKey: k(1), rejectedKey: k(2));
        expect(kept.synced,
            rec(1, history: [2], verified: mine.verified, gen: mine.gen + 1));
        expect((kept.pending, kept.syncConflict), (null, null));
        final result = mergeIntoLocal(kept, theirs);
        expect(result.record!.pending, isNull);
        expect(result.upload!.current, k(1));
        final other = mergeIntoLocal(local(theirs), result.upload).record!;
        expect((other.current, other.pending), (k(1), null));
      }
    });

    test('保留本机：界面上的两把有一把对不上、或不是设备冲突，都拒绝', () {
      final conflict = mergeIntoLocal(local(rec(1)), rec(2)).record!;
      final mismatch = throwsA(isA<IdentityKeyMismatchException>());
      void rejects(IdentityKeyRecord r, int shown, int rejected) => expect(
          () => keepCurrentIdentityKey(r,
              shownKey: k(shown), rejectedKey: k(rejected)),
          mismatch);
      rejects(conflict, 3, 2);
      rejects(conflict, 1, 3);
      // 服务器又给了第三把：先处理那一把
      rejects(observeIdentityKey(conflict, k(3)).$1, 1, 2);
      // 只是服务器换钥，不能用「保留本机」跳过
      rejects(observeIdentityKey(local(rec(1)), k(2)).$1, 1, 2);
    });

    test('冲突消失后自动解除', () {
      final conflict = mergeIntoLocal(local(rec(2)), rec(1)).record!;
      final result =
          mergeIntoLocal(conflict, rec(2, history: [1], gen: 1)).record!;
      expect((result.pending, result.syncConflict), (null, null));
    });

    test('另一台设备已确认本机待确认的那把：清掉 pending；别的 pending 保留', () {
      final waiting = observeIdentityKey(local(rec(1)), k(2)).$1;
      final theirs = rec(2, history: [1], gen: 1);
      final cleared = mergeIntoLocal(waiting, theirs).record!;
      expect((cleared.current, cleared.pending, cleared.changeSeen),
          (k(2), null, false));
      final other = observeIdentityKey(local(rec(1)), k(3)).$1;
      final kept = mergeIntoLocal(other, theirs).record!;
      expect((kept.current, kept.pending), (k(2), k(3)));
    });

    test('升级时等确认、还没有当前钥：不上传；采用远端', () {
      final waiting =
          observeIdentityKey(null, k(2), conflictsWithLegacyCache: true).$1;
      expect(mergeIntoLocal(waiting, null).upload, isNull);
      // 另一台设备只是首次记录了同一把钥：不算确认过
      final still = mergeIntoLocal(waiting, rec(2));
      expect((still.record!.current, still.record!.pending), (null, k(2)));
      expect(still.upload, rec(2));
      for (final confirmed in [rec(2, verified: true), rec(2, gen: 1)]) {
        final record = mergeIntoLocal(waiting, confirmed).record!;
        expect((record.current, record.pending), (k(2), null));
      }
      final kept = mergeIntoLocal(waiting, rec(1)).record!;
      expect((kept.current, kept.pending), (k(1), k(2)));
    });
  });

  test('没有 gen 的旧记录按 0；标记已验证不改 gen', () {
    final json = jsonDecode(local(rec(1)).toJson()) as Map<String, dynamic>;
    final old = IdentityKeyRecord.fromJson(jsonEncode(json..remove('gen')));
    expect(old.gen, 0);
    final confirmed = confirmIdentityKeyChange(
        observeIdentityKey(old, k(2)).$1,
        shownKey: k(2));
    expect(confirmed.gen, 1);
    expect(markIdentityKeyVerified(confirmed, verifiedKey: k(2)).gen, 1);
    expect(observeIdentityKey(confirmed, k(3)).$1.gen, 1);
  });
}
