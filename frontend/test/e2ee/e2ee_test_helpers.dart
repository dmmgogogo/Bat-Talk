import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

/// 由独立的 Python 实现（cryptography 库）按规格生成，不是 Dart 的输出。
final Map<String, dynamic> vectors =
    jsonDecode(File('test/e2ee/vectors.json').readAsStringSync())
        as Map<String, dynamic>;

Uint8List vectorBytes(String name) => base64Decode(vectors[name] as String);

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// 按顺序吐出给定字节的「随机数」。用完再取会抛错。
class FixedRandom implements Random {
  final List<int> _bytes;
  int _next = 0;
  FixedRandom(this._bytes);

  @override
  int nextInt(int max) => _bytes[_next++];

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}

/// 解开外层 JSON、改动后重新打包。
String editEnvelope(
    String content, void Function(Map<String, dynamic> json) edit) {
  final json =
      jsonDecode(utf8.decode(base64Decode(content))) as Map<String, dynamic>;
  edit(json);
  return base64Encode(utf8.encode(jsonEncode(json)));
}

/// 翻转 Base64 字段解码后第 [index] 个字节的一位，负数从末尾数。
void flipByte(Map<String, dynamic> json, String field, int index) {
  final bytes = base64Decode(json[field] as String);
  bytes[index < 0 ? bytes.length + index : index] ^= 1;
  json[field] = base64Encode(bytes);
}

/// 畸形外层。每一项都必须抛本模块的异常。
Map<String, String> malformedEnvelopes(String valid) {
  final json =
      jsonDecode(utf8.decode(base64Decode(valid))) as Map<String, dynamic>;
  String wrap(String text) => base64Encode(utf8.encode(text));
  return {
    '空串': '',
    '非 Base64': '***',
    'Base64 末尾换行': '$valid\n',
    '非 UTF-8': base64Encode([0xFF, 0xFE]),
    '非 JSON': wrap('{'),
    '根是数组': wrap('[]'),
    '根是 null': wrap('null'),
    '空对象': wrap('{}'),
    for (final field in json.keys) ...{
      '缺 $field': editEnvelope(valid, (j) => j.remove(field)),
      for (final bad in [null, true, 1.5, -1, 'x', '', <int>[], {}])
        '$field=$bad': editEnvelope(valid, (j) => j[field] = bad),
      '$field 超过 64 位': wrap(jsonEncode({...json, field: '@@'})
          .replaceFirst('"@@"', '99999999999999999999')),
    },
    for (final n in [0, 11, 13, 16])
      'iv $n 字节':
          editEnvelope(valid, (j) => j['iv'] = base64Encode(Uint8List(n))),
  };
}

Matcher throwsType<T>() => throwsA(isA<T>());
