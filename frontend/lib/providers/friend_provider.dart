import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/friend_model.dart';
import '../services/friend_service.dart';
import '../ui/screens/call/incoming_call_overlay.dart';

// FriendService 实例
final friendServiceProvider = Provider((ref) => FriendService());

// 好友列表 Provider
final friendListProvider = StateNotifierProvider.autoDispose<FriendListNotifier, AsyncValue<List<Friend>>>((ref) {
  return FriendListNotifier(ref.watch(friendServiceProvider));
});

class FriendListNotifier extends StateNotifier<AsyncValue<List<Friend>>> {
  final FriendService _friendService;

  FriendListNotifier(this._friendService) : super(const AsyncValue.loading()) {
    loadFriends();
  }

  /// 加载好友列表
  Future<void> loadFriends() async {
    state = const AsyncValue.loading();
    try {
      final friends = await _friendService.getFriendList();
      // 同步更新来电弹窗的好友名称缓存
      IncomingCallManager.updateFriendCache(friends);
      state = AsyncValue.data(friends);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

  /// 刷新好友列表
  Future<void> refresh() async {
    await loadFriends();
  }

  /// 发送好友请求（通过用户ID）
  Future<void> sendRequest(int friendId, {String? message}) async {
    try {
      await _friendService.sendFriendRequest(
        friendId: friendId,
        message: message,
      );
      await loadFriends();
    } catch (e) {
      rethrow;
    }
  }

  /// 发送好友请求（通过用户名）
  Future<void> sendRequestByUsername(String username, {String? message}) async {
    try {
      await _friendService.sendFriendRequestByUsername(
        username: username,
        message: message,
      );
      await loadFriends();
    } catch (e) {
      rethrow;
    }
  }

  /// 接受好友请求
  Future<void> acceptRequest(int friendId) async {
    try {
      await _friendService.acceptFriendRequest(friendId);
      await loadFriends();
    } catch (e) {
      rethrow;
    }
  }

  /// 拒绝好友请求
  Future<void> rejectRequest(int friendId) async {
    try {
      await _friendService.rejectFriendRequest(friendId);
      await loadFriends();
    } catch (e) {
      rethrow;
    }
  }

  /// 删除好友
  Future<void> deleteFriend(int friendId) async {
    try {
      await _friendService.deleteFriend(friendId);
      await loadFriends();
    } catch (e) {
      rethrow;
    }
  }

  /// 屏蔽好友
  Future<void> blockFriend(int friendId) async {
    try {
      await _friendService.blockFriend(friendId);
      await loadFriends();
    } catch (e) {
      rethrow;
    }
  }

  /// 取消屏蔽
  Future<void> unblockFriend(int friendId) async {
    try {
      await _friendService.unblockFriend(friendId);
      await loadFriends();
    } catch (e) {
      rethrow;
    }
  }
}

// 待处理好友请求 Provider
final pendingRequestsProvider = StateNotifierProvider.autoDispose<PendingRequestsNotifier, AsyncValue<List<Friend>>>((ref) {
  return PendingRequestsNotifier(ref.watch(friendServiceProvider));
});

class PendingRequestsNotifier extends StateNotifier<AsyncValue<List<Friend>>> {
  final FriendService _friendService;

  PendingRequestsNotifier(this._friendService) : super(const AsyncValue.loading()) {
    loadRequests();
  }

  /// 加载待处理请求
  Future<void> loadRequests() async {
    state = const AsyncValue.loading();
    try {
      final requests = await _friendService.getPendingRequests();
      state = AsyncValue.data(requests);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

  /// 刷新
  Future<void> refresh() async {
    await loadRequests();
  }
}
