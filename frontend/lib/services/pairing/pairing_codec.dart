// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 扫码授权的编码、密钥派生、短码和载荷（docs/multi-device-implementation.md 6.2 到 6.4）。
///
/// 只有纯函数，不联网、不读写本机存储。编码约定同其他端到端加密格式：标签和指纹
/// 带 2 字节长度；`uid` 8 字节大端；公钥、随机数、散列值等定长内容直接拼接。
/// 测试向量由 tool/e2ee/gen_pairing_vectors.py 独立生成。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import '../e2ee/canonical_encoder.dart';
import '../e2ee/e2ee_exceptions.dart';
import '../e2ee/e2ee_primitives.dart';
import '../key_migration/migration_codec.dart';

const String kPairingQrPrefix = 'BTPAIR1:';
const int kPairingCodeLength = 6;
const int kPairingNonceLength = 16;

/// 密文（含 iv 和标签）的上限，与后端一致。
const int kPairingMaxCiphertext = 1 << 20;

const int _version = 1;
const int _pairingIdLength = 16;
const int _qrLength = 1 + 8 + _pairingIdLength + 32 + 32;

// ============= 二维码 =============

class PairingQr {
  final int userId;

  /// 服务器给的十六进制串，32 位小写。
  final String pairingId;
  final Uint8List ephemeralPublicKey;

  /// 随机秘密 `S`，只通过二维码传递，不经过服务器。
  final Uint8List secret;

  const PairingQr({
    required this.userId,
    required this.pairingId,
    required this.ephemeralPublicKey,
    required this.secret,
  });

  String encode() {
    final body = CanonicalEncoder()
      ..fixed(Uint8List.fromList(const [_version]), 1)
      ..uint64(userId)
      ..fixed(_pairingIdBytes(pairingId), _pairingIdLength)
      ..fixed(ephemeralPublicKey, 32)
      ..fixed(secret, 32);
    final bytes = body.toBytes();
    try {
      return '$kPairingQrPrefix${base45Encode(bytes)}';
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  /// 前缀、版本、长度任一不对都抛 [E2eeException]。不要先去掉首尾空白：
  /// 空格是 Base45 的合法字符。
  factory PairingQr.decode(String text) {
    if (!text.startsWith(kPairingQrPrefix) ||
        text.length !=
            kPairingQrPrefix.length + base45EncodedLength(_qrLength)) {
      throw const E2eeMalformedException('不是授权二维码');
    }
    final Uint8List bytes;
    try {
      bytes = base45Decode(text.substring(kPairingQrPrefix.length));
    } on MigrationFormatException {
      throw const E2eeMalformedException('授权二维码不是合法的 Base45');
    }
    try {
      if (bytes[0] != _version) throw E2eeUnsupportedVersionException(bytes[0]);
      final userId = ByteData.sublistView(bytes).getInt64(1);
      if (userId <= 0) {
        throw const E2eeMalformedException('授权二维码的账号不合法');
      }
      return PairingQr(
        userId: userId,
        pairingId: hexLower(bytes.sublist(9, 25)),
        ephemeralPublicKey: bytes.sublist(25, 57),
        secret: bytes.sublist(57, 89), // 是副本
      );
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }
}

bool isValidPairingId(Object? id) =>
    id is String && RegExp(r'^[0-9a-f]{32}$').hasMatch(id);

Uint8List _pairingIdBytes(String id) {
  if (!isValidPairingId(id)) {
    throw const E2eeInvalidInputException('会话号格式不对');
  }
  return Uint8List.fromList([
    for (var i = 0; i < id.length; i += 2)
      int.parse(id.substring(i, i + 2), radix: 16),
  ]);
}

// ============= 密钥 =============

/// 握手记录 `T`。两端各自用自己知道的值算，不接受对方给的。
Uint8List pairingTranscript({
  required int userId,
  required String pairingId,
  required Uint8List newDevicePublicKey,
  required Uint8List oldDevicePublicKey,
  required String identityFingerprint,
}) =>
    (CanonicalEncoder()
          ..string('BT-PAIR-v1')
          ..uint64(userId)
          ..fixed(_pairingIdBytes(pairingId), _pairingIdLength)
          ..fixed(newDevicePublicKey, 32)
          ..fixed(oldDevicePublicKey, 32)
          ..string(identityFingerprint))
        .toBytes();

/// 由 32 字节私钥算公钥。
Future<Uint8List> x25519PublicKey(Uint8List privateKey) async {
  final pair = await X25519().newKeyPairFromSeed(privateKey);
  return Uint8List.fromList((await pair.extractPublicKey()).bytes);
}

/// 一次配对的密钥。用完调用 [wipe]。
class PairingKeys {
  final Uint8List transcript;
  final Uint8List encryptionKey;
  final Uint8List macKey;

  PairingKeys._(this.transcript, this.encryptionKey, this.macKey);

  /// 共享密钥全零（对方给的是低阶点）时抛 [E2eeMalformedException]。
  static Future<PairingKeys> derive({
    required Uint8List privateKey,
    required Uint8List remotePublicKey,
    required Uint8List secret,
    required Uint8List transcript,
  }) async {
    requireLength(privateKey, 32, '临时私钥');
    requireLength(remotePublicKey, 32, '临时公钥');
    requireLength(secret, 32, '随机秘密');
    final x25519 = X25519();
    final shared = await x25519.sharedSecretKey(
      keyPair: await x25519.newKeyPairFromSeed(privateKey),
      remotePublicKey:
          SimplePublicKey(remotePublicKey, type: KeyPairType.x25519),
    );
    final dh = Uint8List.fromList(await shared.extractBytes());
    shared.destroy();
    final input = Uint8List.fromList([...dh, ...secret]);
    final isZero = dh.every((b) => b == 0);
    dh.fillRange(0, dh.length, 0);
    try {
      if (isZero) throw const E2eeMalformedException('X25519 结果全零');
      final derived =
          await Hkdf(hmac: Hmac.sha256(), outputLength: 64).deriveKey(
        secretKey: SecretKey(input),
        nonce: const <int>[],
        info: transcript,
      );
      final bytes = Uint8List.fromList(await derived.extractBytes());
      derived.destroy();
      final keys = PairingKeys._(
          transcript, bytes.sublist(0, 32), bytes.sublist(32, 64));
      bytes.fillRange(0, bytes.length, 0);
      return keys;
    } finally {
      input.fillRange(0, input.length, 0);
    }
  }

  static final _aes = AesGcm.with256bits(nonceLength: kE2eeIvLength);

  /// 返回 `iv | 密文 | 标签`。
  Future<Uint8List> seal(List<int> plaintext) async {
    final iv = randomBytes(kE2eeIvLength);
    final box = await _aes.encrypt(plaintext,
        secretKey: SecretKey(encryptionKey), nonce: iv, aad: transcript);
    return Uint8List.fromList([...iv, ...box.cipherText, ...box.mac.bytes]);
  }

  /// 认证失败抛 [E2eeAuthenticationException]。
  Future<Uint8List> open(Uint8List ciphertext) async {
    if (ciphertext.length <= kE2eeIvLength + kE2eeTagLength ||
        ciphertext.length > kPairingMaxCiphertext) {
      throw const E2eeMalformedException('密文长度不对');
    }
    final tagStart = ciphertext.length - kE2eeTagLength;
    try {
      return Uint8List.fromList(await _aes.decrypt(
        SecretBox(
          Uint8List.sublistView(ciphertext, kE2eeIvLength, tagStart),
          nonce: Uint8List.sublistView(ciphertext, 0, kE2eeIvLength),
          mac: Mac(Uint8List.sublistView(ciphertext, tagStart)),
        ),
        secretKey: SecretKey(encryptionKey),
        aad: transcript,
      ));
    } on SecretBoxAuthenticationError {
      throw const E2eeAuthenticationException();
    }
  }

  /// 6 位短码。[ciphertext] 是含 iv 的原始字节，不是 Base64 文本。
  String shortCode(Uint8List ciphertext, Uint8List nonce) {
    requireLength(nonce, kPairingNonceLength, 'nonce ');
    final message = CanonicalEncoder()
      ..string('BT-PAIR-SAS')
      ..fixed(
          Uint8List.fromList(crypto.sha256.convert(ciphertext).bytes), 32)
      ..fixed(nonce, kPairingNonceLength);
    final mac = _hmac(message.toBytes());
    final number = ByteData.sublistView(mac).getUint32(0) % 1000000;
    return '$number'.padLeft(kPairingCodeLength, '0');
  }

  /// 新设备写入完成后交给旧设备核对的确认值。
  Uint8List confirmation() => _hmac(Uint8List.fromList([
        ...(CanonicalEncoder()..string('BT-PAIR-DONE')).toBytes(),
        ...transcript,
      ]));

  Uint8List _hmac(Uint8List message) => Uint8List.fromList(
      crypto.Hmac(crypto.sha256, macKey).convert(message).bytes);

  void wipe() {
    encryptionKey.fillRange(0, encryptionKey.length, 0);
    macKey.fillRange(0, macKey.length, 0);
  }
}

/// 常数时间比较，长度不同直接返回 false。
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

// ============= 载荷 =============

/// 解密后的明文。用完调用 [wipe]。
class PairingPayload {
  final int userId;
  final Uint8List privateKey;
  final Uint8List publicKey;
  final List<MigrationGroup> groups;

  /// `identity_records`、`owned_groups`、`ikr_version`、`ikr_hash`，由 IdentityRecordsExport 解析。
  final Map<String, dynamic> records;

  const PairingPayload({
    required this.userId,
    required this.privateKey,
    required this.publicKey,
    required this.groups,
    required this.records,
  });

  static const _recordFields = [
    'identity_records',
    'owned_groups',
    'ikr_version',
    'ikr_hash',
  ];

  String get fingerprint => identityKeyFingerprint(publicKey);

  /// 含私钥，用完由调用方清零。
  Uint8List encode() => utf8.encode(jsonEncode({
        'v': _version,
        'uid': userId,
        'identity': {
          'priv': base64Encode(privateKey),
          'pub': base64Encode(publicKey),
        },
        'group_keys': [
          for (final group in groups)
            for (final version in group.versions)
              {
                'gid': group.groupId,
                'kv': version.version,
                'key': base64Encode(version.key),
              },
        ],
        for (final field in _recordFields) field: records[field],
      }));

  /// 格式不对抛 [E2eeException]，异常信息里不带内容。
  /// 只看格式，账号和密钥是否相符由 [isConsistent] 判断。
  factory PairingPayload.decode(Uint8List plaintext) {
    final text = strictUtf8Decode(plaintext, '载荷');
    final json = StrictJson.parse(text, '载荷')..requireVersion(_version);
    final raw = jsonDecode(text) as Map<String, dynamic>;
    final identity = StrictJson.parse(jsonEncode(raw['identity']), 'identity');
    final entries = raw['group_keys'];
    if (entries is! List) {
      throw const E2eeMalformedException('group_keys 不是数组');
    }
    final groups = <int, Map<int, Uint8List>>{};
    for (final entry in entries) {
      final item = StrictJson.parse(jsonEncode(entry), '群密钥');
      final groupId = item.integer('gid');
      final version = item.uint32('kv');
      final key = item.bytes('key', length: 32);
      if (groupId == 0) throw const E2eeMalformedException('gid 越界');
      final versions = groups.putIfAbsent(groupId, () => {});
      if (versions.containsKey(version)) {
        throw const E2eeMalformedException('群密钥版本重复');
      }
      versions[version] = key;
    }
    return PairingPayload(
      userId: json.integer('uid'),
      privateKey: identity.bytes('priv', length: 32),
      publicKey: identity.bytes('pub', length: 32),
      groups: [
        for (final MapEntry(key: id, value: versions) in groups.entries)
          MigrationGroup(groupId: id, versions: [
            for (final MapEntry(key: version, value: key) in versions.entries)
              MigrationGroupKeyVersion(version: version, key: key),
          ]),
      ],
      records: {for (final field in _recordFields) field: raw[field]},
    );
  }

  /// 是 [expectedUserId] 的载荷，且私钥算出的公钥就是载荷里的公钥。
  Future<bool> isConsistent(int expectedUserId) async =>
      userId == expectedUserId &&
      constantTimeEquals(await x25519PublicKey(privateKey), publicKey);

  void wipe() {
    privateKey.fillRange(0, privateKey.length, 0);
    for (final group in groups) {
      for (final version in group.versions) {
        version.key.fillRange(0, version.key.length, 0);
      }
    }
  }
}

// ============= 显示 =============

final RegExp _unsafeCharacters = RegExp(
    r'[\u0000-\u001f\u007f-\u009f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]');

/// 对方自报的设备名：去掉控制字符、改变文字方向的和不可见的字符，最多 40 个字符，
/// 免得冒充界面上的其他文字。
String cleanDeviceName(Object? name) {
  if (name is! String) return '';
  final runes = name.replaceAll(_unsafeCharacters, '').trim().runes;
  return String.fromCharCodes(runes.take(min(runes.length, 40))).trim();
}

/// 设备类型的显示名称，认不出的返回空串。
String deviceTypeLabel(Object? type) => switch (type) {
      'ios' => 'iOS',
      'android' => 'Android',
      'macos' => 'macOS',
      'windows' => 'Windows',
      _ => '',
    };
