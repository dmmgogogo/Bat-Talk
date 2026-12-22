import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../models/friend_model.dart';
import '../../../models/group_model.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../services/contact_key_service.dart';
import '../../../services/group_key_distributor.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../contact_key_text.dart';
import '../../desktop/desktop_side_padding.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../security/contact_security_screen.dart';

/// 待确认成员：已在服务器名单里、但还没有群密钥的人。
///
/// 名单由服务器给，可能混进假成员，所以默认一个都不选，只给用户亲手勾选的人分发。
class PendingMembersScreen extends ConsumerStatefulWidget {
  final int groupId;

  const PendingMembersScreen({super.key, required this.groupId});

  @override
  ConsumerState<PendingMembersScreen> createState() =>
      _PendingMembersScreenState();
}

class _PendingMembersScreenState extends ConsumerState<PendingMembersScreen> {
  final Set<int> _selected = {};
  List<GroupMember>? _members;
  GroupKeyGrant _grant = GroupKeyGrant.none;
  Object? _error;
  bool _sending = false;

  AppText get _text => AppText(ref.read(appLanguageProvider));
  GroupKeyDistributor get _distributor =>
      GroupKeyDistributor(ref.read(groupServiceProvider));

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final service = ref.read(groupServiceProvider);
      final group = await service.getGroup(widget.groupId);
      final waiting = await _distributor.membersWaiting(widget.groupId,
          ownerId: group.ownerId);
      final members = await service.getGroupMembers(widget.groupId);
      final key = await SignalProtocolService().currentGroupKey(widget.groupId);
      if (!mounted) return;
      setState(() {
        _error = null;
        _grant =
            GroupKeyGrant.of(myRole: group.myRole, hasKey: key != null);
        _members = members.where((m) => waiting.contains(m.userId)).toList();
        _selected.removeWhere((id) => !waiting.contains(id));
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  /// 选中的人里有未验证的，就再问一次。
  Future<bool> _confirmUnverified(Set<int> memberIds) async {
    final keys = SignalProtocolService().contactKeys;
    final count = memberIds
        .where((id) => keys.stateOf(id).status != ContactKeyStatus.verified)
        .length;
    if (count == 0) return true;
    return await showConfirmDialog(
          context,
          _text.t('group_pending_unverified_title'),
          _text
              .t('group_pending_unverified_body')
              .replaceAll('{count}', '$count'),
          confirmText: _text.t('confirm'),
          cancelText: _text.t('cancel'),
        ) ==
        true;
  }

  Future<void> _send() async {
    if (_sending || _selected.isEmpty) return;
    setState(() => _sending = true);
    final memberIds = {..._selected};
    final requireVerified = _grant != GroupKeyGrant.anyMember;
    if (!requireVerified && !await _confirmUnverified(memberIds)) {
      if (mounted) setState(() => _sending = false);
      return;
    }
    if (!mounted) return;
    String message;
    try {
      SignalProtocolService().ensureIdentityWritable();
      final failures = await _distributor.distribute(
        groupId: widget.groupId,
        memberIds: memberIds,
        requireVerified: requireVerified,
      );
      message = failures.isEmpty
          ? _text.t('group_pending_sent')
          : _text
              .t('group_key_partial')
              .replaceAll('{count}', '${failures.length}');
      _selected.clear();
    } catch (e) {
      message = sendErrorText(e, _text);
    }
    await _load();
    if (!mounted) return;
    setState(() => _sending = false);
    showSnackBar(context, message);
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final members = _members;
    return Scaffold(
      appBar: AppBar(title: Text(text.t('group_pending_title'))),
      body: AppSkin.background(
        child: SafeArea(
          child: members == null
              ? Center(
                  child: _error == null
                      ? const CircularProgressIndicator()
                      : TextButton(
                          onPressed: _load,
                          child: Text(
                              '${text.t('load_failed')} · ${text.t('retry')}'),
                        ),
                )
              : members.isEmpty
                  ? Center(child: Text(text.t('group_pending_empty')))
                  : _buildList(Theme.of(context), text, members),
        ),
      ),
    );
  }

  Widget _buildList(ThemeData theme, AppText text, List<GroupMember> members) {
    final friendIds = {
      for (final f in ref.watch(friendListProvider).valueOrNull ??
          const <Friend>[])
        if (f.status == FriendStatus.accepted) f.userId,
    };
    // 勾选之后公钥可能变了：不能分发的不算在内
    _selected.removeWhere((id) =>
        !_grant.allows(ref.watch(contactKeyStateProvider(id)).status));
    final side = desktopSidePadding(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 8) + side,
          child: Text(
            text.t(_grant == GroupKeyGrant.anyMember
                ? 'group_pending_hint_admin'
                : 'group_pending_hint_member'),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.all(12) + side,
            itemCount: members.length,
            itemBuilder: (context, index) => _buildTile(
                theme, text, members[index],
                isFriend: friendIds.contains(members[index].userId)),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 16) + side,
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _sending || _selected.isEmpty ? null : _send,
              child: Text(text
                  .t('group_pending_send')
                  .replaceAll('{count}', '${_selected.length}')),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTile(ThemeData theme, AppText text, GroupMember member,
      {required bool isFriend}) {
    final id = member.userId;
    final status = ref.watch(contactKeyStateProvider(id)).status;
    final allowed = _grant.allows(status);
    final name = member.displayName;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: AppSkin.panelDecoration(context),
      child: ListTile(
        leading: SkinAvatar(
          seed: '$id-$name',
          label: name.isEmpty ? '?' : name[0].toUpperCase(),
          size: 40,
          avatarUrl: member.avatar,
        ),
        title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          '${text.t(isFriend ? 'group_pending_friend' : 'group_pending_not_friend')}'
          ' · ${contactKeyStatusText(status, text)}',
          style: status == ContactKeyStatus.changed ||
                  status == ContactKeyStatus.unreadable
              ? TextStyle(color: theme.colorScheme.error)
              : null,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              icon: const Icon(Icons.shield_outlined, size: 20),
              tooltip: text.t('safety_title'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) =>
                    ContactSecurityScreen(contactId: id, contactName: name),
              )),
            ),
            Checkbox(
              value: _selected.contains(id),
              onChanged: allowed && !_sending
                  ? (value) => setState(() => value == true
                      ? _selected.add(id)
                      : _selected.remove(id))
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}
