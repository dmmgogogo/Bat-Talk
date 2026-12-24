// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/identity_key_record.dart';

import 'e2ee_test_helpers.dart';

void main() {
  IdentityPublicKey key(int fill) =>
      IdentityPublicKey(Uint8List(32)..fillRange(0, 32, fill));
  final k1 = key(1), k2 = key(2), k3 = key(3);
  final changed = throwsType<IdentityKeyChangedException>();
  final mismatch = throwsType<IdentityKeyMismatchException>();

  IdentityKeyRecord first() => observeIdentityKey(null, k1).$1;
  IdentityKeyRecord verified() =>
      markIdentityKeyVerified(first(), verifiedKey: k1);
  IdentityKeyRecord pending() => observeIdentityKey(verified(), k2).$1;

  test('首次见到：记为当前钥，未验证', () {
    final (record, result) = observeIdentityKey(null, k1);
    expect(result, IdentityKeyObservation.firstSeen);
    expect(record.current, k1);
    expect(record.history, isEmpty);
    expect(record.pending, isNull);
    expect(record.verified, isFalse);
    expect(record.changeSeen, isFalse);
    expect(record.requireUsableKey(), k1);
  });

  test('升级时与旧缓存不一致：没有当前钥，直接等确认', () {
    final (record, result) =
        observeIdentityKey(null, k1, conflictsWithLegacyCache: true);
    expect(result, IdentityKeyObservation.changed);
    expect(record.current, isNull);
    expect(record.pending, k1);
    expect(record.changeSeen, isTrue);
    expect(record.requireUsableKey, changed);

    // 再看到同一把也不会自动接受
    final (again, againResult) = observeIdentityKey(record, k1);
    expect(againResult, IdentityKeyObservation.changed);
    expect(again.requireUsableKey, changed);

    final confirmed = confirmIdentityKeyChange(again, shownKey: k1);
    expect(confirmed.requireUsableKey(), k1);
    expect(confirmed.history, isEmpty);
    expect(confirmed.verified, isFalse);
  });

  test('相同：不变', () {
    final before = verified();
    final (record, result) = observeIdentityKey(before, k1);
    expect(result, IdentityKeyObservation.unchanged);
    expect(record, same(before));
    expect(record.verified, isTrue);
  });

  test('变更：写入 pending，停止使用，当前钥和历史不动', () {
    final (record, result) = observeIdentityKey(verified(), k2);
    expect(result, IdentityKeyObservation.changed);
    expect(record.current, k1);
    expect(record.pending, k2);
    expect(record.history, isEmpty);
    expect(record.changeSeen, isTrue);
    expect(record.requireUsableKey, changed);
  });

  test('等待确认时又变：以最后一把为准', () {
    final (record, result) = observeIdentityKey(pending(), k3);
    expect(result, IdentityKeyObservation.changed);
    expect(record.pending, k3);
    expect(record.current, k1);
  });

  test('确认：旧钥进历史，验证失效', () {
    final record = confirmIdentityKeyChange(pending(), shownKey: k2);
    expect(record.current, k2);
    expect(record.pending, isNull);
    expect(record.history, [k1]);
    expect(record.verified, isFalse);
    expect(record.changeSeen, isFalse);
    expect(record.requireUsableKey(), k2);
  });

  test('确认时带的不是 pending 那把：拒绝', () {
    // 界面显示 k2 期间服务器又换成 k3
    final raced = observeIdentityKey(pending(), k3).$1;
    expect(() => confirmIdentityKeyChange(raced, shownKey: k2), mismatch);
    expect(() => confirmIdentityKeyChange(pending(), shownKey: k1), mismatch);
    expect(() => confirmIdentityKeyChange(first(), shownKey: k1), mismatch);
  });

  test('换回旧钥：清掉 pending，保留验证和变更提示', () {
    final (record, result) = observeIdentityKey(pending(), k1);
    expect(result, IdentityKeyObservation.restored);
    expect(record.pending, isNull);
    expect(record.current, k1);
    expect(record.verified, isTrue);
    expect(record.changeSeen, isTrue);
    expect(record.requireUsableKey(), k1);
    // 提示不会因为再看到一次就消失
    expect(observeIdentityKey(record, k1).$1.changeSeen, isTrue);
  });

  test('历史里的旧钥再出现：仍要确认，确认后从历史移出，且不恢复验证', () {
    final onK2 = confirmIdentityKeyChange(pending(), shownKey: k2);
    final (record, result) = observeIdentityKey(onK2, k1);
    expect(result, IdentityKeyObservation.changed);
    expect(record.requireUsableKey, changed);
    final back = confirmIdentityKeyChange(record, shownKey: k1);
    expect(back.current, k1);
    expect(back.history, [k2]);
    expect(back.verified, isFalse);
  });

  test('标记已验证：只认当前钥，且没有待确认的变更', () {
    expect(verified().verified, isTrue);
    expect(() => markIdentityKeyVerified(first(), verifiedKey: k2), mismatch);
    expect(() => markIdentityKeyVerified(pending(), verifiedKey: k1), mismatch);
    expect(() => markIdentityKeyVerified(pending(), verifiedKey: k2), mismatch);
  });

  test('重新核对安全码后清除变更提示', () {
    final restored = observeIdentityKey(pending(), k1).$1;
    expect(restored.changeSeen, isTrue);
    final record = markIdentityKeyVerified(restored, verifiedKey: k1);
    expect(record.changeSeen, isFalse);
    expect(record.verified, isTrue);
  });

  test('有未确认的变更时 verified 仍说旧钥，界面必须先看 pending', () {
    expect(pending().verified, isTrue);
    expect(pending().pending, isNotNull);
  });

  test('记录不可变', () {
    final record = confirmIdentityKeyChange(pending(), shownKey: k2);
    expect(() => record.history.add(k3), throwsUnsupportedError);
    k1.bytes[0] = 99;
    expect(k1, key(1));
  });

  test('公钥：长度、Base64 和指纹', () {
    expect(IdentityPublicKey(vectorBytes('pubA')).fingerprint, vectors['fpA']);
    expect(IdentityPublicKey.fromBase64(k1.base64), k1);
    expect(() => IdentityPublicKey(Uint8List(31)),
        throwsType<E2eeInvalidInputException>());
    for (final bad in ['', '***', base64Encode(Uint8List(31))]) {
      expect(() => IdentityPublicKey.fromBase64(bad),
          throwsType<E2eeMalformedException>());
    }
  });

  group('JSON', () {
    test('每种状态往返一致', () {
      for (final record in [
        first(),
        verified(),
        pending(),
        observeIdentityKey(pending(), k1).$1,
        confirmIdentityKeyChange(pending(), shownKey: k2),
        observeIdentityKey(null, k1, conflictsWithLegacyCache: true).$1,
      ]) {
        final copy = IdentityKeyRecord.fromJson(record.toJson());
        expect(copy.toJson(), record.toJson());
        expect(copy.current, record.current);
        expect(copy.pending, record.pending);
        expect(copy.history, record.history);
        expect(copy.verified, record.verified);
        expect(copy.changeSeen, record.changeSeen);
      }
    });

    test('损坏或自相矛盾的记录抛异常，不会变成空记录', () {
      final base = jsonDecode(pending().toJson()) as Map<String, dynamic>;
      String edit(Map<String, dynamic> change) =>
          jsonEncode({...base, ...change});
      final cases = <String, String>{
        '空串': '',
        '非 JSON': '{',
        '数组': '[]',
        '当前钥类型不对': edit({'current': 1}),
        '当前钥长度不对': edit({'current': 'AAAA'}),
        '历史不是数组': edit({'history': 'x'}),
        '历史元素类型不对': edit({
          'history': [1]
        }),
        '标志类型不对': edit({'change_seen': 'true'}),
        '两把钥都没有': edit({'current': null, 'pending': null, 'verified': null}),
        '没有当前钥却有历史': edit({
          'current': null,
          'verified': null,
          'history': [k3.base64]
        }),
        'pending 等于当前钥': edit({'pending': k1.base64}),
        '验证的不是当前钥': edit({'verified': k2.base64}),
        '历史含当前钥': edit({
          'history': [k1.base64]
        }),
        '历史重复': edit({
          'history': [k3.base64, k3.base64]
        }),
      };
      cases.forEach((name, text) {
        expect(() => IdentityKeyRecord.fromJson(text),
            throwsType<E2eeMalformedException>(),
            reason: name);
      });
      expect(() => IdentityKeyRecord.fromJson(edit({'v': 2})),
          throwsType<E2eeUnsupportedVersionException>());
    });
  });
}
