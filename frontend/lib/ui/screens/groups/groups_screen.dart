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
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/encryption_hairline.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/sonar/skin_avatar.dart';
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

  @override
  void dispose() {
    _searchController.dispose();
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
          data: (allGroups) {
            // 声呐皮肤支持就地按群名搜索；其它皮肤沿用全量列表。
            final groups = (sonar && _searchQuery.isNotEmpty)
                ? allGroups
                    .where((g) =>
                        g.groupName.toLowerCase().contains(_searchQuery))
                    .toList()
                : allGroups;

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
                        thickness: 1,
                        indent: 24,
                        endIndent: 24,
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
                    return _sonarGroupTile(context, ref, group, text);
                  }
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

  // ===== 声呐皮肤：群组列表头部与群组行 =====

  /// 声呐皮肤头部：32px 大标题 +（加入群 / 新建群）图标 + 加密常驻行。
  Widget _sonarGroupsHeader(
      BuildContext context, WidgetRef ref, AppText text) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(
          24, MediaQuery.paddingOf(context).top + 10, 24, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  text.t('groups_title'),
                  style: TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.9,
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

    // 副行「N 位成员」：仅成员数字用等宽族，其余普通。
    final countParts = text.t('groups_people_count').split('{count}');
    final subtitleStyle = TextStyle(
      fontSize: 13,
      height: 1.5,
      color: cs.onSurfaceVariant,
    );

    return InkWell(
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
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
        child: Row(
          children: [
            // 群头像：有图铺图，无图用 hub 图标 + 按群 seed 取色（不同群颜色不同）。
            SkinAvatar(
              seed: 'group-${group.id}-${group.groupName}',
              label: group.groupName.isNotEmpty
                  ? group.groupName[0].toUpperCase()
                  : '#',
              size: 42,
              icon: Icons.hub,
              avatarUrl: group.avatar,
            ),
            const SizedBox(width: 16),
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
                      if (totalUnread > 0) ...[
                        const SizedBox(width: 8),
                        Container(
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            color: cs.primary,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          totalUnread > 99 ? '99+' : '$totalUnread',
                          style: sonarMono(context,
                              fontSize: 11, color: cs.primary),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 7),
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

  /// 空状态
  /// 搜索无匹配结果（有群但过滤后为空）——避免只剩一片空白。
  Widget _buildNoSearchResult(BuildContext context, AppText text) {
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
                Icons.search_off,
                size: 44,
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
              ),
              const SizedBox(height: 12),
              Text(
                text.t('search_no_results'),
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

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
                size: 44,
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
              ),
              const SizedBox(height: 12),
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
