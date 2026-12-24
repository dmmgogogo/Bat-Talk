// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 群聊「清除历史记录」：只清自己这边（参照 Telegram）。
// 清除时以服务端最新一条为锚点，之后无论读缓存、增量同步、实时推送还是重新进群，锚点之前的消息都不再显示，
// 锚点之后的新消息照常显示。锚点按账号存在 chat_local_state 里。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/services/group_service.dart';

import 'sync_test_helpers.dart';

const _groupId = 7;
const _userId = 42;
const _anchorKey = 'group_cleared_before_${_userId}_$_groupId';

GroupMessage _msg(int id) => GroupMessage(
      id: id,
      groupId: _groupId,
      fromUserId: 1,
      fromUsername: 'alex',
      messageType: 1,
      ciphertext: 'm$id',
      messageKey: 'k$id',
      isRecalled: false,
      sentAt: DateTime(2026, 10, 19, 10, 0, id),
    );

/// 只替掉网络，按服务端语义返回：不带 afterMessageId 时取最新的 limit 条（新的在前），
/// 带 afterMessageId 时按 id 升序取其后的 limit 条（见 models/social/group_message.go）。
class _FakeGroupService extends GroupService {
  final List<GroupMessage> server = [];

  /// 设置后，下一次增量同步请求会卡在这里，直到测试手动放行
  Completer<void>? holdNextSync;

  /// 设置后，所有请求都失败（模拟断网）
  bool offline = false;

  @override
  Future<List<GroupMessage>> getGroupMessages({
    required int groupId,
    int limit = 20,
    int offset = 0,
    int? afterMessageId,
  }) async {
    if (offline) throw Exception('network down');
    if (afterMessageId != null) {
      final snapshot = (server.where((m) => m.id > afterMessageId).toList()
            ..sort((a, b) => a.id.compareTo(b.id)))
          .take(limit)
          .toList();
      final hold = holdNextSync;
      if (hold != null) {
        holdNextSync = null;
        await hold.future;
      }
      return snapshot;
    }
    final sorted = [...server]..sort((a, b) => b.id.compareTo(a.id));
    return sorted.skip(offset).take(limit).toList();
  }
}

GroupMessagesNotifier _notifier(_FakeGroupService service) =>
    GroupMessagesNotifier(service, _groupId,
        currentUserId: () => _userId, sync: groupSync(service));

Future<List<int>> _idsWhenLoaded(GroupMessagesNotifier notifier) async {
  for (var i = 0; i < 50; i++) {
    final s = notifier.state;
    if (s.hasValue) return s.value!.map((m) => m.id).toList()..sort();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('群消息没有加载完成');
}

List<int> _ids(GroupMessagesNotifier notifier) =>
    notifier.state.value!.map((m) => m.id).toList()..sort();

Future<Object?> _storedAnchor() async =>
    (await Hive.openBox('chat_local_state')).get(_anchorKey);

void main() {
  late Directory hiveDir;

  setUp(() async {
    hiveDir = await Directory.systemTemp.createTemp('bat_talk_group_clear');
    Hive.init(hiveDir.path);
  });

  tearDown(() async {
    await Hive.close();
    await hiveDir.delete(recursive: true);
  });

  test('清除后只显示锚点之后的新消息，重新进群也不会把旧消息带回来', () async {
    final service = _FakeGroupService()..server.addAll([for (var i = 1; i <= 5; i++) _msg(i)]);

    final notifier = _notifier(service);
    expect(await _idsWhenLoaded(notifier), [1, 2, 3, 4, 5]);

    await notifier.clearHistory();
    expect(notifier.state.value, isEmpty);
    expect(await _storedAnchor(), 5);

    // 别人发了新消息，增量同步只补锚点之后的
    service.server.add(_msg(6));
    await notifier.syncNewMessages();
    expect(_ids(notifier), [6]);
    notifier.dispose();

    // 退出再进群：notifier 重建，旧消息仍然不显示
    final reopened = _notifier(service);
    expect(await _idsWhenLoaded(reopened), [6]);
    reopened.dispose();
  });

  test('清除后发消息走的 loadMessages：正常返回、不带回旧消息', () async {
    final service = _FakeGroupService()..server.addAll([_msg(1), _msg(2)]);
    final notifier = _notifier(service);
    expect(await _idsWhenLoaded(notifier), [1, 2]);
    await notifier.clearHistory();

    service.server.add(_msg(3)); // 自己刚发出的消息
    await notifier.loadMessages();
    for (var i = 0; i < 50 && _ids(notifier).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(_ids(notifier), [3]);
    notifier.dispose();
  });

  test('锚点取服务端最新一条：本机还没同步到的消息也一起清掉', () async {
    final service = _FakeGroupService()..server.addAll([_msg(1), _msg(2)]);
    final notifier = _notifier(service);
    expect(await _idsWhenLoaded(notifier), [1, 2]);

    // 离线期间别人发的 3，本机还没同步到
    service.server.add(_msg(3));
    await notifier.clearHistory();
    expect(await _storedAnchor(), 3);

    await notifier.syncNewMessages();
    expect(notifier.state.value, isEmpty);
    notifier.dispose();

    // 清完还没有新消息就重新进群：本地缓存是空的，也不能把服务端那一页旧消息显示出来
    final reopened = _notifier(service);
    expect(await _idsWhenLoaded(reopened), isEmpty);
    reopened.dispose();
  });

  test('增量同步进行中清除历史：同步回来的旧消息不能写回列表', () async {
    final service = _FakeGroupService()..server.addAll([_msg(1), _msg(2)]);
    final notifier = _notifier(service);
    expect(await _idsWhenLoaded(notifier), [1, 2]);

    // 同步拉到 3、4 后卡住；这期间用户清除历史（锚点 = 服务端最新 4）
    service.server.addAll([_msg(3), _msg(4)]);
    final hold = Completer<void>();
    service.holdNextSync = hold;
    final syncing = notifier.syncNewMessages();
    await notifier.clearHistory();
    expect(notifier.state.value, isEmpty);

    hold.complete();
    await syncing;
    expect(notifier.state.value, isEmpty, reason: '同步结果里 id ≤ 锚点的消息必须被过滤');
    notifier.dispose();
  });

  test('实时推来的消息：锚点之前的丢弃，之后的照常显示', () async {
    final service = _FakeGroupService()..server.addAll([_msg(1), _msg(2)]);
    final notifier = _notifier(service);
    expect(await _idsWhenLoaded(notifier), [1, 2]);
    await notifier.clearHistory();

    notifier.addMessage(_msg(2)); // 例如离线队列回放了清除前的消息
    expect(notifier.state.value, isEmpty);
    notifier.addMessage(_msg(3));
    expect(_ids(notifier), [3]);
    notifier.dispose();
  });

  test('本机和服务端都拿不到消息时清除失败：不写锚点、不动界面', () async {
    final service = _FakeGroupService()..offline = true;
    final notifier = _notifier(service);
    // 断网打开群：加载失败
    for (var i = 0; i < 50 && notifier.state.isLoading; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(notifier.state, isA<AsyncError<List<GroupMessage>>>());

    await expectLater(notifier.clearHistory(), throwsA(anything));
    expect(await _storedAnchor(), isNull);
    notifier.dispose();
  });

  test('锚点按账号区分：同一台设备换账号不继承别人的清除记录', () async {
    final service = _FakeGroupService()..server.addAll([_msg(1), _msg(2)]);
    final notifier = _notifier(service);
    expect(await _idsWhenLoaded(notifier), [1, 2]);
    await notifier.clearHistory();
    notifier.dispose();
    // 同一台设备换成另一个也在群里的账号：它没清过历史，应看到完整记录
    final other = GroupMessagesNotifier(service, _groupId,
        currentUserId: () => 99, sync: groupSync(service, userId: 99));
    expect(await _idsWhenLoaded(other), [1, 2]);
    other.dispose();
  });
}
