// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:logger/logger.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';
import 'api_service.dart';

class CallDiagnosticsService {
  final ApiService _apiService = ApiService();
  final Logger _logger = createLogger();

  static final CallDiagnosticsService _instance =
      CallDiagnosticsService._internal();
  factory CallDiagnosticsService() => _instance;
  CallDiagnosticsService._internal();

  static const int _maxQueueSize = 400;
  static const int _maxBatchSize = 30;
  static const Duration _flushInterval = Duration(seconds: 5);
  static const double _successSampleRate = 0.1;

  final Random _random = Random();
  final List<Map<String, dynamic>> _queue = <Map<String, dynamic>>[];
  final Map<String, bool> _sampledCalls = <String, bool>{};
  final Set<String> _failedCalls = <String>{};

  Timer? _flushTimer;
  bool _isFlushing = false;
  bool _uploadDisabled = false;
  bool _uploadDisabledLogged = false;

  String get _os => kIsWeb ? 'web' : Platform.operatingSystem;
  String get _osVersion => kIsWeb ? 'web' : Platform.operatingSystemVersion;

  void startCallSession({
    required String callId,
    required String direction,
    int? remoteUserId,
    String? networkType,
    String? publicIpHint,
  }) {
    _sampledCalls.putIfAbsent(
      callId,
      () => _random.nextDouble() < _successSampleRate,
    );

    record(
      callId: callId,
      event: 'call_session_started',
      stage: 'call_setup',
      important: true,
      networkType: networkType,
      publicIpHint: publicIpHint,
      payload: {
        'direction': direction,
        'remote_user_id': remoteUserId,
        'sampled': _sampledCalls[callId],
      },
    );
  }

  void markCallFailed(String callId, {String? reason}) {
    _failedCalls.add(callId);
    record(
      callId: callId,
      event: 'call_marked_failed',
      stage: 'call_end',
      important: true,
      payload: {'reason': reason},
    );
  }

  void endCallSession({
    required String callId,
    required String result,
    required Map<String, dynamic> summary,
  }) {
    if (result != 'success') {
      _failedCalls.add(callId);
    }

    record(
      callId: callId,
      event: 'call_session_ended',
      stage: 'call_end',
      important: true,
      payload: {
        'result': result,
        ...summary,
      },
    );

    unawaited(_flush());
  }

  void record({
    required String callId,
    required String event,
    required String stage,
    bool important = false,
    String? networkType,
    String? publicIpHint,
    Map<String, dynamic>? payload,
  }) {
    if (!_shouldUpload(callId, important: important)) {
      return;
    }

    final eventData = <String, dynamic>{
      'call_id': callId,
      'event': event,
      'stage': stage,
      'ts_ms': DateTime.now().millisecondsSinceEpoch,
      'app_version': AppConfig.appVersion,
      'device_id': AppConfig.defaultDeviceId,
      'device_model': _buildDeviceModel(),
      'os': _os,
      'os_version': _osVersion,
      'network_type': networkType ?? 'unknown',
      'public_ip_hint': publicIpHint,
      'payload': payload ?? <String, dynamic>{},
    };

    _queue.add(eventData);
    if (_queue.length > _maxQueueSize) {
      _queue.removeRange(0, _queue.length - _maxQueueSize);
    }

    _startFlushTimer();
    if (important || _queue.length >= _maxBatchSize) {
      unawaited(_flush());
    }
  }

  Future<void> flushNow() async {
    await _flush();
  }

  String _buildDeviceModel() {
    if (kIsWeb) return 'web';
    return '${Platform.operatingSystem}-${Platform.localeName}';
  }

  bool _shouldUpload(String callId, {required bool important}) {
    if (important || _failedCalls.contains(callId)) {
      return true;
    }
    return _sampledCalls[callId] ?? true;
  }

  void _startFlushTimer() {
    _flushTimer ??= Timer.periodic(_flushInterval, (_) {
      unawaited(_flush());
    });
  }

  Future<void> _flush() async {
    if (_isFlushing || _queue.isEmpty || _uploadDisabled) return;
    _isFlushing = true;

    try {
      while (_queue.isNotEmpty) {
        final count =
            _queue.length >= _maxBatchSize ? _maxBatchSize : _queue.length;
        final batch = _queue.sublist(0, count);

        try {
          await _apiService.post(
            '/call/diag',
            data: {
              'session_id': DateTime.now().millisecondsSinceEpoch.toString(),
              'events': batch,
            },
          );
          _queue.removeRange(0, count);
        } on DioException catch (e) {
          if (e.response?.statusCode == 404) {
            _uploadDisabled = true;
            _queue.clear();
            _flushTimer?.cancel();
            _flushTimer = null;
            if (!_uploadDisabledLogged) {
              _uploadDisabledLogged = true;
              _logger.w('[CallDiag] 服务端未开启 /api/v1/call/diag（404），已停止诊断上传');
            }
            break;
          }
          _logger.w('[CallDiag] 批量上传失败，稍后重试: $e');
          break;
        } catch (e) {
          _logger.w('[CallDiag] 批量上传失败，稍后重试: $e');
          break;
        }
      }
    } finally {
      _isFlushing = false;
      if (_queue.isEmpty) {
        _flushTimer?.cancel();
        _flushTimer = null;
      }
    }
  }
}
