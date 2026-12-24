// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/friend_model.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../services/contact_key_service.dart';
import '../../../utils/last_seen.dart';
import '../../contact_key_text.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../widgets/settings/settings_info.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/sonar/skin_avatar.dart';

/// 联系人资料：通话、安全码、屏蔽、举报。从聊天页点名字或头像进入，操作都由聊天页执行。
class ContactInfoScreen extends ConsumerWidget {
  const ContactInfoScreen({
    super.key,
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    required this.onCall,
    required this.onSecurity,
    required this.onToggleBlock,
    required this.onReport,
  });

  final int contactId;
  final String contactName;
  final String? contactAvatar;
  final void Function(bool video) onCall;
  final VoidCallback onSecurity;
  final void Function(bool blocked) onToggleBlock;
  final VoidCallback onReport;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.watch(appLanguageProvider));
    final cs = Theme.of(context).colorScheme;
    final friend = ref.watch(friendListProvider.select((friends) {
      for (final f in friends.valueOrNull ?? const <Friend>[]) {
        if (f.userId == contactId) return f;
      }
      return null;
    }));
    final key = ref.watch(contactKeyStateProvider(contactId));
    final online = isOnlineNow(friend?.lastSeenAt, online: friend?.isOnline);
    return InfoPage(
      title: contactName,
      header: InfoHeader(
        avatar: SkinAvatar(
          seed: contactAvatarSeedOf(context, contactId),
          label: contactName.isEmpty
              ? '?'
              : contactName.characters.first.toUpperCase(),
          size: TgChat.infoAvatar,
          avatarUrl: contactAvatar,
        ),
        name: contactName,
        subtitle:
            formatLastSeen(friend?.lastSeenAt, text, online: friend?.isOnline),
        subtitleColor: online ? cs.primary : null,
      ),
      actions: [
        if (DesktopCaps.calls) ...[
          (
            icon: Icons.call,
            label: text.t('voice_call'),
            onTap: (_) => onCall(false)
          ),
          (
            icon: Icons.videocam,
            label: text.t('call_video'),
            onTap: (_) => onCall(true)
          ),
        ],
        (
          icon: Icons.more_horiz_rounded,
          label: text.t('more'),
          onTap: (button) =>
              _showMore(button, text, friend?.status == FriendStatus.blocked),
        ),
      ],
      slivers: [
        SliverToBoxAdapter(
          child: SettingsGroup(children: [
            if (friend != null)
              SettingsInfoRow(
                  label: text.t('username'), value: '@${friend.username}'),
            SettingsRow(
              icon: Icons.shield,
              iconColor: key.blocked
                  ? SettingsIconColors.danger
                  : key.status == ContactKeyStatus.verified
                      ? SettingsIconColors.green
                      : SettingsIconColors.orange,
              title: text.t('safety_title'),
              value: contactKeyStatusText(key.status, text),
              onTap: onSecurity,
            ),
          ]),
        ),
      ],
    );
  }

  void _showMore(BuildContext button, AppText text, bool blocked) {
    final red = Theme.of(button).colorScheme.error;
    showAdaptiveSheet<void>(
      context: button,
      anchor: menuAnchor(button),
      builder: (sheet) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            leading: Icon(blocked ? Icons.block_outlined : Icons.block),
            title: Text(text.t(blocked ? 'friends_unblock' : 'block_user')),
            onTap: () {
              Navigator.pop(sheet);
              onToggleBlock(blocked);
            },
          ),
          ListTile(
            leading: Icon(Icons.flag, color: red),
            title: Text(text.t('report_user'), style: TextStyle(color: red)),
            onTap: () {
              Navigator.pop(sheet);
              onReport();
            },
          ),
        ],
      ),
    );
  }
}
