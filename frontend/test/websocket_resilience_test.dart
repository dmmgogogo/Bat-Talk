// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/services/websocket_service.dart';

/// 假 WebSocketSink：吞掉一切写入，只记录 close 调用。
class _FakeSink implements WebSocketSink {
  final FakeWebSocketChannel channel;
  _FakeSink(this.channel);

  @override
  void add(dynamic event) => channel.sent.add(event);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future addStream(Stream stream) async {}

  @override
  Future close([int? closeCode, String? closeReason]) async {
    channel.sinkClosed = true;
  }

  @override
  Future get done => Future.value();
}

/// 可控 WebSocketChannel 假实现：
/// - ready 成功或失败（readyError）
/// - 可主动 emit 数据 / emitDone 模拟断线
/// - 记录 sink 是否被 close（半开检测/握手失败会拆除 channel）
class FakeWebSocketChannel extends StreamChannelMixin
    implements WebSocketChannel {
  final _incoming = StreamController<dynamic>();
  final Completer<void> _ready = Completer<void>();
  late final WebSocketSink _sink = _FakeSink(this);
  bool sinkClosed = false;
  final sent = <dynamic>[];

  /// [readyError]!=null：握手立即失败，且忠实还原生产语义——同时 emit stream done。
  /// [manualReady]=true：ready 不自动完成，由测试 completeReady()/failReady() 控制时机。
  FakeWebSocketChannel({Object? readyError, bool manualReady = false}) {
    if (manualReady) {
      return; // 由测试手动驱动
    }
    if (readyError != null) {
      _ready.completeError(readyError);
      // 生产中拨号失败会同时让 ready 失败并关闭 stream（onDone）：还原双信号，
      // 用于验证握手失败不会被 ready-catch 与 _onDone 双路径重复计数。
      _incoming.close();
    } else {
      _ready.complete();
    }
  }

  void completeReady() {
    if (!_ready.isCompleted) _ready.complete();
  }

  void failReady([Object error = 'fail']) {
    if (!_ready.isCompleted) _ready.completeError(error);
    if (!_incoming.isClosed) _incoming.close();
  }

  void emit(String data) {
    if (!_incoming.isClosed) _incoming.add(data);
  }

  void emitDone() {
    if (!_incoming.isClosed) _incoming.close();
  }

  @override
  Stream get stream => _incoming.stream;

  @override
  WebSocketSink get sink => _sink;

  @override
  Future<void> get ready => _ready.future;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;
}

/// 手工拼一个无签名校验的 JWT（header.payload.signature），payload 带远期 exp，
/// 让 WebSocketService 的续期检查判定"未过期"，从而不触发任何网络请求。
String _fakeJwt() {
  String seg(Map<String, dynamic> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final header = seg({'alg': 'none', 'typ': 'JWT'});
  final farFuture = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600 * 24 * 365;
  final payload = seg({'exp': farFuture, 'user_id': 1});
  return '$header.$payload.sig';
}

void main() {
  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_ws_test');
    Hive.init(dir.path);
    final box = await Hive.openBox(AppConfig.userBox);
    await box.put('token', _fakeJwt());
  });

  setUp(() {
    WebSocketService().resetForTest();
  });

  tearDown(() {
    final ws = WebSocketService();
    ws.disconnect();
    ws.resetForTest();
  });

  for (final desktop in [false, true]) {
    test('${desktop ? '桌面' : '手机'}带 call=1，照常收发通话信令', () async {
      DesktopLayout.debugOverride = desktop;
      addTearDown(() => DesktopLayout.debugOverride = null);
      final ws = WebSocketService();
      final ch = FakeWebSocketChannel();
      late Uri uri;
      ws.channelFactory = (u) {
        uri = u;
        return ch;
      };
      final received = <String>[];
      final sub = ws.messageStream.listen((m) => received.add(m.type));
      addTearDown(sub.cancel);
      await ws.connect();
      expect(uri.queryParameters['call'], '1');

      const signals = [
        WsMessageType.callOffer,
        WsMessageType.callAnswer,
        WsMessageType.callIce,
        WsMessageType.callSas,
        WsMessageType.callHangup,
        WsMessageType.callRinging,
        WsMessageType.callBusy,
        WsMessageType.callReject,
        WsMessageType.callHandledElsewhere,
      ];
      for (final type in [...signals, WsMessageType.selfSync]) {
        ch.emit(jsonEncode({'type': type, 'from_user_id': 2}));
      }
      await Future<void>.delayed(Duration.zero);
      expect(received, [...signals, WsMessageType.selfSync]);

      ws.sendCallSignal(type: WsMessageType.callBusy, toUserId: 2);
      expect(ch.sent, hasLength(1));
    });
  }

  test('T1: 握手(ready)失败时 isConnected 必须为 false，并调度重连', () async {
    final ws = WebSocketService();
    final channels = <FakeWebSocketChannel>[];
    ws.channelFactory = (uri) {
      final ch = FakeWebSocketChannel(readyError: 'dial failed');
      channels.add(ch);
      return ch;
    };

    await ws.connect();

    expect(ws.isConnected, isFalse, reason: '握手失败时绝不能置为已连接');
    expect(channels, isNotEmpty, reason: '应至少创建一个 channel');
    expect(ws.reconnectAttempts, greaterThan(0), reason: '握手失败应调度重连');

    ws.disconnect(); // 取消真实重连定时器
  });

  test('握手返回 401、403 时交出被拒的 token，其他失败不交', () async {
    final ws = WebSocketService();
    final rejected = <String>[];
    ws.onUnauthorized = rejected.add;
    addTearDown(() => ws.onUnauthorized = null);
    for (final error in <Object>[
      'dial failed',
      const WebSocketException('x'),
      const WebSocketException('x', 503),
    ]) {
      ws.channelFactory = (_) => FakeWebSocketChannel(readyError: error);
      await ws.connect();
      expect(rejected, isEmpty, reason: '$error');
    }

    for (final status in [401, 403]) {
      rejected.clear();
      ws.channelFactory = (_) =>
          FakeWebSocketChannel(readyError: WebSocketException('x', status));
      await ws.connect();
      expect(rejected, [Hive.box(AppConfig.userBox).get('token')]);
      expect(ws.isConnected, isFalse);
    }
  });

  test('T2: ready 持续失败时无限重连、退避封顶 60s、超过 12 次不停止', () {
    FakeAsync().run((async) {
      final ws = WebSocketService();
      final channels = <FakeWebSocketChannel>[];
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel(readyError: 'dial failed');
        channels.add(ch);
        return ch;
      };

      ws.connect();
      async.elapse(const Duration(minutes: 15));

      final countA = channels.length;
      expect(countA, greaterThan(12),
          reason: '不应在 10 次后停止（旧硬上限 _maxReconnectAttempts）');
      expect(ws.lastReconnectDelay, const Duration(seconds: 60),
          reason: '指数退避应封顶 60s');

      async.elapse(const Duration(minutes: 5));
      expect(channels.length, greaterThan(countA),
          reason: '应继续无限重连，不封顶次数');

      ws.disconnect();
    });
  });

  test('T3: 连接后从不回 pong，应触发半开检测并主动重连', () {
    FakeAsync().run((async) {
      final base = DateTime(2020, 1, 1);
      final ws = WebSocketService();
      ws.nowProvider = () => base.add(async.elapsed);
      ws.pingInterval = const Duration(seconds: 30);
      final channels = <FakeWebSocketChannel>[];
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel(); // ready 成功
        channels.add(ch);
        return ch;
      };

      ws.connect();
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue, reason: '握手成功应已连接');
      expect(channels.length, 1);

      // 从不回 pong。ping 在 30/60/90s 触发；阈值 = 2*30+5 = 65s。
      async.elapse(const Duration(seconds: 95));

      expect(channels.first.sinkClosed, isTrue,
          reason: '半开连接应拆除第一个 channel');
      expect(channels.length, greaterThanOrEqualTo(2),
          reason: '半开检测后应发起重连');

      ws.disconnect();
    });
  });

  test('回到前台：以为连着、其实已断，2 秒内没有心跳回应就马上重连', () {
    fakeAsync((async) {
      final channels = <FakeWebSocketChannel>[];
      final ws = WebSocketService();
      ws.channelFactory = (_) {
        final c = FakeWebSocketChannel();
        channels.add(c);
        return c;
      };
      ws.connect();
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue);

      ws.ensureAlive();
      async.flushMicrotasks();
      expect(channels.single.sent.last, contains('ping'));
      async.elapse(const Duration(milliseconds: 1900));
      expect(channels, hasLength(1));
      async.elapse(const Duration(milliseconds: 200));
      expect(channels, hasLength(2), reason: '不等 30 秒一次的定时心跳');
      expect(channels.first.sinkClosed, isTrue);
      expect(ws.isConnected, isTrue);
      ws.disconnect();
    });
  });

  test('回到前台：有心跳回应就不重连，没连着就立刻连', () {
    fakeAsync((async) {
      final channels = <FakeWebSocketChannel>[];
      final ws = WebSocketService();
      ws.channelFactory = (_) {
        final c = FakeWebSocketChannel();
        channels.add(c);
        return c;
      };
      ws.ensureAlive();
      async.flushMicrotasks();
      expect(channels, hasLength(1));
      var done = false;
      ws.ensureAlive().then((_) => done = true);
      async.flushMicrotasks();
      channels.single.emit('{"type":"pong","timestamp":1}');
      async.flushMicrotasks();
      expect(done, isTrue, reason: '有回应就不用等满 2 秒');
      async.elapse(const Duration(seconds: 5));
      expect(channels, hasLength(1));
      ws.disconnect();
    });
  });

  test('发出去之前确认连接：换网络后旧连接已断，重连上了才算好；一直连不上返回 false', () {
    fakeAsync((async) {
      final channels = <FakeWebSocketChannel>[];
      final ws = WebSocketService();
      ws.channelFactory = (_) {
        final c = FakeWebSocketChannel();
        channels.add(c);
        return c;
      };
      ws.connect();
      async.flushMicrotasks();

      bool? ready;
      ws.waitUntilReady().then((v) => ready = v);
      async.elapse(const Duration(milliseconds: 1900));
      expect(ready, isNull, reason: '旧连接没有回应，不能当成是通的');
      async.elapse(const Duration(milliseconds: 200));
      expect(channels, hasLength(2));
      expect(ready, isTrue);

      // 连接正常时有回应就马上返回，不多等
      ready = null;
      ws.waitUntilReady().then((v) => ready = v);
      async.flushMicrotasks();
      channels.last.emit('{"type":"pong","timestamp":1}');
      async.flushMicrotasks();
      expect(ready, isTrue);

      // 完全没有网
      ready = null;
      ws.channelFactory = (_) => throw const SocketException('没有网络');
      ws.waitUntilReady().then((v) => ready = v);
      async.elapse(const Duration(seconds: 9));
      expect(ready, isNull);
      async.elapse(const Duration(seconds: 2));
      expect(ready, isFalse);
      ws.disconnect();
    });
  });

  test('握手卡住 8 秒就放弃重来；期间已换了账号时，不碰新的连接', () {
    fakeAsync((async) {
      final channels = <FakeWebSocketChannel>[];
      final ws = WebSocketService();
      ws.channelFactory = (_) {
        final c = FakeWebSocketChannel(manualReady: channels.isEmpty);
        channels.add(c);
        return c;
      };
      ws.connect();
      async.elapse(const Duration(seconds: 7));
      expect(channels, hasLength(1));
      async.elapse(const Duration(seconds: 3));
      expect(channels, hasLength(2));
      expect(channels.first.sinkClosed, isTrue);
      expect(ws.isConnected, isTrue);
      ws.disconnect();

      channels.clear();
      ws.connect();
      async.elapse(const Duration(seconds: 2));
      ws.disconnect();
      ws.connect();
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue);
      async.elapse(const Duration(seconds: 9));
      expect(channels, hasLength(2));
      expect(channels.last.sinkClosed, isFalse);
      expect(ws.isConnected, isTrue);
      ws.disconnect();
    });
  });

  test('T3b: 持续收到 pong 时不应误判半开', () {
    FakeAsync().run((async) {
      final base = DateTime(2020, 1, 1);
      final ws = WebSocketService();
      ws.nowProvider = () => base.add(async.elapsed);
      ws.pingInterval = const Duration(seconds: 30);
      final channels = <FakeWebSocketChannel>[];
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel();
        channels.add(ch);
        return ch;
      };

      ws.connect();
      async.flushMicrotasks();

      // 每 10s 回一次 pong，保持连接鲜活
      final pongTimer = Timer.periodic(const Duration(seconds: 10), (_) {
        if (channels.isNotEmpty) {
          channels.last.emit(jsonEncode({
            'type': 'pong',
            'timestamp': base.add(async.elapsed).millisecondsSinceEpoch ~/ 1000,
          }));
        }
      });

      async.elapse(const Duration(seconds: 120));
      pongTimer.cancel();

      expect(channels.length, 1, reason: '正常回 pong 不应重连');
      expect(ws.isConnected, isTrue);

      ws.disconnect();
    });
  });

  test('T4: 断线重连成功触发 onReconnected；首次连接不触发', () {
    FakeAsync().run((async) {
      final base = DateTime(2020, 1, 1);
      final ws = WebSocketService();
      ws.nowProvider = () => base.add(async.elapsed);
      final channels = <FakeWebSocketChannel>[];
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel();
        channels.add(ch);
        return ch;
      };

      var reconnected = 0;
      final sub = ws.onReconnected.listen((_) => reconnected++);

      ws.connect();
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue);
      expect(reconnected, 0, reason: '首次连接不应触发 onReconnected');

      // 模拟断线：stream done → _onDone → 调度重连
      channels.first.emitDone();
      async.flushMicrotasks();
      expect(ws.isConnected, isFalse, reason: '断线后应置为未连接');

      // 1s 后重连成功
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue, reason: '重连应成功');
      expect(reconnected, 1, reason: '断线后重连成功应触发恰好一次 onReconnected');

      sub.cancel();
      ws.disconnect();
    });
  });

  test('T4b: onConnected 首次连上和断线重连都触发，握手失败不触发', () {
    FakeAsync().run((async) {
      final base = DateTime(2020, 1, 1);
      final ws = WebSocketService();
      ws.nowProvider = () => base.add(async.elapsed);
      final channels = <FakeWebSocketChannel>[];
      Object? readyError = 'dial failed'; // 第一次拨号失败
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel(readyError: readyError);
        channels.add(ch);
        return ch;
      };

      var connected = 0;
      final sub = ws.onConnected.listen((_) => connected++);

      ws.connect();
      async.flushMicrotasks();
      expect(connected, 0, reason: '握手失败不应触发 onConnected');

      readyError = null;
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue);
      expect(connected, 1,
          reason: '首次连上也要触发：好友在线状态要在连上之后按快照对齐');

      channels.last.emitDone();
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 2));
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue);
      expect(connected, 2, reason: '断线重连成功也要触发');

      sub.cancel();
      ws.disconnect();
    });
  });

  test('Important#1: 握手进行中 disconnect()，ready 完成后保持断开且不重连；之后可正常重连', () {
    FakeAsync().run((async) {
      final ws = WebSocketService();
      final channels = <FakeWebSocketChannel>[];
      var manual = true; // 第一个 channel 的 ready 由测试手动控制
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel(manualReady: manual);
        channels.add(ch);
        return ch;
      };

      ws.connect();
      async.flushMicrotasks();
      // 首个 channel 已创建并挂起在 await ready
      expect(channels.length, 1);
      expect(ws.isConnected, isFalse);

      // 握手进行中登出（真实路径：401 自动登出 / 手动登出）
      ws.disconnect();

      // 之后握手才姗姗来迟地"成功"
      channels.first.completeReady();
      async.flushMicrotasks();

      expect(ws.isConnected, isFalse,
          reason: 'disconnect 期间完成的握手不得置为已连接');
      expect(ws.reconnectAttempts, 0,
          reason: 'disconnect 后不得因作废的连接调度重连');

      // 全新 connect()（登出→立即重登录）应能正常连上，不被脏状态卡住
      manual = false;
      ws.connect();
      async.flushMicrotasks();
      expect(ws.isConnected, isTrue,
          reason: '登出后重新 connect 应能正常连上');
      expect(channels.length, 2);

      ws.disconnect();
    });
  });

  test('Minor#2: 握手失败(ready 失败 + stream done 双信号)只调度一次重连', () {
    FakeAsync().run((async) {
      final ws = WebSocketService();
      final channels = <FakeWebSocketChannel>[];
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel(readyError: 'dial failed');
        channels.add(ch);
        return ch;
      };

      ws.connect();
      async.flushMicrotasks();

      expect(ws.isConnected, isFalse);
      expect(ws.reconnectAttempts, 1,
          reason: 'ready-catch 与 _onDone 不得叠加，一次握手失败应只 +1');

      ws.disconnect();
    });
  });

  test('disconnect 后不再重连', () {
    FakeAsync().run((async) {
      final ws = WebSocketService();
      final channels = <FakeWebSocketChannel>[];
      ws.channelFactory = (uri) {
        final ch = FakeWebSocketChannel(readyError: 'fail');
        channels.add(ch);
        return ch;
      };

      ws.connect();
      async.elapse(const Duration(seconds: 5)); // 触发若干次失败重连
      final before = channels.length;
      expect(before, greaterThan(1), reason: '前置：应已发生多次重连');

      ws.disconnect();
      async.elapse(const Duration(minutes: 2));

      expect(channels.length, before, reason: 'disconnect 后不应再发起任何连接');
    });
  });

  group('推送去重', () {
    late List<FakeWebSocketChannel> channels;
    late List<String> home, chat;

    setUp(() async {
      final ws = WebSocketService();
      channels = [];
      ws.channelFactory = (_) {
        channels.add(FakeWebSocketChannel());
        return channels.last;
      };
      home = [];
      chat = [];
      for (final log in [home, chat]) {
        final sub = ws.messageStream.listen((m) => log.add('${m.ciphertext}'));
        addTearDown(sub.cancel);
      }
      await ws.connect();
    });

    Future<void> push(String text, {String? key = 'k', int from = 1,
        Object? group, String? type}) async {
      channels.last.emit(jsonEncode({
        'type': type ??
            (group == null ? WsMessageType.message : WsMessageType.groupMessage),
        'from_user_id': from,
        'ciphertext': text,
        if (key != null) 'message_key': key,
        if (group != null) 'metadata': {'group_id': group},
      }));
      await Future<void>.delayed(Duration.zero);
    }

    test('首页和聊天页各收到一次，沿用 message_key 的重放都收不到', () async {
      await push('a');
      await push('b', key: 'k2');
      await push('a');
      expect(home, ['a', 'b']);
      expect(chat, ['a', 'b']);
    });

    test('发送者、群、私聊各算各的；没有 key 的和其他类型不去重', () async {
      await push('1');
      await push('2', from: 2);
      await push('3', group: 7);
      await push('4', group: 8);
      await push('重放', group: '7');
      await push('5', key: '');
      await push('6', key: '');
      await push('7', key: null);
      await push('8', key: null);
      await push('9', type: WsMessageType.read);
      await push('10', type: WsMessageType.read);
      expect(home, [for (var i = 1; i <= 10; i++) '$i']);
    });

    test('有上限，淘汰最旧的', () async {
      for (var i = 0; i <= WebSocketService.maxSeenPushes; i++) {
        await push('$i', key: 'k$i');
      }
      home.clear();
      await push('new', key: 'k${WebSocketService.maxSeenPushes}');
      expect(home, isEmpty);
      await push('old', key: 'k0');
      expect(home, ['old']);
    });

    test('断开（切换账号）再连、断线重连后都清空', () async {
      final ws = WebSocketService();
      await push('a');
      ws.disconnect();
      await ws.connect();
      await push('b');
      channels.last.emitDone();
      await Future<void>.delayed(Duration.zero);
      expect(ws.isConnected, isFalse);
      await ws.connect();
      await push('c');
      expect(home, ['a', 'b', 'c']);
    });
  });
}
