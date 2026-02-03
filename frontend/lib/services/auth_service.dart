import 'package:dio/dio.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../config/app_config.dart';
import '../models/user_model.dart';
import 'api_service.dart';

class AuthService {
  final ApiService _apiService = ApiService();
  final Logger _logger = Logger();
  static final AuthService _instance = AuthService._internal();

  factory AuthService() => _instance;
  AuthService._internal();

  /// 发送短信验证码
  Future<Map<String, dynamic>> sendSMS(String phoneNumber,
      {String codeType = 'register'}) async {
    try {
      final response = await _apiService.post(
        '/auth/send-sms',
        data: {
          'phone_number': phoneNumber,
          'code_type': codeType,
        },
      );

      if (response.data['code'] == 200) {
        return response.data['data'];
      } else {
        throw Exception(response.data['msg'] ?? '发送失败');
      }
    } on DioException catch (e) {
      _logger.e('发送短信失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 注册（发送验证码）
  Future<Map<String, dynamic>> register(String phoneNumber) async {
    try {
      final response = await _apiService.post(
        '/auth/register',
        data: {'phone_number': phoneNumber},
      );

      if (response.data['code'] == 200) {
        return response.data['data'];
      } else {
        throw Exception(response.data['msg'] ?? '注册失败');
      }
    } on DioException catch (e) {
      _logger.e('注册失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 验证短信验证码（完成注册）
  Future<User> verifySMS(
      String phoneNumber, String code, String username) async {
    try {
      final response = await _apiService.post(
        '/auth/verify-sms',
        data: {
          'phone_number': phoneNumber,
          'code': code,
          'username': username,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];

        // 保存 token 和 user_id
        final box = Hive.box(AppConfig.userBox);
        await box.put('token', data['token']);
        await box.put('refresh_token', data['refresh_token']);
        await box.put('user_id', data['user_id']);
        await box.put('expires_in', data['expires_in']);

        // 创建并返回用户对象
        return User(
          id: data['user_id'],
          phoneNumber: phoneNumber,
          username: username,
        );
      } else {
        throw Exception(response.data['msg'] ?? '验证失败');
      }
    } on DioException catch (e) {
      _logger.e('验证失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 登录
  Future<User> login(String phoneNumber, String code) async {
    try {
      final response = await _apiService.post(
        '/auth/login',
        data: {
          'phone_number': phoneNumber,
          'code': code,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];

        // 保存 token 和 user_id
        final box = Hive.box(AppConfig.userBox);
        await box.put('token', data['token']);
        await box.put('refresh_token', data['refresh_token']);
        await box.put('user_id', data['user_id']);
        await box.put('expires_in', data['expires_in']);

        // 返回用户对象
        return User(
          id: data['user_id'],
          phoneNumber: phoneNumber,
          username: '', // 后续从服务器获取
        );
      } else {
        throw Exception(response.data['msg'] ?? '登录失败');
      }
    } on DioException catch (e) {
      _logger.e('登录失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 登出
  Future<void> logout() async {
    final box = Hive.box(AppConfig.userBox);
    await box.clear();
    _logger.i('用户已登出');
  }

  /// 检查是否已登录
  bool isLoggedIn() {
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    return token != null && token.isNotEmpty;
  }

  /// 获取当前用户 ID
  int? getCurrentUserId() {
    final box = Hive.box(AppConfig.userBox);
    return box.get('user_id');
  }

  /// 获取当前 token
  String? getToken() {
    final box = Hive.box(AppConfig.userBox);
    return box.get('token');
  }

  /// 错误处理
  String _handleError(DioException e) {
    if (e.response != null) {
      final data = e.response?.data;
      if (data is Map && data.containsKey('msg')) {
        return data['msg'];
      }
      return '请求失败: ${e.response?.statusCode}';
    } else if (e.type == DioExceptionType.connectionTimeout) {
      return '连接超时，请检查网络';
    } else if (e.type == DioExceptionType.receiveTimeout) {
      return '接收超时，请重试';
    } else {
      return '网络错误，请检查网络连接';
    }
  }
}
