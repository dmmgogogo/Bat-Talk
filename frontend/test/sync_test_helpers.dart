// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 消息同步测试共用：内存里的假服务器，按 backend 的规则返回分页和 next_after_id。
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/sync/sync_api.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/services/sync/sync_models.dart';

/// 不带 [after] 取最新的 [limit] 条（新的在前），带 [after] 按 id 升序取其后的。
/// [fresh] 是创建不满 5 秒的 id，next_after_id 不越过它们。
SyncPage<T> pageOf<T>(List<T> rows, int Function(T) idOf,
    {required int limit,
    int? before,
    int? after,
    Set<int> fresh = const {}}) {
  final matched = [
    for (final r in rows)
      if ((after == null || idOf(r) > after) &&
          (before == null || idOf(r) < before))
        r
  ]..sort((a, b) => after == null
      ? idOf(b).compareTo(idOf(a))
      : idOf(a).compareTo(idOf(b)));
  final page = matched.take(limit).toList();
  int? next;
  for (final id in page.map(idOf).toList()..sort()) {
    if (fresh.contains(id)) break;
    next = id;
  }
  return SyncPage(
    messages: page,
    ids: page.map(idOf).toList(),
    hasMore: matched.length > limit,
    nextAfterId: next,
  );
}

/// 事件恒为空的接口；群消息从测试里已有的假 [GroupService] 取。
class GroupServiceSyncApi extends SyncApi {
  GroupServiceSyncApi(this.service);
  final GroupService service;

  @override
  Future<SyncEventPage> events(int? afterId) async => const SyncEventPage(
      events: [], nextAfterId: 0, hasMore: false, minAvailableId: 0);

  @override
  Future<SyncPage<GroupMessage>> groupMessages(
      {required int groupId, required int limit, int? after}) async {
    final rows = await service.getGroupMessages(
        groupId: groupId, limit: limit + 1, afterMessageId: after);
    return pageOf(rows, (m) => m.id, limit: limit, after: after);
  }
}

SyncCoordinator groupSync(GroupService service,
        {int userId = 42, String? prefix}) =>
    SyncCoordinator.test(
      api: GroupServiceSyncApi(service),
      currentAccount: () => 
          (prefix: prefix ?? 'dev_u${userId}_', userId: userId),
    );

/// 完整的假服务器。
class FakeSyncServer extends SyncApi {
  final private = <int, List<Message>>{};
  final groups = <int, List<GroupMessage>>{};
  final eventLog = <SyncEvent>[];

  /// 创建不满 5 秒的消息 id、事件 id
  final fresh = <int>{};
  final freshEvents = <int>{};
  int? minAvailable;

  /// 每次请求的记录，如 `p1 after=5`
  final calls = <String>[];

  /// 每次请求返回之前执行，可以抛异常模拟断网，也可以在途中改动状态。
  Future<void> Function(String call)? onCall;

  Future<void> _record(String call) async {
    calls.add(call);
    await onCall?.call(call);
  }

  @override
  Future<SyncPage<Message>> privateMessages({
    required int conversationId,
    required int contactUserId,
    required int limit,
    int? before,
    int? after,
  }) async {
    // 先取结果再等：模拟响应在路上时服务器又有变化
    final page = pageOf(private[conversationId] ?? const <Message>[], (m) => m.id,
        limit: limit, before: before, after: after, fresh: fresh);
    await _record('p$conversationId '
        '${after != null ? 'after=$after' : before != null ? 'before=$before' : 'latest=$limit'}');
    return page;
  }

  @override
  Future<SyncPage<GroupMessage>> groupMessages(
      {required int groupId, required int limit, int? after}) async {
    final page = pageOf(groups[groupId] ?? const <GroupMessage>[], (m) => m.id,
        limit: limit, after: after, fresh: fresh);
    await _record('g$groupId ${after != null ? 'after=$after' : 'latest=$limit'}');
    return page;
  }

  final markedRead = <List<int>>[];

  @override
  Future<int> markRead(List<int> messageIds) async {
    await _record('read $messageIds');
    markedRead.add(messageIds);
    return messageIds.length;
  }

  void addEvent(int id, String type, Map<String, dynamic> payload) =>
      eventLog.add(SyncEvent(id: id, type: type, payload: payload));

  int get _watermark {
    final old = [
      for (final e in eventLog)
        if (!freshEvents.contains(e.id)) e.id
    ];
    if (old.isNotEmpty) return old.reduce((a, b) => a > b ? a : b);
    return eventLog.isEmpty ? 0 : eventLog.first.id - 1;
  }

  int eventPageLimit = 200;

  @override
  Future<SyncEventPage> events(int? afterId) async {
    final page = pageOf(eventLog, (e) => e.id,
        limit: eventPageLimit, after: afterId ?? 1 << 50, fresh: freshEvents);
    final result = SyncEventPage(
      events: page.messages,
      nextAfterId: page.hasMore ? page.nextAfterId : _watermark,
      hasMore: page.hasMore,
      minAvailableId:
          minAvailable ?? (eventLog.isEmpty ? 0 : eventLog.first.id),
    );
    await _record('events ${afterId ?? 'init'}');
    return result;
  }
}

/// 只在内存里的游标。
class MemorySyncState implements SyncState {
  final values = <String, int>{};

  @override
  int? cursorOf(String key) => values[key];
  @override
  Future<void> advance(String key, int cursor) async => values[key] = cursor;
  @override
  Future<void> initialize(String key, int cursor) async => values[key] = cursor;
  @override
  Iterable<String> get initializedKeys => values.keys;
  @override
  Future<void> reset(Iterable<String> keys) async =>
      keys.toList().forEach(values.remove);
}
