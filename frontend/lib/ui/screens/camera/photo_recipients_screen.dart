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
  String seed,
  String subtitle,
  bool online,

  /// 不能选的原因，null 表示能选。
  String? blocked,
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

  /// 上一次加载成功的，刷新途中列表不闪。
  List<Friend>? _friends;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  _Entry _private(int id, Friend? friend, AppText text) {
    final chat = ref.watch(loadedConversationsProvider.select((m) => m?[id]));
    final key = ref.watch(contactKeyStateProvider(id));
    final status = friend?.status;
    return (
      recipient: (
        target: DetailTarget.chat(id),
        name: friend?.displayName ?? chat?.contactDisplayName ?? '$id',
        avatar: friend?.avatar ?? chat?.contactAvatar,
      ),
      seed: contactAvatarSeed(
          id, friend?.username ?? chat?.contactUsername ?? ''),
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

  _Entry _group(Group group, AppText text) {
    final conflict = ref.watch(
        groupKeyConflictProvider.select((ids) => ids.contains(group.id)));
    final key = ref.watch(_groupHasKeyProvider(group.id));
    final members = text
        .t('groups_people_count')
        .replaceAll('{count}', '${group.memberCount}');
    return (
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

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final friendList = ref.watch(friendListProvider);
    if (friendList case AsyncData(:final value)) _friends = value;
    final friends = _friends;
    final Widget body;
    var chosen = const <_Entry>[];
    if (friends == null) {
      body = friendList.hasError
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
      final byId = {for (final f in friends) f.userId: f};
      final groups = ref.watch(loadedGroupsProvider) ?? const <int, Group>{};
      int byName(_Entry a, _Entry b) => a.recipient.name
          .toLowerCase()
          .compareTo(b.recipient.name.toLowerCase());
      final all = <DetailTarget, _Entry>{
        for (final e in [
          for (final f in friends)
            if (f.status == FriendStatus.accepted ||
                f.status == FriendStatus.blocked)
              _private(f.userId, f, text)
        ]..sort(byName))
          e.recipient.target: e,
        for (final e in [for (final g in groups.values) _group(g, text)]
          ..sort(byName))
          e.recipient.target: e,
      };
      final recent = [
        for (final t
            in ref.watch(visibleChatsProvider(ChatFilter.all)).items.take(_maxRecent))
          all[t] ?? _private(t.id, byId[t.id], text)
      ];
      final known = {...all, for (final e in recent) e.recipient.target: e};
      // 选了之后又不能发的（被屏蔽、密钥变了、退了群）去掉
      _selected.removeWhere(
          (t) => known[t] == null || known[t]!.blocked != null);
      chosen = [for (final t in _selected) known[t]!];
      // 最近里列出的，下面不再重复
      final listed = {for (final e in recent) e.recipient.target};
      body = _list(text, recent, [
        for (final e in all.values)
          if (!listed.contains(e.recipient.target)) e
      ]);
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
            if (e.recipient.name.toLowerCase().contains(query) ||
                e.seed.toLowerCase().contains(query) &&
                    !e.recipient.target.isGroup)
              e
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
      name: entry.recipient.name,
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
