// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 好友在线状态：以服务端快照（is_online）为底，WS 上下线事件在内存里覆盖。
// 断线、重连、冷启动都靠「连上之后再拉一份快照」对齐，这里钉住合并规则和几条时序。
import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/utils/last_seen.dart';

const _alice = 11;
const _bob = 12;

Friend _friend(int id, {bool? online, DateTime? lastSeenAt}) => Friend(
      userId: id,
      username: 'u$id',
      status: FriendStatus.accepted,
      isInitiator: false,
      createdAt: DateTime(2026, 10, 1),
      lastSeenAt: lastSeenAt,
      isOnline: online,
    );

Friend _byId(List<Friend> list, int id) =>
    list.firstWhere((f) => f.userId == id);

/// 只替掉网络：每次拉列表都挂起，由测试决定什么时候、以什么结果返回
class _FakeFriendService extends FriendService {
  final List<Completer<List<Friend>>> pending = [];

  @override
  Future<List<Friend>> getFriendList() {
    final c = Completer<List<Friend>>();
    pending.add(c);
    return c.future;
  }
}

void main() {
  group('合并规则', () {
    test('没有事件时快照的 is_online 原样生效', () {
      final m = FriendPresenceMerger();
      final list = m.applySnapshot(m.beginSnapshot(), [
        _friend(_alice, online: true),
        _friend(_bob, online: false),
      ])!;
      expect(_byId(list, _alice).isOnline, isTrue);
      expect(_byId(list, _bob).isOnline, isFalse);
    });

    test('快照没有 is_online（老后端）时保持 null，交给界面按 last_seen_at 推算', () {
      final m = FriendPresenceMerger();
      final list = m.applySnapshot(m.beginSnapshot(), [_friend(_alice)])!;
      expect(_byId(list, _alice).isOnline, isNull);
    });

    test('下线事件覆盖快照，最后在线时间取事件时间', () {
      final m = FriendPresenceMerger();
      m.applySnapshot(m.beginSnapshot(), [
        _friend(_alice, online: true, lastSeenAt: DateTime(2026, 10, 20, 9)),
      ]);
      final ts = DateTime(2026, 10, 20, 12, 30).millisecondsSinceEpoch;
      expect(m.applyEvent(_alice, online: false, timestampMs: ts), isTrue);

      final alice = _byId(m.merged(), _alice);
      expect(alice.isOnline, isFalse);
      expect(alice.lastSeenAt, DateTime.fromMillisecondsSinceEpoch(ts),
          reason: '连了很久的人一下线，不能显示成「几十分钟前在线」');
    });

    test('下线事件没带时间戳时，保留快照里的最后在线时间', () {
      final m = FriendPresenceMerger();
      final seen = DateTime(2026, 10, 20, 9);
      m.applySnapshot(m.beginSnapshot(), [
        _friend(_alice, online: true, lastSeenAt: seen),
      ]);
      m.applyEvent(_alice, online: false, timestampMs: 0);
      final alice = _byId(m.merged(), _alice);
      expect(alice.isOnline, isFalse);
      expect(alice.lastSeenAt, seen);
    });

    test('上线事件覆盖快照', () {
      final m = FriendPresenceMerger();
      m.applySnapshot(m.beginSnapshot(), [_friend(_alice, online: false)]);
      m.applyEvent(_alice, online: true, timestampMs: 1000);
      expect(_byId(m.merged(), _alice).isOnline, isTrue);
    });

    test('同一用户乱序到达的旧事件被丢弃，时间戳相同按后到的为准', () {
      final m = FriendPresenceMerger();
      m.applySnapshot(m.beginSnapshot(), [_friend(_alice, online: false)]);
      m.applyEvent(_alice, online: true, timestampMs: 2000);

      expect(m.applyEvent(_alice, online: false, timestampMs: 1000), isFalse,
          reason: '后端两次上下线各走一个协程，先发生的那条可能后到');
      expect(_byId(m.merged(), _alice).isOnline, isTrue);

      expect(m.applyEvent(_alice, online: false, timestampMs: 2000), isTrue);
      expect(_byId(m.merged(), _alice).isOnline, isFalse);
    });

    test('请求发出之前就到了的事件，被这份快照取代', () {
      final m = FriendPresenceMerger();
      m.applySnapshot(m.beginSnapshot(), [_friend(_alice, online: true)]);
      m.applyEvent(_alice, online: false, timestampMs: 1000);
      // 之后才发请求：服务端算快照时已经知道这次下线，期间对方又上线了
      final seq = m.beginSnapshot();
      final list = m.applySnapshot(seq, [_friend(_alice, online: true)])!;
      expect(_byId(list, _alice).isOnline, isTrue);
    });

    test('请求发出之后、响应到达之前收到的事件，覆盖这份快照', () {
      final m = FriendPresenceMerger();
      final seq = m.beginSnapshot();
      // 服务端算完快照（在线）之后对方才下线，下线事件比列表响应先到
      m.applyEvent(_alice, online: false, timestampMs: 1000);
      final list = m.applySnapshot(seq, [_friend(_alice, online: true)])!;
      expect(_byId(list, _alice).isOnline, isFalse,
          reason: '快照清掉更新的事件会让状态一直错到对方下次上下线');
    });

    test('先发出的请求后回来，整个丢弃', () {
      final m = FriendPresenceMerger();
      final older = m.beginSnapshot();
      m.applyEvent(_alice, online: false, timestampMs: 1000);
      final newer = m.beginSnapshot();

      expect(m.applySnapshot(newer, [_friend(_alice, online: true)]), isNotNull);
      expect(m.applySnapshot(older, [_friend(_alice, online: false)]), isNull);
      expect(m.isStale(older), isTrue);
      expect(_byId(m.merged(), _alice).isOnline, isTrue,
          reason: '旧响应回来后，被新快照取代的事件不能又盖回去');
    });

    test('不在列表里的用户的事件不改动列表', () {
      final m = FriendPresenceMerger();
      m.applySnapshot(m.beginSnapshot(), [_friend(_alice, online: true)]);
      m.applyEvent(99, online: false, timestampMs: 1000);
      final list = m.merged();
      expect(list.map((f) => f.userId), [_alice]);
      expect(_byId(list, _alice).isOnline, isTrue);
    });
  });

  group('FriendListNotifier', () {
    late Directory hiveDir;

    setUp(() async {
      hiveDir = await Directory.systemTemp.createTemp('bat_talk_presence');
      Hive.init(hiveDir.path);
    });

    tearDown(() async {
      await Hive.close();
      await hiveDir.delete(recursive: true);
    });

    test('列表加载完成后，上下线事件立即反映到列表', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true);
      service.pending.single.complete([_friend(_alice, online: true)]);
      await pumpEventQueue();

      notifier.applyPresence(_alice, online: false, timestampMs: 1000);
      expect(_byId(notifier.state.value!, _alice).isOnline, isFalse);
      notifier.dispose();
    });

    test('加载中收到的事件，等快照到达时一起合并', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true); // 构造即发起第一次加载
      notifier.applyPresence(_alice, online: false, timestampMs: 1000);
      expect(notifier.state.isLoading, isTrue, reason: '加载中不应提前出数据');

      service.pending.single.complete([_friend(_alice, online: true)]);
      await pumpEventQueue();
      expect(_byId(notifier.state.value!, _alice).isOnline, isFalse);
      notifier.dispose();
    });

    test('syncPresence 不进 loading，失败时保留现有列表', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true);
      service.pending.single.complete([_friend(_alice, online: true)]);
      await pumpEventQueue();

      final sync = notifier.syncPresence();
      expect(notifier.state.isLoading, isFalse, reason: '静默对齐不能把列表换成转圈');
      service.pending.last.completeError(Exception('network down'));
      await sync;
      expect(notifier.state.error, isNull);
      expect(_byId(notifier.state.value!, _alice).isOnline, isTrue);
      notifier.dispose();
    });

    test('syncPresence 成功后按新快照对齐', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true);
      service.pending.single.complete([_friend(_alice, online: true)]);
      await pumpEventQueue();

      final sync = notifier.syncPresence();
      service.pending.last.complete([_friend(_alice, online: false)]);
      await sync;
      expect(_byId(notifier.state.value!, _alice).isOnline, isFalse);
      notifier.dispose();
    });

    test('先发出的加载在新快照之后才失败，不把列表改成错误', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true); // pending[0]：首次加载，挂起
      final sync = notifier.syncPresence(); // pending[1]
      service.pending[1].complete([_friend(_alice, online: true)]);
      await sync;
      expect(notifier.state.hasValue, isTrue);

      service.pending[0].completeError(Exception('slow and failed'));
      await pumpEventQueue();
      expect(notifier.state.error, isNull);
      expect(_byId(notifier.state.value!, _alice).isOnline, isTrue);
      notifier.dispose();
    });

    test('销毁之后响应才回来，不报错', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true);
      final sync = notifier.syncPresence();
      notifier.dispose();
      service.pending[0].complete([_friend(_alice, online: true)]);
      service.pending[1].completeError(Exception('late'));
      await sync;
      await pumpEventQueue();
    });

    test('比 loadFriends 早发出的静默对齐，响应回来时不写列表', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true);
      service.pending.single.complete([
        _friend(_alice, online: true),
        _friend(_bob, online: true),
      ]);
      await pumpEventQueue();

      final sync = notifier.syncPresence(); // pending[1]：回前台触发，还在途
      final load = notifier.loadFriends(); // pending[2]：用户操作后重拉，置 loading
      service.pending[1].complete([
        _friend(_alice, online: true),
        _friend(_bob, online: true),
      ]);
      await sync;
      expect(notifier.state.isLoading, isTrue,
          reason: '旧的静默响应不能顶掉转圈、把操作前的列表写回界面');

      service.pending[2].complete([_friend(_alice, online: true)]);
      await load;
      expect(notifier.state.value!.map((f) => f.userId), [_alice]);
      notifier.dispose();
    });

    test('先发出的 loadFriends 后回来，不顶掉后一次的转圈', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true);
      service.pending.single.complete([
        _friend(_alice, online: true),
        _friend(_bob, online: true),
      ]);
      await pumpEventQueue();

      final first = notifier.loadFriends(); // pending[1]
      final second = notifier.loadFriends(); // pending[2]
      service.pending[1].complete([
        _friend(_alice, online: true),
        _friend(_bob, online: true),
      ]);
      await first;
      expect(notifier.state.isLoading, isTrue);

      service.pending[2].complete([_friend(_alice, online: true)]);
      await second;
      expect(notifier.state.value!.map((f) => f.userId), [_alice]);
      notifier.dispose();
    });

    test('不改变展示的事件不发新列表（重复 online、非好友）', () async {
      final service = _FakeFriendService();
      final notifier = FriendListNotifier(service, inForeground: () => true);
      service.pending.single.complete([_friend(_alice, online: true)]);
      await pumpEventQueue();
      final before = notifier.state;

      notifier.applyPresence(_alice, online: true, timestampMs: 1000);
      notifier.applyPresence(99, online: false, timestampMs: 1000);
      expect(identical(notifier.state, before), isTrue);

      notifier.applyPresence(_alice, online: false, timestampMs: 2000);
      expect(_byId(notifier.state.value!, _alice).isOnline, isFalse);
      notifier.dispose();
    });

    test('定时对齐：前台才拉快照，后台不拉，销毁后不再拉', () {
      FakeAsync().run((async) {
        final service = _FakeFriendService();
        var foreground = false;
        final notifier =
            FriendListNotifier(service, inForeground: () => foreground);
        service.pending.single.complete([_friend(_alice, online: true)]);
        async.flushMicrotasks();

        async.elapse(FriendListNotifier.presenceSyncInterval);
        expect(service.pending.length, 1,
            reason: '后台界面不可见，不该拉（Android 后台进程还活着时定时器照样会走）');

        foreground = true;
        async.elapse(FriendListNotifier.presenceSyncInterval);
        expect(service.pending.length, 2);
        service.pending.last.complete([_friend(_alice, online: false)]);
        async.flushMicrotasks();
        expect(_byId(notifier.state.value!, _alice).isOnline, isFalse);

        notifier.dispose();
        async.elapse(FriendListNotifier.presenceSyncInterval * 3);
        expect(service.pending.length, 2, reason: '销毁后定时器必须停');
      });
    });
  });

  group('在线文案', () {
    const text = AppText(AppLanguage.zh);

    test('确定在线时不看时间', () {
      final longAgo = DateTime.now().subtract(const Duration(hours: 3));
      expect(isOnlineNow(longAgo, online: true), isTrue);
      expect(formatLastSeen(longAgo, text, online: true), '在线');
    });

    test('确定离线时，2 分钟内显示「刚刚在线」而不是「在线」', () {
      final justNow = DateTime.now().subtract(const Duration(seconds: 30));
      expect(isOnlineNow(justNow, online: false), isFalse);
      expect(formatLastSeen(justNow, text, online: false), '刚刚在线');
    });

    test('不知道时退回 2 分钟推算（老后端）', () {
      final justNow = DateTime.now().subtract(const Duration(seconds: 30));
      expect(isOnlineNow(justNow), isTrue);
      expect(formatLastSeen(justNow, text), '在线');
      final fiveMinAgo = DateTime.now().subtract(const Duration(minutes: 5));
      expect(isOnlineNow(fiveMinAgo), isFalse);
      expect(formatLastSeen(fiveMinAgo, text), '5分钟前在线');
    });
  });

  test('is_online：有就解析，没有为 null', () {
    final base = <String, dynamic>{
      'user_id': 1,
      'username': 'a',
      'status': 'accepted',
      'created_at': 0,
      'last_seen_at': 0,
    };
    expect(Friend.fromJson({...base, 'is_online': true}).isOnline, isTrue);
    expect(Friend.fromJson({...base, 'is_online': false}).isOnline, isFalse);
    expect(Friend.fromJson(base).isOnline, isNull);
  });
}
