import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/friend_provider.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';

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
            return 'Please enter a username';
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
            return _friendlyError(e.toString());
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
String _friendlyError(String raw) {
  final msg = raw.replaceFirst('Exception: ', '');
  if (msg.contains('不能添加自己')) return 'You cannot add yourself as a friend';
  if (msg.contains('用户不存在')) return 'User not found';
  if (msg.contains('已经是好友') || msg.contains('already')) {
    return 'Already friends or request pending';
  }
  if (msg.contains('请提供用户名')) return 'Please enter a username';
  if (msg.contains('发送好友请求失败')) return 'Request failed, please try again';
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

  Future<void> _handleSend() async {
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

  /// 无边框填充式输入框装饰（Telegram/WhatsApp 风格）
  InputDecoration _fieldDecoration(
    ThemeData theme, {
    required String hint,
    Widget? prefixIcon,
    String? counterText,
  }) {
    final cs = theme.colorScheme;
    OutlineInputBorder base(Color color, double width) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: color, width: width),
        );
    return InputDecoration(
      hintText: hint,
      filled: true,
      fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.6),
      prefixIcon: prefixIcon,
      isDense: true,
      counterText: counterText,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      border: base(Colors.transparent, 0),
      enabledBorder: base(Colors.transparent, 0),
      focusedBorder: base(cs.primary, 1.5),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final t = widget.text;

    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 4),
      contentPadding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
      actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      title: Text(
        t.t('friends_add_title'),
        style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: widget.usernameController,
              autofocus: true,
              textInputAction: TextInputAction.next,
              decoration: _fieldDecoration(
                theme,
                hint: t.t('friends_username_hint'),
                prefixIcon: Icon(
                  Icons.alternate_email,
                  size: 20,
                  color: cs.onSurfaceVariant,
                ),
              ),
              onChanged: (_) {
                if (_errorText != null) setState(() => _errorText = null);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: widget.messageController,
              maxLines: 3,
              maxLength: 200,
              decoration: _fieldDecoration(
                theme,
                hint: t.t('friends_verify_hint'),
                counterText: '',
              ),
            ),
            // 内联错误提示
            if (_errorText != null) ...[
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline, color: cs.error, size: 16),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _errorText!,
                      style: TextStyle(color: cs.error, fontSize: 13),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSending ? null : () => Navigator.pop(context),
          style: TextButton.styleFrom(foregroundColor: cs.onSurfaceVariant),
          child: Text(t.t('cancel')),
        ),
        FilledButton(
          onPressed: _isSending ? null : _handleSend,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          child: _isSending
              ? SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: cs.onPrimary,
                  ),
                )
              : Text(t.t('friends_send')),
        ),
      ],
    );
  }
}
