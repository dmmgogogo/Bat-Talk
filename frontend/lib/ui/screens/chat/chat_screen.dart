import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../config/app_config.dart';
import '../../../models/message_model.dart';
import '../../../providers/message_provider.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/message_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/websocket_service.dart';

class ChatScreen extends ConsumerStatefulWidget {
  final int? conversationId; // 可选，如果有则使用
  final int contactId; // 联系人 ID（必需）
  final String contactName; // 联系人名称（必需）
  final String? contactAvatar;

  const ChatScreen({
    super.key,
    this.conversationId,
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
  });

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final TextEditingController _messageController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final MessageService _messageService = MessageService();
  final SignalProtocolService _signalService = SignalProtocolService();
  final WebSocketService _wsService = WebSocketService();

  bool _isSending = false;
  StreamSubscription<WsMessage>? _wsSubscription;

  /// Provider key：会话 ID + 联系人 ID
  ChatKey get _chatKey => ChatKey(widget.conversationId!, widget.contactId);

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _listenWebSocket();

    // 标记当前正在查看的联系人
    _wsService.activeContactId = widget.contactId;

    // 进入聊天时，清除该会话的未读数
    Future.microtask(() {
      ref.read(conversationsProvider.notifier).clearUnread(widget.contactId);
    });
  }

  @override
  void dispose() {
    // 离开聊天时，清除当前查看的联系人标记
    _wsService.activeContactId = null;
    _wsSubscription?.cancel();
    _messageController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// 监听 WebSocket 新消息
  void _listenWebSocket() {
    _wsSubscription = _wsService.messageStream.listen((wsMsg) async {
      // 只处理来自当前联系人的消息
      if (wsMsg.type == WsMessageType.message &&
          wsMsg.fromUserId == widget.contactId &&
          wsMsg.ciphertext != null) {
        // 解密消息
        try {
          final decrypted = await _signalService.decryptMessage(
            encryptedContent: wsMsg.ciphertext!,
            contactUserId: wsMsg.fromUserId!,
          );

          final message = Message(
            id: DateTime.now().millisecondsSinceEpoch, // WebSocket 实时消息本地 ID，下次拉取会被服务器 ID 替换
            messageKey: wsMsg.messageKey ?? '',
            senderUserId: wsMsg.fromUserId!,
            senderDeviceId: AppConfig.defaultDeviceId,
            encryptedContent: wsMsg.ciphertext!,
            messageType: AppConfig.messageTypeText,
            isPreKeyMessage: wsMsg.isPreKey ?? false,
            sentAt: wsMsg.timestamp,
            decryptedContent: decrypted,
          );

          if (widget.conversationId != null && mounted) {
            ref
                .read(messagesProvider(_chatKey).notifier)
                .addMessage(message);
            _scrollToBottom();
          }
        } catch (e) {
          // 解密失败，刷新消息列表
          if (widget.conversationId != null && mounted) {
            ref
                .read(messagesProvider(_chatKey).notifier)
                .loadMessages();
          }
        }
      }
    });
  }

  void _onScroll() {
    if (widget.conversationId != null &&
        _scrollController.position.pixels >=
            _scrollController.position.maxScrollExtent - 200) {
      // 加载更多历史消息
      ref.read(messagesProvider(_chatKey).notifier).loadMore();
    }
  }

  Future<void> _sendMessage() async {
    final text = _messageController.text.trim();
    if (text.isEmpty || _isSending) return;

    setState(() => _isSending = true);

    try {
      // 加密消息
      final encryptedContent = await _signalService.encryptMessage(
        plaintext: text,
        recipientUserId: widget.contactId,
      );

      // 发送消息
      final result = await _messageService.sendMessage(
        recipientUserId: widget.contactId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeText,
      );

      // 创建本地消息对象并添加到列表
      final message = Message(
        id: result['message_id'],
        messageKey: result['message_key'],
        senderUserId: ref.read(userIdProvider)!,
        senderDeviceId: AppConfig.defaultDeviceId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeText,
        isPreKeyMessage: false,
        sentAt: result['sent_at'],
        decryptedContent: text,
      );

      if (widget.conversationId != null) {
        // 已有会话，直接添加消息
        ref
            .read(messagesProvider(_chatKey).notifier)
            .addMessage(message);
      } else {
        // 新会话，获取返回的 conversationId 后刷新会话列表
        final conversationId = result['conversation_id'];
        if (conversationId != null && mounted) {
          // 刷新会话列表
          ref.invalidate(conversationsProvider);

          // 显示成功提示
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('消息发送成功！'),
              duration: Duration(seconds: 1),
            ),
          );

          // 使用新的 conversationId 替换当前页面
          Navigator.pushReplacement(
            context,
            MaterialPageRoute(
              builder: (context) => ChatScreen(
                conversationId: conversationId,
                contactId: widget.contactId,
                contactName: widget.contactName,
                contactAvatar: widget.contactAvatar,
              ),
            ),
          );
          return; // 退出，避免执行后续代码
        }
      }

      _messageController.clear();
      _scrollToBottom();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送失败: ${e.toString()}')),
        );
      }
    } finally {
      setState(() => _isSending = false);
    }
  }

  void _scrollToBottom() {
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      );
    }
  }

  String _formatTime(int timestamp) {
    final date = DateTime.fromMillisecondsSinceEpoch(timestamp * 1000);
    return DateFormat('HH:mm').format(date);
  }

  Widget _buildInputArea(ThemeData theme) {
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.05),
            offset: const Offset(0, -2),
            blurRadius: 4,
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.add_circle_outline),
              onPressed: () {
                // TODO: 显示附件选项（图片、文件等）
              },
            ),
            Expanded(
              child: TextField(
                controller: _messageController,
                decoration: InputDecoration(
                  hintText: '输入消息...',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                  filled: true,
                  fillColor: theme.colorScheme.surfaceVariant.withOpacity(0.5),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                ),
                maxLines: null,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _sendMessage(),
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              icon: _isSending
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send),
              onPressed: _isSending ? null : _sendMessage,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentUserId = ref.watch(userIdProvider);
    final theme = Theme.of(context);

    // 如果没有传入 conversationId，允许直接发送消息（会自动创建会话）
    if (widget.conversationId == null) {
      return Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => Navigator.pop(context),
          ),
          title: Row(
            children: [
              CircleAvatar(
                radius: 18,
                backgroundColor: theme.colorScheme.primaryContainer,
                backgroundImage: widget.contactAvatar != null
                    ? NetworkImage(widget.contactAvatar!)
                    : null,
                child: widget.contactAvatar == null
                    ? Text(
                        widget.contactName[0].toUpperCase(),
                        style: TextStyle(
                          color: theme.colorScheme.onPrimaryContainer,
                          fontSize: 16,
                        ),
                      )
                    : null,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  widget.contactName,
                  style: const TextStyle(fontSize: 18),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
        body: Column(
          children: [
            Expanded(
              child: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.chat_bubble_outline,
                      size: 80,
                      color:
                          theme.colorScheme.onSurfaceVariant.withOpacity(0.5),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      '开始新的对话',
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '发送第一条消息开始聊天',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color:
                            theme.colorScheme.onSurfaceVariant.withOpacity(0.7),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            _buildInputArea(theme),
          ],
        ),
      );
    }

    final messagesAsync = ref.watch(messagesProvider(_chatKey));

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            CircleAvatar(
              radius: 18,
              backgroundColor: theme.colorScheme.primaryContainer,
              backgroundImage: widget.contactAvatar != null
                  ? NetworkImage(widget.contactAvatar!)
                  : null,
              child: widget.contactAvatar == null
                  ? Text(
                      widget.contactName[0].toUpperCase(),
                      style: TextStyle(
                        color: theme.colorScheme.onPrimaryContainer,
                        fontSize: 16,
                      ),
                    )
                  : null,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                widget.contactName,
                style: const TextStyle(fontSize: 18),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.more_vert),
            onPressed: () {
              // TODO: 显示更多选项
            },
          ),
        ],
      ),
      body: Column(
        children: [
          // 消息列表
          Expanded(
            child: messagesAsync.when(
              data: (messages) {
                if (messages.isEmpty) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.chat_bubble_outline,
                          size: 80,
                          color: theme.colorScheme.onSurfaceVariant
                              .withOpacity(0.5),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          '暂无消息',
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  );
                }

                return ListView.builder(
                  controller: _scrollController,
                  reverse: true,
                  padding: const EdgeInsets.all(16),
                  itemCount: messages.length,
                  itemBuilder: (context, index) {
                    final message = messages[index];
                    final isMine = message.senderUserId == currentUserId;

                    return _MessageBubble(
                      message: message,
                      isMine: isMine,
                      formatTime: _formatTime,
                    );
                  },
                );
              },
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, stack) => Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.error_outline,
                        size: 64, color: theme.colorScheme.error),
                    const SizedBox(height: 16),
                    Text('加载失败: ${error.toString()}'),
                    const SizedBox(height: 16),
                    ElevatedButton(
                      onPressed: () => ref
                          .read(
                              messagesProvider(_chatKey).notifier)
                          .loadMessages(),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // 输入框
          _buildInputArea(theme),
        ],
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  final Message message;
  final bool isMine;
  final String Function(int) formatTime;

  const _MessageBubble({
    required this.message,
    required this.isMine,
    required this.formatTime,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        mainAxisAlignment:
            isMine ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!isMine) ...[
            CircleAvatar(
              radius: 16,
              backgroundColor: theme.colorScheme.primaryContainer,
              child: Text(
                'U',
                style: TextStyle(
                  color: theme.colorScheme.onPrimaryContainer,
                  fontSize: 12,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Column(
              crossAxisAlignment:
                  isMine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
              children: [
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: BoxDecoration(
                    color: isMine
                        ? theme.colorScheme.primary
                        : theme.colorScheme.surfaceVariant,
                    borderRadius: BorderRadius.only(
                      topLeft: const Radius.circular(18),
                      topRight: const Radius.circular(18),
                      bottomLeft: isMine
                          ? const Radius.circular(18)
                          : const Radius.circular(4),
                      bottomRight: isMine
                          ? const Radius.circular(4)
                          : const Radius.circular(18),
                    ),
                  ),
                  child: Text(
                    message.decryptedContent ?? '[加密消息]',
                    style: TextStyle(
                      color: isMine
                          ? theme.colorScheme.onPrimary
                          : theme.colorScheme.onSurface,
                      fontSize: 16,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      formatTime(message.sentAt),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    if (isMine) ...[
                      const SizedBox(width: 4),
                      Icon(
                        message.isRead
                            ? Icons.done_all
                            : message.isDelivered
                                ? Icons.done_all
                                : Icons.done,
                        size: 14,
                        color: message.isRead
                            ? theme.colorScheme.primary
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          if (isMine) ...[
            const SizedBox(width: 8),
            CircleAvatar(
              radius: 16,
              backgroundColor: theme.colorScheme.primaryContainer,
              child: Text(
                'M',
                style: TextStyle(
                  color: theme.colorScheme.onPrimaryContainer,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
