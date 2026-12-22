import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_text.dart';
import 'call_screen.dart';

/// 身份钥只读时提示并返回 true。
bool blockedByReadOnly(BuildContext context, AppText text) {
  if (!SignalProtocolService().identityReadOnly) return false;
  if (context.mounted) showSnackBar(context, text.t('identity_read_only'));
  return true;
}

/// 发起语音通话，聊天页和通话页共用。通话页面关闭后返回 true；没有发起时返回 false。
/// 对方公钥变更、麦克风权限等在 CallService.makeCall 里检查，由通话页面提示。
Future<bool> startVoiceCall(
  BuildContext context,
  AppText text, {
  required int contactId,
  required String contactName,
  String? contactAvatar,
}) async {
  if (!DesktopCaps.calls || blockedByReadOnly(context, text)) return false;
  await Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => CallScreen(
        contactId: contactId,
        contactName: contactName,
        contactAvatar: contactAvatar,
        isOutgoing: true,
      ),
    ),
  );
  return true;
}
