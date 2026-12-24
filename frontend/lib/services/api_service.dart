// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import '../main.dart'; // 导入全局导航键
import '../platform/desktop_caps.dart';
import '../ui/i18n/app_language_provider.dart';
import 'call_service.dart';
import 'device_identity.dart';
import 'local_content_cleaner.dart';
import 'message_cache_service.dart';
import 'signal_protocol_service.dart';
import 'websocket_service.dart';

/// 写日志用：返回去掉 token、refresh_token、中继凭证的副本，不改动 [data]。
Object? redactTokens(Object? data) => switch (data) {
      Map() => {
          for (final e in data.entries)
            e.key: e.key == 'token' ||
                    e.key == 'refresh_token' ||
                    e.key == 'credential' ||
                    (e.key == 'username' && data.containsKey('credential'))
                ? '***'
                : redactTokens(e.value),
        },
      List() => [for (final e in data) redactTokens(e)],
      _ => data,
    };

/// 续期 access token 的结果。
enum _RefreshResult {
  renewed,

  /// 服务器明确说登录已失效。
  rejected,

  /// 断网、超时、服务器出错：登录态可能还有效，不能登出。
  unavailable,
}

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
/// - 2204: DEVICE_NOT_AUTHORIZED（设备待授权）：不登出，回登录闸门
class ApiService {
  static const int _codeDeviceNotAuthorized = 2204;

  /// 要先修改密码（管理员生成了临时密码）。HTTP 状态码是 403。
  static const int _codeMustChangePassword = 2711;

  /// 登录用的临时密码已过期。
  static const int codeTempPasswordExpired = 2712;

  /// 账号已被封禁。
  static const int codeAccountBanned = 2713;

  /// 登录失效的具体原因：账号在另一台设备上首次登记了身份公钥、封禁后又解封、管理员重置了密码。
  static const int _codeSessionSuperseded = 2207;
  static const int _codeRevokedByBan = 2714;
  static const int _codeRevokedByReset = 2715;

  static const Map<int, String> _endNotices = {
    _codeSessionSuperseded: 'session_superseded_notice',
    _codeRevokedByBan: 'ban_lifted_notice',
    _codeRevokedByReset: 'password_reset_notice',
  };

  /// 账号没有登录密码。
  static const int _codePasswordNotSet = 2701;

  /// 登录失效且有上面的原因时调用，由 AuthService 设置：打开登录页并提示，参数是文案的键。
  static void Function(String notice)? onSessionEnded;

  /// 续期被拒时服务器给的原因，记着是哪个 refresh token。之后换过登录态就不再相符。
  (String, Object?)? _endedBy;

  /// 当前登录态收到 2711 时调用，由 AuthService 设置，用来打开修改密码页。
  static void Function()? onMustChangePassword;

  /// 当前登录态收到 2713 时调用，由 AuthService 设置，用来退出登录。
  static void Function()? onAccountBanned;

  static Object? _codeOf(Object? data) => data is Map ? data['code'] : null;

  /// 续期被拒是不是因为账号被封禁，是就退出登录并返回 true。续期途中换过登录态的不算。
  static bool handleAccountBanned(Object? body, String usedRefreshToken) {
    if (_codeOf(body) != codeAccountBanned) return false;
    if (usedRefreshToken == AuthSession.refreshToken) onAccountBanned?.call();
    return true;
  }

  /// 本机以为 token 是正式的、服务器却说待授权时调用，由 AuthService 设置，用来回登录闸门。
  static void Function()? onDeviceNotAuthorized;

  /// 服务器不接受没有设备号的 token。升级前登录的手机装上新版后，换证之前会收到。
  static const int _codeUpgradeRequired = 2305;

  /// 用升级前的 token 发请求、被要求升级时调用，由 AuthService 设置，用来换成带设备号的并转正。
  static Future<void> Function({required bool inGate})? onLegacySessionRejected;

  /// 续期时返回，只发给桌面：这台设备已被其他设备移除。
  static const int _codeDeviceRemoved = 2206;

  /// 桌面离线期间被移除，之后才从续期接口得知时调用，由 AuthService 设置。
  static void Function()? onDeviceRemoved;

  /// 不经过拦截器的续期（WebSocket 重连）被拒时调用。桌面被移除时和 HTTP 请求得知的一样
  /// 处理，返回 true；续期途中换过登录态的不算。
  static bool handleDeviceRemoved(Object? code, String usedRefreshToken) {
    final removed = onDeviceRemoved;
    if (code != _codeDeviceRemoved ||
        !DesktopCaps.isDesktop ||
        removed == null ||
        usedRefreshToken != AuthSession.refreshToken) {
      return false;
    }
    removed();
    return true;
  }

  /// 服务器说因设备被移除而拒绝的 refresh token。之后换过登录态就不再相符。
  String? _removedRefreshToken;

  static bool _isPairing(Uri uri) => uri.path.contains('/pairing/');

  /// 写日志用的地址。扫码授权的会话号是二维码内容的一部分，不能进日志。
  @visibleForTesting
  static String loggableUri(Uri uri) => _isPairing(uri)
      ? uri.path.replaceFirst(RegExp(r'/pairing/.*'), '/pairing/…')
      : uri.toString();

  late final Dio _dio;
  final Logger _logger = createLogger();
  static final ApiService _instance = ApiService._internal();
  Future<_RefreshResult>? _refreshingFuture;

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
        // 重试时留着最初的账号，见 [_accountChanged]
        options.extra.putIfAbsent(_accountKey, () => box.get('user_id'));
        if (token != null && !_isRefreshRequest(options)) {
          options.headers['Authorization'] = 'Bearer $token';
        }
        // 声明客户端语言，后端据此返回对应语言的错误消息
        options.headers['Accept-Language'] = _acceptLanguage();
        // 调试日志
        _logger.d('🔵 请求: ${options.method} ${loggableUri(options.uri)}');
        if (token != null) {
          _logger.d('   Token: ${token.toString().substring(0, 20)}...');
        }
        return handler.next(options);
      },
      onResponse: (response, handler) {
        // 调试日志
        _logger
            .d('✅ 响应: ${response.statusCode} ${loggableUri(response.requestOptions.uri)}');
        if (!_isPairing(response.requestOptions.uri)) {
          _logger.d('   数据: ${redactTokens(response.data)}');
        }

        // 检查业务层错误（后端统一返回格式：HTTP 200 + code 字段）
        // code == 200 表示成功，code != 200 表示失败
        if (response.data is Map) {
          final data = response.data as Map;
          final code = data['code'];
          // 登录着却说没有密码：设密码的页面靠这个缓存决定要不要填旧密码
          if (code == _codePasswordNotSet &&
              response.requestOptions.headers['Authorization'] ==
                  'Bearer ${AuthSession.token}') {
            unawaited(Hive.box(AppConfig.userBox).put('has_password', false));
          }
          if (code == _codeMustChangePassword || code == codeAccountBanned) {
            _handleAccountBlocked(response.requestOptions, code).then(
              (retryResp) => retryResp != null
                  ? handler.resolve(retryResp)
                  : handler.next(response),
              onError: (Object _) => handler.next(response),
            );
            return;
          }
          if (code == _codeDeviceNotAuthorized) {
            _handleDeviceNotAuthorized(response.requestOptions).then(
              (retryResp) => retryResp != null
                  ? handler.resolve(retryResp)
                  : handler.next(response),
              onError: (Object _) => handler.next(response),
            );
            return;
          }
          if (code == _codeUpgradeRequired) {
            _handleLegacySession(response.requestOptions).then(
              (retryResp) => retryResp != null
                  ? handler.resolve(retryResp)
                  : handler.next(response),
              onError: (Object e) => handler
                  .reject(_asDioException(e, response.requestOptions)),
            );
            return;
          }
          if (_shouldAutoLogout(code)) {
            _logger.w('🚨 检测到需要登出的错误: code=$code');
            // 重试过的不再续期，也不登出：要不要登出只看续期接口怎么说
            if (response.requestOptions.extra['authRetry'] == true) {
              return handler.next(response);
            }
            _retryAfterRefresh(response.requestOptions).then((retryResp) {
              if (retryResp != null) {
                handler.resolve(retryResp);
              } else {
                _handleTokenInvalid(response.requestOptions);
                handler.next(response);
              }
            }).catchError((Object e) {
              handler.reject(_asDioException(e, response.requestOptions));
            });
            return;
          }
        }

        return handler.next(response);
      },
      onError: (error, handler) {
        // 调试日志
        _logger.e(
            '❌ 错误: ${error.response?.statusCode} ${loggableUri(error.requestOptions.uri)}');
        _logger.e('   信息: ${redactTokens(error.response?.data)}');

        final code = _codeOf(error.response?.data);
        if (code == _codeMustChangePassword || code == codeAccountBanned) {
          _handleAccountBlocked(error.requestOptions, code).then(
            (retryResp) => retryResp != null
                ? handler.resolve(retryResp)
                : handler.next(error),
            onError: (Object _) => handler.next(error),
          );
          return;
        }

        final statusCode = error.response?.statusCode;
        final shouldHandleByRefresh = statusCode == 401 ||
            (error.response?.data is Map &&
                _shouldAutoLogout((error.response?.data as Map)['code']));

        if (shouldHandleByRefresh &&
            error.requestOptions.extra['authRetry'] != true) {
          _retryAfterRefresh(error.requestOptions).then((retryResp) {
            if (retryResp != null) {
              handler.resolve(retryResp);
            } else {
              _handleTokenInvalid(error.requestOptions);
              handler.next(error);
            }
          }).catchError((Object e) {
              handler.reject(_asDioException(e, error.requestOptions));
            });
          return;
        }

        return handler.next(error);
      },
    ));
  }

  /// 当前 App 语言对应的 Accept-Language 头
  ///
  /// service 层拿不到 Riverpod 的 ref，直接读 Hive（与 auth_service 同样的做法）。
  /// Hive box 尚未打开等异常场景，回退到 App 默认语言 en。
  String _acceptLanguage() {
    AppLanguage language = AppLanguage.en;
    try {
      language = AppLanguageNotifier.currentLanguage();
    } catch (e) {
      _logger.w('读取 App 语言失败，Accept-Language 回退到默认值: $e');
    }
    switch (language) {
      case AppLanguage.zh:
        return 'zh-CN';
      case AppLanguage.ja:
        return 'ja-JP';
      case AppLanguage.en:
        return 'en-US';
    }
  }

  /// 判断是否需要自动登出
  /// 只有特定的认证错误需要清除数据并返回登录页
  bool _shouldAutoLogout(dynamic code) {
    if (code == null) return false;

    // 需要自动登出的错误码列表
    const autoLogoutCodes = [
      401, // HTTP UNAUTHORIZED
      2201, // TOKEN_INVALID (Token 无效)
      2202, // TOKEN_EXPIRED (Token 已过期)
      2203, // TOKEN_PARSE_ERROR (Token 解析失败)
      _codeSessionSuperseded,
      _codeRevokedByBan,
      _codeRevokedByReset,
    ];

    return autoLogoutCodes.contains(code);
  }

  /// 续期接口返回这些时，登录态已经没救了。用临时密码登录的会话不给续期（2711），
  /// 过期后连密码也改不了，只能重新登录。
  bool _endsSession(Object? code) =>
      _shouldAutoLogout(code) || code == _codeMustChangePassword;

  bool _isRefreshRequest(RequestOptions options) {
    final path = options.path.toLowerCase();
    return path.contains('/auth/refresh-token');
  }

  static const String _accountKey = 'account';

  /// 请求发出后已经退出或换了账号：不能用新账号的 token 重试，否则是替别人发出去。
  bool _accountChanged(RequestOptions requestOptions) {
    final account = requestOptions.extra[_accountKey];
    return account != null &&
        account != Hive.box(AppConfig.userBox).get('user_id');
  }

  DioException _asDioException(Object e, RequestOptions requestOptions) =>
      e is DioException
          ? e
          : DioException.connectionError(
              requestOptions: requestOptions, reason: '$e', error: e);

  /// 续期后重试。返回 null 表示续期被服务器拒绝，要登出；这次没能续期（断网、超时、
  /// 服务器出错）或已经换了账号时抛 [DioException]，登录态保留，下次请求再续。
  Future<Response<dynamic>?> _retryAfterRefresh(
      RequestOptions requestOptions) async {
    // token 轮换竞态：修改密码等接口会作废包括当前设备在内的所有旧 token，
    // 在途请求因此拿到 2201，但本地其实已经（或即将）拿到新 token。
    // 此时既不该续期（refresh_token 也是旧的，必被拒），更不该登出。
    final rotated = await _retryWithRotatedToken(requestOptions);
    if (rotated != null) return rotated;

    DioException failed(String reason) => DioException.connectionError(
        requestOptions: requestOptions, reason: reason);
    if (_accountChanged(requestOptions)) throw failed('已退出或换了账号');

    final result = await _refreshAccessToken();
    if (_accountChanged(requestOptions)) throw failed('已退出或换了账号');
    if (result != _RefreshResult.renewed) {
      // 续期这一来回期间新 token 才落盘（改密码响应晚于在途请求返回），再判一次
      final retried = await _retryWithRotatedToken(requestOptions);
      if (retried == null && result == _RefreshResult.unavailable) {
        throw failed('暂时无法续期');
      }
      return retried;
    }
    return _requestWithToken(requestOptions, AuthSession.token);
  }

  /// 若本地 token 与该请求发出时用的 token 已不一致，说明请求在途期间 token 被别处换新，
  /// 直接用新 token 重试；一致（或无从比较）时返回 null，交给正常续期流程。
  Future<Response<dynamic>?> _retryWithRotatedToken(
      RequestOptions requestOptions) async {
    final usedAuth = requestOptions.headers['Authorization']?.toString();
    if (usedAuth == null || usedAuth.isEmpty) return null;
    if (_accountChanged(requestOptions)) return null;

    final token = Hive.box(AppConfig.userBox).get('token');
    if (token == null || token.toString().isEmpty) return null;
    if (usedAuth == 'Bearer $token') return null;

    _logger.i('🔁 本地 token 已更新，直接用新 token 重试请求（不续期、不登出）');
    return _requestWithToken(requestOptions, token.toString());
  }

  /// 请求发出后 token 已换过（刚授权完）：用新 token 重试一次。否则记下待授权并回闸门。
  ///
  /// 已知待授权时什么都不做：闸门里的页面也会调到不允许的接口，每次都跳转会把用户
  /// 从当前页面带走，闸门放行的还会来回循环。
  Future<Response<dynamic>?> _handleDeviceNotAuthorized(
      RequestOptions requestOptions) async {
    if (requestOptions.extra['authRetry'] != true) {
      final rotated = await _retryWithRotatedToken(requestOptions);
      if (rotated != null) return rotated;
    }
    if (requestOptions.headers['Authorization'] !=
            'Bearer ${AuthSession.token}' ||
        !AuthSession.isAuthorized) {
      return null;
    }
    _logger.w('服务器返回设备待授权，回登录闸门');
    final saved = AuthSession.markPending();
    // 马上要断开连接、换掉所有页面，通话不能留着
    CallService().endForDeviceRemoval();
    WebSocketService().disconnect();
    onDeviceNotAuthorized?.call();
    await saved;
    return null;
  }

  /// 要先改密码（2711）或账号被封禁（2713）。请求发出后 token 已换过（刚改完密码、
  /// 重新登录过）时说的是旧登录态：用新 token 重试一次，不处理。
  Future<Response<dynamic>?> _handleAccountBlocked(
      RequestOptions requestOptions, Object? code) async {
    // 登录请求自己被拒由登录页提示，和本机现有的登录态无关
    if (const {'/auth/login', '/auth/verify-sms'}
        .contains(requestOptions.path)) {
      return null;
    }
    if (requestOptions.extra['authRetry'] != true) {
      final rotated = await _retryWithRotatedToken(requestOptions);
      if (rotated != null) return rotated;
    }
    if (AuthSession.token.isEmpty ||
        requestOptions.headers['Authorization'] !=
            'Bearer ${AuthSession.token}') {
      return null;
    }
    _logger.w('账号受限: code=$code');
    (code == codeAccountBanned ? onAccountBanned : onMustChangePassword)
        ?.call();
    return null;
  }

  /// 登录闸门用到的接口，待授权时也能调。
  static bool _isGateRequest(String path) =>
      path.startsWith('/keys/status') ||
      path == '/keys/identity' ||
      path == '/auth/profile' ||
      path.startsWith('/auth/activate') ||
      _isPairing(Uri(path: path));

  /// 升级前的 token 被拒：换证、转正后用新 token 重试一次。没换成时抛网络错误，下次请求再换：
  /// 本机已经是新版，不能把「请升级」露给用户。返回 null 表示不是这种情况，照原样交给调用方。
  ///
  /// 刚续期过再重试的请求也要处理：access token 过期时，续期换来的仍是没有设备号的。
  ///
  /// 改密码的请求不能在这里等换证：两者排同一个队，会互相等。它自己先换好再发。
  Future<Response<dynamic>?> _handleLegacySession(
      RequestOptions requestOptions) async {
    final handle = onLegacySessionRejected;
    final used = requestOptions.headers['Authorization'];
    if (handle == null ||
        used == null ||
        DeviceIdentity.deviceType == null ||
        // 带设备号的 token 也被要求升级：本机真的太旧了
        (used == 'Bearer ${AuthSession.token}' && !AuthSession.isLegacyDevice)) {
      return null;
    }
    if ((requestOptions.path != '/auth/password' ||
            AuthSession.mustChangePassword) &&
        !_accountChanged(requestOptions)) {
      final inGate = _isGateRequest(requestOptions.path);
      await handle(inGate: inGate);
      if (AuthSession.mustChangePassword && AuthSession.isLegacyDevice) {
        // 要先改密码时服务器不给换证，不换证又不能改密码：只能重新登录，再从改密码开始
        _handleTokenInvalid(requestOptions);
        return null;
      }
      if (!AuthSession.isLegacyDevice && (inGate || AuthSession.isAuthorized)) {
        final rotated = await _retryWithRotatedToken(requestOptions);
        if (rotated != null) return rotated;
      }
    }
    throw DioException.connectionError(
        requestOptions: requestOptions, reason: '还没有换成带设备号的登录');
  }

  Future<Response<dynamic>> _requestWithToken(
      RequestOptions requestOptions, String token) {
    final headers = Map<String, dynamic>.from(requestOptions.headers);
    headers['Authorization'] = 'Bearer $token';

    final retryOptions = Options(
      method: requestOptions.method,
      headers: headers,
      responseType: requestOptions.responseType,
      contentType: requestOptions.contentType,
      extra: {
        ...requestOptions.extra,
        'authRetry': true,
      },
      followRedirects: requestOptions.followRedirects,
      receiveDataWhenStatusError: requestOptions.receiveDataWhenStatusError,
      sendTimeout: requestOptions.sendTimeout,
      receiveTimeout: requestOptions.receiveTimeout,
      validateStatus: requestOptions.validateStatus,
    );

    return _dio.request<dynamic>(
      requestOptions.path,
      data: requestOptions.data,
      queryParameters: requestOptions.queryParameters,
      options: retryOptions,
      cancelToken: requestOptions.cancelToken,
      onReceiveProgress: requestOptions.onReceiveProgress,
      onSendProgress: requestOptions.onSendProgress,
    );
  }

  Future<_RefreshResult> _refreshAccessToken() {
    if (_refreshingFuture != null) return _refreshingFuture!;

    final future = _doRefreshAccessToken();
    _refreshingFuture = future;
    future.whenComplete(() {
      _refreshingFuture = null;
    });
    return future;
  }

  Future<_RefreshResult> _doRefreshAccessToken() async {
    var refreshToken = '';
    try {
      refreshToken = AuthSession.refreshToken;
      if (refreshToken.isEmpty) {
        // 再试多少次都不会成功，只能重新登录
        _logger.w('refresh_token 不存在，无法续期');
        return _RefreshResult.rejected;
      }

      final refreshDio = Dio(BaseOptions(
        baseUrl: AppConfig.apiUrl,
        connectTimeout: AppConfig.connectTimeout,
        receiveTimeout: AppConfig.receiveTimeout,
        headers: {'Content-Type': 'application/json'},
      ));
      final resp = await refreshDio.post(
        '/auth/refresh-token',
        data: {'refresh_token': refreshToken},
      );

      if (resp.data is! Map || resp.data['code'] != 200) {
        _logger.w('续期失败: ${redactTokens(resp.data)}');
        // 退出登录已经在那边做了，不能再按 token 失效处理：那样会清掉聊天记录
        if (handleAccountBanned(resp.data, refreshToken)) {
          return _RefreshResult.unavailable;
        }
        if (resp.data is Map && resp.data['code'] == _codeDeviceRemoved) {
          _removedRefreshToken = refreshToken;
          return _RefreshResult.rejected;
        }
        _endedBy = (refreshToken, _codeOf(resp.data));
        return _endsSession(_codeOf(resp.data))
            ? _RefreshResult.rejected
            : _RefreshResult.unavailable;
      }

      final data = resp.data['data'];
      if (data is! Map || data['token'] == null) {
        _logger.w('续期响应缺少 token: ${redactTokens(resp.data)}');
        return _RefreshResult.unavailable;
      }

      final saved = await AuthSession.saveRefreshed(
        usedRefreshToken: refreshToken,
        token: data['token'].toString(),
        expiresIn: data['expires_in'],
      );
      if (!saved) {
        _logger.i('续期期间登录态已更换，丢弃续期结果');
        return AuthSession.token.isNotEmpty
            ? _RefreshResult.renewed
            : _RefreshResult.unavailable;
      }
      _logger.i('access token 续期成功');
      return _RefreshResult.renewed;
    } on DioException catch (e) {
      _logger.w('access token 续期异常: ${e.type.name} ${e.response?.statusCode}');
      if (handleAccountBanned(e.response?.data, refreshToken)) {
        return _RefreshResult.unavailable;
      }
      return e.response?.statusCode == 401 ||
              _endsSession(_codeOf(e.response?.data))
          ? _RefreshResult.rejected
          : _RefreshResult.unavailable;
    } catch (e) {
      _logger.w('access token 续期异常: $e');
      return _RefreshResult.unavailable;
    }
  }

  /// 作废一对已经换下来的 token。
  ///
  /// 不能用 [post]：拦截器会把 Authorization 换成当前 token，作废掉的就是刚换上的那个，
  /// 服务器还会把本机的设备行一起停掉。
  Future<void> revokeTokens({
    required String token,
    required String refreshToken,
  }) async {
    final dio = Dio(BaseOptions(
      baseUrl: AppConfig.apiUrl,
      connectTimeout: AppConfig.connectTimeout,
      receiveTimeout: AppConfig.receiveTimeout,
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
    ));
    final resp =
        await dio.post('/auth/logout', data: {'refresh_token': refreshToken});
    if (resp.data is! Map || resp.data['code'] != 200) {
      throw Exception('作废 token 失败');
    }
  }

  /// 处理 Token 失效（清除登录态并返回登录页）
  ///
  /// 清除 token 和本机的可读内容，不清除 keysBox / sessionsBox。
  /// 离线期间被移除的设备就是从这里得知的，不能只清 token；桌面被移除时转给 [onDeviceRemoved]，
  /// 连密钥一起清。
  /// 密钥按 userId 隔离存储，永不删除。
  /// [requestOptions] 用的已经不是当前 token 时什么都不做：失效的是换下来的那个。
  void _handleTokenInvalid(RequestOptions requestOptions) {
    final used = requestOptions.headers['Authorization'];
    // 没带 token 的是退出之后才发出的（如通话结束时的诊断上报），这时可能已经重新登录
    if (used == null) return;
    if (AuthSession.token.isNotEmpty &&
        used != 'Bearer ${AuthSession.token}') {
      return;
    }
    final removed = onDeviceRemoved;
    if (DesktopCaps.isDesktop &&
        removed != null &&
        AuthSession.refreshToken.isNotEmpty &&
        AuthSession.refreshToken == _removedRefreshToken) {
      // 离线期间被其他设备移除，和在线时收到 device_removed 一样处理
      removed();
      return;
    }
    _logger.w('🚨 Token 失效，自动退出登录');

    // 断开之前挂断：之后挂断发不出去，通话界面也没了，麦克风和摄像头还开着
    CallService().endForDeviceRemoval();
    // 断开 WebSocket
    WebSocketService().disconnect();

    // 只清除登录态和可读内容
    final userId = AuthSession.userId;
    final reason =
        _endedBy?.$1 == AuthSession.refreshToken ? _endedBy?.$2 : null;
    // 解封后、重新登录后都还是同一个人在用，不是有人要这台退出。管理员重置密码的照旧清
    final keepContent = _keepContentOnInvalidToken() ||
        reason == _codeSessionSuperseded ||
        reason == _codeRevokedByBan;
    AuthSession.clear();
    if (userId != null) {
      SignalProtocolService().endSession(userId);
      final account = MessageCacheService.accountPrefix(userId);
      if (keepContent) {
        LocalContentCleaner.leave(account);
      } else {
        unawaited(LocalContentCleaner.wipe(account));
      }
    }

    final notice = _endNotices[reason];
    final onEnded = onSessionEnded;
    if (notice != null && onEnded != null) {
      onEnded(notice);
      return;
    }

    // 导航到登录页（移除所有路由栈）
    final context = navigatorKey.currentContext;
    if (context != null) {
      Navigator.of(context, rootNavigator: true).pushNamedAndRemoveUntil(
        '/login',
        (route) => false, // 移除所有路由
      );
    }
  }

  /// token 失效退出时，本机的聊天记录、附件要不要留着。只有带设备号的正式登录被服务器作废
  /// （在别处移除了这台、改了密码、重置了身份）才清。下面几种不是有人要这台退出，清了用户就丢了记录：
  /// - 升级前的 token，或换来还没转正的：换证没成、过了截止日、身份在别处重置过
  /// - refresh token 到了有效期
  /// - 用临时密码登录、还没改密码的：服务器不给续期
  static bool _keepContentOnInvalidToken() =>
      AuthSession.isLegacyDevice ||
      !AuthSession.isAuthorized ||
      AuthSession.mustChangePassword ||
      _expired(AuthSession.refreshToken);

  /// JWT 是否已过有效期，读不出来算没过。
  static bool _expired(String token) {
    try {
      final payload = jsonDecode(utf8.decode(
          base64Url.decode(base64Url.normalize(token.split('.')[1])))) as Map;
      return DateTime.now().millisecondsSinceEpoch ~/ 1000 >=
          (payload['exp'] as num);
    } catch (_) {
      return false;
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
  Future<Response> delete(String path, {dynamic data}) async {
    return await _dio.delete(path, data: data);
  }

  // 上传文件
  Future<Response> upload(
    String path,
    FormData formData, {
    void Function(int, int)? onSendProgress,
  }) async {
    return await _dio.post(
      path,
      data: formData,
      onSendProgress: onSendProgress,
      options: Options(
        headers: {'Content-Type': 'multipart/form-data'},
      ),
    );
  }
}
