// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/group_model.dart';
import '../services/auth_service.dart';
import '../services/device_identity.dart';
import '../services/group_service.dart';
import '../services/local_store.dart';
import '../services/message_cache_service.dart';
import '../services/message_id_ledger.dart';
import '../services/signal_protocol_service.dart';
import '../services/sync/message_rules.dart';
import '../services/sync/sync_coordinator.dart';
import '../services/sync/sync_models.dart';
import '../utils/exceptions.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import 'message_provider.dart' show syncCoordinatorProvider;

// GroupService 实例
final groupServiceProvider = Provider((ref) => GroupService());

/// 群组未读消息数 Provider（group_id -> unread_count）。首页一直监听着；
/// autoDispose 让换账号后清空，不把上一个账号的未读算进角标。
final groupUnreadProvider =
    StateNotifierProvider.autoDispose<GroupUnreadNotifier, Map<int, int>>((ref) {
  return GroupUnreadNotifier();
});

class GroupUnreadNotifier extends StateNotifier<Map<int, int>> {
  GroupUnreadNotifier() : super({});

  /// 推来的未读消息 id：另一台设备读过之后按 id 扣，同一条推送也只算一次。
  final _ids = <int, Set<int>>{};

  void _removeWhere(int groupId, bool Function(int id) test) {
    final ids = _ids[groupId];
    if (ids == null) return;
    final before = ids.length;
    ids.removeWhere(test);
    final removed = before - ids.length;
    if (removed == 0) return;
    final left = (state[groupId] ?? 0) - removed;
    state = {...state, groupId: left < 0 ? 0 : left};
  }

  /// 群消息在另一台设备上读过了
  void markRead(int groupId, {int? upToId, int? messageId}) => _removeWhere(
      groupId, (id) => id == messageId || (upToId != null && id <= upToId));

  Map<int, Set<int>> snapshot() =>
      {for (final e in _ids.entries) e.key: {...e.value}};

  /// [counted] 里的已经算在刚拉回来的群列表未读数里，不能再加一次
  void absorb(Map<int, Set<int>> counted) => counted
      .forEach((groupId, ids) => _removeWhere(groupId, ids.contains));

  /// 增加某群组未读数
  void increment(int groupId, {int messageId = 0}) {
    if (messageId > 0 && !(_ids[groupId] ??= {}).add(messageId)) return;
    final current = state[groupId] ?? 0;
    state = {...state, groupId: current + 1};
  }

  /// 清除某群组未读数
  void clear(int groupId) {
    _ids.remove(groupId);
    if (state.containsKey(groupId)) {
      state = {...state, groupId: 0};
    }
  }

  /// 获取总未读数
  int get totalUnread => state.values.fold(0, (sum, v) => sum + v);
}

/// 群组最近活跃时间（group_id -> 本机看到的最后一条聊天消息时间）
///
/// 群列表接口只在加载时给出 last_message_at；之后收到/发出的消息记在这里，
/// 群列表据此实时把最活跃的群排到上面，不用重新拉接口。
final groupActivityProvider =
    StateNotifierProvider<GroupActivityNotifier, Map<int, DateTime>>((ref) {
  return GroupActivityNotifier();
});

class GroupActivityNotifier extends StateNotifier<Map<int, DateTime>> {
  GroupActivityNotifier() : super({});

  /// 记一次活跃；只往后挪，乱序到达的旧消息不会把时间改早
  void touch(int groupId, DateTime at) {
    final current = state[groupId];
    if (current != null && !at.isAfter(current)) return;
    state = {...state, groupId: at};
  }
}

/// 本机静音的群（只在这台手机生效：不响提示音、未读不计入底栏角标，离线推送照常）。
final groupMuteProvider =
    StateNotifierProvider.autoDispose<LocalGroupSetNotifier, Set<int>>((ref) {
  return LocalGroupSetNotifier('muted_groups');
});

/// 收到了群密钥、但还要用户决定是否信任分发者的群。只在内存里，用来在群列表上标记；
/// autoDispose 让换账号后清空。
final groupKeyNeedsTrustProvider =
    StateProvider.autoDispose<Set<int>>((ref) => const {});

/// 更新 [groupKeyNeedsTrustProvider]。
void markGroupKeyNeedsTrust(WidgetRef ref, int groupId, bool needsTrust) {
  final notifier = ref.read(groupKeyNeedsTrustProvider.notifier);
  if (notifier.state.contains(groupId) == needsTrust) return;
  notifier.state = {
    for (final id in notifier.state)
      if (id != groupId) id,
    if (needsTrust) groupId,
  };
}

/// 群 id → 最近一次没领到群密钥的原因（文案的键），领到了就去掉。只在内存里，
/// 聊天列表的预览用它说明为什么解不开。
final groupKeyIssueProvider =
    StateProvider.autoDispose<Map<int, String>>((ref) => const {});

/// 更新 [groupKeyIssueProvider]，[issue] 为 null 表示没有问题。
void noteGroupKeyIssue(WidgetRef ref, int groupId, String? issue) {
  final notifier = ref.read(groupKeyIssueProvider.notifier);
  if (notifier.state[groupId] == issue) return;
  notifier.state = {
    for (final e in notifier.state.entries)
      if (e.key != groupId) e.key: e.value,
    if (issue != null) groupId: issue,
  };
}

/// 密钥与本机另一个群相同、停止发送的群，用来在群列表上标记。
final groupKeyConflictProvider = Provider.autoDispose<Set<int>>((ref) {
  final signal = SignalProtocolService();
  final sub =
      signal.groupKeyConflictChanges.listen((_) => ref.invalidateSelf());
  ref.onDispose(sub.cancel);
  return signal.groupKeyConflicts;
});

/// 本机置顶的群（只在这台手机生效），群列表里排在最上面。
final groupPinProvider =
    StateNotifierProvider.autoDispose<LocalGroupSetNotifier, Set<int>>((ref) {
  return LocalGroupSetNotifier('pinned_groups');
});

/// 本机保存的一组群 id（静音、置顶共用）。
///
/// 存在 chat_local_state，键带用户 id，同一台设备换账号不串；autoDispose 让换账号后重新读取。
class LocalGroupSetNotifier extends StateNotifier<Set<int>> {
  static const String _box = 'chat_local_state';
  final String _prefix;
  final int? _userId;

  LocalGroupSetNotifier(this._prefix, {int? userId})
      : _userId = userId ?? AuthService().getCurrentUserId(),
        super(const {}) {
    _load();
  }

  String? get _key => _userId == null ? null : '${_prefix}_$_userId';

  /// 读盘完成前用户已经切换过：以内存为准，不再用盘上的旧值覆盖
  bool _changed = false;

  Future<void> _load() async {
    final key = _key;
    if (key == null) return;
    try {
      final v = (await LocalStore.openBox(_box)).get(key);
      if (v is List && mounted && !_changed) {
        state = v.whereType<int>().toSet();
      }
    } catch (e) {
      debugPrint('读取本机群设置失败($_prefix): $e');
    }
  }

  /// 切换；先改内存（界面立刻生效），再落盘
  Future<void> toggle(int groupId) async {
    _changed = true;
    final next = {...state};
    if (!next.remove(groupId)) next.add(groupId);
    state = next;
    final key = _key;
    if (key == null) return;
    try {
      await (await LocalStore.openBox(_box)).put(key, next.toList());
    } catch (e) {
      debugPrint('保存本机群设置失败($_prefix): $e');
    }
  }
}

// 群组列表 Provider
final groupListProvider = StateNotifierProvider.autoDispose<GroupListNotifier, AsyncValue<List<Group>>>((ref) {
  return GroupListNotifier(ref.watch(groupServiceProvider),
      unread: ref.watch(groupUnreadProvider.notifier));
});

class GroupListNotifier extends StateNotifier<AsyncValue<List<Group>>> {
  final GroupService _groupService;

  final GroupUnreadNotifier? _unread;

  GroupListNotifier(this._groupService, {GroupUnreadNotifier? unread})
      : _unread = unread,
        super(const AsyncValue.loading()) {
    loadGroups();
  }

  /// 加载群组列表
  Future<void> loadGroups() async {
    state = const AsyncValue.loading();
    try {
      await _fetch();
    } catch (e, stack) {
      if (mounted) state = AsyncValue.error(e, stack);
    }
  }

  Future<void> _fetch() async {
    final counted = _unread?.snapshot();
    final groups = AuthSession.isPending
        ? await _localGroups()
        : await _groupService.getUserGroups();
    if (!mounted) return;
    state = AsyncValue.data(groups);
    if (counted != null) _unread?.absorb(counted);
  }

  /// 待授权时列出本机有缓存的群，同 ConversationsNotifier 的私聊。
  Future<List<Group>> _localGroups() async {
    final label = AppText(AppLanguageNotifier.currentLanguage())
        .t('local_history_group');
    return [
      for (final id in await MessageCacheService().cachedGroupIds())
        Group(
          id: id,
          groupName: '$label $id',
          ownerId: 0,
          memberCount: 0,
          maxMembers: 0,
          isPrivate: true,
          createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        ),
    ];
  }

  /// 刷新但不显示加载状态（同步时用）。失败时保留原来的列表并抛异常。
  Future<void> refreshQuietly() async {
    try {
      await _fetch();
    } catch (e, stack) {
      if (mounted && state is! AsyncData) state = AsyncValue.error(e, stack);
      rethrow;
    }
  }

  /// 刷新群组列表
  Future<void> refresh() async {
    await loadGroups();
  }

  /// 本地立即清零指定群组的未读数（不请求 API）
  void clearUnreadCount(int groupId) {
    final current = state;
    if (current is AsyncData<List<Group>>) {
      final updated = current.value.map((g) {
        if (g.id == groupId) {
          return g.copyWith(unreadCount: 0);
        }
        return g;
      }).toList();
      state = AsyncValue.data(updated);
    }
  }

  /// 创建群组
  Future<int> createGroup({
    required String groupName,
    String? description,
    String? avatar,
    bool isPrivate = false,
  }) async {
    try {
      final groupId = await _groupService.createGroup(
        groupName: groupName,
        description: description,
        avatar: avatar,
        isPrivate: isPrivate,
      );
      await loadGroups();
      return groupId;
    } catch (e) {
      rethrow;
    }
  }

  /// 退出群组。接连退几个时 [refresh] 传 false，最后自己刷新一次。
  Future<void> leaveGroup(int groupId, {bool refresh = true}) async {
    try {
      await _groupService.leaveGroup(groupId);
      if (refresh) await loadGroups();
    } catch (e) {
      rethrow;
    }
  }

  /// 删除群组
  Future<void> deleteGroup(int groupId) async {
    try {
      await _groupService.deleteGroup(groupId);
      await loadGroups();
    } catch (e) {
      rethrow;
    }
  }
}

// 群组详情 Provider
final groupDetailProvider = FutureProvider.autoDispose.family<Group, int>((ref, groupId) async {
  final groupService = ref.watch(groupServiceProvider);
  return await groupService.getGroup(groupId);
});

// 群组成员列表 Provider
final groupMembersProvider = FutureProvider.autoDispose.family<List<GroupMember>, int>((ref, groupId) async {
  final groupService = ref.watch(groupServiceProvider);
  return await groupService.getGroupMembers(groupId);
});

// 群组消息列表 Provider
final groupMessagesProvider = StateNotifierProvider.autoDispose.family<GroupMessagesNotifier, AsyncValue<List<GroupMessage>>, int>(
  (ref, groupId) {
    return GroupMessagesNotifier(
      ref.watch(groupServiceProvider),
      groupId,
      onSent: () => ref
          .read(groupActivityProvider.notifier)
          .touch(groupId, DateTime.now()),
      sync: ref.watch(syncCoordinatorProvider),
    );
  },
);

class GroupMessagesNotifier extends StateNotifier<AsyncValue<List<GroupMessage>>> {
  final GroupService _groupService;
  final int groupId;
  final MessageCacheService _cache;
  final SyncCoordinator _sync;
  static const _rules = GroupMessageRules();

  /// 打开期间这个群的列表归本类管，同步的结果都经过它。
  late final LiveMessages<GroupMessage> _live = LiveMessages(
    current: () => _currentMessages,
    replace: _replaceFromSync,
  );

  /// 「清除历史记录」的锚点：服务端 id 不超过它的消息在本机不再显示，只影响自己（参照 Telegram）。
  /// 和置顶/归档等本机状态一样放 chat_local_state，键带用户 id，同一台设备换账号不串；
  /// 每次加载时现读，不靠页面传进来（provider 是 autoDispose，前后两个实例要看到同一个锚点）。
  static const String _localStateBox = 'chat_local_state';
  int _clearedBefore = 0;

  /// 取当前登录用户 id；默认走 AuthService，测试可注入（AuthService 构造会订阅推送通道）
  final int? Function() _currentUserId;

  /// 自己的消息发送成功后回调（群列表据此把该群排到上面）
  final void Function()? _onSent;

  GroupMessagesNotifier(this._groupService, this.groupId,
      {int? Function()? currentUserId,
      void Function()? onSent,
      SyncCoordinator? sync})
      : _onSent = onSent,
        _sync = sync ?? SyncCoordinator(),
        _cache = MessageCacheService(
            account: (sync ?? SyncCoordinator()).currentAccount()?.prefix),
        _currentUserId = currentUserId ?? (() => AuthService().getCurrentUserId()),
        super(const AsyncValue.loading()) {
    _loadWithCache();
  }

  @override
  void dispose() {
    _sync.detach(_live);
    super.dispose();
  }

  String? get _clearedKey {
    final uid = _currentUserId();
    return uid == null ? null : 'group_cleared_before_${uid}_$groupId';
  }

  Future<void> _loadClearedBefore() async {
    final key = _clearedKey;
    if (key == null) return;
    final v = (await LocalStore.openBox(_localStateBox)).get(key);
    if (v is int && v > _clearedBefore) _clearedBefore = v;
  }

  List<GroupMessage> get _currentMessages {
    final s = state;
    return s is AsyncData<List<GroupMessage>> ? s.value : const [];
  }

  /// 最大服务端 id，只用来定清除历史的锚点，不能当同步游标；本地占位通知是负 id，不参与。
  static int _maxServerId(Iterable<GroupMessage> messages) {
    var maxId = 0;
    for (final m in messages) {
      final id = serverMessageId(m.id) ?? 0;
      if (id > maxId) maxId = id;
    }
    return maxId;
  }

  /// 去掉锚点之前（含）的服务端消息；本地占位通知（id ≤ 0）不受影响。
  List<GroupMessage> _visible(List<GroupMessage> messages) {
    if (_clearedBefore <= 0) return messages;
    return messages.where((m) => m.id <= 0 || m.id > _clearedBefore).toList();
  }

  /// 清除历史记录，只清自己这边，其他成员不受影响。锚点取服务端最新一条消息的 id：
  /// 离线期间别人发了、本机还没同步到的消息也在锚点之内，不会清完一进群又冒出来。
  /// 拿不到服务端最新一条（失败或 8 秒超时）时退回本机已有的最大 id；
  /// 两边都拿不到就抛错，不改锚点、不清缓存，由调用方提示失败。
  Future<void> clearHistory() async {
    final key = _clearedKey;
    if (key == null) throw StateError('未登录，无法清除历史记录');
    var anchor = _maxServerId(_currentMessages);
    var serverChecked = false;
    try {
      final latest = await _groupService
          .getGroupMessages(groupId: groupId, limit: 1)
          .timeout(const Duration(seconds: 8));
      serverChecked = true;
      final serverMax = _maxServerId(latest);
      if (serverMax > anchor) anchor = serverMax;
    } catch (e) {
      debugPrint('获取最新群消息失败，按本机已有消息清除: $e');
    }
    if (anchor == 0) {
      if (serverChecked) return; // 服务端确认群里没有消息，没有可清的
      throw NetworkException('无法获取群消息，清除失败');
    }
    final box = await LocalStore.openBox(_localStateBox);
    // 只升不降：别的实例刚写入的更大锚点不能被覆盖回去
    final stored = box.get(key);
    if (stored is int && stored > anchor) anchor = stored;
    await box.put(key, anchor);
    if (anchor > _clearedBefore) _clearedBefore = anchor;
    // 等待期间实时推来的新消息（id 大于锚点）保留，其余清掉
    final remaining = _visible(_currentMessages);
    await _cache.saveGroupMessages(
        groupId, remaining.map((m) => m.toJson()).toList());
    if (mounted) state = AsyncValue.data(remaining);
  }

  Future<void> _loadWithCache() async {
    try {
      await _loadClearedBefore();
    } catch (e) {
      debugPrint('读取群聊清除记录失败: $e');
    }
    try {
      await _cache.loadGroup(groupId, (cached) {
        if (!mounted) return;
        // 清过历史、本地又没有缓存时直接显示空列表，免得闪 loading
        if (cached.isNotEmpty || _clearedBefore > 0) {
          state = AsyncValue.data(_visible(
              _rules.merge(const [], cached.map(GroupMessage.fromJson))));
        }
        _sync.attachGroup(groupId, _live);
      });
    } catch (e) {
      debugPrint('读取群聊缓存异常: $e');
      if (!mounted) return;
      _sync.attachGroup(groupId, _live);
    }
    await loadMessages();
  }

  /// 只拉增量，不对账（自己发送之后用）。
  Future<void> syncNewMessages() => _syncMessages(reconcile: false);

  /// 增量同步。已有列表时失败只记日志，列表不变。
  Future<void> _syncMessages({required bool reconcile}) async {
    if (!mounted) return;
    if (state is AsyncError) state = const AsyncValue.loading();
    try {
      await _sync.syncGroup(groupId, reconcile: reconcile);
      if (mounted && state is! AsyncData) state = const AsyncValue.data([]);
    } on SyncUnavailableException {
      // 身份只读或待授权：只看本机历史
      if (mounted && state is! AsyncData) state = const AsyncValue.data([]);
    } catch (e, stack) {
      debugPrint('增量同步群聊消息失败: $e');
      if (mounted && state is! AsyncData) state = AsyncValue.error(e, stack);
    }
  }

  /// 写盘失败要抛出去，同步才不会推进游标。
  Future<void> _replaceFromSync(List<GroupMessage> messages) {
    // 过一遍锚点：同步途中用户清除了历史时，这批里锚点之前的消息不能写回去
    final visible = _visible(messages);
    state = AsyncValue.data(visible);
    return _cache.updateGroupMessages(
        groupId, (_) => [for (final m in visible) m.toJson()]);
  }

  void _persistToCache(List<GroupMessage> messages) {
    final jsonList = messages.map((m) => m.toJson()).toList();
    _cache.saveGroupMessages(groupId, jsonList);
  }

  /// 增量同步并对账。
  Future<void> loadMessages() => _syncMessages(reconcile: true);

  /// 发送消息。发送失败才抛异常；服务端收下之后的刷新失败只记日志，
  /// 否则调用方会提示「发送失败」，用户重发就成了重复消息。
  /// 列表已加载时只做增量同步：失败保留现有列表，不会像整页重载那样把列表换成「加载失败」。
  Future<int> sendMessage({
    required int messageType,
    required String ciphertext,
    required String messageKey,
    String? encryptedMetadata,
  }) async {
    final messageId = await _groupService.sendGroupMessage(
      groupId: groupId,
      messageType: messageType,
      ciphertext: ciphertext,
      messageKey: messageKey,
      encryptedMetadata: encryptedMetadata,
    );

    try {
      _onSent?.call();
      if (state is AsyncData<List<GroupMessage>>) {
        await syncNewMessages();
      } else {
        await loadMessages();
      }
    } catch (e) {
      debugPrint('群消息已发出，刷新列表失败: $e');
    }
    return messageId;
  }

  /// 撤回消息
  Future<void> recallMessage(int messageId) async {
    try {
      await _groupService.recallGroupMessage(
        groupId: groupId,
        messageId: messageId,
      );
      if (!mounted) return;
      state.whenData((messages) {
        final kept = [
          for (final m in messages)
            if (m.id != messageId) m
        ];
        state = AsyncValue.data(kept);
        _persistToCache(kept);
      });
      _sync.requestEvents();
    } catch (e) {
      rethrow;
    }
  }

  /// 标记消息已读
  Future<void> markAsRead(int messageId) async {
    try {
      await _groupService.markGroupMessageAsRead(
        groupId: groupId,
        messageId: messageId,
      );
    } catch (e) {
      rethrow;
    }
  }

  /// 添加一条新消息（WebSocket 实时推送用）
  void addMessage(GroupMessage message) {
    // 清除历史之前的消息（例如离线队列回放）不再显示
    if (message.id > 0 && message.id <= _clearedBefore) return;
    state.whenData((currentMessages) {
      final exists = currentMessages.any((m) =>
          m.messageKey == message.messageKey ||
          (message.id > 0 && m.id == message.id));
      if (!exists) {
        final updated = _rules.merge(currentMessages, [message]);
        state = AsyncValue.data(updated);
        _persistToCache(updated);
      }
    });
  }

  /// 刷新
  Future<void> refresh() async {
    await loadMessages();
  }
}
