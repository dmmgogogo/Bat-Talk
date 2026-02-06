import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/group_model.dart';
import '../services/group_service.dart';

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

  /// 创建群组
  Future<int> createGroup({
    required String groupName,
    String? description,
    String? avatar,
    bool isPrivate = false,
    int maxMembers = 500,
  }) async {
    try {
      final groupId = await _groupService.createGroup(
        groupName: groupName,
        description: description,
        avatar: avatar,
        isPrivate: isPrivate,
        maxMembers: maxMembers,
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

  GroupMessagesNotifier(this._groupService, this.groupId) : super(const AsyncValue.loading()) {
    loadMessages();
  }

  /// 加载消息列表
  Future<void> loadMessages({int offset = 0}) async {
    if (offset == 0) {
      state = const AsyncValue.loading();
    }
    
    try {
      final messages = await _groupService.getGroupMessages(
        groupId: groupId,
        limit: 20,
        offset: offset,
      );
      
      if (offset == 0) {
        state = AsyncValue.data(messages);
      } else {
        // 加载更多，追加到现有列表
        state.whenData((currentMessages) {
          state = AsyncValue.data([...currentMessages, ...messages]);
        });
      }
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
      
      // 刷新消息列表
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
      // 避免重复（通过 messageKey 去重）
      final exists = currentMessages.any((m) => m.messageKey == message.messageKey);
      if (!exists) {
        // 按时间排序插入（newest first）
        final updated = [...currentMessages, message];
        updated.sort((a, b) => b.sentAt.compareTo(a.sentAt));
        state = AsyncValue.data(updated);
      }
    });
  }

  /// 刷新
  Future<void> refresh() async {
    await loadMessages();
  }
}
