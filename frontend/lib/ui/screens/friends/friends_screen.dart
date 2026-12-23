import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/exceptions.dart';
import '../../../platform/desktop_caps.dart';
import '../../../models/friend_model.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/last_seen.dart';
import '../../theme/tg_mac_metrics.dart';
import '../security/contact_security_screen.dart';
import '../chat/chat_screen.dart';
import 'new_contact_screen.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/settings/settings_info.dart' show menuAnchor;
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/tg/tg_widgets.dart';
import '../../widgets/unread_badge.dart';

class FriendsScreen extends ConsumerStatefulWidget {
  const FriendsScreen({super.key});

  @override
  ConsumerState<FriendsScreen> createState() => _FriendsScreenState();
}

class _FriendsScreenState extends ConsumerState<FriendsScreen>
    with SingleTickerProviderStateMixin {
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
    final pages = [_buildFriendList(), _buildPendingRequests()];
    return Scaffold(
      body: AppSkin.background(
        child: Column(
          children: [
            _header(text),
            Expanded(
              child: AnimatedBuilder(
                animation: Listenable.merge(
                    [_tabController, _tabController.animation]),
                builder: (context, _) => TabBarView(
                  controller: _tabController,
                  // 手机上停在好友列表时，横滑留给首页切换标签；好友请求从第一行进，
                  // 进去之后右滑回来
                  physics: !DesktopLayout.enabled &&
                          _tabController.index == 0 &&
                          _tabController.animation!.value == 0
                      ? const NeverScrollableScrollPhysics()
                      : null,
                  children: pages,
                ),
              ),
            ),
          ],
        ),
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
          return Column(children: [
            _requestsRow(text),
            Expanded(
              child: _searchQuery.isEmpty
                  ? _buildEmptyState(
                      icon: Icons.people_alt_rounded,
                      message: text.t('friends_empty'),
                      subMessage: text.t('friends_empty_hint'),
                      actionLabel: text.t('friends_add'),
                    )
                  : _buildNoMatch(text),
            ),
          ]);
        }

        return RefreshIndicator(
          onRefresh: () => ref.read(friendListProvider.notifier).refresh(),
          child: ListView(
            padding: EdgeInsets.only(bottom: Tg.listBottom),
            children: [
              _requestsRow(text),
              for (final friend in acceptedFriends)
                desktopRow(
                  target: DetailTarget.chat(friend.userId),
                  onMenu: (anchor) =>
                      _showFriendMenu(friend, text, anchor: anchor),
                  child: _friendRow(friend, text),
                ),
              if (blockedFriends.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(Tg.side, 22, Tg.side, 6),
                  child: Text(
                    text.t('friends_blocked_section'),
                    style: TextStyle(
                        fontSize: Tg.sectionTextSize,
                        color: TgColors.of(context).secondary),
                  ),
                ),
                for (final friend in blockedFriends) _blockedRow(friend, text),
              ],
            ],
          ),
        );
      },
      // 好友没加载出来，也要能进好友请求
      loading: () => Column(children: [
        _requestsRow(text),
        const Expanded(child: Center(child: CircularProgressIndicator())),
      ]),
      error: (error, stack) => Column(children: [
        _requestsRow(text),
        Expanded(child: Center(child: Column(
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
        ))),
      ]),
    );
  }

  /// 待处理好友请求
  Widget _buildPendingRequests() {
    final requestsAsync = ref.watch(pendingRequestsProvider);
    final text = AppText(ref.watch(appLanguageProvider));

    final content = requestsAsync.when(
      data: (requests) {
        final filteredRequests =
            requests.where((request) => _matchesFriendQuery(request)).toList();
        if (filteredRequests.isEmpty) {
          return _searchQuery.isEmpty
              ? _buildEmptyState(
                  icon: Icons.person_add_alt_1_rounded,
                  message: text.t('friends_requests_empty'),
                  subMessage: text.t('friends_requests_empty_hint'),
                )
              : _buildNoMatch(text);
        }

        return RefreshIndicator(
          onRefresh: () => ref.read(pendingRequestsProvider.notifier).refresh(),
          child: ListView.builder(
            padding: EdgeInsets.only(
                top: DesktopLayout.enabled ? 0 : 14, bottom: Tg.listBottom),
            itemCount: filteredRequests.length,
            itemBuilder: (context, index) {
              final request = filteredRequests[index];
              final showDivider = filteredRequests.length == 1 ||
                  index != filteredRequests.length - 1;
              return _buildRequestTile(request, showDivider: showDivider);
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
    // 手机上是灰底加白卡片，电脑左栏保持原来的底色
    return DesktopLayout.enabled
        ? content
        : ColoredBox(color: TgColors.of(context).grouped, child: content);
  }

  bool _matchesFriendQuery(Friend friend) {
    if (_searchQuery.isEmpty) return true;
    final display = friend.displayName.toLowerCase();
    final username = friend.username.toLowerCase();
    return display.contains(_searchQuery) || username.contains(_searchQuery);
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

  /// 好友请求项：手机上每条一张卡片，电脑左栏平铺加分隔线。
  Widget _buildRequestTile(Friend request, {required bool showDivider}) {
    final cs = Theme.of(context).colorScheme;
    final text = AppText(ref.watch(appLanguageProvider));
    final isReceived = !request.isInitiator;
    final isRejected = request.status == FriendStatus.rejected;
    final desktop = DesktopLayout.enabled;
    final message = request.message ?? '';
    final muted = TextStyle(
        fontSize: desktop ? TgMac.personSubtitle : 13, color: cs.onSurfaceVariant);

    Widget action(String label, VoidCallback onPressed,
            {bool primary = false, Color? color}) =>
        TextButton(
          onPressed: onPressed,
          style: TextButton.styleFrom(
            visualDensity: desktop ? VisualDensity.standard : null,
            minimumSize: Size.fromHeight(desktop ? 30 : 40),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            backgroundColor:
                primary ? cs.primary : (color ?? cs.primary).withValues(alpha: 0.10),
            foregroundColor: primary ? cs.onPrimary : color ?? cs.primary,
            shape:
                RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(desktop ? 8 : 12)),
          ),
          child: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  TextStyle(
                      fontSize: desktop ? TgMac.text : 15,
                      fontWeight: FontWeight.w600)),
        );

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(children: [
          SkinAvatar(
            seed: contactAvatarSeed(request.userId, request.username),
            label: request.displayName.isNotEmpty
                ? request.displayName[0].toUpperCase()
                : 'U',
            size: desktop ? TgMac.personAvatar : 44,
            avatarUrl: request.avatar,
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
                  style: TextStyle(
                      fontSize: desktop ? TgMac.personName : 16,
                      fontWeight: FontWeight.w500,
                      color: cs.onSurface),
                ),
                const SizedBox(height: 2),
                Text('@${request.username}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: muted),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // 方向：对方发起的 / 我发起的
          Text(text.t(isReceived ? 'friends_received' : 'friends_outgoing'),
              style: muted),
        ]),
        if (message.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
            decoration: BoxDecoration(
              color: cs.onSurface.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(message,
                style:
                    TextStyle(
                        fontSize: desktop ? TgMac.text : 14,
                        height: 1.4,
                        color: cs.onSurface)),
          ),
        const SizedBox(height: 12),
        if (isRejected)
          Row(children: [
            Expanded(
              child: Text(
                text.t(isReceived
                    ? 'friends_rejected_self'
                    : 'friends_rejected_other'),
                style: muted.copyWith(color: cs.error),
              ),
            ),
            if (!isReceived)
              TextButton(
                onPressed: () => _resendFriendRequest(request),
                child: Text(text.t('friends_resend')),
              ),
          ])
        else if (isReceived)
          Row(children: [
            Expanded(
              child: action(text.t('friends_reject'),
                  () => _rejectRequest(request.userId),
                  color: cs.error),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: action(text.t('friends_accept'),
                  () => _acceptRequest(request.userId),
                  primary: true),
            ),
          ])
        else
          Text(text.t('friends_waiting'), style: muted),
      ],
    );
    if (!desktop) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(Tg.side, 0, Tg.side, 12),
        child: TgCard(children: [
          Padding(padding: EdgeInsets.all(Tg.cardPadding), child: content),
        ]),
      );
    }
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 14), child: content),
      if (showDivider) const TgDivider(indent: Tg.side),
    ]);
  }

  /// 好友列表是「联系人」，好友请求是它的下一级，标题栏跟着换。
  Widget _header(AppText text) => AnimatedBuilder(
        animation: _tabController,
        builder: (context, _) {
          final requests = _tabController.index == 1;
          return Column(children: [
            TgHeader(
              title: text.t(requests ? 'friends_tab_new' : 'friends_title'),
              leading: requests
                  ? TgButton(
                      icon: Icons.arrow_back_ios_new_rounded,
                      iconSize: 20,
                      tooltip:
                          MaterialLocalizations.of(context).backButtonTooltip,
                      onPressed: () => _tabController.animateTo(0),
                    )
                  : null,
              trailing: TgButton(
                icon: Icons.add_rounded,
                iconSize: 30,
                tooltip: text.t('friends_add'),
                onPressed: _addFriend,
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(Tg.listSide, 0, Tg.listSide,
                  DesktopLayout.enabled ? Tg.headerBottom : Tg.searchBottom),
              child: SonarSearchField(
                hintText: text.t('search'),
                controller: _searchController,
                query: _searchQuery,
                onChanged: (value) =>
                    setState(() => _searchQuery = value.trim().toLowerCase()),
                onClear: () {
                  _searchController.clear();
                  setState(() => _searchQuery = '');
                },
              ),
            ),
          ]);
        },
      );

  /// 列表第一行：进好友请求，有请求时右边是数量。
  Widget _requestsRow(AppText text) => TgActionRow(
        icon: Icons.person_add_alt,
        label: text.t('friends_tab_new'),
        trailing: UnreadBadge(
            alert: true,
            // 只数等我处理的，我发出去的和已拒绝的不算
            count: ref
                    .watch(pendingRequestsProvider)
                    .valueOrNull
                    ?.where((r) =>
                        !r.isInitiator && r.status == FriendStatus.pending)
                    .length ??
                0),
        onTap: () => _tabController.animateTo(1),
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

  /// 好友的操作：安全码 / 删除 / 屏蔽（复用 _handleFriendAction）。
  /// 长按、「更多」按钮和桌面右键共用，[anchor] 是桌面上菜单弹出的位置（全局坐标）。
  void _showFriendMenu(Friend friend, AppText text, {Offset? anchor}) {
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

  Widget _friendRow(Friend friend, AppText text) {
    final online = isOnlineNow(friend.lastSeenAt, online: friend.isOnline);
    return TgPersonRow(
      name: friend.displayName,
      seed: contactAvatarSeed(friend.userId, friend.username),
      avatarUrl: friend.avatar,
      subtitle:
          formatLastSeen(friend.lastSeenAt, text, online: friend.isOnline),
      subtitleColor: online ? Theme.of(context).colorScheme.primary : null,
      onTap: () => _openChatWithFriend(friend),
      // 桌面的长按由 desktopRow 处理
      onLongPress: DesktopLayout.enabled
          ? null
          : () => _showFriendMenu(friend, text),
      // 图标贴着右边线，可点范围向外多出一点
      trailing: Transform.translate(
        offset: const Offset(8, 0),
        child: Builder(
          builder: (button) => IconButton(
            icon: const Icon(Icons.more_horiz, size: 20),
            color: desktopRowForeground(button) ?? TgColors.of(button).mark,
            style: IconButton.styleFrom(
              padding: EdgeInsets.zero,
              fixedSize: const Size.square(36),
              minimumSize: const Size.square(36),
              visualDensity: VisualDensity.standard,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () =>
                _showFriendMenu(friend, text, anchor: menuAnchor(button)),
          ),
        ),
      ),
    );
  }

  Widget _blockedRow(Friend friend, AppText text) => TgPersonRow(
        name: friend.displayName,
        seed: contactAvatarSeed(friend.userId, friend.username),
        avatarUrl: friend.avatar,
        subtitle: '@${friend.username}',
        nameColor: TgColors.of(context).secondary,
        trailing: TextButton(
          onPressed: () => _handleUnblock(friend, text),
          child: Text(text.t('friends_unblock')),
        ),
      );

  /// 空状态
  Widget _buildEmptyState({
    required IconData icon,
    required String message,
    String? subMessage,
    String? actionLabel,
  }) {
    // 窗口很矮时可以滚动
    return SizedBox.expand(
      child: SingleChildScrollView(
        child: EmptyState(
          icon: icon,
          title: message,
          subtitle: subMessage,
          actionLabel: actionLabel,
          onAction: () => _addFriend(),
          topOffset: 96,
        ),
      ),
    );
  }

  Widget _buildNoMatch(AppText text) => _buildEmptyState(
      icon: Icons.search_rounded, message: text.t('search_no_results'));

  void _addFriend() =>
      showNewContact(context, onSent: () => _tabController.animateTo(1));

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
      openSettingsRoute<void>(
        context,
        page: 'security/${friend.userId}',
        builder: (_) => ContactSecurityScreen(
          contactId: friend.userId,
          contactName: friend.displayName,
        ),
      );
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
