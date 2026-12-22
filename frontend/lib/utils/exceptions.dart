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

/// 重发的消息原来那条已经撤回，要当成新消息发。
class MessageRecalledException extends AppException {
  MessageRecalledException(super.message);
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
