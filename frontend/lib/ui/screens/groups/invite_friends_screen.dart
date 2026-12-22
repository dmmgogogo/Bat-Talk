import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/exceptions.dart';
import '../../../config/app_config.dart';
import '../../../models/friend_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart' show syncCoordinatorProvider;
import '../../../providers/contact_key_provider.dart';
import '../../../services/group_key_distributor.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../contact_key_text.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

class InviteFriendsScreen extends ConsumerStatefulWidget {
  final int groupId;

  const InviteFriendsScreen({
    super.key,
    required this.groupId,
  });

  @override
  ConsumerState<InviteFriendsScreen> createState() =>
      _InviteFriendsScreenState();
}

class _InviteFriendsScreenState extends ConsumerState<InviteFriendsScreen> {
  final Set<int> _selectedUserIds = {};
  bool _isInviting = false;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final friendsAsync = ref.watch(friendListProvider);
    final membersAsync = ref.watch(groupMembersProvider(widget.groupId));

    return Scaffold(
      appBar: AppBar(
        title: Text(_text.t('invite_friends_title')),
        actions: [
          if (_selectedUserIds.isNotEmpty)
            TextButton.icon(
              onPressed: _isInviting ? null : _inviteSelected,
              icon: _isInviting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check),
              label: Text(
                '${_text.t('invite_confirm')} (${_selectedUserIds.length})',
              ),
            ),
        ],
      ),
      body: AppSkin.background(
        child: friendsAsync.when(
          data: (friends) {
            final acceptedFriends = friends
                .where((f) => f.status == FriendStatus.accepted)
                .toList();

            if (acceptedFriends.isEmpty) {
              return Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.people_outline,
                        size: 64,
                        color: theme.colorScheme.onSurfaceVariant
                            .withValues(alpha: 0.5)),
                    const SizedBox(height: 16),
                    Text(
                      _text.t('no_friends_to_invite'),
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              );
            }

            // 获取已在群内的成员 ID 集合
            final existingMemberIds = <int>{};
            membersAsync.whenData((members) {
              for (final m in members) {
                existingMemberIds.add(m.userId);
              }
            });

            return ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: acceptedFriends.length,
              itemBuilder: (context, index) {
                final friend = acceptedFriends[index];
                final isAlreadyMember =
                    existingMemberIds.contains(friend.userId);
                final isSelected = _selectedUserIds.contains(friend.userId);

                return _buildFriendTile(
                    friend, isAlreadyMember, isSelected, theme);
              },
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text('${_text.t('load_failed')}: ${errorText(error)}'),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () =>
                      ref.read(friendListProvider.notifier).refresh(),
                  child: Text(_text.t('retry')),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFriendTile(
      Friend friend, bool isAlreadyMember, bool isSelected, ThemeData theme) {
    // 公钥有未确认的变更时不能给他群密钥，所以先不让邀请
    final keyBlocked =
        ref.watch(contactKeyStateProvider(friend.userId)).blocked;
    if (keyBlocked) {
      isSelected = false;
      _selectedUserIds.remove(friend.userId);
    }
    final avatarUrl = friend.avatar != null && friend.avatar!.isNotEmpty
        ? AppConfig.resolveFileUrl(friend.avatar!)
        : null;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: AppSkin.panelDecoration(context),
      child: ListTile(
        leading: CircleAvatar(
          backgroundImage: avatarUrl != null ? NetworkImage(avatarUrl) : null,
          backgroundColor: theme.colorScheme.primaryContainer,
          child: avatarUrl == null
              ? Text(
                  friend.displayName[0].toUpperCase(),
                  style: TextStyle(
                      color: theme.colorScheme.onPrimaryContainer),
                )
              : null,
        ),
        title: Text(friend.displayName),
        subtitle: Text(
          isAlreadyMember
              ? _text.t('already_in_group')
              : keyBlocked
                  ? _text.t('group_key_changed_member')
                  : '@${friend.username}',
          style: TextStyle(
            color: isAlreadyMember
                ? theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5)
                : keyBlocked
                    ? theme.colorScheme.error
                    : null,
          ),
        ),
        trailing: isAlreadyMember
            ? Icon(Icons.check_circle,
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.3))
            : Checkbox(
                value: isSelected,
                onChanged: keyBlocked ? null : (value) {
                  setState(() {
                    if (value == true) {
                      _selectedUserIds.add(friend.userId);
                    } else {
                      _selectedUserIds.remove(friend.userId);
                    }
                  });
                },
              ),
        onTap: isAlreadyMember || keyBlocked
            ? null
            : () {
                setState(() {
                  if (_selectedUserIds.contains(friend.userId)) {
                    _selectedUserIds.remove(friend.userId);
                  } else {
                    _selectedUserIds.add(friend.userId);
                  }
                });
              },
        enabled: !isAlreadyMember && !keyBlocked,
      ),
    );
  }

  Future<void> _inviteSelected() async {
    if (_selectedUserIds.isEmpty || _isInviting) return;

    setState(() => _isInviting = true);

    try {
      showLoadingDialog(context, message: _text.t('inviting'));

      // 先判断再邀请：下面逐人加密失败不会报错，会邀请进来却没分发密钥
      SignalProtocolService().ensureIdentityWritable();

      // 等待期间勾选可能变化，全程用提交时的名单
      final invited = {..._selectedUserIds};

      // 1. 调用后端邀请 API
      final service = ref.read(groupServiceProvider);
      final signal = SignalProtocolService();
      final myId = signal.currentUserId;
      await service.inviteMember(
        groupId: widget.groupId,
        userIds: invited.toList(),
      );
      if (mounted) ref.read(syncCoordinatorProvider).requestGroupList();
      await signal.contactKeys.markContacted(invited, asUserId: myId);

      // 2. 给刚才选的人分发群密钥。只按自己勾选的名单，不看服务器返回的
      var withoutKey = invited.length;
      try {
        final failures = await GroupKeyDistributor(service).distribute(
          groupId: widget.groupId,
          memberIds: invited,
          requireVerified: false,
        );
        withoutKey = failures.length;
      } catch (e) {
        // 已经邀请进群了，不能报「邀请失败」。没拿到密钥的人会出现在待确认成员里
        debugPrint('分发群密钥失败: $e');
      }

      if (mounted) {
        // 等待框在根导航上，桌面上用页面自己的导航会关掉页面
        Navigator.of(context, rootNavigator: true).pop();
        Navigator.pop(context); // 返回群聊
        showSnackBar(
          context,
          withoutKey == 0
              ? _text
                  .t('invite_success')
                  .replaceAll('{count}', '${invited.length}')
              : _text
                  .t('group_key_partial')
                  .replaceAll('{count}', '$withoutKey'),
        );
      }
    } catch (e) {
      if (mounted) {
        // 等待框在根导航上，桌面上用页面自己的导航会关掉页面
        Navigator.of(context, rootNavigator: true).pop();
        showErrorDialog(context, _text.t('invite_failed'), sendErrorText(e, _text));
      }
    } finally {
      if (mounted) setState(() => _isInviting = false);
    }
  }
}
