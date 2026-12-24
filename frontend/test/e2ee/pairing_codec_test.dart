// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 扫码授权的编码、密钥派生、短码、载荷（多端规格 6.2 到 6.4），
// 与 tool/e2ee/gen_pairing_vectors.py 独立生成的向量逐项比对。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/key_migration/migration_codec.dart';
import 'package:bat_talk/services/pairing/pairing_codec.dart';
import 'package:flutter_test/flutter_test.dart';

final Matcher throwsE2ee = throwsA(isA<E2eeException>());

void main() {
  final v = jsonDecode(File('test/e2ee/pairing_vectors.json').readAsStringSync())
      as Map<String, dynamic>;
  Uint8List b(String field) => base64Decode(v[field] as String);
  final uid = v['uid'] as int;
  final pairingId = v['pairing_id'] as String;

  Uint8List transcript(
          {int? userId, String? id, Uint8List? oldPub, String? fp}) =>
      pairingTranscript(
        userId: userId ?? uid,
        pairingId: id ?? pairingId,
        newDevicePublicKey: b('n_pub'),
        oldDevicePublicKey: oldPub ?? b('o_pub'),
        identityFingerprint: fp ?? v['fp'] as String,
      );
  Future<PairingKeys> receiverKeys(
          {Uint8List? t, Uint8List? secret, Uint8List? oldPub}) =>
      PairingKeys.derive(
        privateKey: b('n_priv'),
        remotePublicKey: oldPub ?? b('o_pub'),
        secret: secret ?? b('secret'),
        transcript: t ?? transcript(oldPub: oldPub),
      );
  Uint8List flip(Uint8List bytes, int index) =>
      Uint8List.fromList(bytes)..[index] ^= 1;

  test('向量：二维码', () {
    expect(
        PairingQr(
                userId: uid,
                pairingId: pairingId,
                ephemeralPublicKey: b('n_pub'),
                secret: b('secret'))
            .encode(),
        v['qr']);
    final qr = PairingQr.decode(v['qr'] as String);
    expect(qr.userId, uid);
    expect(qr.pairingId, pairingId);
    expect(qr.ephemeralPublicKey, b('n_pub'));
    expect(qr.secret, b('secret'));
  });

  test('向量：握手记录、两端派生的密钥、短码、确认值', () async {
    expect(await x25519PublicKey(b('n_priv')), b('n_pub'));
    expect(transcript(), b('transcript'));
    final sender = await PairingKeys.derive(
        privateKey: b('o_priv'),
        remotePublicKey: b('n_pub'),
        secret: b('secret'),
        transcript: transcript());
    for (final keys in [await receiverKeys(), sender]) {
      expect(keys.encryptionKey, b('k_enc'));
      expect(keys.macKey, b('k_mac'));
      expect(keys.shortCode(b('ciphertext'), b('nonce')), v['sas']);
      expect(keys.shortCode(b('ciphertext'), b('zero_nonce')), v['zero_sas'],
          reason: '补零到 6 位');
      expect(keys.confirmation(), b('confirm'));
    }
  });

  test('向量：解开独立生成的密文，载荷逐项相符', () async {
    final plain = await (await receiverKeys()).open(b('ciphertext'));
    final payload = PairingPayload.decode(plain);
    expect(await payload.isConsistent(uid), isTrue);
    expect(payload.fingerprint, v['fp']);
    expect(payload.groups.single.versions.map((e) => e.version), [1, 2]);
    expect(jsonDecode(utf8.decode(payload.encode())), v['payload']);
  });

  test('自己加密的能解开，每次的 iv 不同', () async {
    final keys = await receiverKeys();
    final a = await keys.seal([1, 2, 3]);
    expect(await keys.open(a), [1, 2, 3]);
    expect(await keys.seal([1, 2, 3]), isNot(a));
  });

  test('改动任何一项都解密失败', () async {
    final ciphertext = b('ciphertext');
    Future<void> rejects(PairingKeys keys, [Uint8List? ct]) =>
        expectLater(keys.open(ct ?? ciphertext), throwsE2ee);
    await rejects(await receiverKeys(t: transcript(userId: uid + 1)));
    await rejects(await receiverKeys(
        t: transcript(id: pairingId.replaceFirst('f', 'e'))));
    await rejects(await receiverKeys(t: transcript(fp: '0' * 16)));
    await rejects(await receiverKeys(oldPub: b('n_pub')));
    await rejects(await receiverKeys(secret: flip(b('secret'), 0)));
    final keys = await receiverKeys();
    for (final index in [0, 12, ciphertext.length - 1]) {
      await rejects(keys, flip(ciphertext, index));
    }
    await rejects(keys, ciphertext.sublist(0, 28));
    await rejects(keys, Uint8List(kPairingMaxCiphertext + 1));
  });

  test('随机数不同、密文不同，短码都不同', () async {
    final keys = await receiverKeys();
    final code = keys.shortCode(b('ciphertext'), b('nonce'));
    expect(keys.shortCode(b('ciphertext'), flip(b('nonce'), 15)), isNot(code));
    expect(
        keys.shortCode(flip(b('ciphertext'), 40), b('nonce')), isNot(code));
  });

  test('对方给低阶点，共享密钥全零时中止', () async {
    await expectLater(receiverKeys(oldPub: Uint8List(32)), throwsE2ee);
  });

  test('不合格的二维码都拒绝', () {
    final good = v['qr'] as String;
    final body = base45Decode(good.substring(kPairingQrPrefix.length));
    String wrap(List<int> bytes) => '$kPairingQrPrefix${base45Encode(bytes)}';
    expect(PairingQr.decode(wrap(body)).userId, uid);
    for (final bad in [
      '',
      'https://example.com',
      good.toLowerCase(),
      good.replaceFirst('BTPAIR1:', 'BTPAIR2:'),
      '$good ',
      ' $good',
      wrap(body.sublist(0, 88)),
      wrap([...body, 0]),
      wrap(Uint8List.fromList(body)..[0] = 2),
      wrap(Uint8List.fromList(body)..fillRange(1, 9, 0)),
      wrap(Uint8List.fromList(body)..[1] = 0x80),
      '${good.substring(0, good.length - 1)}a',
    ]) {
      expect(() => PairingQr.decode(bad), throwsE2ee, reason: bad);
    }
  });

  test('载荷格式不对都拒绝，异常信息里没有内容', () {
    final good = v['payload'] as Map<String, dynamic>;
    final priv = (good['identity'] as Map)['priv'] as String;
    void rejects(void Function(Map<String, dynamic>) change) {
      final json = jsonDecode(jsonEncode(good)) as Map<String, dynamic>;
      change(json);
      expect(() => PairingPayload.decode(utf8.encode(jsonEncode(json))),
          throwsE2ee);
    }

    rejects((j) => j['v'] = 2);
    rejects((j) => j.remove('uid'));
    rejects((j) => j['identity'] = null);
    rejects((j) => (j['identity'] as Map)['priv'] = 'AAAA');
    rejects((j) => j['group_keys'] = {});
    rejects((j) => (j['group_keys'] as List)[0]['key'] = 'AAAA');
    rejects((j) => (j['group_keys'] as List)[0]['gid'] = 0);
    rejects((j) => (j['group_keys'] as List)[0]['kv'] = 2);
    try {
      PairingPayload.decode(utf8.encode('{"priv":"$priv"'));
      fail('应当拒绝');
    } on E2eeException catch (e) {
      expect('$e', isNot(contains(priv.substring(0, 8))));
    }
  });

  test('私钥和公钥不配、账号不符', () async {
    final plain = await (await receiverKeys()).open(b('ciphertext'));
    final p = PairingPayload.decode(plain);
    expect(await p.isConsistent(uid + 1), isFalse);
    final other = PairingPayload(
        userId: uid,
        privateKey: b('n_priv'),
        publicKey: p.publicKey,
        groups: const [],
        records: const {});
    expect(await other.isConsistent(uid), isFalse);
  });

  test('设备名：去掉控制字符、方向控制和不可见字符，截断过长的', () {
    expect(cleanDeviceName('\u202eabc\u0000\n d\u200b\ufeff '), 'abc d');
    expect(cleanDeviceName('手机📱'), '手机📱');
    expect(cleanDeviceName('📱' * 99).runes.length, 40);
    expect(cleanDeviceName(null), '');
    expect(deviceTypeLabel('ios'), 'iOS');
    expect(deviceTypeLabel('<b>'), '');
  });
}
