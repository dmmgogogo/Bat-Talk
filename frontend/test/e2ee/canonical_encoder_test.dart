// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:bat_talk/services/e2ee/canonical_encoder.dart';
import 'package:bat_talk/services/e2ee/e2ee_exceptions.dart';
import 'package:bat_talk/services/e2ee/e2ee_flags.dart';

import 'e2ee_test_helpers.dart';

void main() {
  String encode(void Function(CanonicalEncoder e) write) {
    final encoder = CanonicalEncoder();
    write(encoder);
    return hex(encoder.toBytes());
  }

  test('切换开关默认打开', () {
    expect(kSendV3, isTrue);
    expect(kSendEncryptedCall, isTrue);
  });

  test('整数大端，边界值', () {
    expect(encode((e) => e.uint32(0x01020304)), '01020304');
    expect(encode((e) => e.uint32(0xFFFFFFFF)), 'ffffffff');
    expect(encode((e) => e.uint64(0x0102030405060708)), '0102030405060708');
    expect(encode((e) => e.uint64(0x7FFFFFFFFFFFFFFF)), '7fffffffffffffff');
    expect(encode((e) => e.uint64(0)), '0000000000000000');
  });

  test('字符串和变长二进制先写 2 字节长度', () {
    expect(encode((e) => e.string('ab')), '00026162');
    expect(encode((e) => e.string('你')), '0003e4bda0');
    expect(encode((e) => e.string('')), '0000');
    expect(encode((e) => e.bytes(Uint8List(256))).substring(0, 6), '010000');
    expect(encode((e) => e.fixed(Uint8List.fromList([1, 2]), 2)), '0102');
  });

  test('越界、负数、长度不符、非法字符串都抛 E2eeInvalidInputException', () {
    final invalid = throwsType<E2eeInvalidInputException>();
    final e = CanonicalEncoder();
    expect(() => e.uint32(-1), invalid);
    expect(() => e.uint32(0x100000000), invalid);
    expect(() => e.uint64(-1), invalid);
    expect(() => e.bytes(Uint8List(0x10000)), invalid);
    expect(() => e.string('a' * 0x10000), invalid);
    expect(() => e.string(String.fromCharCode(0xD800)), invalid);
    expect(() => e.fixed(Uint8List(3), 4), invalid);
    expect(e.toBytes(), isEmpty, reason: '失败的写入不能留下半截内容');
  });
}
