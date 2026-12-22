import 'package:flutter/material.dart';

import '../i18n/app_text.dart';

/// 桌面主动登出前的确认框（方案 3.3）：写明会清除这台电脑上的密钥和聊天记录，
/// 再次登录要用手机扫码授权。返回 true 表示确认。手机不用它。
/// [warning] 是当前页面另外要提醒的内容，显示在最前面。
Future<bool?> showDesktopLogoutDialog(BuildContext context, AppText text,
    {String? warning}) {
  return showDialog<bool>(
    context: context,
    builder: (context) {
      final theme = Theme.of(context);
      return AlertDialog(
        title: Text(text.t('logout_title')),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (warning != null) ...[
                  Text(warning),
                  const SizedBox(height: 12),
                ],
                Text(text.t('desktop_logout_confirm')),
                const SizedBox(height: 12),
                Text(
                  text.t('desktop_logout_disk_note'),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(text.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            child: Text(text.t('desktop_logout_confirm_action')),
          ),
        ],
      );
    },
  );
}
