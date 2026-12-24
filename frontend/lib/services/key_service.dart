// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import 'api_service.dart';
import 'local_store.dart';

/// 上传身份公钥失败。[code] 是后端业务错误码，网络失败时为 null。
class IdentityKeyUploadException implements Exception {
  /// 与 backend/conf/error_code.go 一致
  static const int codeTooFrequent = 2105;
  static const int codeConflict = 2304;
  static const int codePasswordNotSet = 2701;
  static const int codePasswordIncorrect = 2702;
  static const int codePasswordRequired = 2704;

  final int? code;
  final String message;

  const IdentityKeyUploadException(this.code, this.message);

  @override
  String toString() => message;
}

/// 公钥记录同步接口返回的业务错误。
class RecordSyncException implements Exception {
  /// 与 backend/conf/error_code.go 一致
  static const int codeIdentityConflict = 2304;
  static const int codeVersionConflict = 2306;

  final int? code;
  final String message;

  const RecordSyncException(this.code, this.message);

  @override
  String toString() => message;
}

/// 密钥管理服务（Signal Protocol 密钥）
class KeyService {
  final ApiService _apiService = ApiService();
  final Logger _logger = createLogger();
  static final KeyService _instance = KeyService._internal();

  factory KeyService() => _instance;
  KeyService._internal();

  /// 上传身份密钥，返回响应的 data（重置成功时带新 token）。
  ///
  /// [expectedFingerprint] 是服务器当前的指纹，没有钥时传空串。必须传：
  /// 缺省会被后端当成旧版客户端，可能直接覆盖服务器上的公钥。
  /// [password] 只在 [resetIdentity] 时需要，不得写日志或落盘。
  /// 失败抛 [IdentityKeyUploadException]。
  Future<Map<String, dynamic>> uploadIdentityKey({
    required String deviceId,
    required int registrationId,
    required String identityKey,
    required String expectedFingerprint,
    bool resetIdentity = false,
    String? password,
  }) async {
    try {
      final response = await _apiService.post(
        '/keys/identity',
        data: {
          'device_id': deviceId,
          'registration_id': registrationId,
          'identity_key': identityKey,
          'expected_fingerprint': expectedFingerprint,
          if (resetIdentity) 'reset_identity': true,
          if (resetIdentity) 'password': password ?? '',
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('身份密钥上传成功');
        final data = response.data['data'];
        return data is Map ? Map<String, dynamic>.from(data) : {};
      } else {
        throw IdentityKeyUploadException(
            (response.data['code'] as num?)?.toInt(),
            response.data['msg']?.toString() ?? '上传失败');
      }
    } on DioException catch (e) {
      _logger.e('上传身份密钥失败', error: e);
      final data = e.response?.data;
      final code = data is Map ? data['code'] : null;
      throw IdentityKeyUploadException(
          code is num ? code.toInt() : null, _handleError(e));
    }
  }

  /// 批量上传 PreKeys
  Future<Map<String, dynamic>> uploadPreKeys({
    required String deviceId,
    required List<Map<String, dynamic>> preKeys,
  }) async {
    try {
      final response = await _apiService.post(
        '/keys/prekeys',
        data: {
          'device_id': deviceId,
          'prekeys': preKeys,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        _logger.i('PreKeys 上传成功: ${data['uploaded_count']} 个');
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '上传失败');
      }
    } on DioException catch (e) {
      _logger.e('上传 PreKeys 失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 上传签名 PreKey
  Future<bool> uploadSignedPreKey({
    required String deviceId,
    required Map<String, dynamic> signedPreKey,
  }) async {
    try {
      final response = await _apiService.post(
        '/keys/signed-prekey',
        data: {
          'device_id': deviceId,
          'signed_prekey': signedPreKey,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('签名 PreKey 上传成功');
        return true;
      } else {
        throw Exception(response.data['msg'] ?? '上传失败');
      }
    } on DioException catch (e) {
      _logger.e('上传签名 PreKey 失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 按指纹查询身份密钥（支持历史密钥）
  Future<String> getIdentityKeyByFingerprint(
    int contactUserId, {
    required String fingerprint,
  }) async {
    try {
      final response = await _apiService.get(
        '/keys/identity-by-fp/$contactUserId',
        queryParameters: {'fp': fingerprint},
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        _logger.i('按指纹获取密钥成功: user=$contactUserId, fp=$fingerprint');
        return data['identity_key'] as String;
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('按指纹获取密钥失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 批量查联系人当前的身份公钥，一次最多 100 个，不消耗 PreKey。
  /// 没有公钥的、与我没有关系的和我自己都不在结果里。
  Future<Map<int, String>> lookupIdentityKeys(List<int> userIds) async {
    try {
      final response = await _apiService
          .post('/keys/identity/lookup', data: {'user_ids': userIds});
      if (response.data['code'] == 200) {
        final keys = response.data['data']['keys'] as List;
        return {
          for (final item in keys)
            (item['user_id'] as num).toInt(): item['identity_key'] as String,
        };
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('查询身份公钥失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取同步的公钥记录。没有时 version 为 0，其余为空串。
  Future<({int version, String identityFp, String blob})>
      getRecordSync() async {
    final data =
        await _recordSyncData(() => _apiService.get('/keys/record-sync'));
    return (
      version: (data['version'] as num).toInt(),
      identityFp: data['identity_fp'] as String,
      blob: data['blob'] as String,
    );
  }

  /// 上传同步的公钥记录。服务器当前版本不是 [baseVersion] 时抛
  /// [RecordSyncException]，错误码为 [RecordSyncException.codeVersionConflict]。
  Future<void> putRecordSync({
    required int baseVersion,
    required int version,
    required String identityFp,
    required String blob,
  }) =>
      _recordSyncData(() => _apiService.put('/keys/record-sync', data: {
            'base_version': baseVersion,
            'version': version,
            'identity_fp': identityFp,
            'blob': blob,
          }));

  Future<Map<String, dynamic>> _recordSyncData(
      Future<Response> Function() request) async {
    dynamic body;
    try {
      body = (await request()).data;
    } on DioException catch (e) {
      body = e.response?.data;
      if (body is! Map) throw Exception(_handleError(e));
    }
    if (body['code'] != 200) {
      throw RecordSyncException(
          (body['code'] as num?)?.toInt(), body['msg']?.toString() ?? '');
    }
    return Map<String, dynamic>.from(body['data'] as Map);
  }

  /// 查询密钥状态
  Future<Map<String, dynamic>> getKeyStatus({String? deviceId}) async {
    try {
      final response = await _apiService.get(
        '/keys/status',
        queryParameters: deviceId != null ? {'device_id': deviceId} : null,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        _logger.i('密钥状态: PreKeys 剩余 ${data['remaining_prekeys']} 个');
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取密钥状态失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 保存密钥到本地（按 userId 隔离）
  Future<void> saveKeysLocally({
    required int userId,
    required String identityKeyPair,
    required int registrationId,
    required String deviceId,
  }) async {
    final box = await LocalStore.openBox(AppConfig.keysBox);
    final prefix = 'u${userId}_';
    await box.put('${prefix}identity_key_pair', identityKeyPair);
    await box.put('${prefix}registration_id', registrationId);
    await box.put('${prefix}device_id', deviceId);
    _logger.i('密钥已保存到本地 (user=$userId)');
  }

  /// 从本地获取密钥（按 userId 隔离）
  Future<Map<String, dynamic>?> getLocalKeys({required int userId}) async {
    final box = await LocalStore.openBox(AppConfig.keysBox);
    final prefix = 'u${userId}_';
    final identityKeyPair = box.get('${prefix}identity_key_pair');
    final registrationId = box.get('${prefix}registration_id');
    final deviceId = box.get('${prefix}device_id');

    if (identityKeyPair == null) {
      return null;
    }

    return {
      'identity_key_pair': identityKeyPair,
      'registration_id': registrationId,
      'device_id': deviceId,
    };
  }

  /// 错误处理
  String _handleError(DioException e) {
    if (e.response != null) {
      final data = e.response?.data;
      if (data is Map && data.containsKey('msg')) {
        return data['msg'];
      }
      return '请求失败: ${e.response?.statusCode}';
    } else {
      return '网络错误';
    }
  }
}
