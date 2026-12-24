// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/conversation_model.dart';
import '../../../models/friend_model.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/call_history_provider.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/json_utils.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../i18n/list_time.dart';
import '../../theme/app_skin.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/list_metrics.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/tg/tg_widgets.dart';
import '../call/start_call.dart';
import '../chat/chat_screen.dart';

/// 通话记录页。能不能打电话看 [DesktopCaps.calls]：不能时点一行打开聊天，不显示「新通话」。
class CallsTab extends ConsumerStatefulWidget {
  const CallsTab({super.key});

  @override
  ConsumerState<CallsTab> createState() => _CallsTabState();
}

/// 显示在一行里的通话：同一天里同一个人连续的同类通话，新的在前。
typedef _CallGroup = List<CallRecord>;

typedef _Contact = ({
  int id,
  String name,
  String seed,
  String? avatar,
  int? conversationId,
});

class _CallsTabState extends ConsumerState<CallsTab> {
  bool _missedOnly = false;

  /// 上次加载出来的好友和会话。刷新途中或断网时接着用，名字不会闪回编号。
  Map<int, Friend>? _friends;
  Map<int, Conversation> _conversations = const {};

  AppText get _text => AppText(ref.read(appLanguageProvider));

  static List<_CallGroup> _group(Iterable<CallRecord> records) {
    final groups = <_CallGroup>[];
    for (final r in records) {
      if (groups.isNotEmpty && _sameKind(groups.last.last, r)) {
        groups.last.add(r);
      } else {
        groups.add([r]);
      }
    }
    return groups;
  }

  static bool _sameKind(CallRecord a, CallRecord b) =>
      a.contactId == b.contactId &&
      a.incoming == b.incoming &&
      a.missed == b.missed &&
      a.media == b.media &&
      DateUtils.isSameDay(JsonUtils.dateFromSeconds(a.sentAt),
          JsonUtils.dateFromSeconds(b.sentAt));

  _Contact _contactOf(int id) {
    final friend = _friends?[id];
    final conversation = _conversations[id];
    final username = friend?.username ?? conversation?.contactUsername ?? '';
    final name = friend?.displayName ?? conversation?.contactDisplayName ?? '';
    return (
      id: id,
      name: name.isNotEmpty
          ? name
          : _text.t('call_user_fallback').replaceAll('{id}', '$id'),
      // 与会话列表同一种取色
      seed: contactAvatarSeed(id, username),
      avatar: friend != null ? friend.avatar : conversation?.contactAvatar,
      conversationId: conversation?.id,
    );
  }

  void _openChat(_Contact contact) => openChatRoute<void>(
        context,
        target: DetailTarget.chat(contact.id),
        builder: (_) => ChatScreen(
          conversationId: contact.conversationId,
          contactId: contact.id,
          contactName: contact.name,
          contactAvatar: contact.avatar,
        ),
      );

  /// 只能打给好友；已经删除或屏蔽的提示原因。
  Future<void> _call(_Contact contact, {required bool video}) async {
    final friends = _friends;
    if (friends == null) {
      showSnackBar(context, _text.t('load_friends_failed'),
          kind: ToastKind.error);
      ref.read(friendListProvider.notifier).syncPresence();
      return;
    }
    final status = friends[contact.id]?.status;
    if (status != FriendStatus.accepted) {
      showSnackBar(
          context,
          _text.t(status == FriendStatus.blocked
              ? 'calls_blocked'
              : 'calls_not_friend'));
      return;
    }
    final sync = ref.read(syncCoordinatorProvider);
    final called = await startCall(
      context,
      _text,
      contactId: contact.id,
      contactName: contact.name,
      contactAvatar: contact.avatar,
      video: video,
    );
    // 把刚发出的通话记录拉回本机
    if (called && mounted) sync.onPrivatePush(contact.id);
  }

  void _showMenu(_Contact contact, {Offset? anchor}) {
    final text = _text;
    showAdaptiveSheet<void>(
      context: context,
      anchor: anchor,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (DesktopCaps.calls)
              ...callMenuTiles(sheet, text,
                  onCall: (video) => _call(contact, video: video)),
            ListTile(
              leading: const Icon(Icons.chat_bubble_outline),
              title: Text(text.t('calls_open_chat')),
              onTap: () {
                Navigator.pop(sheet);
                _openChat(contact);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pickFriend() async {
    final text = _text;
    final picked = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(sheet).height * 0.7,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(text.t('select_friend'),
                          style: Theme.of(sheet).textTheme.titleLarge),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(sheet),
                    ),
                  ],
                ),
              ),
              Expanded(child: Consumer(builder: _friendList)),
            ],
          ),
        ),
      ),
    );
    if (picked != null && mounted) _chooseKind(_contactOf(picked));
  }

  /// 新通话选好人之后，选语音还是视频。
  void _chooseKind(_Contact contact) => showAdaptiveSheet<void>(
        context: context,
        builder: (sheet) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: _avatar(contact, 36),
                title: Text(contact.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              ...callMenuTiles(sheet, _text,
                  onCall: (video) => _call(contact, video: video)),
            ],
          ),
        ),
      );

  Widget _friendList(BuildContext sheet, WidgetRef ref, Widget? _) {
    final text = _text;
    return ref.watch(friendListProvider).when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, __) => _LoadFailed(
            message: text.t('load_friends_failed'),
            retry: text.t('retry'),
            onRetry: () => ref.read(friendListProvider.notifier).loadFriends(),
          ),
          data: (all) {
            final friends = [
              for (final f in all)
                if (f.status == FriendStatus.accepted) f
            ];
            if (friends.isEmpty) {
              return EmptyState(
                  icon: Icons.people_alt_rounded, title: text.t('no_chat_friends'));
            }
            return ListView.builder(
              itemCount: friends.length,
              itemBuilder: (_, i) {
                final contact = _contactOf(friends[i].userId);
                return ListTile(
                  leading: _avatar(contact, 42),
                  title: Text(contact.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text('@${friends[i].username}'),
                  onTap: () => Navigator.pop(sheet, contact.id),
                );
              },
            );
          },
        );
  }

  static Widget _avatar(_Contact contact, double size) => SkinAvatar(
        seed: contact.seed,
        label: contact.name.characters.first.toUpperCase(),
        size: size,
        avatarUrl: contact.avatar,
      );

  Future<void> _refresh() async {
    try {
      await Future.wait([
        ref.read(conversationsProvider.notifier).refreshQuietly(),
        ref.read(friendListProvider.notifier).syncPresence(),
      ]);
    } catch (_) {
      if (mounted) {
        showSnackBar(context, _text.t('load_failed'),
          kind: ToastKind.error);
      }
    }
  }

  static String _duration(int seconds) {
    String two(int n) => n.toString().padLeft(2, '0');
    final h = seconds ~/ 3600, m = seconds ~/ 60 % 60, s = two(seconds % 60);
    return h > 0 ? '$h:${two(m)}:$s' : '$m:$s';
  }

  /// 第二行：「呼入 (3) · 共 5:20」「呼出 · 未接听」「未接来电 (2)」。
  static String _describe(_CallGroup group, AppText text) {
    final first = group.first;
    final kind = text.t(first.missed
        ? 'call_record_missed'
        : first.incoming
            ? 'calls_incoming'
            : 'calls_outgoing');
    final seconds = group.fold(0, (sum, r) => sum + r.seconds);
    if (group.length > 1) {
      final total = seconds == 0
          ? ''
          : ' · ${text.t('calls_total').replaceAll('{time}', _duration(seconds))}';
      return '$kind (${group.length})$total';
    }
    // 未接来电不分对方是等到超时还是提前挂断，只说明自己忙线的
    if (first.missed) {
      return first.outcome == CallOutcome.busy
          ? text.t('call_record_busy_self')
          : kind;
    }
    final detail = switch (first.outcome) {
      CallOutcome.connected => _duration(seconds),
      CallOutcome.declined => text.t('call_record_rejected'),
      CallOutcome.failed => text.t('call_error'),
      CallOutcome.busy => text.t('call_record_busy'),
      CallOutcome.noAnswer when !first.incoming =>
        text.t('call_record_no_answer'),
      CallOutcome.cancelled when !first.incoming =>
        text.t('call_record_cancelled'),
      _ => null,
    };
    return detail == null ? kind : '$kind · $detail';
  }

  Widget _header(AppText text) => TgHeader(
        title: text.t('calls_title'),
        middle: TgSegments(
          compact: true,
          labels: [text.t('sonar_filter_all'), text.t('calls_missed')],
          selected: _missedOnly ? 1 : 0,
          onSelected: (i) => setState(() => _missedOnly = i == 1),
        ),
        trailing: DesktopCaps.calls
            ? TgButton(
                icon: Icons.add_ic_call_outlined,
                iconSize: 23,
                tooltip: text.t('calls_new'),
                onPressed: _pickFriend,
              )
            : null,
      );

  Widget _row(_CallGroup group, AppText text, AppLanguage language) {
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final first = group.first;
    final contact = _contactOf(first.contactId);
    return desktopRow(
      onMenu: (anchor) => _showMenu(contact, anchor: anchor),
      child: InkWell(
        // 按这条记录的类型回拨
        onTap: () => DesktopCaps.calls
            ? _call(contact, video: first.media == CallMedia.video)
            : _openChat(contact),
        // 桌面的长按由 desktopRow 处理
        onLongPress:
            DesktopLayout.enabled ? null : () => _showMenu(contact),
        child: TgDivided(
          show: true,
          indent: Tg.personTextStart,
          child: SizedBox(
          height: DesktopLayout.enabled
              ? Tg.scaled(context, TgMac.callRow)
              : TgPersonRow.height(context),
          child: Row(
            children: [
              SizedBox(width: Tg.personLeft),
              _avatar(contact, Tg.personAvatarSize),
              const SizedBox(width: Tg.avatarGap),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      contact.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: Tg.personName,
                        height: 1.2, letterSpacing: 0,
                        fontWeight: FontWeight.w500,
                        color: first.missed ? cs.error : cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Row(
                      children: [
                        Icon(
                          first.media == CallMedia.video
                              ? Icons.videocam
                              : first.missed
                                  ? Icons.call_missed
                                  : first.incoming
                                      ? Icons.call_received
                                      : Icons.call_made,
                          size: 14,
                          color: first.missed ? cs.error : colors.secondary,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            _describe(group, text),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: Tg.personSubtitle,
                                height: 1.2, letterSpacing: 0,
                                color: colors.secondary),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                formatListTime(
                    JsonUtils.dateFromSeconds(first.sentAt), language),
                style: TextStyle(
                    fontSize: Tg.chatTime,
                    height: 1.2, letterSpacing: 0,
                    color: colors.secondary),
              ),
              IconButton(
                tooltip: text.t('calls_open_chat'),
                onPressed: () => _openChat(contact),
                visualDensity: rowIconDensity,
                icon: Icon(Icons.info_outline,
                    size: rowIconSize, color: cs.primary),
              ),
              SizedBox(width: math.max(0, Tg.listSide - rowIconInset)),
            ],
          ),
          ),
        ),
      ),
    );
  }

  Widget _body(CallHistory history, bool failed, AppText text,
      AppLanguage language) {
    final groups = _group(_missedOnly
        ? history.records.where((r) => r.missed)
        : history.records);
    if (groups.isEmpty) {
      if (!history.ready) {
        return const Center(child: CircularProgressIndicator());
      }
      if (failed && history.records.isEmpty) {
        return _LoadFailed(
          message: text.t('load_failed'),
          retry: text.t('retry'),
          onRetry: _refresh,
        );
      }
      return _missedOnly
          ? EmptyState(
              icon: Icons.call_missed,
              title: text.t('calls_empty_missed'),
              topOffset: 96)
          : EmptyState(
              icon: Icons.call,
              title: text.t('calls_empty'),
              subtitle: text.t('calls_empty_hint'),
              actionLabel: DesktopCaps.calls ? text.t('calls_new') : null,
              onAction: DesktopCaps.calls ? _pickFriend : null,
              topOffset: 96);
    }
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.only(bottom: Tg.listBottom),
        itemCount: groups.length,
        itemBuilder: (_, i) => _row(groups[i], text, language),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final history = ref.watch(callHistoryProvider);
    final conversations = ref.watch(conversationsProvider);
    if (conversations.valueOrNull case final list?) {
      _conversations = {for (final c in list) c.contactUserId: c};
    }
    if (ref.watch(friendListProvider).valueOrNull case final list?) {
      _friends = {for (final f in list) f.userId: f};
    }
    return Scaffold(
      body: AppSkin.background(
        child: Column(
          children: [
            _header(text),
            Expanded(
                child: _body(history, conversations.hasError, text, language)),
          ],
        ),
      ),
    );
  }
}

class _LoadFailed extends StatelessWidget {
  const _LoadFailed(
      {required this.message, required this.retry, required this.onRetry});

  final String message;
  final String retry;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline,
                size: 48, color: Theme.of(context).colorScheme.error),
            const SizedBox(height: 16),
            Text(message),
            const SizedBox(height: 16),
            ElevatedButton(onPressed: onRetry, child: Text(retry)),
          ],
        ),
      );
}
