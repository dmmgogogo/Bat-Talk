// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 待授权设备的转正挑战（docs/multi-device-implementation.md 1.5、6.7）。
//
// 证明用后端的测试向量核对；其余走真实的 ApiService / AuthService / 闸门，连到本机的假后端。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/api_service.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/device_activation.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:cryptography/cryptography.dart';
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
  final _in = StreamController<dynamic>();

  @override
  Future<void> get ready async {}
  @override
  Stream<dynamic> get stream => _in.stream;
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

typedef _Request = ({String path, String? auth, Map<String, dynamic> body});

const _tokenDevice = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _installId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final file =
      File('../backend/controllers/api/testdata/activate_vectors.json');
  final vectors = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  final cases = (vectors['vectors'] as List).cast<Map<String, dynamic>>();
  final lowOrder = (vectors['low_order_pubs'] as List).cast<String>();

  Future<Uint8List> proofOf(Map<String, dynamic> v, {String? serverPub}) =>
      computeActivationProof(
        identityPrivateKey: base64Decode(v['identity_priv'] as String),
        userId: int.parse(v['uid'] as String),
        deviceId: v['device_id'] as String,
        challengeId: v['challenge_id'] as String,
        serverPub: base64Decode(serverPub ?? v['server_pub'] as String),
        nonce: base64Decode(v['nonce'] as String),
        fingerprint: v['fingerprint'] as String,
      );

  group('证明', () {
    test('与后端的测试向量一致', () async {
      expect(cases, isNotEmpty);
      for (final v in cases) {
        expect(base64Encode(await proofOf(v)), v['proof'],
            reason: v['name'] as String);
      }
    });

    test('服务器公钥是低阶点时拒绝', () async {
      expect(lowOrder, isNotEmpty);
      for (final pub in lowOrder) {
        await expectLater(
            proofOf(cases.first, serverPub: pub), throwsFormatException);
      }
    });

    test('长度不对时拒绝，不截断', () async {
      await expectLater(
          proofOf(cases.first, serverPub: base64Encode(Uint8List(31))),
          throwsA(anything));
    });
  });

  final signal = SignalProtocolService();
  final auth = AuthService();
  final ws = WebSocketService();
  final pendingToken = _jwt('pending');
  final fullToken = _jwt('full');
  final nonce = base64Encode(List.generate(32, (i) => i));
  const challengeId = '0f1e2d3c4b5a69788796a5b4c3d2e1f0';

  late HttpServer backend;
  late Box user;
  late String serverPub;
  final requests = <_Request>[];
  final sockets = <Uri>[];
  late FutureOr<Object?> Function(_Request) respond;

  Object? ok([Object? data]) => {'code': 200, 'data': data ?? {}};
  Map<String, dynamic> fullSession() => {
        'token': fullToken,
        'refresh_token': 'full-refresh',
        'expires_in': 1,
        'device_id': _tokenDevice,
        'auth_state': 'full',
      };
  Object? defaults(_Request r) => switch (r.path) {
        '/auth/activate/challenge' => ok({
            'challenge_id': challengeId,
            'server_pub': serverPub,
            'nonce': nonce,
            'expires_in': 60,
          }),
        '/auth/activate' => ok(fullSession()),
        '/keys/status' => ok({
            'identity_key_fingerprint': signal.localIdentityFingerprint(),
            'remaining_prekeys': 80,
          }),
        _ => ok({'has_password': true}),
      };
  Iterable<_Request> to(String path) => requests.where((r) => r.path == path);

  Future<void> until(bool Function() done, String what) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue, reason: '没有等到：$what');
  }

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_activation');
    Hive.init(dir.path);
    user = await Hive.openBox(AppConfig.userBox);
    for (final name in [
      AppConfig.settingsBox,
      AppConfig.keysBox,
      AppConfig.sessionsBox,
      AppConfig.messagesBox,
      AppConfig.conversationsBox,
    ]) {
      await Hive.openBox(name);
    }
    final pair = await X25519().newKeyPair();
    serverPub = base64Encode((await pair.extractPublicKey()).bytes);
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

  setUp(() async {
    respond = defaults;
    ws.disconnect();
    ws.resetForTest();
    ws.channelFactory = (uri) {
      sockets.add(uri);
      return _FakeChannel();
    };
    DeviceIdentity.debugDeviceType = 'android';
    await Hive.box(AppConfig.settingsBox)
        .put(DeviceIdentity.installIdKey, _installId);
    await Hive.box(AppConfig.keysBox).clear();
    await user.clear();
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
    await signal.generateIdentityKey(
        userId: 42, expectedFingerprint: '', reset: false);
    await signal.confirmIdentityKeyOnServer(
        userId: 42, localFingerprint: signal.localIdentityFingerprint()!);
    await AuthSession.save(
      token: pendingToken,
      refreshToken: 'pending-refresh',
      deviceId: _tokenDevice,
      authState: AuthSession.statePending,
      extra: {'user_id': 42},
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    requests.clear();
    sockets.clear();
    DebugLogBuffer.instance.clear();
  });

  tearDown(() {
    ws.disconnect();
    DeviceIdentity.debugDeviceType = null;
  });

  void expectStillPending() {
    expect(AuthSession.token, pendingToken);
    expect(AuthSession.refreshToken, 'pending-refresh');
    expect(AuthSession.isAuthorized, isFalse);
    expect(to('/auth/logout'), isEmpty);
  }

  group('转正请求', () {
    test('成功：证明绑定 token 里的设备号，换成正式会话，作废待授权的那一对', () async {
      expect(await DeviceActivation().activate(),
          DeviceActivationResult.activated);
      final sent = to('/auth/activate').single;
      expect(sent.auth, 'Bearer $pendingToken');
      expect(sent.body['challenge_id'], challengeId);
      final keyPair = await signal.loadKeyPair();
      expect(
          sent.body['proof'],
          base64Encode(await computeActivationProof(
            identityPrivateKey: await keyPair.extractPrivateKeyBytes(),
            userId: 42,
            deviceId: _tokenDevice,
            challengeId: challengeId,
            serverPub: base64Decode(serverPub),
            nonce: base64Decode(nonce),
            fingerprint: signal.localIdentityFingerprint()!,
          )));
      expect(AuthSession.token, fullToken);
      expect(AuthSession.refreshToken, 'full-refresh');
      expect(AuthSession.isAuthorized, isTrue);
      await until(() => to('/auth/logout').isNotEmpty, '作废旧 token');
      expect(to('/auth/logout').single.auth, 'Bearer $pendingToken');
      expect(to('/auth/logout').single.body['refresh_token'],
          'pending-refresh');
      final log = DebugLogBuffer.instance.entries.map((e) => e.message).join();
      expect(log, isNot(contains(sent.body['proof'] as String)));
    });

    test('只有 2205 算被拒；其他错误都可以重试，会话不变', () async {
      for (final (code, want) in [
        (2205, DeviceActivationResult.rejected),
        (2105, DeviceActivationResult.unavailable),
        (400, DeviceActivationResult.unavailable),
        (500, DeviceActivationResult.unavailable),
      ]) {
        respond = (r) => r.path == '/auth/activate'
            ? {'code': code, 'msg': 'x'}
            : defaults(r);
        expect(await DeviceActivation().activate(), want, reason: '$code');
        expectStillPending();
      }
    });

    test('取挑战或提交时断网：可以重试，会话不变；再试成功', () async {
      for (final path in ['/auth/activate/challenge', '/auth/activate']) {
        respond = (r) => r.path == path ? null : defaults(r);
        expect(await DeviceActivation().activate(),
            DeviceActivationResult.unavailable);
        expectStillPending();
      }
      respond = defaults;
      expect(await DeviceActivation().activate(),
          DeviceActivationResult.activated);
    });

    test('服务器公钥是低阶点：不提交证明', () async {
      respond = (r) => r.path == '/auth/activate/challenge'
          ? ok({
              'challenge_id': challengeId,
              'server_pub': lowOrder.first,
              'nonce': nonce,
            })
          : defaults(r);
      expect(await DeviceActivation().activate(),
          DeviceActivationResult.unavailable);
      expect(to('/auth/activate'), isEmpty);
      expectStillPending();
    });

    test('响应是别的设备号、或仍是待授权：不采用', () async {
      for (final patch in [
        {'device_id': _installId},
        {'auth_state': 'pending'},
      ]) {
        respond = (r) => r.path == '/auth/activate'
            ? ok({...fullSession(), ...patch})
            : defaults(r);
        expect(await DeviceActivation().activate(),
            DeviceActivationResult.unavailable);
        expectStillPending();
      }
    });

    test('提交期间退出登录：不把新会话写回去', () async {
      respond = (r) async {
        if (r.path == '/auth/activate') await AuthSession.clear();
        return defaults(r);
      };
      expect(await DeviceActivation().activate(),
          DeviceActivationResult.unavailable);
      expect(AuthSession.token, isEmpty);
    });

    test('已经是正式会话：不发请求', () async {
      await user.put('auth_state', 'full');
      expect(await DeviceActivation().activate(),
          DeviceActivationResult.activated);
      expect(requests, isEmpty);
    });
  });

  group('接到真实的闸门', () {
    test('冷启动：挑战通过才放行', () async {
      expect(await IdentityKeyGate().onColdStart(), KeyGateResult.ready);
      expect(AuthSession.isAuthorized, isTrue);
      expect(to('/auth/activate'), hasLength(1));
    });

    test('待授权时重置身份：换成正式会话，不再走挑战', () async {
      await signal.archiveIdentityKey(userId: 42);
      final resetToken = _jwt('reset');
      var serverFp = 'aabbccddeeff0011';
      respond = (r) {
        if (r.path == '/keys/status') {
          return ok({
            'identity_key_fingerprint': serverFp,
            'remaining_prekeys': 80,
          });
        }
        if (r.path == '/keys/identity') {
          serverFp = signal.computeKeyFingerprint(
              base64Decode(r.body['identity_key'] as String));
          return ok({'token': resetToken, 'refresh_token': 'reset-refresh'});
        }
        return defaults(r);
      };
      expect(await IdentityKeyGate().resetIdentity('pw'), KeyGateResult.ready);
      expect(to('/keys/identity').single.body['reset_identity'], isTrue);
      expect(AuthSession.token, resetToken);
      expect(AuthSession.deviceId, _tokenDevice);
      expect(AuthSession.isAuthorized, isTrue);
      expect(to('/auth/activate/challenge'), isEmpty);
      await ws.connect();
      expect(sockets.single.queryParameters['token'], resetToken);
    });

    test('使用中收到 2204：走一次挑战，通过后重新连 WebSocket，不循环', () async {
      await user.put('auth_state', 'full'); // 本机以为是正式的
      respond = (r) => r.path == '/friends' && r.auth == 'Bearer $pendingToken'
          ? {'code': 2204, 'msg': 'x'}
          : defaults(r);
      await ApiService().get('/friends');
      await until(() => sockets.isNotEmpty, '重新连接');
      expect(sockets.single.queryParameters['token'], fullToken);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(to('/auth/activate'), hasLength(1));
      expect(auth.isLoggedIn(), isTrue);
    });

    test('使用中收到 2204 但挑战没有结论：不连 WebSocket，不反复挑战', () async {
      await user.put('auth_state', 'full');
      respond = (r) => switch (r.path) {
            '/friends' => {'code': 2204, 'msg': 'x'},
            '/auth/activate/challenge' => null,
            _ => defaults(r),
          };
      await ApiService().get('/friends');
      await until(
          () => to('/auth/activate/challenge').isNotEmpty, '取挑战');
      await ApiService().get('/friends');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(to('/auth/activate/challenge'), hasLength(1));
      expect(sockets, isEmpty);
      expect(AuthSession.isAuthorized, isFalse);
    });
  });
}
