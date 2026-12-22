import 'package:flutter/material.dart';
import 'package:hive/hive.dart';

import '../../../config/app_config.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_text.dart';

const _introKey = 'call_camera_intro_confirmed';

/// 第一次开摄像头之前的说明（docs/calls-video-desktop-plan.md 6.1），确认后不再弹。
/// 返回 false 时不能去开摄像头：系统权限框要在用户确认之后才出现。
Future<bool> confirmCameraIntro(BuildContext context, AppText text) async {
  final settings = Hive.box(AppConfig.settingsBox);
  if (settings.get(_introKey) == true) return true;
  final confirmed = await showConfirmDialog(
    context,
    text.t('call_camera_intro_title'),
    text.t('call_camera_intro_body'),
    confirmText: text.t('call_camera_intro_confirm'),
    cancelText: text.t('cancel'),
  );
  if (confirmed != true) return false;
  await settings.put(_introKey, true);
  return true;
}
