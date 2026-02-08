import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import '../main.dart'; // 导入全局导航键
import 'websocket_service.dart';

/// API 服务
/// 
/// 后端 API 规范：
/// - HTTP 状态码通常为 200（成功发送响应）
/// - 真正的成功/失败通过响应体中的 `code` 字段判断：
///   * code == 200：业务成功
///   * code != 200：业务失败
/// 
/// 错误码规范：
/// - 2201-2299: Token 相关错误（自动触发登出）
///   * 2201: TOKEN_INVALID (Token 无效)
///   * 2202: TOKEN_EXPIRED (Token 已过期)
///   * 2203: TOKEN_PARSE_ERROR (Token 解析失败)
class ApiService {
  late final Dio _dio;
  final Logger _logger = createLogger();
  static final ApiService _instance = ApiService._internal();

  factory ApiService() => _instance;

  ApiService._internal() {
    _dio = Dio(
      BaseOptions(
        baseUrl: AppConfig.apiUrl,
        connectTimeout: AppConfig.connectTimeout,
        receiveTimeout: AppConfig.receiveTimeout,
        headers: {
          'Content-Type': 'application/json',
        },
      ),
    );

    // 添加拦截器
    _dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) {
        // 自动添加 token
        final box = Hive.box(AppConfig.userBox);
        final token = box.get('token');
        if (token != null) {
          options.headers['Authorization'] = 'Bearer $token';
        }
        // 调试日志
        _logger.d('🔵 请求: ${options.method} ${options.uri}');
        if (token != null) {
          _logger.d('   Token: ${token.toString().substring(0, 20)}...');
        }
        return handler.next(options);
      },
      onResponse: (response, handler) {
        // 调试日志
        _logger.d('✅ 响应: ${response.statusCode} ${response.requestOptions.uri}');
        _logger.d('   数据: ${response.data}');
        
        // 检查业务层错误（后端统一返回格式：HTTP 200 + code 字段）
        // code == 200 表示成功，code != 200 表示失败
        if (response.data is Map) {
          final data = response.data as Map;
          final code = data['code'];
          
          // 检测需要自动登出的错误码
          if (_shouldAutoLogout(code)) {
            _logger.w('🚨 检测到需要登出的错误: code=$code');
            _handleTokenInvalid();
          }
        }
        
        return handler.next(response);
      },
      onError: (error, handler) {
        // 调试日志
        _logger.e('❌ 错误: ${error.response?.statusCode} ${error.requestOptions.uri}');
        _logger.e('   信息: ${error.response?.data}');

        // HTTP 401 错误
        if (error.response?.statusCode == 401) {
          _handleTokenInvalid();
        } 
        // 检查业务层错误码
        else if (error.response?.data is Map) {
          final data = error.response?.data as Map;
          final code = data['code'];
          
          if (_shouldAutoLogout(code)) {
            _logger.w('🚨 检测到需要登出的错误: code=$code');
            _handleTokenInvalid();
          }
        }
        
        return handler.next(error);
      },
    ));
  }

  /// 判断是否需要自动登出
  /// 只有特定的认证错误需要清除数据并返回登录页
  bool _shouldAutoLogout(dynamic code) {
    if (code == null) return false;
    
    // 需要自动登出的错误码列表
    const autoLogoutCodes = [
      401,   // HTTP UNAUTHORIZED
      2201,  // TOKEN_INVALID (Token 无效)
      2202,  // TOKEN_EXPIRED (Token 已过期)
      2203,  // TOKEN_PARSE_ERROR (Token 解析失败)
    ];
    
    return autoLogoutCodes.contains(code);
  }

  /// 处理 Token 失效（清除数据并返回登录页）
  void _handleTokenInvalid() {
    _logger.w('🚨 Token 失效，自动退出登录');
    
    // 断开 WebSocket
    WebSocketService().disconnect();
    
    // 清除本地数据
    final box = Hive.box(AppConfig.userBox);
    box.delete('token');
    box.delete('user_id');
    
    // 清除加密相关数据
    try {
      Hive.box(AppConfig.keysBox).clear();
      Hive.box(AppConfig.sessionsBox).clear();
    } catch (e) {
      _logger.w('⚠️  清除加密数据失败: $e');
    }
    
    // 导航到登录页（移除所有路由栈）
    final context = navigatorKey.currentContext;
    if (context != null) {
      Navigator.of(context).pushNamedAndRemoveUntil(
        '/login',
        (route) => false, // 移除所有路由
      );
    }
  }

  // GET 请求
  Future<Response> get(String path,
      {Map<String, dynamic>? queryParameters}) async {
    return await _dio.get(path, queryParameters: queryParameters);
  }

  // POST 请求
  Future<Response> post(String path, {dynamic data}) async {
    return await _dio.post(path, data: data);
  }

  // PUT 请求
  Future<Response> put(String path, {dynamic data}) async {
    return await _dio.put(path, data: data);
  }

  // DELETE 请求
  Future<Response> delete(String path) async {
    return await _dio.delete(path);
  }

  // 上传文件
  Future<Response> upload(String path, FormData formData) async {
    return await _dio.post(
      path,
      data: formData,
      options: Options(
        headers: {'Content-Type': 'multipart/form-data'},
      ),
    );
  }
}
