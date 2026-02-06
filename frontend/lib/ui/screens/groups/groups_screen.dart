import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../models/group_model.dart';
import '../../../providers/group_provider.dart';
import '../../../utils/dialogs.dart';
import 'group_chat_screen.dart';
import 'create_group_screen.dart';
import '../../theme/app_skin.dart';

class GroupsScreen extends ConsumerWidget {
  const GroupsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final groupsAsync = ref.watch(groupListProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('群组'),
        actions: [
          IconButton(
            icon: const Icon(Icons.group_add),
            onPressed: () => _navigateToCreateGroup(context),
            tooltip: '创建群组',
          ),
          IconButton(
            icon: const Icon(Icons.search),
            onPressed: () => _showSearchDialog(context, ref),
            tooltip: '搜索群组',
          ),
        ],
      ),
      body: AppSkin.background(
        child: groupsAsync.when(
          data: (groups) {
            if (groups.isEmpty) {
              return _buildEmptyState(context);
            }

            return RefreshIndicator(
              onRefresh: () => ref.read(groupListProvider.notifier).refresh(),
              child: ListView.builder(
                itemCount: groups.length,
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 88),
                itemBuilder: (context, index) {
                  final group = groups[index];
                  return _buildGroupTile(context, group);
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
                Text('加载失败: $error'),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () =>
                      ref.read(groupListProvider.notifier).refresh(),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 群组项
  Widget _buildGroupTile(BuildContext context, Group group) {
    final theme = Theme.of(context);

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: AppSkin.panelDecoration(context),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: theme.colorScheme.secondaryContainer,
          backgroundImage:
              group.avatar != null ? NetworkImage(group.avatar!) : null,
          child: group.avatar == null
              ? Icon(Icons.group, color: theme.colorScheme.onSecondaryContainer)
              : null,
        ),
        title: Row(
          children: [
            Expanded(child: Text(group.groupName)),
            if (group.isPrivate)
              Icon(Icons.lock, size: 16, color: theme.colorScheme.secondary),
          ],
        ),
        subtitle: Text(
          '${group.memberCount} 人 ${group.myRole != null ? "• ${group.myRole!.displayName}" : ""}',
        ),
        trailing: group.unreadCount != null && group.unreadCount! > 0
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: theme.colorScheme.error,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  group.unreadCount! > 99 ? '99+' : '${group.unreadCount}',
                  style: TextStyle(
                    color: theme.colorScheme.onError,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              )
            : null,
        onTap: () {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => GroupChatScreen(groupId: group.id),
            ),
          );
        },
      ),
    );
  }

  /// 空状态
  Widget _buildEmptyState(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        decoration: AppSkin.panelDecoration(context),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.groups_outlined,
              size: 80,
              color: theme.colorScheme.onSurfaceVariant.withOpacity(0.5),
            ),
            const SizedBox(height: 16),
            Text(
              '暂无群组',
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '点击右上角创建或加入群组',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant.withOpacity(0.7),
              ),
            ),
          ],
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

  /// 显示搜索对话框
  void _showSearchDialog(BuildContext context, WidgetRef ref) {
    final groupIdController = TextEditingController();
    final inviteCodeController = TextEditingController();

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('加入群组'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: groupIdController,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '群组 ID',
                hintText: '输入群组 ID',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: inviteCodeController,
              decoration: const InputDecoration(
                labelText: '邀请码（私密群组需要）',
                hintText: '输入邀请码',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              final groupId = int.tryParse(groupIdController.text);
              if (groupId == null) {
                showSnackBar(context, '请输入有效的群组 ID');
                return;
              }

              Navigator.pop(context);

              try {
                showLoadingDialog(context, message: '加入中...');

                await ref.read(groupListProvider.notifier).joinGroup(
                      groupId,
                      inviteCode: inviteCodeController.text.trim().isNotEmpty
                          ? inviteCodeController.text.trim()
                          : null,
                    );

                if (context.mounted) {
                  Navigator.pop(context);
                  showSnackBar(context, '成功加入群组');
                }
              } catch (e) {
                if (context.mounted) {
                  Navigator.pop(context);
                  showErrorDialog(context, '加入失败', e.toString());
                }
              }
            },
            child: const Text('加入'),
          ),
        ],
      ),
    );
  }
}
