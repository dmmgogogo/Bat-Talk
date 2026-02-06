import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../models/friend_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../utils/dialogs.dart';
import '../chat/chat_screen.dart';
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
    return Scaffold(
      appBar: AppBar(
        title: const Text('好友'),
        bottom: TabBar(
          controller: _tabController,
          tabs: const [
            Tab(text: '好友列表'),
            Tab(text: '新的好友'),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.person_add),
            onPressed: () => _showAddFriendDialog(context),
            tooltip: '添加好友',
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

    return friendsAsync.when(
      data: (friends) {
        // 过滤出已接受的好友
        final acceptedFriends =
            friends.where((f) => f.status == FriendStatus.accepted).toList();

        if (acceptedFriends.isEmpty) {
          return _buildEmptyState(
            icon: Icons.people_outline,
            message: '暂无好友',
            subMessage: '点击右上角添加好友',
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
            Text('加载失败: $error'),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: () => ref.read(friendListProvider.notifier).refresh(),
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  /// 待处理好友请求
  Widget _buildPendingRequests() {
    final requestsAsync = ref.watch(pendingRequestsProvider);

    return requestsAsync.when(
      data: (requests) {
        if (requests.isEmpty) {
          return _buildEmptyState(
            icon: Icons.inbox_outlined,
            message: '暂无新的好友请求',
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
            Text('加载失败: $error'),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: () =>
                  ref.read(pendingRequestsProvider.notifier).refresh(),
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  /// 好友项
  Widget _buildFriendTile(Friend friend) {
    final theme = Theme.of(context);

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
            const PopupMenuItem(
              value: 'delete',
              child: Row(
                children: [
                  Icon(Icons.person_remove),
                  SizedBox(width: 8),
                  Text('删除好友'),
                ],
              ),
            ),
            const PopupMenuItem(
              value: 'block',
              child: Row(
                children: [
                  Icon(Icons.block),
                  SizedBox(width: 8),
                  Text('屏蔽好友'),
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
    final isReceived = !request.isInitiator;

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
                      Text(
                        request.displayName,
                        style: theme.textTheme.titleMedium,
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
            if (request.message != null) ...[
              const SizedBox(height: 12),
              Text(
                request.message!,
                style: theme.textTheme.bodyMedium,
              ),
            ],
            if (isReceived) ...[
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => _rejectRequest(request.userId),
                    child: const Text('拒绝'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => _acceptRequest(request.userId),
                    child: const Text('接受'),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 12),
              Text(
                '等待对方确认',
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
    final usernameController = TextEditingController();
    final messageController = TextEditingController();

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('添加好友'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: usernameController,
              decoration: const InputDecoration(
                labelText: '用户名',
                hintText: '输入对方的用户名',
                border: OutlineInputBorder(),
                prefixIcon: Icon(Icons.person),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: messageController,
              maxLines: 3,
              maxLength: 200,
              decoration: const InputDecoration(
                labelText: '验证消息（可选）',
                hintText: '介绍一下自己...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final username = usernameController.text.trim();
              if (username.isEmpty) {
                showSnackBar(context, '请输入用户名');
                return;
              }

              Navigator.pop(context);
              await _sendFriendRequest(username, messageController.text.trim());
            },
            child: const Text('发送'),
          ),
        ],
      ),
    );
  }

  /// 发送好友请求
  Future<void> _sendFriendRequest(String username, String message) async {
    try {
      showLoadingDialog(context, message: '发送中...');

      await ref.read(friendListProvider.notifier).sendRequestByUsername(
            username,
            message: message.isNotEmpty ? message : null,
          );

      if (mounted) {
        Navigator.pop(context); // 关闭加载对话框
        showSnackBar(context, '好友请求已发送');
        _tabController.animateTo(1); // 切换到请求列表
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
    try {
      showLoadingDialog(context, message: '处理中...');

      await ref.read(friendListProvider.notifier).acceptRequest(friendId);
      await ref.read(pendingRequestsProvider.notifier).refresh();

      if (mounted) {
        Navigator.pop(context);
        showSnackBar(context, '已接受好友请求');
        _tabController.animateTo(0); // 切换到好友列表
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, '操作失败', e.toString());
      }
    }
  }

  /// 拒绝好友请求
  Future<void> _rejectRequest(int friendId) async {
    try {
      showLoadingDialog(context, message: '处理中...');

      await ref.read(friendListProvider.notifier).rejectRequest(friendId);
      await ref.read(pendingRequestsProvider.notifier).refresh();

      if (mounted) {
        Navigator.pop(context);
        showSnackBar(context, '已拒绝好友请求');
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context);
        showErrorDialog(context, '操作失败', e.toString());
      }
    }
  }

  /// 处理好友操作
  Future<void> _handleFriendAction(String action, Friend friend) async {
    if (action == 'delete') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除好友'),
          content: Text('确定要删除好友「${friend.displayName}」吗？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        try {
          showLoadingDialog(context, message: '删除中...');
          await ref
              .read(friendListProvider.notifier)
              .deleteFriend(friend.userId);
          if (mounted) {
            Navigator.pop(context);
            showSnackBar(context, '已删除好友');
          }
        } catch (e) {
          if (mounted) {
            Navigator.pop(context);
            showErrorDialog(context, '删除失败', e.toString());
          }
        }
      }
    } else if (action == 'block') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('屏蔽好友'),
          content: Text('确定要屏蔽「${friend.displayName}」吗？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('屏蔽'),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        try {
          showLoadingDialog(context, message: '屏蔽中...');
          await ref
              .read(friendListProvider.notifier)
              .blockFriend(friend.userId);
          if (mounted) {
            Navigator.pop(context);
            showSnackBar(context, '已屏蔽好友');
          }
        } catch (e) {
          if (mounted) {
            Navigator.pop(context);
            showErrorDialog(context, '屏蔽失败', e.toString());
          }
        }
      }
    }
  }
}
