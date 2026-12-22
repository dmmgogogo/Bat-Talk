import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/exceptions.dart';
import '../../../models/group_model.dart';
import '../../../providers/group_provider.dart';
import '../../../utils/dialogs.dart';
import 'group_chat_screen.dart';
import 'create_group_screen.dart';
import '../../../platform/desktop_caps.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/encryption_hairline.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/swipe_action_row.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/group_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../config/app_config.dart';

class GroupsScreen extends ConsumerStatefulWidget {
  const GroupsScreen({super.key});

  @override
  ConsumerState<GroupsScreen> createState() => _GroupsScreenState();
}

class _GroupsScreenState extends ConsumerState<GroupsScreen> {
  static const double _tileDividerIndent = 90;

  // 声呐皮肤：群组列表就地搜索（按群名过滤）。
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  /// 当前展开左滑按钮的群（同一时刻只展开一行）
  final ValueNotifier<int?> _openSwipeRowId = ValueNotifier<int?>(null);

  @override
  void dispose() {
    _searchController.dispose();
    _openSwipeRowId.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final groupsAsync = ref.watch(groupListProvider);
    final text = AppText(ref.watch(appLanguageProvider));
    final sonar = isSonarSkin(context);

    return Scaffold(
      // 声呐皮肤用内联 32px 大标题 + 头部图标，去掉标准 AppBar。
      appBar: sonar
          ? null
          : AppBar(
        title: Text(text.t('groups_title')),
        actions: [
          IconButton(
            icon: const Icon(Icons.group_add),
            onPressed: () => _navigateToCreateGroup(context),
            tooltip: text.t('groups_create'),
          ),
          IconButton(
            icon: const Icon(Icons.add_link_rounded),
            onPressed: () => _showSearchDialog(context, ref),
            tooltip: text.t('groups_join_title'),
          ),
        ],
      ),
      body: AppSkin.background(
        child: groupsAsync.when(
          data: (loadedGroups) {
            // 置顶的群在最上面；其余最活跃的在上面：取服务端给的最后消息时间和本机后来看到的
            // 收发时间里较晚的那个；从没聊过的群按建群时间。
            final allGroups = _sortByActivity(loadedGroups,
                ref.watch(groupActivityProvider), ref.watch(groupPinProvider));
            // 声呐皮肤支持就地按群名搜索；其它皮肤沿用全量列表。
            final groups = (sonar && _searchQuery.isNotEmpty)
                ? allGroups
                    .where((g) =>
                        g.groupName.toLowerCase().contains(_searchQuery))
                    .toList()
                : allGroups;
            if (DesktopLayout.enabled) {
              DesktopNav.visibleOrder[DesktopTab.groups] = [
                for (final g in groups) DetailTarget.group(g.id),
              ];
            }

            // 无群组，或搜索无匹配结果（后者只在 sonar 下可能出现）。
            if (allGroups.isEmpty || groups.isEmpty) {
              final noMatch = allGroups.isNotEmpty;
              final emptyState = noMatch
                  ? _buildNoSearchResult(context, text)
                  : _buildEmptyState(context, text);
              // 声呐皮肤：空状态也保留顶部大标题 + 加密状态行 + 搜索框。
              if (!sonar) return emptyState;
              return Column(
                children: [
                  _sonarGroupsHeader(context, ref, text),
                  Expanded(child: emptyState),
                ],
              );
            }

            final listView = RefreshIndicator(
              onRefresh: () => ref.read(groupListProvider.notifier).refresh(),
              child: ListView.separated(
                itemCount: groups.length,
                padding:
                    EdgeInsets.fromLTRB(0, sonar ? 4 : 8, 0, sonar ? 120 : 88),
                separatorBuilder: (_, __) => sonar
                    ? Divider(
                        height: 1,
                        thickness: DesktopLayout.enabled ? 0.5 : 1,
                        indent: DesktopLayout.enabled ? 70 : 24,
                        endIndent: DesktopLayout.enabled ? 0 : 24,
                        color: Theme.of(context).dividerColor,
                      )
                    : Divider(
                        height: 1,
                        indent: _tileDividerIndent,
                        endIndent: 16,
                        color: Theme.of(context)
                            .colorScheme
                            .outlineVariant
                            .withValues(alpha: 0.45),
                      ),
                itemBuilder: (context, index) {
                  final group = groups[index];
                  if (sonar) {
                    return _swipeable(group, text,
                        _sonarGroupTile(context, ref, group, text));
                  }
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _swipeable(group, text,
                          _buildGroupTile(context, ref, group, text)),
                      if (groups.length == 1)
                        Divider(
                          height: 1,
                          indent: _tileDividerIndent,
                          endIndent: 16,
                          color: Theme.of(context)
                              .colorScheme
                              .outlineVariant
                              .withValues(alpha: 0.45),
                        ),
                    ],
                  );
                },
              ),
            );

            if (!sonar) return listView;
            return Column(
              children: [
                _sonarGroupsHeader(context, ref, text),
                Expanded(child: listView),
              ],
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, stack) => Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.error_outline,
                    size: 48, color: Theme.of(context).colorScheme.error),
                const SizedBox(height: 16),
                Text('${text.t('load_failed')}: ${errorText(error)}'),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () =>
                      ref.read(groupListProvider.notifier).refresh(),
                  child: Text(text.t('retry')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 群组项
  Widget _buildGroupTile(
      BuildContext context, WidgetRef ref, Group group, AppText text) {
    final theme = Theme.of(context);
    final hasAvatar = group.avatar != null && group.avatar!.trim().isNotEmpty;
    final avatarBg =
        AppSkin.avatarColorFromSeed('group-${group.id}-${group.groupName}');
    // 合并 API 未读数 和 WebSocket 本地未读数
    final wsUnread = ref.watch(groupUnreadProvider)[group.id] ?? 0;
    final apiUnread = group.unreadCount ?? 0;
    final totalUnread = apiUnread + wsUnread;
    final muted = ref.watch(groupMuteProvider).contains(group.id);

    return ListTile(
      onLongPress: () => _showGroupMenu(group, text),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      leading: CircleAvatar(
        radius: 26,
        backgroundColor: hasAvatar ? null : avatarBg,
        backgroundImage: hasAvatar
            ? NetworkImage(AppConfig.resolveFileUrl(group.avatar!))
            : null,
        child: !hasAvatar
            ? Icon(Icons.group, color: AppSkin.avatarForegroundColor(avatarBg))
            : null,
      ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              group.groupName,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (group.isPrivate)
            Icon(Icons.lock, size: 16, color: theme.colorScheme.secondary),
          if (ref.watch(groupPinProvider).contains(group.id)) ...[
            const SizedBox(width: 4),
            Icon(Icons.push_pin, size: 15, color: theme.colorScheme.primary),
          ],
          if (ref.watch(groupKeyNeedsTrustProvider).contains(group.id)) ...[
            const SizedBox(width: 4),
            Tooltip(
              message: text.t('group_key_needs_trust'),
              child: Icon(Icons.key_off,
                  size: 16, color: theme.colorScheme.error),
            ),
          ],
          if (ref.watch(groupKeyConflictProvider).contains(group.id)) ...[
            const SizedBox(width: 4),
            Tooltip(
              message: text.t('group_key_reused'),
              child: Icon(Icons.gpp_maybe_outlined,
                  size: 16, color: theme.colorScheme.error),
            ),
          ],
          if (muted) ...[
            const SizedBox(width: 4),
            Icon(Icons.volume_off,
                size: 16, color: theme.colorScheme.onSurfaceVariant),
          ],
        ],
      ),
      subtitle: Text(
        '${text.t('groups_people_count').replaceAll('{count}', group.memberCount.toString())} ${group.myRole != null ? "• ${group.myRole!.displayName}" : ""}',
      ),
      trailing: totalUnread > 0
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                // 静音的群未读显示成灰色（参照 Telegram）
                color: muted
                    ? theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5)
                    : theme.colorScheme.error,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                totalUnread > 99 ? '99+' : '$totalUnread',
                style: TextStyle(
                  color: muted
                      ? theme.colorScheme.surface
                      : theme.colorScheme.onError,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            )
          : null,
      onTap: () {
        // 清除该群组的本地未读数
        ref.read(groupUnreadProvider.notifier).clear(group.id);
        openChatRoute(
          context,
          target: DetailTarget.group(group.id),
          builder: (context) => GroupChatScreen(groupId: group.id),
        );
      },
    );
  }

  // ===== 声呐皮肤：群组列表头部与群组行 =====

  /// 声呐皮肤头部：32px 大标题 +（加入群 / 新建群）图标 + 加密常驻行。
  Widget _sonarGroupsHeader(
      BuildContext context, WidgetRef ref, AppText text) {
    final cs = Theme.of(context).colorScheme;
    final side = DesktopLayout.enabled ? 16.0 : 24.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(
          side, MediaQuery.paddingOf(context).top + 10, side, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  text.t('groups_title'),
                  style: TextStyle(
                    fontSize: DesktopLayout.enabled ? 22 : 32,
                    fontWeight: FontWeight.w600,
                    letterSpacing: DesktopLayout.enabled ? -0.3 : -0.9,
                    color: cs.onSurface,
                  ),
                ),
              ),
              IconButton(
                icon: Icon(Icons.add_link_rounded, color: cs.onSurfaceVariant),
                onPressed: () => _showSearchDialog(context, ref),
                tooltip: text.t('groups_join_title'),
              ),
              IconButton(
                icon: Icon(Icons.group_add, color: cs.primary),
                onPressed: () => _navigateToCreateGroup(context),
                tooltip: text.t('groups_create'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          EncryptionHairline(text: text.t('sonar_groups_e2ee')),
          const SizedBox(height: 12),
          // 常驻搜索框（三处共用同一组件，高度/样式一致）
          SonarSearchField(
            hintText: text.t('search'),
            controller: _searchController,
            query: _searchQuery,
            onChanged: (value) =>
                setState(() => _searchQuery = value.trim().toLowerCase()),
            onClear: () {
              _searchController.clear();
              setState(() => _searchQuery = '');
            },
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }

  /// 声呐皮肤群组行：方形 hub 图标块 + 群名/未读 + 成员数副行。
  Widget _sonarGroupTile(
      BuildContext context, WidgetRef ref, Group group, AppText text) {
    final cs = Theme.of(context).colorScheme;
    // 合并 API 未读数 和 WebSocket 本地未读数（与非 sonar 行为一致）
    final wsUnread = ref.watch(groupUnreadProvider)[group.id] ?? 0;
    final apiUnread = group.unreadCount ?? 0;
    final totalUnread = apiUnread + wsUnread;
    final muted = ref.watch(groupMuteProvider).contains(group.id);
    // 静音的群未读用灰色
    final unreadColor = muted ? cs.onSurfaceVariant : cs.primary;

    // 副行「N 位成员」：仅成员数字用等宽族，其余普通。
    final countParts = text.t('groups_people_count').split('{count}');
    final subtitleStyle = TextStyle(
      fontSize: 13,
      height: 1.5,
      color: cs.onSurfaceVariant,
    );

    return InkWell(
      onLongPress: () => _showGroupMenu(group, text),
      onTap: () {
        // 清除该群组的本地未读数
        ref.read(groupUnreadProvider.notifier).clear(group.id);
        openChatRoute(
          context,
          target: DetailTarget.group(group.id),
          builder: (context) => GroupChatScreen(groupId: group.id),
        );
      },
      child: Padding(
        padding: DesktopLayout.enabled
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 8)
            : const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            // 群头像：有图铺图，无图用群名首字母 + 按群 seed 取色（参照 Telegram）。
            SkinAvatar(
              seed: 'group-${group.id}-${group.groupName}',
              label: group.groupName.isNotEmpty
                  ? group.groupName[0].toUpperCase()
                  : '#',
              size: DesktopLayout.enabled ? 46 : 54,
              avatarUrl: group.avatar,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          group.groupName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w500,
                            letterSpacing: -0.1,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      if (group.isPrivate) ...[
                        const SizedBox(width: 6),
                        Icon(Icons.lock, size: 13, color: cs.onSurfaceVariant),
                      ],
                      if (ref.watch(groupPinProvider).contains(group.id)) ...[
                        const SizedBox(width: 6),
                        Icon(Icons.push_pin, size: 13, color: cs.primary),
                      ],
                      if (ref
                          .watch(groupKeyNeedsTrustProvider)
                          .contains(group.id)) ...[
                        const SizedBox(width: 6),
                        Tooltip(
                          message: text.t('group_key_needs_trust'),
                          child:
                              Icon(Icons.key_off, size: 14, color: cs.error),
                        ),
                      ],
                      if (ref
                          .watch(groupKeyConflictProvider)
                          .contains(group.id)) ...[
                        const SizedBox(width: 6),
                        Tooltip(
                          message: text.t('group_key_reused'),
                          child: Icon(Icons.gpp_maybe_outlined,
                              size: 14, color: cs.error),
                        ),
                      ],
                      if (muted) ...[
                        const SizedBox(width: 6),
                        Icon(Icons.volume_off,
                            size: 14, color: cs.onSurfaceVariant),
                      ],
                      if (totalUnread > 0) ...[
                        const SizedBox(width: 8),
                        Container(
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            color: unreadColor,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          totalUnread > 99 ? '99+' : '$totalUnread',
                          style: sonarMono(context,
                              fontSize: 11, color: unreadColor),
                        ),
                      ],
                    ],
                  ),
                  SizedBox(height: DesktopLayout.enabled ? 3 : 7),
                  Text.rich(
                    TextSpan(
                      children: [
                        if (countParts.isNotEmpty && countParts.first.isNotEmpty)
                          TextSpan(text: countParts.first),
                        TextSpan(
                          text: '${group.memberCount}',
                          style: sonarMono(context,
                              fontSize: 13, color: cs.onSurfaceVariant),
                        ),
                        if (countParts.length > 1) TextSpan(text: countParts[1]),
                        if (group.myRole != null)
                          TextSpan(text: ' • ${group.myRole!.displayName}'),
                      ],
                    ),
                    style: subtitleStyle,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 群行左滑：静音 / 删除（清空本机聊天记录，不退群）/ 退出群组。
  /// 群主不能退群（群里原本也只能解散），所以群主那行没有「退出群组」。
  Widget _swipeable(Group group, AppText text, Widget child) {
    final muted = ref.watch(groupMuteProvider).contains(group.id);
    final isOwner = group.ownerId == ref.watch(userIdProvider);
    return SwipeActionRow(
      // 列表按活跃度会重排，必须带 key，否则展开状态会留在原位置、对着另一个群操作
      key: ValueKey('group-${group.id}'),
      rowId: group.id,
      openRowId: _openSwipeRowId,
      actions: [
        SwipeAction(
          icon: muted ? Icons.volume_up : Icons.volume_off,
          label: text.t(muted ? 'group_unmute' : 'group_mute'),
          background: const Color(0xFFF09A37),
          onTap: () => ref.read(groupMuteProvider.notifier).toggle(group.id),
        ),
        SwipeAction(
          icon: Icons.delete_outline,
          label: text.t('conv_delete'),
          background: const Color(0xFFE53935),
          onTap: () => _confirmClearGroupHistory(group, text),
        ),
        if (!isOwner)
          SwipeAction(
            icon: Icons.exit_to_app,
            label: text.t('group_leave'),
            background: const Color(0xFF6E6E73),
            onTap: () => _confirmLeaveGroup(group, text),
          ),
      ],
      child: desktopRow(
        target: DetailTarget.group(group.id),
        onMenu: (anchor) => _showGroupMenu(group, text, anchor: anchor),
        child: child,
      ),
    );
  }

  /// 长按群：置顶 / 取消置顶（参照私聊列表的长按菜单）。桌面右键共用，[anchor] 是右键位置。
  void _showGroupMenu(Group group, AppText text, {Offset? anchor}) {
    final pinned = ref.read(groupPinProvider).contains(group.id);
    showAdaptiveSheet(
      context: context,
      anchor: anchor,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(pinned ? Icons.push_pin_outlined : Icons.push_pin),
              title: Text(text.t(pinned ? 'group_unpin' : 'group_pin')),
              onTap: () {
                Navigator.pop(sheetCtx);
                ref.read(groupPinProvider.notifier).toggle(group.id);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 删除 = 清空本机这个群的聊天记录（只清自己这边，不退群），同时清掉未读
  Future<void> _confirmClearGroupHistory(Group group, AppText text) async {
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
    final sub = ref.listenManual(groupMessagesProvider(group.id), (_, __) {});
    showLoadingDialog(context, message: text.t('group_clear_history'));
    try {
      await ref.read(groupMessagesProvider(group.id).notifier).clearHistory();
      ref.read(groupUnreadProvider.notifier).clear(group.id);
      ref.read(groupListProvider.notifier).clearUnreadCount(group.id);
      // 服务端未读也清掉，否则下次刷新列表未读又回来
      // （只读时不上报，免得清掉另一台设备的未读）
      if (!SignalProtocolService().identityReadOnly) {
        GroupService().markAllGroupMessagesRead(group.id).catchError((e) {
          debugPrint('清除记录后标记群消息已读失败: $e');
        });
      }
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop(); // 关掉 loading
      showSnackBar(context, text.t('group_history_cleared'));
    } catch (e) {
      debugPrint('清除群聊历史失败: $e');
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop(); // 关掉 loading
      showSnackBar(context, text.t('operation_failed'));
    } finally {
      sub.close();
    }
  }

  /// 退出群组（与群聊页里的「退出群组」同一流程）
  Future<void> _confirmLeaveGroup(Group group, AppText text) async {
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

    showLoadingDialog(context, message: text.t('group_leaving'));
    try {
      await ref.read(groupListProvider.notifier).leaveGroup(group.id);
      // 桌面右栏可能正开着这个群
      if (DesktopNav.current.value == DetailTarget.group(group.id)) {
        DesktopNav.closeDetail();
      }
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop(); // 关掉 loading
      showSnackBar(context, text.t('group_left_success'));
    } catch (e) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pop(); // 关掉 loading
      showErrorDialog(context, text.t('group_leave_failed'), e.toString());
    }
  }

  /// 空状态
  /// 搜索无匹配结果（有群但过滤后为空）——避免只剩一片空白。
  Widget _buildNoSearchResult(BuildContext context, AppText text) {
    return EmptyState(
      icon: Icons.search_off_rounded,
      title: text.t('search_no_results'),
      topOffset: 96,
    );
  }

  /// 置顶的群在前；同组内按最近活跃时间倒序；时间相同（如都没消息且同一秒建群）按群 id 倒序，保证顺序稳定。
  static List<Group> _sortByActivity(List<Group> groups,
      Map<int, DateTime> localActivity, Set<int> pinned) {
    DateTime activityOf(Group g) {
      final server = g.lastMessageAt ?? g.createdAt;
      final local = localActivity[g.id];
      return (local != null && local.isAfter(server)) ? local : server;
    }

    final sorted = [...groups];
    sorted.sort((a, b) {
      final aPinned = pinned.contains(a.id), bPinned = pinned.contains(b.id);
      if (aPinned != bPinned) return aPinned ? -1 : 1;
      final byTime = activityOf(b).compareTo(activityOf(a));
      return byTime != 0 ? byTime : b.id.compareTo(a.id);
    });
    return sorted;
  }

  Widget _buildEmptyState(BuildContext context, AppText text) {
    return EmptyState(
      icon: Icons.groups_rounded,
      title: text.t('groups_empty'),
      subtitle: text.t('groups_empty_hint'),
      actionLabel: text.t('groups_create'),
      onAction: () => _navigateToCreateGroup(context),
      topOffset: 96,
    );
  }

  /// 跳转到创建群组页面
  void _navigateToCreateGroup(BuildContext context) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (context) => const CreateGroupScreen()),
    );
  }

  /// 显示加入群组对话框（通过邀请码）
  void _showSearchDialog(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.read(appLanguageProvider));
    final inviteCodeController = TextEditingController();
    // 保存外层（页面级）context，dialog builder 内部的 context 会在 pop 后 unmounted
    final parentContext = context;

    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(text.t('groups_join_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: inviteCodeController,
              decoration: InputDecoration(
                labelText: text.t('groups_invite_code'),
                hintText: text.t('groups_invite_code_hint'),
                border: const OutlineInputBorder(),
                prefixIcon: const Icon(Icons.vpn_key),
              ),
              textCapitalization: TextCapitalization.none,
              autocorrect: false,
            ),
            const SizedBox(height: 8),
            Text(
              text.t('groups_invite_code_help'),
              style: Theme.of(dialogContext).textTheme.bodySmall?.copyWith(
                    color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
                  ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(text.t('cancel')),
          ),
          FilledButton(
            onPressed: () async {
              final inviteCode = inviteCodeController.text.trim();
              if (inviteCode.isEmpty) {
                showSnackBar(dialogContext, text.t('groups_enter_invite_code'));
                return;
              }

              // 先关闭表单对话框
              Navigator.pop(dialogContext);

              try {
                // 用外层 context 显示 loading（此 context 属于页面，不会因 dialog 关闭而 unmounted）
                showLoadingDialog(parentContext,
                    message: text.t('groups_join_loading'));

                await ref
                    .read(groupListProvider.notifier)
                    .joinGroupByInviteCode(
                      inviteCode,
                    );

                if (parentContext.mounted) {
                  Navigator.of(parentContext, rootNavigator: true)
                      .pop(); // 关闭 loading
                  showSnackBar(parentContext, text.t('groups_join_success'));
                }
              } catch (e) {
                if (parentContext.mounted) {
                  Navigator.of(parentContext, rootNavigator: true)
                      .pop(); // 关闭 loading
                  showErrorDialog(parentContext, text.t('groups_join_failed'),
                      e.toString());
                }
              }
            },
            child: Text(text.t('groups_join_button')),
          ),
        ],
      ),
    );
  }
}
