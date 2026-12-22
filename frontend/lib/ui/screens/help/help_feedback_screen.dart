import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/friend_provider.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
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
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final text = AppText(ref.watch(appLanguageProvider));

    return Scaffold(
      appBar: AppBar(title: Text(text.t('help_feedback'))),
      body: AppSkin.background(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
          children: [
            Text(
              text.t('help_feedback_intro'),
              style: theme.textTheme.bodyMedium?.copyWith(
                height: 1.6,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            for (final account in _accounts) ...[
              _buildAccountRow(account, theme, text),
              const SizedBox(height: 12),
            ],
            const SizedBox(height: 8),
            Text(
              text.t('help_open_friends_hint'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant.withValues(alpha: 0.8),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAccountRow(
      _OfficialAccount account, ThemeData theme, AppText text) {
    final cs = theme.colorScheme;
    final state = _states[account.username] ?? _AddState.idle;
    final name = Text(
      '@${account.username}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.titleSmall?.copyWith(
        fontWeight: FontWeight.w600,
      ),
    );
    final role = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text.t(account.roleKey),
        style: theme.textTheme.labelSmall?.copyWith(
          color: cs.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Row(
        children: [
          SkinAvatar(
            seed: account.username,
            label: account.username.isNotEmpty
                ? account.username[0].toUpperCase()
                : '@',
            size: 44,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 电脑左栏最窄 280，英文的角色标签一行放不下，换到下一行
                if (DesktopCaps.isDesktop)
                  Wrap(
                    spacing: 8,
                    runSpacing: 2,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [name, role],
                  )
                else
                  Row(
                    children: [
                      Flexible(child: name),
                      const SizedBox(width: 8),
                      role,
                    ],
                  ),
                const SizedBox(height: 2),
                Text(
                  AppConfig.appName,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          _buildAddButton(account, state, text),
        ],
      ),
    );
  }

  Widget _buildAddButton(
      _OfficialAccount account, _AddState state, AppText text) {
    // 三态同宽，避免点击后整行横向跳动。
    const actionWidth = 96.0;

    if (state == _AddState.sending) {
      return const SizedBox(
        width: actionWidth,
        height: 36,
        child: Center(
          child: SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    if (state == _AddState.sent) {
      return SizedBox(
        width: actionWidth,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            const Icon(Icons.check, size: 16),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                // 短文案：整句留给 SnackBar，按钮位放不下 en/ja 的长句。
                text.t('help_sent_short'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
          ],
        ),
      );
    }

    return SizedBox(
      width: actionWidth,
      child: FilledButton(
        onPressed: () => _addFriend(account, text),
        child: Text(
          text.t('help_add_friend'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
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
      showSnackBar(context, text.t('help_request_sent'));
    } catch (e) {
      if (!mounted) return;
      setState(() => _states[account.username] = _AddState.idle);
      showSnackBar(
        context,
        '${text.t('help_add_failed')}: ${_friendlyError(e.toString(), text)}',
      );
    }
  }

  /// 后端与 service 层的错误文案是中文硬编码，这里映射回当前语言；
  /// 未识别的原因原样展示并截断，避免超长堆栈塞进 SnackBar。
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
