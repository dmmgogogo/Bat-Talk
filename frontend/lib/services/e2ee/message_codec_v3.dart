// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 消息格式 v3：私聊、群聊、群密钥包裹（docs/e2ee-hardening-implementation.md 1.4）。
///
/// 纯函数，不碰 Hive、网络、界面。
///
/// 编码：
/// - 外层是 JSON 后标准 Base64；`ciphertext` 是「AES-256-GCM 密文 + 16 字节标签」
///   的标准 Base64，`iv` 12 字节，`mid` 16 字节。
/// - `sid`、`rid`、`gid`、`t`、`kv` 在 JSON 里是整数；进附加认证数据时 id 用
///   8 字节、`t` 和 `kv` 用 4 字节大端。`t` 是消息类型的数值（1 文本、2 图片……）。
/// - 指纹是 16 位小写十六进制，按带 2 字节长度的字符串进附加认证数据。
/// - HKDF-SHA256 用空 salt，info 和附加认证数据的布局见各 `…Info`、`…Aad` 函数。
/// - 外层 JSON 的多余字段忽略，它们没有经过认证，不能使用。
///
/// 解密分两步：先 parse 得到信封（调用方据此选会话密钥或群密钥），再传入密钥和
/// 期望值解密。**信封里的字段在解密成功之前都不可信**，只能用来选密钥；去重用的
/// `mid` 从解密结果 [DecryptedMessageV3] 里取，不要从信封取。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'canonical_encoder.dart';
import 'e2ee_exceptions.dart';
import 'e2ee_primitives.dart';

const int kMessageFormatV3 = 3;
const int kMessageIdLength = 16;

const String _privateLabel = 'BT-MSG-v3';
const String _groupLabel = 'BT-GRP-v3';
const String _groupKeyLabel = 'BT-GKW-v3';

final RegExp _fingerprintPattern = RegExp(r'^[0-9a-f]{16}$');

/// 生成消息的 `mid`。发送方先登记它，再拿去加密。
Uint8List newMessageId() => randomBytes(kMessageIdLength);

/// 解密并认证成功的消息。只有解密函数能产生它。
class DecryptedMessageV3 {
  final Uint8List mid;
  final String plaintext;

  const DecryptedMessageV3._({required this.mid, required this.plaintext});
}

// ============= 私聊 =============

/// 解析后、尚未认证的私聊信封。
class PrivateEnvelopeV3 {
  final int senderId;
  final int recipientId;
  final int messageType;
  final Uint8List mid;
  final String senderFingerprint;
  final String recipientFingerprint;
  final Uint8List iv;

  /// 密文 + 16 字节标签。
  final Uint8List ciphertext;

  const PrivateEnvelopeV3._({
    required this.senderId,
    required this.recipientId,
    required this.messageType,
    required this.mid,
    required this.senderFingerprint,
    required this.recipientFingerprint,
    required this.iv,
    required this.ciphertext,
  });
}

/// 加密私聊消息，返回外层 Base64。[mid] 用 [newMessageId] 生成，每条消息一个。
Future<String> encryptPrivateV3({
  required String plaintext,
  required Uint8List sessionKey,
  required int senderId,
  required int recipientId,
  required int messageType,
  required Uint8List mid,
  required String senderFingerprint,
  required String recipientFingerprint,
  FixedIv? fixedIv,
}) async {
  if (!_fingerprintPattern.hasMatch(senderFingerprint) ||
      !_fingerprintPattern.hasMatch(recipientFingerprint)) {
    throw const E2eeInvalidInputException('指纹必须是 16 位小写十六进制');
  }
  final sealed = await seal(
    inputKey: sessionKey,
    info: privateV3Info(senderId: senderId, recipientId: recipientId),
    aad: privateV3Aad(
      senderId: senderId,
      recipientId: recipientId,
      messageType: messageType,
      mid: mid,
      senderFingerprint: senderFingerprint,
      recipientFingerprint: recipientFingerprint,
    ),
    fixedIv: fixedIv,
    plaintext: utf8.encode(plaintext),
  );
  return encodeEnvelope({
    'v': kMessageFormatV3,
    'iv': base64Encode(sealed.iv),
    'ciphertext': base64Encode(sealed.ciphertext),
    'sfp': senderFingerprint,
    'rfp': recipientFingerprint,
    'sid': senderId,
    'rid': recipientId,
    't': messageType,
    'mid': base64Encode(mid),
  });
}

/// 解析私聊信封。版本不是 3 抛 [E2eeUnsupportedVersionException]。
PrivateEnvelopeV3 parsePrivateV3(String content) {
  final json = decodeEnvelope(content, version: kMessageFormatV3);
  return PrivateEnvelopeV3._(
    senderId: json.integer('sid'),
    recipientId: json.integer('rid'),
    messageType: json.uint32('t'),
    mid: json.bytes('mid', length: kMessageIdLength),
    senderFingerprint: _readFingerprint(json, 'sfp'),
    recipientFingerprint: _readFingerprint(json, 'rfp'),
    iv: json.iv(),
    ciphertext: json.ciphertext('ciphertext'),
  );
}

/// 解密私聊消息。
///
/// - [expectedSenderId]：服务器标明的发送者
/// - [myUserId]、[peerUserId]：会话双方
/// - [expectedMessageType]：服务器标明的消息类型
/// - [expectedSenderFingerprint]、[expectedRecipientFingerprint]：算出
///   [sessionKey] 的两把公钥的指纹，按已记录的公钥计算，不要直接传信封里的值
Future<DecryptedMessageV3> decryptPrivateV3({
  required PrivateEnvelopeV3 envelope,
  required Uint8List sessionKey,
  required int expectedSenderId,
  required int myUserId,
  required int peerUserId,
  required int expectedMessageType,
  required String expectedSenderFingerprint,
  required String expectedRecipientFingerprint,
}) async {
  final e = envelope;
  _expect('sid', e.senderId == expectedSenderId);
  _expect(
      'rid',
      (e.senderId == myUserId && e.recipientId == peerUserId) ||
          (e.senderId == peerUserId && e.recipientId == myUserId));
  _expect('t', e.messageType == expectedMessageType);
  _expect('sfp', e.senderFingerprint == expectedSenderFingerprint);
  _expect('rfp', e.recipientFingerprint == expectedRecipientFingerprint);
  final clear = await open(
    inputKey: sessionKey,
    info: privateV3Info(senderId: e.senderId, recipientId: e.recipientId),
    aad: privateV3Aad(
      senderId: e.senderId,
      recipientId: e.recipientId,
      messageType: e.messageType,
      mid: e.mid,
      senderFingerprint: e.senderFingerprint,
      recipientFingerprint: e.recipientFingerprint,
    ),
    iv: e.iv,
    ciphertext: e.ciphertext,
  );
  return DecryptedMessageV3._(
    mid: e.mid,
    plaintext: strictUtf8Decode(clear, '明文'),
  );
}

/// `"BT-MSG-v3" | sid(8) | rid(8)`
@visibleForTesting
Uint8List privateV3Info({required int senderId, required int recipientId}) =>
    (CanonicalEncoder()
          ..string(_privateLabel)
          ..uint64(senderId)
          ..uint64(recipientId))
        .toBytes();

/// `"BT-MSG-v3" | sid(8) | rid(8) | t(4) | mid(16) | sfp | rfp`
@visibleForTesting
Uint8List privateV3Aad({
  required int senderId,
  required int recipientId,
  required int messageType,
  required Uint8List mid,
  required String senderFingerprint,
  required String recipientFingerprint,
}) =>
    (CanonicalEncoder()
          ..string(_privateLabel)
          ..uint64(senderId)
          ..uint64(recipientId)
          ..uint32(messageType)
          ..fixed(mid, kMessageIdLength)
          ..string(senderFingerprint)
          ..string(recipientFingerprint))
        .toBytes();

// ============= 群聊 =============

/// 解析后、尚未认证的群聊信封。
class GroupEnvelopeV3 {
  final int groupId;
  final int senderId;
  final int messageType;
  final Uint8List mid;

  /// 群密钥版本，调用方据此选群密钥。
  final int keyVersion;
  final Uint8List iv;

  /// 密文 + 16 字节标签。
  final Uint8List ciphertext;

  const GroupEnvelopeV3._({
    required this.groupId,
    required this.senderId,
    required this.messageType,
    required this.mid,
    required this.keyVersion,
    required this.iv,
    required this.ciphertext,
  });
}

/// 加密群聊消息，返回外层 Base64。
Future<String> encryptGroupV3({
  required String plaintext,
  required Uint8List groupKey,
  required int groupId,
  required int senderId,
  required int messageType,
  required Uint8List mid,
  required int keyVersion,
  FixedIv? fixedIv,
}) async {
  final sealed = await seal(
    inputKey: groupKey,
    info: groupV3Info(
        groupId: groupId, senderId: senderId, keyVersion: keyVersion),
    aad: groupV3Aad(
      groupId: groupId,
      senderId: senderId,
      messageType: messageType,
      mid: mid,
      keyVersion: keyVersion,
    ),
    fixedIv: fixedIv,
    plaintext: utf8.encode(plaintext),
  );
  return encodeEnvelope({
    'v': kMessageFormatV3,
    'iv': base64Encode(sealed.iv),
    'ciphertext': base64Encode(sealed.ciphertext),
    'gid': groupId,
    'sid': senderId,
    't': messageType,
    'mid': base64Encode(mid),
    'kv': keyVersion,
  });
}

/// 解析群聊信封。版本不是 3 抛 [E2eeUnsupportedVersionException]。
GroupEnvelopeV3 parseGroupV3(String content) {
  final json = decodeEnvelope(content, version: kMessageFormatV3);
  return GroupEnvelopeV3._(
    groupId: json.integer('gid'),
    senderId: json.integer('sid'),
    messageType: json.uint32('t'),
    mid: json.bytes('mid', length: kMessageIdLength),
    keyVersion: json.uint32('kv'),
    iv: json.iv(),
    ciphertext: json.ciphertext('ciphertext'),
  );
}

/// 解密群聊消息。[groupKeyVersion] 是 [groupKey] 在本机记录的版本。
Future<DecryptedMessageV3> decryptGroupV3({
  required GroupEnvelopeV3 envelope,
  required Uint8List groupKey,
  required int groupKeyVersion,
  required int expectedGroupId,
  required int expectedSenderId,
  required int expectedMessageType,
}) async {
  final e = envelope;
  _expect('gid', e.groupId == expectedGroupId);
  _expect('sid', e.senderId == expectedSenderId);
  _expect('t', e.messageType == expectedMessageType);
  _expect('kv', e.keyVersion == groupKeyVersion);
  final clear = await open(
    inputKey: groupKey,
    info: groupV3Info(
        groupId: e.groupId, senderId: e.senderId, keyVersion: e.keyVersion),
    aad: groupV3Aad(
      groupId: e.groupId,
      senderId: e.senderId,
      messageType: e.messageType,
      mid: e.mid,
      keyVersion: e.keyVersion,
    ),
    iv: e.iv,
    ciphertext: e.ciphertext,
  );
  return DecryptedMessageV3._(
    mid: e.mid,
    plaintext: strictUtf8Decode(clear, '明文'),
  );
}

/// `"BT-GRP-v3" | gid(8) | sid(8) | kv(4)`，每个发送者一把密钥。
@visibleForTesting
Uint8List groupV3Info({
  required int groupId,
  required int senderId,
  required int keyVersion,
}) =>
    (CanonicalEncoder()
          ..string(_groupLabel)
          ..uint64(groupId)
          ..uint64(senderId)
          ..uint32(keyVersion))
        .toBytes();

/// `"BT-GRP-v3" | gid(8) | sid(8) | t(4) | mid(16) | kv(4)`
@visibleForTesting
Uint8List groupV3Aad({
  required int groupId,
  required int senderId,
  required int messageType,
  required Uint8List mid,
  required int keyVersion,
}) =>
    (CanonicalEncoder()
          ..string(_groupLabel)
          ..uint64(groupId)
          ..uint64(senderId)
          ..uint32(messageType)
          ..fixed(mid, kMessageIdLength)
          ..uint32(keyVersion))
        .toBytes();

// ============= 群密钥包裹 =============

/// 用与接收者的会话密钥包裹群密钥，返回外层 Base64。
Future<String> wrapGroupKeyV3({
  required Uint8List groupKey,
  required Uint8List sessionKey,
  required int groupId,
  required int keyVersion,
  required int distributorId,
  required int recipientId,
  FixedIv? fixedIv,
}) async {
  requireLength(groupKey, kE2eeKeyLength, '群密钥');
  final sealed = await seal(
    inputKey: sessionKey,
    info:
        groupKeyV3Info(distributorId: distributorId, recipientId: recipientId),
    aad: groupKeyV3Aad(
      groupId: groupId,
      keyVersion: keyVersion,
      distributorId: distributorId,
      recipientId: recipientId,
    ),
    fixedIv: fixedIv,
    plaintext: groupKey,
  );
  return encodeEnvelope({
    'v': kMessageFormatV3,
    'iv': base64Encode(sealed.iv),
    'ciphertext': base64Encode(sealed.ciphertext),
  });
}

/// 解开群密钥包裹，返回 32 字节群密钥。
///
/// 信封里没有上下文字段，四个 id 都由调用方给出，任何一个不符都表现为
/// [E2eeAuthenticationException]。旧格式包裹没有 `v`，抛
/// [E2eeUnsupportedVersionException]（version 为 null）。
Future<Uint8List> unwrapGroupKeyV3({
  required String content,
  required Uint8List sessionKey,
  required int groupId,
  required int keyVersion,
  required int distributorId,
  required int recipientId,
}) async {
  final json = decodeEnvelope(content, version: kMessageFormatV3);
  final groupKey = await open(
    inputKey: sessionKey,
    info:
        groupKeyV3Info(distributorId: distributorId, recipientId: recipientId),
    aad: groupKeyV3Aad(
      groupId: groupId,
      keyVersion: keyVersion,
      distributorId: distributorId,
      recipientId: recipientId,
    ),
    iv: json.iv(),
    ciphertext: json.ciphertext('ciphertext'),
  );
  if (groupKey.length != kE2eeKeyLength) {
    throw const E2eeMalformedException('群密钥长度不对');
  }
  return groupKey;
}

/// `"BT-GKW-v3" | 分发者(8) | 接收者(8)`
@visibleForTesting
Uint8List groupKeyV3Info({
  required int distributorId,
  required int recipientId,
}) =>
    (CanonicalEncoder()
          ..string(_groupKeyLabel)
          ..uint64(distributorId)
          ..uint64(recipientId))
        .toBytes();

/// `"BT-GKW-v3" | gid(8) | kv(4) | 分发者(8) | 接收者(8)`
@visibleForTesting
Uint8List groupKeyV3Aad({
  required int groupId,
  required int keyVersion,
  required int distributorId,
  required int recipientId,
}) =>
    (CanonicalEncoder()
          ..string(_groupKeyLabel)
          ..uint64(groupId)
          ..uint32(keyVersion)
          ..uint64(distributorId)
          ..uint64(recipientId))
        .toBytes();

// ============= 内部 =============

String _readFingerprint(StrictJson json, String field) {
  final value = json.string(field);
  if (!_fingerprintPattern.hasMatch(value)) {
    throw E2eeMalformedException('$field 不是 16 位小写十六进制');
  }
  return value;
}

void _expect(String field, bool matches) {
  if (!matches) throw E2eeContextMismatchException(field);
}
