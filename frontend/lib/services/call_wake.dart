// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hive/hive.dart';
import 'package:logger/logger.dart';

import '../config/app_config.dart';
import '../main.dart' show navigatorKey;
import '../platform/desktop_caps.dart';
import '../ui/screens/call/incoming_call_overlay.dart';
import '../utils/debug_log_buffer.dart';
import 'auth_service.dart';
import 'call_alert_coordinator.dart';
import 'call_service.dart';
import 'key_migration/identity_key_gate.dart';
import 'local_content_cleaner.dart';
import 'push_token_service.dart';
import 'signal_protocol_service.dart';
import 'system_call_alert.dart';
import 'websocket_service.dart';

/// iOS 重启后还没解锁过时，本机数据文件读不到。这时打开 Hive 会当成文件损坏而截断或重建，
/// 密钥和聊天记录就没了。所以在 `Hive.initFlutter()` 之前先等到系统说可以读。
///
/// 原生的 `isProtectedDataAvailable` 要回答的是「重启后解锁过没有」，不是「现在有没有锁屏」：
/// UIApplication 的同名属性在每次锁屏后都是 false，照搬的话锁屏来电会一直等到解锁。
class ProtectedData {
  static final ProtectedData _instance = ProtectedData();
  static ProtectedData get instance => _instance;

  static const MethodChannel _channel = MethodChannel('secure_chat/push');

  /// 事件可能在处理器装好之前就发过了，隔一会儿再问一次。
  static const Duration _retryDelay = Duration(seconds: 1);

  Completer<void> _changed = Completer<void>();

  /// 原生的 `onProtectedDataAvailable`。
  void onAvailable() {
    if (!_changed.isCompleted) _changed.complete();
  }

  /// 只有原生明确回答可读才返回。出错、没有实现都继续等，宁可不启动也不能碰文件。
  Future<void> wait() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    var logged = false;
    while (true) {
      _changed = Completer<void>();
      Object? answer;
      try {
        answer =
            await _channel.invokeMethod<Object?>('isProtectedDataAvailable');
      } catch (e) {
        answer = e;
      }
      if (answer == true) return;
      if (!logged) {
        logged = true;
        DebugLogBuffer.instance.add('[Launch] 本机数据还读不到，等解锁: $answer');
      }
      await _changed.future.timeout(_retryDelay, onTimeout: () {});
    }
  }
}

/// 不依赖界面的启动：连长连接、初始化通话服务、启动系统来电的协调器。
/// 见 docs/background-call-ringing-plan.md 5.3。
///
/// 正常打开、被推送拉起都走 [ensureStarted]，先后发生也只初始化一次。
class CallWake {
  static final CallWake _instance = CallWake.withDependencies();
  factory CallWake() => _instance;

  @visibleForTesting
  CallWake.withDependencies({
    SystemCallAlert? alert,
    CallService? callService,
    WebSocketService? wsService,
    void Function()? startCalls,
  })  : _injectedAlert = alert,
        _callService = callService,
        _ws = wsService ?? WebSocketService(),
        _startCalls = startCalls ?? _initializeCalls;

  final SystemCallAlert? _injectedAlert;

  /// 用到时才取，创建它要注册通道。
  late final SystemCallAlert _alert = _injectedAlert ?? SystemCallAlert();
  final CallService? _callService;
  final WebSocketService _ws;
  final void Function() _startCalls;
  final Logger _logger = createLogger();

  CallService get _calls => _callService ?? CallService();

  /// 接听并推出通话页，由来电管理器设置。默认只接听。
  Future<void> Function(String callId, int remoteUserId)? presentAnsweredCall;

  /// 点了接听但没能接通，由界面提示。
  void Function(String callId, int fromUserId) onAnswerFailed =
      (_, __) => IncomingCallManager().showAnswerFailed();

  StreamSubscription<SystemCallEvent>? _eventSub;
  AppLifecycleListener? _lifecycle;
  StreamSubscription<BoxEvent>? _sessionSub;
  CallAlertCoordinator? _coordinator;

  /// 已经为哪个账号初始化过。
  int? _startedFor;

  /// 启动过，后来被闸门停掉：恢复就绪时要重新启动。
  bool _suspended = false;

  /// 本次启动已向服务器问过有没有密码（或查不到而放行）。
  bool _passwordChecked = false;

  /// 还没交给协调器的事件：本机数据没打开，或闸门还没查。
  final List<SystemCallSignal> _held = [];
  static const int _maxHeld = 16;

  /// 正在执行和排着队的，闲着时为 null。
  Future<bool>? _busy;

  bool get started => _startedFor != null;

  CallAlertCoordinator? get coordinator => _coordinator;

  /// 这通来电由谁呈现，见 [CallAlertCoordinator.presentationFor]。
  CallPresentation presentationFor(String? callId) =>
      _coordinator?.presentationFor(callId) ?? CallPresentation.inApp;

  /// 用户已经在系统界面上点了接听，启动页不必再停留。
  bool get hasPendingAnswer =>
      _held.any((e) => e is SystemCallAnswer) ||
      (_coordinator?.hasPendingAnswer ?? false);

  final _pendingAnswer = ValueNotifier(false);

  /// [hasPendingAnswer] 变化时通知。通话结束的事件先到别的监听者那里时，它还没变，要等这里。
  ValueListenable<bool> get pendingAnswer => _pendingAnswer;

  void _syncPendingAnswer() => _pendingAnswer.value = hasPendingAnswer;

  /// 开始接收原生的事件。不碰本机数据，越早越好。
  void attach() {
    _eventSub ??= _alert.events.listen((event) {
      if (event is! SystemCallSignal) return;
      if (_held.length >= _maxHeld) _held.removeAt(0);
      _held.add(event);
      _syncPendingAnswer();
      unawaited(ensureStarted());
    });
  }

  /// 本机数据打开之后调用：被推送拉起时原生已经在响铃，不等界面，立刻启动。
  /// 平时什么都不做，由界面启动。
  Future<void> startIfPending() async {
    attach();
    final pending = await _alert.takePending();
    _hold(pending);
    if (_held.isNotEmpty) await ensureStarted();
  }

  void _hold(PendingSystemCalls pending) {
    _held.addAll([...pending.incoming, ...pending.actions]);
    _syncPendingAnswer();
  }

  /// 可以重复调用。返回是否已经启动；没登录、身份钥要先处理、要先设密码时不启动，
  /// 正在响的系统来电以失败结束。
  ///
  /// [passwordChecked]：界面已经查过有没有密码并放行。没有查过时只认本机缓存的「有密码」。
  Future<bool> ensureStarted({bool passwordChecked = false}) =>
      _serialized(() => _ensureStarted(passwordChecked: passwordChecked));

  Future<bool> _ensureStarted({bool passwordChecked = false}) async {
    // 本机数据还没打开：事件留着，打开后由 [startIfPending] 处理。这里绝不自己打开
    if (!Hive.isBoxOpen(AppConfig.userBox) ||
        !Hive.isBoxOpen(AppConfig.keysBox) ||
        !Hive.isBoxOpen(AppConfig.sessionsBox)) {
      return false;
    }
    if (passwordChecked) _passwordChecked = true;
    final userId = await _allowedUser();
    if (userId == null) {
      await _close();
      return false;
    }
    if (_startedFor != userId) {
      // 换了账号：好友名不留给下一个账号
      if (started) unawaited(_alert.setFriendNames(const {}));
      _coordinator?.failAll();
      _stop();
      final capabilities = await _alert.capabilities();
      // 没问到时先当作 iOS 有系统界面：真没有的话 [SystemCallAlert.show] 会说没有响，
      // 照样由应用内响；反过来会两边一起响
      final system = capabilities.system ||
          (capabilities.reason == SystemCallCapabilities.unavailable &&
              defaultTargetPlatform == TargetPlatform.iOS);
      // 冷启动时还没有注册设备，不知道通知关没关
      await PushTokenService().refreshPermission();
      if (await _allowedUser() != userId) {
        await _close();
        return false;
      }
      _start(userId, system);
    }
    _publishReady(userId);
    // 不等连上：断网时会等很久，后面的接听、挂断还要处理
    unawaited(_ws.ensureAlive().catchError((Object e) {
      _logger.w('WebSocket 连接失败: $e');
    }));
    _hold(await _alert.takePending());
    // 等的时候可能已经登出
    if (await _allowedUser() != userId) {
      await _close();
      return false;
    }
    for (final event in _takeHeld()) {
      _coordinator?.handle(event);
    }
    _syncPendingAnswer();
    return true;
  }

  /// 登录态、身份钥、密码或通知权限变了之后调用：把能不能接来电告诉原生，并返回结果。
  /// 不能接时正在响的系统来电以失败结束。没启动过的不负责启动，被闸门停掉的恢复后重新启动。
  Future<bool> syncReady() => _serialized(() async {
        if (!Hive.isBoxOpen(AppConfig.userBox) ||
            !Hive.isBoxOpen(AppConfig.keysBox) ||
            !Hive.isBoxOpen(AppConfig.sessionsBox)) {
          return false;
        }
        final userId = await _allowedUser();
        if (userId == null) {
          await _close();
          return false;
        }
        if (!started && _suspended && !await _ensureStarted()) return false;
        return _publishReady(userId);
      });

  bool _publishReady(int userId) {
    final ready = !PushTokenService().callAlertsBlocked;
    unawaited(_alert.setReady(ready, userId: ready ? userId : null));
    return ready;
  }

  /// 好友名的镜像，系统来电界面用。登出之后才到的好友列表不写，免得留给下一个账号。
  void setFriendNames(Map<int, String> names) {
    if (started) unawaited(_alert.setFriendNames(names));
  }

  /// 登出、登录失效时调用。不等网络，立刻生效：这之后的来电推送不再响。
  void sessionEnded() {
    unawaited(_alert.setReady(false));
    unawaited(_alert.setFriendNames(const {}));
    _coordinator?.failAll();
    _stop();
    _suspended = false;
    _passwordChecked = false;
    _held.clear();
    _syncPendingAnswer();
  }

  /// 界面联网核对后发现不能进首页：停掉已经启动的，正在响的来电以失败结束。
  Future<void> gateClosed() => _serialized(() async {
        final wasStarted = started;
        await _close();
        if (!wasStarted) return true;
        // 响铃中的只在本机结束，不替用户拒接；要在断开之前，通话中的才发得出挂断
        _calls.endForDeviceRemoval();
        _ws.disconnect();
        return true;
      });

  /// 逐个执行。出错只记日志：调用方多半不等结果，等的也不能卡在启动页。
  Future<bool> _serialized(Future<bool> Function() action) {
    final previous = _busy;
    late final Future<bool> result;
    result = (previous == null
            ? Future.sync(action)
            : previous.then((_) => action()))
        .catchError((Object e) {
      _logger.e('启动通话服务失败', error: e);
      return false;
    }).whenComplete(() {
      if (identical(_busy, result)) _busy = null;
    });
    return _busy = result;
  }

  /// 登录了、身份钥就绪、不用先设密码，才返回用户号。只看本机的结果，不联网。
  Future<int?> _allowedUser() async {
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    final userId = num.tryParse('${box.get('user_id')}')?.toInt();
    if (token is! String || token.isEmpty || userId == null) return null;
    if (LocalContentCleaner.unfinishedLogout) return null;

    final signal = SignalProtocolService();
    // 重复初始化会清掉内存里的密钥，正在解密的来电会受影响
    if (signal.currentUserId != userId) {
      await signal.initialize(
          userId: userId, deviceId: AppConfig.defaultDeviceId);
    }
    if (!signal.isIdentityKeyReady ||
        IdentityKeyGate().localResult() != KeyGateResult.ready) {
      return null;
    }
    final auth = AuthService();
    // 登出要先请求服务器，这期间 token 还在
    if (auth.loggingOut) return null;
    if (auth.passwordSetupPending) return null;
    if (!_passwordChecked && auth.hasPassword() != true) return null;
    return userId;
  }

  /// 中间没有 await：先订阅再连接，连上后补投的 offer 才不会漏。
  void _start(int userId, bool systemCalls) {
    _startedFor = userId;
    _suspended = false;
    // 登录失效时不经过登出，直接清掉 token
    _sessionSub =
        Hive.box(AppConfig.userBox).watch(key: 'token').listen((event) {
      if (event.deleted || event.value == null) sessionEnded();
    });
    if (!DesktopCaps.calls) return;
    if (!DesktopCaps.isDesktop) {
      final coordinator = _coordinator = CallAlertCoordinator(
        callService: _calls,
        alert: _alert,
        systemCalls: systemCalls,
        ensureAlive: _ws.ensureAlive,
        isConnected: () => _ws.isConnected,
        onConnected: _ws.onConnected,
        presentAnsweredCall: (callId, from) =>
            (presentAnsweredCall ?? _answerOnly)(callId, from),
        onAnswerFailed: (callId, from) => onAnswerFailed(callId, from),
        onPendingAnswerChanged: _syncPendingAnswer,
        lifecycle: WidgetsBinding.instance.lifecycleState,
      );
      _lifecycle =
          AppLifecycleListener(onStateChange: coordinator.didChangeLifecycle);
    }
    _startCalls();
    _logger.i('通话服务已初始化');
  }

  Future<void> _answerOnly(String callId, int remoteUserId) =>
      _calls.answerIncoming(callId);

  static void _initializeCalls() {
    CallService().initialize();
    IncomingCallManager().initialize(navigatorKey);
  }

  /// 不允许启动：告诉原生不要再响，手上的来电全部以失败结束。
  Future<void> _close() async {
    unawaited(_alert.setReady(false));
    _coordinator?.failAll();
    _suspended = _suspended || started;
    _stop();
    if (!AuthService().isLoggedIn()) {
      _suspended = false;
      _passwordChecked = false;
    }
    _hold(await _alert.takePending());
    final events = _takeHeld();
    _syncPendingAnswer();
    final ids = {
      for (final event in events)
        if (event is! SystemCallDecline) event.callId
    };
    for (final callId in ids) {
      unawaited(_alert.end(callId, SystemCallEndReason.failed));
    }
    for (final event in events) {
      if (event is! SystemCallIncoming) {
        unawaited(_alert.ackPending(event.callId));
      }
    }
    final answered = events.whereType<SystemCallAnswer>().firstOrNull;
    if (answered != null) onAnswerFailed(answered.callId, answered.fromUserId);
  }

  List<SystemCallSignal> _takeHeld() {
    final events = _held.toList();
    _held.clear();
    return events;
  }

  void _stop() {
    _startedFor = null;
    _coordinator?.dispose();
    _coordinator = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    _sessionSub?.cancel();
    _sessionSub = null;
  }

  /// 模拟重新启动。
  @visibleForTesting
  void debugReset() {
    _stop();
    _eventSub?.cancel();
    _eventSub = null;
    _held.clear();
    _suspended = false;
    _passwordChecked = false;
    _busy = null;
    _syncPendingAnswer();
  }
}
