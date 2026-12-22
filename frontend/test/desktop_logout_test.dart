// 桌面登出的两种清除（docs/desktop-and-distribution-plan.md 3.3）：走真实的 AuthService /
// ApiService / 闸门，连到本机的假后端，本地数据用真实的加密文件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/api_service.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _LocalOnly extends HttpOverrides {
  _LocalOnly(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory =
            (uri, _, __) => Socket.startConnect('127.0.0.1', port);
}

class _FakeChannel implements WebSocketChannel {
  final incoming = StreamController<dynamic>();

  @override
  Future<void> get ready async {}
  @override
  Stream<dynamic> get stream => incoming.stream;
  @override
  WebSocketSink get sink => _FakeSink();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSink implements WebSocketSink {
  @override
  void add(dynamic data) {}
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _jwt(String label) {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400;
  return '${seg({'alg': 'none'})}.${seg({'exp': exp, 'l': label})}.$label';
}

const _mac = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _secret = 'SECRET-PLAINTEXT';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final signal = SignalProtocolService();
  final auth = AuthService();
  final ws = WebSocketService();
  final account = MessageCacheService.accountPrefix(42);
  final other = MessageCacheService.accountPrefix(43);
  final fullToken = _jwt('full');
  final pendingToken = _jwt('pending');
  final groupKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
  const everything = 'full_wipe_pending';

  late HttpServer backend;
  late String serverPub;
  late Directory root;
  late Directory dir;
  late File image;
  late _FakeChannel channel;
  final requests = <String>[];
  final logoutBodies = <Object?>[];
  final native = <String>[];
  late FutureOr<Object?> Function(String path) respond;

  Object? ok([Object? data]) => {'code': 200, 'data': data ?? {}};
  Object? defaults(String path) => switch (path) {
        '/auth/login' => ok({
            'token': pendingToken,
            'refresh_token': 'pending-refresh',
            'device_id': _mac,
            'auth_state': 'pending',
            'user_id': 42,
            'has_password': true,
          }),
        '/auth/activate/challenge' => ok({
            'challenge_id': '0f1e2d3c4b5a69788796a5b4c3d2e1f0',
            'server_pub': serverPub,
            'nonce': base64Encode(List.generate(32, (i) => i)),
            'expires_in': 60,
          }),
        '/auth/activate' => ok({
            'token': fullToken,
            'refresh_token': 'full-refresh',
            'expires_in': 1,
            'device_id': _mac,
            'auth_state': 'full',
          }),
        '/keys/status' => ok({
            'identity_key_fingerprint': signal.localIdentityFingerprint(),
            'remaining_prekeys': 80,
          }),
        _ => ok({'has_password': true}),
      };

  Box box(String name) => Hive.box(name);

  Future<void> until(bool Function() done, String what) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue, reason: '没有等到：$what');
  }

  /// 和 main.dart 一样：取主钥、打开四个 box、补做清理。
  Future<void> start() async {
    await LocalStore.init();
    for (final name in [
      AppConfig.userBox,
      AppConfig.settingsBox,
      AppConfig.keysBox,
      AppConfig.sessionsBox,
    ]) {
      await LocalStore.openBox(name);
    }
    await LocalContentCleaner.resume();
  }

  Future<void> restart() async {
    await Hive.close();
    LocalStore.debugReset();
    await start();
  }

  Future<void> saveFull() => AuthSession.save(
        token: fullToken,
        refreshToken: 'full-refresh',
        deviceId: _mac,
        authState: AuthSession.stateFull,
        extra: {'user_id': 42},
      );

  File stuckBox() {
    final file = File('${dir.path}/stuck.hive')..writeAsStringSync('x');
    Process.runSync('chflags', ['uchg', file.path]);
    addTearDown(() => Process.runSync('chflags', ['nouchg', file.path]));
    return file;
  }

  setUpAll(() async {
    serverPub = base64Encode(
        (await (await X25519().newKeyPair()).extractPublicKey()).bytes);
    backend = await HttpServer.bind('127.0.0.1', 0);
    HttpOverrides.global = _LocalOnly(backend.port);
    backend.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final path = req.uri.path.replaceFirst('/api/v1', '');
      requests.add(path);
      if (path == '/auth/logout') logoutBodies.add(jsonDecode(text));
      final reply = await respond(path);
      if (reply == null) {
        // 模拟断网
        (await req.response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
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
    respond = defaults;
    root = await Directory.systemTemp.createTemp('desktop_logout');
    dir = Directory('${root.path}/Documents')..createSync();
    final cache = Directory('${root.path}/Library/Caches')
      ..createSync(recursive: true);
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => cache.path);
    native.clear();
    messenger.setMockMethodCallHandler(const MethodChannel('secure_chat/push'),
        (call) async {
      native.add('${call.method}(${call.arguments ?? ''})');
      return null;
    });
    SharedPreferences.setMockInitialValues({'recent': '[1]'});
    DesktopLayout.debugOverride = true;
    DeviceIdentity.debugDeviceType = 'macos';
    IdentityKeyGate.debugResetQueue();
    Hive.init(dir.path);
    await start();
    await box(AppConfig.settingsBox).put(DeviceIdentity.installIdKey, _mac);

    // 两个账号都在这台 Mac 上用过，42 登录着
    for (final id in [43, 42]) {
      await signal.initialize(userId: id, deviceId: AppConfig.defaultDeviceId);
      await signal.generateIdentityKey(
          userId: id, expectedFingerprint: '', reset: false);
      await signal.confirmIdentityKeyOnServer(
          userId: id, localFingerprint: signal.localIdentityFingerprint()!);
    }
    await signal.saveGroupKey(7, groupKey, 1);
    await saveFull();
    await MessageCacheService(account: account).saveChatMessages(5, [
      {'id': 1, 'text': _secret}
    ]);
    await const MessageIdLedger().registerSent(account, 'c1', 2, 'mid');
    image = File('${cache.path}/encrypted_images/a.dec')
      ..createSync(recursive: true)
      ..writeAsStringSync(_secret);

    ws.disconnect();
    ws.resetForTest();
    ws.channelFactory = (_) => channel = _FakeChannel();
    auth.debugResetDeviceSession();
    requests.clear();
    logoutBodies.clear();
    DebugLogBuffer.instance.clear();
  });
  tearDown(() async {
    ws.disconnect();
    await LocalContentCleaner.idle;
    signal.endSession(42);
    await Hive.close();
    LocalStore.debugReset();
    LocalContentCleaner.waitLimit = const Duration(seconds: 5);
    DesktopLayout.debugOverride = null;
    DeviceIdentity.debugDeviceType = null;
    await root.delete(recursive: true);
  });

  /// 磁盘上除了 settings 没有别的内容，也找不到 [secrets]。
  void expectOnlySettings(List<String> secrets) {
    final names = <String>{};
    for (final file in dir.listSync().whereType<File>()) {
      final bytes = file.readAsBytesSync();
      if (bytes.isEmpty) continue;
      names.add(file.uri.pathSegments.last);
      for (final s in secrets) {
        expect(latin1.decode(bytes), isNot(contains(s)), reason: file.path);
      }
    }
    expect(names, {'settings.hive', 'master_key.check', 'debug_master_key'});
    expect(image.existsSync(), isFalse);
  }

  bool hasKey(String prefix) =>
      box(AppConfig.keysBox).get('${prefix}local_keypair') != null;

  Future<String> privateKey() async =>
      base64Encode(await (await signal.loadKeyPair()).extractPrivateKeyBytes());

  test('主动登出并确认：密钥、内容、登录态全清，只留 settings，之后能重新登录', () async {
    final secrets = [await privateKey(), fullToken, _secret];
    await auth.logout(wipeKeys: true);
    expectOnlySettings(secrets);
    expect(box(AppConfig.settingsBox).get(DeviceIdentity.installIdKey), _mac);
    expect(box(AppConfig.settingsBox).containsKey(everything), isFalse);
    expect(hasKey(account) || hasKey(other), isFalse);
    expect(logoutBodies, [
      {'refresh_token': 'full-refresh', 'forget_identity': true}
    ]);
    expect((await SharedPreferences.getInstance()).getString('recent'),
        '[]',
        reason: '最近使用的表情');

    await auth.login('+6512345678', 1, 'm', 'p');
    expect(AuthSession.token, pendingToken);
    await restart();
    expect(AuthSession.token, pendingToken, reason: '清除后写入的能读出');
    final log = DebugLogBuffer.instance.entries.map((e) => e.message).join();
    for (final s in secrets) {
      expect(log, isNot(contains(s)));
    }
  });

  test('登出请求失败：本机照样全清', () async {
    final secrets = [await privateKey(), fullToken, _secret];
    respond = (path) => path == '/auth/logout' ? null : defaults(path);
    await auth.logout(wipeKeys: true);
    expect(logoutBodies, isNotEmpty);
    expect(AuthSession.token, isEmpty);
    expect(hasKey(account) || hasKey(other), isFalse);
    expectOnlySettings(secrets);
  });

  test('被其他设备移除：同样全清，不再请求服务器', () async {
    final secrets = [await privateKey(), fullToken, _secret];
    await ws.connect();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    requests.clear();
    channel.incoming.add(jsonEncode({'type': 'device_removed'}));
    await until(
        () => AuthSession.token.isEmpty && !hasKey(account), '清登录态和密钥');
    await until(() => !box(AppConfig.settingsBox).containsKey(everything),
        '清除做完');
    expectOnlySettings(secrets);
    expect(requests, isEmpty);
  });

  test('token 失效：内容清掉，密钥留着密文；重新登录走挑战转正，能解开旧消息', () async {
    final old = await signal.encryptGroupMessage(
        plaintext: '旧消息', groupId: 7, messageType: 1);
    final secrets = [await privateKey(), fullToken, _secret];
    final fingerprint = signal.localIdentityFingerprint();
    respond = (_) => {'code': 2201, 'msg': 'x'};
    await ApiService().get('/probe').then((_) {}, onError: (_) {});
    await until(() => AuthSession.token.isEmpty, '清登录态');
    await LocalContentCleaner.idle;
    expect(hasKey(account) && hasKey(other), isTrue);
    expect(dir.listSync().where((f) => f.path.contains('_msg_')), isEmpty);
    expect(image.existsSync(), isFalse);
    for (final file in dir.listSync().whereType<File>()) {
      final text = latin1.decode(file.readAsBytesSync());
      for (final s in secrets) {
        expect(text, isNot(contains(s)), reason: file.path);
      }
    }

    respond = defaults;
    await restart();
    final user = await auth.login('+6512345678', 1, 'm', 'p');
    expect(AuthSession.isAuthorized, isFalse);
    expect(
        await auth.prepareIdentityKeyAfterAuth(user.id, isRegistration: false),
        KeyGateResult.ready);
    expect(requests, contains('/auth/activate'));
    expect(AuthSession.isAuthorized, isTrue);
    expect(signal.localIdentityFingerprint(), fingerprint);
    expect((await signal.openGroupMessage(GroupMessage(
              id: 1,
              groupId: 7,
              fromUserId: 42,
              fromUsername: 'u',
              messageType: 1,
              ciphertext: old,
              messageKey: 'k',
              isRecalled: false,
              sentAt: DateTime(2026),
            )))
            .text,
        '旧消息');
  });

  test('两种下线都清角标和已投递的通知', () async {
    const cleared = ['setBadge(0)', 'clearNotifications()'];
    await auth.logout(wipeKeys: true);
    await until(() => native.length >= 2, '清通知');
    expect(native, cleared);

    native.clear();
    await saveFull();
    respond = (_) => {'code': 2201, 'msg': 'x'};
    await ApiService().get('/probe').then((_) {}, onError: (_) {});
    await until(() => native.length >= 2, '清通知');
    expect(native, cleared);
  });

  test('界面上的主动登出都要清密钥', () {
    final calls = [
      for (final f in Directory('lib/ui').listSync(recursive: true))
        if (f is File && f.path.endsWith('.dart'))
          for (final m in RegExp(r'\.logout\(([^)]*)\)')
              .allMatches(f.readAsStringSync()))
            (f.path, m.group(1)!)
    ];
    expect(calls, hasLength(3));
    for (final (path, args) in calls) {
      expect(args, contains('wipeKeys: true'), reason: path);
    }
  });

  test('注销账号：清内容，不动本机其他账号的密钥', () async {
    await auth.deleteAccount();
    expect(AuthSession.token, isEmpty);
    expect(image.existsSync(), isFalse);
    expect(hasKey(other), isTrue);
  });

  test('没有传 wipeKeys 的登出只清内容，密钥保留', () async {
    await auth.logout();
    expect(logoutBodies, [
      {'refresh_token': 'full-refresh'}
    ]);
    expect(AuthSession.token, isEmpty);
    expect(hasKey(account), isTrue);
    expect(image.existsSync(), isFalse);
  });

  /// 换成手机后按明文写，和加密的 box 不能混用。
  Future<void> switchToPhone() async {
    await Hive.close();
    for (final f in dir.listSync()) {
      f.deleteSync();
    }
    DesktopLayout.debugOverride = null;
    LocalStore.debugReset();
    await start();
  }

  test('手机被其他设备移除：密钥保留，重新登录自动挑战转正；断网时可以重试', () async {
    await switchToPhone();
    DeviceIdentity.debugDeviceType = 'ios';
    await box(AppConfig.settingsBox).put(DeviceIdentity.installIdKey, _mac);
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
    await signal.generateIdentityKey(
        userId: 42, expectedFingerprint: '', reset: false);
    await signal.confirmIdentityKeyOnServer(
        userId: 42, localFingerprint: signal.localIdentityFingerprint()!);
    final fingerprint = signal.localIdentityFingerprint();
    await saveFull();
    await ws.connect();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    channel.incoming.add(jsonEncode({'type': 'device_removed'}));
    await until(() => AuthSession.token.isEmpty, '清登录态');
    await LocalContentCleaner.idle;
    expect(hasKey(account), isTrue);

    respond = (path) =>
        path == '/auth/activate/challenge' ? null : defaults(path);
    final user = await auth.login('+6512345678', 1, 'm', 'p');
    expect(AuthSession.isAuthorized, isFalse);
    expect(
        await auth.prepareIdentityKeyAfterAuth(user.id, isRegistration: false),
        KeyGateResult.needsActivation);
    expect(AuthSession.isAuthorized, isFalse);

    // 「正在验证设备」页的重试就是再过一遍闸门
    respond = defaults;
    expect(await IdentityKeyGate().onColdStart(), KeyGateResult.ready);
    expect(AuthSession.isAuthorized, isTrue);
    expect(signal.localIdentityFingerprint(), fingerprint);
  });

  test('手机：传了 wipeKeys 也保留密钥，不留标记', () async {
    await switchToPhone();
    await box(AppConfig.keysBox).put('${account}local_keypair', 'k');
    await saveFull();
    await auth.logout(wipeKeys: true);
    expect(logoutBodies, [
      {'refresh_token': 'full-refresh'}
    ]);
    expect(AuthSession.token, isEmpty);
    expect(hasKey(account), isTrue);
    expect(image.existsSync(), isFalse, reason: '内容照旧清掉');
    expect(box(AppConfig.settingsBox).containsKey(everything), isFalse);
  });

  group('没清干净', () {
    test('照样退出；补做成功之前不能登录，补做之后拿到的新密钥不再被删', () async {
      final stuck = stuckBox();
      await auth.logout(wipeKeys: true);
      expect(AuthSession.token, isEmpty);
      expect(hasKey(account), isFalse, reason: '其余的照删');
      expect(box(AppConfig.settingsBox).get(everything), isTrue);

      requests.clear();
      await expectLater(auth.login('+6512345678', 1, 'm', 'p'),
          throwsA(predicate((e) => '$e'.contains(
              AppText(AppLanguageNotifier.currentLanguage())
                  .t('desktop_wipe_unfinished')))));
      expect(requests, isEmpty, reason: '登录请求都不能发');
      await expectLater(
          LocalContentCleaner.beginSession(account), throwsStateError);
      await restart();
      expect(box(AppConfig.settingsBox).get(everything), isTrue);

      Process.runSync('chflags', ['nouchg', stuck.path]);
      await auth.login('+6512345678', 1, 'm', 'p');
      expect(stuck.existsSync(), isFalse);
      expect(AuthSession.token, pendingToken);
      await box(AppConfig.keysBox).put('${account}local_keypair', '新钥');
      await LocalContentCleaner.beginSession(account);
      await restart();
      expect(hasKey(account), isTrue);
      expect(AuthSession.token, pendingToken);
    });

    test('清除途中退出：没有登录时下次启动补做', () async {
      await LocalContentCleaner.markWipeEverything();
      await box(AppConfig.userBox).clear();
      await restart();
      expect(box(AppConfig.settingsBox).containsKey(everything), isFalse);
      expectOnlySettings([_secret]);
    });

    test('登录着时启动补做不删密钥', () async {
      await LocalContentCleaner.markWipeEverything();
      await restart();
      expect(hasKey(account), isTrue);
      expect(AuthSession.token, fullToken);
      expect(box(AppConfig.settingsBox).containsKey(everything), isFalse);
      await restart();
      expect(hasKey(account), isTrue);
    });

    test('登出后马上登录：等清除做完才发登录请求', () async {
      final leaving = LocalContentCleaner.wipeEverything(account);
      final login = auth.login('+6512345678', 1, 'm', 'p');
      respond = (path) {
        if (path == '/auth/login') {
          expect(hasKey(account), isFalse);
          expect(
              box(AppConfig.settingsBox).containsKey(everything), isFalse);
        }
        return defaults(path);
      };
      await Future.wait([leaving, login]);
      expect(AuthSession.token, pendingToken);

      // 登录先开始补做、另一处随后也要清：不能在登录之后再清一次
      await LocalContentCleaner.markWipeEverything();
      await box(AppConfig.userBox).clear();
      final again = auth.login('+6512345678', 1, 'm', 'p');
      final late = LocalContentCleaner.wipeEverything(account);
      await Future.wait([again, late]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(AuthSession.token, pendingToken);
    });
  });

  test('每次启动清空解密缓存', () async {
    await restart();
    expect(image.existsSync(), isFalse);
    expect(hasKey(account), isTrue);
    expect(AuthSession.token, fullToken);
  });

  test('桌面登录后不上报设备和推送', () async {
    await auth.startPostLoginNetworkServices();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(requests.where((r) => r.startsWith('/devices')), isEmpty);
  });
}
