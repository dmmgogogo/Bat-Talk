// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../api_service.dart';

/// 服务器明确拒绝。不带服务器文案和请求内容，可以写日志。
class PairingApiException implements Exception {
  const PairingApiException(this.code);

  final int code;

  static const int codeTooFrequent = 2105;
  static const int codeNotFound = 2307;
  static const int codeStateInvalid = 2308;
  static const int codePasswordNotSet = 2701;

  @override
  String toString() => 'PairingApiException($code)';
}

/// 没有得到服务器的答复，或答复不是约定的格式，可以重试。
/// 不带原异常：DioException 里有请求地址，地址里有会话号。
class PairingNetworkException implements Exception {
  const PairingNetworkException();
}

/// 扫码授权的接口（规格 6.1）。返回值没有核对过，由调用方检查。
class PairingApi {
  const PairingApi();

  /// 新设备：建会话，返回 `pairing_id`、`expires_in`。
  Future<Map<String, dynamic>> createSession() =>
      _call(() => ApiService().post('/pairing/sessions'));

  /// 新设备：查状态，送达后带 `eph_pub_o`、`ciphertext`。
  Future<Map<String, dynamic>> getSession(String id) =>
      _call(() => ApiService().get('/pairing/sessions/$id'));

  /// 新设备：确认收到密文，交出随机数。
  Future<void> received(String id, Uint8List nonce) =>
      _call(() => ApiService().post('/pairing/sessions/$id/received',
          data: {'nonce': base64Encode(nonce)}));

  /// 新设备：已写入本机。
  Future<void> complete(String id, Uint8List confirm) =>
      _call(() => ApiService().post('/pairing/sessions/$id/complete',
          data: {'confirm': base64Encode(confirm)}));

  /// 旧设备：查新设备的名称、类型和状态。
  Future<Map<String, dynamic>> getPeer(String id) =>
      _call(() => ApiService().get('/pairing/sessions/$id/peer'));

  /// 旧设备：交出密文。
  Future<void> submitPayload(
          String id, Uint8List ephemeralPublicKey, Uint8List ciphertext) =>
      _call(() => ApiService().post('/pairing/sessions/$id/payload', data: {
            'eph_pub_o': base64Encode(ephemeralPublicKey),
            'ciphertext': base64Encode(ciphertext),
          }));

  Future<void> cancel(String id) =>
      _call(() => ApiService().post('/pairing/sessions/$id/cancel'));

  Future<Map<String, dynamic>> _call(
      Future<Response<dynamic>> Function() send) async {
    Object? body;
    try {
      body = (await send()).data;
    } on DioException catch (e) {
      body = e.response?.data;
    }
    if (body is! Map || body['code'] is! int) {
      throw const PairingNetworkException();
    }
    if (body['code'] != 200) throw PairingApiException(body['code'] as int);
    final data = body['data'];
    return data is Map<String, dynamic> ? data : const {};
  }
}
