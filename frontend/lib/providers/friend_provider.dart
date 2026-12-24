// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/widgets.dart';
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
  return FriendListNotifier(
    ref.watch(friendServiceProvider),
    inForeground: () {
      final s = WidgetsBinding.instance.lifecycleState;
      return s == null || s == AppLifecycleState.resumed;
    },
  );
});

/// 好友在线状态的合并规则：以服务端快照（/friends/list 的 is_online、last_seen_at）为底，
/// WS 上下线事件在内存里覆盖。纯 Dart、不碰网络，便于单测。
///
/// - 同一用户的事件按服务端时间戳只进不退：后端每次上下线各起一个协程推送，可能乱序到达。
/// - 事件只覆盖在它到达之前就已发出请求的快照；之后才发出的快照已经涵盖了它。
///   快照里只有裸 bool，没有能和事件时间戳比较的服务端时刻，所以用本地递增序号比先后。
/// - 多个快照请求同时在途时响应可能乱序回来，比已采用快照更早发出的响应整个丢弃。
class FriendPresenceMerger {
  int _seq = 0;
  int _snapshotSeq = 0;
  List<Friend> _snapshot = const [];
  final Map<int, _LivePresence> _live = {};

  /// 发起快照请求前调用，拿到本次请求的序号
  int beginSnapshot() => ++_seq;

  /// 已有更晚发出的快照被采用，这个请求的结果（成功或失败）都不该再改动列表
  bool isStale(int requestSeq) => requestSeq < _snapshotSeq;

  /// 快照响应到达：过期返回 null，否则返回叠加实时覆盖后的列表
  List<Friend>? applySnapshot(int requestSeq, List<Friend> friends) {
    if (isStale(requestSeq)) return null;
    _snapshotSeq = requestSeq;
    _snapshot = friends;
    return merged();
  }

  /// WS 上下线事件到达；比该用户上一条更旧的事件丢弃并返回 false
  bool applyEvent(int userId, {required bool online, required int timestampMs}) {
    final prev = _live[userId];
    if (prev != null && timestampMs < prev.timestampMs) return false;
    _live[userId] = _LivePresence(online, timestampMs, ++_seq);
    return true;
  }

  /// 当前快照叠加实时覆盖后的列表
  List<Friend> merged() => [for (final f in _snapshot) _withLive(f)];

  Friend _withLive(Friend friend) {
    final live = _live[friend.userId];
    if (live == null || live.seq < _snapshotSeq) return friend;
    if (live.online) return friend.copyWith(isOnline: true);
    // 下线时间就是最后在线时间：不更新的话，连了 30 分钟的人一下线会显示「30 分钟前在线」。
    // 没带时间戳时传 null，copyWith 保留快照里的值
    return friend.copyWith(
      isOnline: false,
      lastSeenAt: live.timestampMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(live.timestampMs)
          : null,
    );
  }
}

class _LivePresence {
  final bool online;

  /// 服务端事件时间（毫秒）
  final int timestampMs;

  /// 到达时的本地序号
  final int seq;

  const _LivePresence(this.online, this.timestampMs, this.seq);
}

class FriendListNotifier extends StateNotifier<AsyncValue<List<Friend>>> {
  /// 前台定时静默对齐的间隔。上下线事件会漏（发送队列满被丢、扇出查库失败、
  /// 会话中被对方拉黑后不再推送、WS 长时间连不上等），漏了就一直错到下次对齐，
  /// 这里给所有这类情况兜一个上界。
  static const presenceSyncInterval = Duration(minutes: 5);

  final FriendService _friendService;
  final bool Function() _inForeground;
  final _presence = FriendPresenceMerger();

  /// 最近一次 loadFriends 发出的请求序号：比它早发出的响应（不管是静默对齐还是更早的 loadFriends）
  /// 都不能再写列表，否则会顶掉这次的转圈、把操作前的旧列表短暂写回界面
  int _lastLoadSeq = 0;
  Timer? _presenceTimer;

  FriendListNotifier(this._friendService, {required bool Function() inForeground})
      : _inForeground = inForeground,
        super(const AsyncValue.loading()) {
    loadFriends();
    _presenceTimer = Timer.periodic(presenceSyncInterval, (_) {
      // 只在前台拉：后台界面不可见，回前台时本来就会对齐。
      // 不看 WS 连没连着：WS 长时间连不上时这是唯一的对齐来源
      if (_inForeground()) syncPresence();
    });
  }

  @override
  void dispose() {
    _presenceTimer?.cancel();
    super.dispose();
  }

  /// 加载好友列表
  Future<void> loadFriends() async {
    state = const AsyncValue.loading();
    final seq = _presence.beginSnapshot();
    _lastLoadSeq = seq;
    try {
      final friends = await _friendService.getFriendList();
      if (!mounted) return;
      _commitSnapshot(seq, friends);
    } catch (e, stack) {
      if (!mounted || seq < _lastLoadSeq || _presence.isStale(seq)) return;
      state = AsyncValue.error(e, stack);
    }
  }

  /// 刷新好友列表
  Future<void> refresh() async {
    await loadFriends();
  }

  /// 静默重拉快照对齐在线状态：不置 loading（否则整页闪成转圈），失败保留现状。
  /// WS 只推上下线的变化，连上之前、断线期间、App 在后台时发生的变化要靠这份快照补上。
  Future<void> syncPresence() async {
    final seq = _presence.beginSnapshot();
    try {
      final friends = await _friendService.getFriendList();
      if (!mounted) return;
      _commitSnapshot(seq, friends);
    } catch (_) {
      // 失败不打断当前展示，下次连上或回前台再对齐
    }
  }

  /// 采用一份快照：早于最近一次 loadFriends 发出、或已被更晚发出的请求的结果取代时丢弃
  void _commitSnapshot(int seq, List<Friend> friends) {
    if (seq < _lastLoadSeq) return;
    final merged = _presence.applySnapshot(seq, friends);
    if (merged == null) return;
    // 同步更新来电弹窗的好友名称缓存
    IncomingCallManager.updateFriendCache(friends);
    state = AsyncValue.data(merged);
  }

  /// WS 上下线事件：在内存里覆盖快照的在线状态
  void applyPresence(int userId, {required bool online, required int timestampMs}) {
    if (!_presence.applyEvent(userId, online: online, timestampMs: timestampMs)) {
      return;
    }
    // 加载中或加载失败时只记下事件，等快照到达时一起合并
    final current = state;
    if (current is! AsyncData<List<Friend>>) return;
    final merged = _presence.merged();
    // 不在列表里、或展示没变（如同一好友重连又发一次 online）时不发新列表，免得好友页整页重建
    final i = current.value.indexWhere((f) => f.userId == userId);
    if (i < 0) return;
    final before = current.value[i];
    final after = merged[i];
    if (before.isOnline == after.isOnline &&
        before.lastSeenAt == after.lastSeenAt) {
      return;
    }
    state = AsyncValue.data(merged);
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
