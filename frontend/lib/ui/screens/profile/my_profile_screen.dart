// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../providers/user_provider.dart';
import '../../../utils/exceptions.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../widgets/settings/settings_info.dart';
import '../../widgets/settings/settings_list.dart';
import 'profile_actions.dart';
import 'profile_header.dart';

/// 「设置 → 我的资料」：换头像、改昵称，查看用户名、手机号、注册时间、最后登录。
class MyProfileScreen extends ConsumerStatefulWidget {
  const MyProfileScreen({super.key});

  @override
  ConsumerState<MyProfileScreen> createState() => _MyProfileScreenState();
}

class _MyProfileScreenState extends ConsumerState<MyProfileScreen>
    with ProfileActions {
  static String _formatDate(int seconds) => DateFormat('yyyy-MM-dd HH:mm')
      .format(DateTime.fromMillisecondsSinceEpoch(seconds * 1000));

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final state = ref.watch(userProfileProvider);
    final profile = state.valueOrNull;
    final phone = profile == null ? '' : maskPhoneNumber(profile.phoneNumber);
    Future<void> refresh() => ref.read(userProfileProvider.notifier).refresh();
    if (profile == null) {
      return SettingsPage(
        title: text.t('settings_my_profile'),
        onRefresh: refresh,
        children: [ProfileUnavailable(state: state, text: text)],
      );
    }
    return InfoPage(
      title: text.t('settings_my_profile'),
      onRefresh: refresh,
      header: InfoHeader(
        avatar: ProfileAvatar(
            profile: profile,
            size: TgChat.infoAvatar,
            tooltip: text.t('settings_change_photo'),
            onTap: changeAvatar),
        name: profile.displayName,
        subtitle: '@${profile.username}',
      ),
      slivers: [
        SliverList.list(children: [
          SettingsGroup(children: [
            SettingsActionRow(
              icon: Icons.add_a_photo_outlined,
              title: text.t('settings_change_photo'),
              onTap: changeAvatar,
            ),
          ]),
          SettingsGroup(children: [
            SettingsInfoRow(
              label: text.t('nickname'),
              value: profile.nickname.isEmpty
                  ? text.t('not_set')
                  : profile.nickname,
              onTap: () => editNickname(profile.nickname),
            ),
            SettingsInfoRow(
                label: text.t('username'), value: '@${profile.username}'),
            SettingsInfoRow(
                label: text.t('phone'),
                value: phone.isEmpty ? text.t('not_set') : phone),
          ]),
          SettingsGroup(children: [
            SettingsInfoRow(
                label: text.t('register_time'),
                value: _formatDate(profile.createdAt)),
            SettingsInfoRow(
              label: text.t('last_login'),
              value: profile.lastLoginAt > 0
                  ? _formatDate(profile.lastLoginAt)
                  : text.t('never_logged_in'),
            ),
          ]),
        ]),
      ],
    );
  }
}

/// 资料还没有时的占位：加载中、失败可重试、未登录。
class ProfileUnavailable extends ConsumerWidget {
  const ProfileUnavailable(
      {super.key, required this.state, required this.text});

  final AsyncValue<Object?> state;
  final AppText text;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 32, 16, 40),
        child: Center(
          child: state.when(
            loading: () => const CircularProgressIndicator(),
            data: (_) => Text(text.t('not_logged_in')),
            error: (error, _) => Column(children: [
              Text('${text.t('load_failed')}: ${errorText(error)}',
                  // 下面还有整张设置列表，错误再长也不能把它挤出屏幕
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center),
              TextButton(
                onPressed: () =>
                    ref.read(userProfileProvider.notifier).refresh(),
                child: Text(text.t('retry')),
              ),
            ]),
          ),
        ),
      );
}
