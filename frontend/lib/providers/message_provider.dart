import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/conversation_model.dart';
import '../models/message_model.dart';
import '../services/message_service.dart';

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

  Future<void> loadConversations() async {
    state = const AsyncValue.loading();
    try {
      final conversations = await _messageService.getConversations();
      state = AsyncValue.data(conversations);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

  Future<void> refresh() async {
    await loadConversations();
  }

  /// 收到新消息时更新会话列表（本地更新，不请求服务器）
  void onNewMessage({
    required int fromUserId,
    required String lastMessage,
    required int timestamp,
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
        unreadCount: conversations[index].unreadCount + 1,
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

  /// 本地移除指定会话
  void removeConversation(int conversationId) {
    final currentState = state;
    if (currentState is! AsyncData<List<Conversation>>) return;
    final updated = currentState.value.where((c) => c.id != conversationId).toList();
    state = AsyncValue.data(updated);
  }

  /// 清除指定会话的未读数（本地 + 通知后端标记已读）
  void clearUnread(int contactUserId) {
    final currentState = state;
    if (currentState is! AsyncData<List<Conversation>>) return;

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

  MessagesNotifier(this._messageService, this.conversationId, this.contactUserId)
      : super(const AsyncValue.loading()) {
    loadMessages();
  }

  Future<void> loadMessages() async {
    state = const AsyncValue.loading();
    try {
      final messages = await _messageService.getMessages(
        conversationId: conversationId,
        contactUserId: contactUserId,
      );
      state = AsyncValue.data(messages);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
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
          state = AsyncValue.data([...currentMessages, ...newMessages]);
        } catch (e, stack) {
          state = AsyncValue.error(e, stack);
        }
      }
    }
  }

  void addMessage(Message message) {
    final currentState = state;
    if (currentState is AsyncData<List<Message>>) {
      state = AsyncValue.data([message, ...currentState.value]);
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
    }
  }
}
