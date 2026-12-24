// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../../models/user_profile.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/settings/settings_info.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/sonar/skin_avatar.dart';
import 'profile_actions.dart';

/// 可点的头像，点了换头像。
class ProfileAvatar extends StatelessWidget {
  const ProfileAvatar({
    super.key,
    required this.profile,
    required this.size,
    required this.tooltip,
    required this.onTap,
  });

  final UserProfile profile;
  final double size;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final name = profile.displayName;
    final badge = size * 0.32;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Stack(children: [
          SkinAvatar(
            seed: profile.username,
            label: name.isNotEmpty ? name.characters.first.toUpperCase() : 'U',
            size: size,
            avatarUrl: profile.avatarUrl,
          ),
          if (SettingsSidebar.of(context))
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: badge,
              height: badge,
              decoration: BoxDecoration(
                color: cs.primary,
                shape: BoxShape.circle,
                border: Border.all(
                    color: Theme.of(context).scaffoldBackgroundColor,
                    width: 2),
              ),
              child: Icon(Icons.photo_camera,
                  size: badge * 0.52, color: cs.onPrimary),
            ),
          ),
        ]),
      ),
    );
  }
}

/// 设置主页顶部：头像、名字、手机号、用户名。点头像换头像，点文字进「我的资料」。
/// 电脑左栏是一行，其他情况居中。
class ProfileHeader extends StatelessWidget {
  const ProfileHeader({
    super.key,
    required this.profile,
    required this.avatarTooltip,
    required this.onAvatar,
    required this.onOpen,
  });

  final UserProfile profile;
  final String avatarTooltip;
  final VoidCallback onAvatar;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sidebar = SettingsSidebar.of(context);
    final phone = maskPhoneNumber(profile.phoneNumber).trim();
    final handle = '@${profile.username}';
    final muted = TextStyle(
        fontSize: 12.5, height: 1.35, color: cs.onSurfaceVariant);
    Text line(String text, TextStyle style) => Text(text,
        maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    if (sidebar) {
      final name = line(
      profile.displayName,
      TextStyle(
        fontSize: 14,
        height: 1.3,
        fontWeight: FontWeight.w600,
        color: cs.onSurface,
      ),
    );
      return Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Row(children: [
          const SizedBox(width: 14),
          ProfileAvatar(
              profile: profile,
              size: 60,
              tooltip: avatarTooltip,
              onTap: onAvatar),
          const SizedBox(width: 4),
          Expanded(
            child: InkWell(
              onTap: onOpen,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
                child: Row(children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        name,
                        if (phone.isNotEmpty) line(phone, muted),
                        line(handle, muted),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded,
                      size: 20,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
                ]),
              ),
            ),
          ),
        ]),
      );
    }
    return Padding(
      padding: EdgeInsets.only(bottom: TgChat.infoCardTop),
      child: InkWell(
        onTap: onOpen,
        borderRadius: BorderRadius.circular(Tg.cardRadius),
        child: InfoHeader(
          avatar: ProfileAvatar(
              profile: profile,
              size: TgChat.infoAvatar,
              tooltip: avatarTooltip,
              onTap: onAvatar),
          name: profile.displayName,
          subtitle: phone.isEmpty ? handle : '$phone · $handle',
        ),
      ),
    );
  }
}
