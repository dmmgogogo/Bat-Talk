// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/sync/sync_state_store.dart';

import 'sync_test_helpers.dart';

/// 模拟修复后后端语义的假服务：id 升序、id > after_message_id、每批最多 limit 条。
class FakeGroupService extends GroupService {
  final List<GroupMessage> server;
  final List<int?> afterMessageIdCalls = [];

  FakeGroupService(this.server);

  @override
  Future<List<GroupMessage>> getGroupMessages({
    required int groupId,
    int limit = 20,
    int offset = 0,
    int? afterMessageId,
  }) async {
    afterMessageIdCalls.add(afterMessageId);
    if (afterMessageId != null) {
      final list = server.where((m) => m.id > afterMessageId).toList()
        ..sort((a, b) => a.id.compareTo(b.id));
      return list.take(limit).toList();
    }
    final list = [...server]..sort((a, b) => b.id.compareTo(a.id));
    return list.take(limit).toList();
  }
}

GroupMessage msg(int id, int groupId, {int? sentAtSec}) {
  return GroupMessage(
    id: id,
    groupId: groupId,
    fromUserId: 1,
    fromUsername: 'alice',
    messageType: 1,
    ciphertext: 'cipher-$id',
    messageKey: 'key-$id',
    isRecalled: false,
    sentAt: DateTime.fromMillisecondsSinceEpoch((sentAtSec ?? (1700000000 + id)) * 1000),
  );
}

/// 服务端系统通知（真实自增 id，随消息表下发）
GroupMessage sysNotice(int id, int groupId, {int? sentAtSec}) {
  return GroupMessage(
    id: id,
    groupId: groupId,
    fromUserId: 0,
    fromUsername: '',
    messageType: 6,
    ciphertext: '',
    messageKey: 'sys-key-$id',
    isRecalled: false,
    sentAt: DateTime.fromMillisecondsSinceEpoch((sentAtSec ?? (1700000000 + id)) * 1000),
    systemNotice: '{"type":"member_joined"}',
  );
}

Future<void> pumpUntil(bool Function() cond,
    {Duration timeout = const Duration(seconds: 3)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) return;
    await Future.delayed(const Duration(milliseconds: 20));
  }
}

/// 这个群已经初始化过，游标是 [cursor]
Future<void> initialized(int groupId, int cursor) async {
  final state = await HiveSyncState.open((prefix: 'dev_u42_', userId: 42));
  await state.initialize('ev', 0);
  await state.initialize('gc_$groupId', cursor);
}

void main() {
  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('bat_talk_hive_test');
    Hive.init(dir.path);
    MessageCacheService.debugAccount = 'dev_u42_';
  });

  test('断线期间新增超过单批上限时，增量同步应循环续拉直到补齐', () async {
    const gid = 901;
    // 本地缓存只有 id=1，服务器新增 id=2..121（120 条 > 单批 50）
    await MessageCacheService().saveGroupMessages(gid, [msg(1, gid).toJson()]);
    await initialized(gid, 1);
    final fake = FakeGroupService([for (var i = 2; i <= 121; i++) msg(i, gid)]);

    final container = ProviderContainer(
      overrides: [
        groupServiceProvider.overrideWithValue(fake),
        syncCoordinatorProvider.overrideWithValue(groupSync(fake)),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(groupMessagesProvider(gid), (_, __) {});
    addTearDown(sub.close);

    await pumpUntil(() {
      final s = container.read(groupMessagesProvider(gid));
      return s is AsyncData<List<GroupMessage>> && s.value.length >= 121;
    });

    final s = container.read(groupMessagesProvider(gid));
    expect(s, isA<AsyncData<List<GroupMessage>>>());
    final ids = (s as AsyncData<List<GroupMessage>>)
        .value
        .map((m) => m.id)
        .toSet();
    final missing = [for (var i = 1; i <= 121; i++) i]
        .where((i) => !ids.contains(i))
        .toList();
    expect(missing, isEmpty, reason: '增量同步漏掉了消息（用户感知为丢消息）: $missing');
  });

  test('服务端系统通知不应随每次同步重复累积，本地负 id 通知不受影响', () async {
    const gid = 903;
    // 缓存：真实消息 id=2 + 一条本地占位通知（负 id）
    await MessageCacheService().saveGroupMessages(gid, [
      msg(2, gid).toJson(),
      sysNotice(-100, gid).toJson(),
    ]);
    await initialized(gid, 2);
    // 服务器：新消息 id=3 + 服务端系统通知 id=4（群里最后一条是系统通知的常见场景）
    final fake = FakeGroupService([msg(2, gid), msg(3, gid), sysNotice(4, gid)]);

    Future<void> openOnce() async {
      final container = ProviderContainer(
        overrides: [
        groupServiceProvider.overrideWithValue(fake),
        syncCoordinatorProvider.overrideWithValue(groupSync(fake)),
      ],
      );
      final sub = container.listen(groupMessagesProvider(gid), (_, __) {});
      await pumpUntil(() {
        final s = container.read(groupMessagesProvider(gid));
        return s is AsyncData<List<GroupMessage>> && s.value.length >= 4;
      });
      // 留时间让本次 _syncNewMessages 完成合并与缓存写入
      await Future.delayed(const Duration(milliseconds: 100));
      sub.close();
      container.dispose();
    }

    // 两次进入群聊：每次都会从"非系统消息最大 id"同步，旧逻辑会把 id=4 的系统通知重复拉入
    await openOnce();
    await openOnce();

    final cached = await MessageCacheService().getGroupMessages(gid);
    final sysCopies = cached.where((j) => j['id'] == 4).length;
    expect(sysCopies, 1, reason: '服务端系统通知在缓存中出现 $sysCopies 次，应恰好 1 次');
    final localCopies = cached.where((j) => j['id'] == -100).length;
    expect(localCopies, 1, reason: '本地占位通知应保留恰好 1 次');
  });

  test('增量同步用保存的游标，不看本地有哪些消息', () async {
    const gid = 902;
    // 本地最大 id 是 7（例如自己刚发的），游标只到 5：中间的 6 还没拉到
    await initialized(gid, 5);
    await MessageCacheService().saveGroupMessages(gid, [
      msg(5, gid, sentAtSec: 1700000100).toJson(),
      msg(7, gid, sentAtSec: 1700000000).toJson(),
    ]);
    final fake = FakeGroupService([msg(5, gid), msg(6, gid), msg(7, gid)]);

    final container = ProviderContainer(
      overrides: [
        groupServiceProvider.overrideWithValue(fake),
        syncCoordinatorProvider.overrideWithValue(groupSync(fake)),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(groupMessagesProvider(gid), (_, __) {});
    addTearDown(sub.close);

    await pumpUntil(() => fake.afterMessageIdCalls.isNotEmpty);

    expect(fake.afterMessageIdCalls, isNotEmpty, reason: '应触发增量同步');
    expect(fake.afterMessageIdCalls.first, 5, reason: '用本地最大 id=7 会永久漏掉 6');
  });
}
