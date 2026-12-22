import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/exceptions.dart';
import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../models/friend_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/last_seen.dart';
import '../security/contact_security_screen.dart';
import '../chat/chat_screen.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/safety_waveform.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/sonar/sonar_search_field.dart';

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
    // 冷启动被好友类推送拉起时，跳转意图早于本页挂载写入，build 里的 listen 收不到，
    // 这里补读一次直接决定初始子标签。此时两个列表 provider 都是新建的，数据本就是最新的，
    // 不需要再 invalidate，避免重复请求。
    // 过期意图（写入时本页不在树上、无人消费的残留）只清不用
    final intent = ref.read(friendsTabIntentProvider);
    final effective = (intent != null && !intent.isExpired) ? intent : null;
    _tabController = TabController(
      length: 2,
      vsync: this,
      initialIndex: effective?.tab.index ?? 0,
    );
    if (intent != null) {
      // initState 里不能直接改 provider，延后一个微任务再消费
      Future.microtask(() => _clearTabIntent(intent));
    }
  }

  /// 消费推送跳转意图：切到目标子标签并强制拉最新数据。
  /// App 在后台时 WebSocket 是断的，不刷新的话用户点进「新的好友」看到的是旧列表。
  void _applyTabIntent(FriendsTabIntent intent) {
    if (!mounted) return;
    if (intent.isExpired) {
      // 残留意图：只清掉，不要把用户拽走
      _clearTabIntent(intent);
      return;
    }
    final target = intent.tab;
    if (_tabController.index != target.index) {
      _tabController.animateTo(target.index);
    }
    ref.invalidate(pendingRequestsProvider);
    if (target == FriendsTab.list) {
      // 好友请求被接受：好友列表里多了一个人，也要一起刷新
      ref.invalidate(friendListProvider);
    }
    _clearTabIntent(intent);
  }

  /// 消费后置空意图，避免用户手动切走后又被拽回来
  void _clearTabIntent(FriendsTabIntent consumed) {
    Future.microtask(() {
      if (!mounted) return;
      // 只清掉自己消费的那条，别覆盖期间新写入的意图
      if (ref.read(friendsTabIntentProvider) == consumed) {
        ref.read(friendsTabIntentProvider.notifier).state = null;
      }
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 监听好友类推送的跳转意图（App 已在前台运行时点通知走这条路径）
    ref.listen(friendsTabIntentProvider, (prev, next) {
      if (next == null) return;
      _applyTabIntent(next);
    });

    final text = AppText(ref.watch(appLanguageProvider));
    final sonar = isSonarSkin(context);

    if (sonar) {
      // 声呐皮肤：去掉标准 AppBar，改用内联 32px 大标题 + 头部图标 + 自绘标签行。
      return Scaffold(
        body: AppSkin.background(
          child: Column(
            children: [
              _sonarFriendsHeader(text),
              Expanded(
                child: TabBarView(
                  controller: _tabController,
                  children: [
                    _buildFriendList(),
                    _buildPendingRequests(),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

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
            icon: Icons.people_alt_rounded,
            message: text.t('friends_empty'),
            subMessage: text.t('friends_empty_hint'),
            topOffset: 96,
          );
        }

        final sonar = isSonarSkin(context);
        return RefreshIndicator(
          onRefresh: () => ref.read(friendListProvider.notifier).refresh(),
          child: ListView(
            padding: sonar ? const EdgeInsets.only(bottom: 120) : null,
            children: [
              ...acceptedFriends.asMap().entries.map(
                (entry) {
                  final showDivider = (acceptedFriends.length == 1 &&
                          blockedFriends.isEmpty) ||
                      entry.key != acceptedFriends.length - 1 ||
                      blockedFriends.isNotEmpty;
                  return desktopRow(
                    onMenu: (anchor) => _sonarFriendActionsSheet(
                        entry.value, text, anchor: anchor),
                    child: sonar
                        ? _sonarFriendTile(entry.value, text,
                            showDivider: showDivider)
                        : _buildFriendTile(entry.value,
                            showDivider: showDivider),
                  );
                },
              ),
              if (blockedFriends.isNotEmpty) ...[
                sonar
                    ? _sonarBlockedLabel(text)
                    : Padding(
                        padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
                        child: Text(
                          text.t('friends_blocked_section'),
                          style:
                              Theme.of(context).textTheme.titleSmall?.copyWith(
                                    color: Theme.of(context).colorScheme.outline,
                                  ),
                        ),
                      ),
                ...blockedFriends.asMap().entries.map(
                  (entry) {
                    final showDivider = blockedFriends.length == 1 ||
                        entry.key != blockedFriends.length - 1;
                    return sonar
                        ? _sonarBlockedTile(entry.value, text,
                            showDivider: showDivider)
                        : _buildBlockedTile(entry.value, text,
                            showDivider: showDivider);
                  },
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
            Text('${text.t('load_failed')}: ${errorText(error)}'),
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
            icon: Icons.person_add_alt_1_rounded,
            message: text.t('friends_requests_empty'),
            subMessage: text.t('friends_requests_empty_hint'),
            topOffset: 96,
          );
        }

        final sonar = isSonarSkin(context);
        return RefreshIndicator(
          onRefresh: () => ref.read(pendingRequestsProvider.notifier).refresh(),
          child: ListView.builder(
            padding: sonar ? const EdgeInsets.only(bottom: 120) : null,
            itemCount: filteredRequests.length,
            itemBuilder: (context, index) {
              final request = filteredRequests[index];
              final showDivider = filteredRequests.length == 1 ||
                  index != filteredRequests.length - 1;
              return sonar
                  ? _sonarRequestTile(request, text, showDivider: showDivider)
                  : _buildRequestTile(request, showDivider: showDivider);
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
            Text('${text.t('load_failed')}: ${errorText(error)}'),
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

  /// 好友项
  Widget _buildFriendTile(Friend friend, {required bool showDivider}) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final lastSeenText =
        formatLastSeen(friend.lastSeenAt, text, online: friend.isOnline);
    final isOnline = isOnlineNow(friend.lastSeenAt, online: friend.isOnline);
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
                    hasAvatar ? NetworkImage(AppConfig.resolveFileUrl(friend.avatar!)) : null,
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

            openChatRoute(
              context,
              target: DetailTarget.chat(friend.userId),
              builder: (context) => ChatScreen(
                conversationId: conversationId,
                contactId: friend.userId,
                contactName: friend.displayName,
                contactAvatar:
                    (friend.avatar != null && friend.avatar!.isNotEmpty)
                        ? friend.avatar
                        : null,
              ),
            );
          },
          trailing: PopupMenuButton(
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'security',
                child: Row(
                  children: [
                    const Icon(Icons.shield_outlined),
                    const SizedBox(width: 8),
                    Text(text.t('safety_title')),
                  ],
                ),
              ),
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
            backgroundImage: hasAvatar ? NetworkImage(AppConfig.resolveFileUrl(friend.avatar!)) : null,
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
                        hasAvatar ? NetworkImage(AppConfig.resolveFileUrl(request.avatar!)) : null,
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

  // ===== 声呐皮肤：好友页头部、标签行、好友/请求/屏蔽行 =====

  /// sonar 头部：32px 大标题 +（搜索/加好友图标）+ 可选搜索框 + 标签行。
  Widget _sonarFriendsHeader(AppText text) {
    final cs = Theme.of(context).colorScheme;
    final friendCount = ref
            .watch(friendListProvider)
            .valueOrNull
            ?.where((f) => f.status == FriendStatus.accepted)
            .length ??
        0;
    final requestCount =
        ref.watch(pendingRequestsProvider).valueOrNull?.length ?? 0;
    final side = DesktopLayout.enabled ? 16.0 : 24.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(
          side, MediaQuery.paddingOf(context).top + 10, side, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  text.t('friends_title'),
                  style: TextStyle(
                    fontSize: DesktopLayout.enabled ? 22 : 32,
                    fontWeight: FontWeight.w600,
                    letterSpacing: DesktopLayout.enabled ? -0.3 : -0.9,
                    color: cs.onSurface,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(Icons.person_add, color: cs.primary),
                tooltip: text.t('friends_add'),
                onPressed: () => _showAddFriendDialog(context),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 常驻搜索框（与其它皮肤一致）
          _sonarSearchField(text),
          const SizedBox(height: 14),
          _sonarTabRow(text, friendCount, requestCount),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  Widget _sonarSearchField(AppText text) {
    return SonarSearchField(
      hintText: text.t('search'),
      controller: _searchController,
      query: _searchQuery,
      onChanged: (value) =>
          setState(() => _searchQuery = value.trim().toLowerCase()),
      onClear: () {
        _searchController.clear();
        setState(() => _searchQuery = '');
      },
    );
  }

  /// sonar 标签行：选中项 primary 文字 + 1.5px primary 下划线，未选 muted。
  /// 监听 _tabController，标签点击/滑动切换都能同步下划线。
  Widget _sonarTabRow(AppText text, int friendCount, int requestCount) {
    return AnimatedBuilder(
      animation: _tabController,
      builder: (context, _) {
        final index = _tabController.index;
        return Row(
          children: [
            _sonarTab(
              '${text.t('friends_tab_list')} $friendCount',
              index == 0,
              () => _tabController.animateTo(0),
            ),
            const SizedBox(width: 22),
            _sonarTab(
              '${text.t('friends_tab_new')} $requestCount',
              index == 1,
              () => _tabController.animateTo(1),
            ),
          ],
        );
      },
    );
  }

  Widget _sonarTab(String label, bool selected, VoidCallback onTap) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 7),
            Container(
              height: 1.5,
              color: selected ? cs.primary : Colors.transparent,
            ),
          ],
        ),
      ),
    );
  }

  Widget _sonarDivider() => Divider(
        height: 1,
        thickness: DesktopLayout.enabled ? 0.5 : 1,
        indent: DesktopLayout.enabled ? 66 : null,
        color: Theme.of(context).dividerColor,
      );

  /// 打开与该好友的会话（沿用非 sonar 好友行的会话查找/导航逻辑）。
  void _openChatWithFriend(Friend friend) {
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

    openChatRoute(
      context,
      target: DetailTarget.chat(friend.userId),
      builder: (context) => ChatScreen(
        conversationId: conversationId,
        contactId: friend.userId,
        contactName: friend.displayName,
        contactAvatar: (friend.avatar != null && friend.avatar!.isNotEmpty)
            ? friend.avatar
            : null,
      ),
    );
  }

  /// sonar 好友行动作表：安全码 / 删除 / 屏蔽（复用 _handleFriendAction）。
  /// 长按、「更多」按钮和桌面右键共用，[anchor] 是右键位置。
  void _sonarFriendActionsSheet(Friend friend, AppText text,
      {Offset? anchor}) {
    showAdaptiveSheet(
      context: context,
      anchor: anchor,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.shield_outlined),
              title: Text(text.t('safety_title')),
              onTap: () {
                Navigator.pop(sheetCtx);
                _handleFriendAction('security', friend);
              },
            ),
            ListTile(
              leading: const Icon(Icons.person_remove),
              title: Text(text.t('friends_delete')),
              onTap: () {
                Navigator.pop(sheetCtx);
                _handleFriendAction('delete', friend);
              },
            ),
            ListTile(
              leading: const Icon(Icons.block),
              title: Text(text.t('friends_block')),
              onTap: () {
                Navigator.pop(sheetCtx);
                _handleFriendAction('block', friend);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// sonar 好友行：SkinAvatar + 姓名 + 状态副行；在线右侧显示波形，离线显示 more。
  Widget _sonarFriendTile(
    Friend friend,
    AppText text, {
    required bool showDivider,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isOnline = isOnlineNow(friend.lastSeenAt, online: friend.isOnline);
    final lastSeenText =
        formatLastSeen(friend.lastSeenAt, text, online: friend.isOnline);
    final seed = '${friend.userId}-${friend.username}';
    final label = friend.displayName.isNotEmpty
        ? friend.displayName[0].toUpperCase()
        : 'U';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          onTap: () => _openChatWithFriend(friend),
          onLongPress: () => _sonarFriendActionsSheet(friend, text),
          child: Padding(
            padding: DesktopLayout.enabled
                ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
                : const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            child: Row(
              children: [
                SkinAvatar(seed: seed, label: label, size: 40, avatarUrl: friend.avatar),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        friend.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 3),
                      isOnline
                          ? Text(
                              text.t('online'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: cs.primary,
                              ),
                            )
                          : Text(
                              lastSeenText,
                              style: sonarMono(
                                context,
                                fontSize: 10.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                if (isOnline)
                  SizedBox(
                    width: 38,
                    child: SafetyWaveform(
                      seed: seed,
                      color: cs.primary.withValues(alpha: 0.7),
                      height: 10,
                      samples: 18,
                    ),
                  )
                else
                  IconButton(
                    icon: const Icon(Icons.more_horiz, size: 20),
                    color: cs.onSurfaceVariant,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 36, minHeight: 36),
                    onPressed: () => _sonarFriendActionsSheet(friend, text),
                  ),
              ],
            ),
          ),
        ),
        if (showDivider) _sonarDivider(),
      ],
    );
  }

  /// sonar「已屏蔽」分组小标签。
  Widget _sonarBlockedLabel(AppText text) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 10),
      child: Text(
        text.t('friends_blocked_section'),
        style: sonarMono(
          context,
          fontSize: 11,
          color: cs.onSurfaceVariant,
          letterSpacing: 2,
        ),
      ),
    );
  }

  /// sonar 已屏蔽行：整体半透明，右侧「取消屏蔽」。
  Widget _sonarBlockedTile(
    Friend friend,
    AppText text, {
    required bool showDivider,
  }) {
    final cs = Theme.of(context).colorScheme;
    final seed = '${friend.userId}-${friend.username}';
    final label = friend.displayName.isNotEmpty
        ? friend.displayName[0].toUpperCase()
        : '?';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Opacity(
          opacity: 0.5,
          child: Padding(
            padding: DesktopLayout.enabled
                ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
                : const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            child: Row(
              children: [
                SkinAvatar(seed: seed, label: label, size: 40, avatarUrl: friend.avatar),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        friend.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '@${friend.username}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: sonarMono(
                          context,
                          fontSize: 10.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                TextButton(
                  onPressed: () => _handleUnblock(friend, text),
                  style: TextButton.styleFrom(foregroundColor: cs.primary),
                  child: Text(text.t('friends_unblock')),
                ),
              ],
            ),
          ),
        ),
        if (showDivider) _sonarDivider(),
      ],
    );
  }

  /// sonar 好友请求行：SkinAvatar + sonar 排版，动作区沿用非 sonar 逻辑。
  Widget _sonarRequestTile(
    Friend request,
    AppText text, {
    required bool showDivider,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isReceived = !request.isInitiator;
    final isRejected = request.status == FriendStatus.rejected;
    final seed = '${request.userId}-${request.username}';
    final label = request.displayName.isNotEmpty
        ? request.displayName[0].toUpperCase()
        : 'U';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  SkinAvatar(seed: seed, label: label, size: 40, avatarUrl: request.avatar),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          request.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                            color: cs.onSurface,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '@${request.username}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: sonarMono(
                            context,
                            fontSize: 10.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: (isReceived ? cs.primary : cs.secondary)
                          .withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      isReceived
                          ? text.t('friends_received')
                          : text.t('friends_sent'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: isReceived ? cs.primary : cs.secondary,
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
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(10),
                    border: Border(
                      left: BorderSide(
                        color: cs.primary.withValues(alpha: 0.5),
                        width: 3,
                      ),
                    ),
                  ),
                  child: Text(
                    request.message!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (isRejected) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      isReceived
                          ? text.t('friends_rejected_self')
                          : text.t('friends_rejected_other'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.error,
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
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => _rejectRequest(request.userId),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: cs.error,
                          side: BorderSide(
                            color: cs.error.withValues(alpha: 0.5),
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
                Text(
                  text.t('friends_waiting'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.secondary,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (showDivider) _sonarDivider(),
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
    return EmptyState(
      icon: icon,
      title: message,
      subtitle: subMessage,
      topOffset: topOffset,
    );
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

  /// 关掉 showLoadingDialog 的等待框。它在根导航上，桌面的 context 在左栏导航里。
  void _closeLoading() => Navigator.of(context, rootNavigator: true).pop();

  /// 重新发送好友请求（被拒绝后）
  Future<void> _resendFriendRequest(Friend friend) async {
    try {
      showLoadingDialog(context, message: '发送中...');

      await ref
          .read(friendListProvider.notifier)
          .sendRequestByUsername(friend.username);
      await ref.read(pendingRequestsProvider.notifier).refresh();

      if (mounted) {
        _closeLoading();
        showSnackBar(context, '已重新发送好友请求');
      }
    } catch (e) {
      if (mounted) {
        _closeLoading();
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
        _closeLoading();
        showSnackBar(context, text.t('friends_accept_success'));
        _tabController.animateTo(0); // 切换到好友列表
      }
    } catch (e) {
      if (mounted) {
        _closeLoading();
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
        _closeLoading();
        showSnackBar(context, text.t('friends_reject_success'));
      }
    } catch (e) {
      if (mounted) {
        _closeLoading();
        showErrorDialog(context, text.t('friends_action_failed'), e.toString());
      }
    }
  }

  /// 处理好友操作
  Future<void> _handleFriendAction(String action, Friend friend) async {
    final text = AppText(ref.read(appLanguageProvider));
    if (action == 'security') {
      Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => ContactSecurityScreen(
          contactId: friend.userId,
          contactName: friend.displayName,
        ),
      ));
    } else if (action == 'delete') {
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
            _closeLoading();
            showSnackBar(context, text.t('friends_delete_success'));
          }
        } catch (e) {
          if (mounted) {
            _closeLoading();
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
            _closeLoading();
            showSnackBar(context, text.t('friends_block_success'));
          }
        } catch (e) {
          if (mounted) {
            _closeLoading();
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
