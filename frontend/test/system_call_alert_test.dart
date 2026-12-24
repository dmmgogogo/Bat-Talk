// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 系统来电通道的封装：方法名、参数格式和 docs/background-call-ringing-plan.md 5.1 一致。
import 'package:bat_talk/services/system_call_alert.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('secure_chat/call_alert');
const id = '00112233445566778899aabbccddeeff';

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized()
      .defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Object? reply;
  late ChannelSystemCallAlert alert;

  setUp(() {
    calls = [];
    reply = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return reply;
    });
    alert = ChannelSystemCallAlert();
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<List<SystemCallEvent>> native(String method, Object? args) async {
    final got = <SystemCallEvent>[];
    final sub = alert.events.listen(got.add);
    await messenger.handlePlatformMessage(channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, args)), (_) {});
    await pumpEventQueue();
    await sub.cancel();
    return got;
  }

  test('发给原生的方法名和参数', () async {
    await alert.setReady(true, userId: 42);
    await alert.setReady(false);
    await alert.setFriendNames({7: '小明'});
    await alert.setNamePreview(false);
    await alert.show(id, 7, 123);
    for (final reason in SystemCallEndReason.values) {
      await alert.end(id, reason);
    }
    await alert.connected(id);
    await alert.startOutgoing(id, 8);
    await alert.setMuted(true);
    await alert.setBusy(false);
    await alert.ackPending(id);
    expect([
      for (final c in calls) (c.method, '${c.arguments}')
    ], [
      ('setReady', '{ready: true, userId: 42}'),
      ('setReady', '{ready: false, userId: null}'),
      ('setFriendNames', '{7: 小明}'),
      ('setNamePreview', 'false'),
      ('show', '{callId: $id, fromUserId: 7, expMs: 123}'),
      for (final r in [
        'answered_elsewhere',
        'remote_ended',
        'failed',
        'unanswered',
        'declined'
      ])
        ('end', '{callId: $id, reason: $r}'),
      ('connected', id),
      ('startOutgoing', '{callId: $id, toUserId: 8}'),
      ('setMuted', 'true'),
      ('setBusy', 'false'),
      ('ackPending', id),
    ]);
    final names = calls.firstWhere((c) => c.method == 'setFriendNames');
    expect((names.arguments as Map).keys.single, isA<String>());
    expect((calls.first.arguments as Map)['userId'], '42', reason: '用户号传字符串');
  });

  test('原生发来的事件；iOS 的大写通话号转成小写', () async {
    final incoming = (await native('onIncoming',
            {'callId': id.toUpperCase(), 'fromUserId': '7', 'expMs': 99}))
        .single as SystemCallIncoming;
    expect((incoming.callId, incoming.fromUserId, incoming.expMs), (id, 7, 99));
    final answer = (await native('onAnswer', {'callId': id, 'fromUserId': 7}))
        .single as SystemCallAnswer;
    expect((answer.callId, answer.fromUserId), (id, 7));
    for (final args in [id, {'callId': id}]) {
      final e = (await native('onDecline', args)).single as SystemCallDecline;
      expect(e.callId, id);
    }
    expect(
        ((await native('onAudioActive', true)).single as SystemCallAudioActive)
            .active,
        isTrue);
    expect(((await native('onSetMuted', true)).single as SystemCallSetMuted).muted,
        isTrue);
    for (final (args, token) in [('abc', 'abc'), ('', ''), (null, '')]) {
      expect(
          ((await native('onVoipToken', args)).single as SystemCallVoipToken)
              .token,
          token);
    }
  });

  test('不合规的事件丢掉', () async {
    for (final (method, args) in [
      ('onIncoming', {'callId': 'xyz', 'fromUserId': 7, 'expMs': 1}),
      ('onIncoming', {'callId': id, 'fromUserId': 0, 'expMs': 1}),
      ('onIncoming', {'callId': id, 'fromUserId': 7}),
      ('onAnswer', {'callId': id}),
      ('onAnswer', null),
      ('onDecline', null),
      ('onAudioActive', 'x'),
      ('unknown', {'callId': id}),
    ]) {
      expect(await native(method, args), isEmpty, reason: '$method $args');
    }
  });

  test('takePending：iOS 的列表格式，解析来电和操作，坏的一项不影响其他', () async {
    reply = {
      'incoming': [
        {'callId': id, 'fromUserId': 7, 'expMs': 5},
        {'callId': 'bad'},
        null,
      ],
      'actions': [
        {'type': 'answer', 'callId': id, 'fromUserId': 7},
        {'type': 'decline', 'callId': id, 'answered': true},
        {'type': 'other', 'callId': id},
      ],
    };
    final pending = await alert.takePending();
    expect(pending.incoming.single.expMs, 5);
    expect(pending.actions.map((e) => e.runtimeType),
        [SystemCallAnswer, SystemCallDecline]);
    expect((pending.actions.last as SystemCallDecline).answered, isTrue);
    reply = null;
    expect((await alert.takePending()).isEmpty, isTrue);
  });

  test('takePending：安卓的单通格式', () async {
    for (final (action, type) in [
      (null, null),
      ('answer', SystemCallAnswer),
      ('decline', SystemCallDecline),
    ]) {
      reply = {
        'callId': id,
        'fromUserId': 7,
        'expMs': 5,
        if (action != null) 'action': action,
      };
      final pending = await alert.takePending();
      expect(pending.incoming.single.fromUserId, 7);
      expect(pending.actions.map((e) => e.runtimeType), [if (type != null) type]);
    }
  });

  test('系统有没有在响、接没接受拨出：明确为假、出错、没实现都算没有', () async {
    for (final (answer, want) in [(true, true), (null, false), (false, false)]) {
      reply = answer;
      expect(await alert.show(id, 7, 1), want);
      expect(await alert.startOutgoing(id, 7), want);
    }
    messenger.setMockMethodCallHandler(
        channel, (_) async => throw PlatformException(code: 'x'));
    expect(await alert.show(id, 7, 1), isFalse);
    messenger.setMockMethodCallHandler(channel, null);
    expect(await alert.show(id, 7, 1), isFalse);
    expect(await alert.startOutgoing(id, 7), isFalse);
  });

  test('能力和 token', () async {
    reply = {'system': true};
    expect((await alert.capabilities()).system, isTrue);
    reply = {'system': false, 'reason': 'region'};
    expect((await alert.capabilities()).reason, 'region');
    reply = 'tok';
    expect(await alert.voipToken(), 'tok');
    reply = '';
    expect(await alert.voipToken(), '');
  });

  test('原生没有实现或出错：当作没有系统来电界面，不抛异常', () async {
    for (final handler in <Future<Object?>? Function(MethodCall)?>[
      null,
      (_) async => throw PlatformException(code: 'x'),
    ]) {
      messenger.setMockMethodCallHandler(channel, handler);
      expect((await alert.capabilities()).system, isFalse);
      expect((await alert.takePending()).isEmpty, isTrue);
      expect(await alert.voipToken(), isNull, reason: '没问到，不是没有');
      await alert.setReady(false);
      await alert.end(id, SystemCallEndReason.failed);
    }
  });
}
