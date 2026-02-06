import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../models/friend_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../utils/dialogs.dart';
import '../chat/chat_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

class FriendsScreen extends ConsumerStatefulWidget {
  const FriendsScreen({super.key});

  @override
  ConsumerState<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends ConsumerState<FriendsScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));

    return Scaffold(
      appBar: AppBar(
        title: Text(text.t('friends_title')),
        bottom: TabBar(
          controller: _tabController,
          tabs: [
            Tab(text: text.t('friends_tab_list')),
            Tab(text: text.t('friends_tab_new')),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.person_add),
            onPressed: () => _showAddFriendDialog(context),
            tooltip: text.t('friends_add'),
          ),
        ],
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          AppSkin.background(child: _buildFriendList()),
          AppSkin.background(child: _buildPendingRequests()),
        ],
      ),
    );
  }

  /// 好友列表
  Widget _buildFriendList() {
    final friendsAsync = ref.watch(friendListProvider);
    final text = AppText(ref.watch(appLanguageProvider));

    return friendsAsync.when(
      data: (friends) {
        // 过滤出已接受的好友
        final acceptedFriends =
            friends.where((f) => f.status == FriendStatus.accepted).toList();

        if (acceptedFriends.isEmpty) {
          return _buildEmptyState(
            icon: Icons.people_outline,
            message: text.t('friends_empty'),
            subMessage: text.t('friends_empty_hint'),
          );
        }

        return RefreshIndicator(
          onRefresh: () => ref.read(friendListProvider.notifier).refresh(),
          child: ListView.builder(
            itemCount: acceptedFriends.length,
            itemBuilder: (context, index) {
              final friend = acceptedFriends[index];
              return _buildFriendTile(friend);
            },
          ),
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, stack) => Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.error_outline,
                size: 48, color: Theme.of(context).colorScheme.error),
            const SizedBox(height: 16),
            Text('${text.t('load_failed')}: $error'),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: () => ref.read(friendListProvider.notifier).refresh(),
              child: Text(text.t('retry')),
            ),
          ],
        ),
      ),
    );
  }

  /// 待处理好友请求
  Widget _buildPendingRequests() {
    final requestsAsync = ref.watch(pendingRequestsProvider);
    final text = AppText(ref.watch(appLanguageProvider));

    return requestsAsync.when(
      data: (requests) {
        if (requests.isEmpty) {
          return _buildEmptyState(
            icon: Icons.inbox_outlined,
            message: text.t('friends_requests_empty'),
          );
        }

        return RefreshIndicator(
          onRefresh: () => ref.read(pendingRequestsProvider.notifier).refresh(),
          child: ListView.builder(
            itemCount: requests.length,
            itemBuilder: (context, index) {
              final request = requests[index];
              return _buildRequestTile(request);
            },
          ),
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, stack) => Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.error_outline, size: 48),
            const SizedBox(height: 16),
            Text('${text.t('load_failed')}: $error'),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: () =>
                  ref.read(pendingRequestsProvider.notifier).refresh(),
              child: Text(text.t('retry')),
            ),
          ],
        ),
      ),
    );
  }

  /// 好友项
  Widget _buildFriendTile(Friend friend) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
      decoration: AppSkin.panelDecoration(context),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: theme.colorScheme.primaryContainer,
          backgroundImage:
              friend.avatar != null ? NetworkImage(friend.avatar!) : null,
          child: friend.avatar == null
              ? Text(
                  friend.displayName.isNotEmpty
                      ? friend.displayName[0].toUpperCase()
                      : 'U',
                  style: TextStyle(color: theme.colorScheme.onPrimaryContainer),
                )
              : null,
        ),
        title: Text(friend.displayName),
        subtitle: Text(friend.username),
        onTap: () {
          final conversationsAsync = ref.read(conversationsProvider);

          int? conversationId;
          conversationsAsync.whenData((conversations) {
            try {
              final existingConversation = conversations.firstWhere(
                (conv) => conv.contactUserId == friend.userId,
              );
              conversationId = existingConversation.id;
            } catch (e) {
              conversationId = null;
            }
          });

          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => ChatScreen(
                conversationId: conversationId,
                contactId: friend.userId,
                contactName: friend.displayName,
                contactAvatar: friend.avatar,
              ),
            ),
          );
        },
        trailing: PopupMenuButton(
          itemBuilder: (context) => [
            PopupMenuItem(
              value: 'delete',
              child: Row(
                children: [
                  const Icon(Icons.person_remove),
                  const SizedBox(width: 8),
                  Text(text.t('friends_delete')),
                ],
              ),
            ),
            PopupMenuItem(
              value: 'block',
              child: Row(
                children: [
                  const Icon(Icons.block),
                  const SizedBox(width: 8),
                  Text(text.t('friends_block')),
                ],
              ),
            ),
          ],
          onSelected: (value) => _handleFriendAction(value, friend),
        ),
      ),
    );
  }

  /// 好友请求项
  Widget _buildRequestTile(Friend request) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final isReceived = !request.isInitiator;
    final isRejected = request.status == FriendStatus.rejected;

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: theme.colorScheme.primaryContainer,
                  backgroundImage: request.avatar != null
                      ? NetworkImage(request.avatar!)
                      : null,
                  child: request.avatar == null
                      ? Text(
                          request.displayName[0].toUpperCase(),
                          style: TextStyle(
                              color: theme.colorScheme.onPrimaryContainer),
                        )
                      : null,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              request.displayName,
                              style: theme.textTheme.titleMedium,
                            ),
                          ),
                          // 方向标签：我发起的 / 对方发起的
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: isReceived
                                  ? theme.colorScheme.tertiaryContainer
                                  : theme.colorScheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              isReceived ? '收到' : '已发送',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: isReceived
                                    ? theme.colorScheme.onTertiaryContainer
                                    : theme.colorScheme.onSecondaryContainer,
                              ),
                            ),
                          ),
                        ],
                      ),
                      Text(
                        request.username,
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (request.message != null && request.message!.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                '留言: ${request.message!}',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 12),
            // 根据状态显示不同操作区域
            if (isRejected) ...[
              // 已拒绝状态
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    isReceived ? '你已拒绝该请求' : '对方已拒绝',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                  if (!isReceived)
                    TextButton(
                      onPressed: () => _resendFriendRequest(request),
                      child: const Text('重新申请'),
                    ),
                ],
              ),
            ] else if (isReceived) ...[
              // 收到的待处理请求
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => _rejectRequest(request.userId),
                    child: Text(text.t('friends_reject')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => _acceptRequest(request.userId),
                    child: Text(text.t('friends_accept')),
                  ),
                ],
              ),
            ] else ...[
              // 自己发出的待处理请求
              Text(
                text.t('friends_waiting'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.secondary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 空状态
  Widget _buildEmptyState({
    required IconData icon,
    required String message,
    String? subMessage,
  }) {
    final theme = Theme.of(context);

    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        decoration: AppSkin.panelDecoration(context),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 80,
              color: theme.colorScheme.onSurfaceVariant.withOpacity(0.5),
            ),
            const SizedBox(height: 16),
            Text(
              message,
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (subMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                subMessage,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant.withOpacity(0.7),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 显示添加好友对话框
  void _showAddFriendDialog(BuildContext context) {
    final text = AppText(ref.read(appLanguageProvider));
    final usernameController = TextEditingController();
    final messageController = TextEditingController();

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(text.t('friends_add_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: usernameController,
              decoration: InputDecoration(
                labelText: text.t('friends_username'),
                hintText: text.t('friends_username_hint'),
                border: const OutlineInputBorder(),
                prefixIcon: const Icon(Icons.person),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: messageController,
              maxLines: 3,
              maxLength: 200,
              decoration: InputDecoration(
                labelText: text.t('friends_verify_message'),
                hintText: text.t('friends_verify_hint'),
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(text.t('cancel')),
          ),
          FilledButton(
            onPressed: () async {
              final username = usernameController.text.trim();
              if (username.isEmpty) {
                showSnackBar(context, text.t('friends_username'));
                return;
              }

              Navigator.pop(context);
              await _sendFriendRequest(username, messageController.text.trim());
            },
            child: Text(text.t('friends_send')),
          ),
        ],
      ),
    );
  }

  /// 发送好友请求
  Future<void> _sendFriendRequest(String username, String message) async {
    final text = AppText(ref.read(appLanguageProvider));
    try {
      showLoadingDialog(context, message: text.t('friends_send_loading'));

      await ref.read(friendListProvider.notifier).sendRequestByUsername(
            username,
            message: message.isNotEmpty ? message : null,
          );

      if (mounted) {
        Navigator.pop(context); // 关闭加载对话框
        showSnackBar(context, text.t('friends_sent'));
        _tabController.animateTo(1); // 切换到请求列表
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, text.t('update_failed'), e.toString());
      }
    }
  }

  /// 重新发送好友请求（被拒绝后）
  Future<void> _resendFriendRequest(Friend friend) async {
    try {
      showLoadingDialog(context, message: '发送中...');

      await ref
          .read(friendListProvider.notifier)
          .sendRequestByUsername(friend.username);
      await ref.read(pendingRequestsProvider.notifier).refresh();

      if (mounted) {
        Navigator.pop(context);
        showSnackBar(context, '已重新发送好友请求');
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, '发送失败', e.toString());
      }
    }
  }

  /// 接受好友请求
  Future<void> _acceptRequest(int friendId) async {
    final text = AppText(ref.read(appLanguageProvider));
    try {
      showLoadingDialog(context, message: text.t('friends_processing'));

      await ref.read(friendListProvider.notifier).acceptRequest(friendId);
      await ref.read(pendingRequestsProvider.notifier).refresh();

      if (mounted) {
        Navigator.pop(context);
        showSnackBar(context, text.t('friends_accept_success'));
        _tabController.animateTo(0); // 切换到好友列表
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, text.t('friends_action_failed'), e.toString());
      }
    }
  }

  /// 拒绝好友请求
  Future<void> _rejectRequest(int friendId) async {
    final text = AppText(ref.read(appLanguageProvider));
    try {
      showLoadingDialog(context, message: text.t('friends_processing'));

      await ref.read(friendListProvider.notifier).rejectRequest(friendId);
      await ref.read(pendingRequestsProvider.notifier).refresh();

      if (mounted) {
        Navigator.pop(context);
        showSnackBar(context, text.t('friends_reject_success'));
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, text.t('friends_action_failed'), e.toString());
      }
    }
  }

  /// 处理好友操作
  Future<void> _handleFriendAction(String action, Friend friend) async {
    final text = AppText(ref.read(appLanguageProvider));
    if (action == 'delete') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(text.t('friends_delete')),
          content: Text(
            text.t('friends_delete_confirm').replaceAll('{name}', friend.displayName),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(text.t('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(text.t('friends_delete')),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        try {
          showLoadingDialog(context, message: text.t('friends_delete_loading'));
          await ref
              .read(friendListProvider.notifier)
              .deleteFriend(friend.userId);
          if (mounted) {
            Navigator.pop(context);
            showSnackBar(context, text.t('friends_delete_success'));
          }
        } catch (e) {
          if (mounted) {
            Navigator.pop(context);
            showErrorDialog(context, text.t('friends_delete_failed'), e.toString());
          }
        }
      }
    } else if (action == 'block') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(text.t('friends_block')),
          content: Text(
            text.t('friends_block_confirm').replaceAll('{name}', friend.displayName),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(text.t('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(text.t('friends_block')),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        try {
          showLoadingDialog(context, message: text.t('friends_block_loading'));
          await ref
              .read(friendListProvider.notifier)
              .blockFriend(friend.userId);
          if (mounted) {
            Navigator.pop(context);
            showSnackBar(context, text.t('friends_block_success'));
          }
        } catch (e) {
          if (mounted) {
            Navigator.pop(context);
            showErrorDialog(context, text.t('friends_block_failed'), e.toString());
          }
        }
      }
    }
  }
}
