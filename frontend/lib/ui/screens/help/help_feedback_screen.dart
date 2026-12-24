// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/friend_provider.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/sonar/skin_avatar.dart';

/// 官方账号添加状态（每行独立）
enum _AddState { idle, sending, sent }

class _OfficialAccount {
  final String username;

  /// 角色文案的 i18n key（主号 / 备用）
  final String roleKey;

  const _OfficialAccount(this.username, this.roleKey);
}

/// 帮助与反馈：展示官方账号，可一键发送好友请求。
class HelpFeedbackScreen extends ConsumerStatefulWidget {
  const HelpFeedbackScreen({super.key});

  @override
  ConsumerState<HelpFeedbackScreen> createState() => _HelpFeedbackScreenState();
}

class _HelpFeedbackScreenState extends ConsumerState<HelpFeedbackScreen> {
  static const List<_OfficialAccount> _accounts = [
    _OfficialAccount(
        AppConfig.officialAccountPrimary, 'help_official_primary'),
    _OfficialAccount(AppConfig.officialAccountBackup, 'help_official_backup'),
  ];

  final Map<String, _AddState> _states = {};

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));

    return SettingsPage(title: text.t('help_feedback'), children: [
      SettingsHero(
        icon: Icons.chat_bubble_rounded,
        color: SettingsIconColors.green,
        subtitle: text.t('help_feedback_intro'),
      ),
      SettingsGroup(
        header: text.t('help_official_section'),
        footer: text.t('help_open_friends_hint'),
        children: [
          for (final account in _accounts) _buildAccountRow(account, text),
        ],
      ),
    ]);
  }

  Widget _buildAccountRow(_OfficialAccount account, AppText text) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          SkinAvatar(
            seed: account.username,
            label: account.username.isNotEmpty
                ? account.username[0].toUpperCase()
                : '@',
            size: DesktopLayout.enabled ? TgMac.personAvatar : 44,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '@${account.username}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize:
                          DesktopLayout.enabled ? TgMac.personName : 16,
                      fontWeight: FontWeight.w500,
                      color: cs.onSurface),
                ),
                const SizedBox(height: 2),
                Text(
                  '${AppConfig.appName} · ${text.t(account.roleKey)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize:
                          DesktopLayout.enabled ? TgMac.personSubtitle : 13,
                      color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          _buildAddButton(
              account, _states[account.username] ?? _AddState.idle, text),
        ],
      ),
    );
  }

  Widget _buildAddButton(
      _OfficialAccount account, _AddState state, AppText text) {
    final cs = Theme.of(context).colorScheme;
    // 三态同宽，避免点击后整行横向跳动。
    return SizedBox(
      width: DesktopLayout.enabled ? 76 : 84,
      height: DesktopLayout.enabled ? 28 : 34,
      child: switch (state) {
        _AddState.sending => const Center(
            child: SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        _AddState.sent => Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Icon(Icons.check_rounded, size: 18, color: cs.onSurfaceVariant),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  // 短文案：整句留给轻提示，按钮位放不下 en/ja 的长句。
                  text.t('help_sent_short'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: DesktopLayout.enabled ? 12 : 14,
                      color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
        _AddState.idle => FilledButton(
            onPressed: () => _addFriend(account, text),
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: Size.zero,
              shape: const StadiumBorder(),
            ),
            child: Text(
              text.t('help_add_friend'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style:
                  TextStyle(
                      fontSize: DesktopLayout.enabled ? 12 : 14,
                      fontWeight: FontWeight.w600),
            ),
          ),
      },
    );
  }

  Future<void> _addFriend(_OfficialAccount account, AppText text) async {
    setState(() => _states[account.username] = _AddState.sending);

    try {
      // 直接用 service：friendListProvider 是 autoDispose，本页不 watch 它，
      // 经 notifier 走会白拉两次好友列表，还可能在请求在途时被销毁。
      await ref.read(friendServiceProvider).sendFriendRequestByUsername(
            username: account.username,
          );
      // 好友列表若正被其它页面监听，让它自己重新拉取。
      ref.invalidate(friendListProvider);
      if (!mounted) return;
      setState(() => _states[account.username] = _AddState.sent);
      showSnackBar(context, text.t('help_request_sent'),
          kind: ToastKind.success);
    } catch (e) {
      if (!mounted) return;
      setState(() => _states[account.username] = _AddState.idle);
      showSnackBar(
        context,
        '${text.t('help_add_failed')}: ${_friendlyError(e.toString(), text)}',
        kind: ToastKind.error,
        duration: const Duration(seconds: 4),
      );
    }
  }

  /// 后端与 service 层的错误文案是中文硬编码，这里映射回当前语言；
  /// 未识别的原因原样展示并截断，避免超长堆栈塞进轻提示。
  String _friendlyError(String raw, AppText text) {
    final msg = raw.replaceFirst('Exception: ', '').trim();
    if (msg.contains('用户不存在')) return text.t('help_err_user_not_found');
    if (msg.contains('不能添加自己')) return text.t('help_err_self');
    if (msg.contains('已经是好友') || msg.contains('already')) {
      return text.t('help_err_already');
    }
    if (msg.contains('网络') || msg.contains('超时') || msg.contains('无法连接')) {
      return text.t('help_err_network');
    }
    return msg.length > 80 ? '${msg.substring(0, 80)}…' : msg;
  }
}
