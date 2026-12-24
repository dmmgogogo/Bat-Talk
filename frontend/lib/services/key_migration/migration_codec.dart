// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 换机密钥迁移：载荷编解码（纯函数，不碰 Hive、网络、界面）。
///
/// 格式 v1（docs/key-migration-implementation.md 第 3 节）：
///
/// 明文头（37 字节，整体作为 AES-256-GCM 的 AAD）：
///   magic "BT"(2) | version=1(1) | argon2 memoryKiB(4 大端) | iterations(1)
///   | parallelism(1) | salt(16) | nonce(12)
///
/// 密文体（AES-256-GCM 加密）：
///   env(1) | uid(8 大端) | 身份私钥(32) | 群数(2 大端)
///   | [ gid(无符号 varint) | 版本数(1) | [ version(2 大端) | key(32) ]… ]…
///
/// 末尾：GCM tag(16)。
///
/// 整体再做 Base45（RFC 9285），供二维码字母数字模式使用。
///
/// Argon2id 用纯 Dart 实现的同步路径（`maxIsolates: 0`）：cryptography 2.9.0
/// 默认会另起 isolate 算每一段，并且每段写死 10 秒超时，App 挂起超过 10 秒就抛
/// `StateError: Segment processing timeout`，超时后库还会释放仍在被 isolate
/// 使用的原生缓冲。同步路径不起 isolate、缓冲在 Dart 堆上，没有段超时。
/// 代价是派生期间占住当前 isolate，所以**调用方（界面层）负责把
/// [encodeMigration] / [decodeMigration] 放进 `Isolate.run` 里调用**，否则会卡界面。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../config/app_config.dart';

// ============= 常量 =============

/// PIN 位数（纯数字）。
const int kMigrationPinLength = 6;

/// 一张二维码最多带的群数（S0 真机实测后调整）。
const int kMaxGroupsInQr = 40;

/// 当前载荷格式版本。
const int kMigrationFormatVersion = 1;

/// 默认 Argon2id 参数（S0 真机实测后调整）。
const Argon2Params kDefaultArgon2Params = Argon2Params(
  memoryKiB: 64 * 1024,
  iterations: 3,
  parallelism: 1,
);

/// 解码时接受的头部参数上限（约为默认参数的 2 倍），防止恶意码让手机卡死或内存耗尽。
const int kArgon2MaxMemoryKiB = 128 * 1024;
const int kArgon2MaxIterations = 6;
const int kArgon2MaxParallelism = 2;

/// 一张二维码（版本 40、纠错等级 L、字母数字模式）最多能装的字符数。
const int kMaxQrAlphanumericChars = 4296;

const int kMigrationSaltLength = 16;
const int kMigrationNonceLength = 12;
const int kMigrationTagLength = 16;
const int kMigrationKeyLength = 32;

/// 明文头长度：2 + 1 + 4 + 1 + 1 + 16 + 12。
const int kMigrationHeaderLength = 37;

/// 环境在载荷里的取值。写死常量，不用枚举下标，枚举调整顺序不影响已发出的码。
const int kMigrationEnvProduction = 0;
const int kMigrationEnvDevelopment = 1;

const List<int> _magic = [0x42, 0x54]; // "BT"

/// 密文体固定部分：env(1) + uid(8) + 私钥(32) + 群数(2)。
const int _bodyFixedLength = 1 + 8 + kMigrationKeyLength + 2;

/// gid 的 varint 最多 9 字节（63 位，Dart int 的非负范围）。
const int _maxVarintBytes = 9;

// ============= 异常 =============

/// 迁移码相关异常的基类。
sealed class MigrationException implements Exception {
  final String message;
  const MigrationException(this.message);

  @override
  String toString() => '$runtimeType: $message';
}

/// 码的结构不对：非法 Base45、长度不够、magic 不符、密文体解析失败等。
class MigrationFormatException extends MigrationException {
  const MigrationFormatException(super.message);
}

/// 不认识的格式版本（多半是对方 App 更新）。
class MigrationUnsupportedVersion extends MigrationException {
  final int version;
  const MigrationUnsupportedVersion(this.version)
      : super('不支持的迁移码版本: $version');
}

/// 头部 Argon2 参数超出允许范围，直接拒绝，不去执行。
class MigrationParamsOutOfRange extends MigrationException {
  const MigrationParamsOutOfRange(super.message);
}

/// GCM 认证失败：PIN 错，或码被改动。两者无法区分。
class MigrationWrongPinOrCorrupt extends MigrationException {
  const MigrationWrongPinOrCorrupt() : super('PIN 错误或迁移码已损坏');
}

/// PIN 规范化后不是 [kMigrationPinLength] 位数字。在执行 Argon2 之前就拒绝。
class MigrationInvalidPinFormat extends MigrationException {
  const MigrationInvalidPinFormat()
      : super('PIN 必须是 $kMigrationPinLength 位数字');
}

/// Argon2id 派生本身失败（内存不足、库内部错误等），原异常放在 [message] 里。
class MigrationKeyDerivationFailed extends MigrationException {
  const MigrationKeyDerivationFailed(super.message);
}

// ============= 数据模型 =============

/// Argon2id 参数。[memoryKiB] 的单位是 KiB（1024 字节）。
class Argon2Params {
  final int memoryKiB;
  final int iterations;
  final int parallelism;

  const Argon2Params({
    required this.memoryKiB,
    required this.iterations,
    required this.parallelism,
  });

  /// 不在允许范围内时返回原因，否则返回 null。
  String? get rangeError {
    if (parallelism < 1 || parallelism > kArgon2MaxParallelism) {
      return 'parallelism=$parallelism 不在 1..$kArgon2MaxParallelism';
    }
    if (iterations < 1 || iterations > kArgon2MaxIterations) {
      return 'iterations=$iterations 不在 1..$kArgon2MaxIterations';
    }
    if (memoryKiB < 8 * parallelism || memoryKiB > kArgon2MaxMemoryKiB) {
      return 'memoryKiB=$memoryKiB 不在 ${8 * parallelism}..$kArgon2MaxMemoryKiB';
    }
    return null;
  }

  @override
  String toString() =>
      'Argon2Params(memoryKiB: $memoryKiB, iterations: $iterations, parallelism: $parallelism)';
}

/// 某个版本的群密钥。
class MigrationGroupKeyVersion {
  /// 群密钥版本号，0..65535。
  final int version;

  /// 32 字节群密钥。
  final Uint8List key;

  const MigrationGroupKeyVersion({required this.version, required this.key});
}

/// 一个群的全部密钥版本。
class MigrationGroup {
  final int groupId;
  final List<MigrationGroupKeyVersion> versions;

  const MigrationGroup({required this.groupId, required this.versions});
}

/// 要搬到新机的全部内容。公钥由私钥推导，不在载荷里。
class MigrationPayload {
  final AppEnvironment env;
  final int userId;

  /// X25519 身份私钥，32 字节。
  final Uint8List identityPrivateKey;

  final List<MigrationGroup> groups;

  const MigrationPayload({
    required this.env,
    required this.userId,
    required this.identityPrivateKey,
    required this.groups,
  });
}

// ============= 环境映射 =============

int migrationEnvToByte(AppEnvironment env) {
  switch (env) {
    case AppEnvironment.production:
      return kMigrationEnvProduction;
    case AppEnvironment.development:
      return kMigrationEnvDevelopment;
  }
}

AppEnvironment migrationEnvFromByte(int value) {
  switch (value) {
    case kMigrationEnvProduction:
      return AppEnvironment.production;
    case kMigrationEnvDevelopment:
      return AppEnvironment.development;
    default:
      throw MigrationFormatException('未知的环境取值: $value');
  }
}

// ============= Base45（RFC 9285） =============

const String _base45Alphabet = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ \$%*+-./:';

final List<int> _base45Reverse = () {
  final table = List<int>.filled(128, -1);
  for (var i = 0; i < _base45Alphabet.length; i++) {
    table[_base45Alphabet.codeUnitAt(i)] = i;
  }
  return table;
}();

/// [byteCount] 个字节做 Base45 后的字符数。
int base45EncodedLength(int byteCount) =>
    3 * (byteCount ~/ 2) + (byteCount.isOdd ? 2 : 0);

String base45Encode(List<int> bytes) {
  final out = StringBuffer();
  var i = 0;
  for (; i + 1 < bytes.length; i += 2) {
    var n = (bytes[i] << 8) | bytes[i + 1];
    out.write(_base45Alphabet[n % 45]);
    n ~/= 45;
    out.write(_base45Alphabet[n % 45]);
    out.write(_base45Alphabet[n ~/ 45]);
  }
  if (i < bytes.length) {
    final n = bytes[i];
    out.write(_base45Alphabet[n % 45]);
    out.write(_base45Alphabet[n ~/ 45]);
  }
  return out.toString();
}

/// 解码 Base45。非法字符、非法长度、数值越界都抛 [MigrationFormatException]。
Uint8List base45Decode(String text) {
  final len = text.length;
  if (len % 3 == 1) {
    throw const MigrationFormatException('Base45 长度不合法');
  }
  final out = Uint8List((len ~/ 3) * 2 + (len % 3 == 2 ? 1 : 0));
  var o = 0;
  for (var i = 0; i < len; i += 3) {
    final c = _base45Value(text, i);
    final d = _base45Value(text, i + 1);
    if (i + 2 < len) {
      final e = _base45Value(text, i + 2);
      final n = c + d * 45 + e * 2025;
      if (n > 0xFFFF) {
        throw const MigrationFormatException('Base45 数值越界');
      }
      out[o++] = n >> 8;
      out[o++] = n & 0xFF;
    } else {
      final n = c + d * 45;
      if (n > 0xFF) {
        throw const MigrationFormatException('Base45 数值越界');
      }
      out[o++] = n;
    }
  }
  return out;
}

int _base45Value(String text, int index) {
  final unit = text.codeUnitAt(index);
  final value = unit < 128 ? _base45Reverse[unit] : -1;
  if (value < 0) {
    throw MigrationFormatException('Base45 含非法字符（位置 $index）');
  }
  return value;
}

// ============= 明文头 =============

/// 组装 37 字节明文头。
Uint8List buildMigrationHeader({
  required Argon2Params params,
  required List<int> salt,
  required List<int> nonce,
  int version = kMigrationFormatVersion,
}) {
  if (salt.length != kMigrationSaltLength) {
    throw ArgumentError.value(salt.length, 'salt.length');
  }
  if (nonce.length != kMigrationNonceLength) {
    throw ArgumentError.value(nonce.length, 'nonce.length');
  }
  final header = Uint8List(kMigrationHeaderLength);
  header[0] = _magic[0];
  header[1] = _magic[1];
  header[2] = version & 0xFF;
  header[3] = (params.memoryKiB >> 24) & 0xFF;
  header[4] = (params.memoryKiB >> 16) & 0xFF;
  header[5] = (params.memoryKiB >> 8) & 0xFF;
  header[6] = params.memoryKiB & 0xFF;
  header[7] = params.iterations & 0xFF;
  header[8] = params.parallelism & 0xFF;
  header.setRange(9, 9 + kMigrationSaltLength, salt);
  header.setRange(9 + kMigrationSaltLength, kMigrationHeaderLength, nonce);
  return header;
}

// ============= 密文体（明文形态）的序列化 =============

/// 密文体明文的字节数。
int migrationBodyLength(MigrationPayload payload) {
  var n = _bodyFixedLength;
  for (final g in payload.groups) {
    n += _varintLength(g.groupId) +
        1 +
        g.versions.length * (2 + kMigrationKeyLength);
  }
  return n;
}

/// 整个迁移码做完 Base45 后的字符数（精确值），用于判断能否装进一张二维码。
int estimateEncodedLength(MigrationPayload payload) => base45EncodedLength(
    kMigrationHeaderLength + migrationBodyLength(payload) + kMigrationTagLength);

/// 把载荷序列化成密文体的明文字节。内容不合法抛 [ArgumentError]。
Uint8List serializeMigrationBody(MigrationPayload payload) {
  _validatePayload(payload);
  final out = BytesBuilder(copy: false);
  out.addByte(migrationEnvToByte(payload.env));
  final uid = Uint8List(8);
  ByteData.sublistView(uid)
    ..setUint32(0, payload.userId >> 32)
    ..setUint32(4, payload.userId & 0xFFFFFFFF);
  out.add(uid);
  out.add(Uint8List.fromList(payload.identityPrivateKey));
  out.addByte(payload.groups.length >> 8);
  out.addByte(payload.groups.length & 0xFF);
  for (final g in payload.groups) {
    var v = g.groupId;
    while (v >= 0x80) {
      out.addByte((v & 0x7F) | 0x80);
      v >>= 7;
    }
    out.addByte(v);
    out.addByte(g.versions.length);
    for (final kv in g.versions) {
      out.addByte(kv.version >> 8);
      out.addByte(kv.version & 0xFF);
      out.add(Uint8List.fromList(kv.key));
    }
  }
  return out.toBytes();
}

/// 解析密文体的明文字节。截断、多余尾字节、非法取值都抛 [MigrationFormatException]。
MigrationPayload parseMigrationBody(List<int> body) {
  final r = _Reader(body);
  final env = migrationEnvFromByte(r.byte());
  final hi = r.uint32();
  final lo = r.uint32();
  if (hi >= 0x80000000) {
    throw const MigrationFormatException('userId 越界');
  }
  final userId = (hi << 32) | lo;
  final privateKey = r.bytes(kMigrationKeyLength);
  final groupCount = r.uint16();
  final groups = <MigrationGroup>[];
  final seenGroups = <int>{};
  for (var i = 0; i < groupCount; i++) {
    final gid = r.varint();
    if (!seenGroups.add(gid)) {
      throw MigrationFormatException('群重复: $gid');
    }
    final versionCount = r.byte();
    if (versionCount == 0) {
      throw MigrationFormatException('群 $gid 没有任何密钥版本');
    }
    final versions = <MigrationGroupKeyVersion>[];
    final seenVersions = <int>{};
    for (var j = 0; j < versionCount; j++) {
      final version = r.uint16();
      if (!seenVersions.add(version)) {
        throw MigrationFormatException('群 $gid 的密钥版本重复: $version');
      }
      versions.add(MigrationGroupKeyVersion(
        version: version,
        key: r.bytes(kMigrationKeyLength),
      ));
    }
    groups.add(MigrationGroup(groupId: gid, versions: versions));
  }
  if (!r.atEnd) {
    throw const MigrationFormatException('载荷末尾有多余字节');
  }
  return MigrationPayload(
    env: env,
    userId: userId,
    identityPrivateKey: privateKey,
    groups: groups,
  );
}

void _validatePayload(MigrationPayload p) {
  if (p.userId < 0) {
    throw ArgumentError.value(p.userId, 'userId', '不能为负');
  }
  if (p.identityPrivateKey.length != kMigrationKeyLength) {
    throw ArgumentError.value(
        p.identityPrivateKey.length, 'identityPrivateKey.length', '必须是 32 字节');
  }
  if (p.groups.length > 0xFFFF) {
    throw ArgumentError.value(p.groups.length, 'groups.length', '超过 65535');
  }
  final seenGroups = <int>{};
  for (final g in p.groups) {
    if (g.groupId < 0) {
      throw ArgumentError.value(g.groupId, 'groupId', '不能为负');
    }
    if (!seenGroups.add(g.groupId)) {
      throw ArgumentError.value(g.groupId, 'groupId', '群重复');
    }
    if (g.versions.isEmpty || g.versions.length > 0xFF) {
      throw ArgumentError.value(
          g.versions.length, 'versions.length', '群 ${g.groupId} 的版本数必须在 1..255');
    }
    final seenVersions = <int>{};
    for (final kv in g.versions) {
      if (kv.version < 0 || kv.version > 0xFFFF) {
        throw ArgumentError.value(kv.version, 'version', '必须在 0..65535');
      }
      if (!seenVersions.add(kv.version)) {
        throw ArgumentError.value(kv.version, 'version', '群 ${g.groupId} 的版本重复');
      }
      if (kv.key.length != kMigrationKeyLength) {
        throw ArgumentError.value(kv.key.length, 'key.length', '必须是 32 字节');
      }
    }
  }
}

int _varintLength(int value) {
  var n = 1;
  var v = value;
  while (v >= 0x80) {
    n++;
    v >>= 7;
  }
  return n;
}

/// 带边界检查的顺序读取器。
class _Reader {
  final List<int> _data;
  int _pos = 0;

  _Reader(this._data);

  bool get atEnd => _pos == _data.length;

  void _need(int count) {
    if (_data.length - _pos < count) {
      throw const MigrationFormatException('载荷被截断');
    }
  }

  int byte() {
    _need(1);
    return _data[_pos++];
  }

  int uint16() {
    _need(2);
    final v = (_data[_pos] << 8) | _data[_pos + 1];
    _pos += 2;
    return v;
  }

  int uint32() {
    _need(4);
    final v = (_data[_pos] << 24) |
        (_data[_pos + 1] << 16) |
        (_data[_pos + 2] << 8) |
        _data[_pos + 3];
    _pos += 4;
    return v;
  }

  Uint8List bytes(int count) {
    _need(count);
    final v = Uint8List.fromList(_data.sublist(_pos, _pos + count));
    _pos += count;
    return v;
  }

  /// 无符号 LEB128，最多 9 字节，拒绝非最短编码。
  int varint() {
    var result = 0;
    for (var i = 0; i < _maxVarintBytes; i++) {
      final b = byte();
      result |= (b & 0x7F) << (7 * i);
      if (b & 0x80 == 0) {
        if (i > 0 && b == 0) {
          throw const MigrationFormatException('varint 不是最短编码');
        }
        return result;
      }
    }
    throw const MigrationFormatException('varint 过长');
  }
}

// ============= 加解密 =============

/// 测试用：[deriveMigrationKey] 实际执行派生的次数。
@visibleForTesting
int debugMigrationKeyDerivationCount = 0;

/// 构造迁移码用的 Argon2id。固定走同步路径（`maxIsolates: 0`），原因见文件头。
@visibleForTesting
DartArgon2id migrationArgon2id(Argon2Params params) => DartArgon2id(
      parallelism: params.parallelism,
      memory: params.memoryKiB,
      iterations: params.iterations,
      hashLength: kMigrationKeyLength,
      maxIsolates: 0,
    );

/// Argon2id(PIN 的 UTF-8, salt) → 32 字节密钥。
///
/// [params] 必须已通过范围检查，这里不再检查。
/// 派生过程中的任何异常都包成 [MigrationKeyDerivationFailed] 抛出。
Future<SecretKey> deriveMigrationKey({
  required String pin,
  required List<int> salt,
  required Argon2Params params,
}) async {
  debugMigrationKeyDerivationCount++;
  try {
    return await migrationArgon2id(params).deriveKey(
      secretKey: SecretKey(utf8.encode(pin)),
      nonce: salt,
    );
  } on MigrationException {
    rethrow;
  } catch (e, st) {
    Error.throwWithStackTrace(MigrationKeyDerivationFailed('$e'), st);
  }
}

/// 把用户输入的 PIN 规范化成 ASCII 数字串：去首尾空白，全角数字（U+FF10–FF19）、
/// 阿拉伯-印度数字（U+0660–0669）和扩展阿拉伯-印度数字（U+06F0–06F9）转成 0–9。
///
/// 规范化后不是恰好 [kMigrationPinLength] 位 ASCII 数字时返回 null。
String? normalizeMigrationPin(String pin) {
  final trimmed = pin.trim();
  final out = StringBuffer();
  for (final unit in trimmed.codeUnits) {
    final int digit;
    if (unit >= 0x30 && unit <= 0x39) {
      digit = unit - 0x30;
    } else if (unit >= 0xFF10 && unit <= 0xFF19) {
      digit = unit - 0xFF10;
    } else if (unit >= 0x0660 && unit <= 0x0669) {
      digit = unit - 0x0660;
    } else if (unit >= 0x06F0 && unit <= 0x06F9) {
      digit = unit - 0x06F0;
    } else {
      return null;
    }
    out.writeCharCode(0x30 + digit);
  }
  final normalized = out.toString();
  return normalized.length == kMigrationPinLength ? normalized : null;
}

/// 这份载荷编码后能否装进一张二维码（版本 40-L，字母数字模式）。选群时用。
///
/// 群数不超过 [kMaxGroupsInQr]，且编码后长度不超过 [kMaxQrAlphanumericChars]。
bool fitsInSingleQr(MigrationPayload payload) =>
    payload.groups.length <= kMaxGroupsInQr &&
    estimateEncodedLength(payload) <= kMaxQrAlphanumericChars;

/// 生成迁移码（Base45 字符串）。
///
/// [pin] 经 [normalizeMigrationPin] 规范化后必须是 [kMigrationPinLength] 位数字；
/// 群数不能超过 [kMaxGroupsInQr]，编码后长度不能超过 [kMaxQrAlphanumericChars]；
/// [params] 必须在解码端接受的范围内。不满足抛 [ArgumentError]。
/// 派生失败抛 [MigrationKeyDerivationFailed]。
///
/// Argon2id 很耗时且在当前 isolate 同步执行，界面层必须放到 `Isolate.run` 里调用。
Future<String> encodeMigration(
  MigrationPayload payload,
  String pin, {
  Argon2Params params = kDefaultArgon2Params,
}) {
  final random = Random.secure();
  return encodeMigrationWithNonce(
    payload,
    pin,
    params: params,
    salt: _randomBytes(random, kMigrationSaltLength),
    nonce: _randomBytes(random, kMigrationNonceLength),
  );
}

/// 指定 salt、nonce 出码，只给测试生成冻结样例用。正式代码用 [encodeMigration]。
@visibleForTesting
Future<String> encodeMigrationWithNonce(
  MigrationPayload payload,
  String pin, {
  Argon2Params params = kDefaultArgon2Params,
  required List<int> salt,
  required List<int> nonce,
}) async {
  final normalizedPin = normalizeMigrationPin(pin);
  if (normalizedPin == null) {
    throw ArgumentError('PIN 必须是 $kMigrationPinLength 位数字');
  }
  if (payload.groups.length > kMaxGroupsInQr) {
    throw ArgumentError.value(
        payload.groups.length, 'groups.length', '超过 $kMaxGroupsInQr 个群');
  }
  final rangeError = params.rangeError;
  if (rangeError != null) {
    throw ArgumentError('Argon2 参数不合法: $rangeError');
  }
  final body = serializeMigrationBody(payload);
  final SecretBox box;
  final Uint8List header;
  try {
    final encodedLength = base45EncodedLength(
        kMigrationHeaderLength + body.length + kMigrationTagLength);
    if (encodedLength > kMaxQrAlphanumericChars) {
      throw ArgumentError.value(encodedLength, 'encodedLength',
          '超过一张二维码的上限 $kMaxQrAlphanumericChars 个字符');
    }

    header = buildMigrationHeader(params: params, salt: salt, nonce: nonce);

    final key = await deriveMigrationKey(
        pin: normalizedPin, salt: salt, params: params);
    box = await AesGcm.with256bits(nonceLength: kMigrationNonceLength)
        .encrypt(body, secretKey: key, nonce: nonce, aad: header);
  } finally {
    // 明文体里有身份私钥和全部群密钥，用完清零
    body.fillRange(0, body.length, 0);
  }

  final out = BytesBuilder(copy: false)
    ..add(header)
    ..add(Uint8List.fromList(box.cipherText))
    ..add(Uint8List.fromList(box.mac.bytes));
  return base45Encode(out.toBytes());
}

/// 解开迁移码。
///
/// - PIN 规范化后不是 [kMigrationPinLength] 位数字：[MigrationInvalidPinFormat]（最先检查，不会去派生）
/// - 结构不对：[MigrationFormatException]
/// - 版本不认识：[MigrationUnsupportedVersion]
/// - 头部 Argon2 参数超范围：[MigrationParamsOutOfRange]（不会去执行）
/// - 派生失败：[MigrationKeyDerivationFailed]
/// - PIN 错或被改动：[MigrationWrongPinOrCorrupt]
///
/// [code] 原样传入，不要 trim（空格是 Base45 的合法字符）。
/// Argon2id 很耗时且在当前 isolate 同步执行，界面层必须放到 `Isolate.run` 里调用。
Future<MigrationPayload> decodeMigration(String code, String pin) async {
  final normalizedPin = normalizeMigrationPin(pin);
  if (normalizedPin == null) {
    throw const MigrationInvalidPinFormat();
  }
  final data = base45Decode(code);
  if (data.length < 3) {
    throw const MigrationFormatException('迁移码太短');
  }
  if (data[0] != _magic[0] || data[1] != _magic[1]) {
    throw const MigrationFormatException('不是迁移码');
  }
  if (data[2] != kMigrationFormatVersion) {
    throw MigrationUnsupportedVersion(data[2]);
  }
  if (data.length < kMigrationHeaderLength + kMigrationTagLength) {
    throw const MigrationFormatException('迁移码太短');
  }

  final params = Argon2Params(
    memoryKiB: (data[3] << 24) | (data[4] << 16) | (data[5] << 8) | data[6],
    iterations: data[7],
    parallelism: data[8],
  );
  final rangeError = params.rangeError;
  if (rangeError != null) {
    throw MigrationParamsOutOfRange(rangeError);
  }

  final header = Uint8List.sublistView(data, 0, kMigrationHeaderLength);
  final salt = Uint8List.sublistView(data, 9, 9 + kMigrationSaltLength);
  final nonce = Uint8List.sublistView(
      data, 9 + kMigrationSaltLength, kMigrationHeaderLength);
  final tagStart = data.length - kMigrationTagLength;
  final cipherText =
      Uint8List.sublistView(data, kMigrationHeaderLength, tagStart);
  final tag = Uint8List.sublistView(data, tagStart);

  final key =
      await deriveMigrationKey(pin: normalizedPin, salt: salt, params: params);
  final List<int> body;
  try {
    body = await AesGcm.with256bits(nonceLength: kMigrationNonceLength).decrypt(
      SecretBox(cipherText, nonce: nonce, mac: Mac(tag)),
      secretKey: key,
      aad: header,
    );
  } on SecretBoxAuthenticationError {
    throw const MigrationWrongPinOrCorrupt();
  }
  return parseMigrationBody(body);
}

Uint8List _randomBytes(Random random, int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = random.nextInt(256);
  }
  return out;
}
