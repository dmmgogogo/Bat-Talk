import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/conversation_model.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/auth_provider.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../services/chat_drafts.dart';
import '../../../services/message_cache_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/exceptions.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/tg/tg_confirm.dart';
import '../../widgets/tg/tg_widgets.dart';
import 'chat_list_row.dart';
import 'chat_preview_menu.dart';

/// 批量删除时怎么处理：前两个只有私聊，后两个含群聊。
enum _BatchDelete { both, me, leave, keep }

/// 会话行和它的全部操作，聊天列表和归档页共用。
///
/// 手机：长按弹出预览和菜单，同一组操作也给读屏用；电脑：右键或长按弹菜单。
mixin ChatRowActions<W extends ConsumerStatefulWidget> on ConsumerState<W> {
  AppText get _text => AppText(ref.read(appLanguageProvider));

  Conversation? _conversation(DetailTarget target) =>
      ref.read(loadedConversationsProvider)?[target.id];

  /// 归档页里「归档」换成「取消归档」。
  bool get archivedPage => false;

  /// 进入、退出多选编辑，或改变勾选。
  void setSelection(Set<DetailTarget>? selection) => ref
      .read(chatSelectionProvider(archivedPage).notifier)
      .state = selection;

  /// 现读现改：一帧之内连点两行也都算数。
  void _toggleSelected(DetailTarget target) {
    final now = {...?ref.read(chatSelectionProvider(archivedPage))};
    if (!now.remove(target)) now.add(target);
    setSelection(now);
  }

  Widget chatRow(DetailTarget target,
          {bool fullDivider = false, Widget? trailing, bool menu = true}) =>
      Consumer(
        // 列表会重排，没有 key 的话状态会留在原来的位置上，对着另一个会话操作
        key: ValueKey(target),
        builder: (context, ref, _) {
          final selection = DesktopLayout.enabled
              ? null
              : ref.watch(chatSelectionProvider(archivedPage));
          if (selection != null) {
            final checked = selection.contains(target);
            return Semantics(
              checked: checked,
              child: ChatListRow(
                target: target,
                fullDivider: fullDivider,
                checked: checked,
                onTap: () => _toggleSelected(target),
              ),
            );
          }
          final row = ChatListRow(
            target: target,
            fullDivider: fullDivider,
            onTap: () => openListedChat(context, ref, target),
            onLongPress: !menu
                ? null
                : DesktopLayout.enabled
                    ? () => _showDesktopMenu(target)
                    : () => _showPreviewMenu(context, target),
            trailing: trailing,
          );
          if (DesktopLayout.enabled) {
            return desktopRow(
              target: target,
              onMenu: menu
                  ? (anchor) => _showDesktopMenu(target, anchor: anchor)
                  : null,
              child: row,
            );
          }
          // 操作随未读、置顶等状态变
          ref.watch(chatRowProvider(target));
          return Semantics(
            customSemanticsActions: {
              for (final action in chatActions(target))
                CustomSemanticsAction(label: action.label): action.onTap,
            },
            child: row,
          );
        },
      );

  /// 手机上一个会话能做的全部操作，顺序同 Telegram，删除类的在最后。
  List<ChatMenuAction> chatActions(DetailTarget target) {
    final row = ref.read(chatRowProvider(target));
    if (row == null) return const [];
    final t = _text.t;
    final unread = row.unread > 0 || row.markedUnread;
    final flags = ref.read(chatFlagsProvider);
    final archived = target.isGroup
        ? flags.archivedGroups.contains(target.id)
        : flags.archivedConversations.contains(_conversation(target)?.id);
    return [
      unread
          ? ChatMenuAction(Icons.mark_chat_read_outlined, t('conv_mark_read'),
              () => _markRead(target))
          : ChatMenuAction(Icons.mark_chat_unread_outlined,
              t('conv_mark_unread'), () => _setUnreadMark(target, true)),
      // 归档时会取消置顶，归档着的不给再置顶
      if (!archived)
        ChatMenuAction(Icons.push_pin_outlined,
            t(row.pinned ? 'conv_unpin' : 'conv_pin_short'),
            () => _togglePin(target)),
      // 私聊没有免打扰
      if (target.isGroup)
        ChatMenuAction(
            row.muted
                ? Icons.notifications_none_rounded
                : Icons.notifications_off_outlined,
            t(row.muted ? 'group_unmute' : 'group_mute'),
            () => ref.read(groupMuteProvider.notifier).toggle(target.id)),
      archived
          ? ChatMenuAction(Icons.unarchive_outlined, t('conv_unarchive'),
              () => unarchive(target))
          : ChatMenuAction(Icons.archive_outlined, t('conv_archive'),
              () => _archive(target)),
      if (!target.isGroup)
        ChatMenuAction(Icons.delete_outline_rounded, t('conv_delete'),
            () => _confirmDelete(target),
            destructive: true)
      else ...[
        ChatMenuAction(Icons.delete_outline_rounded, t('group_clear_history'),
            () => _confirmClearGroupHistory(target.id),
            destructive: true),
        if (!_isOwner(target.id))
          ChatMenuAction(Icons.logout_rounded, t('group_leave'),
              () => _confirmLeaveGroup(target.id),
              destructive: true),
      ],
    ];
  }

  void _showPreviewMenu(BuildContext rowContext, DetailTarget target) =>
      showChatPreviewMenu(
        rowContext,
        target: target,
        actions: chatActions(target),
        onOpen: () => openListedChat(context, ref, target),
      );

  /// 电脑上的长按和右键菜单。[anchor] 是右键位置。
  void _showDesktopMenu(DetailTarget target, {Offset? anchor}) {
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
    // 还在编辑时抬高，不挡住底部的胶囊
    final raised = !DesktopLayout.enabled &&
        ref.read(chatSelectionProvider(archivedPage)) != null;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: raised ? SnackBarBehavior.floating : null,
          margin: raised
              ? const EdgeInsets.fromLTRB(
                  Tg.side, 0, Tg.side, Tg.navBottom + Tg.button + 12)
              : null,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  void _markRead(DetailTarget target) => _showToast(
      _text.t(_clearUnread(target) ? 'conv_marked_read' : 'operation_failed'));

  /// 标记为已读：本地清零 + 通知后端。列表还没就绪、没有做成时返回 false。
  bool _clearUnread(DetailTarget target) {
    _setUnreadMark(target, false);
    // 只有手动标记、没有真的未读消息时，没有可上报的
    if ((ref.read(chatRowProvider(target))?.unread ?? 0) == 0) return true;
    if (!target.isGroup) {
      return ref.read(conversationsProvider.notifier).clearUnread(target.id);
    }
    if (ref.read(groupListProvider) is! AsyncData) return false;
    _markGroupRead(target.id);
    return true;
  }

  /// 手动未读只存在本机。
  Future<void> _setUnreadMark(DetailTarget target, bool marked) async {
    try {
      await ref.read(chatFlagsProvider.notifier).setUnreadMark(target, marked);
    } catch (e) {
      debugPrint('保存手动未读失败: $e');
      if (mounted) _showToast(_text.t('operation_failed'));
    }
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

  Future<void> _archive(DetailTarget target) async {
    final done = await _setArchived(target, true);
    if (mounted) {
      _showToast(_text.t(done ? 'conv_archived_toast' : 'operation_failed'));
    }
  }

  Future<void> unarchive(DetailTarget target) async {
    final done = await _setArchived(target, false);
    if (mounted) {
      _showToast(_text.t(done ? 'conv_unarchived_toast' : 'operation_failed'));
    }
  }

  /// 归档（同时取消置顶）或取消归档，返回有没有保存成功。
  Future<bool> _setArchived(DetailTarget target, bool archived) async {
    final flags = ref.read(chatFlagsProvider.notifier);
    try {
      if (target.isGroup) {
        await flags.setGroupArchived(target.id, archived);
        if (archived &&
            mounted &&
            ref.read(groupPinProvider).contains(target.id)) {
          await ref.read(groupPinProvider.notifier).toggle(target.id);
        }
      } else {
        final conversation = _conversation(target);
        if (conversation == null) return false;
        await flags.setConversationArchived(conversation.id, archived);
      }
      return true;
    } catch (e) {
      debugPrint('保存归档状态失败: $e');
      return false;
    }
  }

  /// 删除对话确认框，参照 Telegram：默认只删自己这边；勾上「为我和 xx 删除」则双方的全部消息都删掉。
  void _confirmDelete(DetailTarget target) {
    final conversation = _conversation(target);
    if (conversation == null) return;
    final text = _text;
    final name = conversation.contactDisplayName;
    if (!DesktopLayout.enabled) {
      _confirmDeleteOnPhone(conversation, text);
      return;
    }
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

  Future<void> _confirmDeleteOnPhone(
      Conversation conversation, AppText text) async {
    final forBoth = await showTgConfirm<bool>(
      context,
      title: text.t('conv_delete_chat'),
      message: '${text.t('conv_delete_chat_confirm')}\n'
          '${text.t('conv_delete_only_me_hint')}',
      actions: [
        TgConfirmAction(
            text.t('conv_delete_also_for').replaceAll(
                '{name}', conversation.contactDisplayName),
            true,
            destructive: true),
        TgConfirmAction(text.t('conv_delete_only_me'), false,
            destructive: true),
        TgConfirmAction(text.t('cancel'), null),
      ],
    );
    if (forBoth == null || !mounted) return;
    await _deleteConversation(conversation, text, forBoth: forBoth);
  }

  /// 只有「做」和「取消」两个选择的确认。手机用圆角确认框，电脑照旧。
  Future<bool> _confirm(AppText text,
      {required String title,
      required String message,
      required String action,
      ButtonStyle? style}) async {
    if (!DesktopLayout.enabled) {
      return await showTgConfirm<bool>(
            context,
            title: text.t(title),
            message: text.t(message),
            actions: [
              TgConfirmAction(text.t(action), true, destructive: true),
              TgConfirmAction(text.t('cancel'), null),
            ],
          ) ??
          false;
    }
    return await showDialog<bool>(
          context: context,
          builder: (dlgContext) => AlertDialog(
            title: Text(text.t(title)),
            content: Text(text.t(message)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dlgContext, false),
                child: Text(text.t('cancel')),
              ),
              FilledButton(
                style: style,
                onPressed: () => Navigator.pop(dlgContext, true),
                child: Text(text.t(action)),
              ),
            ],
          ),
        ) ??
        false;
  }

  /// 删除对话，两种都由服务端完成，参照 Telegram：
  /// - [forBoth] 为 true：服务端删掉双方的全部消息并实时通知对方；
  /// - 否则只为我删除：服务端记下我的水位，以后不再给我返回水位及之前的消息，对方不受影响，
  ///   对方再发消息时会话带着新消息回来，旧历史不再出现。
  /// 两种情况服务端都不再返回这个会话，刷新后这一行自然消失。
  Future<void> _deleteConversation(Conversation conversation, AppText text,
      {required bool forBoth}) async {
    final cleanUp = _cleanUpAfterDelete(conversation);
    try {
      await _deleteOnServer(conversation, forBoth: forBoth);
    } catch (e) {
      debugPrint('删除对话失败（forBoth=$forBoth）: $e');
      if (mounted) _showToast(text.t('msg_delete_failed'));
      return;
    }
    // 服务端已经删掉；下面的本机清理失败只记日志，不能再报「删除失败」
    if (mounted) {
      _showToast(text.t(
          forBoth ? 'conv_deleted_both_toast' : 'conv_deleted_local_toast'));
    }
    await cleanUp();
    await _refreshChats();
  }

  Future<void> _deleteOnServer(Conversation conversation,
      {required bool forBoth}) {
    final notifier = ref.read(conversationsProvider.notifier);
    return forBoth
        ? notifier.deleteConversationForBoth(conversation.id)
        : notifier.clearConversationForMe(conversation.id);
  }

  /// 删掉之后要刷新的是首页的列表，这一页（归档页）关了也要刷。
  late final ProviderContainer _container =
      ProviderScope.containerOf(context, listen: false);

  Future<void> _refreshChats() async {
    try {
      if (_container.exists(conversationsProvider)) {
        await _container.read(conversationsProvider.notifier).refresh();
      }
    } catch (e) {
      debugPrint('删除对话后刷新列表失败: $e'); // 已经退出登录
    }
  }

  /// 服务端删掉对话之后，清掉本机的缓存、草稿、置顶和标记。失败只记日志。
  ///
  /// 发请求之前先调它，把要用的都取好：请求途中页面可能关了，清理仍要做完。
  Future<void> Function() _cleanUpAfterDelete(Conversation conversation) {
    final container = _container;
    final sync = ref.read(syncCoordinatorProvider);
    final flags = ref.read(chatFlagsProvider.notifier);
    final cache = MessageCacheService();
    final userId = SignalProtocolService().currentUserId;
    final target = DetailTarget.chat(conversation.contactUserId);
    return () async {
      // 桌面右栏可能正开着这个会话
      if (DesktopNav.current.value == target) DesktopNav.closeDetail();
      ChatDrafts.of(userId, isGroup: false, id: target.id).edit('');
      try {
        // 服务器删完还要清本地缓存：聊天页是先读缓存再增量同步，
        // 不清的话进去照样能看到刚删掉的消息，用户会以为「删不掉」。
        try {
          await cache.clearChatMessages(conversation.id);
        } finally {
          // 正在进行的同步可能还带着删除前的消息，按事件再删一次
          sync.requestEvents();
        }
        // 退出登录后列表已经不在，标记也不用管了
        if (!flags.mounted) return;
        container.invalidate(messagesProvider(
            ChatKey(conversation.id, conversation.contactUserId)));
        unawaited(flags.setUnreadMark(target, false).catchError(
            (Object e) => debugPrint('清除手动未读失败: $e')));
        await flags.forgetConversation(conversation.id);
      } catch (e) {
        debugPrint('删除对话后清理本机状态失败: $e');
      }
    };
  }

  /// 删除 = 清空本机这个群的聊天记录（只清自己这边，不退群），同时清掉未读
  Future<void> _confirmClearGroupHistory(int groupId) async {
    final text = _text;
    final confirmed = await _confirm(text,
        title: 'group_clear_history',
        message: 'group_clear_history_confirm',
        action: 'group_clear_history_action',
        style: FilledButton.styleFrom(backgroundColor: Colors.red));
    if (!confirmed || !mounted) return;

    final closeLoading =
        showLoadingDialog(context, message: text.t('group_clear_history'));
    try {
      await _clearGroupHistory(groupId);
      closeLoading();
      if (!mounted) return;
      showSnackBar(context, text.t('group_history_cleared'));
    } catch (e) {
      debugPrint('清除群聊历史失败: $e');
      closeLoading();
      if (!mounted) return;
      showSnackBar(context, text.t('operation_failed'));
    }
  }

  Future<void> _clearGroupHistory(int groupId) async {
    // 群消息 provider 是 autoDispose：清除要等服务端返回（最多 8 秒），期间保持监听免得中途被释放
    final sub = ref.listenManual(groupMessagesProvider(groupId), (_, __) {});
    try {
      await ref.read(groupMessagesProvider(groupId).notifier).clearHistory();
      if (!mounted) return;
      _setUnreadMark(DetailTarget.group(groupId), false);
      _markGroupRead(groupId);
    } finally {
      sub.close();
    }
  }

  /// 退出群组（与群聊页里的「退出群组」同一流程）
  Future<void> _confirmLeaveGroup(int groupId) async {
    final text = _text;
    final confirmed = await _confirm(text,
        title: 'group_leave',
        message: 'group_leave_confirm',
        action: 'group_leave');
    if (!confirmed || !mounted) return;

    final closeLoading =
        showLoadingDialog(context, message: text.t('group_leaving'));
    try {
      await _leaveGroup(groupId);
      closeLoading();
      if (!mounted) return;
      showSnackBar(context, text.t('group_left_success'));
    } catch (e) {
      closeLoading();
      if (!mounted) return;
      showErrorDialog(context, text.t('group_leave_failed'), e.toString());
    }
  }

  Future<void> _leaveGroup(int groupId, {bool refresh = true}) async {
    await ref
        .read(groupListProvider.notifier)
        .leaveGroup(groupId, refresh: refresh);
    if (mounted) _setUnreadMark(DetailTarget.group(groupId), false);
    // 桌面右栏可能正开着这个群
    if (DesktopNav.current.value == DetailTarget.group(groupId)) {
      DesktopNav.closeDetail();
    }
  }

  // ===== 多选编辑（手机） =====

  Widget editButton({required bool editing, required bool enabled}) => TgButton(
        label: _text.t(editing ? 'chats_done' : 'chats_edit'),
        onPressed: editing
            ? () => setSelection(null)
            : enabled
                ? () {
                    // 上一条提示还在的话会挡住底部的胶囊
                    ScaffoldMessenger.of(context).removeCurrentSnackBar();
                    setSelection(const {});
                  }
                : null,
      );

  /// 编辑时屏幕底部的三个胶囊。[targets] 是这一页的全部会话。
  Widget selectionBar(List<DetailTarget> targets) => Consumer(
        builder: (context, ref, _) {
          final selection = ref.watch(chatSelectionProvider(archivedPage));
          if (selection == null) return const SizedBox.shrink();
          final t = AppText(ref.watch(appLanguageProvider)).t;
          final unread = ref.watch(unreadTargetsProvider);
          // 勾上之后在别处删掉的不算
          final chosen = targets.where(selection.contains).toList();
          // 勾过但都不在了时什么都不做，不能变成全部已读
          final toRead = (selection.isEmpty ? targets : chosen)
              .where(unread.contains)
              .toList();
          Widget button(Alignment alignment, String label, VoidCallback? onTap,
                  {Color? color}) =>
              Expanded(
                child: Align(
                  alignment: alignment,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child:
                        TgButton(label: label, onPressed: onTap, color: color),
                  ),
                ),
              );
          final safe = MediaQuery.viewPaddingOf(context);
          return Padding(
            padding: EdgeInsets.fromLTRB(
                safe.left + Tg.navSide, 0, safe.right + Tg.navSide, Tg.navBottom),
            child: SizedBox(height: Tg.button, child: Row(children: [
              button(
                  Alignment.centerLeft,
                  t(selection.isEmpty ? 'chats_read_all' : 'chats_read'),
                  toRead.isEmpty ? null : () => _readAll(toRead)),
              button(
                  Alignment.center,
                  t(archivedPage ? 'conv_unarchive' : 'conv_archive'),
                  chosen.isEmpty ? null : () => _archiveAll(chosen)),
              button(Alignment.centerRight, t('conv_delete'),
                  chosen.isEmpty ? null : () => _deleteAll(chosen),
                  color: Theme.of(context).brightness == Brightness.dark
                      ? const Color(0xFFFF5A52)
                      : const Color(0xFFEB4034)),
            ])),
          );
        },
      );

  void _readAll(List<DetailTarget> targets) {
    final failed = {
      for (final target in targets)
        if (!_clearUnread(target)) target
    };
    _finishBatch(failed, 'conv_marked_read');
  }

  /// 正在处理一批，按钮再点无效。
  bool _batchRunning = false;

  Future<void> _archiveAll(List<DetailTarget> targets) async {
    if (_batchRunning) return;
    _batchRunning = true;
    try {
      final failed = <DetailTarget>{};
      for (final target in targets) {
        if (!await _setArchived(target, !archivedPage)) failed.add(target);
        if (!mounted) return;
      }
      _finishBatch(
          failed, archivedPage ? 'conv_unarchived_toast' : 'conv_archived_toast');
    } finally {
      _batchRunning = false;
    }
  }

  void _finishBatch(Set<DetailTarget> failed, String doneKey) {
    _keepSelected(failed);
    _showToast(_text.t(failed.isEmpty ? doneKey : 'operation_failed'));
  }

  /// 一批做完：没做成的留着勾选，都做成了就退出编辑。途中已经退出编辑（比如点通知去了
  /// 别的页）的不再打开。
  void _keepSelected(Set<DetailTarget> left) {
    if (ref.read(chatSelectionProvider(archivedPage)) == null) return;
    setSelection(left.isEmpty ? null : left);
  }

  Future<void> _deleteAll(List<DetailTarget> targets) async {
    if (_batchRunning) return;
    _batchRunning = true;
    try {
      final how = await _askDeleteAll(targets);
      if (how == null || !mounted) return;
      await _runDeleteAll(targets, how);
    } finally {
      _batchRunning = false;
    }
  }

  /// 群主不能退群，批量删除也绝不解散：自己的群只清除本机记录。
  Future<_BatchDelete?> _askDeleteAll(List<DetailTarget> targets) {
    final t = _text.t;
    final groups = targets.where((e) => e.isGroup).toList();
    final own = groups.where((e) => _isOwner(e.id)).length;
    final leavable = groups.length - own;
    final private = targets.length - groups.length;
    String line(String key, int n) => t(key).replaceAll('{n}', '$n');
    return showTgConfirm<_BatchDelete>(
      context,
      title: line('chats_delete_title', targets.length),
      message: groups.isEmpty
          ? t('chats_delete_body')
          : [
              if (private > 0) line('chats_delete_private_line', private),
              if (leavable > 0) line('chats_delete_leave_line', leavable),
              if (own > 0) line('chats_delete_own_line', own),
            ].join('\n\n'),
      actions: [
        if (groups.isEmpty) ...[
          TgConfirmAction(t('chats_delete_both'), _BatchDelete.both,
              destructive: true),
          TgConfirmAction(t('chats_delete_me'), _BatchDelete.me,
              destructive: true),
        ] else ...[
          if (leavable > 0)
            TgConfirmAction(t('chats_delete_leave_action'), _BatchDelete.leave,
                destructive: true),
          TgConfirmAction(
              t(leavable > 0
                  ? 'chats_delete_keep_action'
                  : private > 0
                      ? 'conv_delete'
                      : 'group_clear_history'),
              _BatchDelete.keep,
              destructive: true),
        ],
        TgConfirmAction(t('cancel'), null),
      ],
    );
  }

  /// 逐个调现有接口。失败的留着勾选并说明是哪几个，已经成功的不回滚。
  Future<void> _runDeleteAll(
      List<DetailTarget> targets, _BatchDelete how) async {
    final text = _text;
    final names = {
      for (final target in targets)
        target: ref.read(chatRowProvider(target))?.name ?? ''
    };
    final failed = <DetailTarget>{};
    var done = 0, stopped = false;
    final progress = ValueNotifier('0/${targets.length}');
    final closeProgress = showTgProgress(
      context,
      title: text.t('chats_deleting'),
      progress: progress,
      stopLabel: text.t('chats_stop'),
      // 已经发出去的这一个要等结果，后面的不再做
      onStop: () {
        stopped = true;
        progress.value = text.t('chats_stopping');
      },
    );
    try {
      for (final target in targets) {
        if (!mounted || stopped) break;
        progress.value = '${done + 1}/${targets.length}';
        try {
          await _deleteOne(target, how);
          done++;
        } catch (e) {
          debugPrint('批量删除失败: $target, $e');
          failed.add(target);
          // 连不上服务器时后面的也做不成，不让用户一个个干等
          if (e is NetworkException) break;
        }
      }
      if (mounted && targets.any((target) => target.isGroup)) {
        await ref.read(groupListProvider.notifier).refresh();
      }
      if (targets.any((target) => !target.isGroup)) await _refreshChats();
    } finally {
      closeProgress();
    }
    if (!mounted) return;
    final untouched = targets.skip(done + failed.length);
    if (!stopped) failed.addAll(untouched);
    _keepSelected({...failed, ...untouched});
    if (failed.isEmpty) {
      _showToast(text.t('chats_deleted_toast').replaceAll('{n}', '$done'));
      return;
    }
    await showTgConfirm<void>(
      context,
      title: text
          .t('chats_delete_failed_title')
          .replaceAll('{n}', '${failed.length}'),
      message: [
        failed.map((target) => names[target]).join('、'),
        if (done > 0) text.t('chats_delete_failed_rest'),
      ].join('\n'),
      actions: [TgConfirmAction(text.t('chats_ok'), null)],
    );
  }

  Future<void> _deleteOne(DetailTarget target, _BatchDelete how) async {
    if (target.isGroup) {
      return how == _BatchDelete.leave && !_isOwner(target.id)
          ? _leaveGroup(target.id, refresh: false)
          : _clearGroupHistory(target.id);
    }
    final conversation = _conversation(target);
    if (conversation == null) return; // 已经在别处删掉
    final cleanUp = _cleanUpAfterDelete(conversation);
    await _deleteOnServer(conversation, forBoth: how == _BatchDelete.both);
    await cleanUp();
  }
}
