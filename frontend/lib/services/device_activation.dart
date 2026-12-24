// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../utils/debug_log_buffer.dart';
import 'api_service.dart';
import 'auth_service.dart';
import 'device_identity.dart';
import 'e2ee/canonical_encoder.dart';
import 'signal_protocol_service.dart';

/// 待授权设备转正的结果。
enum DeviceActivationResult {
  /// 已换成正式 token。
  activated,

  /// 服务器返回 ACTIVATE_FAILED（2205）：本机的钥不是账号当前的钥，按 identityMismatch 处理。
  rejected,

  /// 没有得出结论（网络失败、服务器出错、响应不对），可以重试。
  unavailable,
}

const String _activateLabel = 'BT-ACT-v1';

/// 计算转正证明（规格 1.5）。与后端 activateProof 逐字节一致，
/// 共用测试向量 backend/controllers/api/testdata/activate_vectors.json。
///
/// [challengeId] 是传输用的十六进制串，[fingerprint] 是本机公钥的指纹。
/// X25519 的结果全零（[serverPub] 是低阶点）时抛 [FormatException]，不产生证明。
Future<Uint8List> computeActivationProof({
  required List<int> identityPrivateKey,
  required int userId,
  required String deviceId,
  required String challengeId,
  required Uint8List serverPub,
  required Uint8List nonce,
  required String fingerprint,
}) async {
  final info = CanonicalEncoder()
    ..string(_activateLabel)
    ..uint64(userId)
    ..string(deviceId);
  final message = CanonicalEncoder()
    ..string(challengeId)
    ..fixed(serverPub, 32)
    ..fixed(nonce, 32)
    ..string(fingerprint);

  final x25519 = X25519();
  final shared = await x25519.sharedSecretKey(
    keyPair: await x25519.newKeyPairFromSeed(identityPrivateKey),
    remotePublicKey: SimplePublicKey(serverPub, type: KeyPairType.x25519),
  );
  final dh = await shared.extractBytes();
  if (dh.every((b) => b == 0)) {
    throw const FormatException('X25519 结果全零');
  }
  final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: SecretKey(dh),
    nonce: const <int>[],
    info: info.toBytes(),
  );
  final mac =
      await Hmac.sha256().calculateMac(message.toBytes(), secretKey: key);
  return Uint8List.fromList(mac.bytes);
}

/// 用本机身份私钥回答服务器的挑战，把待授权 token 换成正式的（规格 1.5、6.7）。
///
/// 只由登录闸门调用（它负责核对账号、处理结果）。不抛异常。
class DeviceActivation {
  static const int _codeActivateFailed = 2205;
  static const Duration _requestTimeout = Duration(seconds: 10);

  /// 挑战 60 秒过期，过期也返回 2205。App 中途被挂起过就不能据此认定钥不对。
  static const Duration _challengeSafeAge = Duration(seconds: 45);

  final _logger = createLogger();

  Future<DeviceActivationResult> activate() async {
    if (AuthSession.isAuthorized) return DeviceActivationResult.activated;
    try {
      return await _activate();
    } catch (e) {
      _logger.w('设备转正没有完成: $e');
      // 期间会话可能已被别处换成正式的
      return AuthSession.token.isNotEmpty && AuthSession.isAuthorized
          ? DeviceActivationResult.activated
          : DeviceActivationResult.unavailable;
    }
  }

  Future<DeviceActivationResult> _activate() async {
    final signal = SignalProtocolService();
    final userId = signal.currentUserId;
    final fingerprint = signal.localIdentityFingerprint();
    if (userId == null || fingerprint == null) {
      throw StateError('本机没有身份钥');
    }
    final replacing = AuthSession.refreshToken;
    // 服务器用 token 里的设备号计算，不能用 installId()
    final deviceId = AuthSession.deviceId;

    final startedAt = DateTime.now();
    final challenge = _data(await _post('/auth/activate/challenge'));
    final challengeId = challenge['challenge_id'] as String;
    final keyPair = await signal.loadKeyPair();
    final proof = await computeActivationProof(
      identityPrivateKey: await keyPair.extractPrivateKeyBytes(),
      userId: userId,
      deviceId: deviceId,
      challengeId: challengeId,
      serverPub: base64Decode(challenge['server_pub'] as String),
      nonce: base64Decode(challenge['nonce'] as String),
      fingerprint: fingerprint,
    );

    final reply = await _post('/auth/activate',
        data: {'challenge_id': challengeId, 'proof': base64Encode(proof)});
    if (reply['code'] == _codeActivateFailed) {
      final age = DateTime.now().difference(startedAt);
      if (age > _challengeSafeAge) throw StateError('挑战可能已过期');
      return DeviceActivationResult.rejected;
    }
    final session = _data(reply);
    if (session['device_id'] != deviceId ||
        session['auth_state'] != AuthSession.stateFull) {
      throw const FormatException('转正响应不是本机的正式会话');
    }
    if (!await AuthService().replaceSession(session, replacing)) {
      throw StateError('转正期间登录态已变化');
    }
    return DeviceActivationResult.activated;
  }

  Future<Map> _post(String path, {Object? data}) async {
    final response =
        await ApiService().post(path, data: data).timeout(_requestTimeout);
    return response.data as Map;
  }

  Map _data(Map reply) {
    if (reply['code'] != 200) {
      throw StateError('服务器返回 ${reply['code']}');
    }
    return reply['data'] as Map;
  }
}
