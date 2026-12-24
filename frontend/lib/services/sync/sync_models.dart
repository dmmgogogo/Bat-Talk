// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 消息和事件同步用到的数据类型和接口（docs/multi-device-implementation.md 3.1、3.5、3.6）。
library;

/// 一次同步属于哪个账号。[prefix] 带环境，与本机密钥的前缀相同（如 `prod_u1_`）。
typedef SyncAccount = ({String prefix, int userId});

/// 当前不能同步：没登录、身份只读或设备待授权。
class SyncUnavailableException implements Exception {
  const SyncUnavailableException();
  @override
  String toString() => '当前不能同步';
}

/// 同步途中登出、换账号或变成只读，已中止，之后不再写入任何数据。
class SyncAbortedException implements Exception {
  const SyncAbortedException();
  @override
  String toString() => '同步已中止';
}

/// 一页消息。
class SyncPage<T> {
  const SyncPage({
    required this.messages,
    required this.ids,
    required this.hasMore,
    required this.nextAfterId,
  });

  /// 可以显示的消息，重放的已去掉。
  final List<T> messages;

  /// 服务器这一页返回的全部 id，包括被当作重放丢弃的：翻页和对账都要用它。
  final List<int> ids;

  final bool hasMore;

  /// 可以保存的游标，见规格 3.1；没有就不能推进。
  final int? nextAfterId;

  int? get minId => ids.isEmpty ? null : ids.reduce((a, b) => a < b ? a : b);
  int? get maxId => ids.isEmpty ? null : ids.reduce((a, b) => a > b ? a : b);
}

/// 一条同步事件。
class SyncEvent {
  const SyncEvent({required this.id, required this.type, required this.payload});

  final int id;
  final String type;
  final Map<String, dynamic> payload;

  int? intOf(String key) => asInt(payload[key]);

  List<int> intsOf(String key) => [
        if (payload[key] case final List list)
          for (final v in list)
            if (asInt(v) case final id?) id
      ];

  static int? asInt(Object? v) =>
      v is num ? v.toInt() : (v is String ? int.tryParse(v) : null);
}

/// 一页同步事件。
class SyncEventPage {
  const SyncEventPage({
    required this.events,
    required this.nextAfterId,
    required this.hasMore,
    required this.minAvailableId,
  });

  final List<SyncEvent> events;
  final int? nextAfterId;
  final bool hasMore;

  /// 服务器上现存的最小事件 id，表为空时为 0。
  final int minAvailableId;
}

/// 按服务器 id 拉一个会话的消息。
abstract class MessageFetcher<T> {
  /// 最近的 [limit] 条；[before] 不为空时取比它更早的。
  Future<SyncPage<T>> latest(int limit, {int? before});

  /// id 大于 [afterId] 的，按 id 升序。
  Future<SyncPage<T>> after(int afterId, int limit);
}

/// 一个会话在本机的消息列表。
abstract class MessageStore<T> {
  Future<List<T>> read();

  /// 用 [change] 的结果替换列表，写盘完成才返回，失败抛异常。
  /// 调用 [change] 到写入之间没有 await。
  Future<void> update(List<T> Function(List<T> current) change);
}

/// 本机保存的同步游标（一个账号的）。游标可以是 0，是否初始化过看 [cursorOf] 是不是 null。
abstract class SyncState {
  /// 已初始化时返回游标，没有初始化返回 null。
  int? cursorOf(String key);
  Future<void> advance(String key, int cursor);

  /// 写入游标和初始化标记。
  Future<void> initialize(String key, int cursor);
  Iterable<String> get initializedKeys;

  /// 删除游标和初始化标记。
  Future<void> reset(Iterable<String> keys);
}

const String eventCursorKey = 'ev';
String privateCursorKey(int conversationId) => 'pc_$conversationId';
String groupCursorKey(int groupId) => 'gc_$groupId';
