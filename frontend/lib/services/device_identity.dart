import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';

/// 本机的设备号和上报给服务器的设备信息（docs/multi-device-implementation.md 1.1、1.2）。
class DeviceIdentity {
  DeviceIdentity._();

  /// 放 settingsBox：userBox 登出时会清空。每次安装一个，不带环境和账号前缀。
  static const String installIdKey = 'install_device_id';

  static final RegExp _installIdPattern = RegExp(r'^[0-9a-f]{32}$');

  /// 测试缝：测试机不是手机。
  @visibleForTesting
  static String? debugDeviceType;

  /// 本机设备号，没有、损坏或格式不对时重新生成。
  ///
  /// 要知道当前 token 属于哪个设备号，用 [AuthSession.deviceId]：升级上来还没换证的
  /// token 仍是 default-device，和这里的值不同。
  static Future<String> installId() async {
    final box = Hive.box(AppConfig.settingsBox);
    final saved = box.get(installIdKey);
    if (saved is String && _installIdPattern.hasMatch(saved)) return saved;

    final random = Random.secure();
    final id = List.generate(
        16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    await box.put(installIdKey, id);
    return id;
  }

  /// 服务器认得的设备类型。网页等不支持多端的平台为 null，沿用旧版行为。
  static String? get deviceType {
    if (debugDeviceType != null) return debugDeviceType;
    if (kIsWeb) return null;
    if (Platform.isIOS) return 'ios';
    if (Platform.isAndroid) return 'android';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    return null;
  }

  static String get deviceName => switch (deviceType) {
        'ios' => 'iPhone',
        'macos' => 'Mac',
        'windows' => 'Windows',
        _ => 'Android',
      };

  /// 登录、注册、`/auth/device-session` 请求里的设备字段。不支持多端的平台为空。
  static Future<Map<String, String>> requestFields() async {
    final type = deviceType;
    if (type == null) return const {};
    return {
      'device_id': await installId(),
      'device_type': type,
      'device_name': deviceName,
    };
  }
}

/// 本机保存的登录态：一对 token，以及它们属于哪个设备号、是否已授权。
///
/// 设备号和授权状态取自签发 token 的响应，与 token 一起写入，不解析 token。
/// 它们只决定界面流程，真正的限制在服务器。
class AuthSession {
  AuthSession._();

  static const String _tokenKey = 'token';
  static const String _refreshTokenKey = 'refresh_token';
  static const String _expiresInKey = 'expires_in';
  static const String _authStateKey = 'auth_state';
  static const String _deviceIdKey = 'token_device_id';

  static const String stateFull = 'full';
  static const String statePending = 'pending';

  static Box get _box => Hive.box(AppConfig.userBox);

  /// 当前 access token，未登录为空串。
  static String get token => _box.get(_tokenKey)?.toString() ?? '';

  static String get refreshToken =>
      _box.get(_refreshTokenKey)?.toString() ?? '';

  /// 当前 token 的设备号。没有记录的是升级前登录的，一律是 default-device。
  static String get deviceId {
    final id = _box.get(_deviceIdKey);
    return id is String && id.isNotEmpty ? id : AppConfig.defaultDeviceId;
  }

  static bool get isLegacyDevice => deviceId == AppConfig.defaultDeviceId;

  /// 当前 token 是不是正式的。连 WebSocket、上报设备和推送之前都用它判断。
  /// 没有记录的是升级前登录的，那时只有正式 token；认不出的值按待授权处理。
  static bool get isAuthorized {
    final state = _box.get(_authStateKey);
    return state == null || state == stateFull;
  }

  /// 保存服务器签发的一对 token。[deviceId]、[authState] 为 null 表示和原来一样
  /// （改密码）；重置身份成功后要传 [stateFull]。
  ///
  /// 所有字段一次写入。设备号放最后：万一写到一半进程被杀，缺设备号只会让下次启动
  /// 再换一次证，反过来则会以为已经换过。
  static Future<void> save({
    required String token,
    required String refreshToken,
    Object? expiresIn,
    String? deviceId,
    String? authState,
    Map<String, Object?> extra = const {},
  }) async {
    await _box.putAll({
      _tokenKey: token,
      _refreshTokenKey: refreshToken,
      if (expiresIn != null) _expiresInKey: expiresIn,
      ...extra,
      if (authState != null) _authStateKey: authState,
      if (deviceId != null) _deviceIdKey: deviceId,
    });
    await _box.flush();
  }

  /// 保存续期得到的 access token。续期期间登出、换账号或换了一对新 token 时不写并返回
  /// false，否则会出现旧 access token 配新 refresh token。
  static Future<bool> saveRefreshed({
    required String usedRefreshToken,
    required String token,
    Object? expiresIn,
  }) async {
    if (refreshToken != usedRefreshToken) return false;
    await _box.putAll({
      _tokenKey: token,
      if (expiresIn != null) _expiresInKey: expiresIn,
    });
    return true;
  }

  /// 服务器说当前 token 是待授权的。
  static Future<void> markPending() => _box.put(_authStateKey, statePending);

  /// 清除登录态，userBox 里的其他内容不动。
  static Future<void> clear() => _box.deleteAll([
        _tokenKey,
        _refreshTokenKey,
        _expiresInKey,
        'user_id',
        _authStateKey,
        _deviceIdKey,
      ]);
}
