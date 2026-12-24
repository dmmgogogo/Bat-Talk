// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/safety_number.dart';

import 'e2ee_test_helpers.dart';

void main() {
  final a =
      SafetyParty(userId: vectors['A'] as int, publicKey: vectorBytes('pubA'));
  final b =
      SafetyParty(userId: vectors['B'] as int, publicKey: vectorBytes('pubB'));
  final qr = vectors['safetyQr'] as String;

  SafetyParty changed(SafetyParty p) => SafetyParty(
      userId: p.userId, publicKey: Uint8List.fromList(p.publicKey)..[31] ^= 1);

  test('60 位数字与 Python 向量一致，双方结果相同', () {
    final digits = computeSafetyNumber(a, b);
    expect(digits, vectors['safetyNumber']);
    expect(digits, matches(RegExp(r'^\d{60}$')));
    expect(computeSafetyNumber(b, a), digits);
  });

  test('公钥或 uid 变化，对应那一方的 30 位变化', () {
    final digits = computeSafetyNumber(a, b);
    final other = computeSafetyNumber(a, changed(b));
    expect(other.substring(0, 30), digits.substring(0, 30));
    expect(other.substring(30), isNot(digits.substring(30)));
    final uid = computeSafetyNumber(
        SafetyParty(userId: a.userId + 1, publicKey: a.publicKey), b);
    expect(uid.substring(0, 30), isNot(digits.substring(0, 30)));
  });

  test('每 5 位一组', () {
    expect(formatSafetyNumber('0123456789'), '01234 56789');
    expect(formatSafetyNumber(computeSafetyNumber(a, b)).split(' '),
        hasLength(12));
  });

  test('二维码与 Python 向量一致，双方显示的相同，能解析回来', () {
    expect(encodeSafetyQr(a, b), qr);
    expect(encodeSafetyQr(b, a), qr);
    final (low, high) = parseSafetyQr(qr);
    expect(low.userId, a.userId);
    expect(low.publicKey, a.publicKey);
    expect(high.userId, b.userId);
    expect(high.publicKey, b.publicKey);
  });

  test('比较：全部一致才算 match', () {
    expect(compareSafetyQr(qr, a, b), SafetyQrResult.match);
    expect(compareSafetyQr(qr, b, a), SafetyQrResult.match);
    expect(compareSafetyQr(qr, changed(a), b), SafetyQrResult.keyMismatch);
    expect(compareSafetyQr(qr, a, changed(b)), SafetyQrResult.keyMismatch);
    final stranger = SafetyParty(userId: b.userId + 1, publicKey: b.publicKey);
    expect(compareSafetyQr(qr, a, stranger), SafetyQrResult.differentUsers);
    final low = SafetyParty(userId: 1, publicKey: a.publicKey);
    expect(compareSafetyQr(qr, low, b), SafetyQrResult.differentUsers);
  });

  test('畸形二维码', () {
    final data = base64Decode(qr.substring(6));
    String pack(List<int> bytes) => 'BTSN1:${base64Encode(bytes)}';
    final cases = {
      '空串': '',
      '前缀不对': qr.replaceFirst('BTSN1', 'BTSN2'),
      '前缀小写': qr.toLowerCase(),
      '没有内容': 'BTSN1:',
      '非 Base64': 'BTSN1:***',
      '末尾空格': '$qr ',
      '少一字节': pack(data.sublist(1)),
      '多一字节': pack([...data, 0]),
      '顺序反了': pack([...data.sublist(40), ...data.sublist(0, 40)]),
      'uid 相同': pack([...data.sublist(0, 40), ...data.sublist(0, 40)]),
      'uid 为负': pack([0x80, ...data.sublist(1)]),
      '大 uid 为负': pack([...data.sublist(0, 40), 0x80, ...data.sublist(41)]),
    };
    cases.forEach((name, bad) {
      expect(() => compareSafetyQr(bad, a, b),
          throwsType<E2eeMalformedException>(),
          reason: name);
    });
  });

  test('参数不合法', () {
    final invalid = throwsType<E2eeInvalidInputException>();
    expect(() => SafetyParty(userId: -1, publicKey: Uint8List(32)), invalid);
    expect(() => SafetyParty(userId: 1, publicKey: Uint8List(31)), invalid);
    expect(() => computeSafetyNumber(a, changed(a)), invalid);
    expect(() => encodeSafetyQr(a, a), invalid);
  });
}
