// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/friend_model.dart';
import '../../../models/group_model.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/photo_outbox_provider.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/last_seen.dart';
import '../../desktop/desktop_nav.dart' show DetailTarget;
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';

/// 一次最多发给几个会话：每个都要单独加密上传一份。
const kMaxPhotoRecipients = 10;

/// 「最近」里最多列几个。
const _maxRecent = 8;

/// 本机有没有这个群的密钥。没有的要先打开那个群领取，这里不代领：
/// 是否信任给密钥的人要用户在群聊页决定。
final _groupHasKeyProvider = FutureProvider.autoDispose.family<bool, int>(
    (ref, groupId) async =>
        await SignalProtocolService().getGroupKey(groupId) != null);

typedef _Entry = ({
  PhotoRecipient recipient,

  /// 搜索用，小写。
  String search,
  String seed,
  String subtitle,
  bool online,

  /// 不能选的原因，null 表示能选。
  String? blocked,
});

_Entry _private(Ref ref, int id, Friend? friend, AppText text) {
  final chat = ref.watch(loadedConversationsProvider.select((m) => m?[id]));
  final key = ref.watch(contactKeyStateProvider(id));
  final status = friend?.status;
  final name = friend?.displayName ?? chat?.contactDisplayName ?? '$id';
  final username = friend?.username ?? chat?.contactUsername ?? '';
  return (
    search: '$name\n$username'.toLowerCase(),
    recipient: (
      target: DetailTarget.chat(id),
      name: name,
      avatar: friend?.avatar ?? chat?.contactAvatar,
    ),
    seed: contactAvatarSeed(id, username),
    subtitle: friend == null
        ? ''
        : formatLastSeen(friend.lastSeenAt, text, online: friend.isOnline),
    online: friend != null &&
        isOnlineNow(friend.lastSeenAt, online: friend.isOnline),
    blocked: status == FriendStatus.blocked
        ? text.t('photo_blocked')
        : status != FriendStatus.accepted
            ? text.t('photo_not_friend')
            : key.blocked
                ? text.t('group_key_changed_member')
                : null,
  );
}

_Entry _group(Ref ref, Group group, AppText text) {
  final conflict = ref.watch(
      groupKeyConflictProvider.select((ids) => ids.contains(group.id)));
  final key = ref.watch(_groupHasKeyProvider(group.id));
  final members = text
      .t('groups_people_count')
      .replaceAll('{count}', '${group.memberCount}');
  return (
    search: group.groupName.toLowerCase(),
    recipient: (
      target: DetailTarget.group(group.id),
      name: group.groupName,
      avatar: group.avatar,
    ),
    seed: 'group-${group.id}-${group.groupName}',
    subtitle: members,
    online: false,
    blocked: conflict
        ? text.t('photo_group_key_reused')
        : key.isLoading
            ? members // 正在查，马上就好
            : key.valueOrNull == true
                ? null
                : text.t('photo_group_no_key'),
  );
}

typedef _Recipients = ({List<_Entry> recent, List<_Entry> others});

/// 能列出来的全部会话，每个只出现一次。勾选和搜索时不用重算。好友还没加载好时为 null。
final _recipientsProvider = Provider.autoDispose<_Recipients?>((ref) {
  final friends = ref.watch(friendListProvider).valueOrNull;
  if (friends == null) return null;
  final text = AppText(ref.watch(appLanguageProvider));
  final byId = {for (final f in friends) f.userId: f};
  final groups = ref.watch(loadedGroupsProvider) ?? const <int, Group>{};
  List<_Entry> sorted(Iterable<_Entry> entries) =>
      entries.toList()..sort((a, b) => a.search.compareTo(b.search));
  final all = <DetailTarget, _Entry>{
    for (final e in [
      ...sorted([
        for (final f in friends)
          if (f.status == FriendStatus.accepted ||
              f.status == FriendStatus.blocked)
            _private(ref, f.userId, f, text)
      ]),
      ...sorted([for (final g in groups.values) _group(ref, g, text)]),
    ])
      e.recipient.target: e,
  };
  final recent = [
    for (final t in ref
        .watch(visibleChatsProvider)
        .items
        .take(_maxRecent))
      all.remove(t) ?? _private(ref, t.id, byId[t.id], text)
  ];
  return (recent: recent, others: all.values.toList());
});

/// 选要发给谁：最近的聊天在前，下面是其余的好友和群，每个只出现一次。返回选中的，关掉返回 null。
class PhotoRecipientsScreen extends ConsumerStatefulWidget {
  const PhotoRecipientsScreen({super.key});

  @override
  ConsumerState<PhotoRecipientsScreen> createState() =>
      _PhotoRecipientsScreenState();
}

class _PhotoRecipientsScreenState extends ConsumerState<PhotoRecipientsScreen> {
  final _search = TextEditingController();
  final _selected = <DetailTarget>{};

  /// 上一次的，刷新途中列表不闪。
  _Recipients? _last;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final data = _last = ref.watch(_recipientsProvider) ?? _last;
    final Widget body;
    var chosen = const <_Entry>[];
    if (data == null) {
      body = ref.watch(friendListProvider.select((v) => v.hasError))
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(text.t('load_friends_failed')),
                const SizedBox(height: 16),
                ElevatedButton(
                    onPressed: () =>
                        ref.read(friendListProvider.notifier).loadFriends(),
                    child: Text(text.t('retry'))),
              ]),
            )
          : const Center(child: CircularProgressIndicator());
    } else {
      final known = {
        for (final e in data.recent.followedBy(data.others))
          e.recipient.target: e
      };
      // 选了之后又不能发的（被屏蔽、密钥变了、退了群）去掉
      _selected.removeWhere(
          (t) => known[t] == null || known[t]!.blocked != null);
      chosen = [for (final t in _selected) known[t]!];
      body = _list(text, data.recent, data.others);
    }
    return Scaffold(
      backgroundColor: TgColors.of(context).sheet,
      body: Column(children: [
        TgHeader(
          title: text.t('photo_send_to'),
          subtitle: '${chosen.length}/$kMaxPhotoRecipients',
          leading: TgButton(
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
            query: _search.text,
            onChanged: (_) => setState(() {}),
            onClear: () => setState(_search.clear),
          ),
        ),
        Expanded(child: body),
        if (chosen.isNotEmpty) _bottomBar(context, text, chosen),
      ]),
    );
  }

  Widget _list(AppText text, List<_Entry> recent, List<_Entry> others) {
    final query = _search.text.trim().toLowerCase();
    List<_Entry> match(Iterable<_Entry> entries) => [
          for (final e in entries)
            if (e.search.contains(query)) e
        ];
    final rows = <(String?, _Entry?, bool)>[];
    void section(String title, List<_Entry> entries) {
      if (entries.isEmpty) return;
      rows.add((title, null, false));
      for (final (i, e) in entries.indexed) {
        rows.add((null, e, i < entries.length - 1));
      }
    }

    section(text.t('photo_recent'), match(recent));
    section(text.t('photo_friends'),
        match(others.where((e) => !e.recipient.target.isGroup)));
    section(text.t('tab_groups'),
        match(others.where((e) => e.recipient.target.isGroup)));
    if (rows.isEmpty) {
      return SingleChildScrollView(
        child: EmptyState(
          icon: query.isEmpty ? Icons.people_alt_rounded : Icons.search_rounded,
          title:
              text.t(query.isEmpty ? 'no_chat_friends' : 'search_no_results'),
          topOffset: 48,
        ),
      );
    }
    return ListView.builder(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.only(
          bottom: _selected.isEmpty
              ? MediaQuery.paddingOf(context).bottom + 16
              : 16),
      itemCount: rows.length,
      itemBuilder: (context, i) {
        final (title, entry, divider) = rows[i];
        return title != null
            ? _header(context, title)
            : _row(context, entry!, divider);
      },
    );
  }

  Widget _header(BuildContext context, String title) => Semantics(
        header: true,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Tg.side, 10, Tg.side, 4),
          child: Text(title,
              style: TextStyle(
                  fontSize: Tg.sectionTextSize,
                  height: 1.2,
                  letterSpacing: 0,
                  color: TgColors.of(context).secondary)),
        ),
      );

  Widget _row(BuildContext context, _Entry entry, bool divider) {
    final target = entry.recipient.target;
    final checked = _selected.contains(target);
    // 选满了只能取消
    final enabled = entry.blocked == null &&
        (checked || _selected.length < kMaxPhotoRecipients);
    return TgPersonRow(
      checked: checked,
      enabled: enabled,
      name: entry.recipient.name!,
      seed: entry.seed,
      avatarUrl: entry.recipient.avatar,
      subtitle: entry.blocked ?? entry.subtitle,
      subtitleColor: entry.online && entry.blocked == null
          ? Theme.of(context).colorScheme.primary
          : null,
      divider: divider,
      onTap: enabled
          ? () => setState(() =>
              checked ? _selected.remove(target) : _selected.add(target))
          : null,
    );
  }

  Widget _bottomBar(BuildContext context, AppText text, List<_Entry> chosen) {
    final colors = TgColors.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.sheet,
        border: Border(
            top: BorderSide(color: colors.separator, width: Tg.hairline)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Tg.side, 8, Tg.side, 8),
          child: Row(children: [
            Expanded(
              child: Text(
                [for (final e in chosen) e.recipient.name].join(
                    ref.read(appLanguageProvider) == AppLanguage.en
                        ? ', '
                        : '、'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 15,
                    height: 1.25,
                    letterSpacing: 0,
                    color: Theme.of(context).colorScheme.onSurface),
              ),
            ),
            const SizedBox(width: 12),
            TgButton(
              icon: Icons.arrow_upward_rounded,
              filled: true,
              tooltip: text.t('photo_send'),
              onPressed: () =>
                  Navigator.of(context, rootNavigator: true)
                      .pop<List<PhotoRecipient>>(
                          [for (final e in chosen) e.recipient]),
            ),
          ]),
        ),
      ),
    );
  }
}
