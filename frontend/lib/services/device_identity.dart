// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';

/// 本机的设备号和上报给服务器的设备信息（docs/multi-device-implementation.md 1.1、1.2）。
class DeviceIdentity {
  DeviceIdentity._();

  /// 放 settingsBox：userBox 登出时会清空。每次安装一个，不带环境和账号前缀。
  static const String installIdKey = 'install_device_id';

  static final RegExp _installIdPattern = RegExp(r'^[0-9a-f]{32}$');

  /// 已经和钥匙串标记绑定过的设备号。和 [installIdKey] 相同才算绑定过：
  /// 之后标记不见了或不同，说明这份数据是系统备份从另一台手机带来的。
  static const String _boundIdKey = 'install_device_id_bound';

  /// iOS 钥匙串里的标记，值是设备号。「仅限本机」的条目不会随备份到另一台手机。
  static const String _markerKey = 'install_device_marker';
  static const FlutterSecureStorage _keychain = FlutterSecureStorage(
    iOptions: IOSOptions(
        accessibility: KeychainAccessibility.first_unlock_this_device),
  );
  static const Duration _keychainTimeout = Duration(seconds: 2);

  static Future<String>? _pending;

  /// 本次启动已经和标记核对过的设备号。
  static String? _verifiedId;

  @visibleForTesting
  static void debugResetVerified() => _verifiedId = null;

  /// 测试缝：测试机不是手机。
  @visibleForTesting
  static String? debugDeviceType;

  /// 本机设备号，没有、损坏或格式不对时重新生成。
  ///
  /// 要知道当前 token 属于哪个设备号，用 [AuthSession.deviceId]：升级上来还没换证的
  /// token 仍是 default-device，和这里的值不同。
  ///
  /// iOS 上发现数据是从另一台手机的备份恢复来的，就换新号，并清掉一起带过来的登录态：
  /// 那对 token 属于原来的手机，继续用会互相顶替。只清本地，不能通知服务器作废。
  static Future<String> installId() =>
      _pending ??= _loadInstallId().whenComplete(() => _pending = null);

  static Future<String> _loadInstallId() async {
    final box = Hive.box(AppConfig.settingsBox);
    final raw = box.get(installIdKey);
    final saved = raw is String && _installIdPattern.hasMatch(raw) ? raw : null;
    if (deviceType == 'ios') {
      if (saved != null && saved == _verifiedId) return saved;
      try {
        return _verifiedId = await _checkMarker(box, saved);
      } catch (e) {
        // 钥匙串不可用不等于标记缺失：沿用原号，下次再核对，不能挡住登录
        createLogger().w('钥匙串不可用，跳过设备号核对: $e');
      }
    }
    if (saved != null) return saved;
    final id = _newId();
    await box.put(installIdKey, id);
    return id;
  }

  static Future<String> _checkMarker(Box box, String? saved) async {
    final marker =
        await _keychain.read(key: _markerKey).timeout(_keychainTimeout);
    if (saved != null) {
      final bound = box.get(_boundIdKey) == saved;
      if (bound && marker == saved) return saved;
      if (!bound) {
        // 升级上来第一次运行，或之前钥匙串一直不可用
        if (marker != saved) await _writeMarker(saved);
        await box.put(_boundIdKey, saved);
        return saved;
      }
    }
    // 先写标记再换号：插件在钥匙串锁定时可能把读取失败报成「没有」，
    // 写不进去就说明是这种情况，会抛异常，沿用原号
    final id = _newId();
    await _writeMarker(id);
    if (saved != null) {
      createLogger().w('设备号来自另一台手机的备份，重新生成');
      if (AuthSession.deviceId == saved) await AuthSession.clear();
    }
    await box.putAll({installIdKey: id, _boundIdKey: id});
    return id;
  }

  static Future<void> _writeMarker(String id) =>
      _keychain.write(key: _markerKey, value: id).timeout(_keychainTimeout);

  static String _newId() {
    final random = Random.secure();
    return List.generate(
        16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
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

  /// 上报的设备名：平台名加系统版本或机型，好区分两台同类设备。
  /// 不用用户给设备起的名字，里面常有真实姓名。
  static String get deviceName => describeDevice(
      deviceType,
      deviceType == 'android'
          ? _androidModel
          // 测试指定了类型时，读到的是测试机的信息
          : kIsWeb || debugDeviceType != null
              ? ''
              : Platform.operatingSystemVersion);

  static String _androidModel = '';

  /// 启动时读一次 Android 机型，之后 [deviceName] 用缓存。读不到就只有平台名。
  static Future<void> loadDeviceModel(
      {@visibleForTesting Future<String> Function()? read}) async {
    if (deviceType != 'android') return;
    try {
      _androidModel = await (read ?? _readAndroidModel)()
          .timeout(const Duration(seconds: 1));
    } catch (e) {
      createLogger().w('读不到机型: ${e.runtimeType}');
    }
  }

  static Future<String> _readAndroidModel() async =>
      (await Process.run('/system/bin/getprop', ['ro.product.model']))
          .stdout
          .toString();

  /// [detail] 在 Android 上是机型，其余平台是系统版本的原文，认不出就不带。
  @visibleForTesting
  static String describeDevice(String? type, [String detail = '']) {
    final version = RegExp(r'\d+(\.\d+)*').stringMatch(detail);
    final model = detail.trim();
    return switch (type) {
      'ios' => version == null ? 'iPhone' : 'iPhone (iOS $version)',
      'macos' => version == null ? 'Mac' : 'Mac (macOS $version)',
      'windows' => 'Windows',
      _ => model.isEmpty || model.length > 40 ? 'Android' : 'Android ($model)',
    };
  }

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

  /// 管理员生成了临时密码，改掉之前服务器只放行改密码、登出、读自己资料。
  static const String mustChangePasswordKey = 'must_change_password';

  static const String stateFull = 'full';
  static const String statePending = 'pending';

  static Box get _box => Hive.box(AppConfig.userBox);

  /// 当前 access token，未登录为空串。
  static String get token => _box.get(_tokenKey)?.toString() ?? '';

  /// 登录着的用户，没有登录时为 null。
  static int? get userId {
    if (token.isEmpty) return null;
    final id = _box.get('user_id');
    return id is num ? id.toInt() : (id is String ? int.tryParse(id) : null);
  }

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

  /// 登录着、但要先改密码。连 WebSocket、上报设备、过登录闸门之前都用它判断。
  static bool get mustChangePassword =>
      token.isNotEmpty && _box.get(mustChangePasswordKey) == true;

  /// 服务器说当前账号要先改密码。只有登录和改密码的响应能取消。
  static Future<void> markMustChangePassword() =>
      _box.put(mustChangePasswordKey, true);

  /// 登录着但待授权：从服务器拉不到会话和消息，只能看本机的。
  static bool get isPending =>
      Hive.isBoxOpen(AppConfig.userBox) && token.isNotEmpty && !isAuthorized;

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
    await _box.flush();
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
        mustChangePasswordKey,
      ]);
}
