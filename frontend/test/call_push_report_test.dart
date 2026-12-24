// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 来电推送能力的上报与清空（docs/background-call-ringing-plan.md 4.2）：
// 走真实的 AuthService / DeviceService / CallWake，连到本机的假后端。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/auth_service.dart';
import 'package:bat_talk/services/call_wake.dart';
import 'package:bat_talk/services/device_identity.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:flutter/foundation.dart';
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
  return '${seg({'alg': 'none', 'typ': 'JWT'})}.${seg({'exp': exp})}.$label';
}

const alertChannel = MethodChannel('secure_chat/call_alert');
const pushChannel = MethodChannel('secure_chat/push');
const deviceId = '0123456789abcdef0123456789abcdef';

/// 真实 PushKit token 是 64 位十六进制。
String voip(String seed) => seed * 16;

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;
  final signal = SignalProtocolService();
  final auth = AuthService();
  final ws = WebSocketService();

  late HttpServer backend;
  late Box user;
  final requests = <({String path, Map body})>[];
  final native = <String>[], asked = <String>[];
  late String? pushToken;
  late String? voipToken;
  late int permission;
  late bool granted;

  /// 注册请求的回答：true 成功，false 断开。
  late FutureOr<bool> Function() register;

  List<Map> registered() =>
      [for (final r in requests) if (r.path == '/devices/register') r.body];
  (Object?, Object?) lastCall() =>
      (registered().last['voip_token'], registered().last['call_push']);

  Future<void> until(bool Function() done, String what) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue, reason: '没有等到：$what');
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 200));

  Object? readyUser;
  final showNames = <Object?>[];
  bool? preview;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('call_push')).path);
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
    messenger.setMockMethodCallHandler(
        pushChannel,
        (call) async => switch (call.method) {
              'getPushToken' => pushToken,
              'getPushProvider' => 'apns',
              'requestPushPermission' => granted,
              _ => null,
            });
    messenger.setMockMethodCallHandler(alertChannel, (call) async {
      if (call.method == 'voipToken') return voipToken;
      if (call.method == 'capabilities') return {'system': true};
      if (call.method == 'setReady') {
        final args = call.arguments as Map;
        native.add('setReady ${args['ready']}');
        readyUser = args['userId'];
      }
      if (call.method == 'setFriendNames') {
        native.add('${call.method} ${call.arguments}');
      }
      if (call.method == 'setNamePreview') showNames.add(call.arguments);
      return null;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async {
      asked.add(call.method);
      return permission;
    });
    backend = await HttpServer.bind('127.0.0.1', 0);
    HttpOverrides.global = _LocalOnly(backend.port);
    backend.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final path = req.uri.path.replaceFirst('/api/v1', '');
      requests.add((path: path, body: text.isEmpty ? {} : jsonDecode(text)));
      if (path == '/devices/register' && !await register()) {
        (await req.response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'code': 200,
        'data': switch (path) {
          '/auth/device-session' => {
              'token': _jwt('new'),
              'refresh_token': 'new-refresh',
              'device_id': deviceId,
              'auth_state': 'full',
            },
          '/keys/status' => {
              'identity_key_fingerprint': signal.localIdentityFingerprint(),
              'remaining_prekeys': 80,
            },
          '/auth/profile' => {
              'has_password': true,
              if (preview != null) 'notification_preview': preview,
            },
          _ => {'device_id': 'x', 'has_password': true},
        },
      }));
      await req.response.close();
    });
  });
  tearDownAll(() async {
    HttpOverrides.global = null;
    await backend.close(force: true);
  });

  Future<void> login({int userId = 42, String id = deviceId}) async {
    await signal.initialize(
        userId: userId, deviceId: AppConfig.defaultDeviceId);
    if (!signal.hasIdentityKey()) {
      await signal.generateIdentityKey(
          userId: userId, expectedFingerprint: '', reset: false);
      await signal.confirmIdentityKeyOnServer(
          userId: userId, localFingerprint: signal.localIdentityFingerprint()!);
    }
    await AuthSession.save(
      token: _jwt('t$userId'),
      refreshToken: 'refresh',
      deviceId: id,
      authState: AuthSession.stateFull,
      extra: {'user_id': userId, 'has_password': true},
    );
  }

  test('通知预览的设置随资料告诉系统来电界面，没有这一项算开着', () async {
    await login();
    showNames.clear();
    for (final (value, want) in [(false, false), (true, true), (null, true)]) {
      preview = value;
      await AuthService().refreshHasPassword();
      expect(showNames.last, want);
    }
    expect(showNames, hasLength(3));
  });

  setUp(() async {
    register = () => true;
    pushToken = 'push-1';
    voipToken = voip('aa11');
    granted = true;
    permission = 1;
    ws.resetForTest();
    ws.channelFactory = (_) => _FakeChannel();
    auth.debugResetDeviceSession();
    auth.passwordSetupPending = false;
    DeviceIdentity.debugDeviceType = 'ios';
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await Hive.box(AppConfig.settingsBox)
        .put(DeviceIdentity.installIdKey, deviceId);
    await Hive.box(AppConfig.keysBox).clear();
    await user.clear();
    await login();
    await settle();
    requests.clear();
    native.clear();
  });
  tearDown(() async {
    register = () => true;
    await auth.logout(notifyServer: false);
    ws.disconnect();
    CallWake().debugReset();
    await settle();
    DeviceIdentity.debugDeviceType = null;
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> enter() async {
    await auth.startPostLoginNetworkServices();
    await settle();
  }

  Future<void> tokenEvent() async {
    await messenger.handlePlatformMessage(
        alertChannel.name,
        alertChannel.codec
            .encodeMethodCall(MethodCall('onVoipToken', voipToken)),
        (_) {});
    await settle();
  }

  test('iPhone：和推送 token 一起报，只报一次', () async {
    await enter();
    expect(registered(), hasLength(1));
    expect(registered().single['push_token'], 'push-1');
    expect(lastCall(), (voip('aa11'), 1));
    expect(native.last, 'setReady true');
  });

  test('iPhone 没给通知权限、没有推送 token：照样报 voip_token', () async {
    pushToken = null;
    granted = false;
    await enter();
    expect(registered(), hasLength(1));
    expect(registered().single.containsKey('push_token'), isFalse);
    expect(lastCall(), (voip('aa11'), 1));
    expect(native.last, 'setReady true');
  });

  test('安卓：没有 voip_token；系统里关了通知就清空，原生不再响', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    DeviceIdentity.debugDeviceType = 'android';
    await enter();
    expect(registered().last.containsKey('voip_token'), isFalse);
    expect(lastCall(), (null, 1));
    granted = false;
    await enter();
    expect(lastCall(), (null, 0));
    expect(native.last, 'setReady false');
    expect(readyUser, isNull);
    granted = true;
    await enter();
    expect(lastCall(), (null, 1));
    expect(native.last, 'setReady true');
  });

  test('安卓：在系统设置里关掉、打开通知，回到前台就知道，不弹窗', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    DeviceIdentity.debugDeviceType = 'android';
    await enter();
    requests.clear();
    asked.clear();
    await auth.recheckNotificationPermission();
    expect(registered(), isEmpty, reason: '没变就不报');
    for (final (status, ready) in [(0, false), (1, true)]) {
      permission = status;
      await auth.recheckNotificationPermission();
      await settle();
      expect(lastCall(), (null, ready ? 1 : 0));
      expect(native.last, 'setReady $ready');
    }
    expect(registered(), hasLength(2));
    expect(asked.toSet(), {'checkPermissionStatus'});
  });

  test('安卓冷启动：通知已经关着，不等注册设备就告诉原生', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    permission = 0;
    await CallWake().ensureStarted();
    expect(native, ['setReady false']);
    permission = 1;
    await auth.recheckNotificationPermission();
  });

  test('没问到 voip_token：不清空服务器上的，过一会儿再问', () async {
    await enter();
    requests.clear();
    voipToken = null;
    signal.identityMismatchNotifier.notifyListeners();
    await settle();
    expect(registered(), isEmpty);
    await enter();
    expect(registered().last['voip_token'], isNot(''));
    requests.clear();
    voipToken = voip('bb22');
    await Future<void>.delayed(const Duration(milliseconds: 10500));
    expect(lastCall(), (voip('bb22'), 1));
  });

  test('voip_token 晚到、刷新、失效：各补报一次；没变不报；格式不对当作没有', () async {
    voipToken = '';
    await enter();
    expect(lastCall(), ('', 1));
    for (final (token, sent) in [(voip('bb22'), voip('bb22')), (voip('cc33'), voip('cc33')), ('', '')]) {
      requests.clear();
      voipToken = token;
      await tokenEvent();
      expect(registered(), hasLength(1), reason: token);
      expect(lastCall(), (sent, 1));
    }
    requests.clear();
    await tokenEvent();
    // 服务器只收 64 位以上的十六进制
    for (voipToken in ['not hex!', 'ab' * 31]) {
      await tokenEvent();
    }
    expect(registered(), isEmpty);
  });

  test('上报途中 token 又换了：最后报的是新的', () async {
    final hold = Completer<bool>();
    register = () => hold.future;
    unawaited(auth.startPostLoginNetworkServices());
    await until(() => registered().isNotEmpty, '第一次上报');
    expect(ws.isConnected, isTrue, reason: '上报不挡住连接');
    voipToken = voip('dd44');
    await tokenEvent();
    expect(registered(), hasLength(1));
    register = () => true;
    hold.complete(true);
    await until(() => registered().length == 2, '补报');
    expect(lastCall(), (voip('dd44'), 1));
  });

  test('上报失败：登录不受影响，连接恢复后再报', () async {
    register = () => false;
    await enter();
    expect(ws.isConnected, isTrue);
    expect(CallWake().started, isTrue);
    register = () => true;
    ws.disconnect();
    requests.clear();
    await ws.connect();
    await until(() => registered().isNotEmpty, '重报');
    await settle();
    expect(registered(), hasLength(1));
    expect(lastCall(), (voip('aa11'), 1));
  });

  test('上报失败：不断线也会自己重试', () async {
    register = () => false;
    await enter();
    final failed = registered().length;
    register = () => true;
    await Future<void>.delayed(const Duration(milliseconds: 10500));
    expect(registered().length, greaterThan(failed));
    expect(lastCall(), (voip('aa11'), 1));
  });

  test('身份钥变成只读：立刻不响，并清空服务器上的', () async {
    await enter();
    requests.clear();
    await signal.markIdentityMismatch(
        userId: 42, localFingerprint: signal.localIdentityFingerprint()!);
    await settle();
    expect(native.last, 'setReady false');
    expect(registered(), hasLength(1));
    expect(lastCall(), ('', 0));
    expect(registered().single.containsKey('push_token'), isFalse);
  });

  test('要先设密码：清空；设好后重新报', () async {
    await enter();
    requests.clear();
    auth.passwordSetupPending = true;
    await tokenEvent();
    expect(lastCall(), ('', 0));
    expect(native.last, 'setReady false');
    auth.passwordSetupPending = false;
    await enter();
    expect(lastCall(), (voip('aa11'), 1));
    expect(native.last, 'setReady true');
  });

  test('停在询问页、从没报过：不注册设备', () async {
    await Hive.box(AppConfig.keysBox).clear();
    await tokenEvent();
    expect(registered(), isEmpty);
    expect(native.last, 'setReady false');
  });

  test('换到真正的设备号之后重新带上', () async {
    await login(id: AppConfig.defaultDeviceId);
    auth.debugResetDeviceSession();
    await enter();
    await until(
        () => registered().any((b) =>
            b['device_id'] == deviceId &&
            b['voip_token'] == voip('aa11') &&
            b['call_push'] == 1),
        '新设备号的注册带上能力');
  });

  test('登出：不等网络就停响、清好友名，途中来的 token 不再上报；换账号重新报', () async {
    await enter();
    await CallWake().ensureStarted();
    requests.clear();
    native.clear();
    final out = auth.logout();
    await pumpEventQueue(times: 1);
    expect(native, ['setReady false', 'setFriendNames {}']);
    voipToken = voip('ee55');
    // 这时来了电话，token 还在，也不能又启动
    expect(await CallWake().ensureStarted(), isFalse);
    await tokenEvent();
    await out;
    expect(registered(), isEmpty);
    expect(native, isNot(contains('setReady true')));

    expect(readyUser, isNull);
    await login(userId: 43);
    await enter();
    expect(readyUser, '43', reason: '原生靠它不理发给上一个账号的来电');
    expect(registered(), hasLength(1));
    expect(lastCall(), (voip('ee55'), 1));
  });

  test('登录失效、没有经过登出：同样停响、清好友名', () async {
    await enter();
    native.clear();
    await AuthSession.clear();
    await settle();
    expect(native, containsAll(['setReady false', 'setFriendNames {}']));
    expect(native, isNot(contains('setReady true')));
    expect(CallWake().started, isFalse);
  });
}
