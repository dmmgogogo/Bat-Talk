/// 通话信令加密 v1（docs/e2ee-hardening-implementation.md 1.5）。
///
/// 信令的 `ciphertext` 字段 = Base64(JSON `{"v":1,"iv","ct","ts","seq"}`)，
/// `ct` 是「AES-256-GCM 密文 + 16 字节标签」的 Base64，`ts` 是毫秒时间戳。
///
/// 明文是 UTF-8 JSON：
/// - offer：`{"sdp"}`
/// - answer：`{"sdp","offer_sha256"}`，后者是 [callOfferHash] 的标准 Base64
/// - ice：`{"candidate","sdpMid","sdpMLineIndex"}`，后两个可以为 null
///
/// 去重（同一通话、同一方向的 ICE `seq`，已处理的 `call_id`，只接受第一个有效
/// answer）需要保存状态，由调用方负责。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../utils/sas_emoji.dart';
import 'canonical_encoder.dart';
import 'e2ee_exceptions.dart';
import 'e2ee_primitives.dart';

const int kCallSignalVersion = 1;

/// offer 的时间与本机最多相差多少，超过才拒绝。
const Duration kMaxCallClockSkew = Duration(minutes: 5);

const String _callLabel = 'BT-CALL-v1';
const String _sasLabel = 'BT-CALL-SAS-v1';

final RegExp _callIdPattern = RegExp(r'^[0-9a-f]{32}$');

/// 加密的信令类型。[wireName] 与 WebSocket 消息的 type 一致，进附加认证数据。
enum CallSignalType {
  offer('call_offer'),
  answer('call_answer'),
  ice('call_ice');

  final String wireName;
  const CallSignalType(this.wireName);
}

/// ICE 候选。
class CallIceCandidate {
  final String candidate;
  final String? sdpMid;
  final int? sdpMLineIndex;

  const CallIceCandidate({
    required this.candidate,
    this.sdpMid,
    this.sdpMLineIndex,
  });
}

/// 解密后的 ICE 信令。调用方用 [seq] 去重。
class DecryptedCallIce {
  final int seq;
  final CallIceCandidate candidate;

  const DecryptedCallIce({required this.seq, required this.candidate});
}

/// 主叫生成 `call_id`：16 字节随机数的小写十六进制，32 位。
String newCallId({Random? random}) => hexLower(randomBytes(16, random: random));

// ============= offer =============

/// 加密 offer。[now] 默认取本机当前时间。
Future<String> encryptCallOffer({
  required String sdp,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
  DateTime? now,
  Random? random,
}) =>
    _encryptSignal(
      type: CallSignalType.offer,
      payload: {'sdp': sdp},
      seq: 0,
      sessionKey: sessionKey,
      callId: callId,
      fromUserId: fromUserId,
      toUserId: toUserId,
      now: now,
      random: random,
    );

/// 解密 offer，返回 SDP。
///
/// 认证通过后再查时间，相差超过 [kMaxCallClockSkew] 抛 [E2eeClockSkewException]。
Future<String> decryptCallOffer({
  required String ciphertext,
  required Uint8List sessionKey,
  required String expectedCallId,
  required int expectedFromUserId,
  required int expectedToUserId,
  DateTime? now,
}) async {
  final signal = await _decryptSignal(
    type: CallSignalType.offer,
    ciphertext: ciphertext,
    sessionKey: sessionKey,
    callId: expectedCallId,
    fromUserId: expectedFromUserId,
    toUserId: expectedToUserId,
  );
  final localMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
  // ts 和本机时间都非负，相减不会溢出
  if ((localMs - signal.ts).abs() > kMaxCallClockSkew.inMilliseconds) {
    throw const E2eeClockSkewException();
  }
  return signal.payload.string('sdp');
}

/// offer 密文的 SHA-256：对 `ct` 解码后的字节（密文 + 标签）计算，不含外层 JSON。
Uint8List callOfferHash(String offerCiphertext) {
  final json = decodeEnvelope(offerCiphertext, version: kCallSignalVersion);
  return _sha256(json.ciphertext('ct'));
}

// ============= answer =============

/// 加密 answer。[offerCiphertext] 是收到的 offer 信令的 `ciphertext` 原文。
Future<String> encryptCallAnswer({
  required String sdp,
  required String offerCiphertext,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
  DateTime? now,
  Random? random,
}) async =>
    _encryptSignal(
      type: CallSignalType.answer,
      payload: {
        'sdp': sdp,
        'offer_sha256': base64Encode(callOfferHash(offerCiphertext)),
      },
      seq: 0,
      sessionKey: sessionKey,
      callId: callId,
      fromUserId: fromUserId,
      toUserId: toUserId,
      now: now,
      random: random,
    );

/// 解密 answer，返回 SDP。
///
/// [sentOfferCiphertext] 是主叫自己发出的 offer 信令的 `ciphertext`。answer 不是
/// 针对它的，抛 [E2eeContextMismatchException]。
Future<String> decryptCallAnswer({
  required String ciphertext,
  required String sentOfferCiphertext,
  required Uint8List sessionKey,
  required String expectedCallId,
  required int expectedFromUserId,
  required int expectedToUserId,
}) async {
  final signal = await _decryptSignal(
    type: CallSignalType.answer,
    ciphertext: ciphertext,
    sessionKey: sessionKey,
    callId: expectedCallId,
    fromUserId: expectedFromUserId,
    toUserId: expectedToUserId,
  );
  final hash = signal.payload.bytes('offer_sha256', length: 32);
  if (hexLower(hash) != hexLower(callOfferHash(sentOfferCiphertext))) {
    throw const E2eeContextMismatchException('offer_sha256');
  }
  return signal.payload.string('sdp');
}

// ============= ICE =============

/// 加密 ICE 候选。[seq] 每通电话、每个方向从 1 递增。
Future<String> encryptCallIce({
  required CallIceCandidate candidate,
  required int seq,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
  DateTime? now,
  Random? random,
}) =>
    _encryptSignal(
      type: CallSignalType.ice,
      payload: {
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      },
      seq: seq,
      sessionKey: sessionKey,
      callId: callId,
      fromUserId: fromUserId,
      toUserId: toUserId,
      now: now,
      random: random,
    );

/// 解密 ICE 候选。
Future<DecryptedCallIce> decryptCallIce({
  required String ciphertext,
  required Uint8List sessionKey,
  required String expectedCallId,
  required int expectedFromUserId,
  required int expectedToUserId,
}) async {
  final signal = await _decryptSignal(
    type: CallSignalType.ice,
    ciphertext: ciphertext,
    sessionKey: sessionKey,
    callId: expectedCallId,
    fromUserId: expectedFromUserId,
    toUserId: expectedToUserId,
  );
  final payload = signal.payload;
  return DecryptedCallIce(
    seq: signal.seq,
    candidate: CallIceCandidate(
      candidate: payload.string('candidate'),
      sdpMid: payload.stringOrNull('sdpMid'),
      sdpMLineIndex: payload.uint32OrNull('sdpMLineIndex'),
    ),
  );
}

// ============= 信令加解密 =============

class _Signal {
  final int seq;
  final int ts;
  final StrictJson payload;
  const _Signal(this.seq, this.ts, this.payload);
}

/// offer、answer 的 seq 固定为 0，ICE 从 1 开始。
bool _seqAllowed(CallSignalType type, int seq) =>
    type == CallSignalType.ice ? seq >= 1 : seq == 0;

Future<String> _encryptSignal({
  required CallSignalType type,
  required Map<String, Object?> payload,
  required int seq,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
  DateTime? now,
  Random? random,
}) async {
  if (!_seqAllowed(type, seq)) {
    throw const E2eeInvalidInputException('seq 与信令类型不符');
  }
  final ts = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final iv = randomBytes(kE2eeIvLength, random: random);
  final ciphertext = await seal(
    inputKey: sessionKey,
    info: callSignalInfo(fromUserId: fromUserId, toUserId: toUserId),
    aad: callSignalAad(
      callId: callId,
      fromUserId: fromUserId,
      toUserId: toUserId,
      type: type,
      seq: seq,
      ts: ts,
    ),
    iv: iv,
    plaintext: utf8.encode(jsonEncode(payload)),
  );
  return encodeEnvelope({
    'v': kCallSignalVersion,
    'iv': base64Encode(iv),
    'ct': base64Encode(ciphertext),
    'ts': ts,
    'seq': seq,
  });
}

Future<_Signal> _decryptSignal({
  required CallSignalType type,
  required String ciphertext,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
}) async {
  final json = decodeEnvelope(ciphertext, version: kCallSignalVersion);
  final seq = json.uint32('seq');
  final ts = json.integer('ts');
  if (!_seqAllowed(type, seq)) {
    throw const E2eeContextMismatchException('seq');
  }
  final clear = await open(
    inputKey: sessionKey,
    info: callSignalInfo(fromUserId: fromUserId, toUserId: toUserId),
    aad: callSignalAad(
      callId: callId,
      fromUserId: fromUserId,
      toUserId: toUserId,
      type: type,
      seq: seq,
      ts: ts,
    ),
    iv: json.iv(),
    ciphertext: json.ciphertext('ct'),
  );
  return _Signal(
      seq, ts, StrictJson.parse(strictUtf8Decode(clear, '明文'), '明文'));
}

/// `"BT-CALL-v1" | from(8) | to(8)`
@visibleForTesting
Uint8List callSignalInfo({required int fromUserId, required int toUserId}) =>
    (CanonicalEncoder()
          ..string(_callLabel)
          ..uint64(fromUserId)
          ..uint64(toUserId))
        .toBytes();

/// `"BT-CALL-v1" | call_id | from(8) | to(8) | 信令类型 | seq(4) | ts(8)`
///
/// call_id 按带长度的字符串编码（32 位十六进制原文），不是 16 字节原值。
@visibleForTesting
Uint8List callSignalAad({
  required String callId,
  required int fromUserId,
  required int toUserId,
  required CallSignalType type,
  required int seq,
  required int ts,
}) {
  _requireCallId(callId);
  return (CanonicalEncoder()
        ..string(_callLabel)
        ..string(callId)
        ..uint64(fromUserId)
        ..uint64(toUserId)
        ..string(type.wireName)
        ..uint32(seq)
        ..uint64(ts))
      .toBytes();
}

/// call_id 来自信令的明文 metadata，对端可控，所以按「数据畸形」处理。
void _requireCallId(String callId) {
  if (!_callIdPattern.hasMatch(callId)) {
    throw const E2eeMalformedException('call_id 不是 32 位小写十六进制');
  }
}

// ============= DTLS 指纹和校验码 =============

final RegExp _sdpFingerprintPattern =
    RegExp(r'^a=fingerprint:([^ ]+) ([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2})*)$');

/// 收集 SDP 里会话级和各媒体段的全部 DTLS 指纹。
///
/// 返回去重排序后的 `sha-256 AA:BB:…`（算法名小写，十六进制大写）。没有指纹、
/// 含 sha-256 以外的算法、或任何一行写法不对，都抛 [E2eeDtlsFingerprintException]：
/// 宁可拒绝，也不能漏掉一条 WebRTC 会接受而这里没看到的指纹。
List<String> parseDtlsFingerprints(String sdp) {
  final found = <String>{};
  for (var line in sdp.split('\n')) {
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    if (!line.toLowerCase().contains('a=fingerprint')) continue;
    final match = _sdpFingerprintPattern.firstMatch(line);
    if (match == null) {
      throw const E2eeDtlsFingerprintException('DTLS 指纹行写法不对');
    }
    if (match.group(1)!.toLowerCase() != 'sha-256') {
      throw const E2eeDtlsFingerprintException('DTLS 指纹算法不是 sha-256');
    }
    final value = match.group(2)!.toUpperCase();
    if (value.length != 32 * 3 - 1) {
      throw const E2eeDtlsFingerprintException('DTLS 指纹长度不对');
    }
    found.add('sha-256 $value');
  }
  if (found.isEmpty) {
    throw const E2eeDtlsFingerprintException('SDP 里没有 DTLS 指纹');
  }
  return found.toList()..sort();
}

/// 通话校验码的摘要：
/// `SHA-256("BT-CALL-SAS-v1" | 会话密钥 | call_id | 指纹1 | 指纹2 | …)`。
///
/// 会话密钥没有标字节数，按约定先写长度；call_id 和每条指纹按带长度的字符串编码。
/// 指纹是双方 [parseDtlsFingerprints] 结果的并集，再去重排序，所以两端各自
/// 交换本端和对端后结果相同。
Uint8List callSasDigest({
  required Uint8List sessionKey,
  required String callId,
  required String localSdp,
  required String remoteSdp,
}) {
  requireLength(sessionKey, kE2eeKeyLength, '会话密钥');
  _requireCallId(callId);
  final fingerprints = {
    ...parseDtlsFingerprints(localSdp),
    ...parseDtlsFingerprints(remoteSdp),
  }.toList()
    ..sort();
  final encoder = CanonicalEncoder()
    ..string(_sasLabel)
    ..bytes(sessionKey)
    ..string(callId);
  fingerprints.forEach(encoder.string);
  return _sha256(encoder.toBytes());
}

/// 通话页显示的校验 emoji。
List<String> callSasEmoji({
  required Uint8List sessionKey,
  required String callId,
  required String localSdp,
  required String remoteSdp,
}) =>
    sasEmojiFromDigest(callSasDigest(
      sessionKey: sessionKey,
      callId: callId,
      localSdp: localSdp,
      remoteSdp: remoteSdp,
    ));

Uint8List _sha256(List<int> data) =>
    Uint8List.fromList(crypto.sha256.convert(data).bytes);
