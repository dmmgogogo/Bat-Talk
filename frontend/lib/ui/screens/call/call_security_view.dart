// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/call_service.dart';
import '../../../services/call_signaling.dart';
import '../../i18n/app_text.dart';

/// 通话没能接通、或被中止的原因。
String callNoticeText(CallNotice notice, AppText text) =>
    text.t(switch (notice) {
      CallNotice.contactKeyChanged => 'contact_key_changed_error',
      CallNotice.contactKeyUnreadable => 'contact_key_unreadable_error',
      CallNotice.identityReadOnly => 'identity_read_only',
      CallNotice.clockSkew => 'call_notice_clock_skew',
      CallNotice.peerUpgradeRequired => 'call_notice_peer_upgrade',
      CallNotice.selfUpgradeRequired => 'call_notice_self_upgrade',
      CallNotice.securityCheckFailed => 'call_notice_security',
      CallNotice.answeredElsewhere => 'md_call_answered_elsewhere',
      CallNotice.microphoneDenied => DesktopLayout.enabled
          ? 'call_notice_microphone_desktop'
          : 'call_notice_microphone',
    });

/// 来电没有响铃就被拒绝时的提示。名字最后替换，里面有占位符也不会被展开。
String refusedCallText(RefusedCall call, String name, AppText text) => text
    .t('call_notice_missed')
    .replaceAll('{reason}', callNoticeText(call.notice, text))
    .replaceAll('{name}', name);

/// 通话页顶部的安全徽标，与 [CallSasView] 用同一个状态，不会互相矛盾。
class CallSecurityBadge extends StatelessWidget {
  final CallSecurityPhase phase;
  final AppText text;
  final TextStyle style;

  /// 校验码已得出时的文案和颜色。
  final String readyKey;
  final Color readyColor;

  /// 还没得出校验码时的颜色。
  final Color neutralColor;

  const CallSecurityBadge({
    super.key,
    required this.phase,
    required this.text,
    required this.style,
    required this.readyKey,
    required this.readyColor,
    required this.neutralColor,
  });

  @override
  Widget build(BuildContext context) {
    final (icon, key, color) = switch (phase) {
      CallSecurityPhase.pending ||
      CallSecurityPhase.none =>
        (Icons.lock_outline, 'call_e2e_encrypted', neutralColor),
      CallSecurityPhase.plain =>
        (Icons.lock_open, 'call_signal_plain', Colors.orange),
      CallSecurityPhase.emojiReady => (Icons.lock, readyKey, readyColor),
      CallSecurityPhase.sasMissing =>
        (Icons.gpp_maybe_outlined, 'call_unverified', Colors.orange),
    };
    // 没有通话时不知道是不是加密的，只占位置
    if (phase == CallSecurityPhase.none) {
      return Text('', style: style);
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            text.t(key),
            textAlign: TextAlign.center,
            style: style.copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

/// 通话页的校验 emoji，或「校验码未收到」。其余状态不占位置，所有皮肤共用。
class CallSasView extends StatelessWidget {
  final CallSecurity security;
  final AppText text;
  final TextStyle hintStyle;

  const CallSasView({
    super.key,
    required this.security,
    required this.text,
    required this.hintStyle,
  });

  @override
  Widget build(BuildContext context) {
    Widget hint(String key, {Color? color}) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Text(
            text.t(key),
            textAlign: TextAlign.center,
            style: hintStyle.copyWith(color: color),
          ),
        );

    return switch (security.phase) {
      CallSecurityPhase.none ||
      CallSecurityPhase.pending ||
      CallSecurityPhase.plain =>
        const SizedBox.shrink(),
      CallSecurityPhase.sasMissing =>
        hint('call_sas_missing', color: Colors.orange),
      CallSecurityPhase.emojiReady => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 放不下时整体等比缩小，避免窄屏/大字号/字形回退时横向溢出。
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final e in security.emoji)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(e, style: const TextStyle(fontSize: 26)),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            hint('sonar_sas_hint'),
          ],
        ),
    };
  }
}
