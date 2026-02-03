import 'package:dio/dio.dart';
import 'package:hive/hive.dart';
import '../config/app_config.dart';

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
        print('   Token: ${token != null ? "${token.toString().substring(0, 20)}..." : "null"}');
        return handler.next(options);
      },
      onResponse: (response, handler) {
        // 调试日志
        print('✅ 响应: ${response.statusCode} ${response.requestOptions.uri}');
        print('   数据: ${response.data.toString().substring(0, response.data.toString().length > 100 ? 100 : response.data.toString().length)}...');
        return handler.next(response);
      },
      onError: (error, handler) {
        // 调试日志
        print('❌ 错误: ${error.response?.statusCode} ${error.requestOptions.uri}');
        print('   信息: ${error.response?.data}');
        
        // 统一错误处理
        if (error.response?.statusCode == 401) {
          // Token 过期，清除本地数据
          final box = Hive.box(AppConfig.userBox);
          box.delete('token');
          box.delete('user_id');
        }
        return handler.next(error);
      },
    ));
  }

  // GET 请求
  Future<Response> get(String path, {Map<String, dynamic>? queryParameters}) async {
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
