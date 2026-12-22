import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/exceptions.dart';
import '../../../models/friend_model.dart';
import '../../../providers/contact_avatar_seed.dart';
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
import '../../widgets/empty_state.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/settings/settings_people.dart';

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
  final _searchController = TextEditingController();
  bool _isInviting = false;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  void _toggle(int userId) => setState(() {
        if (!_selectedUserIds.remove(userId)) _selectedUserIds.add(userId);
      });

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 公钥有未确认的变更时不能给他群密钥，所以先不让邀请。被搜索过滤掉的也要检查
    _selectedUserIds.removeWhere(
        (id) => ref.watch(contactKeyStateProvider(id)).blocked);

    return Scaffold(
      backgroundColor: SettingsColors.background(context),
      appBar: SettingsAppBar(title: _text.t('invite_friends_title')),
      body: ref.watch(friendListProvider).when(
            data: _buildPicker,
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
    );
  }

  Widget _buildPicker(List<Friend> all) {
    final friends =
        all.where((f) => f.status == FriendStatus.accepted).toList();
    if (friends.isEmpty) {
      return EmptyState(
        icon: Icons.people_alt_rounded,
        title: _text.t('no_friends_to_invite'),
      );
    }

    // 已在群内的成员
    final memberIds = <int>{};
    ref
        .watch(groupMembersProvider(widget.groupId))
        .whenData((members) => memberIds.addAll(members.map((m) => m.userId)));

    final byId = {for (final f in friends) f.userId: f};
    final query = _searchController.text.trim().toLowerCase();
    final shown = [
      for (final f in friends)
        if (query.isEmpty ||
            f.displayName.toLowerCase().contains(query) ||
            f.username.toLowerCase().contains(query))
          f
    ];
    return SettingsPickerLayout(
      top: SettingsPeopleSearch(
        controller: _searchController,
        hint: _text.t('search'),
        onChanged: (_) => setState(() {}),
        selected: [
          for (final id in _selectedUserIds)
            if (byId[id] case final f?)
              (
                id: id,
                name: f.displayName,
                seed: contactAvatarSeed(f.userId, f.username),
                avatarUrl: f.avatar,
              ),
        ],
        onRemove: _isInviting ? null : _toggle,
      ),
      itemCount: shown.length,
      itemBuilder: (_, i) =>
          _buildFriendTile(shown[i], memberIds.contains(shown[i].userId)),
      empty: EmptyState(
        icon: Icons.search_rounded,
        title: _text.t('search_no_results'),
        topOffset: 48,
      ),
      button: SettingsPrimaryButton(
        label: _selectedUserIds.isEmpty
            ? _text.t('invite_confirm')
            : '${_text.t('invite_confirm')} (${_selectedUserIds.length})',
        loading: _isInviting,
        onPressed: _selectedUserIds.isEmpty ? null : _inviteSelected,
      ),
    );
  }

  Widget _buildFriendTile(Friend friend, bool isAlreadyMember) {
    final keyBlocked =
        ref.watch(contactKeyStateProvider(friend.userId)).blocked;
    final canSelect = !isAlreadyMember && !keyBlocked;
    return SettingsPersonRow(
      check: isAlreadyMember
          ? Icon(Icons.check_circle,
              size: 24, color: Theme.of(context).colorScheme.onSurfaceVariant)
          : SettingsCheckCircle(
              value: _selectedUserIds.contains(friend.userId),
              onChanged: canSelect ? (_) => _toggle(friend.userId) : null,
            ),
      seed: contactAvatarSeed(friend.userId, friend.username),
      name: friend.displayName,
      avatarUrl: friend.avatar,
      subtitle: isAlreadyMember
          ? _text.t('already_in_group')
          : keyBlocked
              ? _text.t('group_key_changed_member')
              : '@${friend.username}',
      warning: keyBlocked && !isAlreadyMember,
      enabled: canSelect,
      onTap: canSelect ? () => _toggle(friend.userId) : null,
    );
  }

  Future<void> _inviteSelected() async {
    if (_selectedUserIds.isEmpty || _isInviting) return;

    setState(() => _isInviting = true);

    final closeLoading =
        showLoadingDialog(context, message: _text.t('inviting'));
    try {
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

      closeLoading();
      if (mounted) {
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
      closeLoading();
      if (mounted) {
        showErrorDialog(context, _text.t('invite_failed'), sendErrorText(e, _text));
      }
    } finally {
      if (mounted) setState(() => _isInviting = false);
    }
  }
}
