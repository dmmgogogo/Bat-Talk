import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../config/app_config.dart';
import '../../../models/friend_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../services/group_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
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
                Text('${_text.t('load_failed')}: $error'),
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
              : '@${friend.username}',
          style: TextStyle(
            color: isAlreadyMember
                ? theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5)
                : null,
          ),
        ),
        trailing: isAlreadyMember
            ? Icon(Icons.check_circle,
                color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.3))
            : Checkbox(
                value: isSelected,
                onChanged: (value) {
                  setState(() {
                    if (value == true) {
                      _selectedUserIds.add(friend.userId);
                    } else {
                      _selectedUserIds.remove(friend.userId);
                    }
                  });
                },
              ),
        onTap: isAlreadyMember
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
        enabled: !isAlreadyMember,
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

      // 1. 调用后端邀请 API
      await GroupService().inviteMember(
        groupId: widget.groupId,
        userIds: _selectedUserIds.toList(),
      );

      // 2. 分发群密钥给新成员
      final crypto = SignalProtocolService();
      final groupKey = await crypto.getGroupKey(widget.groupId);
      if (groupKey != null) {
        final keyVersion =
            await crypto.getGroupKeyVersion(widget.groupId);
        final keys = <Map<String, dynamic>>[];

        for (final userId in _selectedUserIds) {
          try {
            final encryptedKey = await crypto.encryptGroupKeyForMember(
              groupKey: groupKey,
              memberUserId: userId,
            );
            keys.add({
              'user_id': userId,
              'encrypted_key': encryptedKey,
            });
          } catch (e) {
            debugPrint('加密群密钥失败: user=$userId, err=$e');
          }
        }

        if (keys.isNotEmpty) {
          await GroupService().distributeGroupKey(
            groupId: widget.groupId,
            keyVersion: keyVersion,
            keys: keys,
          );
        }
      }

      if (mounted) {
        Navigator.pop(context); // 关闭 loading
        Navigator.pop(context); // 返回群聊
        showSnackBar(
          context,
          _text
              .t('invite_success')
              .replaceAll('{count}', '${_selectedUserIds.length}'),
        );
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // 关闭 loading
        showErrorDialog(context, _text.t('invite_failed'), e.toString());
      }
    } finally {
      if (mounted) setState(() => _isInviting = false);
    }
  }
}
