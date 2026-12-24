// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:hive/hive.dart';

import '../../../config/app_config.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_text.dart';

const _introKey = 'call_camera_intro_confirmed';

/// 第一次开摄像头之前的说明（docs/calls-video-desktop-plan.md 6.1），确认后不再弹。
/// 返回 false 时不能去开摄像头：系统权限框要在用户确认之后才出现。
/// 通话中传 [closeOn]，通话结束时说明跟着关掉。
Future<bool> confirmCameraIntro(BuildContext context, AppText text,
    {Future<void>? closeOn}) async {
  final settings = Hive.box(AppConfig.settingsBox);
  if (settings.get(_introKey) == true) return true;
  final confirmed = await showConfirmDialog(
    context,
    text.t('call_camera_intro_title'),
    text.t('call_camera_intro_body'),
    confirmText: text.t('call_camera_intro_confirm'),
    cancelText: text.t('cancel'),
    closeOn: closeOn,
  );
  if (confirmed != true) return false;
  await settings.put(_introKey, true);
  return true;
}
