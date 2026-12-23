import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/exceptions.dart';
import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../models/conversation_model.dart';
import '../../../models/group_model.dart';
import '../../../models/message_model.dart';
import '../../../providers/auth_provider.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../services/chat_drafts.dart';
import '../../../services/message_cache_service.dart';
import '../../../services/message_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/truncate_preview.dart';
import '../camera/photo_flow.dart';
import '../friends/new_chat_screen.dart';
import '../groups/create_group_screen.dart';
import 'archived_conversations_screen.dart';
import 'chat_list_row.dart';
import 'chat_search_delegate.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/photo_sending.dart';
import '../../widgets/swipe_action_row.dart';
import '../../widgets/unread_badge.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';

/// 聊天列表：私聊和群聊混排，见 chat_list_provider.dart。
class ConversationsTab extends ConsumerStatefulWidget {
  const ConversationsTab({super.key});

  @override
  ConsumerState<ConversationsTab> createState() => _ConversationsTabState();
}

class _ConversationsTabState extends ConsumerState<ConversationsTab> {
  // 同一时刻只允许一行处于左滑展开状态。
  final ValueNotifier<Object?> _openSwipeRowId = ValueNotifier<Object?>(null);

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void initState() {
    super.initState();
    DesktopCommands.search.addListener(_openSearch);
    Future.microtask(
        () => ref.read(conversationsProvider.notifier).loadConversations());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(resumePhotoFlow(context, ref));
    });
  }

  @override
  void dispose() {
    DesktopCommands.search.removeListener(_openSearch);
    _openSwipeRowId.dispose();
    _scroll.dispose();
    _headerState.dispose();
    super.dispose();
  }

  Conversation? _conversation(DetailTarget target) =>
      ref.read(loadedConversationsProvider)?[target.id];

  Future<void> _refresh() => Future.wait([
        ref.read(conversationsProvider.notifier).refresh(),
        ref.read(groupListProvider.notifier).refresh(),
      ]);

  void _newChat() => showNewChat(context);

  /// 长按和桌面右键共用。[anchor] 是右键位置。
  void _showMenu(DetailTarget target, {Offset? anchor}) {
    final row = ref.read(chatRowProvider(target));
    if (row == null) return;
    final text = _text;
    showAdaptiveSheet(
      context: context,
      anchor: anchor,
      builder: (sheetCtx) {
        Widget item(IconData icon, String label, VoidCallback onTap,
                {Color? color}) =>
            ListTile(
              leading: Icon(icon, color: color),
              title: Text(text.t(label),
                  style: color == null ? null : TextStyle(color: color)),
              onTap: () {
                Navigator.pop(sheetCtx);
                onTap();
              },
            );
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (row.unread > 0)
                item(Icons.mark_email_read_outlined, 'conv_mark_read',
                    () => _markRead(target)),
              item(
                  row.pinned ? Icons.push_pin_outlined : Icons.push_pin,
                  row.pinned ? 'conv_unpin' : 'conv_pin',
                  () => _togglePin(target)),
              if (target.isGroup)
                item(
                    row.muted ? Icons.volume_up : Icons.volume_off,
                    row.muted ? 'group_unmute' : 'group_mute',
                    () => ref.read(groupMuteProvider.notifier).toggle(target.id)),
              item(Icons.archive_outlined, 'conv_archive',
                  () => _archive(target)),
              if (!target.isGroup)
                item(Icons.delete_outline, 'conv_delete_chat',
                    () => _confirmDelete(target),
                    color: Colors.red)
              else ...[
                item(Icons.delete_outline, 'group_clear_history',
                    () => _confirmClearGroupHistory(target.id),
                    color: Colors.red),
                if (!_isOwner(target.id))
                  item(Icons.exit_to_app, 'group_leave',
                      () => _confirmLeaveGroup(target.id),
                      color: Colors.red),
              ],
            ],
          ),
        );
      },
    );
  }

  /// 群主不能退群，只能解散。
  bool _isOwner(int groupId) =>
      ref.read(loadedGroupsProvider)?[groupId]?.ownerId ==
      ref.read(userIdProvider);

  Future<void> _togglePin(DetailTarget target) async {
    if (target.isGroup) {
      return ref.read(groupPinProvider.notifier).toggle(target.id);
    }
    final conversation = _conversation(target);
    if (conversation == null) return;
    try {
      await ref.read(chatFlagsProvider.notifier).togglePinned(conversation.id);
    } catch (e) {
      debugPrint('保存置顶状态失败: $e');
      if (mounted) _showToast(_text.t('operation_failed'));
    }
  }

  /// 统一走「先收掉当前那条再显示」，避免多条排队把旧提示卡在屏幕上。
  /// 不挂 SnackBarAction：带 action 的 SnackBar 到期不会自动消失。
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

  /// 标记为已读：本地清零 + 通知后端。
  void _markRead(DetailTarget target) {
    _openSwipeRowId.value = null;
    final bool done;
    if (target.isGroup) {
      done = ref.read(groupListProvider) is AsyncData;
      if (done) _markGroupRead(target.id);
    } else {
      done = ref.read(conversationsProvider.notifier).clearUnread(target.id);
    }
    _showToast(_text.t(done ? 'conv_marked_read' : 'operation_failed'));
  }

  /// 服务端未读也清掉，否则下次刷新列表未读又回来
  /// （只读时不上报，免得清掉另一台设备的未读）。
  void _markGroupRead(int groupId) {
    ref.read(groupUnreadProvider.notifier).clear(groupId);
    ref.read(groupListProvider.notifier).clearUnreadCount(groupId);
    if (SignalProtocolService().identityReadOnly) return;
    ref
        .read(groupServiceProvider)
        .markAllGroupMessagesRead(groupId)
        .catchError((Object e) => debugPrint('标记群消息已读失败: $e'));
  }

  /// 归档的同时取消置顶。取消归档在归档页里。
  Future<void> _archive(DetailTarget target) async {
    _openSwipeRowId.value = null;
    final flags = ref.read(chatFlagsProvider.notifier);
    try {
      if (target.isGroup) {
        await flags.setGroupArchived(target.id, true);
        if (mounted && ref.read(groupPinProvider).contains(target.id)) {
          await ref.read(groupPinProvider.notifier).toggle(target.id);
        }
      } else {
        final conversation = _conversation(target);
        if (conversation == null) return;
        await flags.setConversationArchived(conversation.id, true);
      }
    } catch (e) {
      debugPrint('保存归档状态失败: $e');
      if (mounted) _showToast(_text.t('operation_failed'));
      return;
    }
    if (mounted) _showToast(_text.t('conv_archived_toast'));
  }

  void _openArchived() {
    _openSwipeRowId.value = null;
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const ArchivedConversationsScreen()),
    );
  }

  /// 删除对话确认框，参照 Telegram：默认只删自己这边；勾上「为我和 xx 删除」则双方的全部消息都删掉。
  void _confirmDelete(DetailTarget target) {
    final conversation = _conversation(target);
    if (conversation == null) return;
    final text = _text;
    final name = conversation.contactDisplayName;
    var alsoForOther = false;
    showDialog(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          title: Text(text.t('conv_delete_chat')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(text.t('conv_delete_chat_confirm')),
              const SizedBox(height: 8),
              CheckboxListTile(
                value: alsoForOther,
                onChanged: (v) => setDialogState(() => alsoForOther = v ?? false),
                title: Text(text.t('conv_delete_also_for').replaceAll('{name}', name)),
                // 不勾选只为我删除：对方的聊天记录不受影响
                subtitle: alsoForOther ? null : Text(text.t('conv_delete_local_hint')),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                dense: true,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: Text(text.t('cancel')),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(dialogCtx);
                _deleteConversation(conversation, text, forBoth: alsoForOther);
              },
              child: Text(text.t('conv_delete'),
                  style: const TextStyle(color: Colors.red)),
            ),
          ],
        ),
      ),
    );
  }

  /// 删除对话，两种都由服务端完成，参照 Telegram：
  /// - [forBoth] 为 true：服务端删掉双方的全部消息并实时通知对方；
  /// - 否则只为我删除：服务端记下我的水位，以后不再给我返回水位及之前的消息，对方不受影响，
  ///   对方再发消息时会话带着新消息回来，旧历史不再出现。
  /// 两种情况服务端都不再返回这个会话，刷新后这一行自然消失。
  Future<void> _deleteConversation(Conversation conversation, AppText text,
      {required bool forBoth}) async {
    _openSwipeRowId.value = null;
    final notifier = ref.read(conversationsProvider.notifier);
    final sync = ref.read(syncCoordinatorProvider);
    try {
      if (forBoth) {
        await notifier.deleteConversationForBoth(conversation.id);
      } else {
        await notifier.clearConversationForMe(conversation.id);
      }
    } catch (e) {
      debugPrint('删除对话失败（forBoth=$forBoth）: $e');
      if (mounted) _showToast(text.t('msg_delete_failed'));
      return;
    }
    // 桌面右栏可能正开着这个会话
    final target = DetailTarget.chat(conversation.contactUserId);
    if (DesktopNav.current.value == target) DesktopNav.closeDetail();
    ChatDrafts.of(SignalProtocolService().currentUserId,
            isGroup: false, id: conversation.contactUserId)
        .edit('');
    // 服务端已经删掉；下面的本机清理失败只记日志，不能再报「删除失败」
    if (mounted) {
      _showToast(text.t(
          forBoth ? 'conv_deleted_both_toast' : 'conv_deleted_local_toast'));
    }
    try {
      // 服务器删完还要清本地缓存：聊天页是先读缓存再增量同步，
      // 不清的话进去照样能看到刚删掉的消息，用户会以为「删不掉」。
      try {
        await MessageCacheService().clearChatMessages(conversation.id);
      } finally {
        // 正在进行的同步可能还带着删除前的消息，按事件再删一次
        sync.requestEvents();
      }
      if (!mounted) return;
      ref.invalidate(
          messagesProvider(ChatKey(conversation.id, conversation.contactUserId)));
      await ref
          .read(chatFlagsProvider.notifier)
          .forgetConversation(conversation.id);
      if (!mounted) return;
      await ref.read(conversationsProvider.notifier).refresh();
    } catch (e) {
      debugPrint('删除对话后清理本机状态失败: $e');
    }
  }

  Future<void> _openSearch() async {
    final result = await showSearch<ChatSearchHit?>(
      context: context,
      delegate: ChatSearchDelegate(onSearch: _search, text: _text),
    );
    if (result == null || !mounted) return;
    openListedChat(context, ref, result.target);
  }

  /// 好友和群按名字找，私聊再按消息内容找，都含已归档的。名字命中的排在前面。
  Future<List<ChatSearchHit>> _search(String keyword) async {
    final conversations =
        ref.read(loadedConversationsProvider)?.values.toList() ?? const [];
    final groups = ref.read(loadedGroupsProvider)?.values ?? const <Group>[];
    final messageService = ref.read(messageServiceProvider);
    final found = await Future.wait([
      for (final c in conversations)
        _searchSingleConversation(
          messageService: messageService,
          conversation: c,
          keyword: keyword,
        ),
    ]);
    final messages = found.expand((hits) => hits).toList()
      ..sort((a, b) => b.$2.compareTo(a.$2));
    return [
      for (final c in conversations)
        if (c.contactDisplayName.toLowerCase().contains(keyword))
          ChatSearchHit(DetailTarget.chat(c.contactUserId)),
      for (final g in groups)
        if (g.groupName.toLowerCase().contains(keyword))
          ChatSearchHit(DetailTarget.group(g.id)),
      for (final (hit, _) in messages) hit,
    ];
  }

  /// 命中的消息和它的时间。
  Future<List<(ChatSearchHit, int)>> _searchSingleConversation({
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

      final hits = <(ChatSearchHit, int)>[];
      for (final message in messages) {
        final content = _getSearchableContent(message);
        if (content.isEmpty) continue;

        final lowered = content.toLowerCase();
        if (!lowered.contains(keyword)) continue;

        hits.add((
          ChatSearchHit(
            DetailTarget.chat(conversation.contactUserId),
            snippet: _buildSnippet(content, lowered, keyword),
          ),
          message.sentAt,
        ));
      }
      return hits;
    } catch (_) {
      return const [];
    }
  }

  String _getSearchableContent(Message message) {
    // 搜索结果里放不下「未经确认」的标注，所以不搜也不显示内容
    if (message.unconfirmedKey) return '';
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
    // 按码元截取可能切开 emoji，半个 emoji 会让 Text 渲染报错
    var snippet = removeLoneSurrogates(content.substring(start, end))
        .replaceAll('\n', ' ');
    if (start > 0) snippet = '...$snippet';
    if (end < content.length) snippet = '$snippet...';
    return snippet;
  }

  /// 删除 = 清空本机这个群的聊天记录（只清自己这边，不退群），同时清掉未读
  Future<void> _confirmClearGroupHistory(int groupId) async {
    final text = _text;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dlgContext) => AlertDialog(
        title: Text(text.t('group_clear_history')),
        content: Text(text.t('group_clear_history_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgContext, false),
            child: Text(text.t('cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(dlgContext, true),
            child: Text(text.t('group_clear_history_action')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    // 群消息 provider 是 autoDispose：清除要等服务端返回（最多 8 秒），期间保持监听免得中途被释放
    final sub = ref.listenManual(groupMessagesProvider(groupId), (_, __) {});
    final closeLoading =
        showLoadingDialog(context, message: text.t('group_clear_history'));
    try {
      await ref.read(groupMessagesProvider(groupId).notifier).clearHistory();
      if (mounted) _markGroupRead(groupId);
      closeLoading();
      if (!mounted) return;
      showSnackBar(context, text.t('group_history_cleared'));
    } catch (e) {
      debugPrint('清除群聊历史失败: $e');
      closeLoading();
      if (!mounted) return;
      showSnackBar(context, text.t('operation_failed'));
    } finally {
      sub.close();
    }
  }

  /// 退出群组（与群聊页里的「退出群组」同一流程）
  Future<void> _confirmLeaveGroup(int groupId) async {
    final text = _text;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dlgContext) => AlertDialog(
        title: Text(text.t('group_leave')),
        content: Text(text.t('group_leave_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgContext, false),
            child: Text(text.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dlgContext, true),
            child: Text(text.t('group_leave')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final closeLoading =
        showLoadingDialog(context, message: text.t('group_leaving'));
    try {
      await ref.read(groupListProvider.notifier).leaveGroup(groupId);
      // 桌面右栏可能正开着这个群
      if (DesktopNav.current.value == DetailTarget.group(groupId)) {
        DesktopNav.closeDetail();
      }
      closeLoading();
      if (!mounted) return;
      showSnackBar(context, text.t('group_left_success'));
    } catch (e) {
      closeLoading();
      if (!mounted) return;
      showErrorDialog(context, text.t('group_leave_failed'), e.toString());
    }
  }

  // ===== 列表 =====

  /// 左滑的按钮。私聊：删除、归档；群聊：静音、删除（只清自己的记录，不退群）、退出。
  /// 群的归档在长按和右键菜单里，四个按钮在电脑的左栏里放不下。
  List<SwipeAction> _swipeActions(
      DetailTarget target, AppText text, WidgetRef ref) {
    const red = Color(0xFFE53935), grey = Color(0xFF6E6E73);
    final id = target.id;
    if (!target.isGroup) {
      return [
        SwipeAction(
          icon: Icons.delete_outline,
          label: text.t('conv_delete'),
          background: red,
          onTap: () => _confirmDelete(target),
        ),
        SwipeAction(
          icon: Icons.archive_outlined,
          label: text.t('conv_archive'),
          background: grey,
          onTap: () => _archive(target),
        ),
      ];
    }
    final muted = ref.watch(groupMuteProvider.select((s) => s.contains(id)));
    final ownerId =
        ref.watch(loadedGroupsProvider.select((m) => m?[id]?.ownerId));
    return [
      SwipeAction(
        icon: muted ? Icons.volume_up : Icons.volume_off,
        label: text.t(muted ? 'group_unmute' : 'group_mute'),
        background: const Color(0xFFF09A37),
        onTap: () => ref.read(groupMuteProvider.notifier).toggle(id),
      ),
      SwipeAction(
        icon: Icons.delete_outline,
        label: text.t('conv_delete'),
        background: red,
        onTap: () => _confirmClearGroupHistory(id),
      ),
      if (ownerId != ref.watch(userIdProvider))
        SwipeAction(
          icon: Icons.exit_to_app,
          label: text.t('group_leave'),
          background: grey,
          onTap: () => _confirmLeaveGroup(id),
        ),
    ];
  }

  Widget _row(DetailTarget target, AppText text, {required bool pinnedEnd}) =>
      Consumer(
        // 列表会重排，没有 key 的话展开的按钮会留在原来的位置上，对着另一个会话操作
        key: ValueKey(target),
        builder: (context, ref, _) => SwipeActionRow(
          rowId: target,
          openRowId: _openSwipeRowId,
          actions: _swipeActions(target, text, ref),
          child: desktopRow(
            target: target,
            onMenu: (anchor) => _showMenu(target, anchor: anchor),
            child: ChatListRow(
              target: target,
              fullDivider: pinnedEnd,
              onTap: () => openListedChat(context, ref, target),
              onLongPress: () => _showMenu(target),
            ),
          ),
        ),
      );

  /// 「已归档」入口，有归档会话时挂在列表顶部，样式同会话行，第二行是归档了哪些会话。
  /// 未读数一并显示，否则归档会话的未读只反映在底栏徽章上、用户点不进去。
  Widget _archivedEntryRow(AppText text, {required bool pinned}) => Consumer(
        builder: (context, ref, _) {
          final colors = TgColors.of(context);
          if (DesktopLayout.enabled) return _archivedStrip(text, ref);
          final names = [
            for (final t in ref.watch(archivedChatsProvider).items.take(8))
              ref.watch(chatRowProvider(t).select((r) => r?.name ?? ''))
          ].where((name) => name.isNotEmpty);
          return ChatRowFrame(
            pinned: pinned,
            fullDivider: true,
            onTap: _openArchived,
            avatar: Container(
              width: Tg.chatAvatarSize,
              height: Tg.chatAvatarSize,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color.lerp(colors.mark, Colors.white, 0.45)!,
                    colors.mark
                  ],
                ),
              ),
              child: Icon(Icons.archive_rounded,
                  size: Tg.chatAvatarSize * 0.5, color: Colors.white),
            ),
            name: text.t('conv_archived_title'),
            preview: Text(names.join(', '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: ChatRowFrame.previewStyle(context)),
            corner: UnreadBadge(
                count: ref.watch(archivedUnreadProvider), muted: true),
          );
        },
      );

  /// 电脑上的归档条：居中的图标和文字，外面一圈细框。
  Widget _archivedStrip(AppText text, WidgetRef ref) {
    final colors = TgColors.of(context);
    final radius = BorderRadius.circular(10);
    return Container(
      height: TgMac.archive,
      padding: const EdgeInsets.fromLTRB(
          TgMac.archiveInset, TgMac.archiveInset, TgMac.archiveInset, 0),
      child: Material(
        type: MaterialType.transparency,
        shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: colors.glassBorder)),
        child: InkWell(
          borderRadius: radius,
          onTap: _openArchived,
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(Icons.archive_outlined, size: 18, color: colors.secondary),
            const SizedBox(width: 6),
            Flexible(
              child: Text(text.t('conv_archived_title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: MediaQuery.textScalerOf(context)
                      .clamp(maxScaleFactor: 1.3),
                  style: TextStyle(
                      fontSize: TgMac.personName, color: colors.secondary)),
            ),
            Icon(Icons.chevron_right_rounded,
                size: 16, color: colors.secondary),
            UnreadBadge(
                count: ref.watch(archivedUnreadProvider), muted: true, gap: 4),
          ]),
        ),
      ),
    );
  }

  void _createGroup() =>
      showTgSheet<void>(context, (_) => const CreateGroupScreen());

  Widget _filterBar(AppText text) => Consumer(
        builder: (context, ref, _) {
          final unread =
              ref.watch(filterUnreadProvider(ChatFilter.unread));
          return TgSegments(
            labels: [
              text.t('sonar_filter_all'),
              '${text.t('sonar_filter_unread')}${unread > 0 ? ' $unread' : ''}',
              text.t('sonar_filter_groups'),
            ],
            selected: ref.watch(chatFilterProvider).index,
            onSelected: (i) => ref.read(chatFilterProvider.notifier).state =
                ChatFilter.values[i],
          );
        },
      );

  /// 顶栏和筛选条，底色与下面的第一行一致：露着置顶区时是浅灰。
  Widget _header(AppText text, {required bool pinned, required bool blur}) {
    final desktop = DesktopLayout.enabled;
    final color = pinned
        ? TgColors.of(context).pinned
        : Theme.of(context).scaffoldBackgroundColor;
    return ClipRect(
      child: BackdropFilter(
        enabled: blur,
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          decoration: BoxDecoration(
            color: color.withValues(alpha: blur ? 0.85 : 1),
          ),
          foregroundDecoration: BoxDecoration(
            border: blur
                ? Border(
                    bottom: BorderSide(
                        color: TgColors.of(context).glassBorder,
                        width: Tg.hairline))
                : null,
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        TgHeader(
          title: text.t('tab_chats'),
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            if (DesktopCaps.camera) ...[
              TgButton(
                icon: Icons.photo_camera_outlined,
                tooltip: text.t('take_photo'),
                onPressed: () => startPhotoFlow(context, ref),
              ),
              const SizedBox(width: Tg.headerButtonGap),
            ],
            TgButton(
              icon: Icons.edit_square,
              iconSize: 22,
              filled: true,
              tooltip: text.t('new_chat'),
              onPressed: _newChat,
            ),
          ]),
        ),
        if (desktop)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                TgMac.side, 0, TgMac.side, TgMac.headerPadding),
            child: _searchField(text),
          ),
        if (!desktop || !DesktopNav.hasRail(context)) Padding(
          padding:
              EdgeInsets.fromLTRB(
                  Tg.listSide, 0, Tg.listSide, Tg.segmentBottom),
          child: _filterBar(text),
        ),
          ]),
        ),
      ),
    );
  }

  Widget _searchField(AppText text) =>
      SonarSearchField(
          hintText: DesktopLayout.enabled
              ? '${text.t('search')} (⌘K)'
              : text.t('search'),
          onTap: _openSearch);

  /// 私聊或群聊没有加载出来：另一边照常显示，点这里只重试失败的。
  Widget _failureStrip(AppText text,
      {required bool conversations, required bool groups}) {
    final cs = Theme.of(context).colorScheme;
    final key = conversations && groups
        ? 'chats_all_failed'
        : conversations
            ? 'chats_private_failed'
            : 'chats_groups_failed';
    return Material(
      color: cs.errorContainer,
      child: InkWell(
        onTap: () {
          if (conversations) ref.read(conversationsProvider.notifier).refresh();
          if (groups) ref.read(groupListProvider.notifier).refresh();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(children: [
            Icon(Icons.error_outline, size: 18, color: cs.onErrorContainer),
            const SizedBox(width: 10),
            Expanded(
              child: Text(text.t(key),
                  style: TextStyle(fontSize: 13, color: cs.onErrorContainer)),
            ),
            Icon(Icons.refresh, size: 18, color: cs.onErrorContainer),
          ]),
        ),
      ),
    );
  }

  Widget _errorView(AppText text, Object error) => Padding(
        padding: EdgeInsets.fromLTRB(24, 0, 24, Tg.listBottom),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.error_outline,
                size: 48, color: Theme.of(context).colorScheme.error),
            const SizedBox(height: 16),
            Text('${text.t('load_failed')}: ${errorText(error)}',
                textAlign: TextAlign.center),
            const SizedBox(height: 16),
            ElevatedButton(onPressed: _refresh, child: Text(text.t('retry'))),
          ],
        ),
      );

  Widget _emptyView(AppText text, ChatFilter filter) => switch (filter) {
        ChatFilter.all => EmptyState(
            icon: Icons.chat_bubble_rounded,
            title: text.t('empty_conversations'),
            subtitle: text.t('chats_empty_hint'),
            actionLabel: text.t('new_chat'),
            onAction: _newChat,
            topOffset: 96,
          ),
        ChatFilter.unread => EmptyState(
            icon: Icons.mark_chat_read_rounded,
            title: text.t('chats_no_unread'),
            topOffset: 96,
          ),
        ChatFilter.groups => EmptyState(
            icon: Icons.groups_rounded,
            title: text.t('groups_empty'),
            subtitle: text.t('groups_empty_hint'),
            actionLabel: text.t('groups_create'),
            onAction: _createGroup,
            topOffset: 96,
          ),
      };

  /// 搜索框占的高度。手机上它是列表的第一项，一开始收在顶栏后面，往下拉就露出来。
  static const double _searchTop = Tg.headerBottom - Tg.segmentBottom;
  static const double _searchExtent =
      _searchTop + Tg.field + Tg.searchBottom;
  final _scroll = ScrollController();
  bool _searchHidden = false;

  /// 列表第一次出来时把搜索框收到顶栏后面。会话太少、不够滚动时就露着。
  void _hideSearchOnce() {
    if (_searchHidden || DesktopLayout.enabled) return;
    _searchHidden = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final position = _scroll.position;
      if (position.pixels == 0 && position.maxScrollExtent >= _searchExtent) {
        _scroll.jumpTo(_searchExtent);
      }
    });
  }

  /// 顶栏的样子：（置顶区还露着, 下面有内容滚过去了）。
  final _headerState = ValueNotifier((true, false));

  void _onScroll(double pixels, double pinnedEnd) => _headerState.value = (
        (pixels < pinnedEnd),
        (pixels > (DesktopLayout.enabled ? 0 : _searchExtent) + 1),
      );

  /// 搜索框露出一半时松手：收回去或者完全露出来。
  void _snapSearch(ScrollMetrics m) {
    if (DesktopLayout.enabled || m.maxScrollExtent < _searchExtent) return;
    if (m.pixels <= 0 || m.pixels >= _searchExtent) return;
    final to = m.pixels < _searchExtent / 2 ? 0.0 : _searchExtent;
    Future.microtask(() {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.animateTo(to,
          duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
    });
  }

  /// 私聊和群聊各自加载，一边失败或还没好时先显示另一边。
  Widget _content(AppText text) {
    final conversationsError = ref.watch(
        conversationsProvider.select((s) => s.hasError ? s.error : null));
    final groupsError =
        ref.watch(groupListProvider.select((s) => s.hasError ? s.error : null));
    final conversationsLoaded =
        ref.watch(loadedConversationsProvider.select((m) => m != null));
    final groupsLoaded =
        ref.watch(loadedGroupsProvider.select((m) => m != null));
    final filter = ref.watch(chatFilterProvider);
    final targets = ref.watch(visibleChatsProvider(filter)).items;
    final hasArchived =
        ref.watch(archivedChatsProvider.select((t) => t.items.isNotEmpty));
    if (DesktopLayout.enabled) {
      DesktopNav.visibleOrder[DesktopTab.chats] = targets;
    }

    final error = conversationsError ?? groupsError;
    final waiting = (!conversationsLoaded && conversationsError == null) ||
        (!groupsLoaded && groupsError == null);
    final nothingLoaded = !conversationsLoaded && !groupsLoaded;
    // 没有会话时显示的内容
    final Widget? placeholder;
    if (targets.isNotEmpty) {
      placeholder = null;
      if (!waiting) _hideSearchOnce();
    } else if (waiting) {
      placeholder = const Center(child: CircularProgressIndicator());
    } else if (error != null && !(conversationsLoaded && groupsLoaded)) {
      // 有一边没加载出来，不能说「暂无会话」
      placeholder = _errorView(text, error);
    } else {
      placeholder = _emptyView(text, filter);
    }

    final pinnedCount = ref.watch(pinnedCountProvider(filter));
    final pinned = pinnedCount > 0 && !DesktopLayout.enabled;
    final rowHeight = ChatListRow.height(context);
    final archivedRows = hasArchived ? 1 : 0;
    // 滚过置顶区之后顶栏换回白底
    final pinnedEnd = (DesktopLayout.enabled ? 0 : _searchExtent) +
        (pinnedCount + archivedRows) * rowHeight;

    // 换了筛选、置顶变了，位置没动也要重新算
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _onScroll(_scroll.position.pixels, pinnedEnd);
      }
    });
    final headerHeight = _headerHeight(context);
    return Stack(children: [
      Positioned.fill(
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.depth != 0) return false;
            if (n is ScrollUpdateNotification) {
              _onScroll(n.metrics.pixels, pinnedEnd);
            } else if (n is ScrollEndNotification) {
              _snapSearch(n.metrics);
            }
            return false;
          },
          child: RefreshIndicator(
            edgeOffset: headerHeight,
            onRefresh: _refresh,
            child: CustomScrollView(
              controller: _scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverToBoxAdapter(child: SizedBox(height: headerHeight)),
                if (!DesktopLayout.enabled)
                  SliverToBoxAdapter(
                    child: Container(
                      height: _searchExtent,
                      color: pinned ? TgColors.of(context).pinned : null,
                      padding: const EdgeInsets.fromLTRB(
                          Tg.side, _searchTop, Tg.side, Tg.searchBottom),
                      child: _searchField(text),
                    ),
                  ),
                const SliverToBoxAdapter(child: PhotoSendingStrip()),
                if (error != null && !nothingLoaded)
                  SliverToBoxAdapter(
                    child: _failureStrip(text,
                        conversations: conversationsError != null,
                        groups: groupsError != null),
                  ),
                if (hasArchived)
                  SliverToBoxAdapter(
                      child: _archivedEntryRow(text, pinned: pinned)),
                if (placeholder != null)
                  SliverFillRemaining(hasScrollBody: false, child: placeholder)
                else
                  SliverList.builder(
                    itemCount: targets.length,
                    itemBuilder: (_, i) => _row(targets[i], text,
                        pinnedEnd: pinned && i == pinnedCount - 1),
                  ),
                if (placeholder == null)
                  SliverToBoxAdapter(
                      child: SizedBox(height: Tg.listBottom)),
              ],
            ),
          ),
        ),
      ),
      Positioned(
        left: 0,
        right: 0,
        top: 0,
        height: headerHeight,
        child: ValueListenableBuilder(
          valueListenable: _headerState,
          builder: (_, state, __) =>
              _header(text, pinned: pinned && state.$1, blur: state.$2),
        ),
      ),
      if (waiting && targets.isNotEmpty)
        Positioned(
          left: 0,
          right: 0,
          top: headerHeight,
          child: const LinearProgressIndicator(minHeight: 2),
        ),
    ]);
  }

  static double _headerHeight(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top + Tg.headerTop;
    final segments = Tg.segmentSize + Tg.segmentBottom;
    return DesktopLayout.enabled
        ? top +
            TgMac.header +
            Tg.headerBottom +
            TgMac.search +
            TgMac.headerPadding +
            (DesktopNav.hasRail(context) ? 0 : segments)
        : top + Tg.buttonSize + Tg.headerBottom + segments;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: AppSkin.background(
          child: _content(AppText(ref.watch(appLanguageProvider))),
        ),
      );
}
