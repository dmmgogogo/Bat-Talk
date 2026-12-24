// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart'
    show
        MaterialPageRoute,
        ScaffoldMessenger,
        WidgetsBinding;
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import '../models/user_model.dart';
import 'api_service.dart';
import 'call_service.dart';
import 'call_wake.dart';
import 'device_identity.dart';
import 'device_service.dart';
import 'key_migration/identity_key_gate.dart';
import 'key_service.dart';
import 'legacy_message_cache.dart';
import 'local_content_cleaner.dart';
import 'message_cache_service.dart';
import 'push_token_service.dart';
import 'signal_protocol_service.dart';
import 'system_call_alert.dart';
import 'websocket_service.dart';
import '../main.dart' show navigatorKey;
import '../platform/desktop_caps.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../ui/route_stack.dart';
import '../ui/screens/auth/identity_mismatch_screen.dart';
import '../ui/screens/auth/key_gate_screen.dart';
import '../ui/screens/auth/set_password_screen.dart';
import '../utils/dialogs.dart';

/// 上报给服务器的来电推送能力。[voipToken] 只有 iOS 有，其他为 null。
typedef _CallAbility = ({String? voipToken, int callPush});

class AuthService {
  final ApiService _apiService = ApiService();
  final SignalProtocolService _signalService = SignalProtocolService();
  final DeviceService _deviceService = DeviceService();
  final PushTokenService _pushTokenService = PushTokenService();
  final Logger _logger = createLogger();
  static final AuthService _instance = AuthService._internal();

  factory AuthService() => _instance;
  AuthService._internal() {
    _subscribeTokenRefresh();
    // 用 onConnected 而不是 onReconnected：离线冷启动时没比对就放行了，
    // 之后第一次连上不算重连，但必须补查
    final ws = WebSocketService();
    // 先过身份钥闸门再查密码，顺序的原因见 leaveKeyGate
    ws.onConnected.listen((_) async {
      await _recheckIdentityKey();
      await recheckPassword();
      // 之前断网没报上去的，连上了再报
      _pushReportRetry = 0;
      await _syncCallAlert();
    });
    ws.messageStream.listen((msg) {
      if (msg.type == WsMessageType.deviceRemoved) _onDeviceRemoved();
    });
    // 放在连接之前而不是各个启动入口：冷启动、回前台、点来电推送都会直接去连
    ws.beforeConnect = _upgradeSession;
    ws.onUnauthorized = _onSocketUnauthorized;
    ApiService.onDeviceNotAuthorized = _returnToKeyGate;
    ApiService.onLegacySessionRejected = _onLegacySessionRejected;
    ApiService.onDeviceRemoved = _onDeviceRemoved;
    _signalService.identityMismatchNotifier.addListener(_syncCallAlert);
    _pushTokenService.voipTokenChanges.listen((_) => _syncCallAlert());
    ApiService.onMustChangePassword = _onMustChangePassword;
    ApiService.onAccountBanned = _onAccountBanned;
    ApiService.onSessionEnded = _openLogin;
  }

  /// 服务器要求先改密码（管理员刚生成了临时密码）：换到强制修改密码页，只弹一次。
  /// 改完由那一页重新过闸门、连 WebSocket。
  void _onMustChangePassword() {
    if (!isLoggedIn() || _loggingOut) return;
    unawaited(AuthSession.markMustChangePassword());
    if (_passwordPageOpen || enteringApp) return;
    final navigator = navigatorKey.currentState;
    // 被来电推送拉起、还没有界面：界面启动时会看到上面的标记
    if (navigator == null) return;
    _logger.w('要先修改密码');
    _passwordPageOpen = true;
    // 服务器已不放行别的请求，通话不能留着；断开之前挂断，否则发不出去
    CallService().endForDeviceRemoval();
    WebSocketService().disconnect();
    unawaited(CallWake().syncReady());
    unawaited(navigator.pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const SetPasswordScreen(isForced: true)),
      (route) => false,
    ));
  }

  /// 账号被封禁：退出登录。解封后还要用，本机的聊天记录和密钥都保留。
  Future<void> _onAccountBanned() async {
    if (!isLoggedIn() || _loggingOut) return;
    _logger.w('账号已被封禁，退出登录');
    await logout(notifyServer: false, keepContent: true);
    _openLogin('account_banned_notice');
  }

  /// WebSocket 连接被拒：读一次资料，由 ApiService 续期，续不了、被封禁就退出登录；
  /// 要先改密码的从资料里得知。
  Future<void> _onSocketUnauthorized(String token) async {
    await _tokenChange; // 本机正在改密码时，等新 token 换上
    if (!isLoggedIn() || _loggingOut || AuthSession.token != token) return;
    try {
      await refreshHasPassword();
    } catch (e) {
      _logger.w('核对登录态失败，下次重连再试: $e');
    }
  }

  /// 本机被另一台设备移除：服务器已停用本机的设备行、作废 token，只清本地登录态。
  Future<void> _onDeviceRemoved() async {
    if (!isLoggedIn() || _loggingOut) return;
    _logger.w('这台设备已被移除，退出登录');
    // 通话页会随路由一起关掉，不挂断的话麦克风还开着
    CallService().endForDeviceRemoval();
    await logout(notifyServer: false, wipeKeys: true);
    _openLogin('md_removed_notice');
  }

  /// 回到登录页，并提示为什么退出了。
  void _openLogin(String notice) {
    final navigator = navigatorKey.currentState;
    if (navigator == null || !navigator.mounted) return;
    navigator.pushNamedAndRemoveUntil('/login', (route) => false);
    // 等登录页建好再提示，此刻还没有 Scaffold 能显示
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!navigator.mounted) return;
      final text = AppText(AppLanguageNotifier.currentLanguage());
      showToastOn(ScaffoldMessenger.of(navigator.context), text.t(notice),
          duration: const Duration(seconds: 6),
          priority: ToastPriority.critical);
    });
  }

  /// 服务器说这台设备待授权：重新过闸门，需要处理就换到对应页面。
  /// 闸门放行时停在原地：没有页面可去，跳转只会再次收到同样的错误。
  Future<void> _returnToKeyGate() async {
    // 要先改密码的，改完由那一页过闸门
    if (!isLoggedIn() ||
        mustChangePassword ||
        _signalService.currentUserId != getCurrentUserId()) {
      return;
    }
    try {
      final gate = await IdentityKeyGate().onConnected(
        onBackgroundError: (e) => _logger.w('核对身份公钥失败: $e'),
      );
      final screen = keyGateScreen(gate);
      // 途中得知要先改密码：那一页已经打开，不能盖住它
      if (screen == null || mustChangePassword) return;
      navigatorKey.currentState?.pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => screen),
        (route) => false,
      );
    } catch (e) {
      _logger.w('重新过登录闸门中止: $e');
    }
  }

  /// 换证和改密码都会换掉一对 token，逐个执行，免得后返回的盖掉先返回的。
  Future<void> _tokenChange = Future.value();

  Future<T> _changeTokens<T>(Future<T> Function() action) {
    final previous = _tokenChange;
    final done = Completer<void>();
    _tokenChange = done.future;
    return previous.then((_) => action()).whenComplete(done.complete);
  }

  /// 本次启动的换证。成功后不再做；失败会清空，下次连接 WebSocket 时再试。
  Future<void>? _deviceSession;

  static const Duration _deviceSessionTimeout = Duration(seconds: 10);

  @visibleForTesting
  void debugResetDeviceSession() {
    _deviceSession = null;
    // 界面测试每条用例一个假时钟，上一条留下的队尾不会再执行
    _tokenChange = Future.value();
  }

  /// 给升级前登录的 token（设备号是 default-device）换成带本机设备号的（规格 1.4）。
  /// 不需要换时立即返回；失败不抛异常，继续用旧 token。
  ///
  /// 换来的一般是待授权的，不证明什么，所以不看本机有没有钥、指纹对不对，闸门比对之前就能换。
  /// 转正由登录闸门走挑战；不在闸门里调用时用 [_upgradeSession]。
  Future<void> ensureDeviceSession() {
    final started = _deviceSession;
    if (started != null) return started;
    if (!_needsDeviceSession) return Future.value();
    return _deviceSession = _changeTokens(() async {
      try {
        await _requestDeviceSession();
      } catch (e) {
        _logger.w('换设备号失败，下次连接再试: $e');
        _deviceSession = null;
      }
    });
  }

  /// 不在登录闸门里时用：换证之后接着过闸门转正，过不了的由它打开对应页面。不抛异常。
  Future<void> _upgradeSession() async {
    if (!isLoggedIn() || !AuthSession.isLegacyDevice) return;
    await ensureDeviceSession();
    await _activateUpgraded();
  }

  /// 正在给换来的会话转正。同时来的请求等同一次，不重复过闸门。
  Future<void>? _activating;

  Future<void> _activateUpgraded() async {
    if (!isLoggedIn() || AuthSession.isAuthorized || mustChangePassword) return;
    await (_activating ??=
        _returnToKeyGate().whenComplete(() => _activating = null));
  }

  /// 升级前的 token 被服务器拒绝。[inGate] 表示是登录闸门自己发的请求：只换证，
  /// 转正由它接着做，在这里等闸门会互相等。
  Future<void> _onLegacySessionRejected({required bool inGate}) async {
    await ensureDeviceSession();
    if (!inGate) await _activateUpgraded();
  }

  bool get _needsDeviceSession =>
      isLoggedIn() &&
      !_loggingOut &&
      !mustChangePassword &&
      AuthSession.isLegacyDevice &&
      AuthSession.isAuthorized &&
      DeviceIdentity.deviceType != null &&
      _signalService.currentUserId == getCurrentUserId();

  Future<void> _requestDeviceSession() async {
    if (!_needsDeviceSession) return;
    final replacing = AuthSession.refreshToken;
    final device = await DeviceIdentity.requestFields();
    final response = await _apiService
        .post('/auth/device-session', data: device)
        .timeout(_deviceSessionTimeout);
    if (response.data['code'] != 200) {
      throw Exception(response.data['msg'] ?? '换设备号失败');
    }
    final data = response.data['data'] as Map;
    if (data['device_id'] != device['device_id']) {
      throw Exception('返回的设备号不是本机的');
    }
    if (!_needsDeviceSession || !await replaceSession(data, replacing)) {
      _logger.i('换设备号期间登录态已变化，丢弃结果');
      return;
    }
    _logger.i('已换成带设备号的 token');
    // 推送 token 可能已经报到旧版那一行上，要在新行上再报一次
    unawaited(_registerCurrentDevice());
  }

  /// 换上服务器新签发的一对 token（[data] 是响应的 data），保存成功后作废换下来的那一对。
  ///
  /// [replacing] 是发请求之前的 [AuthSession.refreshToken]。它已经不是当前的
  /// （期间登出、换账号、改密码）就什么都不做，返回 false。
  /// 作废失败不影响结果，旧 token 会留到自然过期。
  Future<bool> replaceSession(Map data, String replacing) async {
    final oldToken = AuthSession.token;
    final token = data['token'];
    final refreshToken = data['refresh_token'];
    final deviceId = data['device_id'];
    final authState = data['auth_state'];
    if (token is! String ||
        token.isEmpty ||
        token == oldToken ||
        refreshToken is! String ||
        refreshToken.isEmpty ||
        refreshToken == replacing) {
      throw const FormatException('响应里没有新的 token');
    }
    if (_loggingOut ||
        replacing.isEmpty ||
        AuthSession.refreshToken != replacing) {
      return false;
    }
    await AuthSession.save(
      token: token,
      refreshToken: refreshToken,
      expiresIn: data['expires_in'],
      deviceId: deviceId is String ? deviceId : null,
      authState: authState is String ? authState : AuthSession.stateFull,
    );
    // 换证前在途的上报不算数
    _pushSession++;
    _registeredPushToken = null;
    // 设备号还是 default-device 时服务器不认来电推送的能力，换了号要重报
    _reportedCall = null;
    _pushReportRetry = 0;
    unawaited(_apiService
        .revokeTokens(token: oldToken, refreshToken: replacing)
        .catchError((Object e) => _logger.w('作废旧 token 失败: $e')));
    return true;
  }

  /// 能不能上报设备和推送：待授权的设备、要先改密码时不上报，桌面没有远程推送也不上报。
  bool get _canReportDevice =>
      DesktopCaps.remotePush &&
      isLoggedIn() &&
      !_loggingOut &&
      AuthSession.isAuthorized &&
      !mustChangePassword;

  /// WebSocket 连上后比对身份钥指纹，发现在其他设备上重置过就打开说明页。
  Future<void> _recheckIdentityKey() async {
    if (!isLoggedIn() || _signalService.currentUserId != getCurrentUserId()) {
      return;
    }
    final knownMismatch = _signalService.identityMismatch;
    try {
      final gate = await IdentityKeyGate().onConnected(
        onBackgroundError: (e) => _logger.w('核对身份公钥失败: $e'),
      );
      if (gate != KeyGateResult.identityMismatch || knownMismatch) return;
      // 通话中不盖住通话页；首页的提示条仍会显示
      if (CallService().state != CallState.idle) return;
      navigatorKey.currentState?.push(
        MaterialPageRoute(
            settings: const IndependentRoute(),
            builder: (_) => const IdentityMismatchScreen()),
      );
    } catch (e) {
      _logger.w('核对身份公钥中止: $e');
    }
  }

  StreamSubscription<PushRegistration>? _tokenRefreshSub;

  /// 已确认写入后端的 push token。
  /// 之前这里是个 bool，本会话内一旦上报过就再也不上报，iOS 轮换出新 token 时会被当成
  /// 重复事件丢掉，库里留着旧 token 直到下次冷启动（APNs 会返回 Unregistered）。
  String? _registeredPushToken;

  /// 待上报的最新 token（后到的覆盖先到的，只认最后一个）
  String? _pendingPushToken;
  String? _pendingPushProvider;

  /// 上报循环是否在跑：同一时刻只允许一个 registerDevice 在途
  bool _reportingPushToken = false;

  /// 没有推送 token 也要注册一次，建设备行。
  String? _rowProvider;

  /// 服务器上记着的来电推送能力，null 是还不知道。
  _CallAbility? _reportedCall;

  /// userBox 里记着给哪个账号报过能力：重启后身份钥变成不可用时，要知道该不该去清空。
  static const String _callReportedKey = 'call_ability_reported';

  /// 登录会话序号，登出时自增，用于作废跨会话的在途结果
  int _pushSession = 0;

  /// 上报失败后的重投次数（本次启动内 APNs/FCM 不会再推同一个 token，
  /// 不自己重投的话这台设备整段进程生命周期都不会有 token 落库）
  int _pushReportRetry = 0;
  static const int _pushReportMaxRetry = 3;

  /// 正在登出。登出要先请求后端停用本设备，这期间 Hive 里的 token 还在、
  /// isLoggedIn() 仍为 true，原生 token 刷新事件一到就会把 push_token 重新写回后端，
  /// 把 deactivate 的效果抵消掉。按 _pushSession 判断挡不住事件驱动的那条路径
  /// （它拿不到登出前的 session），所以用一个显式标志。
  bool _loggingOut = false;
  bool get loggingOut => _loggingOut;

  /// 测试缝：测试机不是手机，停用设备的分支平时走不到。
  @visibleForTesting
  bool? debugIsMobile;

  /// 订阅原生侧 token 刷新事件，自动上报后端
  /// 直接使用事件中的 token 注册，不重新请求权限（避免 iOS 死循环）
  void _subscribeTokenRefresh() {
    _tokenRefreshSub?.cancel();
    _tokenRefreshSub = _pushTokenService.tokenRefreshStream.listen((reg) async {
      // 停在迁移询问页（本机无身份钥）时不上报：收到推送也解不开消息
      if (!_canReportDevice || !_signalService.isIdentityKeyReady) return;
      final token = reg.token;
      if (token == null || token.isEmpty) return;
      await _reportPushToken(token, reg.provider);
    });

    // 兜底：订阅完成后延迟主动注册一次（防止 stream 事件在订阅前已触发）
    Future.delayed(const Duration(seconds: 5), () async {
      if (!_canReportDevice ||
          !_signalService.isIdentityKeyReady ||
          _registeredPushToken != null ||
          _reportingPushToken) {
        return;
      }
      try {
        await _registerCurrentDevice();
      } catch (e) {
        _logger.w('[Push] 启动时主动注册设备失败: $e');
      }
    });
  }

  /// 串行上报 push token 到后端。
  ///
  /// 设备注册与原生 token 刷新是两条路径（iOS 的 didRegisterForRemoteNotifications
  /// 会同时放行两者），这里用单飞把它们收敛成一条：
  /// - 同一时刻只有一个 registerDevice 在途，避免并发 POST 同一个 token；
  /// - 在途期间到达的新 token 记在 _pendingPushToken，当前请求结束后补发；
  /// - 只认最后一个 token，旧 token 的响应不会把新 token 的记录覆盖掉；
  /// - 跨会话（期间登出/换账号）的结果直接作废。
  Future<void> _reportPushToken(String token, String provider,
      {bool force = false}) async {
    _pendingPushToken = token;
    _pendingPushProvider = provider;
    // 登录路径必须无条件建行：同一进程内换账号时（token 失效被踢回登录页不走
    // logout()），上一会话可能已经把同一个 token 记成"已上报"，不清掉的话新账号的
    // devices 行永远建不出来，本次进程内它一条推送都收不到。
    if (force) {
      _registeredPushToken = null;
      _reportedCall = null;
      _pushReportRetry = 0;
    }
    await _runReports();
  }

  /// 这台设备能不能用推送响铃（docs/background-call-ringing-plan.md 4.2）。
  /// 没登录、身份钥没就绪、只读、要先设密码时都是空值。
  Future<_CallAbility> _callAbility() async {
    final ready = await CallWake().syncReady();
    if (DeviceIdentity.deviceType != 'ios' || !ready) {
      return (
        voipToken: DeviceIdentity.deviceType == 'ios' ? '' : null,
        callPush: ready ? 1 : 0
      );
    }
    final token = await _pushTokenService.voipToken();
    token == null ? _askVoipTokenLater() : _voipTokenRetry = 0;
    // 没问到的不动服务器上的，不能当成没有去清空
    return (voipToken: token ?? _reportedCall?.voipToken, callPush: 1);
  }

  Timer? _voipTokenTimer;
  int _voipTokenRetry = 0;

  void _askVoipTokenLater() {
    if (_voipTokenTimer != null || _voipTokenRetry >= _pushReportMaxRetry) {
      return;
    }
    final attempt = ++_voipTokenRetry;
    _voipTokenTimer = Timer(Duration(seconds: 10 * attempt), () {
      _voipTokenTimer = null;
      _syncCallAlert();
    });
  }

  /// 回到前台时调用：用户可能刚在系统设置里开关过通知。不弹窗。
  Future<void> recheckNotificationPermission() async {
    if (await _pushTokenService.refreshPermission()) await _syncCallAlert();
  }

  /// 只为来电推送的能力，要不要专门报一次。
  bool _callAbilityDue(_CallAbility ability) {
    // 升级前的 token：服务器不认这两项，而且按设备类型定位，可能落到别的手机那一行
    if (AuthSession.isLegacyDevice || ability == _reportedCall) return false;
    if (ability.callPush > 0) return true;
    // 要清空的，只在以前报过时才去报：停在询问页的手机不能注册设备
    final before = _reportedCall;
    return before != null
        ? before.callPush > 0
        : Hive.box(AppConfig.userBox).get(_callReportedKey) ==
            getCurrentUserId();
  }

  /// 能不能接来电变了：告诉原生，再告诉服务器。失败会自己重试，不抛异常。
  Future<void> _syncCallAlert() async {
    if (!Hive.isBoxOpen(AppConfig.userBox) || !_canReportDevice) return;
    await _runReports();
  }

  bool _reportAgain = false;

  Future<void> _runReports() async {
    // 正在跑的那一轮可能已经读过旧值，让它再看一遍
    _reportAgain = true;
    if (_reportingPushToken) return;

    _reportingPushToken = true;
    try {
      while (_reportAgain && _canReportDevice) {
        _reportAgain = false;
        final session = _pushSession;
        final call = await _callAbility();
        if (session != _pushSession || !_canReportDevice) {
          _reportAgain = true;
          continue;
        }
        final next =
            _pendingPushToken == _registeredPushToken ? null : _pendingPushToken;
        final nextProvider = _pendingPushProvider ?? _rowProvider;
        if (next == null && _rowProvider == null && !_callAbilityDue(call)) {
          continue;
        }

        await _deviceService.registerDevice(
          deviceId: AuthSession.deviceId,
          deviceType: _resolveDeviceType(),
          deviceName: DeviceIdentity.deviceName,
          pushProvider: nextProvider,
          pushToken: next,
          voipToken: call.voipToken,
          callPush: call.callPush,
        );

        // 不管成没成，都再看一遍有没有新的
        _reportAgain = true;
        // 请求期间登出或换了账号：本次结果不记账，回到循环交给新会话重新上报
        if (session != _pushSession) continue;

        _rowProvider = null;
        if (!AuthSession.isLegacyDevice) {
          _reportedCall = call;
          final box = Hive.box(AppConfig.userBox);
          await (call.callPush > 0
              ? box.put(_callReportedKey, getCurrentUserId())
              : box.delete(_callReportedKey));
        }
        _pushReportRetry = 0;
        if (next != null) {
          _registeredPushToken = next;
          if (_pendingPushToken == next) _pendingPushToken = null;
        }
        _logger.i('[Push] 设备已上报后端: provider=$nextProvider, '
            'push=${next != null}, call=${call.callPush}');
      }
    } catch (e) {
      // 失败不记 _registeredPushToken，_pendingPushToken 留着交给退避重投
      _logger.w('[Push] push token 上报失败: $e');
      _schedulePushTokenRetry();
    } finally {
      _reportingPushToken = false;
    }
  }

  /// 上报失败后安排一次退避重投。
  /// 原生侧本次启动只会下发一次 token，不自己重投就没有任何东西会再驱动它。
  void _schedulePushTokenRetry() {
    if (_pushReportRetry >= _pushReportMaxRetry) {
      _logger.w('[Push] push token 上报已达重试上限，等下次冷启动');
      return;
    }
    final attempt = ++_pushReportRetry;
    final session = _pushSession;
    Future<void>.delayed(Duration(seconds: 10 * attempt), () async {
      if (!_canReportDevice || session != _pushSession) return;
      _logger.i('[Push] 第 $attempt 次重投');
      await _runReports();
    });
  }

  /// 注册（仅 API + 存 token，重服务在后台执行）
  Future<User> verifySMS(
      String phoneNumber, String username, String password) async {
    await _finishLastLogout();
    try {
      final response = await _apiService.post(
        '/auth/verify-sms',
        data: {
          'phone_number': phoneNumber,
          'username': username,
          'password': password,
          ...await DeviceIdentity.requestFields(),
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        await _saveLogin(data);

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

  /// 登录（仅 API + 存 token，重服务在后台执行）
  Future<User> login(String phoneNumber, String password) async {
    await _finishLastLogout();
    try {
      final response = await _apiService.post(
        '/auth/login',
        data: {
          'phone_number': phoneNumber,
          'password': password,
          ...await DeviceIdentity.requestFields(),
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        await _saveLogin(data);
        _temporaryPassword = mustChangePassword
            ? (session: AuthSession.refreshToken, password: password)
            : null;

        return User(
          id: data['user_id'],
          phoneNumber: phoneNumber,
          username: '',
        );
      } else {
        throw Exception(_messageOf(response.data) ?? '登录失败');
      }
    } on DioException catch (e) {
      _logger.e('登录失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 桌面上次登出的清除必须在登录之前做完，见 [LocalContentCleaner.finishAccountWipe]。
  Future<void> _finishLastLogout() async {
    try {
      await LocalContentCleaner.finishAccountWipe();
    } catch (e) {
      _logger.w('上次退出的清除没有完成，不能登录: $e');
      throw Exception(AppText(AppLanguageNotifier.currentLanguage())
          .t('desktop_wipe_unfinished'));
    }
  }

  /// 保存登录、注册的响应。响应里没有设备号的是旧版后端，token 属于 default-device。
  Future<void> _saveLogin(Map data) => AuthSession.save(
        token: data['token'] as String,
        refreshToken: data['refresh_token'] as String,
        expiresIn: data['expires_in'],
        deviceId: data['device_id'] as String? ?? AppConfig.defaultDeviceId,
        authState: data['auth_state'] as String? ?? AuthSession.stateFull,
        extra: {
          'user_id': data['user_id'],
          'has_password': data['has_password'] as bool? ?? true,
          AuthSession.mustChangePasswordKey:
              data['must_change_password'] == true,
        },
      );

  /// 登录/注册成功后：初始化加密服务，过登录闸门（ADR 0002）。
  ///
  /// 返回 [KeyGateResult.ready]：本机的钥可用（注册时已生成），调用方再调
  /// [startPostLoginNetworkServices] 并进首页。
  /// 其他结果：进 keyGateScreen 给出的页面，此时不启动 WS、不注册设备。
  ///
  /// 不要在别处直接调 generateIdentityKey：换机用户迁移前生成新钥，
  /// 旧手机的群和单聊历史就再也迁不过来。
  Future<KeyGateResult> prepareIdentityKeyAfterAuth(
    int userId, {
    required bool isRegistration,
  }) async {
    // 上一次的清理做完（或中止）之后才能建新缓存
    await LocalContentCleaner.beginSession(
        MessageCacheService.accountPrefix(userId));
    await LegacyMessageCache.claim(userId);
    await _signalService.initialize(
      userId: userId,
      deviceId: AppConfig.defaultDeviceId,
    );
    return IdentityKeyGate().afterAuth(
      isRegistration: isRegistration,
      onBackgroundError: (e) => _logger.w('核对或上传身份公钥失败: $e'),
    );
  }

  /// 闸门放行后在后台启动 WebSocket、通话、设备注册（调用方不 await）。
  Future<void> startPostLoginNetworkServices() => _initializeNetworkServices();

  /// 网络服务初始化（WebSocket + 通话 + 设备注册）
  Future<void> _initializeNetworkServices() async {
    if (!await CallWake().ensureStarted(passwordChecked: true)) {
      _logger.w('WebSocket 和通话服务没有启动');
    }

    await _registerCurrentDevice();
  }

  static const Duration _cleanTimeout = Duration(seconds: 5);

  /// 登出
  ///
  /// 本机的消息、图片、语音、附件等可读内容一并删掉，见 [LocalContentCleaner]。
  /// 密钥按 userId 隔离存储（keysBox / sessionsBox），手机上永不删除。
  /// 切换账号后重新登录会自动读取对应用户的密钥。
  ///
  /// [wipeKeys] 只对桌面有效（方案 3.3）：连同这个账号在本机的密钥一起清除，之后要用手机
  /// 重新授权，本机其他账号不受影响。可能删掉最后一份密钥，界面上主动登出必须先用 `desktop_logout_confirm`
  /// 让用户确认，再传 true；不传时密钥仍以密文留在本机。
  ///
  /// [notifyServer] 为 true 时先请求后端停用本设备（并清掉 push_token），再清本地数据。
  /// push_token 是设备级凭据：留在后端的话，本账号的推送会继续投到这台手机，
  /// 下一个在这台机器上登录的人会在锁屏看到前一个账号的联系人名和消息预览。
  ///
  /// 注销账号那条路径要传 false —— 服务端删号时已经停用了全部设备，
  /// 此时再带着已失效的 token 发请求会触发 401 拦截器跳登录页，和这里的清理撞车。
  ///
  /// 带设备号的 token 登出时，由服务器停用本机那一行（待授权的不停用），客户端不另发停用请求。
  /// 下面的停用只针对升级前的 token。
  ///
  /// [deactivateDevice] 为 false 时不停用设备：迁移询问页上登出用。这台手机还没
  /// 注册过设备，后端按 (user_id, device_type) 定位，停用的会是旧手机那一行。
  /// 身份钥只读时（账号已在另一台设备上使用）同理，不管传什么都不停用。
  ///
  /// [keepContent]：聊天记录也留在本机，账号被封禁时用。
  Future<void> logout({
    bool notifyServer = true,
    bool deactivateDevice = true,
    bool wipeKeys = false,
    bool keepContent = false,
  }) async {
    _loggingOut = true;
    forgetTemporaryPassword();
    // 不等网络，从现在起来电推送不再响，好友名也不留给下一个账号
    CallWake().sessionEnded();
    // 下面的请求可能触发 token 失效处理，把 user_id 清掉，要先取出来
    final userId = getCurrentUserId();
    final account =
        userId == null ? null : MessageCacheService.accountPrefix(userId);
    final wipeAccount = wipeKeys && DesktopCaps.isDesktop && account != null;
    try {
      // 先作废本地推送状态，再发网络请求——顺序是这段的要害。
      // deactivate 要等网络，这期间 _schedulePushTokenRetry（10/20/30 秒）和
      // _refreshPushTokenLater 的重投都还活着，它们的守卫比对的是调用时捕获的
      // _pushSession，先自增才能让它们自己退出；否则一次重投就把 push_token
      // 原地写回后端，这个方法做的清理全白费。
      // 断开之前挂断：之后挂断发不出去，通话界面也没了，麦克风还开着
      CallService().endForDeviceRemoval();
      WebSocketService().disconnect();
      _pushSession++;
      _registeredPushToken = null;
      _pendingPushToken = null;
      _pendingPushProvider = null;
      _rowProvider = null;
      _reportedCall = null;
      _pushReportRetry = 0;
      // 在下面可能清掉登录态的请求之前记下，中途退出也能补做
      if (wipeAccount) await LocalContentCleaner.markAccountWipe(account);

      // 通知后端的两件事都必须在清 Hive 之前发——token 一清就没法鉴权。
      // 两件事各自 try/catch：停用设备失败不能连带着让凭据作废不掉，反之亦然。
      final box = Hive.box(AppConfig.userBox);
      // refresh token 必须在发任何请求之前取出来。下面停用设备走的是同一个 ApiService
      // 单例，拦截器在 access token 已失效、续期又没成功（网络抖动 / 5xx / 超时）时会走
      // _handleTokenInvalid()，把 token 和 refresh_token 从 box 里删掉；等到发登出请求时
      // 再读就只剩空串，那个仍然有效、还有 180 天寿命的 refresh token 就永远作废不掉了。
      final refreshToken = AuthSession.refreshToken;
      final legacyDevice = AuthSession.isLegacyDevice;
      if (notifyServer) {
        // 一、停用本设备（并清掉 push_token）。
        //
        // 只在真正会注册设备行的原生平台上发：_resolveDeviceType() 把 web 和桌面端
        // 都兜底成 'android'，而后端只按 (user_id, device_type) 定位设备，
        // 于是在 web 上登出会把用户真实 Android 手机那一行的 push_token 抹掉，
        // 而且两端日志都只报"停用成功"（0 行受影响不算错误），问题会长期静默。
        if (legacyDevice &&
            deactivateDevice &&
            !_signalService.identityReadOnly &&
            (debugIsMobile ??
                (!kIsWeb && (Platform.isIOS || Platform.isAndroid)))) {
          try {
            // 登出不能为了停用设备把人卡住：Dio 默认 connect/receive 各 30 秒，
            // 碰上 401 续期重试链路最坏要两三分钟，而两个调用点都没有 loading 遮罩。
            await _deviceService
                .deactivateDevice(_resolveDeviceType())
                .timeout(const Duration(seconds: 5));
          } catch (e) {
            // 网络不通或超时都不能阻塞登出。后端另有兜底：下一个账号在这台机器登录、
            // 并且真正拿到 push_token 时，会把本账号的设备行摘掉。
            _logger.w('停用设备失败，本地登出继续: $e');
          }
        }

        // 二、让服务端作废这台设备的 token。不发的话"登出"在服务端只意味着不再收推送：
        // access token（30 天）和 refresh token（180 天）都还能照常鉴权，
        // 而 refresh token 和 access token 结构一致，既能直接当 Bearer token 用，
        // 也能换出全新的 access token，所以两个都要送上去。
        //
        // 不限平台：凭据作废和设备类型无关，web / 桌面端同样要作废。
        try {
          // 3 秒而不是 5 秒：这两个请求只能串行（登出会把 access token 拉黑，
          // 先发登出就会让停用设备拿 2201），超时是累加的，而调用点没有 loading 遮罩。
          // 作废凭据在服务端只是一次 Redis 写，3 秒对能用的网络绰绰有余；
          // 真遇到 3 秒都不够的网络，上一步的 5 秒也早耗光了。
          // 带设备号的没有上一步，停用设备行也靠这个请求，给 5 秒。
          await _apiService.post(
            '/auth/logout',
            data: {
              'refresh_token': refreshToken,
              // 本机的钥会删掉，重新登录不能再直接拿到正式会话
              if (wipeAccount) 'forget_identity': true,
            },
          ).timeout(Duration(seconds: legacyDevice ? 3 : 5));
        } catch (e) {
          // 同样不能阻塞登出。代价是这次的 token 会一直有效到自然过期——
          // 本地凭据已经清掉，用户无感，但服务端那边确实没作废成功。
          _logger.w('作废服务端 token 失败，本地登出继续: $e');
        }
      }

      await box.clear();
      if (userId != null) _signalService.endSession(userId);

      // 登录态清掉之后再删：进行中的同步核对账号后会中止，不会把消息写回来。
      // ⚠️ 手机不清除 keysBox / sessionsBox —— 密钥按 userId 隔离存储，永不删除
      if (wipeAccount) {
        await LocalContentCleaner.wipeAccount(account)
            .timeout(_cleanTimeout, onTimeout: () {});
      } else if (account != null && keepContent) {
        LocalContentCleaner.leave(account);
      } else if (account != null) {
        await LocalContentCleaner.wipe(account)
            .timeout(_cleanTimeout, onTimeout: () {});
      }

      _logger.i(wipeAccount ? '用户已登出（本机密钥一并清除）' : '用户已登出（密钥按用户隔离保留）');
    } finally {
      // 必须复位，否则下次登录后 push token 一条都上报不出去
      _loggingOut = false;
    }
  }

  /// 删除账号
  Future<void> deleteAccount() async {
    try {
      final response = await _apiService.delete(
        '/auth/account',
        data: {'confirmation': 'DELETE'},
      );

      if (response.data['code'] == 200) {
        // 删除成功，清除本地数据。
        // 服务端注销时已停用全部设备，不要再发停用请求（token 已失效，会触发 401 跳转）。
        await logout(notifyServer: false, wipeKeys: true);
        _logger.i('账号已删除');
      } else {
        throw Exception(response.data['msg'] ?? '删除账号失败');
      }
    } on DioException catch (e) {
      _logger.e('删除账号失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 检查是否已登录
  bool isLoggedIn() {
    // 延迟执行的上报可能赶在关闭本机数据之后才到
    if (!Hive.isBoxOpen(AppConfig.userBox)) return false;
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    return token != null && token.isNotEmpty;
  }

  /// 获取当前用户 ID
  /// 统一转为 int?，避免 iOS 与 H5 行为差异（Hive 可能返回 double/String 导致聊天 isMine 判断错误）
  int? getCurrentUserId() {
    final box = Hive.box(AppConfig.userBox);
    final raw = box.get('user_id');
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is double) return raw.toInt();
    if (raw is String) return int.tryParse(raw);
    return null;
  }

  /// 获取当前 token
  String? getToken() {
    final box = Hive.box(AppConfig.userBox);
    return box.get('token');
  }

  /// 本地缓存的「是否已设置密码」。
  /// null 表示未知（老用户升级后首次启动），需调用 [refreshHasPassword] 向服务端确认。
  bool? hasPassword() {
    final box = Hive.box(AppConfig.userBox);
    final raw = box.get('has_password');
    if (raw is bool) return raw;
    return null;
  }

  /// 从服务器刷新 has_password 并写入本地缓存
  /// 同一份资料里的通知预览设置顺带告诉系统来电界面。
  Future<bool> refreshHasPassword() async {
    final userId = getCurrentUserId();
    final session = AuthSession.refreshToken;
    try {
      final response = await _apiService.get('/auth/profile');
      if (response.data['code'] != 200) {
        throw Exception(response.data['msg'] ?? '获取用户信息失败');
      }
      final profile = response.data['data'];
      if (getCurrentUserId() == userId) {
        unawaited(SystemCallAlert()
            .setNamePreview(profile['notification_preview'] != false));
      }
      final has = profile['has_password'] as bool? ?? true;
      await Hive.box(AppConfig.userBox).put('has_password', has);
      // 期间改过密码、换过账号的，这份资料已经过时
      if (profile['must_change_password'] == true &&
          session == AuthSession.refreshToken) {
        _onMustChangePassword();
      }
      return has;
    } on DioException catch (e) {
      _logger.e('获取用户信息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 要先设置或修改密码才能进首页（正在查，或正停在强制设置密码页）。
  /// 期间不连 WS，点通知也不进聊天页。
  bool get passwordSetupPending => _passwordPageOpen || mustChangePassword;
  set passwordSetupPending(bool value) => _passwordPageOpen = value;
  bool _passwordPageOpen = false;

  /// 用的是管理员生成的临时密码，改掉之前服务器不放行其他接口。
  bool get mustChangePassword =>
      Hive.isBoxOpen(AppConfig.userBox) && AuthSession.mustChangePassword;

  /// 启动页或登录页正在决定去哪一页：这期间得知要先改密码只记下，由它们自己打开。
  bool enteringApp = false;

  /// 刚才登录用的临时密码，改密码时不用再填一遍。只在内存里，换了登录态就不算数。
  ({String session, String password})? _temporaryPassword;

  String? get temporaryPassword {
    final saved = _temporaryPassword;
    return saved != null &&
            mustChangePassword &&
            saved.session == AuthSession.refreshToken
        ? saved.password
        : null;
  }

  void forgetTemporaryPassword() => _temporaryPassword = null;

  @visibleForTesting
  set debugTemporaryPassword(String? value) => _temporaryPassword = value == null
      ? null
      : (session: AuthSession.refreshToken, password: value);

  static const Duration _hasPasswordTimeout = Duration(seconds: 3);

  /// 已登录、身份钥就绪之后，进首页之前调用：没有密码的老账号要先设密码。
  ///
  /// 缓存是「有密码」时不等网络，只在后台刷新。其他情况以服务器这次的回答为准，
  /// 查不到（断网、超时）就放行，不能把人拦在一个断网时提交不了的页面上，
  /// 连上 WebSocket 后由 [recheckPassword] 补查。
  Future<bool> mustSetPassword() async {
    if (mustChangePassword) return _passwordPageOpen = true;
    if (hasPassword() == true) {
      unawaited(refreshHasPassword().catchError((Object _) => true));
      return false;
    }
    _passwordPageOpen = true;
    try {
      final has = await refreshHasPassword().timeout(_hasPasswordTimeout);
      _passwordPageOpen = !has || mustChangePassword;
    } catch (e) {
      _logger.w('查不到是否已设密码，先放行: $e');
      _passwordPageOpen = mustChangePassword;
    }
    return _passwordPageOpen;
  }

  bool _recheckingPassword = false;

  /// 测试缝：当前通话状态。
  @visibleForTesting
  CallState Function() debugCallState = () => CallService().state;

  /// 通话页结束后还会停 1.5 秒显示结果，并在这期间发通话记录，等它自己关掉。
  static const Duration _afterCallDelay = Duration(seconds: 3);

  /// 进首页时没查到有没有密码、WebSocket 连上之后再查一次，没有就换到强制设置密码页。
  /// 正在通话时等结束再换。桌面常驻不重启，也靠这里拦。
  @visibleForTesting
  Future<void> recheckPassword() async {
    final userId = getCurrentUserId();
    bool stillNeeded() =>
        isLoggedIn() &&
        !_loggingOut &&
        getCurrentUserId() == userId &&
        hasPassword() != true &&
        !passwordSetupPending;
    if (_recheckingPassword || !stillNeeded()) return;
    _recheckingPassword = true;
    try {
      if (await refreshHasPassword()) return;
      while (debugCallState() != CallState.idle) {
        await Future<void>.delayed(_afterCallDelay);
        // 刚结束的话再等一轮，让通话页关掉
        if (debugCallState() == CallState.idle) {
          await Future<void>.delayed(_afterCallDelay);
        }
      }
      // 等的时候可能已经登出、换了账号，或在资料页设好了密码；身份钥要先处理时由闸门页接着查
      final navigator = navigatorKey.currentState;
      if (!stillNeeded() ||
          navigator == null ||
          IdentityKeyGate().localResult() != KeyGateResult.ready) {
        return;
      }
      passwordSetupPending = true;
      unawaited(_syncCallAlert());
      // 设好之后由那一页重新连接
      WebSocketService().disconnect();
      unawaited(navigator.pushAndRemoveUntil(
        MaterialPageRoute(
            builder: (_) => const SetPasswordScreen(isForced: true)),
        (route) => false,
      ));
    } catch (e) {
      _logger.w('查不到是否已设密码，下次连上再查: $e');
    } finally {
      _recheckingPassword = false;
    }
  }

  /// 设置或修改密码。
  /// 老用户首次设置时 oldPassword 传 null；已有密码时必填。
  /// 服务端会作废包括当前设备在内的所有旧 token，
  /// 因此必须用返回的新 token 覆盖本地存储，否则会立刻被踢下线。
  Future<void> setPassword({
    String? oldPassword,
    required String newPassword,
  }) async {
    // 升级前的 token 不能改密码。要在排队之前换，见 ApiService._handleLegacySession
    await _upgradeSession();
    return _changeTokens(() => _setPassword(oldPassword, newPassword));
  }

  Future<void> _setPassword(String? oldPassword, String newPassword) async {
    try {
      final response = await _apiService.post(
        '/auth/password',
        data: {
          if (oldPassword != null) 'old_password': oldPassword,
          'new_password': newPassword,
        },
      );

      if (response.data['code'] != 200) {
        _dropRejectedPassword(response.data);
        throw Exception(_messageOf(response.data) ?? '设置密码失败');
      }

      final data = response.data['data'];
      // 设备号和授权状态沿用原来的
      await AuthSession.save(
        token: data['token'] as String,
        refreshToken: data['refresh_token'] as String,
        expiresIn: data['expires_in'],
        extra: {
          'has_password': true,
          AuthSession.mustChangePasswordKey: false,
        },
      );
      forgetTemporaryPassword();
      _logger.i('密码设置成功，本地 token 已更新');
    } on DioException catch (e) {
      _logger.e('设置密码失败', error: e);
      _dropRejectedPassword(e.response?.data);
      throw Exception(_handleError(e));
    }
  }

  /// 记着的临时密码不对或过期了（管理员又生成了一个）：丢掉，让用户自己填。
  void _dropRejectedPassword(Object? body) {
    if (body is Map &&
        const [
          IdentityKeyUploadException.codePasswordIncorrect,
          ApiService.codeTempPasswordExpired,
        ].contains(body['code'])) {
      forgetTemporaryPassword();
    }
  }

  /// 密码强度校验。返回 null 表示合法，否则返回 i18n key。
  /// 规则与后端 utils.ValidatePassword 一一对应，改动需同步两侧。
  /// phone 传完整手机号（形如 +8613800138000），为空则跳过手机号检查。
  static String? validatePasswordKey(String password, String phone) {
    final runeLen = password.runes.length;
    if (runeLen < 8) return 'login_password_too_short';
    if (runeLen > 64) return 'login_password_too_long';
    // bcrypt 对超过 72 字节的输入直接报错，中文 3 字节/字，必须按字节数拦
    if (utf8.encode(password).length > 72) {
      return 'login_password_too_many_bytes';
    }
    if (RegExp(r'^\d+$').hasMatch(password)) return 'login_password_all_digits';
    // 与后端一致：对手机号数字串所有长度 >= 9 的后缀逐个做包含检查
    final digits = phone.startsWith('+') ? phone.substring(1) : phone;
    for (var i = 0; i + 9 <= digits.length; i++) {
      if (password.contains(digits.substring(i))) {
        return 'login_password_contains_phone';
      }
    }
    return null;
  }

  /// 响应里的错误说明，没有时为 null。
  String? _messageOf(Object? body) {
    if (body is! Map) return null;
    final key = switch (body['code']) {
      ApiService.codeTempPasswordExpired => 'login_temp_password_expired',
      ApiService.codeAccountBanned => 'login_account_banned',
      _ => null,
    };
    if (key != null) {
      return AppText(AppLanguageNotifier.currentLanguage()).t(key);
    }
    return body['msg'] as String?;
  }

  /// 错误处理
  String _handleError(DioException e) {
    if (e.response != null) {
      final message = _messageOf(e.response?.data);
      if (message != null) return message;
      return '请求失败: ${e.response?.statusCode}';
    } else if (e.type == DioExceptionType.connectionTimeout) {
      return '连接超时，请检查网络';
    } else if (e.type == DioExceptionType.receiveTimeout) {
      return '接收超时，请重试';
    } else {
      return '网络错误，请检查网络连接';
    }
  }

  Future<void> _registerCurrentDevice() async {
    if (!_canReportDevice) return;
    try {
      final registration = await _pushTokenService.getRegistration();
      if (registration == null) {
        _logger.i('[Push] 当前平台无需注册推送设备');
        return;
      }

      final token = registration.token;
      final deviceType = _resolveDeviceType();

      // 有 token 就走统一的串行上报，避免和原生 token 刷新事件并发注册同一个 token
      if (token != null && token.isNotEmpty) {
        await _reportPushToken(token, registration.provider, force: true);
        return;
      }

      // 没拿到 token 也要建设备行（device_id / 名称 / last_seen_at），但不携带
      // push_token 字段：送空值会覆盖掉库里已有的有效 token
      // （iOS 冷启动 APNs token 晚到就会踩到）。
      // 等授权弹窗期间可能已登出或变成待授权
      if (!_canReportDevice) return;
      _rowProvider = registration.provider;
      _reportedCall = null;
      _pushReportRetry = 0;
      await _runReports();

      // iOS 首次授权时 token 可能稍后才可用，补一次延迟刷新。
      _refreshPushTokenLater(deviceType: deviceType);
    } catch (e) {
      _logger.w('[Push] 设备注册失败（不影响登录）: $e');
    }
  }

  void _refreshPushTokenLater({required String deviceType}) {
    final session = _pushSession;
    Future<void>.delayed(const Duration(seconds: 10), () async {
      if (!_canReportDevice || session != _pushSession) return;
      try {
        final registration = await _pushTokenService.getRegistration();
        final token = registration?.token;
        if (registration == null || token == null || token.isEmpty) {
          _logger.i('[Push] 延迟刷新 token 仍为空，跳过更新');
          return;
        }
        if (_registeredPushToken == token || _reportingPushToken) {
          _logger.i('[Push] 延迟刷新 token 已由上报通道处理，跳过更新');
          return;
        }
        await _deviceService.updatePushToken(
          deviceType: deviceType,
          pushProvider: registration.provider,
          pushToken: token,
        );
        // 请求期间登出/换账号：结果不能记账，否则会把上一会话的 token 记成
        // "已上报"，下一个账号登录时会被去重挡掉、设备行永远建不出来
        if (!isLoggedIn() || session != _pushSession) return;
        _registeredPushToken = token;
        _logger.i('[Push] 延迟兜底刷新 token 成功');
      } catch (e) {
        _logger.w('[Push] 延迟刷新 token 失败: $e');
      }
    });
  }

  String _resolveDeviceType() => DeviceIdentity.deviceType ?? 'android';
}
