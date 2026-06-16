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
  static const double _tileDividerIndent = 90;
  static const double _searchBarHeight = 42;
  late TabController _tabController;
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));

    return Scaffold(
      appBar: AppBar(
        title: Text(text.t('friends_title')),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(108),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: SizedBox(
                  height: _searchBarHeight,
                  child: TextField(
                    controller: _searchController,
                    onChanged: (value) => setState(
                        () => _searchQuery = value.trim().toLowerCase()),
                    decoration: InputDecoration(
                      hintText: text.t('search'),
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _searchQuery.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.close),
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _searchQuery = '');
                              },
                            )
                          : null,
                      filled: true,
                      fillColor: Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest
                          .withValues(alpha: 0.7),
                      contentPadding: const EdgeInsets.symmetric(vertical: 0),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(22),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ),
              TabBar(
                controller: _tabController,
                tabs: [
                  Tab(text: text.t('friends_tab_list')),
                  Tab(text: text.t('friends_tab_new')),
                ],
              ),
            ],
          ),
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
        final acceptedFriends = friends.where((f) {
          if (f.status != FriendStatus.accepted) return false;
          return _matchesFriendQuery(f);
        }).toList();
        final blockedFriends = friends.where((f) {
          if (f.status != FriendStatus.blocked) return false;
          return _matchesFriendQuery(f);
        }).toList();

        if (acceptedFriends.isEmpty && blockedFriends.isEmpty) {
          return _buildEmptyState(
            icon: Icons.people_outline,
            message: text.t('friends_empty'),
            subMessage: text.t('friends_empty_hint'),
            topOffset: 96,
          );
        }

        return RefreshIndicator(
          onRefresh: () => ref.read(friendListProvider.notifier).refresh(),
          child: ListView(
            children: [
              ...acceptedFriends.asMap().entries.map(
                    (entry) => _buildFriendTile(
                      entry.value,
                      showDivider: (acceptedFriends.length == 1 &&
                              blockedFriends.isEmpty) ||
                          entry.key != acceptedFriends.length - 1 ||
                          blockedFriends.isNotEmpty,
                    ),
                  ),
              if (blockedFriends.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
                  child: Text(
                    text.t('friends_blocked_section'),
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: Theme.of(context).colorScheme.outline,
                        ),
                  ),
                ),
                ...blockedFriends.asMap().entries.map(
                      (entry) => _buildBlockedTile(
                        entry.value,
                        text,
                        showDivider: blockedFriends.length == 1 ||
                            entry.key != blockedFriends.length - 1,
                      ),
                    ),
              ],
            ],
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
        final filteredRequests =
            requests.where((request) => _matchesFriendQuery(request)).toList();
        if (filteredRequests.isEmpty) {
          return _buildEmptyState(
            icon: Icons.inbox_outlined,
            message: text.t('friends_requests_empty'),
            topOffset: 96,
          );
        }

        return RefreshIndicator(
          onRefresh: () => ref.read(pendingRequestsProvider.notifier).refresh(),
          child: ListView.builder(
            itemCount: filteredRequests.length,
            itemBuilder: (context, index) {
              final request = filteredRequests[index];
              return _buildRequestTile(
                request,
                showDivider: filteredRequests.length == 1 ||
                    index != filteredRequests.length - 1,
              );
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

  bool _matchesFriendQuery(Friend friend) {
    if (_searchQuery.isEmpty) return true;
    final display = friend.displayName.toLowerCase();
    final username = friend.username.toLowerCase();
    return display.contains(_searchQuery) || username.contains(_searchQuery);
  }

  String _formatLastSeen(DateTime? lastSeenAt, AppText text) {
    if (lastSeenAt == null) return text.t('last_seen_recently');
    final now = DateTime.now();
    final diff = now.difference(lastSeenAt);

    if (diff.inMinutes < 2) return text.t('online');
    if (diff.inMinutes < 60) {
      return text
          .t('last_seen_minutes_ago')
          .replaceAll('{count}', '${diff.inMinutes}');
    }
    if (diff.inHours < 24) {
      return text
          .t('last_seen_hours_ago')
          .replaceAll('{count}', '${diff.inHours}');
    }
    if (diff.inDays == 1) return text.t('last_seen_yesterday');
    if (diff.inDays < 30) {
      return text
          .t('last_seen_days_ago')
          .replaceAll('{count}', '${diff.inDays}');
    }
    return text.t('last_seen_long_ago');
  }

  /// 好友项
  Widget _buildFriendTile(Friend friend, {required bool showDivider}) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final lastSeenText = _formatLastSeen(friend.lastSeenAt, text);
    final isOnline = friend.lastSeenAt != null &&
        DateTime.now().difference(friend.lastSeenAt!).inMinutes < 2;
    final hasAvatar = friend.avatar != null && friend.avatar!.trim().isNotEmpty;
    final avatarBg =
        AppSkin.avatarColorFromSeed('${friend.userId}-${friend.username}');

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          leading: Stack(
            children: [
              CircleAvatar(
                radius: 26,
                backgroundColor: hasAvatar ? null : avatarBg,
                backgroundImage:
                    hasAvatar ? NetworkImage(friend.avatar!) : null,
                child: !hasAvatar
                    ? Text(
                        friend.displayName.isNotEmpty
                            ? friend.displayName[0].toUpperCase()
                            : 'U',
                        style: AppSkin.avatarMonogramStyle(),
                      )
                    : null,
              ),
              if (isOnline)
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: Colors.green,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: theme.scaffoldBackgroundColor,
                        width: 2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          title: Text(
            friend.displayName,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          subtitle: Text(
            lastSeenText.isNotEmpty ? lastSeenText : friend.username,
            style: TextStyle(
              color:
                  isOnline ? Colors.green : theme.colorScheme.onSurfaceVariant,
              fontSize: 12,
            ),
          ),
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
                  contactAvatar:
                      (friend.avatar != null && friend.avatar!.isNotEmpty)
                          ? friend.avatar
                          : null,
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
        if (showDivider)
          Divider(
            height: 1,
            indent: _tileDividerIndent,
            endIndent: 16,
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
          ),
      ],
    );
  }

  /// 已屏蔽用户项（仅显示取消屏蔽）
  Widget _buildBlockedTile(
    Friend friend,
    AppText text, {
    required bool showDivider,
  }) {
    final theme = Theme.of(context);
    final hasAvatar = friend.avatar != null && friend.avatar!.trim().isNotEmpty;
    final avatarBg =
        AppSkin.avatarColorFromSeed('${friend.userId}-${friend.username}');
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          leading: CircleAvatar(
            radius: 26,
            backgroundColor: hasAvatar ? null : avatarBg,
            backgroundImage: hasAvatar ? NetworkImage(friend.avatar!) : null,
            child: !hasAvatar
                ? Text(
                    friend.displayName.isNotEmpty
                        ? friend.displayName[0].toUpperCase()
                        : '?',
                    style: AppSkin.avatarMonogramStyle(),
                  )
                : null,
          ),
          title: Text(
            friend.displayName,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          subtitle: Text(friend.username, style: theme.textTheme.bodySmall),
          trailing: TextButton(
            onPressed: () => _handleUnblock(friend, text),
            child: Text(text.t('friends_unblock')),
          ),
        ),
        if (showDivider)
          Divider(
            height: 1,
            indent: _tileDividerIndent,
            endIndent: 16,
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
          ),
      ],
    );
  }

  Future<void> _handleUnblock(Friend friend, AppText text) async {
    try {
      await ref.read(friendListProvider.notifier).unblockFriend(friend.userId);
      if (mounted) {
        showSnackBar(context, text.t('friends_unblock_success'));
      }
    } catch (e) {
      if (mounted) {
        showErrorDialog(context, text.t('friends_action_failed'), e.toString());
      }
    }
  }

  /// 好友请求项
  Widget _buildRequestTile(Friend request, {required bool showDivider}) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final isReceived = !request.isInitiator;
    final isRejected = request.status == FriendStatus.rejected;
    final hasAvatar =
        request.avatar != null && request.avatar!.trim().isNotEmpty;
    final avatarBg =
        AppSkin.avatarColorFromSeed('${request.userId}-${request.username}');

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  CircleAvatar(
                    radius: 24,
                    backgroundColor: hasAvatar ? null : avatarBg,
                    backgroundImage:
                        hasAvatar ? NetworkImage(request.avatar!) : null,
                    child: !hasAvatar
                        ? Text(
                            request.displayName.isNotEmpty
                                ? request.displayName[0].toUpperCase()
                                : 'U',
                            style: AppSkin.avatarMonogramStyle(),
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
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '@${request.username}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 方向标签：我发起的 / 对方发起的
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: (isReceived
                              ? theme.colorScheme.primary
                              : theme.colorScheme.secondary)
                          .withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      isReceived
                          ? text.t('friends_received')
                          : text.t('friends_sent'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: isReceived
                            ? theme.colorScheme.primary
                            : theme.colorScheme.secondary,
                      ),
                    ),
                  ),
                ],
              ),
              if (request.message != null && request.message!.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest
                        .withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(10),
                    border: Border(
                      left: BorderSide(
                        color: theme.colorScheme.primary.withValues(alpha: 0.5),
                        width: 3,
                      ),
                    ),
                  ),
                  child: Text(
                    request.message!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.35,
                    ),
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
                      isReceived
                          ? text.t('friends_rejected_self')
                          : text.t('friends_rejected_other'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                    if (!isReceived)
                      TextButton(
                        onPressed: () => _resendFriendRequest(request),
                        child: Text(text.t('friends_resend')),
                      ),
                  ],
                ),
              ] else if (isReceived) ...[
                // 收到的待处理请求
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => _rejectRequest(request.userId),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: theme.colorScheme.error,
                          side: BorderSide(
                            color:
                                theme.colorScheme.error.withValues(alpha: 0.5),
                          ),
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        child: Text(text.t('friends_reject')),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        onPressed: () => _acceptRequest(request.userId),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        child: Text(text.t('friends_accept')),
                      ),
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
        if (showDivider)
          Divider(
            height: 1,
            indent: _tileDividerIndent,
            endIndent: 16,
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
          ),
      ],
    );
  }

  /// 空状态
  Widget _buildEmptyState({
    required IconData icon,
    required String message,
    String? subMessage,
    double topOffset = 0,
  }) {
    final theme = Theme.of(context);
    final card = Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      decoration: AppSkin.panelDecoration(context),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 80,
            color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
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
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ),
          ],
        ],
      ),
    );

    if (topOffset > 0) {
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.only(top: topOffset),
          child: card,
        ),
      );
    }

    return Center(child: card);
  }

  /// 解析后端错误为友好文案
  String _friendlyError(String raw) {
    final msg = raw.replaceFirst('Exception: ', '');
    if (msg.contains('不能添加自己')) return 'You cannot add yourself as a friend';
    if (msg.contains('用户不存在')) return 'User not found';
    if (msg.contains('已经是好友') || msg.contains('already')) {
      return 'Already friends or request pending';
    }
    if (msg.contains('请提供用户名')) return 'Please enter a username';
    if (msg.contains('发送好友请求失败')) return 'Request failed, please try again';
    return msg;
  }

  /// 显示添加好友对话框
  void _showAddFriendDialog(BuildContext context) {
    final text = AppText(ref.read(appLanguageProvider));
    final usernameController = TextEditingController();
    final messageController = TextEditingController();

    showDialog(
      context: context,
      builder: (dialogContext) {
        return _AddFriendDialog(
          text: text,
          usernameController: usernameController,
          messageController: messageController,
          onSend: () async {
            final username = usernameController.text.trim();
            if (username.isEmpty) {
              return 'Please enter a username';
            }
            try {
              await ref.read(friendListProvider.notifier).sendRequestByUsername(
                    username,
                    message: messageController.text.trim().isNotEmpty
                        ? messageController.text.trim()
                        : null,
                  );
              return null; // 成功
            } catch (e) {
              return _friendlyError(e.toString());
            }
          },
          onSuccess: () {
            Navigator.pop(dialogContext);
            showSnackBar(context, text.t('friends_sent'));
            _tabController.animateTo(1);
          },
        );
      },
    );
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
            text
                .t('friends_delete_confirm')
                .replaceAll('{name}', friend.displayName),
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
            showErrorDialog(
                context, text.t('friends_delete_failed'), e.toString());
          }
        }
      }
    } else if (action == 'block') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(text.t('friends_block')),
          content: Text(
            text
                .t('friends_block_confirm')
                .replaceAll('{name}', friend.displayName),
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
            showErrorDialog(
                context, text.t('friends_block_failed'), e.toString());
          }
        }
      }
    }
  }
}

/// 添加好友对话框（支持内联错误提示）
class _AddFriendDialog extends StatefulWidget {
  final AppText text;
  final TextEditingController usernameController;
  final TextEditingController messageController;
  final Future<String?> Function() onSend; // 返回 null=成功, String=错误消息
  final VoidCallback onSuccess;

  const _AddFriendDialog({
    required this.text,
    required this.usernameController,
    required this.messageController,
    required this.onSend,
    required this.onSuccess,
  });

  @override
  State<_AddFriendDialog> createState() => _AddFriendDialogState();
}

class _AddFriendDialogState extends State<_AddFriendDialog> {
  String? _errorText;
  bool _isSending = false;

  Future<void> _handleSend() async {
    setState(() {
      _errorText = null;
      _isSending = true;
    });

    final error = await widget.onSend();

    if (!mounted) return;

    if (error != null) {
      setState(() {
        _errorText = error;
        _isSending = false;
      });
    } else {
      setState(() => _isSending = false);
      widget.onSuccess();
    }
  }

  /// 无边框填充式输入框装饰（Telegram/WhatsApp 风格）
  InputDecoration _fieldDecoration(
    ThemeData theme, {
    required String hint,
    Widget? prefixIcon,
    String? counterText,
  }) {
    final cs = theme.colorScheme;
    OutlineInputBorder base(Color color, double width) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: color, width: width),
        );
    return InputDecoration(
      hintText: hint,
      filled: true,
      fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.6),
      prefixIcon: prefixIcon,
      isDense: true,
      counterText: counterText,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      border: base(Colors.transparent, 0),
      enabledBorder: base(Colors.transparent, 0),
      focusedBorder: base(cs.primary, 1.5),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final t = widget.text;

    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 4),
      contentPadding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
      actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      title: Text(
        t.t('friends_add_title'),
        style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: widget.usernameController,
              autofocus: true,
              textInputAction: TextInputAction.next,
              decoration: _fieldDecoration(
                theme,
                hint: t.t('friends_username_hint'),
                prefixIcon: Icon(
                  Icons.alternate_email,
                  size: 20,
                  color: cs.onSurfaceVariant,
                ),
              ),
              onChanged: (_) {
                if (_errorText != null) setState(() => _errorText = null);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: widget.messageController,
              maxLines: 3,
              maxLength: 200,
              decoration: _fieldDecoration(
                theme,
                hint: t.t('friends_verify_hint'),
                counterText: '',
              ),
            ),
            // 内联错误提示
            if (_errorText != null) ...[
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline, color: cs.error, size: 16),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _errorText!,
                      style: TextStyle(color: cs.error, fontSize: 13),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSending ? null : () => Navigator.pop(context),
          style: TextButton.styleFrom(foregroundColor: cs.onSurfaceVariant),
          child: Text(t.t('cancel')),
        ),
        FilledButton(
          onPressed: _isSending ? null : _handleSend,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          child: _isSending
              ? SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: cs.onPrimary,
                  ),
                )
              : Text(t.t('friends_send')),
        ),
      ],
    );
  }
}
