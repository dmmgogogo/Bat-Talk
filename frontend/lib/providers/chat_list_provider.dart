import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_config.dart';
import '../models/conversation_model.dart';
import '../models/group_model.dart';
import '../services/chat_local_state.dart';
import '../services/message_cache_service.dart';
import '../ui/desktop/desktop_nav.dart' show DetailTarget;
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../utils/json_utils.dart';
import 'contact_avatar_seed.dart';
import 'group_preview_provider.dart';
import 'group_provider.dart';
import 'message_provider.dart';

/// 聊天列表把私聊和群聊合在一起。会话 id、联系人 id、群 id 是三套编号，会重复，
/// 所以行一律用 [DetailTarget] 区分（私聊是联系人 id，群聊是群 id）。

/// 私聊，联系人 id → 会话，顺序同服务器。null 表示还没有加载成功过。
/// 刷新途中和失败时保留上次的，一边失败不影响另一边。
final loadedConversationsProvider = StateNotifierProvider.autoDispose<
    LoadedNotifier<Conversation>, Map<int, Conversation>?>((ref) {
  final notifier = LoadedNotifier<Conversation>((c) => c.contactUserId);
  ref.listen(conversationsProvider, (_, next) => notifier.accept(next),
      fireImmediately: true);
  return notifier;
});

/// 群 id → 群，其余同 [loadedConversationsProvider]。
final loadedGroupsProvider = StateNotifierProvider.autoDispose<
    LoadedNotifier<Group>, Map<int, Group>?>((ref) {
  final notifier = LoadedNotifier<Group>((g) => g.id);
  ref.listen(groupListProvider, (_, next) => notifier.accept(next),
      fireImmediately: true);
  return notifier;
});

/// 记住列表上一次加载成功的结果。
class LoadedNotifier<T> extends StateNotifier<Map<int, T>?> {
  LoadedNotifier(this._idOf) : super(null);

  final int Function(T) _idOf;
  String? _account = MessageCacheService.currentAccount;

  void accept(AsyncValue<List<T>> next) {
    final account = MessageCacheService.currentAccount;
    if (next is AsyncData<List<T>>) {
      state = {for (final item in next.value) _idOf(item): item};
    } else if (account != _account) {
      state = null; // 换了账号，上一个账号的不能留着
    }
    _account = account;
  }
}

/// 只存在本机的会话设置。群的置顶和免打扰在 [groupPinProvider]、[groupMuteProvider]。
@immutable
class ChatFlags {
  const ChatFlags({
    this.pinnedConversations = const {},
    this.archivedConversations = const {},
    this.archivedGroups = const {},
    this.unreadMarks = const {},
  });

  /// 会话 id。
  final Set<int> pinnedConversations;
  final Set<int> archivedConversations;

  /// 群 id。
  final Set<int> archivedGroups;

  /// 手动标记为未读的会话。
  final Set<DetailTarget> unreadMarks;

  ChatFlags copyWith({
    Set<int>? pinnedConversations,
    Set<int>? archivedConversations,
    Set<int>? archivedGroups,
    Set<DetailTarget>? unreadMarks,
  }) =>
      ChatFlags(
        pinnedConversations: pinnedConversations ?? this.pinnedConversations,
        archivedConversations:
            archivedConversations ?? this.archivedConversations,
        archivedGroups: archivedGroups ?? this.archivedGroups,
        unreadMarks: unreadMarks ?? this.unreadMarks,
      );
}

final chatFlagsProvider =
    StateNotifierProvider.autoDispose<ChatFlagsNotifier, ChatFlags>(
        (ref) => ChatFlagsNotifier());

class ChatFlagsNotifier extends StateNotifier<ChatFlags> {
  ChatFlagsNotifier() : super(const ChatFlags()) {
    _loading = _load();
  }

  final _local = ChatLocalState();

  /// 成功读出来过才写回，否则会拿空集合覆盖掉真实的记录。
  bool _loaded = false;
  late final Future<void> _loading;

  Future<void> _load() async {
    try {
      final box = await _local.open();
      if (!mounted) return;
      state = ChatFlags(
        pinnedConversations: _ids(box.get(_local.pinnedConversations)),
        archivedConversations: _ids(box.get(_local.archivedConversations)),
        archivedGroups: _ids(box.get(_local.archivedGroups)),
        unreadMarks: {
          for (final id in _ids(box.get(_local.unreadMarkChats)))
            DetailTarget.chat(id),
          for (final id in _ids(box.get(_local.unreadMarkGroups)))
            DetailTarget.group(id),
        },
      );
      _loaded = true;
    } catch (e) {
      debugPrint('读取本机会话状态失败: $e');
    }
  }

  static Set<int> _ids(Object? raw) => {
        if (raw is List)
          for (final item in raw)
            if (item is num ? item.toInt() : int.tryParse('$item')
                case final id?)
              id
      };

  /// 先改界面再落盘。落盘失败时改回去并抛出，否则重启后状态又变回来。
  Future<void> _save(ChatFlags next) async {
    final previous = state;
    state = next;
    if (!_loaded) return;
    try {
      final box = await _local.open();
      await box.putAll({
        _local.pinnedConversations: next.pinnedConversations.toList(),
        _local.archivedConversations: next.archivedConversations.toList(),
        _local.archivedGroups: next.archivedGroups.toList(),
        _local.unreadMarkChats: [
          for (final t in next.unreadMarks)
            if (!t.isGroup) t.id
        ],
        _local.unreadMarkGroups: [
          for (final t in next.unreadMarks)
            if (t.isGroup) t.id
        ],
      });
    } catch (_) {
      if (mounted && identical(state, next)) state = previous;
      rethrow;
    }
  }

  static Set<int> _with(Set<int> ids, int id, bool present) =>
      present ? {...ids, id} : ({...ids}..remove(id));

  Future<void> togglePinned(int conversationId) => _save(state.copyWith(
      pinnedConversations: _with(state.pinnedConversations, conversationId,
          !state.pinnedConversations.contains(conversationId))));

  /// 归档的同时取消置顶。
  Future<void> setConversationArchived(int conversationId, bool archived) =>
      _save(state.copyWith(
        pinnedConversations: archived
            ? _with(state.pinnedConversations, conversationId, false)
            : null,
        archivedConversations:
            _with(state.archivedConversations, conversationId, archived),
      ));

  Future<void> setGroupArchived(int groupId, bool archived) =>
      _save(state.copyWith(
          archivedGroups: _with(state.archivedGroups, groupId, archived)));

  /// 手动标记为未读，或去掉标记。先等读盘结束：从通知冷启动进聊天时，盘上的标记还没读出来。
  Future<void> setUnreadMark(DetailTarget target, bool marked) async {
    await _loading;
    if (!mounted || state.unreadMarks.contains(target) == marked) return;
    await _save(state.copyWith(
        unreadMarks: marked
            ? {...state.unreadMarks, target}
            : ({...state.unreadMarks}..remove(target))));
  }

  /// 删除对话之后，置顶和归档一起清掉。
  Future<void> forgetConversation(int conversationId) => _save(state.copyWith(
        pinnedConversations:
            _with(state.pinnedConversations, conversationId, false),
        archivedConversations:
            _with(state.archivedConversations, conversationId, false),
      ));
}

/// 聊天页打开时去掉手动未读的标记。列表不在时不管。
void clearUnreadMark(WidgetRef ref, DetailTarget target) {
  if (!ref.exists(chatFlagsProvider)) return;
  ref
      .read(chatFlagsProvider.notifier)
      .setUnreadMark(target, false)
      .catchError((Object e) => debugPrint('清除手动未读失败: $e'));
}

/// 一组会话，按内容比较：顺序没变就不通知列表。
@immutable
class ChatTargets {
  const ChatTargets(this.items);
  final List<DetailTarget> items;

  @override
  bool operator ==(Object other) =>
      other is ChatTargets && listEquals(other.items, items);

  @override
  int get hashCode => Object.hashAll(items);
}

typedef _Sortable = ({DetailTarget target, DateTime at, bool pinned, int tie});

/// 全部会话（含已归档）排好序。只在列表、置顶、活跃时间变化时重算。
final _sortedChatsProvider = Provider.autoDispose<ChatTargets>((ref) {
  final conversations = ref.watch(loadedConversationsProvider) ?? const {};
  final groups = ref.watch(loadedGroupsProvider) ?? const {};
  final activity = ref.watch(groupActivityProvider);
  final pinnedGroups = ref.watch(groupPinProvider);
  final pinned =
      ref.watch(chatFlagsProvider.select((f) => f.pinnedConversations));

  var index = 0;
  final entries = <_Sortable>[
    for (final c in conversations.values)
      (
        target: DetailTarget.chat(c.contactUserId),
        at: JsonUtils.dateFromSeconds(c.lastActiveAt),
        pinned: pinned.contains(c.id),
        tie: index++,
      ),
    for (final g in groups.values)
      (
        target: DetailTarget.group(g.id),
        at: _activeAt(g, activity[g.id]),
        pinned: pinnedGroups.contains(g.id),
        tie: -g.id,
      ),
  ]..sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      final byTime = b.at.compareTo(a.at);
      if (byTime != 0) return byTime;
      // 时间相同：私聊在前并保持服务器的顺序，群按 id 倒序
      if (a.target.isGroup != b.target.isGroup) return a.target.isGroup ? 1 : -1;
      return a.tie.compareTo(b.tie);
    });
  return ChatTargets([for (final e in entries) e.target]);
});

/// 服务器给的最后消息时间和本机后来看到的收发时间，取较晚的；从没聊过的群按建群时间
/// （接口没有给入群时间）。
DateTime _activeAt(Group group, DateTime? local) {
  final server = group.lastMessageAt ?? group.createdAt;
  return local != null && local.isAfter(server) ? local : server;
}

final _archivedTargetsProvider = Provider.autoDispose<Set<DetailTarget>>((ref) {
  final conversations = ref.watch(loadedConversationsProvider) ?? const {};
  final flags = ref.watch(chatFlagsProvider);
  return {
    for (final c in conversations.values)
      if (flags.archivedConversations.contains(c.id))
        DetailTarget.chat(c.contactUserId),
    for (final id in flags.archivedGroups) DetailTarget.group(id),
  };
});

/// 群的未读：群列表里的，加上之后推来的。
final groupUnreadCountsProvider = Provider.autoDispose<Map<int, int>>((ref) {
  final groups = ref.watch(loadedGroupsProvider) ?? const {};
  final pushed = ref.watch(groupUnreadProvider);
  return {
    for (final g in groups.values)
      g.id: (g.unreadCount ?? 0) + (pushed[g.id] ?? 0)
  };
});

/// 有未读的会话 → 未读数。手动标记的没有未读消息时算 1（照 Telegram）。
final _unreadProvider = Provider.autoDispose<Map<DetailTarget, int>>((ref) => {
      for (final t in _shownUnreadMarks(ref)) t: 1,
      for (final c in (ref.watch(loadedConversationsProvider) ?? const {}).values)
        if (c.unreadCount > 0) DetailTarget.chat(c.contactUserId): c.unreadCount,
      for (final e in ref.watch(groupUnreadCountsProvider).entries)
        if (e.value > 0) DetailTarget.group(e.key): e.value,
    });

/// 手动标记为未读、还在列表里的。
Iterable<DetailTarget> _shownUnreadMarks(Ref ref) {
  final chats = ref.watch(loadedConversationsProvider) ?? const {};
  final groups = ref.watch(loadedGroupsProvider) ?? const {};
  return ref
      .watch(chatFlagsProvider.select((f) => f.unreadMarks))
      .where((t) => (t.isGroup ? groups : chats).containsKey(t.id));
}

/// 底栏角标里手动标记的部分：没有未读消息的每个算 1，免打扰的群不计。
final unreadMarkCountProvider = Provider.autoDispose<int>((ref) {
  final chats = ref.watch(loadedConversationsProvider) ?? const {};
  final counts = ref.watch(groupUnreadCountsProvider);
  final muted = ref.watch(groupMuteProvider);
  return _shownUnreadMarks(ref)
      .where((t) => t.isGroup
          ? (counts[t.id] ?? 0) == 0 && !muted.contains(t.id)
          : (chats[t.id]?.unreadCount ?? 0) == 0)
      .length;
});

/// 有未读的会话，含手动标记的。
final unreadTargetsProvider = Provider.autoDispose<Set<DetailTarget>>(
    (ref) => ref.watch(_unreadProvider).keys.toSet());

/// 手机上多选编辑时勾上的会话，没有在编辑时为 null。参数是不是归档页。
final chatSelectionProvider = StateProvider.autoDispose
    .family<Set<DetailTarget>?, bool>((ref, archivedPage) => null);

enum ChatFilter { all, unread, groups }

/// 聊天列表当前的筛选，只有电脑上有：在左窄栏里选，窗口窄时在筛选条里选。
final chatFilterProvider =
    StateProvider.autoDispose<ChatFilter>((ref) => ChatFilter.all);

/// 某个筛选里有未读的会话数。
final filterUnreadProvider =
    Provider.autoDispose.family<int, ChatFilter>((ref, filter) => ref
        .watch(visibleChatsProvider(ChatFilter.unread))
        .items
        .where((t) => filter != ChatFilter.groups || t.isGroup)
        .length);

/// 主列表（不含已归档）按 [ChatFilter] 筛选后的结果。
final visibleChatsProvider =
    Provider.autoDispose.family<ChatTargets, ChatFilter>((ref, filter) {
  final archived = ref.watch(_archivedTargetsProvider);
  final unread = filter == ChatFilter.unread
      ? ref.watch(_unreadProvider)
      : const <DetailTarget, int>{};
  return ChatTargets([
    for (final t in ref.watch(_sortedChatsProvider).items)
      if (!archived.contains(t) &&
          switch (filter) {
            ChatFilter.all => true,
            ChatFilter.unread => unread.containsKey(t),
            ChatFilter.groups => t.isGroup,
          })
        t
  ]);
});

/// 主列表最前面有几个是置顶的。单独算成一个数，会话内容变化时列表不用重建。
final pinnedCountProvider =
    Provider.autoDispose.family<int, ChatFilter>((ref, filter) {
  final groups = ref.watch(groupPinProvider);
  final chats =
      ref.watch(chatFlagsProvider.select((f) => f.pinnedConversations));
  final conversations = ref.watch(loadedConversationsProvider);
  return ref
      .watch(visibleChatsProvider(filter))
      .items
      .takeWhile((t) => t.isGroup
          ? groups.contains(t.id)
          : chats.contains(conversations?[t.id]?.id))
      .length;
});

/// 已归档的，顺序同主列表。
final archivedChatsProvider = Provider.autoDispose<ChatTargets>((ref) {
  final archived = ref.watch(_archivedTargetsProvider);
  return ChatTargets([
    for (final t in ref.watch(_sortedChatsProvider).items)
      if (archived.contains(t)) t
  ]);
});

/// 归档入口的未读合计。免打扰的群不计，与底栏角标一致。
final archivedUnreadProvider = Provider.autoDispose<int>((ref) {
  final unread = ref.watch(_unreadProvider);
  final muted = ref.watch(groupMuteProvider);
  var total = 0;
  for (final t in ref.watch(archivedChatsProvider).items) {
    if (!(t.isGroup && muted.contains(t.id))) total += unread[t] ?? 0;
  }
  return total;
});

/// 列表一行要显示的内容。记录按值比较，别的会话更新时这一行不重建。
typedef ChatRowData = ({
  String name,
  String? avatarUrl,
  String avatarSeed,
  DateTime? time,
  /// 群里最后一条是谁发的，单独占一行。
  String? sender,
  String preview,
  int unread,

  /// 手动标记为未读。
  bool markedUnread,
  bool pinned,
  bool muted,
  bool isPrivate,
  bool keyNeedsTrust,
  bool keyConflict,
});

/// 会话已经不在列表里时为 null。
final chatRowProvider = Provider.autoDispose
    .family<ChatRowData?, DetailTarget>((ref, target) {
  final id = target.id;
  final marked = ref
      .watch(chatFlagsProvider.select((f) => f.unreadMarks.contains(target)));
  if (!target.isGroup) {
    final c = ref.watch(loadedConversationsProvider.select((m) => m?[id]));
    if (c == null) return null;
    return (
      name: c.contactDisplayName,
      avatarUrl: _url(c.contactAvatar),
      avatarSeed: contactAvatarSeed(c.contactUserId, c.contactUsername),
      time: JsonUtils.dateFromSeconds(c.lastActiveAt),
      sender: null,
      preview: c.lastMessage,
      unread: c.unreadCount,
      markedUnread: marked,
      pinned: ref.watch(chatFlagsProvider
          .select((f) => f.pinnedConversations.contains(c.id))),
      muted: false,
      isPrivate: false,
      keyNeedsTrust: false,
      keyConflict: false,
    );
  }
  final g = ref.watch(loadedGroupsProvider.select((m) => m?[id]));
  if (g == null) return null;
  final (known, last) = ref
      .watch(groupPreviewProvider.select((m) => (m.containsKey(id), m[id])));
  final language = ref.watch(appLanguageProvider);
  return (
    name: g.groupName,
    avatarUrl: _url(g.avatar),
    avatarSeed: 'group-${g.id}-${g.groupName}',
    time: last?.sentAt,
    // 还没读出来时留空；没有消息时是人数和我的角色
    sender: last?.senderName(language),
    preview: last?.body(language) ?? (known ? _memberLine(g, language) : ''),
    unread: ref.watch(groupUnreadCountsProvider.select((m) => m[id] ?? 0)),
    markedUnread: marked,
    pinned: ref.watch(groupPinProvider.select((s) => s.contains(id))),
    muted: ref.watch(groupMuteProvider.select((s) => s.contains(id))),
    isPrivate: g.isPrivate,
    keyNeedsTrust:
        ref.watch(groupKeyNeedsTrustProvider.select((s) => s.contains(id))),
    keyConflict:
        ref.watch(groupKeyConflictProvider.select((s) => s.contains(id))),
  );
});

String? _url(String? avatar) => avatar == null || avatar.trim().isEmpty
    ? null
    : AppConfig.resolveFileUrl(avatar.trim());

String _memberLine(Group group, AppLanguage language) {
  final count = AppText(language)
      .t('groups_people_count')
      .replaceAll('{count}', '${group.memberCount}');
  final role = group.myRole;
  return role == null ? count : '$count • ${role.displayName}';
}

/// 聊天页返回键上的未读数：除 [DetailTarget] 这个会话以外的合计，免打扰的群不计，
/// 与底栏角标一致。
final otherUnreadProvider =
    Provider.autoDispose.family<int, DetailTarget>((ref, current) {
  final muted = ref.watch(groupMuteProvider);
  var total = 0;
  ref.watch(_unreadProvider).forEach((t, count) {
    if (t != current && !(t.isGroup && muted.contains(t.id))) total += count;
  });
  return total;
});
