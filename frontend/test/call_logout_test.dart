// 登出时有通话：先结束通话，再断开连接。走真实的单例，信令进假的 WebSocket 通道。
import 'dart:async';
import 'dart:convert';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'contact_key_test_helpers.dart';

class _Sink implements WebSocketSink {
  final List<String> sent;
  _Sink(this.sent);
  bool closed = false;
  @override
  void add(dynamic event) {
    if (!closed) sent.add((jsonDecode(event as String) as Map)['type'] as String);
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

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    for (final name in [
      AppConfig.settingsBox,
      AppConfig.keysBox,
      AppConfig.sessionsBox,
      AppConfig.userBox,
    ]) {
      await openMemoryBox(name);
    }
    await Hive.box(AppConfig.userBox).put('token', _jwt());
    await SignalProtocolService().initialize(userId: 2, deviceId: 'test');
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
  tearDown(Hive.close);

  Future<void> receiveCall() async {
    channel.incoming.add(jsonEncode({
      'type': 'call_offer',
      'from_user_id': 1,
      'to_user_id': 2,
      'ciphertext': jsonEncode({'sdp': 'x', 'type': 'offer'}),
      'metadata': {'call_id': 'c1'},
      'timestamp': 0,
    }));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(CallService().state, CallState.incoming);
  }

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
