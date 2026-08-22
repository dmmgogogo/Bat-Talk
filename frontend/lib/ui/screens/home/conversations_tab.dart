import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import 'package:intl/intl.dart';
import '../../../config/app_config.dart';
import '../../../models/conversation_model.dart';
import '../../../models/friend_model.dart';
import '../../../models/message_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../services/message_cache_service.dart';
import '../../../services/message_service.dart';
import '../chat/chat_screen.dart';
import 'archived_conversations_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/encryption_hairline.dart';
import '../../widgets/sonar/sonar_search_field.dart';

class ConversationsTab extends ConsumerStatefulWidget {
  const ConversationsTab({super.key});

  @override
  ConsumerState<ConversationsTab> createState() => _ConversationsTabState();
}

class _ConversationsTabState extends ConsumerState<ConversationsTab> {
  static const double _tileDividerIndent = 90;
  static const double _searchBarHeight = 42;
  static const String _hiveBoxName = 'chat_local_state';

  Set<int> _pinnedConversationIds = {};

  // 归档会话（仅本机）：移出主列表放进「已归档」入口，收到新消息也不会自动回来。
  Set<int> _archivedConversationIds = {};

  // 本地状态是否成功读出来过。读失败时一律不再写回，
  // 否则会拿空集合把用户真实的置顶/归档记录覆盖掉。
  bool _localStateLoaded = false;

  // 同一时刻只允许一行处于左滑展开状态。
  final ValueNotifier<int?> _openSwipeRowId = ValueNotifier<int?>(null);

  // 声呐皮肤消息列表的「未读」过滤开关（本地状态，仅 sonar 头部可见）。
  bool _sonarUnreadOnly = false;

  @override
  void initState() {
    super.initState();
    _loadLocalConversationState();
    Future.microtask(
        () => ref.read(conversationsProvider.notifier).loadConversations());
  }

  @override
  void dispose() {
    _openSwipeRowId.dispose();
    super.dispose();
  }

  /// 读取置顶 / 归档。「仅在我的设备中删除」的水位线由 ConversationsNotifier
  /// 自己读写，不在这里维护第二份。
  Future<void> _loadLocalConversationState() async {
    Set<int> pinned;
    Set<int> archived;
    try {
      final box = await Hive.openBox(_hiveBoxName);
      pinned = _readIdList(box.get('pinned_conversations'));
      archived = _readIdList(box.get('archived_conversations'));
    } catch (e) {
      debugPrint('读取本机会话状态失败: $e');
      return;
    }
    if (!mounted) return;
    setState(() {
      _pinnedConversationIds = pinned;
      _archivedConversationIds = archived;
      _localStateLoaded = true;
    });
  }

  Set<int> _readIdList(dynamic raw) {
    if (raw is! List) return {};
    final ids = <int>{};
    for (final item in raw) {
      final id = item is num ? item.toInt() : int.tryParse('$item');
      if (id != null) ids.add(id);
    }
    return ids;
  }

  /// 置顶 + 归档一次性写盘。没成功读出过就不写，避免覆盖真实数据。
  Future<void> _saveLocalConversationState() async {
    if (!_localStateLoaded) return;
    final box = await Hive.openBox(_hiveBoxName);
    await box.putAll({
      'pinned_conversations': _pinnedConversationIds.toList(),
      'archived_conversations': _archivedConversationIds.toList(),
    });
  }

  bool _isArchived(Conversation conversation) =>
      _archivedConversationIds.contains(conversation.id);

  List<Conversation> _sortConversations(List<Conversation> conversations) {
    final pinned = <Conversation>[];
    final normal = <Conversation>[];
    for (final c in conversations) {
      if (_pinnedConversationIds.contains(c.id)) {
        pinned.add(c);
      } else {
        normal.add(c);
      }
    }
    return [...pinned, ...normal];
  }

  String _formatTimestamp(int timestamp, AppLanguage language, AppText text) {
    final date = DateTime.fromMillisecondsSinceEpoch(timestamp * 1000);
    final now = DateTime.now();
    final diff = now.difference(date);
    final locale = switch (language) {
      AppLanguage.zh => 'zh_CN',
      AppLanguage.ja => 'ja_JP',
      AppLanguage.en => 'en_US',
    };

    if (diff.inDays == 0) {
      return DateFormat('HH:mm').format(date);
    } else if (diff.inDays == 1) {
      return text.t('yesterday');
    } else if (diff.inDays < 7) {
      return DateFormat('EEEE', locale).format(date);
    } else {
      return DateFormat('MM-dd').format(date);
    }
  }

  void _showNewChatSheet(AppText text) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (context) => Consumer(
        builder: (context, ref, _) {
          final friendsAsync = ref.watch(friendListProvider);
          final theme = Theme.of(context);

          return SafeArea(
            child: SizedBox(
              height: MediaQuery.of(context).size.height * 0.7,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                    child: Row(
                      children: [
                        Text(
                          text.t('select_friend'),
                          style: theme.textTheme.titleLarge,
                        ),
                        const Spacer(),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.pop(context),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: friendsAsync.when(
                      data: (friends) {
                        final acceptedFriends = friends
                            .where((f) => f.status == FriendStatus.accepted)
                            .toList();

                        if (acceptedFriends.isEmpty) {
                          return Center(
                            child: Text(
                              text.t('no_chat_friends'),
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          );
                        }

                        return ListView.separated(
                          itemCount: acceptedFriends.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final friend = acceptedFriends[index];
                            final hasAvatar = friend.avatar != null &&
                                friend.avatar!.trim().isNotEmpty;
                            final avatarBg = AppSkin.avatarColorFromSeed(
                              '${friend.userId}-${friend.username}',
                            );
                            return ListTile(
                              leading: CircleAvatar(
                                backgroundColor: hasAvatar ? null : avatarBg,
                                backgroundImage: hasAvatar
                                    ? NetworkImage(friend.avatar!)
                                    : null,
                                child: !hasAvatar
                                    ? Text(
                                        friend.displayName.isNotEmpty
                                            ? friend.displayName[0]
                                                .toUpperCase()
                                            : 'U',
                                        style: AppSkin.avatarMonogramStyle(),
                                      )
                                    : null,
                              ),
                              title: Text(friend.displayName),
                              subtitle: Text('@${friend.username}'),
                              onTap: () => _openChatWithFriend(friend),
                            );
                          },
                        );
                      },
                      loading: () =>
                          const Center(child: CircularProgressIndicator()),
                      error: (error, _) => Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('${text.t('load_friends_failed')}: $error'),
                            const SizedBox(height: 12),
                            ElevatedButton(
                              onPressed: () => ref
                                  .read(friendListProvider.notifier)
                                  .loadFriends(),
                              child: Text(text.t('retry')),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showConversationMenu(BuildContext ctx, Conversation conversation, AppText text) {
    final isPinned = _pinnedConversationIds.contains(conversation.id);
    final isArchived = _isArchived(conversation);
    showModalBottomSheet(
      context: ctx,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (conversation.unreadCount > 0)
              ListTile(
                leading: const Icon(Icons.mark_email_read_outlined),
                title: Text(text.t('conv_mark_read')),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _markConversationRead(conversation, text);
                },
              ),
            ListTile(
              leading: Icon(isPinned ? Icons.push_pin_outlined : Icons.push_pin),
              title: Text(isPinned ? text.t('conv_unpin') : text.t('conv_pin')),
              onTap: () {
                Navigator.pop(sheetCtx);
                _togglePinConversation(conversation.id);
              },
            ),
            ListTile(
              leading: Icon(
                  isArchived ? Icons.unarchive_outlined : Icons.archive_outlined),
              title: Text(
                  isArchived ? text.t('conv_unarchive') : text.t('conv_archive')),
              onTap: () {
                Navigator.pop(sheetCtx);
                _setConversationArchived(conversation, !isArchived, text);
              },
            ),
            ..._deleteOptionTiles(ctx, sheetCtx, conversation, text),
          ],
        ),
      ),
    );
  }

  /// 两种删除方式的菜单项。长按菜单和左滑「删除」共用，避免两处走偏。
  List<Widget> _deleteOptionTiles(
    BuildContext ctx,
    BuildContext sheetCtx,
    Conversation conversation,
    AppText text,
  ) {
    return [
      ListTile(
        leading: const Icon(Icons.delete_outline),
        title: Text(text.t('conv_delete_local')),
        onTap: () {
          Navigator.pop(sheetCtx);
          _confirmDeleteLocal(ctx, conversation, text);
        },
      ),
      ListTile(
        leading: const Icon(Icons.delete_forever, color: Colors.red),
        title: Text(
          text.t('conv_delete_server')
              .replaceAll('{name}', _preferredConversationName(conversation)),
          style: const TextStyle(color: Colors.red),
        ),
        onTap: () {
          Navigator.pop(sheetCtx);
          _confirmDeleteServer(ctx, conversation, text);
        },
      ),
    ];
  }

  /// 左滑「删除」按钮：两种删除方式都放这里选，和长按菜单保持一致。
  void _showDeleteOptions(BuildContext ctx, Conversation conversation, AppText text) {
    showModalBottomSheet(
      context: ctx,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ..._deleteOptionTiles(ctx, sheetCtx, conversation, text),
            ListTile(
              leading: const Icon(Icons.close),
              title: Text(text.t('cancel')),
              onTap: () => Navigator.pop(sheetCtx),
            ),
          ],
        ),
      ),
    );
  }

  void _togglePinConversation(int conversationId) {
    setState(() {
      if (_pinnedConversationIds.contains(conversationId)) {
        _pinnedConversationIds.remove(conversationId);
      } else {
        _pinnedConversationIds.add(conversationId);
      }
    });
    _saveLocalConversationState();
  }

  /// 统一走「先收掉当前那条再显示」，避免多条排队把旧提示卡在屏幕上。
  void _showToast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  /// 标记为已读：本地清零 + 通知后端把该会话的消息标记为已读。
  void _markConversationRead(Conversation conversation, AppText text) {
    _openSwipeRowId.value = null;
    final done = ref
        .read(conversationsProvider.notifier)
        .clearUnread(conversation.contactUserId);
    _showToast(text.t(done ? 'conv_marked_read' : 'operation_failed'));
  }

  Future<void> _setConversationArchived(
    Conversation conversation,
    bool archived,
    AppText text, {
    bool feedback = true,
  }) async {
    _openSwipeRowId.value = null;
    final previousArchived = {..._archivedConversationIds};
    final previousPinned = {..._pinnedConversationIds};
    setState(() {
      if (archived) {
        _archivedConversationIds.add(conversation.id);
        _pinnedConversationIds.remove(conversation.id);
      } else {
        _archivedConversationIds.remove(conversation.id);
      }
    });
    try {
      await _saveLocalConversationState();
    } catch (e) {
      // 落盘失败就把内存改回去，否则重启后状态又变回来，用户不知道发生了什么。
      debugPrint('保存归档状态失败: $e');
      if (!mounted) return;
      setState(() {
        _archivedConversationIds = previousArchived;
        _pinnedConversationIds = previousPinned;
      });
      _showToast(text.t('operation_failed'));
      return;
    }
    if (!mounted || !feedback) return;
    // 不挂 SnackBarAction：SnackBar 的 persist 默认就是 `action != null`
    // （snack_bar.dart:303），而定时器命中 persist 会直接 return 不隐藏
    // （scaffold.dart:619-626）——即 duration 形同虚设，提示条会一直糊在底部，
    // 还把后续 SnackBar 全堵在队列里。要撤销走顶部「已归档」入口即可。
    _showToast(text.t(archived ? 'conv_archived_toast' : 'conv_unarchived_toast'));
  }

  void _openArchivedConversations(AppText text) {
    _openSwipeRowId.value = null;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ArchivedConversationsScreen(
          archivedIds: _archivedConversationIds,
          onUnarchive: (conversation) =>
              _setConversationArchived(conversation, false, text, feedback: false),
        ),
      ),
    );
  }

  void _confirmDeleteLocal(BuildContext ctx, Conversation conversation, AppText text) {
    showDialog(
      context: ctx,
      builder: (dialogCtx) => AlertDialog(
        title: Text(text.t('conv_delete_local')),
        content: Text(text.t('conv_delete_local_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: Text(text.t('cancel')),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogCtx);
              _hideConversationLocally(conversation, text);
            },
            child: Text(text.t('confirm'), style: const TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  /// 仅在本机删除：水位线由 ConversationsNotifier 记录并落盘（列表和未读徽章
  /// 都按它过滤），这里只清掉置顶/归档标记和本地消息缓存。
  Future<void> _hideConversationLocally(
      Conversation conversation, AppText text) async {
    _openSwipeRowId.value = null;
    final previousPinned = {..._pinnedConversationIds};
    final previousArchived = {..._archivedConversationIds};
    setState(() {
      _pinnedConversationIds.remove(conversation.id);
      _archivedConversationIds.remove(conversation.id);
    });
    ref.invalidate(
        messagesProvider(ChatKey(conversation.id, conversation.contactUserId)));
    try {
      await ref
          .read(conversationsProvider.notifier)
          .hideConversation(conversation);
      await _saveLocalConversationState();
      // 缓存清理放最后：即便失败也只是留了份本地副本，会话本身已经删掉了。
      await MessageCacheService().clearChatMessages(conversation.id);
    } catch (e) {
      debugPrint('本机删除会话失败: $e');
      if (!mounted) return;
      // 删除没成功就把置顶/归档标记改回去，否则用户看到的是「没删掉，
      // 但置顶也没了」这种半截状态。
      setState(() {
        _pinnedConversationIds = previousPinned;
        _archivedConversationIds = previousArchived;
      });
      _showToast(text.t('operation_failed'));
      return;
    }
    if (!mounted) return;
    _showToast(text.t('conv_deleted_local_toast'));
  }

  /// 从当前列表里取某个会话的最新快照，不在列表里（已隐藏/已消失）时返回 null。
  Conversation? _findConversationById(int conversationId) {
    final current = ref.read(conversationsProvider);
    if (current is! AsyncData<List<Conversation>>) return null;
    for (final c in current.value) {
      if (c.id == conversationId) return c;
    }
    return null;
  }

  void _confirmDeleteServer(BuildContext ctx, Conversation conversation, AppText text) {
    final name = _preferredConversationName(conversation);
    showDialog(
      context: ctx,
      builder: (dialogCtx) => AlertDialog(
        title: Text(text.t('conv_delete_server').replaceAll('{name}', name)),
        content: Text(text.t('conv_delete_server_confirm').replaceAll('{name}', name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: Text(text.t('cancel')),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogCtx);
              _deleteMyServerMessages(ctx, conversation, text);
            },
            child: Text(text.t('confirm'), style: const TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteMyServerMessages(BuildContext ctx, Conversation conversation, AppText text) async {
    _openSwipeRowId.value = null;
    try {
      final count = await ref
          .read(conversationsProvider.notifier)
          .deleteMyMessagesOnServer(conversation.id);
      // 服务器删完还要清本地缓存：聊天页是先读缓存再增量同步，
      // 不清的话进去照样能看到刚删掉的消息，用户会以为「删不掉」。
      await MessageCacheService().clearChatMessages(conversation.id);
      if (!mounted) return;
      ref.invalidate(
          messagesProvider(ChatKey(conversation.id, conversation.contactUserId)));
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              // 一条都没删掉时别报「已删除 0 条消息」，那看起来像失败。
              content: Text(count > 0
                  ? text.t('conv_server_deleted').replaceAll('{count}', '$count')
                  : text.t('conv_delete_server_none')),
              duration: const Duration(seconds: 2),
            ),
          );
      }
      await ref.read(conversationsProvider.notifier).refresh();
      if (!mounted) return;
      // 后端没有「删除会话」这回事（conversations 行建出来就一直在，
      // 与还剩几条消息无关），所以删完消息还要在本机打一条水位线，
      // 否则这一行永远赖在列表里，用户会以为没删掉。
      //
      // 必须用 refresh 之后那份会话对象：水位线记的是
      // (lastActiveAt, unreadCount)，拿刷新前的旧值去打，刷新后的新值
      // 只要大一点点就会「超过」水位线，会话立刻又冒出来。
      final latest = _findConversationById(conversation.id);
      if (latest != null) {
        await ref.read(conversationsProvider.notifier).hideConversation(latest);
      }
    } catch (e) {
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text(text.t('msg_delete_failed'))),
          );
      }
    }
  }

  void _openChatWithFriend(Friend friend) {
    final conversationsAsync = ref.read(conversationsProvider);
    int? conversationId;

    if (conversationsAsync is AsyncData<List<Conversation>>) {
      final conversations = conversationsAsync.value;
      for (final conversation in conversations) {
        if (conversation.contactUserId == friend.userId) {
          conversationId = conversation.id;
          break;
        }
      }
    }

    Navigator.pop(context); // 关闭好友选择弹窗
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
  }

  Future<void> _openConversationSearch(
    List<Conversation> conversations,
    AppText text,
  ) async {
    if (conversations.isEmpty) return;

    final result = await showSearch<_ConversationSearchHit?>(
      context: context,
      delegate: _ConversationSearchDelegate(
        onSearch: (keyword) => _searchConversationMessages(
          conversations: conversations,
          keyword: keyword,
        ),
        text: text,
      ),
    );

    if (result == null || !mounted) return;
    final conversation = result.conversation;

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => ChatScreen(
          conversationId: conversation.id,
          contactId: conversation.contactUserId,
          contactName: _preferredConversationName(conversation),
          contactAvatar: conversation.contactAvatar,
        ),
      ),
    );
  }

  Future<List<_ConversationSearchHit>> _searchConversationMessages({
    required List<Conversation> conversations,
    required String keyword,
  }) async {
    final normalized = keyword.trim().toLowerCase();
    if (normalized.isEmpty) return [];

    final messageService = ref.read(messageServiceProvider);
    final futures = conversations.map(
      (conversation) => _searchSingleConversation(
        messageService: messageService,
        conversation: conversation,
        keyword: normalized,
      ),
    );

    final resultGroups = await Future.wait(futures);
    final merged = resultGroups.expand((hits) => hits).toList()
      ..sort((a, b) => b.sentAt.compareTo(a.sentAt));
    return merged;
  }

  Future<List<_ConversationSearchHit>> _searchSingleConversation({
    required MessageService messageService,
    required Conversation conversation,
    required String keyword,
  }) async {
    try {
      final messages = await messageService.getMessages(
        conversationId: conversation.id,
        contactUserId: conversation.contactUserId,
        limit: 200,
      );

      final hits = <_ConversationSearchHit>[];
      for (final message in messages) {
        final content = _getSearchableContent(message);
        if (content.isEmpty) continue;

        final lowered = content.toLowerCase();
        if (!lowered.contains(keyword)) continue;

        hits.add(
          _ConversationSearchHit(
            conversation: conversation,
            snippet: _buildSnippet(content, lowered, keyword),
            sentAt: message.sentAt,
          ),
        );
      }
      return hits;
    } catch (_) {
      return const [];
    }
  }

  String _getSearchableContent(Message message) {
    switch (message.messageType) {
      case AppConfig.messageTypeText:
        return message.decryptedContent?.trim() ?? '';
      default:
        return '';
    }
  }

  String _buildSnippet(String content, String lowered, String keyword) {
    final index = lowered.indexOf(keyword);
    if (index < 0) return content.replaceAll('\n', ' ');

    const around = 20;
    final start = math.max(0, index - around);
    final end = math.min(content.length, index + keyword.length + around);
    var snippet = content.substring(start, end).replaceAll('\n', ' ');
    if (start > 0) snippet = '...$snippet';
    if (end < content.length) snippet = '$snippet...';
    return snippet;
  }

  String _preferredConversationName(Conversation conversation) {
    return conversation.contactDisplayName;
  }

  /// 会话行左滑：露出「删除」（红）「归档」（灰）两个按钮。
  Widget _swipeable(Conversation conversation, AppText text, Widget child) {
    return _SwipeActionRow(
      // 列表会因新消息/置顶重排，没有 key 的话展开状态会留在原来的位置上，
      // 变成「对着另一个会话点了归档」。
      key: ValueKey(conversation.id),
      rowId: conversation.id,
      openRowId: _openSwipeRowId,
      actions: [
        _SwipeAction(
          icon: Icons.delete_outline,
          label: text.t('conv_delete'),
          background: const Color(0xFFE53935),
          onTap: () => _showDeleteOptions(context, conversation, text),
        ),
        _SwipeAction(
          icon: Icons.archive_outlined,
          label: text.t('conv_archive'),
          background: const Color(0xFF6E6E73),
          onTap: () => _setConversationArchived(conversation, true, text),
        ),
      ],
      child: child,
    );
  }

  /// 「已归档」入口：有归档会话时挂在列表顶部。
  /// 未读数一并显示，否则归档会话的未读只反映在底栏徽章上、用户点不进去。
  Widget _archivedEntryRow(List<Conversation> archived, AppText text) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final sonar = isSonarSkin(context);
    final unread = archived.fold<int>(0, (sum, c) => sum + c.unreadCount);
    return InkWell(
      onTap: () => _openArchivedConversations(text),
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: sonar ? 24 : 16,
          vertical: 14,
        ),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: theme.dividerColor.withValues(alpha: 0.6),
              width: 0.5,
            ),
          ),
        ),
        child: Row(
          children: [
            Icon(Icons.archive_outlined, size: 20, color: cs.onSurfaceVariant),
            SizedBox(width: sonar ? 16 : 12),
            Expanded(
              child: Text(
                text.t('conv_archived_title'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (unread > 0) ...[
              Text(
                unread > 99 ? '99+' : '$unread',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: cs.primary,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Text(
              '${archived.length}',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const SizedBox(width: 2),
            Icon(Icons.chevron_right, size: 18, color: cs.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  // ===== 声呐皮肤：消息列表头部与会话行 =====

  /// [visible] 用于「未读」筛选计数，[searchable] 是搜索范围（含已归档会话，
  /// 与默认皮肤的搜索保持一致）。
  Widget _sonarMessagesHeader(
    AppText text,
    List<Conversation> visible,
    List<Conversation> searchable,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final unreadConvos = visible.where((c) => c.unreadCount > 0).length;
    return Padding(
      padding: EdgeInsets.fromLTRB(
          24, MediaQuery.paddingOf(context).top + 10, 24, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  text.t('messages'),
                  style: TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.9,
                    color: cs.onSurface,
                  ),
                ),
              ),
              // 发起聊天：绿色实心圆钮 + 醒目「+」，替代原来低对比的文档图标
              GestureDetector(
                onTap: () => _showNewChatSheet(text),
                child: Container(
                  width: 38,
                  height: 38,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: cs.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.add, size: 24, color: cs.onPrimary),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          EncryptionHairline(
            text: text.t('sonar_all_e2ee'),
            showWaveform: true,
            waveformSeed: 'bat-talk-e2ee',
          ),
          const SizedBox(height: 12),
          // 常驻搜索框（三处共用同一组件，高度/样式一致）
          SonarSearchField(
            hintText: text.t('search'),
            onTap: () => _openConversationSearch(searchable, text),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              _sonarFilterChip(
                text.t('sonar_filter_all'),
                !_sonarUnreadOnly,
                () => setState(() => _sonarUnreadOnly = false),
              ),
              const SizedBox(width: 8),
              _sonarFilterChip(
                '${text.t('sonar_filter_unread')}  $unreadConvos',
                _sonarUnreadOnly,
                () => setState(() => _sonarUnreadOnly = true),
              ),
            ],
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  Widget _sonarFilterChip(String label, bool selected, VoidCallback onTap) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? cs.primary : cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? cs.onPrimary : cs.onSurfaceVariant,
          ),
        ),
      ),
    );
  }

  Widget _sonarConversationRow(
    Conversation conversation,
    bool isPinned,
    String name,
    AppLanguage language,
    AppText text,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final seed =
        '${conversation.contactUserId}-${conversation.contactUsername}';
    final unread = conversation.unreadCount;
    return InkWell(
      onTap: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => ChatScreen(
              conversationId: conversation.id,
              contactId: conversation.contactUserId,
              contactName: name,
              contactAvatar: conversation.contactAvatar,
            ),
          ),
        );
      },
      onLongPress: () => _showConversationMenu(context, conversation, text),
      child: Container(
        color: isPinned ? cs.primaryContainer.withValues(alpha: 0.15) : null,
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
        child: Row(
          children: [
            SkinAvatar(
              seed: seed,
              label: name.isNotEmpty ? name[0].toUpperCase() : 'U',
              size: 42,
              avatarUrl: conversation.contactAvatar,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (isPinned)
                        Padding(
                          padding: const EdgeInsets.only(right: 4),
                          child:
                              Icon(Icons.push_pin, size: 13, color: cs.primary),
                        ),
                      Expanded(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w500,
                            letterSpacing: -0.1,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _formatTimestamp(
                            conversation.lastActiveAt, language, text),
                        style: sonarMono(context,
                            fontSize: 11, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                  const SizedBox(height: 7),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          conversation.lastMessage,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (unread > 0) ...[
                        const SizedBox(width: 10),
                        Container(
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            color: cs.primary,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          unread > 99 ? '99+' : '$unread',
                          style: sonarMono(context,
                              fontSize: 11, color: cs.primary),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final conversationsAsync = ref.watch(conversationsProvider);
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final fabBottomOffset = MediaQuery.paddingOf(context).bottom + 98;
    final sonar = isSonarSkin(context);

    return Scaffold(
      // 声呐皮肤用内联 32px 大标题 + 头部图标，去掉标准 AppBar 与常驻搜索条。
      appBar: sonar
          ? null
          : AppBar(
        title: Text(text.t('messages')),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: GestureDetector(
              onTap: () => conversationsAsync.whenData(
                (conversations) => _openConversationSearch(conversations, text),
              ),
              child: Container(
                height: _searchBarHeight,
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(22),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: [
                    Icon(
                      Icons.search,
                      size: 20,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      text.t('search'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      body: AppSkin.background(
        child: conversationsAsync.when(
          data: (rawConversations) {
            final archived = rawConversations.where(_isArchived).toList();
            final sorted = _sortConversations(
              rawConversations.where((c) => !_isArchived(c)).toList(),
            );
            final conversations = (sonar && _sonarUnreadOnly)
                ? sorted.where((c) => c.unreadCount > 0).toList()
                : sorted;
            final archivedEntry =
                archived.isEmpty ? null : _archivedEntryRow(archived, text);
            // 无会话，或「未读」筛选后为空（后者只在 sonar 下可能出现）。
            if (sorted.isEmpty || conversations.isEmpty) {
              final emptyState = Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.only(top: 96),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 26,
                      vertical: 24,
                    ),
                    decoration: AppSkin.panelDecoration(context),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          sorted.isEmpty
                              ? Icons.chat_bubble_outline
                              : Icons.search_off,
                          size: 44,
                          color: theme.colorScheme.onSurfaceVariant.withValues(
                            alpha: 0.4,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          sorted.isEmpty
                              ? text.t('empty_conversations')
                              : text.t('search_no_results'),
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (sorted.isEmpty) ...[
                          const SizedBox(height: 8),
                          Text(
                            text.t('start_chatting'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color:
                                  theme.colorScheme.onSurfaceVariant.withValues(
                                alpha: 0.7,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
              // 声呐皮肤：空状态也保留顶部大标题 + 加密状态行（否则连加密提示都看不到）。
              // 会话全被归档时空状态上方也要留入口，否则归档列表进不去。
              if (!sonar) {
                if (archivedEntry == null) return emptyState;
                return Column(
                  children: [archivedEntry, Expanded(child: emptyState)],
                );
              }
              return Column(
                children: [
                  _sonarMessagesHeader(text, sorted, rawConversations),
                  if (archivedEntry != null) archivedEntry,
                  Expanded(child: emptyState),
                ],
              );
            }

            final listView = RefreshIndicator(
              onRefresh: () =>
                  ref.read(conversationsProvider.notifier).refresh(),
              child: ListView.separated(
                itemCount: conversations.length,
                padding: EdgeInsets.fromLTRB(0, sonar ? 4 : 8, 0, sonar ? 120 : 88),
                separatorBuilder: (_, __) => sonar
                    ? Divider(
                        height: 1,
                        thickness: 1,
                        indent: 24,
                        endIndent: 24,
                        color: theme.dividerColor,
                      )
                    : Divider(
                        height: 1,
                        indent: _tileDividerIndent,
                        endIndent: 16,
                        color: theme.colorScheme.outlineVariant
                            .withValues(alpha: 0.45),
                      ),
                itemBuilder: (context, index) {
                  final conversation = conversations[index];
                  final isPinned = _pinnedConversationIds.contains(conversation.id);
                  final contactDisplayName =
                      _preferredConversationName(conversation);
                  final hasAvatar = conversation.contactAvatar != null &&
                      conversation.contactAvatar!.trim().isNotEmpty;
                  final avatarBg = AppSkin.avatarColorFromSeed(
                    '${conversation.contactUserId}-${conversation.contactUsername}',
                  );
                  if (sonar) {
                    return _swipeable(
                      conversation,
                      text,
                      _sonarConversationRow(
                        conversation,
                        isPinned,
                        contactDisplayName,
                        language,
                        text,
                      ),
                    );
                  }
                  return _swipeable(
                    conversation,
                    text,
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          color: isPinned
                              ? theme.colorScheme.primaryContainer.withValues(alpha: 0.15)
                              : null,
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 6,
                            ),
                            leading: CircleAvatar(
                              radius: 26,
                              backgroundColor: hasAvatar ? null : avatarBg,
                              backgroundImage: hasAvatar
                                  ? NetworkImage(conversation.contactAvatar!)
                                  : null,
                              child: !hasAvatar
                                  ? Text(
                                      contactDisplayName.isNotEmpty
                                          ? contactDisplayName[0]
                                              .toUpperCase()
                                          : 'U',
                                      style: AppSkin.avatarMonogramStyle(),
                                    )
                                  : null,
                            ),
                            title: Row(
                              children: [
                                if (isPinned)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 4),
                                    child: Icon(
                                      Icons.push_pin,
                                      size: 14,
                                      color: theme.colorScheme.primary,
                                    ),
                                  ),
                                Expanded(
                                  child: Text(
                                    contactDisplayName,
                                    style: theme.textTheme.titleMedium?.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                Text(
                                  _formatTimestamp(
                                      conversation.lastActiveAt, language, text),
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                            subtitle: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    conversation.lastMessage,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                if (conversation.unreadCount > 0)
                                  Container(
                                    margin: const EdgeInsets.only(left: 8),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: theme.colorScheme.error,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Text(
                                      conversation.unreadCount > 99
                                          ? '99+'
                                          : conversation.unreadCount.toString(),
                                      style: theme.textTheme.bodySmall?.copyWith(
                                        color: theme.colorScheme.onError,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            onLongPress: () => _showConversationMenu(context, conversation, text),
                            onTap: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (context) => ChatScreen(
                                    conversationId: conversation.id,
                                    contactId: conversation.contactUserId,
                                    contactName: contactDisplayName,
                                    contactAvatar: conversation.contactAvatar,
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                        if (conversations.length == 1)
                          Divider(
                            height: 1,
                            indent: _tileDividerIndent,
                            endIndent: 16,
                            color: theme.colorScheme.outlineVariant
                                .withValues(alpha: 0.45),
                          ),
                      ],
                    ),
                  );
                },
              ),
            );

            if (!sonar) {
              if (archivedEntry == null) return listView;
              return Column(
                children: [archivedEntry, Expanded(child: listView)],
              );
            }
            return Column(
              children: [
                _sonarMessagesHeader(text, sorted, rawConversations),
                if (archivedEntry != null) archivedEntry,
                Expanded(child: listView),
              ],
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, stack) => Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.error_outline,
                    size: 48, color: theme.colorScheme.error),
                const SizedBox(height: 16),
                Text('${text.t('load_failed')}: $error'),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () => ref
                      .read(conversationsProvider.notifier)
                      .loadConversations(),
                  child: Text(text.t('retry')),
                ),
              ],
            ),
          ),
        ),
      ),
      // 声呐皮肤把「新建会话」放进头部 note_add 图标，去掉 FAB。
      floatingActionButton: sonar
          ? null
          : Padding(
        padding: EdgeInsets.only(bottom: fabBottomOffset),
        child: FloatingActionButton(
          onPressed: () => _showNewChatSheet(text),
          tooltip: text.t('new_chat'),
          child: const Icon(Icons.edit),
        ),
      ),
    );
  }
}

class _ConversationSearchHit {
  final Conversation conversation;
  final String snippet;
  final int sentAt;

  const _ConversationSearchHit({
    required this.conversation,
    required this.snippet,
    required this.sentAt,
  });
}

class _ConversationSearchDelegate
    extends SearchDelegate<_ConversationSearchHit?> {
  static const double _tileDividerIndent = 90;
  final Future<List<_ConversationSearchHit>> Function(String keyword) onSearch;
  final AppText text;
  final Map<String, Future<List<_ConversationSearchHit>>> _cache = {};

  _ConversationSearchDelegate({
    required this.onSearch,
    required this.text,
  });

  String _displayName(Conversation conversation) {
    return conversation.contactDisplayName;
  }

  @override
  String? get searchFieldLabel => text.t('search_hint_conversations');

  @override
  ThemeData appBarTheme(BuildContext context) {
    final theme = Theme.of(context);
    return theme.copyWith(
      appBarTheme: theme.appBarTheme.copyWith(
        backgroundColor: theme.colorScheme.surface,
        foregroundColor: theme.colorScheme.onSurface,
        elevation: 0,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor:
            theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.75),
        hintStyle: theme.textTheme.titleLarge?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide(
            color: theme.colorScheme.primary.withValues(alpha: 0.45),
            width: 1,
          ),
        ),
      ),
      textTheme: theme.textTheme.copyWith(
        titleLarge: theme.textTheme.titleLarge?.copyWith(
          color: theme.colorScheme.onSurface,
        ),
      ),
    );
  }

  Future<List<_ConversationSearchHit>> _search(String q) {
    final keyword = q.trim().toLowerCase();
    if (keyword.isEmpty) return Future.value(const []);
    return _cache.putIfAbsent(keyword, () => onSearch(keyword));
  }

  @override
  List<Widget>? buildActions(BuildContext context) {
    return [
      if (query.isNotEmpty)
        IconButton(
          icon: const Icon(Icons.clear),
          onPressed: () => query = '',
        ),
    ];
  }

  @override
  Widget? buildLeading(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.arrow_back),
      onPressed: () => close(context, null),
    );
  }

  @override
  Widget buildResults(BuildContext context) => _buildResultList(context);

  @override
  Widget buildSuggestions(BuildContext context) => _buildResultList(context);

  Widget _buildResultList(BuildContext context) {
    final theme = Theme.of(context);
    if (query.trim().isEmpty) {
      return AppSkin.background(
        child: Center(
          child: Text(
            text.t('search_hint_conversations'),
            style: theme.textTheme.bodyLarge?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return AppSkin.background(
      child: FutureBuilder<List<_ConversationSearchHit>>(
        future: _search(query),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 12),
                  Text(
                    text.t('search_loading'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            );
          }

          final results = snapshot.data ?? const <_ConversationSearchHit>[];
          if (results.isEmpty) {
            return Center(
              child: Text(
                text.t('search_no_results'),
                style: theme.textTheme.bodyLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            );
          }

          return ListView.separated(
            itemCount: results.length,
            separatorBuilder: (_, __) => Divider(
              height: 1,
              indent: _tileDividerIndent,
              endIndent: 16,
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
            ),
            itemBuilder: (context, index) {
              final result = results[index];
              final conversation = result.conversation;
              final displayName = _displayName(conversation);
              final hasAvatar = conversation.contactAvatar != null &&
                  conversation.contactAvatar!.trim().isNotEmpty;
              final avatarBg = AppSkin.avatarColorFromSeed(
                '${conversation.contactUserId}-${conversation.contactUsername}',
              );
              return ListTile(
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                leading: CircleAvatar(
                  radius: 26,
                  backgroundColor: hasAvatar ? null : avatarBg,
                  backgroundImage: hasAvatar
                      ? NetworkImage(conversation.contactAvatar!)
                      : null,
                  child: !hasAvatar
                      ? Text(
                          displayName.isNotEmpty
                              ? displayName[0].toUpperCase()
                              : 'U',
                          style: AppSkin.avatarMonogramStyle(),
                        )
                      : null,
                ),
                title: Text(
                  displayName,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: Text(
                  result.snippet,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                onTap: () => close(context, result),
              );
            },
          );
        },
      ),
    );
  }
}


/// 左滑露出的单个操作按钮描述。
class _SwipeAction {
  const _SwipeAction({
    required this.icon,
    required this.label,
    required this.background,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color background;
  final VoidCallback onTap;
}

/// 左滑操作条（自绘，不额外引第三方依赖）。
/// 按钮随手势从右侧滑入，同一时刻只允许一行展开，由 [openRowId] 协调。
class _SwipeActionRow extends StatefulWidget {
  const _SwipeActionRow({
    super.key,
    required this.rowId,
    required this.openRowId,
    required this.actions,
    required this.child,
  });

  final int rowId;
  final ValueNotifier<int?> openRowId;
  final List<_SwipeAction> actions;
  final Widget child;

  @override
  State<_SwipeActionRow> createState() => _SwipeActionRowState();
}

class _SwipeActionRowState extends State<_SwipeActionRow>
    with SingleTickerProviderStateMixin {
  static const double _actionWidth = 78;

  late final AnimationController _controller;

  double get _maxExtent => _actionWidth * widget.actions.length;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
    widget.openRowId.addListener(_handleOpenRowChanged);
  }

  @override
  void dispose() {
    widget.openRowId.removeListener(_handleOpenRowChanged);
    _controller.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _SwipeActionRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 兜底：万一这一行被复用给了别的会话，立刻收起，不让展开的按钮换目标。
    if (oldWidget.rowId != widget.rowId && _controller.value > 0) {
      _controller.value = 0;
    }
  }

  void _handleOpenRowChanged() {
    if (widget.openRowId.value != widget.rowId && _controller.value > 0) {
      _controller.reverse();
    }
  }

  void _open() {
    _controller.forward();
    widget.openRowId.value = widget.rowId;
  }

  void _close() {
    _controller.reverse();
    if (widget.openRowId.value == widget.rowId) {
      widget.openRowId.value = null;
    }
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    final delta = details.primaryDelta ?? 0;
    _controller.value =
        (_controller.value - delta / _maxExtent).clamp(0.0, 1.0);
  }

  void _handleDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0;
    if (velocity < -300) {
      _open();
    } else if (velocity > 300) {
      _close();
    } else if (_controller.value > 0.45) {
      _open();
    } else {
      _close();
    }
  }

  void _runAction(_SwipeAction action) {
    _close();
    action.onTap();
  }

  Widget _buildAction(_SwipeAction action, double progress) {
    return GestureDetector(
      onTap: () => _runAction(action),
      child: Container(
        width: _actionWidth * progress,
        color: action.background,
        // 按钮内容保持原始宽度并裁切，滑出时是「滑入」而不是被压扁。
        child: ClipRect(
          child: OverflowBox(
            minWidth: _actionWidth,
            maxWidth: _actionWidth,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(action.icon, size: 21, color: Colors.white),
                const SizedBox(height: 4),
                Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 11),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onHorizontalDragUpdate: _handleDragUpdate,
      onHorizontalDragEnd: _handleDragEnd,
      child: AnimatedBuilder(
        animation: _controller,
        child: widget.child,
        builder: (context, child) {
          final progress = _controller.value;
          final offset = _maxExtent * progress;
          return Stack(
            children: [
              // 完全关闭时不建按钮，避免读屏软件念到看不见的操作。
              if (progress > 0)
                Positioned.fill(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      for (final action in widget.actions)
                        _buildAction(action, progress),
                    ],
                  ),
                ),
              Transform.translate(
                offset: Offset(-offset, 0),
                child: child,
              ),
              // 展开状态下先吃掉正文区域的点击，避免误进聊天页。
              if (offset > 0)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  right: offset,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _close,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
