import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import '../models/group_model.dart';
import '../services/auth_service.dart';
import '../services/group_service.dart';
import '../services/message_cache_service.dart';
import '../services/signal_protocol_service.dart';

// GroupService 实例
final groupServiceProvider = Provider((ref) => GroupService());

/// 群组未读消息数 Provider（group_id -> unread_count）
final groupUnreadProvider = StateNotifierProvider<GroupUnreadNotifier, Map<int, int>>((ref) {
  return GroupUnreadNotifier();
});

class GroupUnreadNotifier extends StateNotifier<Map<int, int>> {
  GroupUnreadNotifier() : super({});

  /// 增加某群组未读数
  void increment(int groupId) {
    final current = state[groupId] ?? 0;
    state = {...state, groupId: current + 1};
  }

  /// 清除某群组未读数
  void clear(int groupId) {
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
      final v = (await Hive.openBox(_box)).get(key);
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
      await (await Hive.openBox(_box)).put(key, next.toList());
    } catch (e) {
      debugPrint('保存本机群设置失败($_prefix): $e');
    }
  }
}

// 群组列表 Provider
final groupListProvider = StateNotifierProvider.autoDispose<GroupListNotifier, AsyncValue<List<Group>>>((ref) {
  return GroupListNotifier(ref.watch(groupServiceProvider));
});

class GroupListNotifier extends StateNotifier<AsyncValue<List<Group>>> {
  final GroupService _groupService;

  GroupListNotifier(this._groupService) : super(const AsyncValue.loading()) {
    loadGroups();
  }

  /// 加载群组列表
  Future<void> loadGroups() async {
    state = const AsyncValue.loading();
    try {
      final groups = await _groupService.getUserGroups();
      state = AsyncValue.data(groups);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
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

  /// 加入群组（通过 groupId）
  Future<void> joinGroup(int groupId, {String? inviteCode}) async {
    try {
      await _groupService.joinGroup(
        groupId: groupId,
        inviteCode: inviteCode,
      );
      await loadGroups();
    } catch (e) {
      rethrow;
    }
  }

  /// 通过邀请码加入群组
  Future<void> joinGroupByInviteCode(String inviteCode) async {
    try {
      await _groupService.joinGroupByInviteCode(inviteCode: inviteCode);
      await loadGroups();
    } catch (e) {
      rethrow;
    }
  }

  /// 退出群组
  Future<void> leaveGroup(int groupId) async {
    try {
      await _groupService.leaveGroup(groupId);
      await loadGroups();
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
    );
  },
);

class GroupMessagesNotifier extends StateNotifier<AsyncValue<List<GroupMessage>>> {
  final GroupService _groupService;
  final int groupId;
  final _cache = MessageCacheService();
  bool _syncing = false;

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
      {int? Function()? currentUserId, void Function()? onSent})
      : _onSent = onSent,
        _currentUserId = currentUserId ?? (() => AuthService().getCurrentUserId()),
        super(const AsyncValue.loading()) {
    _loadWithCache();
  }

  String? get _clearedKey {
    final uid = _currentUserId();
    return uid == null ? null : 'group_cleared_before_${uid}_$groupId';
  }

  Future<void> _loadClearedBefore() async {
    final key = _clearedKey;
    if (key == null) return;
    final v = (await Hive.openBox(_localStateBox)).get(key);
    if (v is int && v > _clearedBefore) _clearedBefore = v;
  }

  List<GroupMessage> get _currentMessages {
    final s = state;
    return s is AsyncData<List<GroupMessage>> ? s.value : const [];
  }

  /// 本地最大服务端 id；本地占位通知是负 id，不参与。
  static int _maxServerId(Iterable<GroupMessage> messages) {
    var maxId = 0;
    for (final m in messages) {
      if (m.id > maxId) maxId = m.id;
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
      throw Exception('无法获取群消息，清除失败');
    }
    final box = await Hive.openBox(_localStateBox);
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
      final cached = await _cache.getGroupMessages(groupId);
      if (cached.isNotEmpty) {
        final messages =
            _visible(cached.map((j) => GroupMessage.fromJson(j)).toList());
        messages.sort((a, b) => b.sentAt.compareTo(a.sentAt));
        state = AsyncValue.data(messages);
        _syncNewMessages();
      } else if (_clearedBefore > 0) {
        // 清过历史、本地又没有缓存：只补锚点之后的新消息，别整页拉回来再全部滤掉（也免得闪 loading）
        state = const AsyncValue.data([]);
        _syncNewMessages();
      } else {
        await _fullLoad();
      }
    } catch (e) {
      debugPrint('读取群聊缓存异常: $e');
      try {
        await _fullLoad();
      } catch (e2, s2) {
        state = AsyncValue.error(e2, s2);
      }
    }
  }

  Future<void> _fullLoad() async {
    state = const AsyncValue.loading();
    final messages = _visible(await _groupService.getGroupMessages(
      groupId: groupId,
      limit: 20,
    ));
    state = AsyncValue.data(messages);
    _persistToCache(messages);
  }

  /// 公开的增量同步入口：断线重连成功后补拉断线期间漏掉的群消息。
  /// 私有实现 [_syncNewMessages] 保持不变。
  Future<void> syncNewMessages() => _syncNewMessages();

  Future<void> _syncNewMessages() async {
    if (_syncing) return;
    _syncing = true;
    try {
      final current = state;
      if (current is! AsyncData<List<GroupMessage>>) return;
      final existing = current.value;
      // 游标必须用本地最大服务端 id：列表按 sentAt 排序，首条的 id 不一定最大。
      // 服务端系统通知与普通消息共用同一自增 id，也参与游标；
      // 本地占位通知（负 id，见 _insertSystemNotice）无服务端 id，不参与。
      // 清除过历史时从锚点起算：清空后本地没有消息，也只补拉锚点之后的新消息
      var cursor = _maxServerId(existing);
      if (_clearedBefore > cursor) cursor = _clearedBefore;
      if (cursor == 0) {
        // 本地只有占位通知、没有任何服务端消息可作游标：刚建群并邀请成员后发第一条消息就是这样。
        // 直接用服务端最新一页替换（占位通知在服务端都有对应的正式通知），
        // 否则这条消息永远同步不下来，发送方自己看不到。
        final latest = await _groupService.getGroupMessages(
          groupId: groupId,
          limit: 20,
        );
        if (latest.isNotEmpty && mounted) {
          state = AsyncValue.data(latest);
          _persistToCache(latest);
        }
        return;
      }
      const batchLimit = 50;
      const maxBatches = 20; // 单次同步最多补 1000 条，剩余的下次同步继续
      final newMessages = <GroupMessage>[];
      // 拉满一批说明可能还有更多，继续续拉，否则断线期间新增 > 单批上限时会漏中间段
      for (var i = 0; i < maxBatches; i++) {
        if (!mounted) return;
        final batch = await _groupService.getGroupMessages(
          groupId: groupId,
          limit: batchLimit,
          afterMessageId: cursor,
        );
        if (batch.isEmpty) break;
        newMessages.addAll(batch);
        for (final m in batch) {
          if (m.id > cursor) cursor = m.id;
        }
        if (batch.length < batchLimit) break;
      }
      if (newMessages.isNotEmpty && mounted) {
        final liveState = state;
        final liveList = liveState is AsyncData<List<GroupMessage>>
            ? liveState.value
            : existing;
        final merged = [...newMessages, ...liveList];
        final seen = <int>{};
        // 过一遍锚点：同步途中用户清除了历史时，这批里锚点之前的消息不能写回去
        final deduped = _visible(merged).where((m) {
          // 本地占位系统通知（负 id）无服务端 id，直接保留；
          // 服务端系统通知有真实 id，与普通消息一样按 id 去重，避免每次同步重复累积
          if (m.isSystemNotice && m.id <= 0) return true;
          return seen.add(m.id);
        }).toList();
        // sentAt 为秒级精度，同秒消息以 id 作次级排序键保证顺序稳定
        deduped.sort((a, b) {
          final bySentAt = b.sentAt.compareTo(a.sentAt);
          return bySentAt != 0 ? bySentAt : b.id.compareTo(a.id);
        });
        state = AsyncValue.data(deduped);
        _persistToCache(deduped);
      }
    } catch (e) {
      debugPrint('增量同步群聊消息失败: $e');
    } finally {
      _syncing = false;
    }
  }

  void _persistToCache(List<GroupMessage> messages) {
    final jsonList = messages.map((m) => m.toJson()).toList();
    _cache.saveGroupMessages(groupId, jsonList);
  }

  /// 加载消息列表
  Future<void> loadMessages({int offset = 0}) async {
    if (offset == 0) {
      await _loadWithCache();
      return;
    }

    try {
      final messages = _visible(await _groupService.getGroupMessages(
        groupId: groupId,
        limit: 20,
        offset: offset,
      ));

      state.whenData((currentMessages) {
        final merged = [...currentMessages, ...messages];
        state = AsyncValue.data(merged);
        _persistToCache(merged);
      });
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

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
    _onSent?.call();

    try {
      if (state is AsyncData<List<GroupMessage>>) {
        await _syncNewMessages();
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
      await loadMessages();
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
      final exists = currentMessages.any((m) => m.messageKey == message.messageKey);
      if (!exists) {
        final updated = [...currentMessages, message];
        updated.sort((a, b) {
          final bySentAt = b.sentAt.compareTo(a.sentAt);
          return bySentAt != 0 ? bySentAt : b.id.compareTo(a.id);
        });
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
