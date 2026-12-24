// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/group_model.dart';
import '../../../providers/auth_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../utils/exceptions.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_info.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/settings/settings_people.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../chat/widgets/chat_bubble.dart';

/// 群资料：静音、邀请、待确认成员、群聊安全、成员列表，群主和管理员还能改资料和移除成员。
/// 从群聊页点群名或群头像进入，操作都由群聊页执行。
class GroupInfoScreen extends ConsumerWidget {
  const GroupInfoScreen({
    super.key,
    required this.groupId,
    required this.canReviewPending,
    required this.onInvite,
    required this.onPending,
    required this.onSecurity,
    required this.onEdit,
    required this.onAvatar,
    required this.onClearHistory,
    required this.onLeave,
    required this.onDissolve,
    required this.onKick,
  });

  final int groupId;

  /// 本机有群密钥，能给新成员分发。
  final ValueListenable<bool> canReviewPending;
  final VoidCallback onInvite;
  final VoidCallback onPending;
  final VoidCallback onSecurity;
  final VoidCallback onEdit;
  final VoidCallback onAvatar;
  final VoidCallback onClearHistory;
  final VoidCallback onLeave;
  final VoidCallback onDissolve;
  final void Function(BuildContext context, GroupMember member) onKick;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.watch(appLanguageProvider));
    final detail = ref.watch(groupDetailProvider(groupId));
    final group = detail.valueOrNull;
    final members = ref.watch(groupMembersProvider(groupId));
    final muted =
        ref.watch(groupMuteProvider.select((s) => s.contains(groupId)));
    // 没加载出来时与聊天页顶栏写的一样
    final name =
        group?.groupName ?? text.t(detail.hasError ? 'tab_groups' : 'loading');
    final role = group?.myRole;
    final canEdit = role == GroupRole.owner || role == GroupRole.admin;
    final description = group?.description ?? '';
    return InfoPage(
      title: name,
      header: InfoHeader(
        avatar: SkinAvatar(
          // 与群组列表同一 seed，颜色一致
          seed: 'group-$groupId-${group?.groupName ?? ''}',
          label: group == null || name.isEmpty
              ? '#'
              : name.characters.first.toUpperCase(),
          size: TgChat.infoAvatar,
          avatarUrl: group?.avatar,
        ),
        name: name,
        subtitle: group == null
            ? null
            : text
                .t('groups_people_count')
                .replaceAll('{count}', '${group.memberCount}'),
      ),
      actions: [
        (
          icon: muted ? Icons.notifications_off : Icons.notifications,
          label: text.t(muted ? 'group_unmute' : 'group_mute'),
          onTap: (_) => ref.read(groupMuteProvider.notifier).toggle(groupId),
        ),
        (
          icon: Icons.more_horiz_rounded,
          label: text.t('more'),
          onTap: (button) => _showMore(button, text, role),
        ),
      ],
      slivers: [
        SliverToBoxAdapter(
          child: Column(children: [
            if (detail.hasError || members.hasError)
              Padding(
                padding: const EdgeInsets.only(bottom: Tg.cardGap),
                child: Column(spacing: 10, children: [
                  SettingsErrorNotice('${text.t('load_failed')}: '
                      '${errorText(detail.error ?? members.error!)}'),
                  SettingsSecondaryButton(
                    label: text.t('retry'),
                    icon: Icons.refresh_rounded,
                    onPressed: detail.isLoading || members.isLoading
                        ? null
                        : () {
                            ref.invalidate(groupDetailProvider(groupId));
                            ref.invalidate(groupMembersProvider(groupId));
                          },
                  ),
                ]),
              ),
            if (description.isNotEmpty)
              SettingsGroup(children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  child: Text(description,
                      style: TextStyle(
                          fontSize: TgChat.settingsTitle, height: 1.35)),
                ),
              ]),
            ValueListenableBuilder(
              valueListenable: canReviewPending,
              builder: (context, canReview, _) => SettingsGroup(children: [
                if (canEdit) ...[
                  SettingsRow(
                    icon: Icons.edit_rounded,
                    iconColor: SettingsIconColors.blue,
                    title: text.t('group_edit_info'),
                    onTap: onEdit,
                  ),
                  SettingsRow(
                    icon: Icons.photo_camera_rounded,
                    iconColor: SettingsIconColors.green,
                    title: text.t('group_set_avatar'),
                    onTap: onAvatar,
                  ),
                ],
                if (canReview)
                  SettingsRow(
                    icon: Icons.how_to_reg_rounded,
                    iconColor: SettingsIconColors.orange,
                    title: text.t('group_pending_title'),
                    onTap: onPending,
                  ),
                SettingsRow(
                  icon: Icons.shield,
                  iconColor: SettingsIconColors.grey,
                  title: text.t('group_security_title'),
                  onTap: onSecurity,
                ),
              ]),
            ),
          ]),
        ),
        ..._members(context, ref, text, members, canEdit),
      ],
    );
  }

  /// 成员卡片，第一行是邀请。人多，按需构建。
  List<Widget> _members(BuildContext context, WidgetRef ref, AppText text,
      AsyncValue<List<GroupMember>> state, bool canEdit) {
    final members = state.valueOrNull ?? const <GroupMember>[];
    final me = ref.watch(userIdProvider);
    final count = members.length + 1;
    return [
      SliverList.builder(
        itemCount: count,
        itemBuilder: (context, i) => SettingsListItem(
          index: i,
          count: count,
          child: i == 0
              ? SettingsActionRow(
                  icon: Icons.person_add_alt_1_outlined,
                  title: text.t('group_invite'),
                  onTap: onInvite,
                  minHeight: TgChat.inviteRow,
                )
              : _memberRow(context, ref, text, members[i - 1], canEdit, me),
        ),
      ),
      if (state.isLoading && members.isEmpty)
        const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.all(20),
            child: Center(child: CircularProgressIndicator()),
          ),
        ),
    ];
  }

  Widget _memberRow(BuildContext context, WidgetRef ref, AppText text,
      GroupMember member, bool canEdit, int? me) {
    final cs = Theme.of(context).colorScheme;
    final canKick =
        canEdit && member.userId != me && member.role != GroupRole.owner;
    final trailing = [
      if (member.isMuted)
        Icon(Icons.mic_off, size: 16, color: cs.onSurfaceVariant),
      if (member.role != GroupRole.member)
        RoleTag(
            label: text.t(member.role.labelKey),
            owner: member.role == GroupRole.owner),
      if (canKick)
        IconButton(
          icon: Icon(Icons.remove_circle_outline, size: 22, color: cs.error),
          tooltip: text.t('kick_member'),
          onPressed: () => onKick(context, member),
        )
      else
        // 有按钮的行右边距由按钮自己的留白补足
        const SizedBox(width: 4),
    ];
    return SettingsPersonRow(
      seed: '${member.userId}-${member.displayName}',
      name: member.displayName,
      avatarUrl: member.avatar,
      subtitle: '@${member.username}',
      trailing:
          Row(mainAxisSize: MainAxisSize.min, spacing: 6, children: trailing),
    );
  }

  /// [role] 还没加载出来时不显示退群和解散，免得给错。
  void _showMore(BuildContext button, AppText text, GroupRole? role) {
    final red = Theme.of(button).colorScheme.error;
    ListTile tile(
            BuildContext sheet, IconData icon, String key, VoidCallback onTap,
            {Color? color}) =>
        ListTile(
          leading: Icon(icon, color: color),
          title: Text(text.t(key), style: TextStyle(color: color)),
          onTap: () {
            Navigator.pop(sheet);
            onTap();
          },
        );
    showAdaptiveSheet<void>(
      context: button,
      anchor: menuAnchor(button),
      builder: (sheet) => ListView(shrinkWrap: true, children: [
        tile(sheet, Icons.cleaning_services_outlined, 'group_clear_history',
            onClearHistory),
        if (role == GroupRole.owner)
          tile(sheet, Icons.delete_forever, 'group_dissolve', onDissolve,
              color: red)
        else if (role != null)
          tile(sheet, Icons.exit_to_app, 'group_leave', onLeave, color: red),
      ]),
    );
  }
}
