// 登录页一次显示全部字段、密码必填；没有密码的老账号进首页前要先设密码，查不到时不拦。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/update/update_coordinator.dart';
import 'package:bat_talk/services/update_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/screens/auth/key_gate_screen.dart';
import 'package:bat_talk/ui/screens/auth/login_screen.dart';
import 'package:bat_talk/ui/screens/auth/set_password_screen.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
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

String _jwt(String label) {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400;
  return '${seg({'alg': 'none'})}.${seg({'exp': exp, 'l': label})}.$label';
}

const _device = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final signal = SignalProtocolService();
  final auth = AuthService();
  late HttpServer backend;
  late Directory dir;
  late Box user;

  /// 服务器上这个账号有没有密码；null 表示断网，查不到。
  bool? serverHasPassword;
  Object? loginReply;
  Completer<void>? holdLogin;
  Completer<void>? holdProfile;
  final requests = <({String path, Map body})>[];
  Iterable<Map> to(String path) =>
      requests.where((r) => r.path == path).map((r) => r.body);

  Map<String, dynamic> session(String label) => {
        'token': _jwt(label),
        'refresh_token': '$label-refresh',
        'expires_in': 1,
        'device_id': _device,
        'auth_state': 'full',
        'user_id': 42,
        'has_password': serverHasPassword,
      };

  setUpAll(() async {
    backend = await HttpServer.bind('127.0.0.1', 0);
    HttpOverrides.global = _LocalOnly(backend.port);
    backend.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final path = req.uri.path.replaceFirst('/api/v1', '');
      requests.add((path: path, body: text.isEmpty ? {} : jsonDecode(text)));
      Object? data = <String, dynamic>{};
      switch (path) {
        case '/auth/login' || '/auth/verify-sms':
          await holdLogin?.future;
          data = session('login');
        case '/auth/password':
          serverHasPassword = true;
          data = session('changed');
        case '/auth/profile':
          await holdProfile?.future;
          data = serverHasPassword == null
              ? null
              : {'has_password': serverHasPassword};
        case '/keys/status':
          data = {
            'identity_key_fingerprint': signal.localIdentityFingerprint(),
            'remaining_prekeys': 80,
          };
      }
      if (data == null) {
        (await req.response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(path == '/auth/login' && loginReply != null
          ? loginReply
          : {'code': 200, 'data': data}));
      await req.response.close();
    });
  });
  tearDownAll(() async {
    HttpOverrides.global = null;
    await backend.close(force: true);
  });

  setUp(() async {
    mockPlugins();
    dir = await Directory.systemTemp.createTemp('login_password');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => dir.path);
    Hive.init(dir.path);
    // 桌面不上报推送 token，没有延迟几秒才触发的定时器
    DesktopLayout.debugOverride = true;
    DeviceIdentity.debugDeviceType = 'macos';
    IdentityKeyGate.debugResetQueue();
    final settings = await openMemoryBox(AppConfig.settingsBox);
    await settings.put('app_language', 'zh');
    await settings.put(DeviceIdentity.installIdKey, _device);
    user = await openMemoryBox(AppConfig.userBox);
    await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
    await signal.generateIdentityKey(
        userId: 42, expectedFingerprint: '', reset: false);
    await signal.confirmIdentityKeyOnServer(
        userId: 42, localFingerprint: signal.localIdentityFingerprint()!);
    serverHasPassword = true;
    loginReply = null;
    holdLogin = null;
    holdProfile = null;
    auth.passwordSetupPending = false;
    requests.clear();
  });
  tearDown(() async {
    WebSocketService().disconnect();
    DesktopLayout.debugOverride = null;
    DeviceIdentity.debugDeviceType = null;
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Future<void> signedIn(bool? cached) => AuthSession.save(
        token: _jwt('full'),
        refreshToken: 'full-refresh',
        deviceId: _device,
        authState: AuthSession.stateFull,
        extra: {'user_id': 42, if (cached != null) 'has_password': cached},
      );

  /// 请求走真实的网络，界面走假时钟，两边轮流推进。
  Future<void> until(WidgetTester tester, bool Function() done,
      String what) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue, reason: '没有等到：$what');
  }

  bool shown(Finder f) => f.evaluate().isNotEmpty;
  final home = find.text('HOME');
  final forced = find.byWidgetPredicate(
      (w) => w is SetPasswordScreen && w.isForced);

  Future<void> show(WidgetTester tester, Widget page, [ThemeData? theme]) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      child: MaterialApp(
        theme: theme ?? AppSkin.classicBlueTheme(),
        home: page,
        routes: {'/home': (_) => const Text('HOME')},
      ),
    ));
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    WebSocketService().disconnect();
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  Finder field(String controllerHint) => find.byWidgetPredicate((w) =>
      w is TextField &&
      (w.decoration?.labelText == controllerHint ||
          w.decoration?.hintText == controllerHint));
  final phone = field('0000 0000');
  final password = field('密码');
  Finder button(String label) => find.widgetWithText(ElevatedButton, label);
  bool focused(WidgetTester tester, Finder f) => tester
      .state<EditableTextState>(
          find.descendant(of: f, matching: find.byType(EditableText)))
      .widget
      .focusNode
      .hasFocus;

  for (final skin in {
    // 可选的两张皮肤，和其余皮肤共用的另一套布局
    '经典蓝': AppSkin.classicBlueTheme(),
    '夜间': AppSkin.classicNightTheme(),
    '另一套布局': AppSkin.modernBusinessLightTheme(),
  }.entries) {
    testWidgets('${skin.key}：登录、注册的字段一开始就都在，键盘「下一项」逐个往下走',
        (tester) async {
      await show(tester, const LoginScreen(), skin.value);
      expect(find.byType(TextField), findsNWidgets(2));
      expect(phone, findsOneWidget);
      expect(password, findsOneWidget);
      expect(button('登录'), findsOneWidget);
      expect(find.text('下一步'), findsNothing);
      expect(find.textContaining('可不填'), findsNothing);
      await tester.tap(phone);
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pump();
      expect(focused(tester, password), isTrue);

      await tester.tap(find.text('立即注册'));
      await tester.pump();
      expect(find.byType(TextField), findsNWidgets(4));
      expect(find.byType(Checkbox), findsOneWidget);
      expect(button('注册'), findsOneWidget);
      await tester.tap(phone);
      await tester.pump();
      for (var i = 1; i < 4; i++) {
        // 桌面按 Tab 走的是同一个顺序
        if (i.isOdd) {
          await tester.testTextInput.receiveAction(TextInputAction.next);
        } else {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        }
        await tester.pump();
        expect(focused(tester, find.byType(TextField).at(i)), isTrue,
            reason: '第 ${i + 1} 个输入框');
      }
      await close(tester);
    });

    testWidgets('${skin.key}：不填密码不能登录，填了回车就提交，请求里没有算术题',
        (tester) async {
      await show(tester, const LoginScreen(), skin.value);
      await tester.enterText(phone, '2025550100');
      await tester.tap(button('登录'));
      await tester.pump();
      expect(find.text('请输入密码'), findsOneWidget);
      expect(requests, isEmpty);

      holdLogin = Completer();
      await tester.enterText(password, 'abc12345');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      // 等结果时再按回车不会再发一次
      tester.widget<TextField>(password).onSubmitted!('');
      await until(tester, () => to('/auth/login').isNotEmpty, '登录请求');
      holdLogin!.complete();
      await until(tester, () => shown(home), '首页');
      expect(to('/auth/login'), hasLength(1));
      final body = to('/auth/login').single;
      expect(body['phone_number'], '+12025550100');
      expect(body['password'], 'abc12345');
      expect(body.keys, isNot(contains('answer')));
      expect(body.keys, isNot(contains('math_token')));
      expect(to('/auth/math-challenge'), isEmpty);
      await close(tester);
    });
  }

  testWidgets('注册：两次密码不一致、没勾协议都有提示，通过后请求里没有算术题', (tester) async {
    await show(tester, const LoginScreen());
    await tester.tap(find.text('立即注册'));
    await tester.pump();
    for (final (i, text) in ['2025550100', 'newuser1', 'abc12345', 'x'].indexed) {
      await tester.enterText(find.byType(TextField).at(i), text);
    }
    await tester.tap(button('注册'));
    await tester.pump();
    expect(find.text('两次输入的密码不一致'), findsOneWidget);
    await tester.enterText(find.byType(TextField).at(3), 'abc12345');
    await tester.tap(button('注册'));
    await tester.pump();
    expect(requests, isEmpty, reason: '还没勾协议');
    await tester.tap(find.byType(Checkbox));
    await tester.tap(button('注册'));
    await until(tester, () => to('/auth/verify-sms').isNotEmpty, '注册请求');
    expect(to('/auth/verify-sms').single.keys,
        isNot(anyOf(contains('answer'), contains('math_token'))));
    await until(tester, () => !shown(find.byType(CircularProgressIndicator)),
        '注册结束');
    await close(tester);
  });

  testWidgets('登录被限流：显示后端的提示，可以再点', (tester) async {
    loginReply = {'code': 2105, 'msg': '操作过于频繁，请稍后再试'};
    await show(tester, const LoginScreen());
    await tester.enterText(phone, '2025550100');
    await tester.enterText(password, 'abc12345');
    await tester.tap(button('登录'));
    await until(tester, () => shown(find.text('操作过于频繁，请稍后再试')), '提示');
    expect(tester.widget<ElevatedButton>(button('登录')).onPressed, isNotNull);
    expect(tester.widget<TextField>(password).controller!.text, 'abc12345');
    await close(tester);
  });

  testWidgets('没有密码的老账号登录后先设密码，期间不连 WS；设完才进首页', (tester) async {
    var sockets = 0;
    WebSocketService().channelFactory = (_) {
      sockets++;
      throw const SocketException('test');
    };
    serverHasPassword = false;
    await show(tester, const LoginScreen());
    await tester.enterText(phone, '2025550100');
    await tester.enterText(password, 'whatever1');
    await tester.tap(button('登录'));
    await until(tester, () => shown(forced), '强制设置密码页');
    await tester.pumpAndSettle();
    expect(home, findsNothing);
    expect(auth.passwordSetupPending, isTrue);
    expect(sockets, 0);

    await tester.enterText(find.byType(TextField).first, 'abc12345');
    await tester.enterText(find.byType(TextField).last, 'abc12345');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await until(tester, () => shown(home), '首页');
    expect(to('/auth/password').single, {'new_password': 'abc12345'});
    expect(auth.passwordSetupPending, isFalse);
    await until(tester, () => sockets > 0, '设完密码后连 WS');
    await close(tester);
  });

  testWidgets('强制设密码：没有返回键，返回手势也出不去；主动修改可以返回', (tester) async {
    for (final isForced in [true, false]) {
      await user.put('has_password', true);
      await show(tester, const Text('BASE'));
      unawaited(tester.state<NavigatorState>(find.byType(Navigator)).push(
          MaterialPageRoute<void>(
              builder: (_) => SetPasswordScreen(isForced: isForced))));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.chevron_left_rounded),
          isForced ? findsNothing : findsOneWidget);
      expect(find.text('退出登录'), isForced ? findsOneWidget : findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(SetPasswordScreen),
          isForced ? findsOneWidget : findsNothing);
    }
    await close(tester);
  });

  testWidgets('修改密码：错误显示在对应那一行，改了就消失；回车逐行往下、最后提交', (tester) async {
    await signedIn(true);
    serverHasPassword = true;
    await show(tester, const SetPasswordScreen(isForced: false));
    String? errorAt(int i) => tester
        .widget<TextField>(find.byType(TextField).at(i))
        .decoration!
        .errorText;
    final save = button('保存密码');
    expect(find.byType(TextField), findsNWidgets(3));

    await tester.tap(save);
    await tester.pump();
    expect((errorAt(0), errorAt(1), errorAt(2)), ('请输入密码', null, null));
    await tester.enterText(find.byType(TextField).at(0), 'old12345');
    await tester.pump();
    expect(errorAt(0), isNull);

    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    expect(focused(tester, find.byType(TextField).at(1)), isTrue);
    await tester.enterText(find.byType(TextField).at(1), '12345678');
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    expect(focused(tester, find.byType(TextField).at(2)), isTrue);
    await tester.enterText(find.byType(TextField).at(2), '1234567');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect((errorAt(0), errorAt(1), errorAt(2)), (null, null, '两次输入的密码不一致'));
    await tester.enterText(find.byType(TextField).at(2), '12345678');
    await tester.tap(save);
    await tester.pump();
    expect((errorAt(0), errorAt(1), errorAt(2)), (null, '密码不能是纯数字', null));
    expect(to('/auth/password'), isEmpty, reason: '没通过校验的不发请求');
    await close(tester);
  });

  test('进首页前要不要先设密码：只有服务器这次明确说没有才拦', () async {
    for (final (cached, server, want) in [
      (null, false, true),
      (false, false, true),
      (null, true, false),
      (false, true, false), // 旧缓存
      (null, null, false), // 断网
      (false, null, false),
      (true, false, false), // 先进首页，后台刷新缓存，下次启动再拦
    ]) {
      await user.clear();
      await signedIn(cached);
      serverHasPassword = server;
      final reason = '缓存 $cached，服务器 $server';
      expect(await auth.mustSetPassword(), want, reason: reason);
      expect(auth.passwordSetupPending, want, reason: reason);
    }
    for (var i = 0; i < 200 && auth.hasPassword() != false; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(auth.hasPassword(), isFalse, reason: '后台已刷新');
  });

  test('服务器一直不回：等 3 秒就放行', () async {
    await signedIn(false);
    serverHasPassword = false;
    holdProfile = Completer();
    final watch = Stopwatch()..start();
    final must = auth.mustSetPassword();
    expect(auth.passwordSetupPending, isTrue, reason: '等的时候点通知也不进聊天页');
    expect(await must, isFalse);
    expect(watch.elapsed, lessThan(const Duration(seconds: 6)));
    expect(auth.passwordSetupPending, isFalse);
    holdProfile!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });

  // 断网的在前：点过的通知留在全局的待打开队列里，下一条用例进了首页就会打开聊天页
  for (final (server, target) in [(null, '首页'), (false, '设密码页')]) {
    testWidgets('离开闸门：服务器${server == null ? '查不到' : '说没有密码'} → $target',
        (tester) async {
      await tester.runAsync(() => signedIn(false));
      serverHasPassword = server;
      await show(
          tester,
          Builder(
              builder: (context) => TextButton(
                  onPressed: () => leaveKeyGate(context, KeyGateResult.ready),
                  child: const Text('离开'))));
      await tester.tap(find.text('离开'));
      final want = server == null ? home : forced;
      await until(tester, () => shown(want), target);
      expect(server == null ? forced : home, findsNothing);
      await close(tester);
    });

    testWidgets('更新后启动：服务器${server == null ? '查不到' : '说没有密码'} → $target',
        (tester) async {
      UpdateCoordinator.instance.runCheck = (_) async => const UpdateStatus();
      addTearDown(UpdateCoordinator.instance.debugReset);
      tester.platformDispatcher.textScaleFactorTestValue = 0.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.runAsync(() => signedIn(null));
      serverHasPassword = server;
      await tester
          .pumpWidget(const ProviderScope(child: SecureChatApp()));
      final entered = find.byType(HomeScreen);
      final want = server == null ? entered : forced;
      await until(tester, () => shown(want), target);
      if (server == false) {
        expect(entered, findsNothing);
        // 点通知也不能绕到聊天页（手机上是直接压一页，桌面只切右栏）
        DesktopLayout.debugOverride = false;
        debugOpenNotification({'type': 'message', 'from_user_id': 7});
        expect(navigatorKey.currentState!.canPop(), isFalse);
        await tester.pump(const Duration(seconds: 1));
        expect(forced, findsOneWidget);
      }
      // 首页还在时让它的请求都回来，卸掉以后再回来会写已销毁的 provider
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await close(tester);
      UpdateCoordinator.instance.debugReset();
    });
  }
}
