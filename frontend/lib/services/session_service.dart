// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import 'api_service.dart';

/// Session 会话管理服务
class SessionService {
  final ApiService _apiService = ApiService();
  final Logger _logger = createLogger();
  static final SessionService _instance = SessionService._internal();

  factory SessionService() => _instance;
  SessionService._internal();

  /// 创建 Session（X3DH 密钥协商）
  Future<Map<String, dynamic>> createSession({
    required int contactUserId,
    required String contactDeviceId,
    required String sessionData,
  }) async {
    try {
      final response = await _apiService.post(
        '/sessions/create',
        data: {
          'contact_user_id': contactUserId,
          'contact_device_id': contactDeviceId,
          'session_data': sessionData,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        _logger.i('Session 创建成功: ${data['session_id']}');
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '创建失败');
      }
    } on DioException catch (e) {
      _logger.e('创建 Session 失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取 Session
  Future<Map<String, dynamic>?> getSession({
    required int contactUserId,
    String? contactDeviceId,
  }) async {
    try {
      final queryParams = <String, dynamic>{'contact_user_id': contactUserId};
      if (contactDeviceId != null) {
        queryParams['contact_device_id'] = contactDeviceId;
      }

      final response = await _apiService.get(
        '/sessions/get',
        queryParameters: queryParams,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        if (data['exists']) {
          _logger.i('获取 Session 成功');
          return data['session'];
        } else {
          _logger.i('Session 不存在');
          return null;
        }
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取 Session 失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 更新 Session 状态
  Future<bool> updateSession({
    required int sessionId,
    required String sessionData,
  }) async {
    try {
      final response = await _apiService.put(
        '/sessions/update',
        data: {
          'session_id': sessionId,
          'session_data': sessionData,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('Session 更新成功');
        return true;
      } else {
        throw Exception(response.data['msg'] ?? '更新失败');
      }
    } on DioException catch (e) {
      _logger.e('更新 Session 失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 删除 Session
  Future<bool> deleteSession({
    required int contactUserId,
    String? contactDeviceId,
  }) async {
    try {
      final response = await _apiService.post(
        '/sessions/delete',
        data: {
          'contact_user_id': contactUserId,
          'contact_device_id': contactDeviceId ?? AppConfig.defaultDeviceId,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('Session 删除成功');
        return true;
      } else {
        throw Exception(response.data['msg'] ?? '删除失败');
      }
    } on DioException catch (e) {
      _logger.e('删除 Session 失败', error: e);
      throw Exception(_handleError(e));
    }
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
