import 'package:flutter/material.dart';

import '../../../models/user_profile.dart';
import '../../../platform/desktop_caps.dart';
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
                    color: SettingsSidebar.of(context)
                        ? Theme.of(context).scaffoldBackgroundColor
                        : SettingsColors.background(context),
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
        fontSize: sidebar ? 13 : 15, height: 1.35, color: cs.onSurfaceVariant);
    Text line(String text, TextStyle style) => Text(text,
        maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    final name = line(
      profile.displayName,
      TextStyle(
        fontSize: sidebar ? 16 : 24,
        height: 1.3,
        fontWeight: FontWeight.w600,
        color: cs.onSurface,
      ),
    );
    if (sidebar) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Row(children: [
          const SizedBox(width: 10),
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
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(children: [
        ProfileAvatar(
            profile: profile,
            size: DesktopLayout.enabled ? 84 : 96,
            tooltip: avatarTooltip,
            onTap: onAvatar),
        const SizedBox(height: 6),
        InkWell(
          onTap: onOpen,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Column(children: [
              name,
              const SizedBox(height: 2),
              // 一行放不下时换行，不截断
              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  if (phone.isNotEmpty) Text('$phone · ', style: muted),
                  line(handle, muted),
                ],
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}
