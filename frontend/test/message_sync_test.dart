// 消息同步（docs/multi-device-implementation.md 3.1、3.4 到 3.6）：
// 游标、初始化、对账、事件、合并触发、切换账号、断网。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/chat_local_state.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/sync/message_rules.dart';
import 'package:bat_talk/services/sync/message_syncer.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/services/sync/sync_models.dart';
import 'package:bat_talk/services/sync/sync_state_store.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'sync_test_helpers.dart';

const _me = 42, _bob = 900, _conv = 5, _gid = 7;
const _account = (prefix: 'dev_u42_', userId: _me);
const _other = (prefix: 'dev_u43_', userId: 43);

Message msg(int id, {int sender = _bob, int? readAt}) => Message(
      id: id,
      messageKey: 'k$id',
      senderUserId: sender,
      senderDeviceId: '',
      encryptedContent: 'c$id',
      messageType: 1,
      isPreKeyMessage: false,
      sentAt: 1000 + id,
      decryptedContent: 't$id',
      readAt: readAt,
    );

List<Message> range(int from, int to) =>
    [for (var i = from; i <= to; i++) msg(i)];

GroupMessage groupMsg(int id) => GroupMessage(
      id: id,
      groupId: _gid,
      fromUserId: 1,
      fromUsername: 'a',
      messageType: 1,
      ciphertext: 'c$id',
      messageKey: 'k$id',
      isRecalled: false,
      sentAt: DateTime.fromMillisecondsSinceEpoch((1000 + id) * 1000),
    );

/// 一台设备：自己的列表和游标，共用服务器。
class _Device implements MessageStore<Message>, MessageFetcher<Message> {
  _Device(this.server);
  final FakeSyncServer server;
  final state = MemorySyncState();
  List<Message> messages = [];

  Future<void> sync() => MessageSyncer<Message>(
        cursorKey: 'pc_$_conv',
        state: state,
        fetcher: this,
        store: this,
        rules: const PrivateMessageRules(),
        isActive: () => true,
      ).run(reconcile: false, canInitialize: true);

  List<int> get ids => [for (final m in messages) m.id];

  @override
  Future<List<Message>> read() async => messages;
  @override
  Future<void> update(List<Message> Function(List<Message>) change) async =>
      messages = change(messages);
  @override
  Future<SyncPage<Message>> latest(int limit, {int? before}) =>
      server.privateMessages(
          conversationId: _conv, contactUserId: _bob, limit: limit, before: before);
  @override
  Future<SyncPage<Message>> after(int afterId, int limit) =>
      server.privateMessages(
          conversationId: _conv, contactUserId: _bob, limit: limit, after: afterId);
}

class _Host implements SyncHost {
  @override
  Map<int, int> conversations = {_conv: _bob};
  @override
  List<int> groupIds = [_gid];

  /// 刷新后列表变成的样子
  Map<int, int>? afterRefresh;
  final log = <String>[];

  @override
  Future<void> refreshConversations() async {
    log.add('conversations');
    conversations = afterRefresh ?? conversations;
  }

  @override
  Future<void> refreshGroups() async => log.add('groups');
  @override
  void onGroupRead(int groupId, {int? upToId, int? messageId}) =>
      log.add('read $groupId ${upToId ?? '='}${messageId ?? ''}');
  @override
  Future<void> syncIdentityRecord() async => log.add('identity');
  @override
  Future<void> fetchGroupKey(int groupId) async => log.add('key $groupId');
}

WsMessage selfSync(Map<String, dynamic> data) =>
    WsMessage(type: WsMessageType.selfSync, timestamp: 0, metadata: data);

void main() {
  late Directory dir;
  late FakeSyncServer server;
  late SyncAccount? account;
  late SyncCoordinator sync;
  late _Host host;
  late SyncState state;
  late MessageCacheService cache;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('message_sync');
    Hive.init(dir.path);
    MessageCacheService.debugAccount = _account.prefix;
    cache = MessageCacheService();
    server = FakeSyncServer();
    account = _account;
    sync = SyncCoordinator.test(api: server, currentAccount: () => account);
    host = _Host();
    sync.attachHost(host);
    state = await HiveSyncState.open(_account);
  });

  tearDown(() async {
    MessageCacheService.debugAccount = null;
    sync.detachHost(host);
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Future<void> until(bool Function() done) async {
    final watch = Stopwatch()..start();
    while (!done() && watch.elapsed < const Duration(seconds: 20)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue, reason: '等不到：${server.calls} ${host.log}');
  }

  /// 触发的同步在合并窗口之后才开始，要写几次盘，慢的时候远不止几百毫秒，不能等固定
  /// 时间：先等到它发出请求（这时占着 [key] 的锁），再排在它后面，轮到时它已写完。
  Future<void> finished(String key, String call, {int calls = 1}) async {
    await until(
        () => server.calls.where((c) => c.startsWith(call)).length >= calls);
    await sync.runExclusive(key, () async {});
    await pumpEventQueue();
  }

  Future<List<int>> cached([int conv = _conv]) async =>
      [for (final m in await cache.getChatMessages(conv)) m['message_id'] as int];
  Future<void> seed(List<Message> messages, {required int cursor}) async {
    await cache.saveChatMessages(
        _conv, [for (final m in messages.reversed) m.toJson()]);
    await state.initialize('ev', 0);
    await state.initialize('pc_$_conv', cursor);
  }

  Future<void> syncConv({bool reconcile = false}) =>
      sync.syncPrivate(_conv, _bob, reconcile: reconcile);
  List<String> privateCalls() =>
      [for (final c in server.calls) if (c.startsWith('p')) c];

  Future<MessagesNotifier> open() async {
    final n = MessagesNotifier(MessageService(), _conv, _bob, sync: sync);
    await pumpEventQueue(times: 200);
    return n;
  }

  List<int> shown(MessagesNotifier n) => [for (final m in n.state.value!) m.id];

  group('游标', () {
    test('本机发送、推送都不推进；手机发 100、电脑发 102 后两端都有', () async {
      await seed(range(98, 99), cursor: 99);
      server.private[_conv] = range(98, 99);
      final chat = await open();
      addTearDown(chat.dispose);
      // 电脑的 101、102 先提交了，本机只知道自己发的 103
      chat.addMessage(msg(103, sender: _me));
      expect(state.cursorOf('pc_$_conv'), 99);
      server.private[_conv] = [
        ...range(98, 99),
        for (var i = 100; i <= 103; i++) msg(i, sender: _me)
      ];
      await syncConv();
      expect(shown(chat), [103, 102, 101, 100, 99, 98]);
      expect(await cached(), [103, 102, 101, 100, 99, 98]);
      expect(server.calls, contains('p$_conv after=99'));
      expect(state.cursorOf('pc_$_conv'), 103);
    });

    test('两台设备：手机发 100、电脑发 102，同步后两端都有', () async {
      final phone = _Device(server), computer = _Device(server);
      server.private[_conv] = [msg(99)];
      await phone.sync();
      await computer.sync();
      // 各自发送成功后只加进自己的列表
      phone.messages = [msg(100, sender: _me), ...phone.messages];
      computer.messages = [msg(102, sender: _me), ...computer.messages];
      server.private[_conv] = [
        msg(99), msg(100, sender: _me), msg(101), msg(102, sender: _me) //
      ];
      await phone.sync();
      await computer.sync();
      expect(phone.ids, [102, 101, 100, 99]);
      expect(computer.ids, [102, 101, 100, 99]);
    });

    test('120 条离线消息循环拉完，没有重复', () async {
      await seed([msg(1)], cursor: 1);
      server.private[_conv] = range(1, 121);
      await syncConv();
      final ids = await cached();
      expect(ids, [for (var i = 121; i >= 1; i--) i]);
      expect(privateCalls(), ['p5 after=1', 'p5 after=101']);
      expect(state.cursorOf('pc_$_conv'), 121);
    });

    test('不满 5 秒的行：拉到并显示，游标停在它前面，后面的页也不推进', () async {
      await seed([msg(1)], cursor: 1);
      server.private[_conv] = range(1, 250);
      server.fresh.add(50);
      await syncConv();
      expect(await cached(), hasLength(200));
      expect(privateCalls(), ['p5 after=1', 'p5 after=101', 'p5 after=201']);
      expect(state.cursorOf('pc_$_conv'), 49);
      server.fresh.clear();
      server.calls.clear();
      await syncConv();
      expect(privateCalls().first, 'p5 after=49');
      expect((await cached()).toSet(), hasLength(200));
      expect(state.cursorOf('pc_$_conv'), 250);
    });

    test('游标为 0 且已初始化：走增量，不重新初始化', () async {
      await seed([], cursor: 0);
      server.private[_conv] = [msg(3)];
      await syncConv();
      expect(privateCalls(), ['p5 after=0']);
      expect(await cached(), [3]);
    });

    test('中途断网：已拉到的留下，恢复后从保存的游标接着拉，不漏不重', () async {
      await seed([msg(1)], cursor: 1);
      server.private[_conv] = range(1, 150);
      server.onCall = (call) async {
        if (call.endsWith('after=101')) throw Exception('断网');
      };
      await expectLater(syncConv(), throwsException);
      expect(state.cursorOf('pc_$_conv'), 101);
      expect(await cached(), hasLength(101));
      server.onCall = null;
      await syncConv();
      expect(await cached(), [for (var i = 150; i >= 1; i--) i]);
    });

    test('没有 next_after_id 的旧后端：能显示，不崩', () async {
      server.private[_conv] = range(1, 3);
      server.fresh.addAll([1, 2, 3]);
      server.onCall = (call) async {
        if (call.startsWith('events')) throw Exception('404');
      };
      await syncConv();
      expect(await cached(), [3, 2, 1]);
      expect(state.initializedKeys, isEmpty);
    });
  });

  group('初始化', () {
    test('拉两页整体替换旧缓存；先取事件游标', () async {
      await cache.saveChatMessages(_conv, [msg(9999).toJson()]);
      server.private[_conv] = range(1, 300);
      server.fresh.add(300);
      await syncConv();
      expect(server.calls, ['events init', 'p5 latest=100', 'p5 before=201']);
      expect(await cached(), [for (var i = 300; i > 100; i--) i]);
      expect(state.cursorOf('pc_$_conv'), 299);
      expect(state.cursorOf('ev'), 0);
    });

    test('群：初始化和重建都保留本机插入的系统通知', () async {
      final notice = GroupMessage.fromJson({
        ...groupMsg(1).toJson(),
        'id': -5,
        'message_key': 'system_1',
        'system_notice': '加入了群聊',
      });
      await cache.saveGroupMessages(
          _gid, [groupMsg(9).toJson(), notice.toJson()]);
      server.groups[_gid] = [groupMsg(2)];
      Future<Set<Object?>> ids() async =>
          {for (final m in await cache.getGroupMessages(_gid)) m['id']};
      await sync.syncGroup(_gid);
      expect(await ids(), {-5, 2});

      server.groups[_gid] = [groupMsg(3)];
      server
        ..addEvent(900, 'x', {})
        ..minAvailable = 900;
      await sync.syncAll();
      expect(await ids(), {-5, 3});
    });

    test('群系统通知：服务器下发了同一件事就去掉本机那条，对不上的留下', () {
      GroupMessage at(int id, int second, String notice) =>
          GroupMessage.fromJson({
            ...groupMsg(1).toJson(),
            'id': id,
            'message_key': 'n$id',
            'sent_at': second,
            'system_notice': notice,
          });
      List<int> kept(List<GroupMessage> local, List<GroupMessage> server) => [
            for (final m in const GroupMessageRules().merge(local, server)) m.id
          ];
      const joined = '{"action":"joined","name":"bob"}';
      expect(kept([at(-1, 100, joined)], [at(5, 101, joined)]), [5]);
      // 先拉到服务器的，推送后到，也一样
      expect(kept([at(5, 101, joined)], [at(-1, 100, joined)]), [5]);
      expect(kept([at(-1, 100, joined)], [at(5, 200, joined)]), [5, -1],
          reason: '时间差得远，是另一次加入');
      expect(
          kept([at(-1, 100, joined)],
              [at(5, 101, '{"action":"joined","name":"carol"}')]),
          [5, -1]);
      expect(
          kept([at(-1, 100, joined)],
              [at(5, 101, '{"action":"left","name":"bob"}')]),
          [5, -1]);
      expect(
          kept([
            at(-1, 100, '{"action":"invited","names":["a","b"],"inviter":"x"}')
          ], [
            at(5, 100, '{"action":"invited","names":["b","a"],"inviter":"x"}')
          ]),
          [5]);
      expect(
          kept([at(-1, 100, '{"action":"kicked","name":"昵称","operator":"x"}')],
              [at(5, 100, '{"action":"kicked","name":"群昵称","operator":"x"}')]),
          [5]);
      // 旧版存的文字：服务器消息覆盖到这个时间才去掉
      expect(kept([at(-1, 1500, 'bob 加入了群聊')], [groupMsg(1), groupMsg(900)]),
          [900, 1]);
      expect(kept([at(-1, 3000, 'bob 加入了群聊')], [groupMsg(1), groupMsg(900)]),
          [-1, 900, 1]);
    });

    test('拉取途中收到的消息保留', () async {
      server.private[_conv] = range(1, 3);
      final chat = MessagesNotifier(MessageService(), _conv, _bob, sync: sync);
      addTearDown(chat.dispose);
      await pumpEventQueue(times: 200);
      await state.reset(['pc_$_conv']);
      server.onCall = (call) async {
        if (call.startsWith('p')) chat.addMessage(msg(4));
      };
      await syncConv();
      expect(shown(chat), [4, 3, 2, 1]);
    });
  });

  group('对账', () {
    test('只移除页内最小 id 到 next_after_id 之间的', () {
      SyncPage<int> page(int? next) => SyncPage(
          messages: const [], ids: const [10, 12, 15], hasMore: true, nextAfterId: next);
      expect(deletedByReconcile([9, 10, 11, 13, 14, 16], page(12)), {11});
      expect(deletedByReconcile([9, 11, 16], page(null)), isEmpty);
    });

    test('补上缺的、移除已删的，刚推送来的不动', () async {
      await seed([msg(1), msg(2), msg(4), msg(6)], cursor: 4);
      server.private[_conv] = [msg(1), msg(3), msg(4), msg(5)];
      server.fresh.add(5);
      await syncConv(reconcile: true);
      expect(await cached(), [6, 5, 4, 3, 1]);
    });

    test('对方已读的时间补到已有消息上', () async {
      await seed([msg(1, sender: _me)], cursor: 1);
      server.private[_conv] = [msg(1, sender: _me, readAt: 77)];
      await syncConv(reconcile: true);
      expect((await cache.getChatMessages(_conv)).single['read_at'], 77);
    });
  });

  group('事件', () {
    Future<Box> pin(int id) async {
      final box = await Hive.openBox('chat_local_state');
      await box.put('dev_u42_pinned_msg_conv_$_conv',
          {'id': id, 'message_key': 'k$id', 'sender_user_id': _bob, 'text': 't'});
      return box;
    }

    Future<void> pull() async {
      final before = server.calls.where((c) => c.startsWith('events')).length;
      sync.requestEvents();
      await finished('events', 'events', calls: before + 1);
    }

    setUp(() async {
      await seed([msg(1), msg(2, sender: _me), msg(3), msg(4)], cursor: 4);
      server.private[_conv] = [msg(1), msg(2, sender: _me), msg(3), msg(4)];
    });

    test('各种删除按范围作用于缓存，重复应用结果不变', () async {
      server
        ..addEvent(1, 'message_deleted', {'conversation_id': _conv, 'message_id': 4})
        ..addEvent(2, 'conversation_deleted',
            {'conversation_id': _conv, 'up_to_message_id': 2, 'from_user_id': _bob})
        ..addEvent(3, 'unknown', {})
        ..addEvent(4, 'message_deleted', {'conversation_id': 'x'});
      server.freshEvents.addAll([1, 2, 3, 4]);
      await pull();
      expect(await cached(), [3, 2]);
      expect(state.cursorOf('ev'), 0, reason: '不满 5 秒的事件下次还要再拉');
      await pull();
      expect(await cached(), [3, 2]);
      expect(host.log, contains('conversations'));
      server.freshEvents.clear();
      await pull();
      expect(state.cursorOf('ev'), 4);
      expect(await cached(), [3, 2]);
    });

    test('清空不影响之后的新消息；打开着的聊天页和置顶横幅一起更新', () async {
      final chat = await open();
      addTearDown(chat.dispose);
      final box = await pin(3);
      final removed = <int>[];
      final sub = sync.pinRemoved.listen(removed.add);
      addTearDown(sub.cancel);
      server.private[_conv] = [msg(4)];
      server.addEvent(1, 'conversation_cleared',
          {'conversation_id': _conv, 'up_to_message_id': 3});
      await pull();
      expect(shown(chat), [4]);
      expect(box.get('dev_u42_pinned_msg_conv_$_conv'), isNull);
      expect(removed, [_conv]);
      await pin(4);
      await pull();
      expect(box.get('dev_u42_pinned_msg_conv_$_conv'), isNotNull);
    });

    test('已读只刷新未读数，不把我发的标成对方已读', () async {
      server
        ..addEvent(1, 'conversation_read', {'conversation_id': _conv, 'up_to_message_id': 3})
        ..addEvent(2, 'messages_read', {'message_ids': [1]})
        ..addEvent(3, 'group_read', {'group_id': _gid, 'up_to_message_id': 8})
        ..addEvent(4, 'group_message_read', {'group_id': _gid, 'message_id': 9});
      await pull();
      expect(host.log, ['read 7 8', 'read 7 =9', 'conversations', 'groups']);
      expect([for (final m in await cache.getChatMessages(_conv)) m['read_at']],
          everyElement(isNull));
    });

    test('撤回：从群缓存移除', () async {
      await cache.saveGroupMessages(
          _gid, [groupMsg(2).toJson(), groupMsg(1).toJson()]);
      server.addEvent(1, 'group_message_recalled', {'group_id': _gid, 'message_id': 2});
      await pull();
      expect([for (final m in await cache.getGroupMessages(_gid)) m['id']], [1]);
    });

    test('多页事件循环拉完', () async {
      server.eventPageLimit = 2;
      for (var i = 1; i <= 4; i++) {
        server.addEvent(i, 'message_deleted', {'conversation_id': _conv, 'message_id': i});
      }
      await pull();
      expect(await cached(), isEmpty);
      expect(state.cursorOf('ev'), 4);
    });

    test('没有自己的事件时，游标跟着全表水位走', () async {
      server.onCall = null;
      server.addEvent(500, 'x', {});
      await state.advance('ev', 500);
      server.minAvailable = 501;
      await pull();
      expect(state.initializedKeys, contains('pc_$_conv'),
          reason: '正好接得上，不算过旧');
    });

    test('游标过旧：清缓存、清会话游标，重新初始化', () async {
      server
        ..addEvent(900, 'x', {})
        ..private[_conv] = [msg(8)];
      await sync.syncAll();
      expect(await cached(), [8]);
      expect(state.cursorOf('ev'), 900);
      expect(state.cursorOf('pc_$_conv'), 8);
      expect(privateCalls(), ['p5 latest=100']);
    });

    test('同步途中的删除不会被旧结果带回来', () async {
      final chat = await open();
      addTearDown(chat.dispose);
      final gate = Completer<void>(), started = Completer<void>();
      server.onCall = (call) async {
        if (call == 'p5 latest=50' && !started.isCompleted) {
          started.complete();
          await gate.future;
        }
      };
      final syncing = syncConv(reconcile: true);
      await started.future;
      server.private[_conv]!.removeWhere((m) => m.id == 4);
      server.addEvent(1, 'message_deleted', {'conversation_id': _conv, 'message_id': 4});
      sync.requestEvents();
      // 事件已取到，正等着会话的锁
      await until(() => server.calls.any((c) => c.startsWith('events')));
      await pumpEventQueue(times: 200);
      gate.complete();
      await syncing;
      await pumpEventQueue(times: 200);
      expect(shown(chat), [3, 2, 1]);
    });
  });

  group('触发', () {
    test('300 毫秒内多次触发只拉一次；拉取途中的触发会再拉一次', () async {
      await seed([], cursor: 0);
      final m = selfSync({'kind': 'private', 'conversation_id': _conv, 'message_id': 1});
      for (var i = 0; i < 5; i++) {
        sync.handleSelfSync(m);
      }
      await finished('pc_$_conv', 'p$_conv');
      expect(privateCalls(), hasLength(1));

      server.calls.clear();
      final gate = Completer<void>();
      server.onCall = (_) => gate.future;
      final first = syncConv();
      await pumpEventQueue();
      final second = syncConv(), third = syncConv();
      server.private[_conv] = [msg(9)];
      gate.complete();
      await Future.wait([first, second, third]);
      expect(privateCalls(), hasLength(2));
      expect(await cached(), [9]);
    });

    test('合并窗口按第一次触发算，持续触发不会一直推迟', () {
      fakeAsync((async) {
        for (var i = 0; i < 4; i++) {
          sync.handleSelfSync(selfSync({'kind': 'identity_record'}));
          async.elapse(const Duration(milliseconds: 100));
        }
        async.flushMicrotasks();
        expect(host.log, ['identity']);
        async.elapse(const Duration(seconds: 1));
      });
    });

    test('会话不在本地列表：先刷新列表再拉；各种 kind 分派正确，缺字段的忽略', () async {
      host.conversations = {};
      host.afterRefresh = {_conv: _bob};
      server.private[_conv] = [msg(1, sender: _me)];
      server.groups[_gid] = [groupMsg(1)];
      sync
        ..handleSelfSync(selfSync({'kind': 'private', 'conversation_id': _conv}))
        ..handleSelfSync(selfSync({'kind': 'group', 'group_id': _gid}))
        ..handleSelfSync(selfSync({'kind': 'group_key', 'group_id': _gid}))
        ..handleSelfSync(selfSync({'kind': 'private'}))
        ..handleSelfSync(selfSync({'kind': 'future'}))
        ..handleSelfSync(WsMessage(type: WsMessageType.selfSync, timestamp: 0));
      await until(() => host.log.length >= 3);
      await finished('pc_$_conv', 'p$_conv');
      await finished('gc_$_gid', 'g$_gid');
      expect(await cached(), [1]);
      expect(await cache.getGroupMessages(_gid), hasLength(1));
      expect(host.log, unorderedEquals(['conversations', 'groups', 'key 7']));
    });

    test('连上后依次：事件、列表、各会话', () async {
      server.private[_conv] = [msg(1)];
      server.groups[_gid] = [groupMsg(1)];
      await sync.syncAll();
      expect(server.calls, ['events init', 'p5 latest=100', 'g7 latest=200']);
      expect(host.log, ['conversations', 'groups']);
    });

    test('并发调用 syncAll：不并行，结束后再来一轮', () async {
      await Future.wait([sync.syncAll(), sync.syncAll(), sync.syncAll()]);
      expect(host.log, ['conversations', 'groups', 'conversations', 'groups']);
    });
  });

  group('账号', () {
    test('只读、待授权、未登录：一个请求也不发，聊天页显示本机历史', () async {
      await cache.saveChatMessages(_conv, [msg(1).toJson()]);
      account = null;
      final chat = await open();
      addTearDown(chat.dispose);
      await sync.syncAll();
      sync.handleSelfSync(selfSync({'kind': 'events'}));
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(server.calls, isEmpty);
      expect(shown(chat), [1]);
    });

    for (final stage in ['events', 'p5']) {
      test('$stage 请求途中切换账号：结果丢弃，两个账号的游标和缓存都不动', () async {
        await cache.saveChatMessages(_conv, [msg(1).toJson()]);
        server.private[_conv] = range(1, 5);
        server.onCall = (call) async {
          if (call.startsWith(stage)) account = _other;
        };
        await expectLater(syncConv(), throwsA(isA<SyncAbortedException>()));
        expect(await cached(), [1]);
        final box = Hive.box(HiveSyncState.boxName);
        expect([for (final k in box.keys) if ('$k'.contains('pc_')) k], isEmpty);
        if (stage == 'events') expect(state.initializedKeys, isEmpty);
        expect((await HiveSyncState.open(_other)).initializedKeys, isEmpty);
      });
    }

    test('拉事件途中切换账号：事件不应用，游标不动', () async {
      await seed([msg(1)], cursor: 1);
      server.addEvent(3, 'group_read', {'group_id': _gid, 'up_to_message_id': 1});
      server.onCall = (_) async => account = _other;
      sync.requestEvents();
      await finished('events', 'events');
      expect(server.calls, ['events 0']);
      expect(host.log, isEmpty);
      expect(state.cursorOf('ev'), 0);
    });

    test('登出后又登回同一个账号：之前那次仍然中止', () async {
      await seed([], cursor: 0);
      server.private[_conv] = [msg(1)];
      server.onCall = (call) async {
        sync.detachHost(host);
        sync.attachHost(host);
      };
      await expectLater(syncConv(), throwsA(isA<SyncAbortedException>()));
      expect(await cached(), isEmpty);
    });

    test('同一台手机先后登录互聊的两个账号：缓存互不可见，清空过的不复活', () async {
      server.private[_conv] = range(1, 3);
      await syncConv();
      account = _other;
      MessageCacheService.debugAccount = _other.prefix;
      final other = MessageCacheService();
      expect(await other.getChatMessages(_conv), isEmpty);
      await sync.syncPrivate(_conv, _me);
      expect(await other.getChatMessages(_conv), hasLength(3));

      // 第一个账号清空，第二个账号的还在；再切回来仍是空的
      server.private[_conv] = [];
      account = _account;
      await cache.clearChatMessages(_conv);
      expect(await other.getChatMessages(_conv), hasLength(3));
      await syncConv(reconcile: true);
      expect(await cached(), isEmpty);
    });

    test('旧的本机状态：隐藏记录、会话置顶和归档归升级后第一个登录的账号，置顶消息删掉', () async {
      final box = await Hive.openBox('chat_local_state');
      await box.putAll({
        'pinned_conversations': [1],
        'archived_conversations': [2],
        'pinned_msg_conv_5': {'text': '明文'},
        'pinned_msg_contact_900': {'text': '明文'},
        'hidden_msgs_conv_5': ['a', 'b'],
        'hidden_msgs_contact_900': ['c'],
        'dev_u42_hidden_msgs_conv_5': ['b', 'x'],
        'muted_groups_42': [7],
        'group_cleared_before_42_7': 3,
      });
      final mine = ChatLocalState(), other = ChatLocalState(account: 'dev_u43_');
      await Future.wait([mine.open(), mine.open()]);
      await other.open();
      expect(box.toMap(), {
        'dev_u42_pinned_conversations': [1],
        'dev_u42_archived_conversations': [2],
        'dev_u42_hidden_msgs_conv_5': ['a', 'b', 'x'],
        'dev_u42_hidden_msgs_contact_900': ['c'],
        'muted_groups_42': [7],
        'group_cleared_before_42_7': 3,
      });
      expect(box.get(other.hiddenMessages('conv_5')), isNull);
      expect(box.get(other.pinnedConversations), isNull);
      expect(box.get(other.archivedConversations), isNull);
      MessageCacheService.debugAccount = null;
      await expectLater(ChatLocalState().open(), throwsStateError);
    });

    test('不分账号的旧缓存文件：只删它们，只做一次，出错不抛', () async {
      await MessageCacheService.adoptLegacyBoxes(); // settings 还没打开
      final settings = await Hive.openBox(AppConfig.settingsBox);
      await cache.saveChatMessages(_conv, [msg(1).toJson()]);
      File file(String name) => File('${dir.path}/$name');
      const legacy = ['chat_msg_5.hive', 'chat_msg_5.lock', 'group_msg_7.hive'];
      const kept = ['chat_msg_dev_u42_5.hive', 'chat_msgs.hive', 'settings.txt'];
      for (final name in [...legacy, ...kept.skip(1)]) {
        file(name).writeAsStringSync('x');
      }
      await MessageCacheService.adoptLegacyBoxes();
      expect([for (final n in legacy) file(n).existsSync()], everyElement(isFalse));
      expect([for (final n in kept) file(n).existsSync()], everyElement(isTrue));
      expect(settings.get('legacy_message_cache_removed'), isTrue);
      file(legacy.first).writeAsStringSync('x');
      await MessageCacheService.adoptLegacyBoxes();
      expect(file(legacy.first).existsSync(), isTrue);
    });

    test('升级时还登录着：旧缓存改名归到当前账号，内容还在，能列出会话', () async {
      await Hive.openBox(AppConfig.settingsBox);
      final old = await Hive.openBox('chat_msg_31');
      await old.put('messages', [msg(1, sender: _bob).toJson(), msg(2, sender: 42).toJson()]);
      await old.close();
      final mine = await Hive.openBox('chat_msg_32'); // 看不出对方是谁
      await mine.put('messages', [msg(3, sender: 42).toJson()]);
      await mine.close();
      final group = await Hive.openBox('group_msg_33');
      await group.put('messages', [groupMsg(1).toJson()]);
      await group.close();
      await MessageCacheService.adoptLegacyBoxes(account: 'dev_u42_');
      expect(File('${dir.path}/chat_msg_31.hive').existsSync(), isFalse);
      expect(await cache.getChatMessages(31), hasLength(2));
      expect(await cache.getChatMessages(32), hasLength(1));
      final chats = await cache.cachedChats(42);
      expect([for (final c in chats) (c.id, c.contactId)], [(31, _bob)]);
      expect(await cache.cachedGroupIds(), {33});
    });

    test('两个账号的游标互不影响', () async {
      await state.initialize('ev', 3);
      final other = await HiveSyncState.open(_other);
      expect(other.cursorOf('ev'), isNull);
      await other.initialize('ev', 9);
      expect(state.cursorOf('ev'), 3);
      await other.reset(['ev']);
      expect(state.cursorOf('ev'), 3);
    });
  });

  group('列表和未读', () {
    Message call(int id, Map<String, Object> record,
            {int sender = _bob, int? readAt}) =>
        msg(id, sender: sender, readAt: readAt).copyWith(
          messageType: AppConfig.messageTypeCall,
          decryptedContent: jsonEncode(record),
        );

    test('接通过的通话标为已读并刷新列表；未接的、自己打的、已读的、普通消息不动', () async {
      server.private[_conv] = [
        msg(1),
        call(2, {'connected': true, 'duration': 0}),
        call(3, {'connected': false, 'reason': 'timeout'}),
        call(4, {'connected': true, 'duration': 9}, sender: _me),
        call(5, {'connected': true, 'duration': 9}, readAt: 1),
        msg(6).copyWith(decryptedContent: '{"connected":true}'),
        call(7, {'connected': true, 'duration': 9}),
      ];
      await syncConv();
      await until(() => server.markedRead.isNotEmpty);
      await until(() => host.log.contains('conversations'));
      expect(server.markedRead.single..sort(), [2, 7]);
      expect(await cached(), hasLength(7), reason: '只改已读，记录照常显示');
    });

    test('标已读失败：不影响同步，下次对账再标', () async {
      server.private[_conv] = [call(2, {'connected': true, 'duration': 3})];
      server.onCall = (c) async {
        if (c.startsWith('read')) throw Exception('断网');
      };
      await syncConv();
      await until(() => server.calls.any((c) => c.startsWith('read')));
      await pumpEventQueue();
      expect(host.log, isEmpty);
      server.onCall = null;
      await syncConv(reconcile: true);
      await until(() => server.markedRead.isNotEmpty);
      expect(server.markedRead.single, [2]);
    });

    test('群未读按 id 扣：读到 8，之后来的 9 还在；重复应用不多扣', () {
      final unread = GroupUnreadNotifier()
        ..increment(_gid, messageId: 7)
        ..increment(_gid, messageId: 8)
        ..increment(_gid, messageId: 9)
        ..increment(_gid, messageId: 9);
      addTearDown(unread.dispose);
      expect(unread.state[_gid], 3);
      unread
        ..markRead(_gid, upToId: 8)
        ..markRead(_gid, upToId: 8);
      expect(unread.state[_gid], 1);
      final counted = unread.snapshot();
      unread.increment(_gid, messageId: 10);
      unread.absorb(counted);
      expect(unread.state[_gid], 1);
    });

    test('静默刷新：不进加载状态；途中来了新消息就重拉，不用旧结果盖掉未读', () async {
      final n = _Conversations();
      addTearDown(n.dispose);
      await pumpEventQueue();
      final states = <bool>[];
      n.addListener((s) => states.add(s.isLoading), fireImmediately: false);
      n.onFetch = () {
        n.onFetch = null;
        n.unread = 1;
        n.onNewMessage(fromUserId: _bob, lastMessage: 'x', timestamp: 2);
      };
      await n.refreshQuietly();
      expect(n.state.value!.single.unreadCount, 1);
      expect(states, everyElement(isFalse));
      n.fail = true;
      await expectLater(n.refreshQuietly(), throwsException);
      expect(n.state.value, hasLength(1));
    });
  });
}

class _Conversations extends ConversationsNotifier {
  _Conversations() : super(MessageService());
  int unread = 0;
  bool fail = false;
  void Function()? onFetch;

  @override
  Future<List<Conversation>> fetchConversations() async {
    if (fail) throw Exception('断网');
    final result = Conversation(
      id: _conv,
      contactUserId: _bob,
      contactUsername: 'bob',
      contactDisplayName: 'Bob',
      lastMessage: '',
      lastMessageType: 1,
      lastActiveAt: 1,
      unreadCount: unread,
    );
    onFetch?.call();
    return [result];
  }
}
