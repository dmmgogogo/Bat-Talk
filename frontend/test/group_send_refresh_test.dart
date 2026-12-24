// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 群聊发送：服务端收下消息之后，刷新列表失败不能当作发送失败。
// 否则群聊页会提示「发送失败」并把内容放回输入框，用户重发就成了重复消息。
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
const _sentId = 101;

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

/// 只替掉网络：拉消息返回固定列表，发消息记次数后返回 [_sentId]
class _FakeGroupService extends GroupService {
  final List<GroupMessage> server = [];
  int sendCalls = 0;

  /// 设置后发送请求失败（服务端没收下）
  bool sendFails = false;

  /// 设置后拉消息失败（模拟发出之后网络抖动）
  bool fetchFails = false;

  /// 服务端收下之后、返回之前执行（用来模拟这期间用户退出群聊页）
  void Function()? onSent;

  @override
  Future<List<GroupMessage>> getGroupMessages({
    required int groupId,
    int limit = 20,
    int offset = 0,
    int? afterMessageId,
  }) async {
    if (fetchFails) throw Exception('network down');
    final sorted = [...server]..sort((a, b) => b.id.compareTo(a.id));
    if (afterMessageId != null) {
      return sorted.where((m) => m.id > afterMessageId).take(limit).toList();
    }
    return sorted.skip(offset).take(limit).toList();
  }

  @override
  Future<int> sendGroupMessage({
    required int groupId,
    required int messageType,
    required String ciphertext,
    required String messageKey,
    String? encryptedMetadata,
  }) async {
    sendCalls++;
    if (sendFails) throw Exception('send failed');
    server.add(_msg(_sentId));
    onSent?.call();
    return _sentId;
  }
}

GroupMessagesNotifier _notifier(_FakeGroupService service) =>
    GroupMessagesNotifier(service, _groupId,
        currentUserId: () => _userId, sync: groupSync(service));

Future<void> _waitLoaded(GroupMessagesNotifier notifier) async {
  for (var i = 0; i < 50; i++) {
    if (notifier.state.hasValue) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('群消息没有加载完成');
}

Future<int> _send(GroupMessagesNotifier notifier) => notifier.sendMessage(
      messageType: 7,
      ciphertext: 'sticker',
      messageKey: 'group-$_groupId-1',
    );

void main() {
  late Directory hiveDir;

  setUp(() async {
    hiveDir = await Directory.systemTemp.createTemp('bat_talk_group_send');
    Hive.init(hiveDir.path);
  });

  tearDown(() async {
    await Hive.close();
    await hiveDir.delete(recursive: true);
  });

  test('发出后列表里出现刚发的消息', () async {
    final service = _FakeGroupService()..server.add(_msg(1));
    final notifier = _notifier(service);
    await _waitLoaded(notifier);

    expect(await _send(notifier), _sentId);
    expect(notifier.state.value!.map((m) => m.id), [_sentId, 1]);
    notifier.dispose();
  });

  test('新群本地没有缓存，发出后拉取失败：仍返回 id、只发一次，列表不变成「加载失败」', () async {
    final service = _FakeGroupService();
    final notifier = _notifier(service);
    await _waitLoaded(notifier);
    expect(notifier.state.value, isEmpty);

    service.fetchFails = true;
    expect(await _send(notifier), _sentId);
    expect(service.sendCalls, 1);
    expect(notifier.state, isA<AsyncData<List<GroupMessage>>>());

    // 网络恢复后照常同步到刚发的消息
    service.fetchFails = false;
    await notifier.syncNewMessages();
    expect(notifier.state.value!.map((m) => m.id), [_sentId]);
    notifier.dispose();
  });

  test('发出后立刻退出群聊页（notifier 已销毁）：发送不算失败', () async {
    final service = _FakeGroupService()..server.add(_msg(1));
    final notifier = _notifier(service);
    await _waitLoaded(notifier);

    // 服务端收下之后页面关闭，autoDispose 把 notifier 销毁，刷新时给 state 赋值会抛 StateError
    service.onSent = notifier.dispose;
    await expectLater(_send(notifier), completion(_sentId));
    expect(service.sendCalls, 1);
  });

  test('服务端没收下：照常抛异常，由调用方提示发送失败', () async {
    final service = _FakeGroupService()
      ..server.add(_msg(1))
      ..sendFails = true;
    final notifier = _notifier(service);
    await _waitLoaded(notifier);

    await expectLater(_send(notifier), throwsA(isA<Exception>()));
    expect(notifier.state.value!.map((m) => m.id), [1]);
    notifier.dispose();
  });
}
