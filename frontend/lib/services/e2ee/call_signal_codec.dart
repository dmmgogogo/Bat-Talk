// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 通话信令加密 v1（docs/e2ee-hardening-implementation.md 1.5）。
///
/// 信令的 `ciphertext` 字段 = 标准 Base64(JSON `{"v":1,"iv","ct","ts","seq"}`)，
/// `ct` 是「AES-256-GCM 密文 + 16 字节标签」的标准 Base64，`ts` 是毫秒时间戳。
///
/// 明文是 UTF-8 JSON，二进制都用标准 Base64：
/// - `call_offer`：`{"sdp","sas_commit"}`，拨的是视频时再加 `"media":"video"`
/// - `call_answer`：`{"sdp","offer_sha256","sas_random"}`，sas_random 是 rB；
///   被叫支持视频控制通道时再加 `"video":true`
/// - `call_ice`：`{"candidate","sdpMid","sdpMLineIndex"}`，后两个可以为 null
/// - `call_sas`：`{"sas_random"}`，是 rA
///
/// 进附加认证数据和摘要的编码（`lp(x)` 表示 2 字节大端长度 + 内容）：
/// - `call_id`：lp(32 位小写十六进制的 ASCII 原文)，不是 16 字节原值
/// - 信令类型：lp(WebSocket 消息的 type 原文)，如 `call_offer`
/// - offer 哈希：`SHA-256(lp(iv) | ts(8 大端) | lp(ct))`，iv 和 ct 是 Base64 解码
///   后的字节，ct 含标签；不含外层 JSON、`v` 和 `seq`
/// - 承诺：`SHA-256(lp("BT-CALL-COMMIT-v1") | lp(call_id) | lp(rA))`
/// - 校验码：`SHA-256(lp("BT-CALL-SAS-v2") | lp(会话密钥) | lp(call_id)
///   | lp(主叫指纹) | lp(被叫指纹) | lp(rA) | lp(rB))`，指纹写作
///   `sha-256 AA:BB:…`（算法名小写，十六进制大写）
///
/// 校验码先承诺后揭示。双方公钥都被换掉时，中间人要在看到对方的随机数之前定下
/// 自己的，所以不能在本机反复试算凑出相同的 emoji。
///
/// 顺序由两个状态对象保证，业务代码只用它们和 ICE 的两个函数，其余加解密函数标了
/// [visibleForTesting]：
/// - 主叫 [CallerCallSession]：rA 只在对象内部，接受第一个有效 answer 之后才能取出
///   call_sas 和 emoji，之后的 answer 一律拒绝，对方没有机会看着 rA 重选 rB。
/// - 被叫 [CalleeCallSession]：核对承诺通过后才能取出 emoji。
///
/// 仍由调用方负责的状态：同一通话、同一方向的 ICE `seq` 去重，已处理的 `call_id`。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../utils/sas_emoji.dart';
import 'canonical_encoder.dart';
import 'e2ee_exceptions.dart';
import 'e2ee_primitives.dart';

const int kCallSignalVersion = 1;

/// rA、rB 的字节数。
const int kCallSasRandomLength = 32;

/// offer 的时间与本机最多相差多少，超过才拒绝。
const Duration kMaxCallClockSkew = Duration(minutes: 5);

const String _callLabel = 'BT-CALL-v1';
const String _commitLabel = 'BT-CALL-COMMIT-v1';
const String _sasLabel = 'BT-CALL-SAS-v2';

/// ct 进 offer 哈希时长度只有 2 字节，超过就拒绝。带视频段和数据通道的 SDP 实测
/// 3.3 到 6 KB（docs/calls-video-desktop-plan.md 3.6），离上限还远。
const int _maxCiphertextLength = 0xFFFF;

final RegExp _callIdPattern = RegExp(r'^[0-9a-f]{32}$');

/// 加密的信令类型。[wireName] 与 WebSocket 消息的 type 一致，进附加认证数据。
enum CallSignalType {
  offer('call_offer'),
  answer('call_answer'),
  ice('call_ice'),
  sas('call_sas');

  final String wireName;
  const CallSignalType(this.wireName);
}

/// 主叫拨打时的意图，只影响被叫界面和通话记录，不决定 SDP 里有什么。
enum CallMedia {
  voice,
  video;

  static const String _videoWireName = 'video';
}

/// 解密后的 offer。[sasCommitment] 留到收到 call_sas 时核对。
class DecryptedCallOffer {
  final String sdp;
  final Uint8List sasCommitment;
  final CallMedia media;

  const DecryptedCallOffer({
    required this.sdp,
    required this.sasCommitment,
    this.media = CallMedia.voice,
  });
}

/// 解密后的 answer。[calleeRandom] 是 rB，[supportsVideo] 表示被叫支持视频控制通道。
class DecryptedCallAnswer {
  final String sdp;
  final Uint8List calleeRandom;
  final bool supportsVideo;

  const DecryptedCallAnswer({
    required this.sdp,
    required this.calleeRandom,
    this.supportsVideo = false,
  });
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
String newCallId() => hexLower(randomBytes(16));

/// 生成 rA 或 rB。每通电话重新生成。
@visibleForTesting
Uint8List newCallSasRandom() => randomBytes(kCallSasRandomLength);

// ============= 状态对象 =============

/// 主叫一侧的一通加密电话。
///
/// 每次拨打（包括重拨）都新建一个，rA 和 [callId] 都不复用。顺序：
/// [createOffer] → [acceptAnswer] → [createSasReveal] 发出后显示 [emoji]。
class CallerCallSession {
  final String callId = newCallId();
  final int callerUserId;
  final int calleeUserId;
  final Uint8List _sessionKey;
  final Uint8List _callerRandom = newCallSasRandom();

  String? _callerSdp;
  String? _offerCiphertext;
  List<String>? _emoji;
  bool _peerSupportsVideo = false;

  CallerCallSession({
    required Uint8List sessionKey,
    required this.callerUserId,
    required this.calleeUserId,
  }) : _sessionKey = Uint8List.fromList(sessionKey) {
    requireLength(sessionKey, kE2eeKeyLength, '会话密钥');
  }

  /// 生成 `call_offer` 的密文，只能调用一次。
  ///
  /// [sdp] 必须是实际交给 setLocalDescription 的那一份。
  Future<String> createOffer(
    String sdp, {
    CallMedia media = CallMedia.voice,
    DateTime? now,
  }) async {
    if (_callerSdp != null) {
      throw const E2eeCallStateException('offer 已经生成过');
    }
    _requireSafeSdp(sdp);
    // 在 await 之前占住，并发的第二次调用不会再用同一个 rA 生成 offer
    _callerSdp = sdp;
    return _offerCiphertext = await encryptCallOffer(
      sdp: sdp,
      callerRandom: _callerRandom,
      sessionKey: _sessionKey,
      callId: callId,
      fromUserId: callerUserId,
      toUserId: calleeUserId,
      media: media,
      now: now,
    );
  }

  /// 接受 `call_answer`，返回要交给 setRemoteDescription 的 SDP。
  ///
  /// 只成功一次，之后抛 [E2eeCallStateException]。无效的 answer 抛对应异常，
  /// 不占用这次机会，否则服务器塞一条垃圾就能让真的 answer 进不来。
  Future<String> acceptAnswer(String ciphertext) async {
    _requireNotAccepted();
    final offer = _offerCiphertext;
    if (offer == null) {
      throw const E2eeCallStateException('还没有生成 offer');
    }
    final answer = await decryptCallAnswer(
      ciphertext: ciphertext,
      sentOfferCiphertext: offer,
      sessionKey: _sessionKey,
      expectedCallId: callId,
      expectedFromUserId: calleeUserId,
      expectedToUserId: callerUserId,
    );
    // 解密期间可能已经接受了另一条。从这里到赋值之间不能有 await
    _requireNotAccepted();
    _requireSafeSdp(answer.sdp);
    _emoji = List.unmodifiable(callSasEmoji(
      sessionKey: _sessionKey,
      callId: callId,
      callerSdp: _callerSdp!,
      calleeSdp: answer.sdp,
      callerRandom: _callerRandom,
      calleeRandom: answer.calleeRandom,
    ));
    _peerSupportsVideo = answer.supportsVideo;
    return answer.sdp;
  }

  /// 被叫是否支持视频控制通道。接受 answer 之前为 false。
  /// 为 false 时不能把摄像头轨挂到发送端。
  bool get peerSupportsVideo => _peerSupportsVideo;

  /// 生成揭示 rA 的 `call_sas` 密文。还没接受 answer 时抛 [E2eeCallStateException]。
  Future<String> createSasReveal({DateTime? now}) async {
    if (_emoji == null) {
      throw const E2eeCallStateException('还没有接受 answer，不能揭示');
    }
    return encryptCallSas(
      callerRandom: _callerRandom,
      sessionKey: _sessionKey,
      callId: callId,
      fromUserId: callerUserId,
      toUserId: calleeUserId,
      now: now,
    );
  }

  /// 校验 emoji，发出 [createSasReveal] 之后显示。
  /// 还没接受 answer 时抛 [E2eeCallStateException]。
  List<String> get emoji =>
      _emoji ?? (throw const E2eeCallStateException('还没有接受 answer'));

  void _requireNotAccepted() {
    if (_emoji != null) {
      throw const E2eeCallStateException('已经接受过 answer');
    }
  }
}

/// 被叫一侧的一通加密电话。
///
/// 顺序：[receiveOffer] → [createAnswer] → [acceptSas] 通过后显示 [emoji]。
class CalleeCallSession {
  final String callId;
  final int callerUserId;
  final int calleeUserId;

  /// 要交给 setRemoteDescription 的 SDP。
  final String callerSdp;

  /// 主叫拨的是语音还是视频。
  final CallMedia media;

  final Uint8List _sessionKey;
  final String _offerCiphertext;
  final Uint8List _sasCommitment;
  final Uint8List _calleeRandom = newCallSasRandom();

  String? _calleeSdp;
  bool _answered = false;
  List<String>? _emoji;

  CalleeCallSession._({
    required this.callId,
    required this.callerUserId,
    required this.calleeUserId,
    required this.callerSdp,
    required this.media,
    required Uint8List sessionKey,
    required String offerCiphertext,
    required Uint8List sasCommitment,
  })  : _sessionKey = sessionKey,
        _offerCiphertext = offerCiphertext,
        _sasCommitment = sasCommitment;

  /// 解密并检查 `call_offer`。
  ///
  /// [callId] 取自信令的 metadata，[callerUserId] 是服务器标明的发送者。
  /// 时间与本机相差超过 [kMaxCallClockSkew] 时，晚于本机抛
  /// [E2eeOfferFromFutureException]，早于本机抛 [E2eeOfferExpiredException]。
  static Future<CalleeCallSession> receiveOffer({
    required String ciphertext,
    required Uint8List sessionKey,
    required String callId,
    required int callerUserId,
    required int calleeUserId,
    DateTime? now,
  }) async {
    final key = Uint8List.fromList(sessionKey);
    final offer = await decryptCallOffer(
      ciphertext: ciphertext,
      sessionKey: key,
      expectedCallId: callId,
      expectedFromUserId: callerUserId,
      expectedToUserId: calleeUserId,
      now: now,
    );
    _requireSafeSdp(offer.sdp);
    return CalleeCallSession._(
      callId: callId,
      callerUserId: callerUserId,
      calleeUserId: calleeUserId,
      callerSdp: offer.sdp,
      media: offer.media,
      sessionKey: key,
      offerCiphertext: ciphertext,
      sasCommitment: offer.sasCommitment,
    );
  }

  /// 生成 `call_answer` 的密文，只能调用一次。
  ///
  /// [sdp] 必须是实际交给 setLocalDescription 的那一份。
  /// [supportsVideo] 告诉主叫本机支持视频控制通道。
  Future<String> createAnswer(
    String sdp, {
    bool supportsVideo = false,
    DateTime? now,
  }) async {
    if (_calleeSdp != null) {
      throw const E2eeCallStateException('answer 已经生成过');
    }
    _requireSafeSdp(sdp);
    _calleeSdp = sdp;
    final ciphertext = await encryptCallAnswer(
      sdp: sdp,
      offerCiphertext: _offerCiphertext,
      calleeRandom: _calleeRandom,
      sessionKey: _sessionKey,
      callId: callId,
      fromUserId: calleeUserId,
      toUserId: callerUserId,
      supportsVideo: supportsVideo,
      now: now,
    );
    _answered = true;
    return ciphertext;
  }

  /// 接受 `call_sas` 并核对承诺，通过后才能取 [emoji]。
  ///
  /// 只成功一次，之后抛 [E2eeCallStateException]。承诺不符抛
  /// [E2eeContextMismatchException]（field 为 `sas_commit`），调用方必须挂断。
  Future<void> acceptSas(String ciphertext) async {
    _requireNotAccepted();
    if (!_answered) {
      throw const E2eeCallStateException('还没有生成 answer');
    }
    final callerRandom = await decryptCallSas(
      ciphertext: ciphertext,
      sasCommitment: _sasCommitment,
      sessionKey: _sessionKey,
      expectedCallId: callId,
      expectedFromUserId: callerUserId,
      expectedToUserId: calleeUserId,
    );
    // 解密期间可能已经接受了另一条。从这里到赋值之间不能有 await
    _requireNotAccepted();
    _emoji = List.unmodifiable(callSasEmoji(
      sessionKey: _sessionKey,
      callId: callId,
      callerSdp: callerSdp,
      calleeSdp: _calleeSdp!,
      callerRandom: callerRandom,
      calleeRandom: _calleeRandom,
    ));
  }

  /// 校验 emoji。[acceptSas] 通过之前抛 [E2eeCallStateException]。
  List<String> get emoji =>
      _emoji ?? (throw const E2eeCallStateException('还没有核对 call_sas'));

  void _requireNotAccepted() {
    if (_emoji != null) {
      throw const E2eeCallStateException('已经接受过 call_sas');
    }
  }
}

// ============= offer =============

/// 加密 offer。[callerRandom] 是 rA，密文里只放它的承诺。[now] 默认取本机当前时间。
@visibleForTesting
Future<String> encryptCallOffer({
  required String sdp,
  required Uint8List callerRandom,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
  CallMedia media = CallMedia.voice,
  DateTime? now,
  FixedIv? fixedIv,
}) async =>
    _encryptSignal(
      type: CallSignalType.offer,
      payload: {
        'sdp': sdp,
        'sas_commit': base64Encode(
            callSasCommitment(callId: callId, callerRandom: callerRandom)),
        // 语音不写这个字段，与没有视频的版本逐字节相同
        if (media == CallMedia.video) 'media': CallMedia._videoWireName,
      },
      seq: 0,
      sessionKey: sessionKey,
      callId: callId,
      fromUserId: fromUserId,
      toUserId: toUserId,
      now: now,
      fixedIv: fixedIv,
    );

/// 解密 offer。
///
/// 认证通过后再查时间，与本机相差超过 [kMaxCallClockSkew] 时：晚于本机抛
/// [E2eeOfferFromFutureException]，早于本机抛 [E2eeOfferExpiredException]。
@visibleForTesting
Future<DecryptedCallOffer> decryptCallOffer({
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
  final aheadMs = signal.ts - localMs;
  if (aheadMs > kMaxCallClockSkew.inMilliseconds) {
    throw const E2eeOfferFromFutureException();
  }
  if (aheadMs < -kMaxCallClockSkew.inMilliseconds) {
    throw const E2eeOfferExpiredException();
  }
  return DecryptedCallOffer(
    sdp: signal.payload.string('sdp'),
    sasCommitment: signal.payload.bytes('sas_commit', length: 32),
    // 不认识的类型按语音处理，以后加新类型时旧版仍能接听
    media: signal.has('media') &&
            signal.payload.string('media') == CallMedia._videoWireName
        ? CallMedia.video
        : CallMedia.voice,
  );
}

/// answer 绑定的 offer 哈希：`SHA-256(lp(iv) | ts(8) | lp(ct))`，三项都取自 offer。
@visibleForTesting
Uint8List callOfferHash(String offerCiphertext) {
  final offer = _SignalEnvelope.parse(offerCiphertext);
  return _sha256((CanonicalEncoder()
        ..bytes(offer.iv)
        ..uint64(offer.ts)
        ..bytes(offer.ct))
      .toBytes());
}

// ============= answer =============

/// 加密 answer。[offerCiphertext] 是收到的 offer 信令的 `ciphertext` 原文，
/// [calleeRandom] 是 rB。
@visibleForTesting
Future<String> encryptCallAnswer({
  required String sdp,
  required String offerCiphertext,
  required Uint8List calleeRandom,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
  bool supportsVideo = false,
  DateTime? now,
  FixedIv? fixedIv,
}) async {
  requireLength(calleeRandom, kCallSasRandomLength, 'rB ');
  return _encryptSignal(
    type: CallSignalType.answer,
    payload: {
      'sdp': sdp,
      'offer_sha256': base64Encode(callOfferHash(offerCiphertext)),
      'sas_random': base64Encode(calleeRandom),
      if (supportsVideo) 'video': true,
    },
    seq: 0,
    sessionKey: sessionKey,
    callId: callId,
    fromUserId: fromUserId,
    toUserId: toUserId,
    now: now,
    fixedIv: fixedIv,
  );
}

/// 解密 answer。
///
/// [sentOfferCiphertext] 是主叫自己发出的 offer 信令的 `ciphertext`。answer 不是
/// 针对它的，抛 [E2eeContextMismatchException]。
@visibleForTesting
Future<DecryptedCallAnswer> decryptCallAnswer({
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
  return DecryptedCallAnswer(
    sdp: signal.payload.string('sdp'),
    calleeRandom:
        signal.payload.bytes('sas_random', length: kCallSasRandomLength),
    supportsVideo: signal.has('video') && signal.payload.boolean('video'),
  );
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
  FixedIv? fixedIv,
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
      fixedIv: fixedIv,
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

// ============= call_sas =============

/// 主叫揭示 rA。**只能在接受 answer 之后发出**，早发会让承诺失去作用。
@visibleForTesting
Future<String> encryptCallSas({
  required Uint8List callerRandom,
  required Uint8List sessionKey,
  required String callId,
  required int fromUserId,
  required int toUserId,
  DateTime? now,
  FixedIv? fixedIv,
}) async {
  requireLength(callerRandom, kCallSasRandomLength, 'rA ');
  return _encryptSignal(
    type: CallSignalType.sas,
    payload: {'sas_random': base64Encode(callerRandom)},
    seq: 0,
    sessionKey: sessionKey,
    callId: callId,
    fromUserId: fromUserId,
    toUserId: toUserId,
    now: now,
    fixedIv: fixedIv,
  );
}

/// 被叫解密 call_sas 并核对承诺，返回 rA。
///
/// [sasCommitment] 取自 [decryptCallOffer] 的结果。不符抛
/// [E2eeContextMismatchException]（field 为 `sas_commit`），调用方必须挂断。
@visibleForTesting
Future<Uint8List> decryptCallSas({
  required String ciphertext,
  required Uint8List sasCommitment,
  required Uint8List sessionKey,
  required String expectedCallId,
  required int expectedFromUserId,
  required int expectedToUserId,
}) async {
  final signal = await _decryptSignal(
    type: CallSignalType.sas,
    ciphertext: ciphertext,
    sessionKey: sessionKey,
    callId: expectedCallId,
    fromUserId: expectedFromUserId,
    toUserId: expectedToUserId,
  );
  final callerRandom =
      signal.payload.bytes('sas_random', length: kCallSasRandomLength);
  final actual =
      callSasCommitment(callId: expectedCallId, callerRandom: callerRandom);
  if (hexLower(actual) != hexLower(sasCommitment)) {
    throw const E2eeContextMismatchException('sas_commit');
  }
  return callerRandom;
}

/// 主叫对 rA 的承诺：`SHA-256("BT-CALL-COMMIT-v1" | call_id | rA)`。
@visibleForTesting
Uint8List callSasCommitment({
  required String callId,
  required Uint8List callerRandom,
}) {
  _requireCallId(callId);
  requireLength(callerRandom, kCallSasRandomLength, 'rA ');
  return _sha256((CanonicalEncoder()
        ..string(_commitLabel)
        ..string(callId)
        ..bytes(callerRandom))
      .toBytes());
}

// ============= 信令加解密 =============

/// 解析后、尚未认证的信令外层。
class _SignalEnvelope {
  final Uint8List iv;
  final Uint8List ct;
  final int ts;
  final int seq;
  const _SignalEnvelope(this.iv, this.ct, this.ts, this.seq);

  factory _SignalEnvelope.parse(String content) {
    final json = decodeEnvelope(content, version: kCallSignalVersion);
    final ct = json.ciphertext('ct');
    if (ct.length > _maxCiphertextLength) {
      throw const E2eeMalformedException('ct 太长');
    }
    return _SignalEnvelope(
        json.iv(), ct, json.integer('ts'), json.uint32('seq'));
  }
}

class _Signal {
  final int seq;
  final int ts;
  final StrictJson payload;
  final Set<String> _fields;
  const _Signal(this.seq, this.ts, this.payload, this._fields);

  /// 明文里有没有这个字段。可缺省的字段先查这里再按类型取，写成 null 也算有，
  /// 会在取值时被拒绝。
  bool has(String field) => _fields.contains(field);
}

/// ICE 的 seq 从 1 开始，其余固定为 0。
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
  FixedIv? fixedIv,
}) async {
  if (!_seqAllowed(type, seq)) {
    throw const E2eeInvalidInputException('seq 与信令类型不符');
  }
  final ts = (now ?? DateTime.now()).millisecondsSinceEpoch;
  final sealed = await seal(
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
    fixedIv: fixedIv,
    plaintext: utf8.encode(jsonEncode(payload)),
  );
  if (sealed.ciphertext.length > _maxCiphertextLength) {
    throw const E2eeInvalidInputException('信令内容太长');
  }
  return encodeEnvelope({
    'v': kCallSignalVersion,
    'iv': base64Encode(sealed.iv),
    'ct': base64Encode(sealed.ciphertext),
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
  final envelope = _SignalEnvelope.parse(ciphertext);
  final seq = envelope.seq;
  final ts = envelope.ts;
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
    iv: envelope.iv,
    ciphertext: envelope.ct,
  );
  final text = strictUtf8Decode(clear, '明文');
  final payload = StrictJson.parse(text, '明文');
  // 上一行已经确认是 JSON 对象
  final fields = (jsonDecode(text) as Map<String, dynamic>).keys.toSet();
  return _Signal(seq, ts, payload, fields);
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

/// 取 SDP 的 DTLS 指纹，返回 `sha-256 AA:BB:…`（算法名小写，十六进制大写）。
///
/// 必须传实际交给 setLocalDescription / setRemoteDescription 的同一份 SDP。
/// 会话级和各媒体段的指纹规范化、去重后必须恰好一条。没有、多于一条、含 sha-256
/// 以外的算法、或任何一行写法不对，都抛 [E2eeDtlsFingerprintException]：宁可拒绝，
/// 也不能漏掉一条 WebRTC 会接受而这里没看到的指纹。
String parseDtlsFingerprint(String sdp) {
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
  if (found.length != 1) {
    throw const E2eeDtlsFingerprintException('SDP 里的 DTLS 指纹不是恰好一条');
  }
  return found.single;
}

final RegExp _sdpMediaPattern = RegExp(r'^m=\S+ (\d+)(?:/\d+)? ');
final RegExp _sdpBundlePattern = RegExp(r'^a=group:BUNDLE((?: [^ ]+)+)$');
final RegExp _sdpMidPattern = RegExp(r'^a=mid:([^ ]+)$');

/// 要求整份 SDP 的媒体段都在同一个 BUNDLE 里，即全部走同一条 DTLS 连接。
///
/// 音频、视频和数据通道共用一条连接，[parseDtlsFingerprint] 取到的那条指纹和校验
/// emoji 才覆盖得到视频。条件：
/// - 会话级有且只有一行 `a=group:BUNDLE`；
/// - 每个启用的媒体段有且只有一个 `a=mid`，互不相同，并且都列在 BUNDLE 里。
///
/// 被拒绝的媒体段（端口为 0）不要求。端口为 0 但带 `a=bundle-only` 的不是被拒绝，
/// 是只能走 BUNDLE（RFC 8843 第 6 节），照样要求。
/// 不满足抛 [E2eeDtlsFingerprintException]。写法不对的行同样拒绝，不跳过。
void requireSingleBundle(String sdp) {
  Set<String>? bundled;
  final sections = <_SdpSection>[];
  for (var line in sdp.split('\n')) {
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    final lower = line.toLowerCase();
    if (lower.contains('a=group:bundle')) {
      final match = _sdpBundlePattern.firstMatch(line);
      if (match == null || bundled != null || sections.isNotEmpty) {
        throw const E2eeDtlsFingerprintException('BUNDLE 行不是会话级恰好一条');
      }
      bundled = match.group(1)!.trim().split(' ').toSet();
    } else if (line.startsWith('m=')) {
      final match = _sdpMediaPattern.firstMatch(line);
      if (match == null) {
        throw const E2eeDtlsFingerprintException('媒体段写法不对');
      }
      sections.add(_SdpSection(rejected: int.tryParse(match.group(1)!) == 0));
    } else if (lower.contains('a=mid')) {
      final match = _sdpMidPattern.firstMatch(line);
      if (match == null || sections.isEmpty || sections.last.mid != null) {
        throw const E2eeDtlsFingerprintException('mid 行写法不对或重复');
      }
      sections.last.mid = match.group(1);
    } else if (lower.contains('a=bundle-only')) {
      if (line != 'a=bundle-only' || sections.isEmpty) {
        throw const E2eeDtlsFingerprintException('bundle-only 行写法不对');
      }
      sections.last.rejected = false;
    }
  }
  final active = sections.where((s) => !s.rejected).toList();
  if (bundled == null || active.isEmpty) {
    throw const E2eeDtlsFingerprintException('SDP 没有 BUNDLE 或没有媒体段');
  }
  final mids = <String>{};
  for (final section in active) {
    final mid = section.mid;
    if (mid == null || !mids.add(mid) || !bundled.contains(mid)) {
      throw const E2eeDtlsFingerprintException('有媒体段不在 BUNDLE 里');
    }
  }
}

class _SdpSection {
  bool rejected;
  String? mid;
  _SdpSection({required this.rejected});
}

/// 本端和对端的 SDP 都要过：指纹恰好一条，且全部媒体走同一条连接。
void _requireSafeSdp(String sdp) {
  parseDtlsFingerprint(sdp);
  requireSingleBundle(sdp);
}

/// 通话校验码的摘要，布局见文件开头。
///
/// 主叫、被叫分开传，两端都按角色填，不按「本端、对端」填。
/// 主叫发出 call_sas 后、被叫 [decryptCallSas] 通过后，才能计算并显示。
@visibleForTesting
Uint8List callSasDigest({
  required Uint8List sessionKey,
  required String callId,
  required String callerSdp,
  required String calleeSdp,
  required Uint8List callerRandom,
  required Uint8List calleeRandom,
}) {
  requireLength(sessionKey, kE2eeKeyLength, '会话密钥');
  requireLength(callerRandom, kCallSasRandomLength, 'rA ');
  requireLength(calleeRandom, kCallSasRandomLength, 'rB ');
  _requireCallId(callId);
  return _sha256((CanonicalEncoder()
        ..string(_sasLabel)
        ..bytes(sessionKey)
        ..string(callId)
        ..string(parseDtlsFingerprint(callerSdp))
        ..string(parseDtlsFingerprint(calleeSdp))
        ..bytes(callerRandom)
        ..bytes(calleeRandom))
      .toBytes());
}

/// 通话页显示的校验 emoji。参数同 [callSasDigest]。
@visibleForTesting
List<String> callSasEmoji({
  required Uint8List sessionKey,
  required String callId,
  required String callerSdp,
  required String calleeSdp,
  required Uint8List callerRandom,
  required Uint8List calleeRandom,
}) =>
    sasEmojiFromDigest(callSasDigest(
      sessionKey: sessionKey,
      callId: callId,
      callerSdp: callerSdp,
      calleeSdp: calleeSdp,
      callerRandom: callerRandom,
      calleeRandom: calleeRandom,
    ));

Uint8List _sha256(List<int> data) =>
    Uint8List.fromList(crypto.sha256.convert(data).bytes);
