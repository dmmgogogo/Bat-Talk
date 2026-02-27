import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import '../../../config/app_config.dart';
import '../../../models/conversation_model.dart';
import '../../../models/friend_model.dart';
import '../../../models/message_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/auth_service.dart';
import '../../../services/message_service.dart';
import '../chat/chat_screen.dart';
import '../debug/debug_token_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

class ConversationsTab extends ConsumerStatefulWidget {
  const ConversationsTab({super.key});

  @override
  ConsumerState<ConversationsTab> createState() => _ConversationsTabState();
}

class _ConversationsTabState extends ConsumerState<ConversationsTab> {
  final AuthService _authService = AuthService();
  static const double _tileDividerIndent = 90;

  @override
  void initState() {
    super.initState();
    // 加载会话列表
    Future.microtask(
        () => ref.read(conversationsProvider.notifier).loadConversations());
  }

  Future<void> _logout(AppText text) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(text.t('logout_confirm_title')),
        content: Text(text.t('logout_confirm_content')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(text.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(text.t('logout')),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await _authService.logout();
      ref.read(currentUserProvider.notifier).state = null;
      if (mounted) {
        Navigator.of(context).pushReplacementNamed('/login');
      }
    }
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
                                        style: TextStyle(
                                          color: AppSkin.avatarForegroundColor(
                                              avatarBg),
                                        ),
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
          contactName: conversation.contactUsername,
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

  @override
  Widget build(BuildContext context) {
    final conversationsAsync = ref.watch(conversationsProvider);
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);

    return Scaffold(
      appBar: AppBar(
        title: Text(text.t('messages')),
        actions: [
          IconButton(
            icon: const Icon(Icons.search),
            onPressed: () => conversationsAsync.whenData(
              (conversations) => _openConversationSearch(conversations, text),
            ),
            tooltip: text.t('search'),
          ),
          PopupMenuButton(
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'debug',
                child: Row(
                  children: [
                    const Icon(Icons.bug_report),
                    const SizedBox(width: 8),
                    Text(text.t('debug_token')),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'settings',
                child: Row(
                  children: [
                    const Icon(Icons.settings),
                    const SizedBox(width: 8),
                    Text(text.t('settings')),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'logout',
                child: Row(
                  children: [
                    const Icon(Icons.logout),
                    const SizedBox(width: 8),
                    Text(text.t('logout')),
                  ],
                ),
              ),
            ],
            onSelected: (value) {
              if (value == 'logout') {
                _logout(text);
              } else if (value == 'debug') {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                      builder: (context) => const DebugTokenScreen()),
                );
              }
            },
          ),
        ],
      ),
      body: AppSkin.background(
        child: conversationsAsync.when(
          data: (conversations) {
            if (conversations.isEmpty) {
              return Center(
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 26, vertical: 24),
                  decoration: AppSkin.panelDecoration(context),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.chat_bubble_outline,
                        size: 80,
                        color:
                            theme.colorScheme.onSurfaceVariant.withOpacity(0.5),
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
                          color: theme.colorScheme.onSurfaceVariant
                              .withOpacity(0.7),
                        ),
                      ),
                    ],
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
                  final hasAvatar = conversation.contactAvatar != null &&
                      conversation.contactAvatar!.trim().isNotEmpty;
                  final avatarBg = AppSkin.avatarColorFromSeed(
                    '${conversation.contactUserId}-${conversation.contactUsername}',
                  );
                  return ListTile(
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
                              conversation.contactUsername.isNotEmpty
                                  ? conversation.contactUsername[0]
                                      .toUpperCase()
                                  : 'U',
                              style: TextStyle(
                                color: AppSkin.avatarForegroundColor(avatarBg),
                              ),
                            )
                          : null,
                    ),
                    title: Row(
                      children: [
                        Expanded(
                          child: Text(
                            conversation.contactUsername,
                            style: theme.textTheme.titleMedium,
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
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => ChatScreen(
                            conversationId: conversation.id,
                            contactId: conversation.contactUserId,
                            contactName: conversation.contactUsername,
                            contactAvatar: conversation.contactAvatar,
                          ),
                        ),
                      );
                    },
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
      floatingActionButton: FloatingActionButton(
        onPressed: () => _showNewChatSheet(text),
        tooltip: text.t('new_chat'),
        child: const Icon(Icons.edit),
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
  final Future<List<_ConversationSearchHit>> Function(String keyword) onSearch;
  final AppText text;
  final Map<String, Future<List<_ConversationSearchHit>>> _cache = {};

  _ConversationSearchDelegate({
    required this.onSearch,
    required this.text,
  });

  @override
  String? get searchFieldLabel => text.t('search_hint_conversations');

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
    if (query.trim().isEmpty) {
      return Center(
        child: Text(text.t('search_hint_conversations')),
      );
    }

    return FutureBuilder<List<_ConversationSearchHit>>(
      future: _search(query),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 12),
                Text(text.t('search_loading')),
              ],
            ),
          );
        }

        final results = snapshot.data ?? const <_ConversationSearchHit>[];
        if (results.isEmpty) {
          return Center(
            child: Text(text.t('search_no_results')),
          );
        }

        return ListView.separated(
          itemCount: results.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (context, index) {
            final result = results[index];
            final conversation = result.conversation;
            final hasAvatar = conversation.contactAvatar != null &&
                conversation.contactAvatar!.trim().isNotEmpty;
            final avatarBg = AppSkin.avatarColorFromSeed(
              '${conversation.contactUserId}-${conversation.contactUsername}',
            );
            return ListTile(
              leading: CircleAvatar(
                backgroundColor: hasAvatar ? null : avatarBg,
                backgroundImage: hasAvatar
                    ? NetworkImage(conversation.contactAvatar!)
                    : null,
                child: !hasAvatar
                    ? Text(
                        conversation.contactUsername.isNotEmpty
                            ? conversation.contactUsername[0].toUpperCase()
                            : 'U',
                        style: TextStyle(
                          color: AppSkin.avatarForegroundColor(avatarBg),
                        ),
                      )
                    : null,
              ),
              title: Text(conversation.contactUsername),
              subtitle: Text(
                result.snippet,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: () => close(context, result),
            );
          },
        );
      },
    );
  }
}
