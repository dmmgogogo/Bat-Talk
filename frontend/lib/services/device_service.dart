// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import 'api_service.dart';

/// 登录设备列表里的一项（规格 2.3）。
class LoginDevice {
  /// 旧版设备为空串。
  final String deviceId;

  /// 由那台设备自报，显示前要去掉控制字符。
  final String name;
  final String type;
  final bool isCurrent;
  final bool isOnline;

  /// 旧版客户端，不能单独下线。
  final bool isLegacy;
  final bool authorized;
  final DateTime? lastSeenAt;

  const LoginDevice({
    required this.deviceId,
    required this.name,
    required this.type,
    required this.isCurrent,
    required this.isOnline,
    required this.isLegacy,
    required this.authorized,
    this.lastSeenAt,
  });

  factory LoginDevice.fromJson(Map<String, dynamic> json) => LoginDevice(
        deviceId: json['device_id'] as String? ?? '',
        name: json['device_name'] as String? ?? '',
        type: json['device_type'] as String? ?? '',
        isCurrent: json['is_current'] == true,
        isOnline: json['is_online'] == true,
        isLegacy: json['is_legacy'] == true,
        authorized: json['authorized'] == true,
        lastSeenAt: DateTime.tryParse(json['last_seen_at'] as String? ?? ''),
      );
}

/// 设备管理服务
class DeviceService {
  final ApiService _apiService = ApiService();
  final Logger _logger = createLogger();
  static final DeviceService _instance = DeviceService._internal();

  factory DeviceService() => _instance;
  DeviceService._internal();

  /// 注册设备。服务器按 token 里的设备号定位；升级前的 token 按 [deviceType] 定位。
  ///
  /// [voipToken]、[callPush] 是接来电推送的能力（docs/background-call-ringing-plan.md 4.2）：
  /// null 时服务器保留原来的，空串和 0 是清空。
  Future<Map<String, dynamic>> registerDevice({
    required String deviceId,
    required String deviceType,
    String? deviceName,
    String? pushProvider,
    String? pushToken,
    String? voipToken,
    int? callPush,
  }) async {
    try {
      final payload = <String, dynamic>{
        'device_id': deviceId,
        'device_type': deviceType,
      };
      if (deviceName != null) payload['device_name'] = deviceName;
      if (pushProvider != null) payload['push_provider'] = pushProvider;
      // 空 token 不下发字段：带空值会把库里已有的有效 token 覆盖掉
      if (pushToken != null && pushToken.isNotEmpty) {
        payload['push_token'] = pushToken;
      }
      if (voipToken != null) payload['voip_token'] = voipToken;
      if (callPush != null) payload['call_push'] = callPush;

      final response = await _apiService.post(
        '/devices/register',
        data: payload,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        _logger.i('设备注册成功: ${data['device_id']}');
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '注册失败');
      }
    } on DioException catch (e) {
      _logger.e('设备注册失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 更新推送 token，定位方式同 [registerDevice]
  Future<bool> updatePushToken({
    required String deviceType,
    String? pushProvider,
    required String pushToken,
  }) async {
    try {
      final response = await _apiService.put(
        '/devices/push-token',
        data: {
          'device_type': deviceType,
          'push_provider': pushProvider,
          'push_token': pushToken,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('推送 token 更新成功');
        return true;
      } else {
        throw Exception(response.data['msg'] ?? '更新失败');
      }
    } on DioException catch (e) {
      _logger.e('更新推送 token 失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取用户设备列表
  Future<List<Map<String, dynamic>>> getUserDevices() async {
    try {
      final response = await _apiService.get('/devices/list');

      if (response.data['code'] == 200) {
        final devices = (response.data['data'] as List)
            .map((e) => e as Map<String, dynamic>)
            .toList();
        _logger.i('获取设备列表成功: ${devices.length} 个');
        return devices;
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取设备列表失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 登录设备列表。
  Future<List<LoginDevice>> getLoginDevices() async =>
      (await getUserDevices()).map(LoginDevice.fromJson).toList();

  /// 单独下线一台设备。不能是本机或旧版设备。失败抛异常。
  Future<void> removeDevice(String deviceId) async {
    try {
      final response = await _apiService
          .post('/devices/remove', data: {'device_id': deviceId});
      if (response.data['code'] != 200) {
        throw Exception(response.data['msg'] ?? '下线失败');
      }
      _logger.i('设备已下线');
    } on DioException catch (e) {
      _logger.e('下线设备失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 停用设备（按 device_type 定位，ios / android）。
  /// 只给升级前的 token 用；带设备号的 token 登出时由服务器停用本机那一行。
  Future<bool> deactivateDevice(String deviceType) async {
    try {
      final response =
          await _apiService.post('/devices/$deviceType/deactivate');

      if (response.data['code'] == 200) {
        _logger.i('设备停用成功: $deviceType');
        return true;
      } else {
        throw Exception(response.data['msg'] ?? '停用失败');
      }
    } on DioException catch (e) {
      _logger.e('停用设备失败', error: e);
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
