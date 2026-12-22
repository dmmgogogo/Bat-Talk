import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/conversation_model.dart';
import '../models/message_model.dart';
import '../services/message_cache_service.dart';
import '../services/message_id_ledger.dart';
import '../services/message_service.dart';
import '../services/signal_protocol_service.dart';

/// 消息服务 Provider
final messageServiceProvider = Provider((ref) => MessageService());

/// 会话列表 Provider
final conversationsProvider = StateNotifierProvider.autoDispose<ConversationsNotifier,
    AsyncValue<List<Conversation>>>((ref) {
  return ConversationsNotifier(ref.watch(messageServiceProvider));
});

class ConversationsNotifier
    extends StateNotifier<AsyncValue<List<Conversation>>> {
  final MessageService _messageService;

  ConversationsNotifier(this._messageService)
      : super(const AsyncValue.loading()) {
    loadConversations();
  }

  /// 拉取会话列表。抽成独立方法是给测试替身留的接缝，
  /// 这样测试仍然会走真实的 loadConversations。
  @protected
  Future<List<Conversation>> fetchConversations() =>
      _messageService.getConversations();

  /// 为双方删除整段对话（服务端删掉双方的全部消息）。
  /// 和 [fetchConversations] 一样，单独抽出来是给测试替身留的接缝
  /// （MessageService 是私有构造的单例，测试里没法替换）。
  Future<void> deleteConversationForBoth(int conversationId) =>
      _messageService.deleteConversationForBoth(conversationId);

  /// 只为我删除整段对话（服务端记水位，对方不受影响），接缝用途同上。
  Future<void> clearConversationForMe(int conversationId) =>
      _messageService.clearConversationForMe(conversationId);

  Future<void> loadConversations() async {
    state = const AsyncValue.loading();
    try {
      final conversations = await fetchConversations();
      if (!mounted) return;
      state = AsyncValue.data(conversations);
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
  /// 身份钥只读时只清本地：账号在另一台设备上使用，不能把那台的未读清掉。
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
    if (conversationId != null && !SignalProtocolService().identityReadOnly) {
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

  late final StreamSubscription<int> _keyChanges;

  MessagesNotifier(this._messageService, this.conversationId, this.contactUserId)
      : super(const AsyncValue.loading()) {
    // 公钥记录变化后（例如用户确认了新密钥），原来解不开的消息可能能解开了
    _keyChanges = _messageService.contactKeyChanges
        .where((id) => id == contactUserId)
        .listen((_) => _retryUndecrypted());
    _loadWithCache();
  }

  @override
  void dispose() {
    _keyChanges.cancel();
    super.dispose();
  }

  static String _messageId(Message m) =>
      m.messageKey.isNotEmpty ? m.messageKey : 'id_${m.id}';

  /// 自己刚发出的 v3 消息已加入列表：登记服务端 ID，并记下 mid。
  Future<void> confirmSent(Message message) async {
    if (!SignalProtocolService.isV3(message.encryptedContent)) return;
    _applyDecrypted({_messageId(message): await _redecrypt(message)});
  }

  /// 是重放的返回 null。
  Future<Message?> _redecrypt(Message message) async {
    try {
      return await _messageService.redecryptLocally(message, contactUserId);
    } on DuplicateMessageException {
      return null;
    }
  }

  /// 重试没有解开、或密钥未确认的消息。只用本机的钥，不联网。
  Future<void> _retryUndecrypted() async {
    final current = state;
    if (current is! AsyncData<List<Message>>) return;
    final updated = <String, Message?>{};
    await const MessageIdLedger().batch(() async {
      for (final m in current.value) {
        if (m.decryptedContent != null && !m.unconfirmedKey) continue;
        final result = await _redecrypt(m);
        if (result == null ||
            result.decryptedContent != m.decryptedContent ||
            result.unconfirmedKey != m.unconfirmedKey) {
          updated[_messageId(m)] = result;
        }
      }
    });
    _applyDecrypted(updated);
  }

  /// 用户主动查看用未确认的密钥加密的消息。内容只留在内存里，一直带标记。
  Future<void> viewUnconfirmed(Message message) async {
    final result =
        await _messageService.viewWithUnconfirmedKey(message, contactUserId);
    _applyDecrypted({_messageId(message): result});
  }

  /// 换成 [updated] 里的结果；值为 null 的是重放，移除。
  void _applyDecrypted(Map<String, Message?> updated) {
    final live = state;
    if (!mounted || updated.isEmpty || live is! AsyncData<List<Message>>) {
      return;
    }
    final messages = MessageService.dedupe([
      for (final m in live.value)
        if (!updated.containsKey(_messageId(m)))
          m
        else if (updated[_messageId(m)] case final d?)
          m.copyWith(
            decryptedContent: d.decryptedContent,
            unconfirmedKey: d.unconfirmedKey,
            mid: d.mid,
          ),
    ]);
    state = AsyncValue.data(messages);
    _persistToCache(messages);
  }

  Future<void> _loadWithCache() async {
    try {
      final cached = await _cache.getChatMessages(conversationId);
      if (cached.isNotEmpty) {
        final messages = MessageService.dedupe(
            [for (final j in cached) Message.fromJson(j)]);
        messages.sort((a, b) => b.sentAt.compareTo(a.sentAt));
        state = AsyncValue.data(messages);
        await _retryUndecrypted();
        if (!mounted) return;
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
        final deduped = MessageService.dedupe(merged.where((m) {
          final key = m.messageKey.isNotEmpty ? m.messageKey : 'id_${m.id}';
          return seen.add(key);
        }).toList());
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
          final merged =
              MessageService.dedupe([...currentMessages, ...newMessages]);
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
      final updated = MessageService.dedupe([message, ...existing]);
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
