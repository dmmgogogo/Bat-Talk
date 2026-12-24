// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 登出时有通话：先结束通话，再断开连接。走真实的单例，信令进假的 WebSocket 通道。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/api_service.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/e2ee/call_signal_codec.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/auth/identity_mismatch_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'call_offer_test_helper.dart';
import 'contact_key_test_helpers.dart';

/// 所有连接都改到本机的假后端，不会连线上服务器。
class _LocalOnly extends HttpOverrides {
  _LocalOnly(this.port);
  final int port;
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory =
            (uri, _, __) => Socket.startConnect('127.0.0.1', port);
}

class _Sink implements WebSocketSink {
  final List<String> sent;
  _Sink(this.sent);
  bool closed = false;
  @override
  void add(dynamic event) {
    final type = (jsonDecode(event as String) as Map)['type'] as String;
    // 拨号前会先发心跳确认连接，这里只看别的
    if (!closed && type != 'ping') sent.add(type);
  }

  @override
  Future close([int? closeCode, String? closeReason]) async => closed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Channel implements WebSocketChannel {
  final incoming = StreamController<dynamic>(sync: true);
  final List<String> sent = [];
  @override
  Stream get stream => incoming.stream;
  @override
  late final WebSocketSink sink = _Sink(sent);
  @override
  Future<void> get ready => Future.value();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

String _jwt() {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400 * 365;
  return '${seg({'alg': 'none'})}.${seg({'exp': exp, 'user_id': 2})}.sig';
}

void main() {
  late _Channel channel;
  late HttpServer backend;
  final requests = <String>[];

  /// 没带 token 的请求等它完成才回。
  Completer<void>? lateReply;

  /// 按路径给出的响应，默认成功；null 表示一直不回。
  final replies = <String, Map<String, dynamic>?>{};

  // 请求用的客户端只建一次，假后端要整个文件共用
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    Hive.init((await Directory.systemTemp.createTemp('call_logout')).path);
    backend = await HttpServer.bind('127.0.0.1', 0);
    HttpOverrides.global = _LocalOnly(backend.port);
    backend.listen((req) async {
      final path = req.uri.path.replaceFirst('/api/v1', '');
      final signedIn = req.headers.value('authorization') != null;
      requests.add(signedIn ? path : '$path 未登录');
      await req.drain<void>();
      final reply = !signedIn && path == '/call/diag'
          ? {'code': 2201, 'msg': '没有登录'}
          : replies.containsKey(path)
          ? replies[path]
          : {
              'code': 200,
              'data': {'has_password': true}
            };
      if (!signedIn && path == '/call/diag') await lateReply?.future;
      if (reply == null) return;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(reply));
      await req.response.close();
    });
  });
  tearDownAll(() async {
    HttpOverrides.global = null;
    await backend.close(force: true);
  });

  late TestCaller caller;
  setUp(() async {
    requests.clear();
    replies
      ..clear()
      // 拨打停在取中继地址这一步，通话一直在
      ..['/call/turn-credentials'] = null;
    for (final name in [
      AppConfig.settingsBox,
      AppConfig.keysBox,
      AppConfig.sessionsBox,
      AppConfig.userBox,
    ]) {
      await openMemoryBox(name);
    }
    await Hive.box(AppConfig.userBox)
        .putAll({'token': _jwt(), 'refresh_token': 'r1', 'user_id': 2, 'token_device_id': 'a' * 32, 'has_password': true});
    caller = await TestCaller.setUp();
    channel = _Channel();
    final ws = WebSocketService()
      ..resetForTest()
      ..channelFactory = (_) => channel;
    AuthService();
    ws.beforeConnect = null;
    await ws.connect();
    CallService().initialize();
    channel.sent.clear();
  });
  tearDown(() async {
    DesktopLayout.debugOverride = null;
    CallService().endForDeviceRemoval();
    // 登录服务还有后台请求没回来
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await Hive.close();
  });

  Future<void> receiveCall() async {
    final callId = newCallId();
    channel.incoming.add(jsonEncode({
      'type': 'call_offer',
      'from_user_id': 1,
      'to_user_id': 2,
      'ciphertext': await caller.offer(callId),
      'metadata': {'call_id': callId},
      'timestamp': 0,
    }));
    for (var i = 0; i < 100 && CallService().state != CallState.incoming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(CallService().state, CallState.incoming);
  }

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// 拨打中触发 [leave]，通话要在断开连接之前结束：断开后再发的信令 [_Sink] 记不到。
  Future<void> expectEndsCall(FutureOr<void> Function() leave) async {
    unawaited(CallService().makeCall(1));
    expect(CallService().state, CallState.outgoing);
    await leave();
    await until(() => (channel.sink as _Sink).closed);
    expect((channel.sink as _Sink).closed, isTrue);
    expect(CallService().state, CallState.idle);
    expect(channel.sent, ['call_hangup']);
  }

  Future<void> request() async {
    replies.putIfAbsent('/auth/profile', () => {'code': 2201, 'msg': '已失效'});
    replies.putIfAbsent(
        '/auth/refresh-token', () => {'code': 2201, 'msg': '已失效'});
    try {
      await ApiService().get('/auth/profile');
    } catch (_) {}
  }

  // 改密码后，其他设备的 token 全部作废，得知的途径就是这两条
  test('token 失效（请求得知）：断开之前结束通话', () async {
    await expectEndsCall(request);
    expect(AuthSession.token, isEmpty);
  });

  test('token 失效（WebSocket 被拒后核对得知）：断开之前结束通话', () async {
    replies['/auth/profile'] =
        replies['/auth/refresh-token'] = {'code': 2201, 'msg': '已失效'};
    await expectEndsCall(
        () => WebSocketService().onUnauthorized!(AuthSession.token));
    expect(AuthSession.token, isEmpty);
  });

  test('token 失效时正在响铃：停止响铃，不替其他设备拒接', () async {
    await receiveCall();
    channel.sent.clear();
    await request();
    expect(CallService().state, CallState.idle);
    expect(channel.sent, isEmpty);
  });

  test('通话结束时的诊断在退出之后才发出：被拒也不影响刚登录的账号', () async {
    lateReply = Completer<void>();
    addTearDown(() => lateReply = null);
    unawaited(CallService().makeCall(1));
    await request();
    // 先让退出后的上报发出去，再登录
    await until(() => requests.contains('/call/diag 未登录'));
    await Hive.box(AppConfig.userBox)
        .putAll({'token': '${_jwt()}2', 'user_id': 3, 'token_device_id': 'a' * 32});
    lateReply!.complete();
    await until(() => requests.contains('/call/diag 未登录'));
    expect(requests, contains('/call/diag 未登录'));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(AuthSession.token, isNotEmpty);
  });

  for (final desktop in [false, true]) {
    test('${desktop ? "电脑" : "手机"}在线时被移除：断开之前结束通话', () async {
      DesktopLayout.debugOverride = desktop;
      await expectEndsCall(() => channel.incoming
          .add(jsonEncode({'type': 'device_removed', 'timestamp': 0})));
    });

    test('${desktop ? "电脑" : "手机"}离线时被移除、续期得知：断开之前结束通话', () async {
      DesktopLayout.debugOverride = desktop;
      replies['/auth/refresh-token'] = {'code': 2206, 'msg': '已被移除'};
      await expectEndsCall(request);
    });

    test('${desktop ? "电脑" : "手机"}主动登出、换账号：先结束通话，再发登出请求', () async {
      DesktopLayout.debugOverride = desktop;
      replies['/auth/logout'] = {'code': 200};
      await expectEndsCall(() => AuthService().logout(wipeKeys: true));
      expect(requests, contains('/auth/logout'));
    });
  }

  test('删除账号：断开之前结束通话', () async {
    replies['/auth/account'] = {'code': 200};
    await expectEndsCall(() => AuthService().deleteAccount());
  });

  test('删除账号失败：通话不受影响', () async {
    replies['/auth/account'] = {'code': 500, 'msg': 'x'};
    unawaited(CallService().makeCall(1));
    await expectLater(AuthService().deleteAccount(), throwsException);
    expect(CallService().state, CallState.outgoing);
  });

  test('服务器说这台待授权、回登录闸门：断开之前结束通话', () async {
    replies['/auth/profile'] = {'code': 2204, 'msg': '待授权'};
    await expectEndsCall(request);
  });

  testWidgets('身份不一致页点继续、回到询问页：断开之前结束通话', (tester) async {
    await tester.runAsync(() async {
      unawaited(CallService().makeCall(1));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    expect(CallService().state, CallState.outgoing);
    // 归档之后本机没有当前钥
    await tester.runAsync(() => Hive.box(AppConfig.keysBox)
        .delete('${prefixOf(2)}local_keypair'));
    IdentityKeyGate.debugResetQueue(); // 要在用例的假时钟里重置
    tester.view.physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(home: IdentityMismatchScreen())));
    await tester.tap(find.text(AppText(AppLanguageNotifier.currentLanguage())
        .t('identity_mismatch_continue')));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect((channel.sink as _Sink).closed, isTrue);
    expect(CallService().state, CallState.idle);
    expect(channel.sent, ['call_hangup']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });

  test('响铃中登出：只结束本机，不替手机拒接', () async {
    await receiveCall();
    channel.sent.clear();
    await AuthService().logout(notifyServer: false);
    expect(CallService().state, CallState.idle);
    expect(channel.sent, isEmpty);
  });

  test('拨打中登出：断开之前告诉对方', () async {
    unawaited(CallService().makeCall(1));
    expect(CallService().state, CallState.outgoing);
    await AuthService().logout(notifyServer: false);
    expect(CallService().state, CallState.idle);
    expect(channel.sent, ['call_hangup']);
  });
}
