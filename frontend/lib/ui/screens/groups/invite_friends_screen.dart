import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../models/group_model.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart' show syncCoordinatorProvider;
import '../../../providers/contact_key_provider.dart';
import '../../../services/group_inviter.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../contact_key_text.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/tg/friend_picker.dart';
import '../../widgets/tg/tg_widgets.dart';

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

  /// 已在群内的成员。
  Set<int> _memberIds = const {};

  void _toggle(int userId) {
    if (_selectedUserIds.contains(userId)) {
      setState(() => _selectedUserIds.remove(userId));
    } else if (_memberIds.length + _selectedUserIds.length >= groupMaxMembers) {
      showSnackBar(context,
          _text.t('group_full').replaceAll('{max}', '$groupMaxMembers'));
    } else {
      setState(() => _selectedUserIds.add(userId));
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(appLanguageProvider);
    // 公钥有未确认的变更时不能给他群密钥，所以先不让邀请。被搜索过滤掉的也要检查
    _selectedUserIds.removeWhere(
        (id) => ref.watch(contactKeyStateProvider(id)).blocked);
    ref.watch(groupMembersProvider(widget.groupId)).whenData(
        (members) => _memberIds = {for (final m in members) m.userId});
    final count = _selectedUserIds.length;

    return Scaffold(
      backgroundColor: TgColors.of(context).sheet,
      body: Column(children: [
        TgHeader(
          title: _text.t('invite_friends_title'),
          subtitle: '${_memberIds.length + count}/$groupMaxMembers',
          leading: TgButton(
            icon: Icons.arrow_back_ios_new_rounded,
            iconSize: 20,
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: () => Navigator.maybePop(context),
          ),
          trailing: TgButton(
            label: count == 0
                ? _text.t('invite_confirm')
                : '${_text.t('invite_confirm')} ($count)',
            loading: _isInviting,
            onPressed: count == 0 ? null : _inviteSelected,
          ),
        ),
        Expanded(
          child: FriendsLoader(
            value: ref.watch(friendListProvider),
            onRetry: () => ref.read(friendListProvider.notifier).refresh(),
            emptyText: _text.t('no_friends_to_invite'),
            builder: (friends) => FriendPicker(
              friends: friends,
              selected: _selectedUserIds,
              memberIds: _memberIds,
              onToggle: _isInviting ? null : _toggle,
            ),
          ),
        ),
      ]),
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

      final invited = {..._selectedUserIds};
      final sync = ref.read(syncCoordinatorProvider);
      final withoutKey = await inviteWithGroupKey(
        ref.read(groupServiceProvider),
        groupId: widget.groupId,
        memberIds: invited,
        onInvited: () {
          if (mounted) sync.requestGroupList();
        },
      );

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
