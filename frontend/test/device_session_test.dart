// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 设备号、授权状态、换证（规格 1.1 到 1.6）：走真实的 AuthService / ApiService / WebSocketService，
// 连到本机的假后端。HttpOverrides 把所有连接都改到 127.0.0.1，不会连线上服务器。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/main.dart' show navigatorKey;
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/call_wake.dart';
import 'package:bat_talk/services/api_service.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/chat_local_state.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/push_token_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_state_store.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:cryptography/cryptography.dart' show X25519;
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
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
  _FakeChannel([this.error]);
  final Object? error;
  final incoming = StreamController<dynamic>();

  @override
  Future<void> get ready async {
    if (error != null) throw error!;
  }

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

String _jwt(String label, {bool expired = false}) {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return '${seg({'alg': 'none', 'typ': 'JWT'})}.'
      '${seg({'exp': now + (expired ? -10 : 86400), 'label': label})}.$label';
}

typedef _Request = ({String path, String? auth, Map<String, dynamic> body});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final signal = SignalProtocolService();
  final auth = AuthService();
  final ws = WebSocketService();
  final oldToken = _jwt('old');
  final newToken = _jwt('new');
  final pendingToken = _jwt('pending'); // 换证换来的，转正后才是 newToken
  const savedId = '0123456789abcdef0123456789abcdef';

  late HttpServer backend;
  late String serverPub;
  late Box user;
  late Box settings;
  final requests = <_Request>[];
  final sockets = <Uri>[];
  final channels = <_FakeChannel>[];

  /// 返回 null 表示响应丢失。
  late FutureOr<Object?> Function(_Request request) respond;

  Object? ok([Object? data]) => {'code': 200, 'data': data ?? {}};

  Map<String, dynamic> session(String token, String refresh,
          {String deviceId = savedId, String state = 'full'}) =>
      {
        'token': token,
        'refresh_token': refresh,
        'expires_in': 1,
        'device_id': deviceId,
        'auth_state': state,
      };

  Object? defaults(_Request r) => switch (r.path) {
        '/auth/device-session' =>
          ok(session(pendingToken, 'pending-refresh', state: 'pending')),
        '/auth/activate/challenge' => ok({
            'challenge_id': '0f1e2d3c4b5a69788796a5b4c3d2e1f0',
            'server_pub': serverPub,
            'nonce': base64Encode(List.generate(32, (i) => i)),
            'expires_in': 60,
          }),
        '/auth/activate' => ok(session(newToken, 'new-refresh')),
        '/keys/status' => ok({
            'identity_key_fingerprint': signal.localIdentityFingerprint(),
            'remaining_prekeys': 80,
          }),
        _ => ok({'device_id': 'x', 'has_password': true}),
      };

  Iterable<_Request> to(String path) => requests.where((r) => r.path == path);

  Future<void> until(bool Function() done, String what) async {
    for (var i = 0; i < 1000 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue, reason: '没有等到：$what');
  }

  /// 给没有等待的后台动作留时间，用来断言「没有发生」。
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 150));

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_device');
    Hive.init(dir.path);
    user = await Hive.openBox(AppConfig.userBox);
    settings = await Hive.openBox(AppConfig.settingsBox);
    for (final name in [
      AppConfig.keysBox,
      AppConfig.sessionsBox,
      AppConfig.messagesBox,
      AppConfig.conversationsBox,
    ]) {
      await Hive.openBox(name);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('secure_chat/push'),
            (call) async => switch (call.method) {
                  'getPushToken' => 'push-token-1',
                  'getPushProvider' => 'apns',
                  'requestPushPermission' => true,
                  _ => null,
                });
    serverPub = base64Encode(
        (await (await X25519().newKeyPair()).extractPublicKey()).bytes);
    backend = await HttpServer.bind('127.0.0.1', 0);
    HttpOverrides.global = _LocalOnly(backend.port);
    backend.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final request = (
        path: req.uri.path.replaceFirst('/api/v1', ''),
        auth: req.headers.value('authorization'),
        body: text.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(text) as Map<String, dynamic>,
      );
      requests.add(request);
      final reply = await respond(request);
      if (reply == null) {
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

  /// 升级前登录的状态：只有一对 token，没有设备号和授权状态的记录。
  Future<void> legacyLogin() async {
    await user.clear();
    await user.putAll(
        {'token': oldToken, 'refresh_token': 'old-refresh', 'user_id': 42});
  }

  Future<void> newLogin({String state = 'full'}) async {
    await user.clear();
    await AuthSession.save(
      token: newToken,
      refreshToken: 'new-refresh',
      deviceId: savedId,
      authState: state,
      extra: {'user_id': 42},
    );
  }

  setUp(() async {
    respond = defaults;
    // 上一条用例触发的通话服务启动可能还没完，不等它停下，会在这一条里连上
    await user.clear();
    await CallWake().syncReady();
    CallWake().debugReset();
    ws.disconnect();
    ws.resetForTest();
    ws.channelFactory = (uri) {
      sockets.add(uri);
      channels.add(_FakeChannel());
      return channels.last;
    };
    auth.debugResetDeviceSession();
    auth.debugIsMobile = true;
    DeviceIdentity.debugDeviceType = 'ios';
    await settings.put(DeviceIdentity.installIdKey, savedId);
    await Hive.box(AppConfig.keysBox).clear();
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
    await signal.generateIdentityKey(
        userId: 42, expectedFingerprint: '', reset: false);
    await signal.confirmIdentityKeyOnServer(
        userId: 42, localFingerprint: signal.localIdentityFingerprint()!);
    await legacyLogin();
    await settle();
    requests.clear();
    sockets.clear();
    channels.clear();
    DebugLogBuffer.instance.clear();
  });

  tearDown(() {
    ws.disconnect();
    DeviceIdentity.debugDeviceType = null;
  });

  group('设备号', () {
    test('首次生成 32 位小写十六进制，之后不变，登出也不变', () async {
      await settings.delete(DeviceIdentity.installIdKey);
      final ids = await Future.wait(
          [DeviceIdentity.installId(), DeviceIdentity.installId()]);
      final id = ids.first;
      expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(ids.last, id, reason: '并发首次调用也只生成一个');
      await auth.logout();
      expect(await DeviceIdentity.installId(), id);
      expect(settings.get('install_device_id'), id, reason: '键不带账号前缀');
    });

    test('损坏或格式不对时重新生成', () async {
      for (final bad in <Object>[
        '',
        'default-device',
        savedId.toUpperCase(),
        savedId.substring(1),
        '$savedId\n',
        42,
        [1, 2],
      ]) {
        await settings.put(DeviceIdentity.installIdKey, bad);
        final id = await DeviceIdentity.installId();
        expect(id, matches(RegExp(r'^[0-9a-f]{32}$')), reason: '$bad');
        expect(id.length, 32);
        expect(await DeviceIdentity.installId(), id);
      }
    });
  });

  group('登录和授权状态', () {
    test('登录、注册都带设备信息，并记下响应里的设备号和授权状态', () async {
      respond = (r) => r.path == '/auth/login' || r.path == '/auth/verify-sms'
          ? ok({
              ...session(newToken, 'new-refresh', state: 'pending'),
              'user_id': 42,
              'has_password': false,
            })
          : defaults(r);
      for (final (path, call) in [
        ('/auth/login', () => auth.login('+6512345678', 'p')),
        (
          '/auth/verify-sms',
          () => auth.verifySMS('+6512345678', 'u', 'p')
        ),
      ]) {
        await legacyLogin();
        await call();
        final body = to(path).single.body;
        expect(body['device_id'], savedId);
        expect(body['device_type'], 'ios');
        expect(body['device_name'], 'iPhone');
        expect(AuthSession.token, newToken);
        expect(AuthSession.refreshToken, 'new-refresh');
        expect(AuthSession.deviceId, savedId);
        expect(AuthSession.isAuthorized, isFalse);
        expect(auth.hasPassword(), isFalse);
        expect(auth.getCurrentUserId(), 42);
      }
    });

    test('待授权：不连 WebSocket、不安排重连、不上报设备和推送', () async {
      await newLogin(state: 'pending');
      await auth.startPostLoginNetworkServices();
      await ws.connect();
      PushTokenService().handleNativeTokenRefresh('push-token-2');
      await settle();
      expect(sockets, isEmpty);
      expect(ws.lastReconnectDelay, isNull);
      expect(requests.where((r) => r.path.startsWith('/devices')), isEmpty);
    });

    test('正式：连接带 call=1，按 token 的设备号上报', () async {
      await newLogin();
      await auth.startPostLoginNetworkServices();
      await until(() => to('/devices/register').isNotEmpty, '上报设备');
      expect(sockets.single.queryParameters, {'token': newToken, 'call': '1'});
      final body = to('/devices/register').first.body;
      expect(body['device_id'], savedId);
      expect(body['push_token'], 'push-token-1');
    });

    test('认不出的授权状态按待授权处理，没有记录的是升级前的正式 token', () async {
      expect(AuthSession.isAuthorized, isTrue);
      expect(AuthSession.isLegacyDevice, isTrue);
      await user.put('auth_state', 'something');
      expect(AuthSession.isAuthorized, isFalse);
    });

    test('改密码后设备号和授权状态不变', () async {
      await newLogin(state: 'pending');
      final reissued = _jwt('reissued');
      respond = (r) => r.path == '/auth/password'
          ? ok({'token': reissued, 'refresh_token': 'r2', 'expires_in': 1})
          : defaults(r);
      await auth.setPassword(newPassword: 'x');
      expect(AuthSession.token, reissued);
      expect(AuthSession.refreshToken, 'r2');
      expect(AuthSession.deviceId, savedId);
      expect(AuthSession.isAuthorized, isFalse);
    });
  });

  /// 停在换机询问页：账号在服务器上有公钥，本机没有钥。
  Future<void> noLocalKey() async {
    await Hive.box(AppConfig.keysBox).clear();
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
  }

  group('存量安装换设备号', () {
    void expectOldPairKept() {
      expect(AuthSession.token, oldToken);
      expect(AuthSession.refreshToken, 'old-refresh');
      expect(AuthSession.isLegacyDevice, isTrue);
      expect(to('/auth/logout'), isEmpty, reason: '没换成就不能作废旧的');
    }

    void expectNewPair() {
      expect(AuthSession.token, newToken);
      expect(AuthSession.refreshToken, 'new-refresh');
      expect(AuthSession.deviceId, savedId);
      expect(AuthSession.isAuthorized, isTrue);
    }

    test('成功：先换证再连接，作废的是旧的一对，推送报到新设备号', () async {
      respond = (r) {
        if (r.path == '/auth/device-session') expect(sockets, isEmpty);
        if (r.path == '/auth/logout') {
          expect('Bearer ${user.get('token')}', isNot(r.auth),
              reason: '新 token 要先保存好');
        }
        return defaults(r);
      };
      await ws.connect();
      expectNewPair();
      expect(to('/auth/device-session').single.auth, 'Bearer $oldToken');
      expect(sockets.single.queryParameters['token'], newToken);
      await until(() => to('/auth/logout').isNotEmpty, '作废旧 token');
      final revoke = to('/auth/logout').first;
      expect(revoke.auth, 'Bearer $oldToken');
      expect(revoke.body['refresh_token'], 'old-refresh');
      await until(
          () => to('/devices/register').any((r) =>
              r.auth == 'Bearer $newToken' &&
              r.body['device_id'] == savedId &&
              r.body['push_token'] == 'push-token-1'),
          '推送 token 报到新设备号');
    });

    test('请求没到或被拒：旧的一对原样，照常连接；下次重连用同一个设备号重试，成功后不再换',
        () async {
      for (final reply in [
        null,
        {'code': 500, 'msg': 'x'},
        ok(session(newToken, 'new-refresh', deviceId: 'f' * 32)),
        ok(session(newToken, 'old-refresh')),
      ]) {
        requests.clear();
        sockets.clear();
        auth.debugResetDeviceSession();
        ws.disconnect();
        respond = (r) =>
            r.path == '/auth/device-session' ? reply : defaults(r);
        await ws.connect();
        expectOldPairKept();
        expect(sockets.single.queryParameters['token'], oldToken);
        // 下次重连再试
        ws.disconnect();
        await ws.connect();
        expect(to('/auth/device-session').length, 2);
      }
      // 服务器已建好设备行、响应丢失，也是这样恢复
      final firstId = to('/auth/device-session').last.body['device_id'];
      ws.disconnect();
      respond = defaults;
      await ws.connect();
      expectNewPair();
      expect(to('/auth/device-session').last.body['device_id'], firstId);
      ws.disconnect();
      await ws.connect();
      expect(to('/auth/device-session').length, 3, reason: '成功后不再换');
    });

    group('服务器只收带设备号的 token（require_device_id）', () {
      /// 旧 token 只能换证、续期、登出，其他接口一律 2305；[expired] 是已过期的 token。
      Object? strict(_Request r, {Set<String> expired = const {}}) {
        if (r.path == '/auth/refresh-token') {
          return ok({'token': _jwt('old-renewed'), 'expires_in': 1});
        }
        if (r.path == '/auth/logout') return defaults(r);
        final token = r.auth?.replaceFirst('Bearer ', '');
        if (expired.contains(token)) return {'code': 2201, 'msg': '过期'};
        if (token == pendingToken &&
            !r.path.startsWith('/auth/activate') &&
            r.path != '/keys/status') {
          return {'code': 2204, 'msg': '待授权'};
        }
        if (r.path != '/auth/device-session' &&
            token != newToken &&
            token != pendingToken) {
          return {'code': 2305, 'msg': '请升级'};
        }
        return defaults(r);
      }

      test('先发出去的请求被要求升级：换证后自动重试，不把提示露给用户', () async {
        respond = strict;
        final replies = await Future.wait(
            [ApiService().get('/friends/list'), ApiService().get('/groups')]);
        expect([for (final r in replies) r.data['code']], [200, 200]);
        expect(to('/auth/device-session').length, 1);
        expectNewPair();
      });

      test('access token 已过期：续期后仍能换证，不用重新登录', () async {
        respond = (r) => strict(r, expired: {oldToken});
        await ws.connect();
        expectNewPair();
        expect(sockets.single.queryParameters['token'], newToken);
      });

      for (final expired in [false, true]) {
        test('没有密码的老账号升级后冷启动${expired ? '（access token 已过期）' : ''}：'
            '过闸门、要求设密码、设上后能连接', () async {
          await user.delete('has_password'); // 上一条用例的后台补查可能刚写过
          final reissued = _jwt('reissued');
          var hasPassword = false;
          respond = (r) {
            final reply = r.auth == 'Bearer $reissued'
                ? defaults(r)
                : strict(r, expired: {if (expired) oldToken});
            if ((reply as Map)['code'] != 200) return reply;
            switch (r.path) {
              case '/auth/profile':
                return ok({'has_password': hasPassword});
              case '/auth/password':
                hasPassword = true;
                return ok({
                  'token': reissued,
                  'refresh_token': 'r2',
                  'expires_in': 1
                });
            }
            return reply;
          };
          // 顺序与 main.dart 的冷启动一致
          final errors = <Object>[];
          expect(await IdentityKeyGate().onColdStart(onBackgroundError: errors.add),
              KeyGateResult.ready);
          expect(errors, isEmpty, reason: '出错会跳过设密码，先进首页');
          expect(await auth.mustSetPassword(), isTrue);
          await auth.setPassword(newPassword: 'x');
          expect(to('/auth/password').single.auth, 'Bearer $newToken');
          expect(AuthSession.token, reissued);
          expect(AuthSession.deviceId, savedId);
          await ws.connect();
          await until(() => sockets.isNotEmpty, '连接');
          expect(sockets.last.queryParameters['token'], reissued);
          expect(to('/auth/device-session').where((r) => r.auth != 'Bearer $oldToken').length,
              expired ? 1 : 0, reason: '过期的先续期再换证');
          await settle();
        });
      }

      test('直接设密码也先换证；换不了时报错，不会卡住', () async {
        respond = (r) => r.path == '/auth/device-session'
            ? {'code': 500, 'msg': 'x'}
            : strict(r);
        await expectLater(
            auth
                .setPassword(newPassword: 'x')
                .timeout(const Duration(seconds: 5)),
            throwsA(isA<Exception>()
                .having((e) => '$e', '提示', contains('网络错误'))));
        expectOldPairKept();
        final reissued = _jwt('reissued');
        respond = (r) => r.path == '/auth/password' &&
                r.auth == 'Bearer $newToken'
            ? ok({'token': reissued, 'refresh_token': 'r2', 'expires_in': 1})
            : strict(r);
        await auth.setPassword(newPassword: 'x');
        expect(AuthSession.token, reissued);
      });

      final networkError = throwsA(isA<DioException>()
          .having((e) => e.type, 'type', DioExceptionType.connectionError));

      test('换证失败：按网络错误报，不说请升级；保留登录态，下次请求再试', () async {
        respond = (r) =>
            r.path == '/auth/device-session' ? null : strict(r);
        await expectLater(ApiService().get('/friends/list'), networkError);
        expectOldPairKept();
        respond = strict;
        expect((await ApiService().get('/friends/list')).data['code'], 200);
        expectNewPair();
      });

      test('换了证但没转正：普通请求按网络错误报，不当成已授权', () async {
        respond = (r) =>
            r.path == '/auth/activate/challenge' ? null : strict(r);
        await expectLater(ApiService().get('/friends/list'), networkError);
        expect(AuthSession.token, pendingToken);
        expect(AuthSession.isAuthorized, isFalse);
        await ws.connect();
        expect(sockets, isEmpty);
      });

      test('带设备号的 token 也被要求升级：原样交给界面', () async {
        await newLogin();
        respond = (r) => {'code': 2305, 'msg': '请升级'};
        expect((await ApiService().get('/friends/list')).data['msg'], '请升级');
        expect(to('/auth/device-session'), isEmpty);
      });

      group('升级时停在闸门页：不退出登录，本机记录都在', () {
        late MessageCacheService cache;
        const other = 'ffffffffffffffff';
        setUp(() async {
          cache = MessageCacheService(account: 'prod_u42_');
          await cache.saveChatMessages(5, [
            {'id': 1}
          ]);
        });

        /// 服务器上是别的钥，其余同 [strict]。
        Object? elsewhere(_Request r) {
          final reply = strict(r);
          return r.path == '/keys/status' && (reply as Map)['code'] == 200
              ? ok({'identity_key_fingerprint': other, 'remaining_prekeys': 80})
              : reply;
        }

        Future<void> expectKept() async {
          await LocalContentCleaner.idle;
          expect(AuthSession.token, pendingToken);
          expect(AuthSession.isAuthorized, isFalse);
          expect(auth.getCurrentUserId(), 42);
          expect(await cache.getChatMessages(5), hasLength(1));
          expect(to('/auth/activate'), isEmpty);
        }

        test('身份在别处重置过', () async {
          respond = elsewhere;
          final before = signal.localIdentityFingerprint();
          expect(await IdentityKeyGate().onColdStart(),
              KeyGateResult.identityMismatch);
          await expectKept();
          expect(signal.localIdentityFingerprint(), before);
          // 「查看历史」进首页：列出本机的会话，不请求服务器
          await cache.saveChatMessages(6, [
            {'message_id': 1, 'sender_user_id': 7, 'sent_at': 100}
          ]);
          final list = ConversationsNotifier(MessageService());
          addTearDown(list.dispose);
          await list.refresh();
          expect([for (final c in list.state.value!) (c.id, c.contactUserId)],
              [(6, 7)]);
          expect(to('/messages/conversations'), isEmpty);
          await expectKept();
        });

        test('换机询问页：选重置时闸门接口可用', () async {
          await noLocalKey();
          respond = elsewhere;
          expect(await IdentityKeyGate().onColdStart(),
              KeyGateResult.needsMigrationPrompt);
          await expectKept();
          expect(await IdentityKeyGate().beginReset(),
              KeyGateResult.needsResetPassword);
          await expectKept();
        });

        test('重置待输密码：输了密码就能完成', () async {
          await noLocalKey();
          await signal.generateIdentityKey(
              userId: 42, expectedFingerprint: other, reset: true);
          respond = (r) => r.path == '/keys/identity' &&
                  r.auth == 'Bearer $pendingToken'
              ? ok({
                  'fingerprint': signal.localIdentityFingerprint(),
                  'token': newToken,
                  'refresh_token': 'new-refresh',
                })
              : elsewhere(r);
          expect(await IdentityKeyGate().onColdStart(),
              KeyGateResult.needsResetPassword);
          await expectKept();
          expect(await IdentityKeyGate().resetIdentity('pw'),
              KeyGateResult.ready);
          expect(AuthSession.token, newToken);
          expect(AuthSession.isAuthorized, isTrue);
          expect(await cache.getChatMessages(5), hasLength(1));
        });

        test('服务器上从没登记过公钥：换来的是正式的，接着上传', () async {
          respond = (r) => switch (r.path) {
                '/auth/device-session' => ok(session(newToken, 'new-refresh')),
                '/keys/status' when r.auth == 'Bearer $newToken' =>
                  ok({'identity_key_fingerprint': ''}),
                '/keys/identity' =>
                  ok({'fingerprint': signal.localIdentityFingerprint()}),
                _ => strict(r),
              };
          expect(await IdentityKeyGate().onColdStart(), KeyGateResult.ready);
          expect(to('/keys/identity').single.auth, 'Bearer $newToken');
          expect(to('/auth/activate/challenge'), isEmpty);
        });
      });
    });

    test('保存后、作废前中断：新的一对有效，下次启动不再换', () async {
      respond = (r) => r.path == '/auth/logout' ? null : defaults(r);
      await ws.connect();
      await until(() => to('/auth/logout').isNotEmpty, '作废请求');
      await settle();
      expectNewPair();
      expect(ws.isConnected, isTrue);
      auth.debugResetDeviceSession();
      ws.disconnect();
      await ws.connect();
      expect(to('/auth/device-session').length, 1);
      expect(to('/auth/logout').where((r) => r.auth == 'Bearer $newToken'),
          isEmpty);
    });

    test('续期得到的 token 返回前已写进文件', () async {
      await newLogin();
      final renewed = _jwt('renewed');
      expect(
          await AuthSession.saveRefreshed(
              usedRefreshToken: 'new-refresh', token: renewed),
          isTrue);
      final bytes = File(user.path!).readAsBytesSync();
      expect(latin1.decode(bytes), contains(renewed));
    });

    test('换证期间登出：不会把登录态写回来', () async {
      final gate = Completer<void>();
      respond = (r) async {
        if (r.path == '/auth/device-session') await gate.future;
        return defaults(r);
      };
      final connecting = ws.connect();
      await until(() => to('/auth/device-session').isNotEmpty, '换证请求');
      await auth.logout();
      gate.complete();
      await connecting;
      await settle();
      expect(user.get('token'), isNull);
      expect(user.get('refresh_token'), isNull);
      expect(sockets, isEmpty);
    });

    test('换证期间重签过 token（如重置身份）：丢弃换证结果，不作废任何 token', () async {
      final reissued = _jwt('reissued');
      respond = (r) async {
        if (r.path == '/auth/device-session') {
          await user.putAll(
              {'token': reissued, 'refresh_token': 'reissued-refresh'});
        }
        return defaults(r);
      };
      await ws.connect();
      expect(AuthSession.token, reissued);
      expect(AuthSession.refreshToken, 'reissued-refresh');
      expect(AuthSession.isLegacyDevice, isTrue);
      expect(sockets.single.queryParameters['token'], reissued);
      await settle();
      expect(to('/auth/logout'), isEmpty);
    });

    test('换证期间有续期在途：续期结果丢弃，原请求用新 token 重试', () async {
      final gate = Completer<void>();
      respond = (r) async {
        if (r.path == '/probe' && r.auth == 'Bearer $oldToken') {
          return {'code': 2201, 'msg': 'x'};
        }
        if (r.path == '/auth/refresh-token') {
          await gate.future;
          return ok({'token': _jwt('stale'), 'expires_in': 1});
        }
        return defaults(r);
      };
      final probe = ApiService().get('/probe');
      await until(() => to('/auth/refresh-token').isNotEmpty, '续期请求');
      await ws.connect();
      expectNewPair();
      gate.complete();
      expect((await probe).data['code'], 200);
      expectNewPair();
      expect(to('/probe').last.auth, 'Bearer $newToken');
    });

    test('WebSocket 连接前的续期在途时换了一对：用新 token 连接', () async {
      await user.put('token', _jwt('old', expired: true));
      auth.debugResetDeviceSession();
      respond = (r) async {
        if (r.path == '/auth/device-session') return {'code': 500, 'msg': 'x'};
        if (r.path == '/auth/refresh-token') {
          await AuthSession.save(
              token: newToken,
              refreshToken: 'new-refresh',
              deviceId: savedId,
              authState: 'full');
          return ok({'token': _jwt('stale'), 'expires_in': 1});
        }
        return defaults(r);
      };
      await ws.connect();
      expectNewPair();
      expect(sockets.single.queryParameters['token'], newToken);
    });

    test('重试途中 token 又换过：换下来的失效不会把用户踢下线', () async {
      final mid = _jwt('mid');
      respond = (r) async {
        if (r.path == '/auth/refresh-token') {
          return ok({'token': mid, 'expires_in': 1});
        }
        if (r.path == '/probe') {
          if (r.auth == 'Bearer $mid') {
            await AuthSession.save(
                token: newToken,
                refreshToken: 'new-refresh',
                deviceId: savedId,
                authState: 'full');
          }
          return {'code': 2201, 'msg': 'x'};
        }
        return defaults(r);
      };
      await ApiService().get('/probe');
      expectNewPair();
      expect(user.get('user_id'), 42);
    });

    test('已有设备号的不换；本机没有钥的照样换，只是待授权', () async {
      await newLogin();
      await auth.ensureDeviceSession();
      expect(to('/auth/device-session'), isEmpty);
      await legacyLogin();
      await noLocalKey();
      await auth.ensureDeviceSession();
      expect(AuthSession.token, pendingToken);
      expect(AuthSession.isAuthorized, isFalse);
    });
  });

  group('续期失败', () {
    late Object? Function() refreshReply;
    late MessageCacheService cache;
    var renewed = false;
    setUp(() async {
      await newLogin();
      renewed = false;
      cache = MessageCacheService(account: 'prod_u42_');
      await cache.saveChatMessages(5, [
        {'id': 1}
      ]);
      respond = (r) {
        if (r.path == '/auth/refresh-token') return refreshReply();
        if (r.path == '/probe' && !renewed) return {'code': 2201, 'msg': 'x'};
        return defaults(r);
      };
    });

    for (final (name, reply) in <(String, Object?)>[
      ('断网', null),
      ('服务器出错', {'code': 500, 'msg': 'x'}),
      ('响应格式不对', {'code': 200, 'data': {}}),
      ('响应格式不对（不是对象）', 'x'),
    ]) {
      test('$name：不登出、不清内容，原请求按网络错误失败，恢复后能续上', () async {
        refreshReply = () => reply;
        final failure = throwsA(isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.connectionError)
            .having((e) => e.response, 'response', isNull));
        await Future.wait([
          expectLater(ApiService().get('/probe'), failure),
          expectLater(ApiService().get('/probe'), failure),
        ]);
        expect(to('/auth/refresh-token'), hasLength(1), reason: '并发共用一次');
        expect(AuthSession.token, newToken);
        expect(user.get('user_id'), 42);
        await LocalContentCleaner.idle;
        expect(await cache.getChatMessages(5), hasLength(1));

        final token = _jwt('renewed'); // 只生成一次，跨秒时两次的过期时间不同
        refreshReply = () {
          renewed = true;
          return ok({'token': token, 'expires_in': 1});
        };
        expect((await ApiService().get('/probe')).data['code'], 200);
        expect(AuthSession.token, token);
      });
    }

    test('服务器明确说登录已失效：登出并清理', () async {
      for (final code in [2201, 2202, 2203, 401]) {
        await newLogin();
        refreshReply = () => {'code': code, 'msg': 'x'};
        await ApiService().get('/probe');
        expect(AuthSession.token, '', reason: '$code');
        expect(signal.currentUserId, isNull);
        await signal.initialize(
            userId: 42, deviceId: AppConfig.defaultDeviceId);
      }
      await LocalContentCleaner.idle;
      expect(await cache.getChatMessages(5), isEmpty);
    });

    test('旧 token 失效、待授权的失效、refresh token 到期：退出登录，但不清聊天记录、附件和密钥',
        () async {
      refreshReply = () => {'code': 2201, 'msg': 'x'};
      final temp = await Directory.systemTemp.createTemp('bat_talk_keep');
      addTearDown(() => temp.delete(recursive: true));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(pathProvider, (_) async => temp.path);
      addTearDown(
          () => messenger.setMockMethodCallHandler(pathProvider, null));
      final attachment = File('${temp.path}/attachments/x')
        ..createSync(recursive: true);
      final fingerprint = signal.localIdentityFingerprint();
      await settings.delete('content_wipe_pending'); // 前面的用例留下的
      for (final (name, enter) in <(String, Future<void> Function())>[
        ('旧 token', legacyLogin),
        ('待授权', () => newLogin(state: 'pending')),
        ('refresh token 到期', () => AuthSession.save(
              token: newToken,
              refreshToken: _jwt('r', expired: true),
              deviceId: savedId,
              authState: 'full',
              extra: {'user_id': 42},
            )),
      ]) {
        await enter();
        await ApiService().get('/probe');
        expect(AuthSession.token, '', reason: name);
        await LocalContentCleaner.idle;
        expect(await cache.getChatMessages(5), hasLength(1), reason: name);
        expect(attachment.existsSync(), isTrue, reason: name);
        await signal.initialize(
            userId: 42, deviceId: AppConfig.defaultDeviceId);
        expect(signal.localIdentityFingerprint(), fingerprint, reason: name);
      }
      expect(settings.get('content_wipe_pending'), isNull);
      // 同一账号重新登录后照样在，重启补做清理也不会删它
      await LocalContentCleaner.resume();
      await LocalContentCleaner.beginSession('prod_u42_');
      expect(await cache.getChatMessages(5), hasLength(1));
    });

    test('失效有具体原因：首次登记公钥、解封的保留本机记录，管理员重置的照旧清；都回登录页说明', () async {
      final original = ApiService.onSessionEnded;
      addTearDown(() => ApiService.onSessionEnded = original);
      final notices = <String>[];
      ApiService.onSessionEnded = notices.add;
      for (final (code, notice, kept) in [
        (2207, 'session_superseded_notice', true),
        (2714, 'ban_lifted_notice', true),
        (2715, 'password_reset_notice', false),
      ]) {
        await cache.saveChatMessages(5, [
          {'id': 1}
        ]);
        await newLogin();
        final fingerprint = signal.localIdentityFingerprint();
        refreshReply = () => {'code': code, 'msg': 'x'};
        final inner = respond;
        respond = (r) =>
            r.path == '/coded' ? {'code': code, 'msg': 'x'} : inner(r);
        await ApiService().get('/coded');
        respond = inner;
        expect(AuthSession.token, '', reason: '$code');
        expect(notices.removeLast(), notice);
        await LocalContentCleaner.idle;
        cache = MessageCacheService(account: 'prod_u42_');
        expect(await cache.getChatMessages(5), hasLength(kept ? 1 : 0),
            reason: '$code');
        await signal.initialize(
            userId: 42, deviceId: AppConfig.defaultDeviceId);
        expect(signal.localIdentityFingerprint(), fingerprint);
      }
    });

    test('登录着却收到「没有密码」：记下来，之后设密码不要求填旧密码', () async {
      await newLogin();
      await user.put('has_password', true);
      final inner = respond;
      respond = (r) => r.path == '/keys/identity'
          ? {'code': 2701, 'msg': 'x'}
          : inner(r);
      await ApiService().post('/keys/identity', data: {});
      expect(auth.hasPassword(), isFalse);
    });

    test('会清本机记录的只有这几处', () {
      final callers = <String>[];
      for (final f in Directory('lib').listSync(recursive: true)) {
        if (f is! File || !f.path.endsWith('.dart')) continue;
        if (f.path.endsWith('local_content_cleaner.dart')) continue;
        for (final m in RegExp(r'LocalContentCleaner\s*\.(wipe\w*)\(')
            .allMatches(f.readAsStringSync())) {
          callers.add('${f.uri.pathSegments.last} ${m[1]}');
        }
      }
      // auth_service：logout（用户主动登出、注销账号、被其他设备移除）
      // api_service：正式登录被服务器作废，见 _keepContentOnInvalidToken
      expect(callers..sort(), [
        'api_service.dart wipe',
        'auth_service.dart wipe',
        'auth_service.dart wipeAccount',
      ]);
    });

    test('WebSocket 不认当前 token：核对后登出；已经换过 token 的不管', () async {
      refreshReply = () => {'code': 2201, 'msg': 'x'};
      final inner = respond;
      respond = (r) =>
          r.path == '/auth/profile' ? {'code': 2201, 'msg': 'x'} : inner(r);
      ws.onUnauthorized!(oldToken);
      await settle();
      expect(to('/auth/profile'), isEmpty);
      expect(AuthSession.token, newToken);

      ws.onUnauthorized!(newToken);
      await until(() => AuthSession.token.isEmpty, '登出');
      expect(to('/auth/profile'), hasLength(1));
    });

    test('请求在路上时换了账号：不用新账号的 token 重发，也不影响新账号', () async {
      final gate = Completer<void>();
      refreshReply = () => ok({'token': _jwt('b2'), 'expires_in': 1});
      final inner = respond;
      respond = (r) async {
        if (r.path == '/probe') await gate.future;
        return inner(r);
      };
      final probe = expectLater(
          ApiService().get('/probe'), throwsA(isA<DioException>()));
      await until(() => to('/probe').isNotEmpty, '请求发出');
      final tokenB = _jwt('b');
      await user.clear();
      await AuthSession.save(
          token: tokenB, refreshToken: 'b', deviceId: savedId, extra: {'user_id': 43});
      gate.complete();
      await probe;
      expect(to('/probe'), hasLength(1));
      expect(to('/auth/refresh-token'), isEmpty);
      expect(AuthSession.token, tokenB);
    });
  });

  group('服务器返回待授权', () {
    late void Function()? original;
    var returned = 0;
    setUp(() {
      returned = 0;
      original = ApiService.onDeviceNotAuthorized;
      ApiService.onDeviceNotAuthorized = () => returned++;
    });
    tearDown(() => ApiService.onDeviceNotAuthorized = original);
    Object? denied(_Request r) => r.path == '/probe'
        ? {'code': 2204, 'msg': 'x'}
        : defaults(r);

    test('只回一次闸门，断开连接，不登出', () async {
      await newLogin();
      await ws.connect();
      expect(ws.isConnected, isTrue);
      respond = denied;
      await Future.wait(
          [ApiService().get('/probe'), ApiService().get('/probe')]);
      final last = await ApiService().get('/probe');
      expect(last.data['code'], 2204);
      expect(returned, 1);
      expect(ws.isConnected, isFalse);
      expect(AuthSession.isAuthorized, isFalse);
      expect(AuthSession.token, newToken);
    });

    test('本来就是待授权（闸门页面里调到不允许的接口）：不跳转', () async {
      await newLogin(state: 'pending');
      respond = denied;
      await ApiService().get('/probe');
      expect(returned, 0);
    });

    test('旧请求晚返回、已换成正式 token：用新 token 重试，不回闸门', () async {
      await newLogin(state: 'pending');
      final full = _jwt('full');
      respond = (r) async {
        if (r.path == '/probe' && r.auth == 'Bearer $newToken') {
          await AuthSession.save(
              token: full, refreshToken: 'full-refresh', authState: 'full');
          return denied(r);
        }
        return defaults(r);
      };
      expect((await ApiService().get('/probe')).data['code'], 200);
      expect(returned, 0);
      expect(AuthSession.isAuthorized, isTrue);
    });
  });

  test('带设备号的登出：只发 /auth/logout，由服务器停用设备行', () async {
    for (final state in ['full', 'pending']) {
      requests.clear();
      await newLogin(state: state);
      await auth.logout();
      expect(requests.map((r) => r.path), ['/auth/logout'], reason: state);
      expect(requests.single.auth, 'Bearer $newToken');
      expect(requests.single.body['refresh_token'], 'new-refresh');
      expect(user.isEmpty, isTrue);
    }
  });

  group('退出后本机没有可读内容', () {
    late Directory temp;
    late File image, voice, attachment, recording, unrelated;
    late List<File> picked;
    const mine = 'prod_u42_', other = 'prod_u43_';
    const secret = 'SECRET-PLAINTEXT';

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('bat_talk_tmp');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => temp.path);
      File put(String name) => File('${temp.path}/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync(secret);
      image = put('encrypted_images/a.dec');
      voice = put('dec_voice_1.m4a');
      attachment = put('attachments/x/合同.pdf');
      recording = put('voice_123.m4a');
      unrelated = put('other.txt');
      const uuid = '0f8fad5b-d9cb-469f-a165-70867728950e';
      picked = [
        put('scaled_1.jpg'),
        put('${uuid}123.jpg'),
        put('$uuid/原图.jpg'),
        put('file_picker/1/合同.pdf'),
      ];

      for (final account in [mine, other]) {
        final cache = MessageCacheService(account: account);
        await cache.saveChatMessages(5, [
          {'id': 1, 'text': secret}
        ]);
        await cache.saveGroupMessages(7, [
          {'id': 1, 'text': secret}
        ]);
        final keys = ChatLocalState(account: account);
        final local = await keys.open();
        await local.put(keys.pinnedMessage('conv_5'), {'text': '$account$secret'});
        await local.put(keys.hiddenMessages('conv_5'), ['k1']);
        final state = await HiveSyncState.open((prefix: account, userId: 1));
        await state.initialize('ev', 3);
        await state.initialize('pc_5', 9);
        await state.initialize('gc_7', 9);
        await const MessageIdLedger().registerSent(account, 'c1', 2, 'mid');
      }
    });
    tearDown(() async {
      await temp.delete(recursive: true);
    });

    Future<void> expectWiped() async {
      await LocalContentCleaner.idle;
      final dir = File(user.path!).parent;
      final names = [for (final f in dir.listSync()) f.uri.pathSegments.last];
      expect(names.where((n) => n.contains('_msg_$mine')), isEmpty);
      final state = await HiveSyncState.open((prefix: mine, userId: 42));
      expect(state.initializedKeys, isEmpty, reason: '游标要和缓存一起清');
      final keys = ChatLocalState(account: mine);
      final local = await keys.open();
      expect(local.get(keys.pinnedMessage('conv_5')), isNull);
      expect(local.get(keys.hiddenMessages('conv_5')), ['k1']);
      expect(utf8.decode(File(local.path!).readAsBytesSync(), allowMalformed: true),
          isNot(contains('$mine$secret')),
          reason: '文件里也不能留下');
      expect(await Hive.openBox(MessageIdLedger.boxName(mine)), isNotEmpty);
      expect(signal.localIdentityFingerprint(), isNotNull);
      for (final f in [image, voice, attachment, recording, ...picked]) {
        expect(f.existsSync(), isFalse, reason: f.path);
      }
      expect(unrelated.existsSync(), isTrue);
    }

    Future<void> expectOtherKept() async {
      final cache = MessageCacheService(account: other);
      expect(await cache.getChatMessages(5), hasLength(1));
      expect(await cache.getGroupMessages(7), hasLength(1));
      final state = await HiveSyncState.open((prefix: other, userId: 43));
      expect(state.cursorOf('pc_5'), 9);
      final keys = ChatLocalState(account: other);
      expect((await keys.open()).get(keys.pinnedMessage('conv_5')), isNotNull);
    }

    test('退出登录：删掉本账号的，其他账号不动；旧页面不能再写回来', () async {
      await newLogin();
      final open = MessageCacheService(account: mine);
      await auth.logout();
      expect(user.isEmpty, isTrue);
      await open.saveChatMessages(5, [
        {'id': 2, 'text': secret}
      ]);
      await expectLater(open.updateGroupMessages(7, (m) => [
            {'id': 2}
          ]), throwsStateError);
      expect(await open.getChatMessages(5), isEmpty);
      await Hive.deleteBoxFromDisk('chat_msg_${mine}5'); // 读取会建空文件
      await Hive.deleteBoxFromDisk('group_msg_${mine}7');
      await expectWiped();
      await expectOtherKept();
      // 重新登录后照常能写
      final next = MessageCacheService(account: mine);
      await next.saveChatMessages(5, [
        {'id': 3}
      ]);
      expect(await next.getChatMessages(5), hasLength(1));
    });

    test('离线期间被移除，下一次请求发现 token 失效：同样删掉', () async {
      await newLogin();
      respond = (r) => {'code': 2201, 'msg': 'x'};
      try {
        await ApiService().get('/probe');
      } catch (_) {}
      await until(() => AuthSession.token.isEmpty, '清登录态');
      await expectWiped();
      await expectOtherKept();
    });

    test('iOS 的 tmp：选过的图片、文件原件都删，系统的和别处的不动', () async {
      await newLogin();
      final container = await Directory.systemTemp.createTemp('container');
      final caches = Directory('${container.path}/Library/Caches')
        ..createSync(recursive: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => caches.path);
      LocalContentCleaner.debugIsIOS = true;
      addTearDown(() => LocalContentCleaner.debugIsIOS = null);
      File put(String name) => File('${container.path}/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync(secret);
      final report = put('tmp/报告.pdf'), image = put('tmp/image_picker_1.jpg');
      final inbox = put('tmp/com.battalk.app-Inbox/a.pdf');
      final kept = [
        put('tmp/MediaCache/x'),
        put('tmp/frontendAbc/main.dill'),
        put('tmp/CFNetworkDownload_1.tmp'),
        put('Documents/报告2.pdf'),
      ];
      await auth.logout();
      expect([report, image, inbox].map((f) => f.existsSync()),
          everyElement(isFalse));
      expect(kept.map((f) => f.existsSync()), everyElement(isTrue));
      expect(settings.get('content_wipe_pending'), isEmpty);
      await container.delete(recursive: true);
    });

    test('退出后旧聊天页不能再写置顶；重新登录后能写', () async {
      await newLogin();
      final page = ChatLocalState(account: mine);
      await auth.logout();
      await page.savePinnedMessage('conv_5', {'text': secret});
      final next = ChatLocalState(account: mine);
      expect((await next.open()).get(next.pinnedMessage('conv_5')), isNull);
      await next.savePinnedMessage('conv_5', {'text': 'x'});
      expect((await next.open()).get(next.pinnedMessage('conv_5')), isNotNull);
      await next.savePinnedMessage('conv_5', null);
      expect((await next.open()).get(next.pinnedMessage('conv_5')), isNull);
    });

    test('没删干净又重新登录：标记去掉，下次启动不删新缓存', () async {
      final next = MessageCacheService(account: mine);
      await settings.put('content_wipe_pending', [mine, 'prod_u44_']);
      await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
      await LocalContentCleaner.beginSession(mine);
      expect(settings.get('content_wipe_pending'), ['prod_u44_']);

      // 旧版留下的标记：登录着的跳过
      await newLogin();
      await settings.put('content_wipe_pending', [mine]);
      await LocalContentCleaner.resume();
      expect(settings.get('content_wipe_pending'), isEmpty);
      expect(await next.getChatMessages(5), hasLength(1));
      expect(voice.existsSync(), isTrue);
    });

    test('清理卡住：登录不会一直等，旧清理也不再删新会话的内容', () async {
      await newLogin();
      final stuck = Completer<String>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) => stuck.future);
      LocalContentCleaner.waitLimit = const Duration(milliseconds: 300);
      addTearDown(() =>
          LocalContentCleaner.waitLimit = const Duration(seconds: 5));
      final wiping = LocalContentCleaner.wipe(mine);
      final queued = LocalContentCleaner.wipe(mine);
      await LocalContentCleaner.beginSession(other);
      final fresh = MessageCacheService(account: mine);
      await fresh.saveChatMessages(5, [
        {'id': 9}
      ]);
      stuck.complete(temp.path);
      await Future.wait([wiping, queued]);
      expect(voice.existsSync(), isTrue);
      expect(await fresh.getChatMessages(5), hasLength(1));
      expect(settings.get('content_wipe_pending'), [mine],
          reason: '登录的是另一个账号，没删完的下次再删');
      await settings.put('content_wipe_pending', <String>[]);
    });

    test('删除出错：照样退出，其余的照删，下次启动补删', () async {
      await newLogin();
      // 没有写权限的目录，里面的附件删不掉
      final locked = Directory('${temp.path}/attachments');
      Process.runSync('chmod', ['500', '${locked.path}/x']);
      await auth.logout();
      expect(user.isEmpty, isTrue);
      expect(settings.get('content_wipe_pending'), [mine]);
      expect(voice.existsSync(), isFalse);
      Process.runSync('chmod', ['700', '${locked.path}/x']);
      await LocalContentCleaner.resume();
      expect(settings.get('content_wipe_pending'), isEmpty);
      await expectWiped();
    });
  });

  test('日志里没有 token：连接地址、握手失败的异常、续期响应', () async {
    await newLogin();
    final leaked = _jwt('leaked');
    await user.put('token', _jwt('short', expired: true));
    respond = (r) => r.path == '/auth/refresh-token'
        ? {
            'code': 500,
            'data': {'token': leaked}
          }
        : defaults(r);
    ws.channelFactory = (uri) => _FakeChannel(WebSocketException(
        "Connection to '$uri#' was not upgraded to websocket"));
    await ws.connect();
    ws.disconnect();
    final log = DebugLogBuffer.instance.entries.map((e) => e.message).join();
    expect(log, contains('was not upgraded'));
    expect(log, contains('token=***'));
    expect(log, isNot(contains(leaked)));
    expect(log, isNot(contains(AuthSession.token)));
  });

  testWidgets('收到 device_removed：清登录态、回登录页并提示，密钥保留，不再请求服务器',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigatorKey,
      home: const Text('home'),
      routes: {'/login': (_) => const Scaffold(body: Text('login'))},
    ));
    final fp = signal.localIdentityFingerprint();
    await tester.runAsync(() async {
      await newLogin();
      await MessageCacheService(account: 'prod_u42_').saveChatMessages(5, [
        {'id': 1}
      ]);
      await ws.connect();
      await settle();
      requests.clear();
      channels.last.incoming.add(jsonEncode({'type': 'device_removed'}));
      await until(() => user.isEmpty, '清登录态');
    });
    // 清理完才回登录页，机器忙时要很久
    for (var i = 0; i < 500 && find.text('login').evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text('login'), findsOneWidget);
    expect(find.text('home'), findsNothing);
    final text = AppText(AppLanguageNotifier.currentLanguage());
    expect(find.text(text.t('md_removed_notice')), findsOneWidget);
    expect(Hive.isBoxOpen('chat_msg_prod_u42_5'), isFalse);
    expect(File('${File(user.path!).parent.path}/chat_msg_prod_u42_5.hive').existsSync(),
        isFalse);
    expect(ws.isConnected, isFalse);
    expect(signal.localIdentityFingerprint(), fp);
    expect(to('/auth/logout'), isEmpty);
    expect(settings.get(DeviceIdentity.installIdKey), savedId);
    await tester.pumpWidget(const SizedBox());
  });

  test('多设备文案三种语言都有', () {
    final source = File('lib/ui/i18n/app_text.dart').readAsStringSync();
    final counts = <String, int>{};
    for (final m in RegExp(r"'(md_\w+)':").allMatches(source)) {
      counts.update(m[1]!, (n) => n + 1, ifAbsent: () => 1);
    }
    expect(counts, isNotEmpty);
    expect(counts.entries.where((e) => e.value != 3), isEmpty);
    expect(const AppText(AppLanguage.zh).t('md_removed_notice'), '这台设备已被移除');
  });
}
