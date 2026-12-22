import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/chat_list_provider.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import 'chat_list_row.dart';

class ChatSearchHit {
  const ChatSearchHit(this.target, {this.snippet});

  final DetailTarget target;

  /// 命中的消息片段；按名字命中时为 null，显示最后一条消息。
  final String? snippet;
}

/// 聊天搜索页：好友和群按名字，私聊消息按内容。
class ChatSearchDelegate
    extends SearchDelegate<ChatSearchHit?> {
  static const double _tileDividerIndent = 90;
  final Future<List<ChatSearchHit>> Function(String keyword) onSearch;
  final AppText text;
  final Map<String, Future<List<ChatSearchHit>>> _cache = {};

  ChatSearchDelegate({
    required this.onSearch,
    required this.text,
  });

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

  Future<List<ChatSearchHit>> _search(String q) {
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
      child: FutureBuilder<List<ChatSearchHit>>(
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

          final results = snapshot.data ?? const <ChatSearchHit>[];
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
              return Consumer(builder: (context, ref, _) {
                final row = ref.watch(chatRowProvider(result.target));
                if (row == null) return const SizedBox.shrink();
                return ListTile(
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  leading: ChatAvatar(row: row),
                  title: Row(
                    children: [
                      if (result.target.isGroup)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(end: 4),
                          child: Icon(Icons.group,
                              size: 16,
                              color: theme.colorScheme.onSurfaceVariant),
                        ),
                      Expanded(
                        child: Text(
                          row.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  subtitle: Text(
                    result.snippet ?? row.preview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  onTap: () => close(context, result),
                );
              });
            },
          );
        },
      ),
    );
  }
}
