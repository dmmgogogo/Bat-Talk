// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 安全码：60 位数字和 BTSN1 二维码（docs/e2ee-hardening-implementation.md 1.3）。
///
/// 每一方的 30 位数字：
/// ```
/// h = SHA-512("BT-SN-v1" | uid(8) | 公钥(32))
/// 重复 5200 次：h = SHA-512(h | 公钥)      // 不含上面那一次
/// 取 h 前 30 字节，每 5 字节按大端整数模 100000，补零到 5 位
/// ```
/// 循环里的 h 和公钥没有标字节数，按编码约定各自先写 2 字节长度。
/// 双方按 uid 从小到大拼接成 60 位。
///
/// 二维码内容：`BTSN1:` + 标准 Base64（带填充），解码后固定 80 字节：
/// ```
/// 小 uid(8 大端) | 小 uid 的公钥(32) | 大 uid(8 大端) | 大 uid 的公钥(32)
/// ```
/// 按 uid 排序，所以双方手机显示的二维码完全一样。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'canonical_encoder.dart';
import 'e2ee_exceptions.dart';
import 'e2ee_primitives.dart';

const int kSafetyNumberIterations = 5200;
const String kSafetyQrPrefix = 'BTSN1:';

const String _label = 'BT-SN-v1';
const int _qrLength = 2 * (8 + kE2eeKeyLength);

/// 参与安全码的一方：uid 和完整公钥。
class SafetyParty {
  final int userId;
  final Uint8List publicKey;

  SafetyParty({required this.userId, required Uint8List publicKey})
      : publicKey = Uint8List.fromList(publicKey) {
    if (userId < 0) throw const E2eeInvalidInputException('uid 不能为负');
    requireLength(publicKey, kE2eeKeyLength, '公钥');
  }
}

/// 扫码比较的结果。
enum SafetyQrResult {
  /// 双方 uid 和公钥全部一致，可以标为已验证。
  match,

  /// 二维码不是这两个人的，多半是扫错了联系人。
  differentUsers,

  /// 人对，但至少一把公钥不同。
  keyMismatch,
}

/// 60 位数字，不含空格。显示时用 [formatSafetyNumber]。
///
/// 要算一万多次 SHA-512，界面层应避免在每次重建时调用。
String computeSafetyNumber(SafetyParty a, SafetyParty b) {
  final (low, high) = _ordered(a, b);
  return _partyDigits(low) + _partyDigits(high);
}

/// 每 5 位一组，用空格分开，共 12 组。
String formatSafetyNumber(String digits) => [
      for (var i = 0; i < digits.length; i += 5)
        digits.substring(i, i + 5 > digits.length ? digits.length : i + 5),
    ].join(' ');

/// 生成二维码内容。
String encodeSafetyQr(SafetyParty a, SafetyParty b) {
  final (low, high) = _ordered(a, b);
  final encoder = CanonicalEncoder();
  for (final party in [low, high]) {
    encoder
      ..uint64(party.userId)
      ..fixed(party.publicKey, kE2eeKeyLength);
  }
  return kSafetyQrPrefix + base64Encode(encoder.toBytes());
}

/// 解析二维码，返回按 uid 从小到大的双方。内容不对抛 [E2eeMalformedException]。
(SafetyParty, SafetyParty) parseSafetyQr(String content) {
  if (!content.startsWith(kSafetyQrPrefix)) {
    throw const E2eeMalformedException('不是安全码二维码');
  }
  final data =
      strictBase64Decode(content.substring(kSafetyQrPrefix.length), '安全码');
  if (data.length != _qrLength) {
    throw const E2eeMalformedException('安全码长度不对');
  }
  final low = _readParty(data, 0);
  final high = _readParty(data, _qrLength ~/ 2);
  if (low.userId >= high.userId) {
    throw const E2eeMalformedException('安全码的 uid 顺序不对');
  }
  return (low, high);
}

/// 把扫到的内容和本机记录的双方比较。二维码畸形时抛 [E2eeMalformedException]。
SafetyQrResult compareSafetyQr(String scanned, SafetyParty a, SafetyParty b) {
  final (low, high) = _ordered(a, b);
  final (scannedLow, scannedHigh) = parseSafetyQr(scanned);
  if (scannedLow.userId != low.userId || scannedHigh.userId != high.userId) {
    return SafetyQrResult.differentUsers;
  }
  return _sameKey(scannedLow, low) && _sameKey(scannedHigh, high)
      ? SafetyQrResult.match
      : SafetyQrResult.keyMismatch;
}

bool _sameKey(SafetyParty a, SafetyParty b) =>
    hexLower(a.publicKey) == hexLower(b.publicKey);

(SafetyParty, SafetyParty) _ordered(SafetyParty a, SafetyParty b) {
  if (a.userId == b.userId) {
    throw const E2eeInvalidInputException('安全码的双方不能是同一个用户');
  }
  return a.userId < b.userId ? (a, b) : (b, a);
}

SafetyParty _readParty(Uint8List data, int offset) {
  final userId = ByteData.sublistView(data, offset, offset + 8).getInt64(0);
  if (userId < 0) throw const E2eeMalformedException('安全码的 uid 越界');
  return SafetyParty(
    userId: userId,
    publicKey: data.sublist(offset + 8, offset + 8 + kE2eeKeyLength),
  );
}

String _partyDigits(SafetyParty party) {
  final first = CanonicalEncoder()
    ..string(_label)
    ..uint64(party.userId)
    ..fixed(party.publicKey, kE2eeKeyLength);
  var hash = crypto.sha512.convert(first.toBytes()).bytes;
  for (var i = 0; i < kSafetyNumberIterations; i++) {
    final next = CanonicalEncoder()
      ..bytes(hash)
      ..bytes(party.publicKey);
    hash = crypto.sha512.convert(next.toBytes()).bytes;
  }
  final out = StringBuffer();
  for (var i = 0; i < 30; i += 5) {
    var value = 0;
    for (var j = 0; j < 5; j++) {
      value = (value << 8) | hash[i + j];
    }
    out.write((value % 100000).toString().padLeft(5, '0'));
  }
  return out.toString();
}
