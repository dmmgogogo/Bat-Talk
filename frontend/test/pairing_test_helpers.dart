// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bat_talk/services/pairing/pairing_api.dart';
import 'package:bat_talk/services/pairing/pairing_codec.dart';
import 'package:bat_talk/services/pairing/pairing_local.dart';

/// 与后端状态机一致的假服务器。[tamper] 可以改掉每一次的答复。
class FakePairingServer extends PairingApi {
  FakePairingServer(this.now);

  final DateTime Function() now;
  final Map<String, Map<String, dynamic>> sessions = {};
  final Map<String, DateTime> _expiry = {};
  final List<String> calls = [];
  int _next = 0;

  String deviceName = 'iPhone';
  Map<String, dynamic> Function(String call, Map<String, dynamic> reply)?
      tamper;

  /// 返回要抛出的异常。[handled] 表示服务器已经处理、只是答复丢了。
  Object? Function(String call, bool handled)? failure;

  String get lastId => 'a' * 24 + _next.toString().padLeft(8, '0');

  Future<Map<String, dynamic>> _run(
      String call, Map<String, dynamic> Function() action) async {
    calls.add(call);
    await Future<void>.delayed(Duration.zero);
    if (failure?.call(call, false) case final error?) throw error;
    final reply = action();
    if (failure?.call(call, true) case final error?) throw error;
    return tamper?.call(call, reply) ?? reply;
  }

  Map<String, dynamic> _find(String id) {
    final session = sessions[id];
    if (session == null || !now().isBefore(_expiry[id]!)) {
      throw const PairingApiException(PairingApiException.codeNotFound);
    }
    return session;
  }

  Map<String, dynamic> _advance(String id, String from, String to,
      int? ttl, Map<String, String> fields) {
    final session = _find(id);
    if (session['status'] != from) {
      throw const PairingApiException(PairingApiException.codeStateInvalid);
    }
    session
      ..['status'] = to
      ..addAll(fields);
    if (ttl != null) _expiry[id] = now().add(Duration(seconds: ttl));
    return {'status': to};
  }

  @override
  Future<Map<String, dynamic>> createSession() => _run('create', () {
        sessions.remove(lastId);
        _next++;
        sessions[lastId] = {'status': 'waiting'};
        _expiry[lastId] = now().add(const Duration(seconds: 120));
        return {'pairing_id': lastId, 'expires_in': 120};
      });

  @override
  Future<Map<String, dynamic>> getSession(String id) =>
      _run('get', () => Map.of(_find(id)));

  @override
  Future<void> received(String id, Uint8List nonce) => _run(
      'received',
      () => _advance(id, 'delivered', 'acknowledged', null,
          {'nonce': base64Encode(nonce)}));

  @override
  Future<void> complete(String id, Uint8List confirm) => _run(
      'complete',
      () => _advance(id, 'acknowledged', 'done', 60,
          {'confirm': base64Encode(confirm)}));

  @override
  Future<Map<String, dynamic>> getPeer(String id) => _run('peer', () {
        final session = _find(id);
        return {
          'device_name': deviceName,
          'device_type': 'ios',
          'status': session['status'],
          'nonce': session['nonce'] ?? '',
          'confirm': session['confirm'] ?? '',
        };
      });

  @override
  Future<void> submitPayload(
          String id, Uint8List ephemeralPublicKey, Uint8List ciphertext) =>
      _run(
          'payload',
          () => _advance(id, 'waiting', 'delivered', 120, {
                'eph_pub_o': base64Encode(ephemeralPublicKey),
                'ciphertext': base64Encode(ciphertext),
              }));

  @override
  Future<void> cancel(String id) => _run('cancel', () {
        _find(id);
        sessions.remove(id);
        return {'status': 'cancelled'};
      });
}

/// 假的本机状态。[real] 不为空时写入走真实实现。
class FakePairingLocal extends PairingLocal {
  FakePairingLocal({this.uid = 1, this.payload, this.fingerprint, this.real});

  int? uid;
  PairingPayload Function()? payload;
  String? fingerprint;
  PairingLocal? real;
  bool ready = true;
  bool offline = false;
  int imports = 0;
  Future<void> Function()? onImport;
  void Function()? onFingerprint;

  @override
  int? get userId => uid;

  @override
  bool get canAuthorize => uid != null && ready;

  @override
  Future<String?> serverFingerprint() async {
    onFingerprint?.call();
    if (offline) throw Exception('offline');
    return fingerprint;
  }

  @override
  Future<PairingPayload> exportPayload() async => payload!();

  @override
  Future<void> importPayload(PairingPayload payload,
      {required int userId,
      required Future<String?> Function() fetchServerFingerprint}) async {
    await onImport?.call();
    if (real case final local?) {
      await local.importPayload(payload,
          userId: userId, fetchServerFingerprint: fetchServerFingerprint);
    } else {
      await fetchServerFingerprint();
    }
    imports++;
  }
}
