// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/key_migration/migration_codec.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter_test/flutter_test.dart';

/// 测试用的小参数，保证跑得快。
const _fast = Argon2Params(memoryKiB: 1024, iterations: 1, parallelism: 1);

/// 逐字节篡改这类要跑很多次解码的用例，用更小的内存。
const _tiny = Argon2Params(memoryKiB: 64, iterations: 1, parallelism: 1);

const _pin = '123456';

Uint8List _key(int seed) =>
    Uint8List.fromList(List<int>.generate(32, (i) => (seed + i * 7) & 0xFF));

MigrationPayload _samplePayload() => MigrationPayload(
      env: AppEnvironment.production,
      userId: 0x0102030405,
      identityPrivateKey: _key(1),
      groups: [
        MigrationGroup(groupId: 7, versions: [
          MigrationGroupKeyVersion(version: 1, key: _key(10)),
        ]),
        MigrationGroup(groupId: 300, versions: [
          MigrationGroupKeyVersion(version: 1, key: _key(20)),
          MigrationGroupKeyVersion(version: 258, key: _key(30)),
          MigrationGroupKeyVersion(version: 65535, key: _key(40)),
        ]),
      ],
    );

void _expectSamePayload(MigrationPayload actual, MigrationPayload expected) {
  expect(actual.env, expected.env);
  expect(actual.userId, expected.userId);
  expect(actual.identityPrivateKey, expected.identityPrivateKey);
  expect(actual.groups.length, expected.groups.length);
  for (var i = 0; i < expected.groups.length; i++) {
    final a = actual.groups[i];
    final e = expected.groups[i];
    expect(a.groupId, e.groupId);
    expect(a.versions.length, e.versions.length);
    for (var j = 0; j < e.versions.length; j++) {
      expect(a.versions[j].version, e.versions[j].version);
      expect(a.versions[j].key, e.versions[j].key);
    }
  }
}

/// 对迁移码的原始字节做修改后重新编码。
String _mutate(String code, List<int> Function(Uint8List bytes) change) =>
    base45Encode(change(base45Decode(code)));

/// 不经过 encodeMigration，手工拼一张码。可以指定头部里写的参数、版本、
/// 实际派生密钥用的参数、AAD，以及明文体。
Future<String> _handBuilt({
  required List<int> body,
  Argon2Params headerParams = _tiny,
  Argon2Params? deriveParams,
  int version = kMigrationFormatVersion,
  bool withAad = true,
  String pin = _pin,
}) async {
  final salt = List<int>.generate(16, (i) => 0xA0 + i);
  final nonce = List<int>.generate(12, (i) => 0xC0 + i);
  final header = buildMigrationHeader(
    params: headerParams,
    salt: salt,
    nonce: nonce,
    version: version,
  );
  final key = await deriveMigrationKey(
    pin: pin,
    salt: salt,
    params: deriveParams ?? headerParams,
  );
  final box = await AesGcm.with256bits().encrypt(
    body,
    secretKey: key,
    nonce: nonce,
    aad: withAad ? header : const <int>[],
  );
  return base45Encode([...header, ...box.cipherText, ...box.mac.bytes]);
}

void main() {
  group('Base45', () {
    test('RFC 9285 已知向量：编码', () {
      expect(base45Encode(utf8.encode('AB')), 'BB8');
      expect(base45Encode(utf8.encode('Hello!!')), '%69 VD92EX0');
      expect(base45Encode(utf8.encode('base-45')), 'UJCLQE7W581');
      expect(base45Encode(const <int>[]), '');
    });

    test('RFC 9285 已知向量：解码', () {
      expect(utf8.decode(base45Decode('BB8')), 'AB');
      expect(utf8.decode(base45Decode('%69 VD92EX0')), 'Hello!!');
      expect(utf8.decode(base45Decode('UJCLQE7W581')), 'base-45');
      expect(utf8.decode(base45Decode('QED8WEX0')), 'ietf!');
      expect(base45Decode(''), isEmpty);
    });

    test('任意长度往返，编码长度与 base45EncodedLength 一致', () {
      final random = Random(42);
      for (var len = 0; len <= 70; len++) {
        final bytes =
            Uint8List.fromList(List<int>.generate(len, (_) => random.nextInt(256)));
        final text = base45Encode(bytes);
        expect(text.length, base45EncodedLength(len), reason: 'len=$len');
        expect(base45Decode(text), bytes, reason: 'len=$len');
      }
      expect(base45Encode(const [0xFF, 0xFF]), 'FGW');
      expect(base45Encode(const [0xFF]), 'U5');
    });

    test('非法字符被拒', () {
      for (final bad in ['bb8', 'BB#', 'B_8', 'BB中', 'BB8\n12']) {
        expect(() => base45Decode(bad),
            throwsA(isA<MigrationFormatException>()),
            reason: bad);
      }
    });

    test('长度除 3 余 1 被拒', () {
      for (final bad in ['B', 'BB8B', 'BB8BB8B']) {
        expect(() => base45Decode(bad),
            throwsA(isA<MigrationFormatException>()),
            reason: bad);
      }
    });

    test('数值越界被拒', () {
      // 三字符最大合法值 FGW=65535，GGW=65536；两字符最大合法值 U5=255，V5=256。
      expect(base45Decode('FGW'), [0xFF, 0xFF]);
      expect(base45Decode('U5'), [0xFF]);
      for (final bad in ['GGW', ':::', 'V5', '::']) {
        expect(() => base45Decode(bad),
            throwsA(isA<MigrationFormatException>()),
            reason: bad);
      }
    });
  });

  group('密文体序列化', () {
    test('字节布局与规格逐字节一致（手写期望值）', () {
      final key1 = _key(20);
      final key2 = _key(30);
      final payload = MigrationPayload(
        env: AppEnvironment.development,
        userId: 0x0102030405,
        identityPrivateKey: _key(1),
        groups: [
          MigrationGroup(groupId: 300, versions: [
            MigrationGroupKeyVersion(version: 1, key: key1),
            MigrationGroupKeyVersion(version: 258, key: key2),
          ]),
          MigrationGroup(groupId: 5, versions: [
            MigrationGroupKeyVersion(version: 0, key: key1),
          ]),
        ],
      );
      final expected = <int>[
        0x01, // env：development=1
        0x00, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, // uid 8 字节大端
        ..._key(1), // 身份私钥
        0x00, 0x02, // 群数 2 字节大端
        0xAC, 0x02, // gid=300 的 varint
        0x02, // 版本数
        0x00, 0x01, ...key1, // version=1
        0x01, 0x02, ...key2, // version=258
        0x05, // gid=5
        0x01,
        0x00, 0x00, ...key1,
      ];
      final body = serializeMigrationBody(payload);
      expect(body, expected);
      expect(body.length, migrationBodyLength(payload));
      _expectSamePayload(parseMigrationBody(body), payload);
    });

    test('环境映射：production=0，development=1', () {
      expect(migrationEnvToByte(AppEnvironment.production), 0);
      expect(migrationEnvToByte(AppEnvironment.development), 1);
      expect(migrationEnvFromByte(0), AppEnvironment.production);
      expect(migrationEnvFromByte(1), AppEnvironment.development);
      expect(() => migrationEnvFromByte(2),
          throwsA(isA<MigrationFormatException>()));
    });

    test('每一种截断长度都被拒', () {
      final body = serializeMigrationBody(_samplePayload());
      for (var len = 0; len < body.length; len++) {
        expect(() => parseMigrationBody(body.sublist(0, len)),
            throwsA(isA<MigrationFormatException>()),
            reason: '截到 $len 字节');
      }
    });

    test('多余尾字节被拒', () {
      final body = serializeMigrationBody(_samplePayload());
      for (final tail in [
        [0x00],
        [0x01, 0x02, 0x03],
      ]) {
        expect(() => parseMigrationBody([...body, ...tail]),
            throwsA(isA<MigrationFormatException>()));
      }
      // 0 个群时，尾部多出的字节同样被拒。
      final empty = serializeMigrationBody(MigrationPayload(
        env: AppEnvironment.production,
        userId: 1,
        identityPrivateKey: _key(1),
        groups: const [],
      ));
      expect(parseMigrationBody(empty).groups, isEmpty);
      expect(() => parseMigrationBody([...empty, 0x00]),
          throwsA(isA<MigrationFormatException>()));
    });

    test('非法取值被拒：未知环境、0 个版本、群重复、版本重复、uid 越界', () {
      final prefix = <int>[0x00, 0, 0, 0, 0, 0, 0, 0, 9, ..._key(1)];
      final k = _key(2);
      // 基线：同样的拼法是合法的。
      expect(
          parseMigrationBody([...prefix, 0, 1, 0x07, 1, 0, 1, ...k])
              .groups
              .single
              .groupId,
          7);
      final cases = <String, List<int>>{
        '未知环境': [0x02, ...prefix.sublist(1), 0, 0],
        '0 个版本': [...prefix, 0, 1, 0x07, 0],
        '群重复': [...prefix, 0, 2, 0x07, 1, 0, 1, ...k, 0x07, 1, 0, 2, ...k],
        '版本重复': [...prefix, 0, 1, 0x07, 2, 0, 1, ...k, 0, 1, ...k],
        'uid 越界': [0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, ..._key(1), 0, 0],
      };
      cases.forEach((name, bytes) {
        expect(() => parseMigrationBody(bytes),
            throwsA(isA<MigrationFormatException>()),
            reason: name);
      });
    });

    test('varint：非最短编码和超长编码被拒', () {
      final prefix = <int>[0x00, 0, 0, 0, 0, 0, 0, 0, 9, ..._key(1), 0, 1];
      final rest = <int>[1, 0, 1, ..._key(2)];
      // 基线：0x80 0x01 = 128。
      expect(
          parseMigrationBody([...prefix, 0x80, 0x01, ...rest])
              .groups
              .single
              .groupId,
          128);
      // 非最短：0x87 0x00 表示 7，本应写成 0x07。
      expect(() => parseMigrationBody([...prefix, 0x87, 0x00, ...rest]),
          throwsA(isA<MigrationFormatException>()));
      // 超长：10 个字节。
      expect(
          () => parseMigrationBody([
                ...prefix,
                ...List<int>.filled(9, 0xFF),
                0x01,
                ...rest,
              ]),
          throwsA(isA<MigrationFormatException>()));
    });

    test('序列化时内容不合法抛 ArgumentError', () {
      MigrationPayload make({
        int userId = 1,
        Uint8List? privateKey,
        List<MigrationGroup> groups = const [],
      }) =>
          MigrationPayload(
            env: AppEnvironment.production,
            userId: userId,
            identityPrivateKey: privateKey ?? _key(1),
            groups: groups,
          );
      MigrationGroup g(int id, List<MigrationGroupKeyVersion> v) =>
          MigrationGroup(groupId: id, versions: v);
      final ok = MigrationGroupKeyVersion(version: 1, key: _key(2));
      final bad = <String, MigrationPayload>{
        'uid 为负': make(userId: -1),
        '私钥 31 字节': make(privateKey: Uint8List(31)),
        'gid 为负': make(groups: [
          g(-1, [ok])
        ]),
        '群重复': make(groups: [
          g(1, [ok]),
          g(1, [ok])
        ]),
        '无版本': make(groups: [g(1, const [])]),
        '版本重复': make(groups: [
          g(1, [ok, ok])
        ]),
        '版本号越界': make(groups: [
          g(1, [MigrationGroupKeyVersion(version: 65536, key: _key(2))])
        ]),
        '群密钥 33 字节': make(groups: [
          g(1, [MigrationGroupKeyVersion(version: 1, key: Uint8List(33))])
        ]),
      };
      bad.forEach((name, payload) {
        expect(() => serializeMigrationBody(payload), throwsArgumentError,
            reason: name);
      });

      // 下面几条钉住是哪条检查抛的（ArgumentError.name），去掉对应检查时它们会失败。
      // 直接调 serializeMigrationBody，不走 encodeMigration，免得先被二维码长度检查拦下。
      final sharedKey = _key(2);
      final named = <String, (MigrationPayload, String)>{
        '版本数 256': (
          make(groups: [
            g(1, [
              for (var v = 0; v < 256; v++)
                MigrationGroupKeyVersion(version: v, key: sharedKey),
            ])
          ]),
          'versions.length'
        ),
        '版本号为负': (
          make(groups: [
            g(1, [MigrationGroupKeyVersion(version: -1, key: sharedKey)])
          ]),
          'version'
        ),
        '版本号 65536': (
          make(groups: [
            g(1, [MigrationGroupKeyVersion(version: 65536, key: sharedKey)])
          ]),
          'version'
        ),
        '群数 65536': (
          make(groups: [
            for (var i = 0; i < 0x10000; i++)
              g(i, [MigrationGroupKeyVersion(version: 1, key: sharedKey)]),
          ]),
          'groups.length'
        ),
      };
      named.forEach((name, c) {
        expect(
            () => serializeMigrationBody(c.$1),
            throwsA(isA<ArgumentError>().having((e) => e.name, 'name', c.$2)),
            reason: name);
      });
      // 边界内的取值是合法的：255 个版本、版本号 0 和 65535。
      expect(
          serializeMigrationBody(make(groups: [
            g(1, [
              for (var v = 0; v < 255; v++)
                MigrationGroupKeyVersion(version: v, key: sharedKey),
            ]),
            g(2, [MigrationGroupKeyVersion(version: 65535, key: sharedKey)]),
          ])),
          isNotEmpty);
    });
  });

  group('encodeMigration / decodeMigration', () {
    test('往返：0 个群', () async {
      final payload = MigrationPayload(
        env: AppEnvironment.development,
        userId: 42,
        identityPrivateKey: _key(3),
        groups: const [],
      );
      final code = await encodeMigration(payload, _pin, params: _fast);
      _expectSamePayload(await decodeMigration(code, _pin), payload);
    });

    test('往返：多个群、多版本、大 groupId 和大 userId', () async {
      const maxInt = 0x7FFFFFFFFFFFFFFF;
      final payload = MigrationPayload(
        env: AppEnvironment.production,
        userId: maxInt,
        identityPrivateKey: _key(5),
        groups: [
          MigrationGroup(groupId: 0, versions: [
            MigrationGroupKeyVersion(version: 0, key: _key(11)),
          ]),
          MigrationGroup(groupId: 127, versions: [
            MigrationGroupKeyVersion(version: 3, key: _key(12)),
            MigrationGroupKeyVersion(version: 1, key: _key(13)),
          ]),
          MigrationGroup(groupId: 128, versions: [
            MigrationGroupKeyVersion(version: 65535, key: _key(14)),
          ]),
          MigrationGroup(groupId: 0x1FFFFFFFF, versions: [
            for (var v = 1; v <= 5; v++)
              MigrationGroupKeyVersion(version: v, key: _key(20 + v)),
          ]),
          MigrationGroup(groupId: maxInt, versions: [
            MigrationGroupKeyVersion(version: 2, key: _key(15)),
          ]),
        ],
      );
      final code = await encodeMigration(payload, _pin, params: _fast);
      _expectSamePayload(await decodeMigration(code, _pin), payload);
    });

    test('往返：正好 kMaxGroupsInQr 个群；长度估算与实际一致', () async {
      for (final count in [0, 1, 2, kMaxGroupsInQr]) {
        final payload = MigrationPayload(
          env: AppEnvironment.production,
          userId: 99,
          identityPrivateKey: _key(6),
          groups: [
            for (var i = 0; i < count; i++)
              MigrationGroup(groupId: 1000 + i * 131, versions: [
                for (var v = 0; v <= i % 2; v++)
                  MigrationGroupKeyVersion(version: v + 1, key: _key(i + v)),
              ]),
          ],
        );
        final code = await encodeMigration(payload, _pin, params: _tiny);
        expect(code.length, estimateEncodedLength(payload), reason: '$count 个群');
        _expectSamePayload(await decodeMigration(code, _pin), payload);
      }
    });

    test('明文头布局：magic、版本、参数大端、总长度', () async {
      const params =
          Argon2Params(memoryKiB: 0x0304, iterations: 2, parallelism: 1);
      final payload = _samplePayload();
      final code = await encodeMigration(payload, _pin, params: params);
      final bytes = base45Decode(code);
      expect(bytes.sublist(0, 9),
          [0x42, 0x54, 0x01, 0x00, 0x00, 0x03, 0x04, 0x02, 0x01]);
      expect(kMigrationHeaderLength, 37);
      expect(bytes.length, 37 + migrationBodyLength(payload) + 16);

      // buildMigrationHeader 的 salt、nonce 位置。
      final header = buildMigrationHeader(
        params: params,
        salt: List<int>.generate(16, (i) => 100 + i),
        nonce: List<int>.generate(12, (i) => 200 + i),
      );
      expect(header.sublist(9, 25), List<int>.generate(16, (i) => 100 + i));
      expect(header.sublist(25, 37), List<int>.generate(12, (i) => 200 + i));
    });

    test('每次出码的 salt 和 nonce 都不同', () async {
      final payload = _samplePayload();
      final a = base45Decode(await encodeMigration(payload, _pin, params: _tiny));
      final b = base45Decode(await encodeMigration(payload, _pin, params: _tiny));
      expect(a.sublist(9, 25), isNot(b.sublist(9, 25)));
      expect(a.sublist(25, 37), isNot(b.sublist(25, 37)));
    });

    test('密文里看不到私钥明文', () async {
      final payload = _samplePayload();
      final bytes =
          base45Decode(await encodeMigration(payload, _pin, params: _tiny));
      final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final keyHex = payload.identityPrivateKey
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      expect(hex.contains(keyHex), isFalse);
    });

    test('PIN 错被拒', () async {
      final code =
          await encodeMigration(_samplePayload(), _pin, params: _fast);
      for (final wrong in ['123457', '000000', '654321']) {
        await expectLater(decodeMigration(code, wrong),
            throwsA(isA<MigrationWrongPinOrCorrupt>()),
            reason: 'PIN=$wrong');
      }
      for (final malformed in ['12345', '']) {
        await expectLater(decodeMigration(code, malformed),
            throwsA(isA<MigrationInvalidPinFormat>()),
            reason: 'PIN=$malformed');
      }
    });

    test('篡改头部任一字节被拒', () async {
      final code =
          await encodeMigration(_samplePayload(), _pin, params: _tiny);
      for (var i = 0; i < kMigrationHeaderLength; i++) {
        // 迭代次数 1^0x02=3、并行度 1^0x03=2，仍在范围内，必须走到 GCM 被拒。
        final masks = i == 7
            ? [0x01, 0x02]
            : i == 8
                ? [0x01, 0x03]
                : [0x01];
        for (final mask in masks) {
          final bad = _mutate(code, (b) => b..[i] ^= mask);
          final Matcher expected;
          if (i < 2) {
            expected = isA<MigrationFormatException>();
          } else if (i == 2) {
            expected = isA<MigrationUnsupportedVersion>();
          } else if ((i == 7 || i == 8) && mask != 0x01) {
            expected = isA<MigrationWrongPinOrCorrupt>();
          } else if (i < 9) {
            expected = anyOf(isA<MigrationParamsOutOfRange>(),
                isA<MigrationWrongPinOrCorrupt>());
          } else {
            expected = isA<MigrationWrongPinOrCorrupt>();
          }
          await expectLater(decodeMigration(bad, _pin), throwsA(expected),
              reason: '头部第 $i 字节 ^ $mask');
        }
      }
    });

    test('头部未被认证时也必须拒绝（AAD 必须是整个头）', () async {
      final body = serializeMigrationBody(_samplePayload());
      // 基线：同样的手工拼法带上 AAD 能解开。
      final good = await _handBuilt(body: body);
      _expectSamePayload(await decodeMigration(good, _pin), _samplePayload());
      // 密钥、nonce、密文都正确，只是加密时没把头作为 AAD。
      final noAad = await _handBuilt(body: body, withAad: false);
      await expectLater(decodeMigration(noAad, _pin),
          throwsA(isA<MigrationWrongPinOrCorrupt>()));
    });

    test('篡改密文或 tag 的任一字节被拒', () async {
      final payload = MigrationPayload(
        env: AppEnvironment.production,
        userId: 7,
        identityPrivateKey: _key(1),
        groups: [
          MigrationGroup(groupId: 9, versions: [
            MigrationGroupKeyVersion(version: 1, key: _key(2)),
          ]),
        ],
      );
      final code = await encodeMigration(payload, _pin, params: _tiny);
      final length = base45Decode(code).length;
      for (var i = kMigrationHeaderLength; i < length; i++) {
        final bad = _mutate(code, (b) => b..[i] ^= 0x80);
        await expectLater(decodeMigration(bad, _pin),
            throwsA(isA<MigrationWrongPinOrCorrupt>()),
            reason: '第 $i 字节');
      }
    });

    test('整张码被截断被拒，太短时是格式错误而不是越界异常', () async {
      final code =
          await encodeMigration(_samplePayload(), _pin, params: _tiny);
      final length = base45Decode(code).length;
      const minLength = kMigrationHeaderLength + kMigrationTagLength;
      for (final keep in [length - 1, length - 16, length - 17, minLength]) {
        final bad = _mutate(code, (b) => b.sublist(0, keep));
        await expectLater(decodeMigration(bad, _pin),
            throwsA(isA<MigrationWrongPinOrCorrupt>()),
            reason: '保留 $keep 字节');
      }
      for (final keep in [minLength - 1, kMigrationHeaderLength, 9, 3, 2, 1, 0]) {
        final bad = _mutate(code, (b) => b.sublist(0, keep));
        await expectLater(decodeMigration(bad, _pin),
            throwsA(isA<MigrationFormatException>()),
            reason: '保留 $keep 字节');
      }
      // 直接截字符串。
      // 直接截字符串：不管落在 Base45 的哪个位置，都只能是迁移码异常。
      for (var cut = 1; cut <= 4; cut++) {
        await expectLater(
            decodeMigration(code.substring(0, code.length - cut), _pin),
            throwsA(isA<MigrationException>()),
            reason: '去掉末尾 $cut 个字符');
      }
    });

    test('整张码末尾多出字节被拒', () async {
      final code =
          await encodeMigration(_samplePayload(), _pin, params: _tiny);
      for (final tail in [
        [0x00],
        [0x00, 0x00],
      ]) {
        final bad = _mutate(code, (b) => [...b, ...tail]);
        await expectLater(decodeMigration(bad, _pin),
            throwsA(isA<MigrationWrongPinOrCorrupt>()));
      }
    });

    test('认证通过但明文体截断或带尾字节：格式错误', () async {
      final body = serializeMigrationBody(_samplePayload());
      await expectLater(
          decodeMigration(await _handBuilt(body: [...body, 0x00]), _pin),
          throwsA(isA<MigrationFormatException>()));
      await expectLater(
          decodeMigration(
              await _handBuilt(body: body.sublist(0, body.length - 1)), _pin),
          throwsA(isA<MigrationFormatException>()));
      await expectLater(
          decodeMigration(await _handBuilt(body: const <int>[]), _pin),
          throwsA(isA<MigrationFormatException>()));
    });

    test('未知版本被拒，并带上版本号', () async {
      final body = serializeMigrationBody(_samplePayload());
      for (final version in [0, 2, 255]) {
        // 除版本号外完全合法（AAD 也含这个版本号），只能靠版本检查拒绝。
        final code = await _handBuilt(body: body, version: version);
        await expectLater(
            decodeMigration(code, _pin),
            throwsA(isA<MigrationUnsupportedVersion>()
                .having((e) => e.version, 'version', version)),
            reason: 'version=$version');
      }
    });

    test('magic 不符被拒', () async {
      final code =
          await encodeMigration(_samplePayload(), _pin, params: _tiny);
      await expectLater(
          decodeMigration(_mutate(code, (b) => b..[0] = 0x58), _pin),
          throwsA(isA<MigrationFormatException>()));
      await expectLater(decodeMigration('HELLO WORLD', _pin),
          throwsA(isA<MigrationFormatException>()));
      await expectLater(decodeMigration('not base45', _pin),
          throwsA(isA<MigrationFormatException>()));
    });

    test('头部 Argon2 参数超出范围被拒（不去执行）', () async {
      final body = serializeMigrationBody(_samplePayload());
      const outOfRange = <String, Argon2Params>{
        '内存超上限': Argon2Params(
            memoryKiB: kArgon2MaxMemoryKiB + 1, iterations: 1, parallelism: 1),
        '内存 4GiB 量级': Argon2Params(
            memoryKiB: 0xFFFFFFFF, iterations: 1, parallelism: 1),
        '内存低于 8*p': Argon2Params(memoryKiB: 7, iterations: 1, parallelism: 1),
        '内存为 0': Argon2Params(memoryKiB: 0, iterations: 1, parallelism: 1),
        '迭代超上限': Argon2Params(
            memoryKiB: 8, iterations: kArgon2MaxIterations + 1, parallelism: 1),
        '迭代为 0': Argon2Params(memoryKiB: 8, iterations: 0, parallelism: 1),
        '并行度超上限': Argon2Params(
            memoryKiB: 128,
            iterations: 1,
            parallelism: kArgon2MaxParallelism + 1),
        '并行度为 0': Argon2Params(memoryKiB: 8, iterations: 1, parallelism: 0),
      };
      for (final entry in outOfRange.entries) {
        // 头里写超限参数，密钥用小参数派生（反正不该走到那一步）。
        final code = await _handBuilt(
          body: body,
          headerParams: entry.value,
          deriveParams: _tiny,
        );
        await expectLater(decodeMigration(code, _pin),
            throwsA(isA<MigrationParamsOutOfRange>()),
            reason: entry.key);
      }
    });

    test('头部参数正好在上限内时可以解开（迭代 6、并行度 2）', () async {
      const params = Argon2Params(
          memoryKiB: 64,
          iterations: kArgon2MaxIterations,
          parallelism: kArgon2MaxParallelism);
      final code = await _handBuilt(
          body: serializeMigrationBody(_samplePayload()), headerParams: params);
      _expectSamePayload(await decodeMigration(code, _pin), _samplePayload());
    });

    test('出码时的入参校验：PIN 格式、群数上限、参数范围', () async {
      final payload = _samplePayload();
      for (final badPin in [
        '12345',
        '1234567',
        '12345a',
        '',
        '12345/', // '/' 是 0x2F，比 '0' 小 1
        '12345:', // ':' 是 0x3A，比 '9' 大 1
        '123 456',
      ]) {
        await expectLater(encodeMigration(payload, badPin, params: _tiny),
            throwsArgumentError,
            reason: 'PIN=$badPin');
      }
      final tooMany = MigrationPayload(
        env: AppEnvironment.production,
        userId: 1,
        identityPrivateKey: _key(1),
        groups: [
          for (var i = 0; i <= kMaxGroupsInQr; i++)
            MigrationGroup(groupId: i, versions: [
              MigrationGroupKeyVersion(version: 1, key: _key(i)),
            ]),
        ],
      );
      await expectLater(encodeMigration(tooMany, _pin, params: _tiny),
          throwsArgumentError);
      await expectLater(
          encodeMigration(payload, _pin,
              params: const Argon2Params(
                  memoryKiB: kArgon2MaxMemoryKiB + 1,
                  iterations: 1,
                  parallelism: 1)),
          throwsArgumentError);
    });

    test('常量', () {
      expect(kMigrationPinLength, 6);
      expect(kMaxGroupsInQr, 40);
      expect(kDefaultArgon2Params.rangeError, isNull);
      expect(kDefaultArgon2Params.memoryKiB, 64 * 1024);
      expect(kDefaultArgon2Params.iterations, 3);
      expect(kDefaultArgon2Params.parallelism, 1);
      expect(kArgon2MaxMemoryKiB, 128 * 1024);
      expect(kArgon2MaxIterations, 6);
      expect(kArgon2MaxParallelism, 2);
      expect(kMaxQrAlphanumericChars, 4296);
    });
  });

  group('PIN 规范化', () {
    test('normalizeMigrationPin', () {
      const ok = <String, String>{
        '123456': '123456',
        '１２３４５６': '123456',
        '٠١٢٣٤٥': '012345',
        '۶۷۸۹۰۱': '678901',
        '12３４56': '123456',
        ' 123456 ': '123456',
        '\t123456\n': '123456',
        '123456\u3000': '123456',
      };
      ok.forEach((input, expected) {
        expect(normalizeMigrationPin(input), expected, reason: input);
      });
      for (final bad in [
        '',
        '12345',
        '1234567',
        '12345a',
        '123 456',
        '12345/',
        '12345:',
        '12345\uFF0F', // 全角 '/'，在全角数字前一位
        '12345\uFF1A', // 全角 ':'，在全角数字后一位
        '12345\u065F',
        '12345\u066A',
        '12345\u06EF',
        '12345\u06FA',
      ]) {
        expect(normalizeMigrationPin(bad), isNull, reason: bad);
      }
    });

    test('全角、阿拉伯数字、首尾空白都能解开；encode 端同样规范化', () async {
      final code =
          await encodeMigration(_samplePayload(), _pin, params: _tiny);
      for (final pin in [
        '１２３４５６',
        '١٢٣٤٥٦',
        '۱۲۳۴۵۶',
        '123456 ',
        ' 123456',
        '\t123456\n',
      ]) {
        _expectSamePayload(await decodeMigration(code, pin), _samplePayload());
      }
      final fullWidth =
          await encodeMigration(_samplePayload(), '１２３４５６', params: _tiny);
      _expectSamePayload(
          await decodeMigration(fullWidth, _pin), _samplePayload());
    });

    test('格式不对的 PIN 在派生之前被拒', () async {
      final body = serializeMigrationBody(_samplePayload());
      for (final bad in ['12345', '12a456', '123 456', '12345/', '1234567']) {
        // 这张码就是用这个坏 PIN 原样派生的密钥加密的：如果检查被去掉，
        // decodeMigration 会成功解开，而不是抛 MigrationInvalidPinFormat。
        final code = await _handBuilt(body: body, pin: bad);
        debugMigrationKeyDerivationCount = 0;
        await expectLater(decodeMigration(code, bad),
            throwsA(isA<MigrationInvalidPinFormat>()),
            reason: 'PIN=$bad');
        expect(debugMigrationKeyDerivationCount, 0, reason: 'PIN=$bad');
      }
      // 对照：格式正确的 PIN 会执行派生。
      final good = await _handBuilt(body: body);
      debugMigrationKeyDerivationCount = 0;
      await decodeMigration(good, _pin);
      expect(debugMigrationKeyDerivationCount, 1);
    });
  });

  group('二维码容量', () {
    MigrationGroupKeyVersion v(int version) =>
        MigrationGroupKeyVersion(version: version, key: _key(version));

    /// 40 个群各 1 个版本，前两个群 gid ≥128（varint 2 字节），第一个群再加
    /// [extraVersions] 个版本。extraVersions=39 时编码后正好 4296 个字符。
    MigrationPayload atLimit(int extraVersions) => MigrationPayload(
          env: AppEnvironment.production,
          userId: 1,
          identityPrivateKey: _key(1),
          groups: [
            for (var i = 0; i < kMaxGroupsInQr; i++)
              MigrationGroup(
                groupId: i < 2 ? 200 + i : i,
                versions: [
                  v(0),
                  if (i == 0)
                    for (var e = 1; e <= extraVersions; e++) v(e),
                ],
              ),
          ],
        );

    test('正好装满一张码时可以出码，多一个版本就拒绝', () async {
      final full = atLimit(39);
      expect(estimateEncodedLength(full), kMaxQrAlphanumericChars);
      expect(fitsInSingleQr(full), isTrue);
      final code = await encodeMigration(full, _pin, params: _tiny);
      expect(code.length, kMaxQrAlphanumericChars);
      _expectSamePayload(await decodeMigration(code, _pin), full);

      final over = atLimit(40);
      final overLength = estimateEncodedLength(over);
      expect(overLength, greaterThan(kMaxQrAlphanumericChars));
      expect(fitsInSingleQr(over), isFalse);
      await expectLater(
          encodeMigration(over, _pin, params: _tiny),
          throwsA(isA<ArgumentError>()
              .having((e) => e.invalidValue, 'invalidValue', overLength)));
    });

    test('群数不超限但每群多版本时超出容量', () async {
      // 40 个群各 2 个版本
      final twoEach = MigrationPayload(
        env: AppEnvironment.production,
        userId: 1,
        identityPrivateKey: _key(1),
        groups: [
          for (var i = 0; i < kMaxGroupsInQr; i++)
            MigrationGroup(groupId: i, versions: [v(1), v(2)]),
        ],
      );
      // 只有 1 个群，但带 255 个版本
      final oneHuge = MigrationPayload(
        env: AppEnvironment.production,
        userId: 1,
        identityPrivateKey: _key(1),
        groups: [
          MigrationGroup(
              groupId: 1, versions: [for (var i = 0; i < 255; i++) v(i)]),
        ],
      );
      for (final p in [twoEach, oneHuge]) {
        expect(p.groups.length, lessThanOrEqualTo(kMaxGroupsInQr));
        expect(fitsInSingleQr(p), isFalse);
        await expectLater(encodeMigration(p, _pin, params: _tiny),
            throwsA(isA<ArgumentError>().having((e) => e.invalidValue,
                'invalidValue', estimateEncodedLength(p))));
      }
      expect(fitsInSingleQr(_samplePayload()), isTrue);
    });

    test('群数超过上限时即使长度装得下也判为装不下', () {
      final tooMany = MigrationPayload(
        env: AppEnvironment.production,
        userId: 1,
        identityPrivateKey: _key(1),
        groups: [
          for (var i = 0; i <= kMaxGroupsInQr; i++)
            MigrationGroup(groupId: i, versions: [v(1)]),
        ],
      );
      expect(estimateEncodedLength(tooMany),
          lessThanOrEqualTo(kMaxQrAlphanumericChars));
      expect(fitsInSingleQr(tooMany), isFalse);
    });
  });

  group('Argon2id', () {
    test('默认参数走同步路径（不起 isolate，没有段超时）', () {
      final argon2 = migrationArgon2id(kDefaultArgon2Params);
      expect(argon2.maxIsolates, 0);
      expect(argon2.newState().isolateCount, 0);
      // 对照：同样参数不指定 maxIsolates 时，库会起 1 个 isolate。
      const libraryDefault = DartArgon2id(
        parallelism: 1,
        memory: 64 * 1024,
        iterations: 3,
        hashLength: 32,
      );
      expect(libraryDefault.newState().isolateCount, 1);
      // 上限参数同样不起 isolate。
      expect(
          migrationArgon2id(const Argon2Params(
                  memoryKiB: kArgon2MaxMemoryKiB,
                  iterations: kArgon2MaxIterations,
                  parallelism: kArgon2MaxParallelism))
              .newState()
              .isolateCount,
          0);
    });

    test('RFC 9106 5.3 Argon2id 测试向量', () async {
      // 向量取自 RFC 9106 第 5.3 节（与 cryptography 2.9.0 自带测试一致）。
      final argon2 = migrationArgon2id(
          const Argon2Params(memoryKiB: 32, iterations: 3, parallelism: 4));
      final key = await argon2.deriveKey(
        secretKey: SecretKey(List<int>.filled(32, 0x01)),
        nonce: List<int>.filled(16, 0x02),
        optionalSecret: List<int>.filled(8, 0x03),
        associatedData: List<int>.filled(12, 0x04),
      );
      expect(await key.extractBytes(), const [
        0x0d, 0x64, 0x0d, 0xf5, 0x8d, 0x78, 0x76, 0x6c, //
        0x08, 0xc0, 0x37, 0xa3, 0x4a, 0x8b, 0x53, 0xc9, //
        0xd0, 0x1e, 0xf0, 0x45, 0x2d, 0x75, 0xb6, 0x5e, //
        0xb5, 0x25, 0x20, 0xe9, 0x6b, 0x01, 0xe6, 0x59, //
      ]);
    });

    test('deriveMigrationKey 固定输入回归（期望值由当前实现自生成）', () async {
      final key = await deriveMigrationKey(
        pin: _pin,
        salt: List<int>.generate(16, (i) => 0xA0 + i),
        params: _fast,
      );
      expect(await key.extractBytes(), const [
        0x0f, 0x92, 0x08, 0x4a, 0xff, 0xb6, 0x0c, 0x4f, //
        0x7b, 0x91, 0x0d, 0x62, 0x64, 0xe8, 0xf0, 0xb1, //
        0x14, 0xfa, 0x68, 0x76, 0x3e, 0xf1, 0x36, 0x5a, //
        0xad, 0x8a, 0xde, 0xf2, 0xba, 0x09, 0x65, 0xa6, //
      ]);
    });

    test('派生内部异常包成 MigrationKeyDerivationFailed', () async {
      for (final params in const [
        Argon2Params(memoryKiB: 0, iterations: 1, parallelism: 1),
        Argon2Params(memoryKiB: 64, iterations: 0, parallelism: 1),
      ]) {
        await expectLater(
            deriveMigrationKey(pin: _pin, salt: Uint8List(16), params: params),
            throwsA(isA<MigrationKeyDerivationFailed>()),
            reason: '$params');
      }
    });
  });

  group('冻结样例（v1，默认参数 64 MiB / 3 / 1）', () {
    // 由当前实现用固定 salt、nonce、PIN 生成后写死。改坏派生映射、参数字节序、
    // 头部布局或 AAD 都会让下面两条失败。memoryKiB=65536=0x00010000，
    // 正好让头部第 3、4 字节不同（0x00、0x01）。
    const frozen =
        r'FH8V50V50300B90NJK.UKG.KZ8L9KLSVL2/L$9MCMOVXO50POBP/MP*UP:7QCL0GY5CW3N 5C1CUFNM.LNTKVLM PH$14YLRES4QVD3H6*+UJP0I$KVGM1X2S67/BO-I83:FI.U-*GY$8.RD6WM2YNMCJC+KH:38VN1JV+X508UW68E%N78D1ALH01GIED9Q/ZG1B9T IBWBPOK:CR V66N4NRU%BEUE4A3M+APK7BGJO0NQ47KMXAEZICEJVD672B-.8:06RGA$80YP9*1O.VVC2TPJ0C3U33NC59XE2F$SNX7XUQ$ABB$U*6UNCBTJ6TQ53IRZ572NHRYO%.D34IQ$GWBHHOQ5X0T4';
    final salt = List<int>.generate(16, (i) => 0xA0 + i);
    final nonce = List<int>.generate(12, (i) => 0xC0 + i);

    test('解得开，内容等于预期载荷', () async {
      expect(base45Decode(frozen).sublist(0, 9),
          [0x42, 0x54, 0x01, 0x00, 0x01, 0x00, 0x00, 0x03, 0x01]);
      _expectSamePayload(await decodeMigration(frozen, _pin), _samplePayload());
    });

    test('同样输入出码逐字符一致', () async {
      final code = await encodeMigrationWithNonce(_samplePayload(), _pin,
          salt: salt, nonce: nonce);
      expect(code, frozen);
    });
  });
}
