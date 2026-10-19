import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/conversation_model.dart';
import '../models/message_model.dart';
import '../services/hidden_conversation_store.dart';
import '../services/message_cache_service.dart';
import '../services/message_service.dart';

/// 消息服务 Provider
final messageServiceProvider = Provider((ref) => MessageService());

/// 「本机已删除」水位线的存储（测试可覆盖为内存实现）
final hiddenConversationStoreProvider = Provider<HiddenConversationStore>(
  (ref) => HiveHiddenConversationStore(),
);

/// 会话列表 Provider
final conversationsProvider = StateNotifierProvider.autoDispose<ConversationsNotifier,
    AsyncValue<List<Conversation>>>((ref) {
  return ConversationsNotifier(
    ref.watch(messageServiceProvider),
    ref.watch(hiddenConversationStoreProvider),
  );
});

class ConversationsNotifier
    extends StateNotifier<AsyncValue<List<Conversation>>> {
  final MessageService _messageService;
  final HiddenConversationStore _hiddenStore;

  /// 「删除对话」不勾选「为我和对方删除」的会话：会话 ID → 删除当时的水位线。
  ///
  /// 由本 notifier 自己读写，不依赖列表页灌进来：conversationsProvider 是
  /// autoDispose，通话结束、首次建会话等地方都会 ref.invalidate 掉它，
  /// 靠列表页 initState 推一次的话，重建后隐藏记录就全丢了。
  /// 过滤放在这里而不是只在列表页，是为了让底栏未读徽章和列表看到同一份数据。
  Map<int, HiddenMark> _hidden = const {};
  bool _hiddenLoaded = false;

  ConversationsNotifier(this._messageService, this._hiddenStore)
      : super(const AsyncValue.loading()) {
    loadConversations();
  }

  /// 拉取会话列表。抽成独立方法是给测试替身留的接缝，
  /// 这样测试仍然会走真实的 loadConversations（含隐藏过滤）。
  @protected
  Future<List<Conversation>> fetchConversations() =>
      _messageService.getConversations();

  /// 为双方删除整段对话（服务端删掉双方的全部消息）。
  /// 和 [fetchConversations] 一样，单独抽出来是给测试替身留的接缝
  /// （MessageService 是私有构造的单例，测试里没法替换）。
  Future<void> deleteConversationForBoth(int conversationId) =>
      _messageService.deleteConversationForBoth(conversationId);

  Future<void> _ensureHiddenLoaded() async {
    if (_hiddenLoaded) return;
    _hidden = await _hiddenStore.load();
    _hiddenLoaded = true;
  }

  /// 仅在本机删除某个会话：记下水位线并落盘，列表与未读徽章都立刻不再显示它。
  /// 之后有更新的消息、或未读数比删除时更多，就会重新出现。
  Future<void> hideConversation(Conversation conversation) async {
    await _ensureHiddenLoaded();
    final updated = {
      ..._hidden,
      conversation.id:
          HiddenMark(conversation.lastActiveAt, conversation.unreadCount),
    };
    await _hiddenStore.save(updated);
    if (!mounted) return;
    _hidden = updated;
    final current = state;
    if (current is AsyncData<List<Conversation>>) {
      state = AsyncValue.data(_withoutHidden(current.value));
    }
  }

  List<Conversation> _withoutHidden(List<Conversation> conversations) {
    if (_hidden.isEmpty) return conversations;
    return conversations.where((c) {
      final mark = _hidden[c.id];
      if (mark == null) return true;
      return c.lastActiveAt > mark.lastActiveAt ||
          c.unreadCount > mark.unreadCount;
    }).toList();
  }

  Future<void> loadConversations() async {
    state = const AsyncValue.loading();
    try {
      await _ensureHiddenLoaded();
      final conversations = await fetchConversations();
      if (!mounted) return;
      state = AsyncValue.data(_withoutHidden(conversations));
    } catch (e, stack) {
      if (mounted) state = AsyncValue.error(e, stack);
    }
  }

  Future<void> refresh() async {
    await loadConversations();
  }

  /// 收到新消息时更新会话列表（本地更新，不请求服务器）。
  /// [countUnread] 为 false 时只更新最后消息和排序：用户正停在这个会话里，消息当场就读了。
  void onNewMessage({
    required int fromUserId,
    required String lastMessage,
    required int timestamp,
    bool countUnread = true,
  }) {
    final currentState = state;
    if (currentState is! AsyncData<List<Conversation>>) return;

    final conversations = [...currentState.value];
    final index = conversations.indexWhere(
      (c) => c.contactUserId == fromUserId,
    );

    if (index >= 0) {
      // 已有会话：更新未读数 + 最后消息 + 置顶
      final updated = conversations[index].copyWith(
        unreadCount: conversations[index].unreadCount + (countUnread ? 1 : 0),
        lastMessage: lastMessage,
        lastActiveAt: timestamp,
      );
      conversations.removeAt(index);
      conversations.insert(0, updated); // 移到最前面
    } else {
      // 新会话：刷新整个列表以获取完整数据
      loadConversations();
      return;
    }

    state = AsyncValue.data(conversations);
  }

  /// 清除指定会话的未读数（本地 + 通知后端标记已读）。
  /// 返回 false 表示当前列表还没就绪、什么都没做，调用方别报「已标记为已读」。
  bool clearUnread(int contactUserId) {
    final currentState = state;
    if (currentState is! AsyncData<List<Conversation>>) return false;

    int? conversationId;
    final conversations = currentState.value.map((c) {
      if (c.contactUserId == contactUserId) {
        conversationId = c.id;
        return c.copyWith(unreadCount: 0);
      }
      return c;
    }).toList();

    state = AsyncValue.data(conversations);

    // 通知后端标记该会话所有消息为已读
    if (conversationId != null) {
      _messageService.markConversationRead(conversationId!);
    }
    return conversationId != null;
  }
}

/// 消息列表 Provider 参数
class ChatKey {
  final int conversationId;
  final int contactUserId;

  const ChatKey(this.conversationId, this.contactUserId);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ChatKey &&
          conversationId == other.conversationId &&
          contactUserId == other.contactUserId;

  @override
  int get hashCode => Object.hash(conversationId, contactUserId);
}

/// 消息列表 Provider（按会话 ID + 联系人 ID）
final messagesProvider = StateNotifierProvider.autoDispose.family<MessagesNotifier,
    AsyncValue<List<Message>>, ChatKey>((ref, key) {
  return MessagesNotifier(
      ref.watch(messageServiceProvider), key.conversationId, key.contactUserId);
});

class MessagesNotifier extends StateNotifier<AsyncValue<List<Message>>> {
  final MessageService _messageService;
  final int conversationId;
  final int contactUserId;
  final _cache = MessageCacheService();
  bool _syncing = false;

  /// 同步进行中收到「对话被清空」时先记下，等这次同步结束再整份重拉，否则这次通知就丢了
  bool _reloadPending = false;

  MessagesNotifier(this._messageService, this.conversationId, this.contactUserId)
      : super(const AsyncValue.loading()) {
    _loadWithCache();
  }

  Future<void> _loadWithCache() async {
    try {
      final cached = await _cache.getChatMessages(conversationId);
      if (cached.isNotEmpty) {
        final messages = cached.map((j) => Message.fromJson(j)).toList();
        messages.sort((a, b) => b.sentAt.compareTo(a.sentAt));
        state = AsyncValue.data(messages);
        _syncNewMessages();
      } else {
        await _fullLoad();
      }
    } catch (e) {
      debugPrint('读取私聊缓存异常: $e');
      try {
        await _fullLoad();
      } catch (e2, s2) {
        state = AsyncValue.error(e2, s2);
      }
    }
  }

  Future<void> _fullLoad() async {
    state = const AsyncValue.loading();
    final messages = await _messageService.getMessages(
      conversationId: conversationId,
      contactUserId: contactUserId,
    );
    state = AsyncValue.data(messages);
    _persistToCache(messages);
  }

  Future<void> _syncNewMessages() async {
    if (_syncing) return;
    _syncing = true;
    try {
      final current = state;
      if (current is! AsyncData<List<Message>>) return;
      final existing = current.value;
      // 取服务端真实 ID（跳过 WebSocket 临时 ID > 1e12）
      int? latestId;
      for (final m in existing) {
        if (m.id < 1000000000000) {
          latestId = m.id;
          break;
        }
      }
      final newMessages = await _messageService.getMessages(
        conversationId: conversationId,
        contactUserId: contactUserId,
        afterMessageId: latestId,
        limit: 50,
      );
      if (newMessages.isNotEmpty && mounted) {
        final liveState = state;
        final liveList = liveState is AsyncData<List<Message>>
            ? liveState.value
            : existing;
        final merged = [...newMessages, ...liveList];
        final seen = <String>{};
        final deduped = merged.where((m) {
          final key = m.messageKey.isNotEmpty ? m.messageKey : 'id_${m.id}';
          return seen.add(key);
        }).toList();
        deduped.sort((a, b) => b.sentAt.compareTo(a.sentAt));
        state = AsyncValue.data(deduped);
        _persistToCache(deduped);
      }
      await _refreshReadState();
    } catch (e) {
      debugPrint('增量同步私聊消息失败: $e');
    } finally {
      _syncing = false;
      _runPendingReload();
    }
  }

  void _runPendingReload() {
    if (!_reloadPending || !mounted) return;
    _reloadPending = false;
    reloadFromServer();
  }

  bool _isUnreadMine(Message m) =>
      m.senderUserId != contactUserId && m.readAt == null;

  /// 增量同步只拉新消息，缓存里已有消息的已读状态不会变；
  /// 对方在我不在线时读过的消息，靠这里拿服务器最近一页的已读时间补上双勾。
  Future<void> _refreshReadState() async {
    final current = state;
    if (current is! AsyncData<List<Message>>) return;
    if (!current.value.any(_isUnreadMine)) return;
    final readTimes =
        await _messageService.getReadTimes(conversationId: conversationId);
    if (readTimes.isEmpty || !mounted) return;
    final live = state;
    if (live is! AsyncData<List<Message>>) return;
    var changed = false;
    final updated = live.value.map((m) {
      if (!_isUnreadMine(m)) return m;
      final key = m.messageKey.isNotEmpty ? m.messageKey : 'id_${m.id}';
      final readAt = readTimes[key];
      if (readAt == null) return m;
      changed = true;
      return m.copyWith(readAt: readAt);
    }).toList();
    if (!changed) return;
    state = AsyncValue.data(updated);
    _persistToCache(updated);
  }

  /// 收到对方的已读回执：把我发出、尚未已读、且服务端 ID 不大于 [maxReadId] 的消息标为已读。
  /// 按 ID 而不按时间判断：同一秒内刚发出、对方还没读的消息不会被误标。
  void markMineRead({required int maxReadId, required int readAt}) {
    final current = state;
    if (current is! AsyncData<List<Message>>) return;
    var changed = false;
    final updated = current.value.map((m) {
      if (!_isUnreadMine(m) || m.id > maxReadId) return m;
      changed = true;
      return m.copyWith(readAt: readAt);
    }).toList();
    if (!changed) return;
    state = AsyncValue.data(updated);
    _persistToCache(updated);
  }

  void _persistToCache(List<Message> messages) {
    final jsonList = messages.map((m) => m.toJson()).toList();
    _cache.saveChatMessages(conversationId, jsonList);
  }

  Future<void> loadMessages() async {
    await _loadWithCache();
  }

  /// 整份重拉并覆盖本地缓存（对方批量删除消息后用）。
  /// 增量同步只往列表里加消息，不重拉的话已删除的消息会一直留在本地。
  /// 先拉再覆盖：网络失败时保留原有列表与缓存。
  Future<void> reloadFromServer() async {
    if (_syncing) {
      _reloadPending = true;
      return;
    }
    _syncing = true;
    try {
      final current = state;
      final loaded =
          current is AsyncData<List<Message>> ? current.value.length : 0;
      final messages = await _messageService.getMessages(
        conversationId: conversationId,
        contactUserId: contactUserId,
        limit: loaded.clamp(20, 200),
      );
      if (!mounted) return;
      state = AsyncValue.data(messages);
      // saveChatMessages 是整体替换，等于把已删除的消息一并清掉，
      // 不必先 clear 再写（那样网络失败就会连本地记录一起丢）。
      _persistToCache(messages);
    } catch (e) {
      // 拉取失败时保留原有列表和缓存，不把用户已有的消息也清空。
      debugPrint('重拉私聊消息失败: $e');
    } finally {
      _syncing = false;
      _runPendingReload();
    }
  }

  Future<void> loadMore() async {
    final currentState = state;
    if (currentState is AsyncData<List<Message>>) {
      final currentMessages = currentState.value;
      if (currentMessages.isNotEmpty) {
        try {
          final oldestMessageId = currentMessages.last.id;
          final newMessages = await _messageService.getMessages(
            conversationId: conversationId,
            contactUserId: contactUserId,
            beforeMessageId: oldestMessageId,
          );
          final merged = [...currentMessages, ...newMessages];
          state = AsyncValue.data(merged);
          _persistToCache(merged);
        } catch (e, stack) {
          state = AsyncValue.error(e, stack);
        }
      }
    }
  }

  void addMessage(Message message) {
    final currentState = state;
    if (currentState is AsyncData<List<Message>>) {
      final existing = currentState.value;
      if (message.messageKey.isNotEmpty &&
          existing.any((m) => m.messageKey == message.messageKey)) {
        return;
      }
      final updated = [message, ...existing];
      state = AsyncValue.data(updated);
      _persistToCache(updated);
    }
  }

  void removeMessage(int messageId, {String? messageKey}) {
    final currentState = state;
    if (currentState is AsyncData<List<Message>>) {
      final updated = currentState.value
          .where((m) =>
              m.id != messageId &&
              (messageKey == null ||
                  messageKey.isEmpty ||
                  m.messageKey != messageKey))
          .toList();
      state = AsyncValue.data(updated);
      _persistToCache(updated);
    }
  }
}
