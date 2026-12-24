// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../../../platform/desktop_caps.dart';
import '../../../../services/contact_key_service.dart';
import '../../../contact_key_text.dart';
import '../../../i18n/app_text.dart';
import '../../../theme/tg_chat_metrics.dart';
import 'chat_composer.dart';

enum ChatSecurity {
  /// 加密，但没有核对过对方（群聊没有核对这回事）。
  locked,

  /// 核对过安全码。只能来自 [ContactKeyStatus.verified]。
  verified,

  /// 密钥有问题，要用户处理。
  warning,
}

/// 聊天页名字右边的加密状态小图标。自己不接点击，和名字一起进资料页。
class ChatSecurityIcon extends StatelessWidget {
  const ChatSecurityIcon(this.security, {super.key, required this.label});

  factory ChatSecurityIcon.contact(ContactKeyStatus status, AppText text) {
    final state = contactKeyStatusText(status, text);
    final encrypted = text.t('chat_e2ee_status').replaceAll('{status}', state);
    return switch (status) {
      ContactKeyStatus.verified =>
        ChatSecurityIcon(ChatSecurity.verified, label: encrypted),
      ContactKeyStatus.unknown ||
      ContactKeyStatus.unverified =>
        ChatSecurityIcon(ChatSecurity.locked, label: encrypted),
      // 这时不能加密发送，不说「端到端加密」
      ContactKeyStatus.changed ||
      ContactKeyStatus.unreadable =>
        ChatSecurityIcon(ChatSecurity.warning, label: state),
    };
  }

  final ChatSecurity security;

  /// 读屏和鼠标悬停时的完整说明。
  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = TgChatColors.of(context);
    final (icon, color) = switch (security) {
      ChatSecurity.locked => (Icons.lock_rounded, colors.glassSecondary),
      ChatSecurity.verified => (
          Icons.verified_user_rounded,
          colors.glassVerified
        ),
      ChatSecurity.warning => (Icons.warning_rounded, colors.glassWarning),
    };
    final child = Icon(icon, size: 13, color: color, semanticLabel: label);
    if (!DesktopLayout.enabled) return child;
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      // 只在悬停时显示，不抢点击和长按
      triggerMode: TooltipTriggerMode.manual,
      child: child,
    );
  }
}

/// 聊天记录最顶端、空聊天里的加密说明，样式同日期胶囊。第一行是主文字，第二行是小字。
class ChatE2eeNotice extends StatelessWidget {
  const ChatE2eeNotice(this.text, {super.key, required this.onTap});

  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const style = TextStyle(
      fontSize: TgChat.dateTextSize,
      height: 18 / TgChat.dateTextSize,
      fontWeight: FontWeight.w500,
      color: Colors.white,
    );
    final [title, hint] = text.split('\n');
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Semantics(
          button: true,
          child: ChatComposerStyle.clickable(GestureDetector(
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 320),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: BoxDecoration(
                color: TgChatColors.of(context).datePill,
                borderRadius: BorderRadius.circular(TgChat.dateHeight / 2),
              ),
              child: Text.rich(
                TextSpan(children: [
                  const WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Padding(
                      padding: EdgeInsets.only(right: 4),
                      child: Icon(Icons.lock_rounded,
                          size: 12, color: Colors.white),
                    ),
                  ),
                  TextSpan(text: '$title\n'),
                  TextSpan(
                      text: hint,
                      style: const TextStyle(
                          fontSize: TgChat.dateTextSize - 1.5,
                          fontWeight: FontWeight.w400)),
                ]),
                textAlign: TextAlign.center,
                style: style,
              ),
            ),
          )),
        ),
      ),
    );
  }
}
