// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import 'api_service.dart';

class ReportService {
  final ApiService _apiService = ApiService();
  final Logger _logger = createLogger();
  static final ReportService _instance = ReportService._internal();

  factory ReportService() => _instance;
  ReportService._internal();

  /// 提交举报
  Future<void> submitReport({
    required int reportedUserId,
    int? messageId,
    required String reason,
    String description = '',
  }) async {
    try {
      final data = <String, dynamic>{
        'reported_user_id': reportedUserId,
        'reason': reason,
        'description': description,
      };
      if (messageId != null) {
        data['message_id'] = messageId;
      }

      final response = await _apiService.post('/reports/submit', data: data);

      if (response.data['code'] == 200) {
        _logger.i('举报提交成功: reportedUser=$reportedUserId, reason=$reason');
      } else {
        throw Exception(response.data['msg'] ?? '举报提交失败');
      }
    } on DioException catch (e) {
      _logger.e('举报提交失败', error: e);
      rethrow;
    }
  }
}
