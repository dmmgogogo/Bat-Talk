import 'package:dio/dio.dart';
import 'package:flutter/material.dart'; // 添加 Flutter 导入
import 'package:hive/hive.dart';
import '../config/app_config.dart';
import '../main.dart'; // 导入全局导航键

class ApiService {
  late final Dio _dio;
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
        print('🔵 请求: ${options.method} ${options.uri}');
        print(
            '   Token: ${token != null ? "${token.toString().substring(0, 20)}..." : "null"}');
        return handler.next(options);
      },
      onResponse: (response, handler) {
        // 调试日志
        print('✅ 响应: ${response.statusCode} ${response.requestOptions.uri}');
        print('   数据: ${response.data}');
        
        // 检查业务层的 token 错误（即使 HTTP 200）
        if (response.data is Map) {
          final data = response.data as Map;
          final code = data['code'];
          final msg = data['msg'];
          
          // 检测 Token 相关错误
          if (code == 2201 || // Token 无效错误码
              (msg != null && _isTokenError(msg.toString()))) {
            _handleTokenInvalid();
          }
        }
        
        return handler.next(response);
      },
      onError: (error, handler) {
        // 调试日志
        print(
            '❌ 错误: ${error.response?.statusCode} ${error.requestOptions.uri}');
        print('   信息: ${error.response?.data}');

        // 统一错误处理
        if (error.response?.statusCode == 401) {
          _handleTokenInvalid();
        } else if (error.response != null) {
          // 检查业务层的 token_invalid 错误
          final data = error.response?.data;
          if (data is Map && data['msg'] != null) {
            if (_isTokenError(data['msg'].toString())) {
              _handleTokenInvalid();
            }
          }
        }
        return handler.next(error);
      },
    ));
  }

  /// 判断是否是 Token 相关错误
  bool _isTokenError(String message) {
    final msg = message.toLowerCase();
    return msg.contains('token') && 
           (msg.contains('无效') || 
            msg.contains('invalid') || 
            msg.contains('过期') || 
            msg.contains('expired'));
  }

  /// 处理 Token 失效（清除数据并返回登录页）
  void _handleTokenInvalid() {
    print('🚨 Token 失效，自动退出登录');
    
    // 清除本地数据
    final box = Hive.box(AppConfig.userBox);
    box.delete('token');
    box.delete('user_id');
    
    // 清除加密相关数据
    try {
      Hive.box(AppConfig.keysBox).clear();
      Hive.box(AppConfig.sessionsBox).clear();
    } catch (e) {
      print('⚠️  清除加密数据失败: $e');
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
