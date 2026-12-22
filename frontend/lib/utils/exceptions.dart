/// 给用户看的错误原因，去掉 `Exception(...)` 自带的前缀。
String errorText(Object error) =>
    error.toString().replaceFirst(RegExp(r'^Exception: '), '');

class AppException implements Exception {
  final String message;
  final int? code;

  AppException(this.message, {this.code});

  @override
  String toString() => message;
}

class NetworkException extends AppException {
  NetworkException(super.message);
}

class AuthException extends AppException {
  AuthException(super.message, {super.code});
}

class ServerException extends AppException {
  ServerException(super.message, {super.code});
}
