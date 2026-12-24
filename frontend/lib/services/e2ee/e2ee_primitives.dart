// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 端到端加密各编解码共用的底层函数：HKDF、AES-GCM、严格的 Base64 / JSON 读取。
///
/// 仅供 e2ee 目录内使用。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'canonical_encoder.dart';
import 'e2ee_exceptions.dart';

const int kE2eeKeyLength = 32;
const int kE2eeIvLength = 12;
const int kE2eeTagLength = 16;

/// 公钥指纹：SHA-256 前 8 字节的小写十六进制，16 位。与后端 ComputeKeyFingerprint 一致。
String identityKeyFingerprint(Uint8List publicKey) {
  requireLength(publicKey, kE2eeKeyLength, '公钥');
  return hexLower(crypto.sha256.convert(publicKey).bytes.sublist(0, 8));
}

String hexLower(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// 系统安全随机。
Uint8List randomBytes(int length) {
  final source = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => source.nextInt(256)));
}

/// 固定的 iv，只给测试复现向量。同一把密钥重复使用 iv 会让 AES-GCM 完全失效，
/// 所以构造函数标了 [visibleForTesting]，正式代码里构造会被 analyze 报出来。
class FixedIv {
  final Uint8List bytes;

  @visibleForTesting
  const FixedIv(this.bytes);
}

void requireLength(Uint8List value, int length, String name) {
  if (value.length != length) {
    throw E2eeInvalidInputException('$name必须是 $length 字节');
  }
}

// ============= HKDF 和 AES-GCM =============

/// HKDF-SHA256，空 salt（和现有会话密钥的派生一致），输出 32 字节。
Future<SecretKey> _deriveKey(Uint8List inputKey, Uint8List info) {
  requireLength(inputKey, kE2eeKeyLength, '密钥');
  return Hkdf(hmac: Hmac.sha256(), outputLength: kE2eeKeyLength).deriveKey(
    secretKey: SecretKey(inputKey),
    nonce: const <int>[],
    info: info,
  );
}

/// 派生密钥，用新生成的随机 iv 加密。`ciphertext` 是「密文 + 16 字节标签」。
Future<({Uint8List iv, Uint8List ciphertext})> seal({
  required Uint8List inputKey,
  required Uint8List info,
  required Uint8List aad,
  required List<int> plaintext,
  FixedIv? fixedIv,
}) async {
  final iv = fixedIv?.bytes ?? randomBytes(kE2eeIvLength);
  requireLength(iv, kE2eeIvLength, 'iv ');
  final box = await AesGcm.with256bits(nonceLength: kE2eeIvLength).encrypt(
    plaintext,
    secretKey: await _deriveKey(inputKey, info),
    nonce: iv,
    aad: aad,
  );
  return (
    iv: iv,
    ciphertext: Uint8List.fromList([...box.cipherText, ...box.mac.bytes]),
  );
}

/// 派生密钥并解密「密文 + 16 字节标签」。认证失败抛 [E2eeAuthenticationException]。
Future<Uint8List> open({
  required Uint8List inputKey,
  required Uint8List info,
  required Uint8List aad,
  required Uint8List iv,
  required Uint8List ciphertext,
}) async {
  // 库不检查随机数长度，非 12 字节会走另一条计算分支，这里自己把关
  requireLength(iv, kE2eeIvLength, 'iv ');
  if (ciphertext.length < kE2eeTagLength) {
    throw const E2eeMalformedException('密文太短');
  }
  final tagStart = ciphertext.length - kE2eeTagLength;
  final key = await _deriveKey(inputKey, info);
  try {
    final clear = await AesGcm.with256bits(nonceLength: kE2eeIvLength).decrypt(
      SecretBox(
        Uint8List.sublistView(ciphertext, 0, tagStart),
        nonce: iv,
        mac: Mac(Uint8List.sublistView(ciphertext, tagStart)),
      ),
      secretKey: key,
      aad: aad,
    );
    return Uint8List.fromList(clear);
  } on SecretBoxAuthenticationError {
    throw const E2eeAuthenticationException();
  }
}

// ============= Base64 和 JSON =============

/// 只接受标准 Base64 的唯一写法。
///
/// Dart 的 base64Decode 还接受 URL 安全字母表和 `%3D`，同一份内容会有多种写法。
Uint8List strictBase64Decode(String text, String field) {
  final Uint8List bytes;
  try {
    bytes = base64Decode(text);
  } on FormatException {
    throw E2eeMalformedException('$field 不是合法的 Base64');
  }
  if (base64Encode(bytes) != text) {
    throw E2eeMalformedException('$field 不是标准 Base64');
  }
  return bytes;
}

String strictUtf8Decode(List<int> bytes, String field) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    throw E2eeMalformedException('$field 不是合法的 UTF-8');
  }
}

/// JSON 后 Base64。
String encodeEnvelope(Map<String, Object?> json) =>
    base64Encode(utf8.encode(jsonEncode(json)));

/// 解开外层，并检查 `v`。
StrictJson decodeEnvelope(String content, {required int version}) {
  final json = StrictJson.parse(
      strictUtf8Decode(strictBase64Decode(content, '外层'), '外层'), '外层');
  json.requireVersion(version);
  return json;
}

/// 按类型读取 JSON 字段。类型、长度、范围不符都抛 [E2eeMalformedException]。
class StrictJson {
  final Map<String, dynamic> _map;

  StrictJson._(this._map);

  factory StrictJson.parse(String text, String name) {
    final Object? value;
    try {
      value = jsonDecode(text);
    } on FormatException {
      throw E2eeMalformedException('$name不是合法的 JSON');
    }
    if (value is! Map<String, dynamic>) {
      throw E2eeMalformedException('$name不是 JSON 对象');
    }
    return StrictJson._(value);
  }

  void requireVersion(int expected) {
    final value = _map['v'];
    if (value == null) {
      throw const E2eeUnsupportedVersionException(null);
    }
    if (value is! int) {
      throw const E2eeMalformedException('v 不是整数');
    }
    if (value != expected) {
      throw E2eeUnsupportedVersionException(value);
    }
  }

  /// 非负整数。超过 64 位的数 jsonDecode 会给 double，在类型检查处拒绝。
  int integer(String field, {int? max}) {
    final value = _map[field];
    if (value is! int) throw E2eeMalformedException('$field 不是整数');
    if (value < 0 || (max != null && value > max)) {
      throw E2eeMalformedException('$field 越界');
    }
    return value;
  }

  int uint32(String field) => integer(field, max: kMaxUint32);

  int? uint32OrNull(String field) => _map[field] == null ? null : uint32(field);

  String string(String field) {
    final value = _map[field];
    if (value is! String) throw E2eeMalformedException('$field 不是字符串');
    return value;
  }

  String? stringOrNull(String field) =>
      _map[field] == null ? null : string(field);

  bool boolean(String field) {
    final value = _map[field];
    if (value is! bool) throw E2eeMalformedException('$field 不是布尔值');
    return value;
  }

  List<String> stringList(String field) {
    final value = _map[field];
    if (value is! List || value.any((e) => e is! String)) {
      throw E2eeMalformedException('$field 不是字符串数组');
    }
    return value.cast<String>();
  }

  Uint8List bytes(String field, {int? length}) {
    final value = strictBase64Decode(string(field), field);
    if (length != null && value.length != length) {
      throw E2eeMalformedException('$field 长度不对');
    }
    return value;
  }

  Uint8List iv() => bytes('iv', length: kE2eeIvLength);

  /// 「密文 + 标签」，至少 16 字节。
  Uint8List ciphertext(String field) {
    final value = bytes(field);
    if (value.length < kE2eeTagLength) {
      throw E2eeMalformedException('$field 太短');
    }
    return value;
  }
}
