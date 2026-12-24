// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 群列表的最后一条消息：数据来自本机缓存的密文，在本机解密；更新时机、解不开与恢复、
// 清除历史、撤回、退出和换账号。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/providers/group_preview_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/e2ee/e2ee_flags.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';
import 'sync_test_helpers.dart';

const _gid = 7, _me = 42, _bob = 900;

Group _group(int id) => Group(
      id: id,
      groupName: 'G$id',
      ownerId: 1,
      memberCount: 2,
      maxMembers: 500,
      isPrivate: false,
      createdAt: DateTime(2026),
    );

class _Groups extends GroupService {
  _Groups(this.server);
  final FakeSyncServer server;
  List<Group> list = [_group(_gid)];
  int reads = 0, keyFetches = 0;

  @override
  Future<List<Group>> getUserGroups() async => [...list];

  @override
  Future<List<GroupMessage>> getGroupMessages(
      {required int groupId,
      int limit = 20,
      int offset = 0,
      int? afterMessageId}) async {
    final all = [...?server.groups[groupId]]
      ..sort((a, b) => b.id.compareTo(a.id));
    return all.take(limit).toList();
  }

  @override
  Future<void> markAllGroupMessagesRead(int groupId) async => reads++;
  @override
  Future<void> markGroupMessageAsRead(
          {required int groupId, required int messageId}) async =>
      reads++;
  @override
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async {
    keyFetches++;
    return null;
  }
}

void main() {
  final signal = SignalProtocolService();
  final groupKey = Uint8List(32)..[0] = 9;
  late Directory dir;
  late FakeSyncServer server;
  late _Groups groups;
  late SyncCoordinator sync;
  late ProviderContainer container;
  late ProviderSubscription<Object?> listening;
  var signedIn = true;

  Future<void> login(int userId) => signal.initialize(
      userId: userId, deviceId: AppConfig.defaultDeviceId);

  ProviderContainer open() {
    final c = ProviderContainer(overrides: [
      groupServiceProvider.overrideWithValue(groups),
      syncCoordinatorProvider.overrideWithValue(sync),
    ]);
    listening = c.listen(groupPreviewProvider, (_, __) {});
    return c;
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bat_talk_preview');
    Hive.init(dir.path);
    await Hive.openBox(AppConfig.keysBox);
    await (await Hive.openBox(AppConfig.settingsBox)).put('app_language', 'zh');
    await login(_me);
    signal.sendV3 = false;
    await signal.saveGroupKey(_gid, groupKey, 1);
    signedIn = true;
    server = FakeSyncServer();
    groups = _Groups(server);
    final states = <String, MemorySyncState>{};
    sync = SyncCoordinator.test(
      api: server,
      openState: (a) async => states[a.prefix] ??= MemorySyncState(),
      currentAccount: () => !signedIn || signal.currentUserId == null
          ? null
          : (
              prefix: prefixOf(signal.currentUserId!),
              userId: signal.currentUserId!
            ),
    );
    container = open();
  });

  tearDown(() async {
    container.dispose();
    signal.sendV3 = kSendV3;
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Future<String> seal(String text, {int groupId = _gid}) =>
      signal.encryptGroupMessage(
          plaintext: text, groupId: groupId, messageType: 1);

  Future<GroupMessage> msg(int id, String text,
          {int from = _bob, int type = 1, String? sealed}) async =>
      GroupMessage(
        id: id,
        groupId: _gid,
        fromUserId: from,
        fromUsername: 'bob',
        fromDisplayName: '小明',
        messageType: type,
        ciphertext: sealed ?? await seal(text),
        messageKey: 'k$id',
        isRecalled: false,
        sentAt: DateTime(2026, 12, 1, 10, 0, id),
      );

  GroupMessage notice(int id, String raw) => GroupMessage(
        id: id,
        groupId: _gid,
        fromUserId: 0,
        fromUsername: '',
        messageType: 6,
        ciphertext: '',
        messageKey: 'n$id',
        isRecalled: false,
        sentAt: DateTime(2026, 12, 1, 10, 0, id),
        systemNotice: raw,
      );

  /// 「发送者: 内容」，系统通知只有内容。
  String? shown([int gid = _gid]) {
    final last = container.read(groupPreviewProvider)[gid];
    if (last == null) return null;
    final sender = last.senderName(AppLanguage.zh);
    final body = last.body(AppLanguage.zh);
    return sender == null ? body : '$sender: $body';
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 60));

  Future<void> expectShown(String? text, [int gid = _gid]) async {
    for (var i = 0; i < 60; i++) {
      final all = container.read(groupPreviewProvider);
      if (all.containsKey(gid) && shown(gid) == text) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('预览是 ${shown(gid)}，应为 $text');
  }

  Future<void> receive(GroupMessage m, {bool reconcile = false}) async {
    (server.groups[_gid] ??= []).add(m);
    await sync.syncGroup(_gid, reconcile: reconcile);
  }

  test('没打开过的群：同步后显示「发送者: 内容」，不领取密钥、不上报已读', () async {
    await expectShown(null);
    await receive(await msg(1, 'hi\n  there'));
    await expectShown('小明: hi there');
    await receive(await msg(2, 'mine', from: _me));
    await expectShown('我: mine');
    expect(container.read(groupPreviewProvider)[_gid]!.sentAt,
        DateTime(2026, 12, 1, 10, 0, 2));
    expect((groups.reads, groups.keyFetches), (0, 0));
    expect(server.markedRead, isEmpty);
  });

  test('重新打开应用：不联网也从本机缓存读出来', () async {
    await receive(await msg(1, 'cached'));
    await expectShown('小明: cached');
    container.dispose();
    signedIn = false;
    container = open();
    await expectShown('小明: cached');
  });

  test('类型文案、系统通知、过长、未加密', () async {
    await receive(await msg(1, '{"url":"x","file_key":"secret"}', type: 2));
    await expectShown('小明: [图片]');
    // 附件的明文里有文件密钥，不留在预览里
    expect(container.read(groupPreviewProvider)[_gid]!.text, '');
    await receive(await msg(2, '{}', type: 5));
    await expectShown('小明: [语音]');
    await receive(await msg(3, '{}', type: 4));
    await expectShown('小明: [文件]');
    await receive(await msg(4, '{}', type: 7));
    await expectShown('小明: [贴纸]');
    await receive(notice(5, '{"action":"joined","name":"小红"}'));
    await expectShown('小红 加入了群组');
    await receive(await msg(6, '长' * 40));
    await expectShown('小明: ${'长' * 30}...');
    await receive(await msg(7, '', sealed: 'plain words'));
    await expectShown('小明: 未加密，来源无法确认');
  });

  test('解不开时显示提示，拿到密钥后自动变成正文', () async {
    final sealed = await seal('secret');
    await signal.deleteGroupKey(_gid);
    await receive(await msg(1, '', sealed: sealed));
    await expectShown('小明: [加密消息]');
    await signal.saveGroupKey(_gid, groupKey, 1);
    await expectShown('小明: secret');
    expect(groups.keyFetches, 0);
  });

  test('撤回后退回上一条', () async {
    await receive(await msg(1, 'one'));
    await receive(await msg(2, 'two'));
    await expectShown('小明: two');
    // 对账时服务器已经没有这条
    server.groups[_gid]!.removeWhere((m) => m.id == 2);
    server.addEvent(1, 'group_message_recalled',
        {'group_id': _gid, 'message_id': 2});
    sync.requestEvents();
    await expectShown('小明: one');
  });

  test('清除历史后退回人数，新消息照常显示', () async {
    await receive(await msg(1, 'old'));
    await expectShown('小明: old');
    final chat = GroupMessagesNotifier(groups, _gid,
        currentUserId: () => _me, sync: sync);
    await chat.loadMessages();
    await chat.clearHistory();
    await expectShown(null);
    chat.dispose();
    await receive(await msg(2, 'new'));
    await expectShown('小明: new');
  });

  test('锚点之前的消息即使还在缓存里也不显示', () async {
    final m = await msg(3, 'old');
    await (await Hive.openBox('chat_local_state'))
        .put('group_cleared_before_${_me}_$_gid', 3);
    await MessageCacheService().saveGroupMessages(_gid, [m.toJson()]);
    await settle();
    expect(shown(), isNull);
  });

  test('打开着的聊天页收到的推送也更新', () async {
    final chat = GroupMessagesNotifier(groups, _gid,
        currentUserId: () => _me, sync: sync);
    await chat.loadMessages();
    chat.addMessage(await msg(5, 'pushed'));
    await expectShown('小明: pushed');
    chat.dispose();
  });

  test('刷新列表途中保留预览；退群后去掉；新加入的群自动拉一次消息', () async {
    await receive(await msg(1, 'hi'));
    await expectShown('小明: hi');
    final list = container.read(groupListProvider.notifier);
    final refreshing = list.refresh();
    expect(container.read(groupListProvider).isLoading, isTrue);
    expect(shown(), '小明: hi');
    await refreshing;

    const joined = 8;
    server.groups[joined] = [
      GroupMessage(
        id: 11,
        groupId: joined,
        fromUserId: 0,
        fromUsername: '',
        messageType: 6,
        ciphertext: '',
        messageKey: 'n',
        isRecalled: false,
        sentAt: DateTime(2026, 12, 2),
        systemNotice: '{"action":"invited","names":["我"],"inviter":"小明"}',
      )
    ];
    groups.list = [_group(joined)];
    await list.refreshQuietly();
    expect(container.read(groupPreviewProvider).containsKey(_gid), isFalse);
    await expectShown('我 被 小明 邀请加入了群组', joined);
  });

  test('页面都关了之后，内存里不留明文', () async {
    await receive(await msg(1, 'secret'));
    final page = container.listen(groupPreviewProvider, (_, __) {});
    await expectShown('小明: secret');
    page.close();
    listening.close();
    await container.pump();
    expect(container.exists(groupPreviewProvider), isFalse);
  });

  test('退出后不再更新；换账号不串', () async {
    await receive(await msg(1, 'mine only'));
    await expectShown('小明: mine only');
    final before = container.read(groupPreviewProvider);

    signal.endSession(_me);
    await Hive.box(AppConfig.keysBox)
        .put('${prefixOf(_me)}group_key_$_gid', 'x');
    await settle();
    expect(identical(container.read(groupPreviewProvider), before), isTrue);

    // 同一台设备的另一个账号也在这个群里，还没有同步过
    container.dispose();
    await login(43);
    container = open();
    await expectShown(null);
    // 前一个账号的缓存变了，不影响现在的
    await MessageCacheService(account: prefixOf(_me))
        .saveGroupMessages(_gid, [(await msgFor43(msg)).toJson()]);
    await settle();
    expect(shown(), isNull);
  });

  test('对方写出的半个 emoji 去掉，否则渲染会报错', () async {
    await MessageCacheService()
        .saveGroupMessages(_gid, [(await msg(1, 'x')).toJson()]);
    final notifier = GroupPreviewNotifier(
        open: (_) async => const GroupMessageContent(text: 'a\ud83db'));
    addTearDown(notifier.dispose);
    notifier.setGroups([_gid]);
    await settle();
    expect(notifier.state[_gid]!.text, 'ab');
  });

  test('解密途中换了账号，结果作废', () async {
    final gate = Completer<GroupMessageContent>();
    final m = await msg(1, 'late');
    await MessageCacheService().saveGroupMessages(_gid, [m.toJson()]);
    final notifier = GroupPreviewNotifier(open: (_) => gate.future);
    addTearDown(notifier.dispose);
    notifier.setGroups([_gid]);
    await settle();
    await login(43);
    gate.complete(const GroupMessageContent(text: 'late'));
    await settle();
    expect(notifier.state, isEmpty);
  });

  test('服务器重放的跳过；同一个群以最后一次读取为准', () async {
    final gates = <Completer<GroupMessageContent>>[];
    await MessageCacheService().saveGroupMessages(_gid, [
      for (final id in [2, 1]) (await msg(id, 'm$id')).toJson()
    ]);
    final notifier = GroupPreviewNotifier(open: (m) {
      if (m.id == 2) {
        return Future.value(const GroupMessageContent(duplicate: true));
      }
      gates.add(Completer());
      return gates.last.future;
    });
    addTearDown(notifier.dispose);
    notifier.setGroups([_gid]);
    await settle();
    await MessageCacheService().saveGroupMessages(
        _gid, [(await msg(1, 'm1')).toJson()]);
    await settle();
    expect(gates.length, 2);
    gates[1].complete(const GroupMessageContent(text: 'new'));
    await settle();
    gates[0].complete(const GroupMessageContent(text: 'stale'));
    await settle();
    expect(notifier.state[_gid]!.text, 'new');
  });
}

/// 换账号后 [_gid] 没有密钥，用已有的密文就行。
Future<GroupMessage> msgFor43(
        Future<GroupMessage> Function(int, String, {String? sealed}) msg) =>
    msg(9, '', sealed: 'other account');
