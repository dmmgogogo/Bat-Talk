// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 管理员生成的临时密码：用它登录后先改密码，改掉之前不请求别的接口；账号被封禁时退出但保留本机内容。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/api_service.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_wake.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/update/update_coordinator.dart';
import 'package:bat_talk/services/update_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/key_gate_screen.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/screens/auth/migration_prompt_screen.dart';
import 'package:bat_talk/ui/screens/auth/set_password_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

/// 所有请求都连到本机的假后端，不会连服务器。
class _LocalOnly extends HttpOverrides {
  _LocalOnly(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory =
            (uri, _, __) => Socket.startConnect('127.0.0.1', port);
}

String _jwt(String label, {bool expired = false}) {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 +
      (expired ? -10 : 86400);
  return '${seg({'alg': 'none'})}.${seg({'exp': exp, 'l': label})}.$label';
}

const _device = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _temp = 'Tmp-9f3kQ2xZ';
const _fresh = 'fresh-pass-1';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final signal = SignalProtocolService();
  final auth = AuthService();
  final ws = WebSocketService();
  late HttpServer backend;
  late Directory dir;
  late Box user;
  late int sockets;

  /// 服务器上的状态。除改密码、登出、读自己资料外，[mustChange] 时一律 403 + 2711。
  var mustChange = false;
  var banned = false;

  /// 不收没有设备号的 token（标签是 legacy 的），和后端一样先于要改密码判断。
  var requireDevice = false;

  /// 换证之后才要求改密码，换来的会话是待授权的。
  var mustChangeAfterBind = false;
  var authState = AuthSession.stateFull;
  String? serverFingerprint;
  Map? loginReply;
  Map? passwordReply;

  /// 响应已经定了，等它完成才发回去。
  Completer<void>? holdReply;
  final requests = <({String path, Map body, String? token})>[];
  Iterable<Map> to(String path) =>
      requests.where((r) => r.path == path).map((r) => r.body);
  List<String> paths() => [for (final r in requests) r.path];

  Map<String, dynamic> session(String label) => {
        'token': _jwt(label),
        'refresh_token': '$label-refresh',
        'expires_in': 1,
        'device_id': _device,
        'auth_state': authState,
        'user_id': 42,
        'has_password': true,
        'must_change_password': mustChange,
      };

  setUpAll(() async {
    backend = await HttpServer.bind('127.0.0.1', 0);
    HttpOverrides.global = _LocalOnly(backend.port);
    backend.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final path = req.uri.path.replaceFirst('/api/v1', '');
      Object? body;
      try {
        body = jsonDecode(text);
      } catch (_) {}
      requests.add((
        path: path,
        body: body is Map ? body : {},
        token: req.headers.value('authorization')?.replaceFirst('Bearer ', '')
      ));
      var status = 200;
      Map reply;
      if (banned && path != '/auth/login') {
        reply = {'code': 2713, 'msg': 'banned'};
      } else if (requireDevice &&
          '${requests.last.token}'.endsWith('.legacy') &&
          path != '/auth/device-session') {
        reply = {'code': 2305, 'msg': 'upgrade'};
      } else if (path == '/auth/login') {
        reply = loginReply ?? {'code': 200, 'data': session('login')};
      } else if (path == '/auth/password') {
        reply = passwordReply ?? {};
        if (passwordReply == null) {
          mustChange = false;
          // 真实的响应里没有设备号和授权状态
          reply = {
            'code': 200,
            'data': {
              'token': _jwt('changed'),
              'refresh_token': 'changed-refresh',
              'expires_in': 1
            }
          };
        }
      } else if (path == '/auth/profile') {
        reply = {
          'code': 200,
          'data': {'has_password': true, 'must_change_password': mustChange}
        };
      } else if (path == '/auth/logout') {
        reply = {'code': 200, 'data': {}};
      } else if (mustChange) {
        status = 403;
        reply = {'code': 2711, 'msg': '请先修改密码'};
      } else if (path == '/auth/refresh-token') {
        reply = {'code': 200, 'data': {'token': _jwt('renewed')}};
      } else if (path == '/auth/device-session') {
        // 真实后端一律给待授权的，转正见 device_session_test；这里只有测转正途中时才给
        if (mustChangeAfterBind) authState = AuthSession.statePending;
        reply = {'code': 200, 'data': session('bound')};
        mustChange |= mustChangeAfterBind;
      } else if (path == '/keys/status') {
        reply = {
          'code': 200,
          'data': {
            'identity_key_fingerprint': serverFingerprint,
            'remaining_prekeys': 80
          }
        };
      } else {
        reply = {'code': 200, 'data': {}};
      }
      await holdReply?.future;
      req.response.statusCode = status;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(reply));
      await req.response.close();
    });
  });
  tearDownAll(() async {
    HttpOverrides.global = null;
    await backend.close(force: true);
  });

  setUp(() async {
    mockPlugins();
    dir = await Directory.systemTemp.createTemp('temp_password');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => dir.path);
    Hive.init(dir.path);
    DesktopLayout.debugOverride = true;
    DeviceIdentity.debugDeviceType = 'macos';
    await LocalStore.init();
    IdentityKeyGate.debugResetQueue();
    final settings = await openMemoryBox(AppConfig.settingsBox);
    await settings.put('app_language', 'zh');
    await settings.put(DeviceIdentity.installIdKey, _device);
    user = await openMemoryBox(AppConfig.userBox);
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    // 退出时的清理、首页会打开它们：在假时钟里打开文件的话，结束时关不掉
    await openMemoryBox('sync_state');
    await openMemoryBox('chat_local_state');
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
    await signal.generateIdentityKey(
        userId: 42, expectedFingerprint: '', reset: false);
    serverFingerprint = signal.localIdentityFingerprint();
    await signal.confirmIdentityKeyOnServer(
        userId: 42, localFingerprint: serverFingerprint!);
    mustChange = banned = requireDevice = mustChangeAfterBind = false;
    authState = AuthSession.stateFull;
    loginReply = passwordReply = null;
    holdReply = null;
    sockets = 0;
    ws.channelFactory = (_) {
      sockets++;
      throw const SocketException('test');
    };
    auth.debugCallState = () => CallState.idle;
    auth.passwordSetupPending = false;
    auth.enteringApp = false;
    auth.forgetTemporaryPassword();
    auth.debugResetDeviceSession();
    CallWake().debugReset();
    requests.clear();
  });
  tearDown(() async {
    ws.disconnect();
    DesktopLayout.debugOverride = true;
    DeviceIdentity.debugDeviceType = null;
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Future<void> signedIn(
          {bool must = false, String label = 'full', String? device}) =>
      AuthSession.save(
        token: _jwt(label),
        refreshToken: '$label-refresh',
        deviceId: device ?? _device,
        authState: AuthSession.stateFull,
        extra: {
          'user_id': 42,
          'has_password': true,
          AuthSession.mustChangePasswordKey: must,
        },
      );

  /// 请求走真实的网络，界面走假时钟，两边轮流推进。
  Future<void> until(
      WidgetTester tester, bool Function() done, String what) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(done(), isTrue, reason: '没有等到：$what');
  }

  Future<void> settle(WidgetTester tester, [int rounds = 60]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  bool shown(Finder f) => f.evaluate().isNotEmpty;
  final home = find.text('HOME');
  final forced =
      find.byWidgetPredicate((w) => w is SetPasswordScreen && w.isForced);
  final fields = find.byType(TextField);

  Future<void> show(WidgetTester tester, Widget page) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      child: MaterialApp(
        navigatorKey: navigatorKey,
        theme: AppSkin.classicBlueTheme(),
        home: page,
        routes: {
          '/home': (_) => const Scaffold(body: Text('HOME')),
          '/login': (_) => const Scaffold(body: Text('LOGIN')),
        },
      ),
    ));
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    ws.disconnect();
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  Future<void> logIn(WidgetTester tester) async {
    await show(tester, const LoginScreen());
    await tester.enterText(fields.first, '2025550100');
    await tester.enterText(fields.last, _temp);
    await tester.tap(find.widgetWithText(ElevatedButton, '登录'));
  }

  Future<void> save(WidgetTester tester) async {
    await settle(tester, 20); // 等换页的动画
    final count = fields.evaluate().length;
    await tester.enterText(fields.at(count - 2), _fresh);
    await tester.enterText(fields.at(count - 1), _fresh);
    final button = find.widgetWithText(ElevatedButton, '保存密码');
    await tester.ensureVisible(button);
    await tester.pump();
    await tester.tap(button);
  }

  String? shownError(WidgetTester tester, String text) =>
      shown(find.text(text)) ? text : null;

  // 不带界面的放前面：界面用例的假时钟会留下不再执行的队尾
  test('改密码之前发出的请求，改完才收到 2711：用新 token 重试，不再要求改', () async {
    await signedIn();
    mustChange = true;
    final hold = holdReply = Completer<void>();
    final late = ApiService().get('/friends/list');
    // 请求已带着旧 token 发出，这时换成新的
    while (requests.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    await signedIn(label: 'changed');
    mustChange = false;
    holdReply = null;
    hold.complete();
    expect((await late).data['code'], 200);
    expect(requests.map((r) => r.token!.split('.').last), ['full', 'changed']);
    expect(auth.mustChangePassword, isFalse);
  });

  test('要先改密码时，连长连接、换设备号、上报推送都不做；反过来都会做', () async {
    DesktopLayout.debugOverride = false;
    DeviceIdentity.debugDeviceType = 'android';
    for (final must in [true, false]) {
      requests.clear();
      sockets = 0;
      auth.debugResetDeviceSession();
      await signedIn(must: must, device: AppConfig.defaultDeviceId);
      await ws.connect();
      ws.disconnect();
      await auth.startPostLoginNetworkServices();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      ws.disconnect();
      expect(requests, must ? isEmpty : isNotEmpty);
      expect(sockets, must ? 0 : greaterThan(0));
    }
  });

  Future<Object?> codeOf(Future<dynamic> request) async {
    try {
      return (await request).data['code'];
    } on DioException catch (e) {
      final body = e.response?.data;
      return body is Map ? body['code'] : null;
    }
  }

  test('升级前的登录被要求升级：先换证再重试，和改密码无关', () async {
    requireDevice = true;
    await signedIn(label: 'legacy', device: AppConfig.defaultDeviceId);
    expect(await codeOf(ApiService().get('/friends/list')), 200);
    expect(paths().where((p) => p != '/auth/logout'),
        ['/friends/list', '/auth/device-session', '/friends/list']);
    expect(AuthSession.deviceId, _device);
    expect(auth.mustChangePassword, isFalse);
  });

  /// 存一条聊天记录，返回的函数核对它和密钥都还在。
  Future<Future<void> Function()> keepsakes() async {
    // 清理时按设置所在的目录找消息缓存，放在内存里就什么都清不到，测不出来
    await Hive.box(AppConfig.settingsBox).close();
    final settings = await Hive.openBox(AppConfig.settingsBox);
    await settings.put(DeviceIdentity.installIdKey, _device);
    final account = MessageCacheService.accountPrefix(42);
    await MessageCacheService(account: account).saveChatMessages(5, [
      {'id': 9}
    ]);
    final keys = Hive.box(AppConfig.keysBox).toMap();
    expect(keys, isNotEmpty);
    return () async {
      // 真要清理的话这时已经删了
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(Hive.box(AppConfig.keysBox).toMap(), keys);
      expect(await MessageCacheService(account: account).getChatMessages(5),
          hasLength(1));
    };
  }

  test('换证时得知要先改密码：换不了证也改不了密码，直接重新登录，记录都在', () async {
    requireDevice = mustChange = true;
    await signedIn(label: 'legacy', device: AppConfig.defaultDeviceId);
    final kept = await keepsakes();
    await codeOf(ApiService().get('/friends/list'));
    expect(paths(), ['/friends/list', '/auth/device-session']);
    expect(AuthSession.token, isEmpty);
    await kept();
  });

  test('旧登录停在改密码页提交：不等换证，也不来回请求，直接重新登录', () async {
    requireDevice = mustChange = true;
    await signedIn(
        must: true, label: 'legacy', device: AppConfig.defaultDeviceId);
    await expectLater(
        auth
            .setPassword(oldPassword: _temp, newPassword: _fresh)
            .timeout(const Duration(seconds: 5)),
        throwsA(isNot(isA<TimeoutException>())));
    expect(paths(), ['/auth/password']);
    expect(AuthSession.token, isEmpty);
  });

  test('临时密码的会话过期后不给续期：退出登录，不停在改不了密码的页面', () async {
    await signedIn(must: true);
    final kept = await keepsakes();
    mustChange = true;
    passwordReply = {'code': 2201, 'msg': '已失效'};
    try {
      await auth.setPassword(oldPassword: _temp, newPassword: _fresh);
    } catch (_) {}
    expect(paths(), ['/auth/password', '/auth/refresh-token']);
    expect(AuthSession.token, isEmpty);
    expect(auth.mustChangePassword, isFalse);
    await kept();
    await LocalContentCleaner.idle;
  });

  for (final desktop in [false, true]) {
    final where = desktop ? '电脑' : '手机';
    for (final (name, act) in <(String, Future<void> Function())>[
      ('普通请求', () async => ApiService().get('/friends/list')),
      ('长连接被拒', () async => ws.onUnauthorized!(AuthSession.token)),
      ('长连接续期', () async {
        await AuthSession.save(
            token: _jwt('old', expired: true), refreshToken: 'old-refresh');
        await ws.connect();
      }),
    ]) {
      test('$where 已登录时账号被封禁（$name）：退出登录，聊天记录和密钥都在', () async {
        DesktopLayout.debugOverride = desktop;
        await signedIn();
        final kept = await keepsakes();
        banned = true;
        try {
          await act();
        } catch (_) {}
        for (var i = 0; i < 200 && (user.isNotEmpty || auth.loggingOut); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(user.isEmpty, isTrue);
        await kept();
        expect(to('/auth/logout'), isEmpty);
      });
    }
  }

  testWidgets('临时密码登录：先改密码，不用再填一遍，也不落盘；改完才过闸门、连 WS、进首页',
      (tester) async {
    mustChange = true;
    await logIn(tester);
    await until(tester, () => shown(forced), '修改密码页');
    await settle(tester);
    expect(paths(), ['/auth/login'], reason: '改密码前不碰别的接口');
    expect(sockets, 0);
    expect(find.text('先修改临时密码'), findsOneWidget);
    expect(fields, findsNWidgets(2), reason: '不要求再填临时密码');
    expect(auth.passwordSetupPending, isTrue);
    for (final name in [
      AppConfig.userBox,
      AppConfig.settingsBox,
      AppConfig.keysBox,
      AppConfig.sessionsBox
    ]) {
      expect('${Hive.box(name).toMap()}', isNot(contains(_temp)));
    }

    await save(tester);
    await until(tester, () => shown(home), '首页');
    expect(to('/auth/password').single,
        {'old_password': _temp, 'new_password': _fresh});
    expect(paths().indexOf('/keys/status'),
        greaterThan(paths().indexOf('/auth/password')));
    await until(tester, () => sockets > 0, '连 WS');
    expect(auth.passwordSetupPending, isFalse);
    expect(auth.mustChangePassword, isFalse);
    expect(auth.temporaryPassword, isNull);
    expect(AuthSession.deviceId, _device);
    await close(tester);
  });

  testWidgets('不用改密码的登录照旧直接进首页', (tester) async {
    await logIn(tester);
    await until(tester, () => shown(home), '首页');
    expect(forced, findsNothing);
    expect(auth.temporaryPassword, isNull);
    await close(tester);
  });

  for (final desktop in [false, true]) {
    testWidgets('不能返回；${desktop ? '电脑' : '手机'}退出前说明的是临时密码，退出不停用设备',
        (tester) async {
      DesktopLayout.debugOverride = desktop;
      auth.debugIsMobile = true;
      addTearDown(() => auth.debugIsMobile = null);
      mustChange = true;
      await tester.runAsync(
          () => signedIn(must: true, device: AppConfig.defaultDeviceId));
      await show(tester, const SetPasswordScreen(isForced: true));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(forced, findsOneWidget);
      expect(find.byIcon(Icons.chevron_left_rounded), findsNothing);

      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      const zh = AppText(AppLanguage.zh);
      expect(find.text(zh.t('temp_password_logout_warning')), findsOneWidget);
      expect(find.text(zh.t('set_password_logout_warning_body')), findsNothing);
      if (desktop) {
        // 电脑上确认之后的清除见 desktop_pages_test
        expect(find.text('清除并退出'), findsOneWidget);
        await close(tester);
        return;
      }
      await tester.tap(find.widgetWithText(TgDialogButton, '确定'));
      await until(tester, () => shown(find.text('LOGIN')), '登录页');
      expect(paths(), ['/auth/logout']);
      expect(AuthSession.mustChangePassword, isFalse);
      await close(tester);
    });
  }

  for (final code in [2702, 2712]) {
    testWidgets('记着的临时密码被拒（$code）：提示原因，改为让用户自己填', (tester) async {
      mustChange = true;
      await logIn(tester);
      await until(tester, () => shown(forced), '修改密码页');
      passwordReply = {'code': code, 'msg': '当前密码错误'};
      await save(tester);
      final message = code == 2702 ? '当前密码错误' : '临时密码已过期，请联系管理员';
      await until(tester, () => shown(find.text(message)), '提示');
      expect(fields, findsNWidgets(3));
      passwordReply = null;
      await tester.enterText(fields.first, 'second-temp');
      await save(tester);
      await until(tester, () => shown(home), '首页');
      expect(to('/auth/password').last['old_password'], 'second-temp');
      await close(tester);
    });
  }

  Future<void> launch(WidgetTester tester) async {
    UpdateCoordinator.instance.runCheck = (_) async => const UpdateStatus();
    addTearDown(UpdateCoordinator.instance.debugReset);
    tester.platformDispatcher.textScaleFactorTestValue = 0.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(const ProviderScope(child: SecureChatApp()));
  }

  testWidgets('重启后仍要改：不请求别的接口，要求填写当前密码，改完进首页', (tester) async {
    mustChange = true;
    await tester.runAsync(() => signedIn(must: true));
    await launch(tester);
    await until(tester, () => shown(forced), '修改密码页');
    await settle(tester);
    expect(requests, isEmpty);
    expect(sockets, 0);
    expect(fields, findsNWidgets(3));
    await save(tester);
    await tester.pump();
    expect(shownError(tester, '请输入密码'), isNotNull);
    expect(requests, isEmpty);
    await tester.enterText(fields.first, _fresh);
    await save(tester);
    await tester.pump();
    expect(shownError(tester, '新密码不能和临时密码相同'), isNotNull);
    expect(requests, isEmpty);
    await tester.enterText(fields.first, _temp);
    await save(tester);
    await until(tester, () => shown(find.byType(HomeScreen)), '首页');
    expect(to('/auth/password').single['old_password'], _temp);
    await settle(tester, 100);
    expect(forced, findsNothing);
    expect(find.byType(HomeScreen), findsOneWidget);
    await close(tester);
    UpdateCoordinator.instance.debugReset();
  });

  testWidgets('启动时才得知要改：直接打开修改密码页，不闪过首页，只有一页', (tester) async {
    mustChange = true;
    await tester.runAsync(signedIn);
    await launch(tester);
    var sawHome = false;
    await until(tester, () {
      sawHome |= shown(find.byType(HomeScreen));
      return shown(forced);
    }, '修改密码页');
    await settle(tester);
    expect(sawHome, isFalse);
    expect(forced, findsOneWidget);
    expect(navigatorKey.currentState!.canPop(), isFalse);
    expect(sockets, 0);
    expect(auth.enteringApp, isFalse);
    await close(tester);
    UpdateCoordinator.instance.debugReset();
  });

  testWidgets('用着的时候收到 2711：几个请求一起收到也只弹一次，断开长连接', (tester) async {
    await tester.runAsync(signedIn);
    mustChange = true;
    await show(tester, const Text('BASE'));
    var pushed = 0;
    await tester.runAsync(() async {
      Future<void> ask(String path) async {
        try {
          await ApiService().get(path);
        } catch (_) {}
        if (auth.passwordSetupPending) pushed++;
      }

      await Future.wait([ask('/friends/list'), ask('/groups'), ask('/x')]);
      await ask('/y');
    });
    expect(pushed, 4);
    await settle(tester);
    expect(forced, findsOneWidget);
    expect(find.text('BASE'), findsNothing);
    expect(navigatorKey.currentState!.canPop(), isFalse);
    expect(fields, findsNWidgets(3), reason: '不是刚登录的，要填当前密码');
    // 填到一半又收到一次，不能换掉这一页
    await tester.enterText(fields.first, _temp);
    await tester.runAsync(() => codeOf(ApiService().get('/z')));
    await settle(tester);
    expect(tester.widget<TextField>(fields.first).controller!.text, _temp);
    await tester.runAsync(ws.connect);
    expect(sockets, 0);
    await close(tester);
  });

  testWidgets('换证成功、转正途中才被要求改密码：停在改密码页，不被设备验证页盖住', (tester) async {
    requireDevice = mustChangeAfterBind = true;
    await tester.runAsync(
        () => signedIn(label: 'legacy', device: AppConfig.defaultDeviceId));
    await show(tester, const Text('BASE'));
    await tester.runAsync(() => codeOf(ApiService().get('/friends/list')));
    await until(tester, () => shown(forced), '修改密码页');
    await settle(tester);
    expect(forced, findsOneWidget);
    expect(find.byType(VerifyDeviceScreen), findsNothing);
    expect(paths().where((p) => p == '/auth/device-session'), hasLength(1));
    final asked = requests.length;
    expect(asked, lessThan(7));
    await tester.runAsync(ws.connect);
    await settle(tester);
    expect(requests, hasLength(asked), reason: '停在这一页时不再请求');
    expect(sockets, 0);
    await close(tester);
  });

  testWidgets('长连接被拒后从资料里得知要改密码', (tester) async {
    await tester.runAsync(signedIn);
    mustChange = true;
    ws.channelFactory = (_) => throw const SocketException('x');
    await show(tester, const Text('BASE'));
    ws.onUnauthorized!(AuthSession.token);
    await until(tester, () => shown(forced), '修改密码页');
    expect(paths(), ['/auth/profile']);
    await close(tester);
  });

  for (final language in AppLanguage.values) {
    testWidgets('登录被拒的提示：$language', (tester) async {
      final text = AppText(language);
      for (final (code, key) in [
        (2712, 'login_temp_password_expired'),
        (2713, 'login_account_banned')
      ]) {
        await tester.runAsync(() =>
            Hive.box(AppConfig.settingsBox).put('app_language', language.code));
        loginReply = {'code': code, 'msg': 'raw'};
        await show(tester, const LoginScreen());
        await tester.enterText(fields.first, '2025550100');
        await tester.enterText(fields.last, _temp);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await until(tester, () => shown(find.text(text.t(key))), '提示');
        expect(text.t(key), isNot(key));
        expect(find.byType(LoginScreen), findsOneWidget);
      }
      await close(tester);
    });
  }

  testWidgets('被封禁退出后回登录页，并说明原因', (tester) async {
    await tester.runAsync(signedIn);
    await show(tester, const Text('BASE'));
    banned = true;
    await tester.runAsync(() async {
      try {
        await ApiService().get('/friends/list');
      } catch (_) {}
    });
    await until(tester, () => shown(find.text('LOGIN')), '登录页');
    await until(tester, () => shown(find.text('账号已被封禁，已退出登录')), '提示');
    await close(tester);
  });

  // 放最后：身份钥服务的队尾留在这条用例的假时钟里，后面不能再生成钥
  testWidgets('新手机用临时密码登录（本机没有钥、会话待授权）：改完去询问迁移，不直接进首页',
      (tester) async {
    await tester.runAsync(() => Hive.box(AppConfig.keysBox).clear());
    signal.endSession(42);
    mustChange = true;
    authState = AuthSession.statePending;
    await logIn(tester);
    await until(tester, () => shown(forced), '修改密码页');
    await save(tester);
    await until(
        tester, () => shown(find.byType(MigrationPromptScreen)), '迁移询问页');
    await settle(tester);
    expect(forced, findsNothing);
    expect(home, findsNothing);
    expect(sockets, 0);
    expect(AuthSession.isAuthorized, isFalse, reason: '授权状态沿用原来的');
    await close(tester);
  });
}
