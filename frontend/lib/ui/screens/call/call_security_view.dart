import 'package:flutter/material.dart';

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
    });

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
