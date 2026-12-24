// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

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
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../security/contact_security_screen.dart';
import '../../route_stack.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/settings/settings_people.dart';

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
      backgroundColor: SettingsColors.background(context),
      appBar: SettingsAppBar(title: text.t('group_pending_title')),
      body: members == null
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
              ? EmptyState(
                  icon: Icons.how_to_reg_rounded,
                  title: text.t('group_pending_empty'),
                  subtitle: text.t('group_pending_empty_hint'),
                )
              : _buildList(text, members),
    );
  }

  Widget _buildList(AppText text, List<GroupMember> members) {
    final friendIds = {
      for (final f in ref.watch(friendListProvider).valueOrNull ??
          const <Friend>[])
        if (f.status == FriendStatus.accepted) f.userId,
    };
    // 勾选之后公钥可能变了：不能分发的不算在内
    _selected.removeWhere((id) =>
        !_grant.allows(ref.watch(contactKeyStateProvider(id)).status));
    return SettingsPickerLayout(
      top: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Text(
          text.t(_grant == GroupKeyGrant.anyMember
              ? 'group_pending_hint_admin'
              : 'group_pending_hint_member'),
          style: TextStyle(
              fontSize: 13,
              height: 1.4,
              color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      ),
      itemCount: members.length,
      itemBuilder: (context, index) => _buildTile(text, members[index],
          isFriend: friendIds.contains(members[index].userId)),
      button: SettingsPrimaryButton(
        label: text
            .t('group_pending_send')
            .replaceAll('{count}', '${_selected.length}'),
        onPressed: _sending || _selected.isEmpty ? null : _send,
      ),
    );
  }

  Widget _buildTile(AppText text, GroupMember member,
      {required bool isFriend}) {
    final id = member.userId;
    final status = ref.watch(contactKeyStateProvider(id)).status;
    final allowed = _grant.allows(status);
    final name = member.displayName;
    return SettingsPersonRow(
      check: SettingsCheckCircle(
        value: _selected.contains(id),
        onChanged: allowed && !_sending
            ? (value) => setState(() =>
                value == true ? _selected.add(id) : _selected.remove(id))
            : null,
      ),
      seed: '$id-$name',
      name: name,
      avatarUrl: member.avatar,
      subtitle:
          '${text.t(isFriend ? 'group_pending_friend' : 'group_pending_not_friend')}'
          ' · ${contactKeyStatusText(status, text)}',
      warning: status == ContactKeyStatus.changed ||
          status == ContactKeyStatus.unreadable,
      trailing: IconButton(
        icon: Icon(Icons.shield_outlined,
            size: 20, color: Theme.of(context).colorScheme.primary),
        tooltip: text.t('safety_title'),
        onPressed: () => Navigator.of(context).push(MaterialPageRoute(
          settings: OwnedRoute.of(context),
          builder: (_) =>
              ContactSecurityScreen(contactId: id, contactName: name),
        )),
      ),
    );
  }
}
