// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 身份公钥上传的请求和响应：走真实的 KeyService / ApiService，连到本机的假后端。
//
// HttpOverrides 把所有连接都改到 127.0.0.1，不会连线上服务器。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/key_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const _password = 'correct-horse-7731';

class _LocalOnly extends HttpOverrides {
  _LocalOnly(this.port);
  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory =
            (uri, _, __) => Socket.startConnect('127.0.0.1', port);
}

/// 握手立即成功、之后不收不发的 WebSocket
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

void main() {
  // 清登录态时会查 navigatorKey，需要 binding
  TestWidgetsFlutterBinding.ensureInitialized();
  final signal = SignalProtocolService();
  late HttpServer backend;
  late Box user;
  final requests = <({String path, String? auth, Map<String, dynamic> body})>[];
  late Object? Function(String path, String? auth, Map<String, dynamic> body)
      respond;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_upload_req');
    Hive.init(dir.path);
    user = await Hive.openBox(AppConfig.userBox);
    await Hive.openBox(AppConfig.keysBox);
    await Hive.openBox(AppConfig.sessionsBox);
    await Hive.openBox(AppConfig.settingsBox);
    backend = await HttpServer.bind('127.0.0.1', 0);
    HttpOverrides.global = _LocalOnly(backend.port);
    backend.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final body = text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>;
      final path = req.uri.path.replaceFirst('/api/v1', '');
      final auth = req.headers.value('authorization');
      requests.add((path: path, auth: auth, body: body));
      final reply = respond(path, auth, body);
      if (reply == null) {
        // 处理完但响应丢失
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
    requests.clear();
    DebugLogBuffer.instance.clear();
    await user.putAll({
      'token': 'old-access-token-0123456789',
      'refresh_token': 'old-refresh',
      'user_id': 42,
      'token_device_id': 'a' * 32,
    });
    await Hive.box(AppConfig.keysBox).clear();
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
  });

  Future<Map<String, dynamic>> upload(
          {String expected = '', bool reset = false}) =>
      KeyService().uploadIdentityKey(
        deviceId: AppConfig.defaultDeviceId,
        registrationId: 1,
        identityKey: base64Encode(List.filled(32, 7)),
        expectedFingerprint: expected,
        resetIdentity: reset,
        password: reset ? _password : null,
      );

  test('首次上传也带 expected_fingerprint（空串），不带重置和密码', () async {
    respond = (_, __, ___) => {'code': 200, 'data': {'success': true}};
    await upload();
    final body = requests.single.body;
    expect(body.containsKey('expected_fingerprint'), isTrue,
        reason: '缺省会被后端当成旧版客户端，直接覆盖');
    expect(body['expected_fingerprint'], '');
    expect(body.containsKey('reset_identity'), isFalse);
    expect(body.containsKey('password'), isFalse);
  });

  test('重置带期望指纹、重置标志和密码；密码不进日志', () async {
    respond = (_, __, ___) =>
        {'code': IdentityKeyUploadException.codePasswordIncorrect, 'msg': 'x'};
    await expectLater(
        upload(expected: 'aabb', reset: true),
        throwsA(isA<IdentityKeyUploadException>()
            .having((e) => e.code, 'code', 2702)));
    final body = requests.first.body;
    expect(body['expected_fingerprint'], 'aabb');
    expect(body['reset_identity'], isTrue);
    expect(body['password'], _password);
    // 网络失败走另一条记日志的路径
    respond = (_, __, ___) => null;
    await expectLater(upload(expected: 'aabb', reset: true),
        throwsA(isA<IdentityKeyUploadException>()));
    expect(DebugLogBuffer.instance.entries, isNotEmpty);
    expect(
        DebugLogBuffer.instance.entries
            .where((e) => e.message.contains(_password)),
        isEmpty);
  });

  test('冲突和网络失败能分清', () async {
    respond = (_, __, ___) => {'code': 2304, 'msg': 'x'};
    await expectLater(
        upload(),
        throwsA(isA<IdentityKeyUploadException>().having((e) => e.code, 'code',
            IdentityKeyUploadException.codeConflict)));
    respond = (_, __, ___) => null;
    await expectLater(
        upload(),
        throwsA(isA<IdentityKeyUploadException>()
            .having((e) => e.code, 'code', isNull)));
  });

  test('重置成功：两个新 token 都写入本机', () async {
    var serverFp = 'aabbccddeeff0011';
    respond = (path, _, body) {
      if (path == '/keys/status') {
        return {
          'code': 200,
          'data': {
            'identity_key_fingerprint': serverFp,
            'remaining_prekeys': 80,
          },
        };
      }
      if (path == '/keys/identity') {
        serverFp = signal.computeKeyFingerprint(
            base64Decode(body['identity_key'] as String));
        return {
          'code': 200,
          'data': {
            'success': true,
            'token': 'new-access-token-0123456789',
            'refresh_token': 'new-refresh',
          },
        };
      }
      return {'code': 200, 'data': {'uploaded_count': 80}};
    };
    expect(await IdentityKeyGate().resetIdentity(_password),
        KeyGateResult.ready);
    expect(user.get('token'), 'new-access-token-0123456789');
    expect(user.get('refresh_token'), 'new-refresh');
    final preKeys = requests.firstWhere((r) => r.path == '/keys/prekeys');
    expect(preKeys.auth, 'Bearer new-access-token-0123456789',
        reason: 'PreKey 必须用新 token 上传，旧的已作废');
  });

  test('重置成功但响应丢失：之后旧 token 被拒，登录态清掉、钥保留；重新登录后恢复',
      () async {
    var serverFp = 'aabbccddeeff0011';
    var revoked = false;
    respond = (path, auth, body) {
      if (path == '/auth/refresh-token') return {'code': 2201, 'msg': 'x'};
      if (revoked && auth!.contains('old-access')) {
        return {'code': 2201, 'msg': 'x'};
      }
      if (path == '/keys/status') {
        return {
          'code': 200,
          'data': {
            'identity_key_fingerprint': serverFp,
            'remaining_prekeys': 80,
          },
        };
      }
      serverFp = signal.computeKeyFingerprint(
          base64Decode(body['identity_key'] as String));
      revoked = true;
      return null;
    };
    await expectLater(IdentityKeyGate().resetIdentity(_password),
        throwsA(isA<IdentityKeyUploadException>()));
    expect(user.get('token'), isNotNull);
    final fp = signal.localIdentityFingerprint();

    // 用户在重置页再点一次：旧 token 已作废，续期也被拒，拦截器清登录态
    await expectLater(IdentityKeyGate().resetIdentity(_password),
        throwsA(isA<IdentityKeyUploadException>()));
    expect(user.get('token'), isNull);
    expect(user.get('refresh_token'), isNull);
    expect(signal.localIdentityFingerprint(), fp);
    expect(signal.identityKeyUploadPending, isTrue);

    // 重新登录
    await user.putAll({
      'token': 'relogin-access-0123456789',
      'refresh_token': 'relogin-refresh',
      'user_id': 42,
      'token_device_id': 'a' * 32,
    });
    await signal.initialize(userId: 42, deviceId: AppConfig.defaultDeviceId);
    expect(await IdentityKeyGate().afterAuth(isRegistration: false),
        KeyGateResult.ready);
    expect(signal.identityKeyUploadPending, isFalse);
    expect(signal.localIdentityFingerprint(), fp);
  });

  group('真实登出', () {
    late AuthService auth;
    setUp(() async {
      // 只有升级前的登录要自己停用设备
      await user.delete('token_device_id');
      respond = (_, __, ___) => {'code': 200, 'data': {'success': true}};
      auth = AuthService()..debugIsMobile = true;
      await signal.generateIdentityKey(
          userId: 42, expectedFingerprint: '', reset: false);
      await signal.confirmIdentityKeyOnServer(
          userId: 42, localFingerprint: signal.localIdentityFingerprint()!);
    });
    tearDown(() => auth.debugIsMobile = null);
    bool deactivated() => requests.any((r) => r.path.contains('/deactivate'));
    bool loggedOut() => requests.any((r) => r.path == '/auth/logout');

    test('平时停用设备', () async {
      await auth.logout();
      expect((deactivated(), loggedOut()), (true, true));
    });

    test('只读时不停用设备（会停掉另一台的推送），凭据照样作废，密钥和标记保留',
        () async {
      final fp = signal.localIdentityFingerprint()!;
      await signal.markIdentityMismatch(userId: 42, localFingerprint: fp);
      await auth.logout();
      expect((deactivated(), loggedOut()), (false, true));
      expect(user.get('token'), isNull);
      expect(signal.localIdentityFingerprint(), fp);
      expect(signal.identityMismatch, isTrue);
    });
  });

  test('离线冷启动放行后，第一次连上 WebSocket 就会比对出不一致', () async {
    var online = false;
    respond = (path, _, __) {
      if (!online) return null;
      if (path == '/keys/status') {
        return {
          'code': 200,
          'data': {'identity_key_fingerprint': 'aabbccddeeff0011'},
        };
      }
      return {'code': 500, 'msg': 'x'};
    };
    await signal.generateIdentityKey(
        userId: 42, expectedFingerprint: '', reset: false);
    await signal.confirmIdentityKeyOnServer(
        userId: 42, localFingerprint: signal.localIdentityFingerprint()!);
    AuthService();
    expect(await IdentityKeyGate().onColdStart(), KeyGateResult.ready);
    expect(signal.identityMismatch, isFalse);

    online = true;
    final ws = WebSocketService()..resetForTest();
    ws.channelFactory = (_) => _FakeChannel();
    addTearDown(ws.resetForTest);
    await ws.connect();
    for (var i = 0; i < 100 && !signal.identityMismatch; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(signal.identityMismatch, isTrue);
  });
}
