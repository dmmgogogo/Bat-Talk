import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/friend_provider.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';

/// 显示添加好友对话框，联系人页和聊天页的「+」共用。[onSent] 在发送成功后调用。
void showAddFriendDialog(BuildContext context, WidgetRef ref,
    {VoidCallback? onSent}) {
  final text = AppText(ref.read(appLanguageProvider));
  final usernameController = TextEditingController();
  final messageController = TextEditingController();

  showDialog(
    context: context,
    builder: (dialogContext) {
      return _AddFriendDialog(
        text: text,
        usernameController: usernameController,
        messageController: messageController,
        onSend: () async {
          final username = usernameController.text.trim();
          if (username.isEmpty) {
            return text.t('friends_err_username');
          }
          try {
            await ref.read(friendListProvider.notifier).sendRequestByUsername(
                  username,
                  message: messageController.text.trim().isNotEmpty
                      ? messageController.text.trim()
                      : null,
                );
            return null; // 成功
          } catch (e) {
            return _friendlyError(e.toString(), text);
          }
        },
        onSuccess: () {
          Navigator.pop(dialogContext);
          showSnackBar(context, text.t('friends_sent'));
          onSent?.call();
        },
      );
    },
  );
}

/// 解析后端错误为友好文案
String _friendlyError(String raw, AppText text) {
  final msg = raw.replaceFirst('Exception: ', '');
  if (msg.contains('不能添加自己')) return text.t('friends_err_self');
  if (msg.contains('用户不存在')) return text.t('friends_err_not_found');
  if (msg.contains('已经是好友') || msg.contains('already')) {
    return text.t('friends_err_already');
  }
  if (msg.contains('请提供用户名')) return text.t('friends_err_username');
  if (msg.contains('发送好友请求失败')) {
    return text.t('friends_err_failed');
  }
  return msg;
}

/// 添加好友对话框（支持内联错误提示）
class _AddFriendDialog extends StatefulWidget {
  final AppText text;
  final TextEditingController usernameController;
  final TextEditingController messageController;
  final Future<String?> Function() onSend; // 返回 null=成功, String=错误消息
  final VoidCallback onSuccess;

  const _AddFriendDialog({
    required this.text,
    required this.usernameController,
    required this.messageController,
    required this.onSend,
    required this.onSuccess,
  });

  @override
  State<_AddFriendDialog> createState() => _AddFriendDialogState();
}

class _AddFriendDialogState extends State<_AddFriendDialog> {
  String? _errorText;
  bool _isSending = false;
  final _messageFocus = FocusNode();

  Future<void> _handleSend() async {
    if (_isSending) return;
    setState(() {
      _errorText = null;
      _isSending = true;
    });

    final error = await widget.onSend();

    if (!mounted) return;

    if (error != null) {
      setState(() {
        _errorText = error;
        _isSending = false;
      });
    } else {
      setState(() => _isSending = false);
      widget.onSuccess();
    }
  }

  @override
  void dispose() {
    _messageFocus.dispose();
    super.dispose();
  }

  void _clearError(String _) {
    if (_errorText != null) setState(() => _errorText = null);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.text;

    return Dialog(
      backgroundColor: SettingsColors.background(context),
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                t.t('friends_add_title'),
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface),
              ),
              const SizedBox(height: 18),
              SettingsGroup(children: [
                SettingsFieldRow(
                  controller: widget.usernameController,
                  label: t.t('friends_username_hint'),
                  prefixIcon: Icons.alternate_email_rounded,
                  autofocus: true,
                  nextFocus: _messageFocus,
                  error: _errorText,
                  onChanged: _clearError,
                ),
                SettingsFieldRow(
                  controller: widget.messageController,
                  focusNode: _messageFocus,
                  label: t.t('friends_verify_message'),
                  maxLines: 3,
                  maxLength: 200,
                  onSubmitted: _handleSend,
                ),
              ]),
              SettingsPrimaryButton(
                label: t.t('friends_send'),
                loading: _isSending,
                onPressed: _handleSend,
              ),
              const SizedBox(height: 10),
              SettingsSecondaryButton(
                label: t.t('cancel'),
                onPressed: _isSending ? null : () => Navigator.pop(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
