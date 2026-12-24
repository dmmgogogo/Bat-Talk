// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/desktop_caps.dart';
import '../../../providers/chat_list_provider.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../widgets/empty_state.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/sonar/sonar_support.dart';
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
        backgroundColor: theme.scaffoldBackgroundColor,
        surfaceTintColor: Colors.transparent,
        foregroundColor: theme.colorScheme.onSurface,
        elevation: 0,
        titleSpacing: 0,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor:
            theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.75),
        isDense: true,
        hintStyle: theme.textTheme.titleLarge?.copyWith(
          fontSize: DesktopLayout.enabled ? Tg.searchText : 16,
          fontWeight: FontWeight.w400,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        contentPadding: EdgeInsets.symmetric(
            horizontal: 14, vertical: DesktopLayout.enabled ? 7 : 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: theme.colorScheme.primary.withValues(alpha: 0.45),
            width: 1,
          ),
        ),
      ),
      textTheme: theme.textTheme.copyWith(
        titleLarge: theme.textTheme.titleLarge?.copyWith(
          fontSize: DesktopLayout.enabled ? Tg.searchText : 16,
          fontWeight: FontWeight.w400,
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
          icon: Icon(Icons.cancel,
              size: 20, color: Theme.of(context).colorScheme.onSurfaceVariant),
          onPressed: () => query = '',
        )
      else
        const SizedBox(width: Tg.side),
    ];
  }

  @override
  Widget? buildLeading(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.chevron_left_rounded, size: 28),
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: () => close(context, null),
    );
  }

  @override
  Widget buildResults(BuildContext context) => _buildResultList(context);

  @override
  Widget buildSuggestions(BuildContext context) => _buildResultList(context);

  /// 键盘弹起后剩下的高度不多，要能滚动。
  Widget _message(String title) => SizedBox.expand(
        child: SingleChildScrollView(
          child: EmptyState(
              icon: Icons.search_rounded, title: title, topOffset: 72),
        ),
      );

  Widget _buildResultList(BuildContext context) {
    final theme = Theme.of(context);
    if (query.trim().isEmpty) {
      return AppSkin.background(
        child: _message(text.t('search_hint_conversations')),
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
            return _message(text.t('search_no_results'));
          }

          return ListView.separated(
            itemCount: results.length,
            separatorBuilder: (_, __) => Divider(
              height: 1,
              thickness: 0.5,
              indent: ChatListRow.textStart,
              endIndent: Tg.side,
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
            ),
            itemBuilder: (context, index) {
              final result = results[index];
              return Consumer(builder: (context, ref, _) {
                final row = ref.watch(chatRowProvider(result.target));
                if (row == null) return const SizedBox.shrink();
                return ListTile(
                  // 电脑默认的紧凑密度会把头像压扁
                  visualDensity: VisualDensity.standard,
                  contentPadding: const EdgeInsets.symmetric(
                      horizontal: Tg.side, vertical: 6),
                  horizontalTitleGap: Tg.avatarGap,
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
                          style: isSonarSkin(context)
                              ? TextStyle(
                                  fontSize: DesktopLayout.enabled
                                      ? Tg.personName
                                      : 15.5,
                                  fontWeight: FontWeight.w500,
                                  color: theme.colorScheme.onSurface)
                              : theme.textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  ),
                  subtitle: Text(
                    result.snippet ?? row.preview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize:
                            DesktopLayout.enabled ? Tg.personSubtitle : 13,
                        height: 1.5,
                        color: theme.colorScheme.onSurfaceVariant),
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
