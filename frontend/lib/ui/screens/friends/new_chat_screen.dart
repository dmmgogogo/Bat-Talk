// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/friend_model.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/friend_provider.dart';
import '../../../utils/last_seen.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/tg/friend_picker.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';
import '../chat/chat_screen.dart';
import '../groups/create_group_screen.dart';
import 'new_contact_screen.dart';

/// 弹出「新建对话」。选了好友就关掉它，在 [context] 所在的导航里打开聊天。
Future<void> showNewChat(BuildContext context) async {
  final friend = await showTgSheet<Friend>(context, (_) => const NewChatScreen());
  if (friend == null || !context.mounted) return;
  final container = ProviderScope.containerOf(context, listen: false);
  openChatRoute<void>(
    context,
    target: DetailTarget.chat(friend.userId),
    builder: (_) => ChatScreen(
      conversationId:
          container.read(loadedConversationsProvider)?[friend.userId]?.id,
      contactId: friend.userId,
      contactName: friend.displayName,
      contactAvatar: friend.avatar,
    ),
  );
}

/// 新建对话：新建群组、新建联系人，下面是好友列表。
class NewChatScreen extends ConsumerStatefulWidget {
  const NewChatScreen({super.key});

  @override
  ConsumerState<NewChatScreen> createState() => _NewChatScreenState();
}

class _NewChatScreenState extends ConsumerState<NewChatScreen> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// 电脑上换成小卡片；手机在这张卡片里推入。
  void _newContact() {
    if (!DesktopLayout.enabled) return _push(const NewContactScreen());
    final root = Navigator.of(context, rootNavigator: true).context;
    closeTgSheet(context);
    showNewContact(root);
  }

  void _push(Widget page) => Navigator.push(
      context, MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final query = _search.text.trim().toLowerCase();
    return Scaffold(
      backgroundColor: TgColors.of(context).sheet,
      body: Column(children: [
        TgHeader(
          title: text.t('new_chat'),
          trailing: TgButton(
            icon: Icons.close_rounded,
            iconSize: 29,
            tooltip: text.t('close'),
            onPressed: () => closeTgSheet(context),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(Tg.side, 4, Tg.side, 8),
          child: SonarSearchField(
            hintText: text.t('search'),
            controller: _search,
            query: query,
            onChanged: (_) => setState(() {}),
            onClear: () => setState(_search.clear),
          ),
        ),
        Expanded(
          child: Column(children: [
            // 搜索时只看搜到的人
            if (query.isEmpty) ...[
              TgActionRow(
                icon: Icons.group_outlined,
                label: text.t('new_group'),
                onTap: () => _push(const CreateGroupScreen()),
              ),
              TgActionRow(
                icon: Icons.person_add_alt,
                label: text.t('new_contact_create'),
                onTap: _newContact,
              ),
            ],
            Expanded(
              child: FriendsLoader(
                value: ref.watch(friendListProvider),
                onRetry: () =>
                    ref.read(friendListProvider.notifier).loadFriends(),
                emptyText: text.t('no_chat_friends'),
                builder: (friends) => _list(text, [
                  for (final f in friends)
                    if (query.isEmpty ||
                        f.displayName.toLowerCase().contains(query) ||
                        f.username.toLowerCase().contains(query))
                      f
                ]),
              ),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _list(AppText text, List<Friend> friends) => friends.isEmpty
      ? SingleChildScrollView(
          child: EmptyState(
              icon: Icons.search_rounded,
              title: text.t('search_no_results'),
              topOffset: 48))
      : ListView.builder(
          padding: EdgeInsets.only(
              bottom: MediaQuery.paddingOf(context).bottom + 16),
          itemCount: friends.length,
          itemBuilder: (context, i) {
            final f = friends[i];
            final online = isOnlineNow(f.lastSeenAt, online: f.isOnline);
            return TgPersonRow(
              name: f.displayName,
              seed: contactAvatarSeed(f.userId, f.username),
              avatarUrl: f.avatar,
              subtitle: formatLastSeen(f.lastSeenAt, text, online: f.isOnline),
              subtitleColor:
                  online ? Theme.of(context).colorScheme.primary : null,
              onTap: () =>
                  Navigator.of(context, rootNavigator: true).pop<Friend>(f),
            );
          },
        );
}
