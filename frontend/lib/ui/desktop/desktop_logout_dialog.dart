// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../i18n/app_text.dart';
import '../widgets/settings/settings_dialogs.dart';

/// 桌面主动登出前的确认框（方案 3.3）：写明会清除这台电脑上的密钥和聊天记录，
/// 再次登录要用手机扫码授权。返回 true 表示确认。手机不用它。
/// [warning] 是当前页面另外要提醒的内容，显示在最前面。
Future<bool?> showDesktopLogoutDialog(BuildContext context, AppText text,
        {String? warning}) =>
    showSettingsConfirm(
      context,
      title: text.t('logout_title'),
      messages: [if (warning != null) warning, text.t('desktop_logout_confirm')],
      note: text.t('desktop_logout_disk_note'),
      confirmText: text.t('desktop_logout_confirm_action'),
      cancelText: text.t('cancel'),
      destructive: true,
    );
