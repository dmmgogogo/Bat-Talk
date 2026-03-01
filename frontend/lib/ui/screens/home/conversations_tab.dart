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
import '../../../services/message_service.dart';
import '../chat/chat_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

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

  @override
  void initState() {
    super.initState();
    _loadPinnedConversations();
    Future.microtask(
        () => ref.read(conversationsProvider.notifier).loadConversations());
  }

  Future<void> _loadPinnedConversations() async {
    try {
      final box = await Hive.openBox(_hiveBoxName);
      final ids = box.get('pinned_conversations', defaultValue: <dynamic>[]);
      if (mounted) {
        setState(() {
          _pinnedConversationIds = (ids as List).map((e) => e as int).toSet();
        });
      }
    } catch (_) {}
  }

  Future<void> _savePinnedConversations() async {
    final box = await Hive.openBox(_hiveBoxName);
    await box.put('pinned_conversations', _pinnedConversationIds.toList());
  }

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
    showModalBottomSheet(
      context: ctx,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(isPinned ? Icons.push_pin_outlined : Icons.push_pin),
              title: Text(isPinned ? text.t('conv_unpin') : text.t('conv_pin')),
              onTap: () {
                Navigator.pop(sheetCtx);
                _togglePinConversation(conversation.id);
              },
            ),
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
                text.t('conv_delete_server').replaceAll('{name}', conversation.contactUsername),
                style: const TextStyle(color: Colors.red),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                _confirmDeleteServer(ctx, conversation, text);
              },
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
    _savePinnedConversations();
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
              _hideConversationLocally(conversation);
            },
            child: Text(text.t('confirm'), style: const TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
  }

  Future<void> _hideConversationLocally(Conversation conversation) async {
    try {
      final box = await Hive.openBox(_hiveBoxName);
      box.put('hidden_conv_${conversation.id}', true);
      ref.read(conversationsProvider.notifier).removeConversation(conversation.id);
      setState(() {
        _pinnedConversationIds.remove(conversation.id);
      });
      _savePinnedConversations();
    } catch (_) {}
  }

  void _confirmDeleteServer(BuildContext ctx, Conversation conversation, AppText text) {
    final name = conversation.contactUsername;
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
    try {
      final count = await MessageService().deleteMyConversationMessages(conversation.id);
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(
            content: Text(text.t('conv_server_deleted').replaceAll('{count}', '$count')),
            duration: const Duration(seconds: 2),
          ),
        );
      }
      ref.read(conversationsProvider.notifier).refresh();
    } catch (e) {
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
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
    Map<int, String> friendDisplayNames,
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
        friendDisplayNames: friendDisplayNames,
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
          contactName:
              _preferredConversationName(conversation, friendDisplayNames),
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

  String _preferredConversationName(
    Conversation conversation,
    Map<int, String> friendDisplayNames,
  ) {
    final preferred = friendDisplayNames[conversation.contactUserId];
    if (preferred != null && preferred.trim().isNotEmpty) {
      return preferred;
    }
    return conversation.contactUsername;
  }

  @override
  Widget build(BuildContext context) {
    final conversationsAsync = ref.watch(conversationsProvider);
    final friendsAsync = ref.watch(friendListProvider);
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final fabBottomOffset = MediaQuery.paddingOf(context).bottom + 98;
    final friendDisplayNames = <int, String>{
      for (final friend in friendsAsync.valueOrNull ?? const <Friend>[])
        friend.userId: friend.displayName,
    };

    return Scaffold(
      appBar: AppBar(
        title: Text(text.t('messages')),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: GestureDetector(
              onTap: () => conversationsAsync.whenData(
                (conversations) => _openConversationSearch(
                  conversations,
                  text,
                  friendDisplayNames,
                ),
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
            final conversations = _sortConversations(rawConversations);
            if (conversations.isEmpty) {
              return Align(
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
                          Icons.chat_bubble_outline,
                          size: 80,
                          color: theme.colorScheme.onSurfaceVariant.withValues(
                            alpha: 0.5,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          text.t('empty_conversations'),
                          style: theme.textTheme.titleMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          text.t('start_chatting'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant.withValues(
                              alpha: 0.7,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }

            return RefreshIndicator(
              onRefresh: () =>
                  ref.read(conversationsProvider.notifier).refresh(),
              child: ListView.separated(
                itemCount: conversations.length,
                padding: const EdgeInsets.fromLTRB(0, 8, 0, 88),
                separatorBuilder: (_, __) => Divider(
                  height: 1,
                  indent: _tileDividerIndent,
                  endIndent: 16,
                  color:
                      theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
                ),
                itemBuilder: (context, index) {
                  final conversation = conversations[index];
                  final isPinned = _pinnedConversationIds.contains(conversation.id);
                  final contactDisplayName = _preferredConversationName(
                    conversation,
                    friendDisplayNames,
                  );
                  final hasAvatar = conversation.contactAvatar != null &&
                      conversation.contactAvatar!.trim().isNotEmpty;
                  final avatarBg = AppSkin.avatarColorFromSeed(
                    '${conversation.contactUserId}-${conversation.contactUsername}',
                  );
                  return Column(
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
      floatingActionButton: Padding(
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
  final Map<int, String> friendDisplayNames;
  final Map<String, Future<List<_ConversationSearchHit>>> _cache = {};

  _ConversationSearchDelegate({
    required this.onSearch,
    required this.text,
    required this.friendDisplayNames,
  });

  String _displayName(Conversation conversation) {
    final preferred = friendDisplayNames[conversation.contactUserId];
    if (preferred != null && preferred.trim().isNotEmpty) {
      return preferred;
    }
    return conversation.contactUsername;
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
