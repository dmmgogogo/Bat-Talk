import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/conversation_model.dart';
import '../models/message_model.dart';
import '../services/message_service.dart';

/// 消息服务 Provider
final messageServiceProvider = Provider((ref) => MessageService());

/// 会话列表 Provider
final conversationsProvider = StateNotifierProvider<ConversationsNotifier,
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
}

/// 消息列表 Provider（按会话 ID）
final messagesProvider = StateNotifierProvider.family<MessagesNotifier,
    AsyncValue<List<Message>>, int>((ref, conversationId) {
  return MessagesNotifier(ref.watch(messageServiceProvider), conversationId);
});

class MessagesNotifier extends StateNotifier<AsyncValue<List<Message>>> {
  final MessageService _messageService;
  final int conversationId;

  MessagesNotifier(this._messageService, this.conversationId)
      : super(const AsyncValue.loading()) {
    loadMessages();
  }

  Future<void> loadMessages() async {
    state = const AsyncValue.loading();
    try {
      final messages =
          await _messageService.getMessages(conversationId: conversationId);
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
}
