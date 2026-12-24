// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 一通电话的信令收发（docs/e2ee-hardening-implementation.md 1.5），不依赖 WebRTC。
///
/// 每通电话一个 [CallSignaling]，格式（明文或密文）在创建时定下，之后不变：
/// 收到另一种格式一律抛 [CallSignalFormatException]，不会退回明文。
/// 顺序由 [CallerCallSession]、[CalleeCallSession] 保证，这里只补 ICE 的序号和去重。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:hive/hive.dart';

import 'e2ee/call_signal_codec.dart';
import 'e2ee/e2ee_exceptions.dart';

/// 每通电话、每个方向最多处理多少个 ICE 候选，超出的忽略。
const int kMaxCallIceSeqs = 512;

/// 等待处理的 ICE 候选最多暂存多少个，超出的丢弃。
const int kMaxPendingCallIce = 128;

/// 已处理的来电记多久。
const Duration kHandledCallIdTtl = Duration(minutes: 15);

/// call_id 的最大长度，超出的来电直接丢弃。
const int kMaxCallIdLength = 64;

/// 被叫接通后等 `call_sas` 多久，还没收到就提示无法核对。
const Duration kCallSasTimeout = Duration(seconds: 5);

/// 通话页显示的安全状态。
enum CallSecurityPhase {
  /// 没有通话，或通话已结束。
  none,

  /// 密文信令，校验码还没有得出。
  pending,

  /// 信令是明文，没有校验码。
  plain,

  /// 可以和对方核对 [CallSecurity.emoji]。
  emojiReady,

  /// 接通后迟迟没收到有效的 `call_sas`。
  sasMissing,
}

class CallSecurity {
  final CallSecurityPhase phase;
  final List<String> emoji;

  const CallSecurity(this.phase, [this.emoji = const []]);
}

/// 收到的信令和这通电话的格式不同（明文和密文混用）。
class CallSignalFormatException implements Exception {
  const CallSignalFormatException();

  @override
  String toString() => '信令格式与本通电话不一致';
}

/// 明文信令是 JSON 对象，密文信令是 Base64，不含 `{`。其余内容按密文处理。
bool isPlainCallSignal(String content) => content.trimLeft().startsWith('{');

class CallSignaling {
  final bool encrypted;
  final bool isOutgoing;
  final int localUserId;
  final int remoteUserId;

  /// 主叫密文通话在 [useSessionKey] 之后才是最终的 call_id。
  String get callId => _callId;
  String _callId;

  /// 密文来电解密时用的对方公钥指纹。
  final String? contactFingerprint;

  Uint8List? _sessionKey;
  CallerCallSession? _caller;
  final CalleeCallSession? _callee;
  final String? _plainOffer;

  bool _plainOfferCreated = false;
  bool _answerAccepted = false;
  CallMedia _outgoingMedia = CallMedia.voice;
  int _lastIceSeq = 0;
  final Set<int> _seenIceSeqs = {};

  CallSignaling.outgoing({
    required this.encrypted,
    required this.localUserId,
    required this.remoteUserId,
    required String callId,
  })  : isOutgoing = true,
        _callId = callId,
        contactFingerprint = null,
        _callee = null,
        _plainOffer = null;

  CallSignaling.incomingPlain({
    required this.localUserId,
    required this.remoteUserId,
    required String callId,
    required String offer,
  })  : encrypted = false,
        isOutgoing = false,
        _callId = callId,
        contactFingerprint = null,
        _callee = null,
        _plainOffer = offer;

  /// [session] 已经通过解密和时间检查。
  CallSignaling.incomingEncrypted({
    required CalleeCallSession session,
    required Uint8List sessionKey,
    required this.contactFingerprint,
  })  : encrypted = true,
        isOutgoing = false,
        localUserId = session.calleeUserId,
        remoteUserId = session.callerUserId,
        _callId = session.callId,
        _sessionKey = Uint8List.fromList(sessionKey),
        _callee = session,
        _plainOffer = null;

  /// 主叫密文通话取到会话密钥后调用，call_id 从这里开始确定。
  void useSessionKey(Uint8List sessionKey) {
    final caller = _caller = CallerCallSession(
      sessionKey: sessionKey,
      callerUserId: localUserId,
      calleeUserId: remoteUserId,
    );
    _sessionKey = Uint8List.fromList(sessionKey);
    _callId = caller.callId;
  }

  // ============= offer / answer =============

  /// [sdp] 必须是交给 setLocalDescription 的那一份，下同。
  ///
  /// 视频只存在于密文通话里，明文通话传 [CallMedia.video] 抛
  /// [E2eeCallStateException]，不会悄悄变成明文视频。
  Future<String> createOffer(String sdp,
      {CallMedia media = CallMedia.voice}) async {
    _requireEncryptedFor(media == CallMedia.video);
    if (encrypted) {
      final content = await _caller!.createOffer(sdp, media: media);
      _outgoingMedia = media;
      return content;
    }
    _plainOfferCreated = true;
    return jsonEncode({'sdp': sdp, 'type': 'offer'});
  }

  /// 来电里要交给 setRemoteDescription 的 SDP。
  String get offerSdp =>
      encrypted ? _callee!.callerSdp : _plainSdp(_plainOffer!);

  /// 主叫拨的是语音还是视频。来电取自 offer，拨出的在 [createOffer] 之后才有。
  CallMedia get media => _callee?.media ?? _outgoingMedia;

  /// [supportsVideo] 告诉主叫本机支持视频控制通道，只能用于密文通话。
  Future<String> createAnswer(String sdp, {bool supportsVideo = false}) async {
    _requireEncryptedFor(supportsVideo);
    return encrypted
        ? await _callee!.createAnswer(sdp, supportsVideo: supportsVideo)
        : jsonEncode({'sdp': sdp, 'type': 'answer'});
  }

  /// 被叫的 answer 是否声明支持视频控制通道，[acceptAnswer] 成功之前为 false。
  /// 只对主叫有意义。为 false 时不能把摄像头轨挂到发送端。
  bool get answerSupportsVideo => _caller?.peerSupportsVideo ?? false;

  /// 接受 answer，返回要交给 setRemoteDescription 的 SDP。只成功一次，
  /// 重复或顺序不对抛 [E2eeCallStateException]。
  Future<String> acceptAnswer(String content) async {
    if (_answerAccepted || (!encrypted && !_plainOfferCreated)) {
      throw const E2eeCallStateException('现在不能接受 answer');
    }
    _requireFormat(content);
    final sdp =
        encrypted ? await _caller!.acceptAnswer(content) : _plainSdp(content);
    _answerAccepted = true;
    return sdp;
  }

  // ============= 校验码（仅密文通话） =============

  Future<String> createSasReveal() => _caller!.createSasReveal();

  Future<void> acceptSas(String content) async {
    final callee = _callee;
    if (callee == null) {
      throw const E2eeCallStateException('这通电话不接受 call_sas');
    }
    _requireFormat(content);
    await callee.acceptSas(content);
  }

  List<String> get emoji => isOutgoing ? _caller!.emoji : _callee!.emoji;

  // ============= ICE =============

  Future<String> sealIce(CallIceCandidate candidate) async {
    if (!encrypted) {
      return jsonEncode({
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    }
    return encryptCallIce(
      candidate: candidate,
      seq: ++_lastIceSeq,
      sessionKey: _sessionKey!,
      callId: callId,
      fromUserId: localUserId,
      toUserId: remoteUserId,
    );
  }

  /// 重复的、超出 [kMaxCallIceSeqs] 的返回 null。
  Future<CallIceCandidate?> openIce(String content) async {
    _requireFormat(content);
    if (!encrypted) {
      final json = jsonDecode(content) as Map<String, dynamic>;
      return CallIceCandidate(
        candidate: json['candidate'] as String,
        sdpMid: json['sdpMid'] as String?,
        sdpMLineIndex: (json['sdpMLineIndex'] as num?)?.toInt(),
      );
    }
    final key = _sessionKey;
    if (key == null) throw const E2eeCallStateException('还没有会话密钥');
    final ice = await decryptCallIce(
      ciphertext: content,
      sessionKey: key,
      expectedCallId: callId,
      expectedFromUserId: remoteUserId,
      expectedToUserId: localUserId,
    );
    // 认证通过才占序号，伪造的信令不能挤掉真的
    if (_seenIceSeqs.length >= kMaxCallIceSeqs || !_seenIceSeqs.add(ice.seq)) {
      return null;
    }
    return ice.candidate;
  }

  void _requireEncryptedFor(bool video) {
    if (video && !encrypted) {
      throw const E2eeCallStateException('明文通话不支持视频');
    }
  }

  void _requireFormat(String content) {
    if (isPlainCallSignal(content) == encrypted) {
      throw const CallSignalFormatException();
    }
  }

  static String _plainSdp(String content) =>
      (jsonDecode(content) as Map<String, dynamic>)['sdp'] as String;
}

/// 正在解密的来电。期间到的 ICE 先原样存着，对方挂断则作废。
class OpeningOffer {
  final int fromUserId;
  final String callId;
  final List<String> pendingIce = [];
  bool cancelled = false;

  OpeningOffer(this.fromUserId, this.callId);

  void addIce(String content) {
    if (pendingIce.length < kMaxPendingCallIce) pendingIce.add(content);
  }
}

/// 已处理的来电，落盘保存 [kHandledCallIdTtl]，重放的 offer 不再响铃。
/// 只记认证通过的，其余用 [RecentOfferMemory]。
/// 按发送者区分，别人猜到 call_id 也占不掉。
class HandledCallLog {
  /// 条数上限，防止有人用大量来电把记录撑大。满了去掉最旧的。
  static const int maxEntries = 512;

  final Box Function() _box;

  /// 当前账号的存储前缀，每次现取，切换账号后互不影响。
  final String Function() _storagePrefix;

  HandledCallLog({
    required Box Function() box,
    required String Function() storagePrefix,
  })  : _box = box,
        _storagePrefix = storagePrefix;

  String get _key => '${_storagePrefix()}handled_call_ids';

  bool contains(int fromUserId, String callId) =>
      _read().containsKey('$fromUserId|$callId');

  /// 调用返回时内存里已经生效，返回的 Future 只表示落盘完成。
  Future<void> add(int fromUserId, String callId) {
    final entries = _read();
    entries['$fromUserId|$callId'] = DateTime.now().millisecondsSinceEpoch;
    while (entries.length > maxEntries) {
      entries.remove(entries.keys.first);
    }
    return _box().put(_key, jsonEncode(entries));
  }

  /// 登录或启动时清一次过期的，之后没有来电也不会一直留着。
  Future<void> purgeExpired() async {
    final raw = _box().get(_key);
    if (raw == null) return;
    final entries = _read();
    if (entries.isEmpty) {
      await _box().delete(_key);
    } else if (jsonEncode(entries) != raw) {
      await _box().put(_key, jsonEncode(entries));
    }
  }

  /// 去掉过期的。读不出来按空记录处理。
  Map<String, int> _read() {
    final raw = _box().get(_key);
    if (raw is! String) return {};
    try {
      final oldest = DateTime.now().millisecondsSinceEpoch -
          kHandledCallIdTtl.inMilliseconds;
      return (jsonDecode(raw) as Map).cast<String, int>().map(MapEntry.new)
        ..removeWhere((_, handledAt) => handledAt < oldest);
    } catch (_) {
      return {};
    }
  }
}

/// 没有认证过的来电（明文、忙线时没解密的、解不开的）只在内存里去重。
/// 每个发送者单独限额，谁也挤不掉别人的记录，也不会写进存储。
class RecentOfferMemory {
  static const int maxPerSender = 16;
  static const int maxSenders = 64;

  final Map<String, Map<String, DateTime>> _bySender = {};

  /// [sender] 要带上本机账号，切换账号后互不影响。
  bool contains(String sender, String callId) {
    final at = _bySender[sender]?[callId];
    return at != null && DateTime.now().difference(at) < kHandledCallIdTtl;
  }

  void add(String sender, String callId) {
    // 重新放到末尾，满了先去掉最久没来电的发送者
    final calls = _bySender.remove(sender) ?? {};
    _bySender[sender] = calls;
    calls[callId] = DateTime.now();
    if (calls.length > maxPerSender) calls.remove(calls.keys.first);
    if (_bySender.length > maxSenders) _bySender.remove(_bySender.keys.first);
  }
}
