import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../models/group_model.dart';
import '../../../providers/group_provider.dart';
import '../../../utils/dialogs.dart';
import 'group_chat_screen.dart';
import 'create_group_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../../config/app_config.dart';

class GroupsScreen extends ConsumerWidget {
  const GroupsScreen({super.key});
  static const double _tileDividerIndent = 90;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final groupsAsync = ref.watch(groupListProvider);
    final text = AppText(ref.watch(appLanguageProvider));

    return Scaffold(
      appBar: AppBar(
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
          data: (groups) {
            if (groups.isEmpty) {
              return _buildEmptyState(context, text);
            }

            return RefreshIndicator(
              onRefresh: () => ref.read(groupListProvider.notifier).refresh(),
              child: ListView.separated(
                itemCount: groups.length,
                padding: const EdgeInsets.fromLTRB(0, 8, 0, 88),
                separatorBuilder: (_, __) => Divider(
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
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _buildGroupTile(context, ref, group, text),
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
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, stack) => Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.error_outline,
                    size: 48, color: Theme.of(context).colorScheme.error),
                const SizedBox(height: 16),
                Text('${text.t('load_failed')}: $error'),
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

    return ListTile(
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
        ],
      ),
      subtitle: Text(
        '${text.t('groups_people_count').replaceAll('{count}', group.memberCount.toString())} ${group.myRole != null ? "• ${group.myRole!.displayName}" : ""}',
      ),
      trailing: totalUnread > 0
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: theme.colorScheme.error,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                totalUnread > 99 ? '99+' : '$totalUnread',
                style: TextStyle(
                  color: theme.colorScheme.onError,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            )
          : null,
      onTap: () {
        // 清除该群组的本地未读数
        ref.read(groupUnreadProvider.notifier).clear(group.id);
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (context) => GroupChatScreen(groupId: group.id),
          ),
        );
      },
    );
  }

  /// 空状态
  Widget _buildEmptyState(BuildContext context, AppText text) {
    final theme = Theme.of(context);

    return Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: const EdgeInsets.only(top: 96),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          decoration: AppSkin.panelDecoration(context),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.groups_outlined,
                size: 80,
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
              ),
              const SizedBox(height: 16),
              Text(
                text.t('groups_empty'),
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                text.t('groups_empty_hint'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.7),
                ),
              ),
            ],
          ),
        ),
      ),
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
                  Navigator.pop(parentContext); // 关闭 loading
                  showSnackBar(parentContext, text.t('groups_join_success'));
                }
              } catch (e) {
                if (parentContext.mounted) {
                  Navigator.pop(parentContext); // 关闭 loading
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
