import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../models/group_model.dart';
import '../../../providers/group_provider.dart';
import '../../../services/auth_service.dart';
import '../../../utils/dialogs.dart';
import '../../theme/app_skin.dart';

class GroupChatScreen extends ConsumerStatefulWidget {
  final int groupId;

  const GroupChatScreen({
    super.key,
    required this.groupId,
  });

  @override
  ConsumerState<GroupChatScreen> createState() => _GroupChatScreenState();
}

class _GroupChatScreenState extends ConsumerState<GroupChatScreen> {
  final TextEditingController _messageController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _messageController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final groupAsync = ref.watch(groupDetailProvider(widget.groupId));
    final messagesAsync = ref.watch(groupMessagesProvider(widget.groupId));

    return Scaffold(
      appBar: AppBar(
        title: groupAsync.when(
          data: (group) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(group.groupName),
              Text(
                '${group.memberCount} 人',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          loading: () => const Text('加载中...'),
          error: (_, __) => const Text('群组'),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.more_vert),
            onPressed: () => _showGroupMenu(context),
          ),
        ],
      ),
      body: AppSkin.background(
        child: Column(
          children: [
            // 消息列表
            Expanded(
              child: messagesAsync.when(
                data: (messages) {
                  if (messages.isEmpty) {
                    return Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 24,
                          vertical: 20,
                        ),
                        decoration: AppSkin.panelDecoration(context),
                        child: const Text('暂无消息\n开始聊天吧！'),
                      ),
                    );
                  }

                  return ListView.builder(
                    controller: _scrollController,
                    reverse: true,
                    padding: const EdgeInsets.all(16),
                    itemCount: messages.length,
                    itemBuilder: (context, index) {
                      final message = messages[messages.length - 1 - index];
                      return _buildMessageBubble(message);
                    },
                  );
                },
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (error, stack) => Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.error_outline, size: 48),
                      const SizedBox(height: 16),
                      Text('加载失败: $error'),
                      const SizedBox(height: 16),
                      ElevatedButton(
                        onPressed: () => ref
                            .read(
                                groupMessagesProvider(widget.groupId).notifier)
                            .refresh(),
                        child: const Text('重试'),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // 输入框
            _buildInputArea(),
          ],
        ),
      ),
    );
  }

  /// 解码群组消息内容（Base64 → 明文）
  String _decodeMessageContent(String ciphertext) {
    try {
      final bytes = base64Decode(ciphertext);
      return utf8.decode(bytes);
    } catch (_) {
      // 兼容非 Base64 内容（旧消息等）
      return ciphertext;
    }
  }

  /// 消息气泡
  Widget _buildMessageBubble(GroupMessage message) {
    final theme = Theme.of(context);
    final timeFormat = DateFormat('HH:mm');
    final currentUserId = AuthService().getCurrentUserId();
    final isMe = message.fromUserId == currentUserId;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment:
            isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          // 发送者名称（仅对方消息显示）
          if (!isMe)
            Padding(
              padding: const EdgeInsets.only(left: 8, bottom: 4),
              child: Text(
                message.fromUsername,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),

          // 消息内容
          Row(
            mainAxisAlignment:
                isMe ? MainAxisAlignment.end : MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: isMe
                        ? theme.colorScheme.primary.withOpacity(0.15)
                        : theme.colorScheme.surfaceContainerHighest
                            .withOpacity(0.9),
                    border: Border.all(
                      color: isMe
                          ? theme.colorScheme.primary.withOpacity(0.3)
                          : theme.colorScheme.outlineVariant.withOpacity(0.8),
                    ),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (message.isRecalled)
                        Text(
                          '消息已撤回',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontStyle: FontStyle.italic,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        )
                      else
                        Text(
                          _decodeMessageContent(message.ciphertext),
                          style: theme.textTheme.bodyMedium,
                        ),
                      const SizedBox(height: 4),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            timeFormat.format(message.sentAt),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          if (message.readCount != null &&
                              message.readCount! > 0) ...[
                            const SizedBox(width: 8),
                            Text(
                              '${message.readCount} 人已读',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.secondary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 输入区域
  Widget _buildInputArea() {
    final theme = Theme.of(context);

    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withOpacity(0.92),
        border: Border(
          top: BorderSide(
            color: theme.colorScheme.secondary.withOpacity(0.16),
          ),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.add_circle_outline),
            onPressed: () {
              // TODO: 添加附件
              showSnackBar(context, '附件功能待实现');
            },
          ),
          Expanded(
            child: TextField(
              controller: _messageController,
              decoration: const InputDecoration(
                hintText: '输入消息...',
                border: InputBorder.none,
              ),
              maxLines: 5,
              minLines: 1,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _sendMessage(),
            ),
          ),
          IconButton(
            icon: Icon(
              Icons.send,
              color: theme.colorScheme.primary,
            ),
            onPressed: _sendMessage,
          ),
        ],
      ),
    );
  }

  /// 发送消息（群组消息以明文发送，Base64 编码传输）
  Future<void> _sendMessage() async {
    final text = _messageController.text.trim();
    if (text.isEmpty) return;

    _messageController.clear();

    try {
      // 明文 Base64 编码
      final encoded = base64Encode(utf8.encode(text));
      final messageKey = 'group-${widget.groupId}-${DateTime.now().millisecondsSinceEpoch}';

      await ref.read(groupMessagesProvider(widget.groupId).notifier).sendMessage(
            messageType: 1, // 文本消息
            ciphertext: encoded,
            messageKey: messageKey,
          );
    } catch (e) {
      if (mounted) {
        showSnackBar(context, '发送失败: $e');
        // 恢复输入框内容
        _messageController.text = text;
      }
    }
  }

  /// 显示群组菜单
  void _showGroupMenu(BuildContext context) {
    showModalBottomSheet(
      context: context,
      builder: (context) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            leading: const Icon(Icons.info),
            title: const Text('群组信息'),
            onTap: () {
              Navigator.pop(context);
              // TODO: 显示群组详情
              showSnackBar(context, '群组详情功能待实现');
            },
          ),
          ListTile(
            leading: const Icon(Icons.people),
            title: const Text('群成员'),
            onTap: () {
              Navigator.pop(context);
              _showGroupMembers();
            },
          ),
          ListTile(
            leading: const Icon(Icons.person_add),
            title: const Text('邀请入群'),
            onTap: () {
              Navigator.pop(context);
              _showInviteDialog();
            },
          ),
          ListTile(
            leading: const Icon(Icons.settings),
            title: const Text('群组设置'),
            onTap: () {
              Navigator.pop(context);
              // TODO: 群组设置
              showSnackBar(context, '群组设置功能待实现');
            },
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.exit_to_app, color: Colors.red),
            title: const Text('退出群组', style: TextStyle(color: Colors.red)),
            onTap: () async {
              Navigator.pop(context);
              final confirmed = await showDialog<bool>(
                context: context,
                builder: (context) => AlertDialog(
                  title: const Text('退出群组'),
                  content: const Text('确定要退出该群组吗？'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('退出'),
                    ),
                  ],
                ),
              );

              if (confirmed == true && mounted) {
                try {
                  showLoadingDialog(context, message: '退出中...');
                  await ref
                      .read(groupListProvider.notifier)
                      .leaveGroup(widget.groupId);
                  if (mounted) {
                    Navigator.pop(context); // 关闭加载对话框
                    Navigator.pop(context); // 返回群组列表
                    showSnackBar(context, '已退出群组');
                  }
                } catch (e) {
                  if (mounted) {
                    Navigator.pop(context);
                    showErrorDialog(context, '退出失败', e.toString());
                  }
                }
              }
            },
          ),
        ],
      ),
    );
  }

  /// 显示邀请码对话框
  void _showInviteDialog() {
    final groupAsync = ref.read(groupDetailProvider(widget.groupId));
    groupAsync.whenData((group) {
      final inviteCode = group.inviteCode ?? '暂无邀请码';

      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('邀请入群'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '群组: ${group.groupName}',
                style: Theme.of(context).textTheme.bodyLarge,
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      inviteCode,
                      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.bold,
                            letterSpacing: 2,
                          ),
                    ),
                    const SizedBox(width: 12),
                    IconButton(
                      icon: const Icon(Icons.copy),
                      tooltip: '复制邀请码',
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: inviteCode));
                        showSnackBar(context, '邀请码已复制到剪贴板');
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '将邀请码分享给好友，对方可通过邀请码加入群组',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    });
  }

  /// 显示群成员列表
  void _showGroupMembers() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (context) => Consumer(
        builder: (context, ref, _) {
          final membersAsync = ref.watch(groupMembersProvider(widget.groupId));

          return DraggableScrollableSheet(
            initialChildSize: 0.7,
            minChildSize: 0.5,
            maxChildSize: 0.9,
            expand: false,
            builder: (context, scrollController) {
              return membersAsync.when(
                data: (members) => Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            '群成员 (${members.length})',
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () => Navigator.pop(context),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        controller: scrollController,
                        itemCount: members.length,
                        itemBuilder: (context, index) {
                          final member = members[index];
                          return ListTile(
                            leading: CircleAvatar(
                              backgroundImage: member.avatar != null
                                  ? NetworkImage(member.avatar!)
                                  : null,
                              child: member.avatar == null
                                  ? Text(member.displayName[0].toUpperCase())
                                  : null,
                            ),
                            title: Text(member.displayName),
                            subtitle: Text(member.role.displayName),
                            trailing: member.isMuted
                                ? const Icon(Icons.mic_off, size: 16)
                                : null,
                          );
                        },
                      ),
                    ),
                  ],
                ),
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (error, _) => Center(child: Text('加载失败: $error')),
              );
            },
          );
        },
      ),
    );
  }
}
