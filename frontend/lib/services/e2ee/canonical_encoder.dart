// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 规范编码器（docs/e2ee-hardening-implementation.md 1.4「编码约定」）。
///
/// - 整数大端；
/// - 字符串（包括标签）先写 2 字节长度，再写 UTF-8；
/// - 规格里没有标字节数的二进制，同样先写 2 字节长度；
/// - 规格里标了字节数的二进制直接写，长度必须正好相等。
///
/// 任何越界都抛 [E2eeInvalidInputException]，不截断。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'e2ee_exceptions.dart';

/// 4 字节无符号整数的最大值。
const int kMaxUint32 = 0xFFFFFFFF;

const int _maxLength = 0xFFFF;

class CanonicalEncoder {
  final BytesBuilder _out = BytesBuilder();

  /// 4 字节大端，0..2^32-1。
  void uint32(int value) {
    if (value < 0 || value > kMaxUint32) {
      throw const E2eeInvalidInputException('整数超出 4 字节范围');
    }
    _out.add((ByteData(4)..setUint32(0, value)).buffer.asUint8List());
  }

  /// 8 字节大端，0..2^63-1（Dart int 的非负范围）。
  void uint64(int value) {
    if (value < 0) {
      throw const E2eeInvalidInputException('整数不能为负');
    }
    _out.add((ByteData(8)..setInt64(0, value)).buffer.asUint8List());
  }

  /// 2 字节长度加 UTF-8。
  void string(String value) {
    final encoded = utf8.encode(value);
    // 孤立代理项会被 utf8.encode 换成 U+FFFD，两个不同的串会得到同样的编码
    if (utf8.decode(encoded) != value) {
      throw const E2eeInvalidInputException('字符串含非法的 UTF-16 编码');
    }
    bytes(encoded);
  }

  /// 2 字节长度加内容。
  void bytes(List<int> value) {
    if (value.length > _maxLength) {
      throw const E2eeInvalidInputException('内容超出 2 字节长度的范围');
    }
    _out.add([value.length >> 8, value.length & 0xFF]);
    _out.add(value);
  }

  /// 定长二进制，不写长度。
  void fixed(Uint8List value, int length) {
    if (value.length != length) {
      throw E2eeInvalidInputException('定长内容必须是 $length 字节');
    }
    _out.add(value);
  }

  Uint8List toBytes() => _out.toBytes();
}
