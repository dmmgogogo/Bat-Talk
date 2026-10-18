import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/group_model.dart';
import '../services/group_service.dart';
import '../services/message_cache_service.dart';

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
    return GroupMessagesNotifier(ref.watch(groupServiceProvider), groupId);
  },
);

class GroupMessagesNotifier extends StateNotifier<AsyncValue<List<GroupMessage>>> {
  final GroupService _groupService;
  final int groupId;
  final _cache = MessageCacheService();
  bool _syncing = false;

  GroupMessagesNotifier(this._groupService, this.groupId) : super(const AsyncValue.loading()) {
    _loadWithCache();
  }

  Future<void> _loadWithCache() async {
    try {
      final cached = await _cache.getGroupMessages(groupId);
      if (cached.isNotEmpty) {
        final messages = cached.map((j) => GroupMessage.fromJson(j)).toList();
        messages.sort((a, b) => b.sentAt.compareTo(a.sentAt));
        state = AsyncValue.data(messages);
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
    final messages = await _groupService.getGroupMessages(
      groupId: groupId,
      limit: 20,
    );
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
      // 本地占位通知（负 id，见 _insertSystemNotice）无服务端 id，不参与
      var cursor = 0;
      for (final m in existing) {
        if (m.id > cursor) cursor = m.id;
      }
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
        final deduped = merged.where((m) {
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
      final messages = await _groupService.getGroupMessages(
        groupId: groupId,
        limit: 20,
        offset: offset,
      );

      state.whenData((currentMessages) {
        final merged = [...currentMessages, ...messages];
        state = AsyncValue.data(merged);
        _persistToCache(merged);
      });
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

  /// 发送消息
  Future<int> sendMessage({
    required int messageType,
    required String ciphertext,
    required String messageKey,
    String? encryptedMetadata,
  }) async {
    try {
      final messageId = await _groupService.sendGroupMessage(
        groupId: groupId,
        messageType: messageType,
        ciphertext: ciphertext,
        messageKey: messageKey,
        encryptedMetadata: encryptedMetadata,
      );

      await loadMessages();
      return messageId;
    } catch (e) {
      rethrow;
    }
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
