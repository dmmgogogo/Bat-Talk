import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/friend_model.dart';
import '../services/friend_service.dart';
import '../ui/screens/call/incoming_call_overlay.dart';

// FriendService 实例
final friendServiceProvider = Provider((ref) => FriendService());

/// 好友页子标签，顺序必须和 FriendsScreen 的 TabBarView 一致（0=好友列表，1=新的好友）
enum FriendsTab { list, requests }

/// 好友页跳转意图：点击好友类推送后由 _PushTapRouter 写入，
/// HomeScreen 据此切底栏、FriendsScreen 据此切子标签并刷新数据，消费完置空。
/// 用「持久意图 + 消费后清空」而不是一次性事件流，是为了兼容冷启动场景：
/// 意图可能早于 HomeScreen/FriendsScreen 挂载就被写入，晚注册的监听方也要能拿到。
class FriendsTabIntent {
  final FriendsTab tab;
  final DateTime createdAt;

  FriendsTabIntent(this.tab) : createdAt = DateTime.now();

  /// 意图是否已过期。本 provider 是根级非 autoDispose 的，写入时 HomeScreen 可能不在树上
  /// （强制设置密码页 pushNamedAndRemoveUntil、401 踢回登录页等场景会把它移出），
  /// 这条意图就会一直挂到进程结束，等用户下次进首页时被无故拽到好友页。
  /// 加时效后，超时未被消费的残留意图直接丢弃。
  bool get isExpired =>
      DateTime.now().difference(createdAt) > const Duration(seconds: 30);
}

final friendsTabIntentProvider = StateProvider<FriendsTabIntent?>((ref) => null);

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
