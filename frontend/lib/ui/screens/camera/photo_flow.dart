// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';
import 'package:permission_handler/permission_handler.dart' as permissions;

import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/photo_outbox_provider.dart';
import '../../../services/call_service.dart';
import '../../../services/photo_capture.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../utils/dialogs.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../chat/chat_screen.dart';
import '../groups/group_chat_screen.dart';
import 'photo_preview_screen.dart';

const _introKey = 'photo_camera_intro_confirmed';

/// 有电话（包括正在响铃的）时摄像头和音频都归通话用。
@visibleForTesting
bool Function() photoCallActive =
    () => CallService().state != CallState.idle;

@visibleForTesting
Future<bool> Function() openPhotoSettings = permissions.openAppSettings;

bool _busy = false;

/// 聊天列表右上角的拍照：拍照、预览、选人，然后在后台发送。
Future<void> startPhotoFlow(BuildContext context, WidgetRef ref) async {
  // 连点两下时系统相机只能开一个。只管到拍完，之后有预览页盖着
  if (_busy) return;
  _busy = true;
  final CapturedPhoto? photo;
  try {
    final text = AppText(ref.read(appLanguageProvider));
    if (_refused(context, text) || !await _confirmIntro(context, text)) return;
    if (!context.mounted) return;
    photo = await takePhoto(context, text);
  } finally {
    _busy = false;
  }
  if (photo == null) return;
  if (!context.mounted) return photo.delete();
  await _previewAndSend(context, ref, photo);
}

/// 进入聊天列表时调用：安卓拍照途中应用被系统回收过的，接着预览那一张。
Future<void> resumePhotoFlow(BuildContext context, WidgetRef ref) async {
  if (!DesktopCaps.camera) return;
  final outbox = ref.read(photoOutboxProvider.notifier)..dropStale();
  // 清理上次的照片时要看名单，名单先读出来
  await outbox.restore();
  final photo =
      await PhotoCapture.recover(SignalProtocolService().currentUserId);
  if (photo == null) return;
  if (!context.mounted || _busy) return photo.delete();
  await _previewAndSend(context, ref, photo);
}

bool _refused(BuildContext context, AppText text) {
  final reason = SignalProtocolService().identityReadOnly
      ? 'identity_read_only'
      : photoCallActive()
          ? 'photo_in_call'
          : null;
  if (reason == null) return false;
  showSnackBar(context, text.t(reason));
  return true;
}

/// 第一次用之前说明为什么要摄像头，确认后才出现系统的权限框。
Future<bool> _confirmIntro(BuildContext context, AppText text) async {
  final settings = Hive.box(AppConfig.settingsBox);
  if (settings.get(_introKey) == true) return true;
  final confirmed = await showConfirmDialog(
    context,
    text.t('photo_intro_title'),
    text.t('photo_intro_body'),
    confirmText: text.t('photo_intro_confirm'),
    cancelText: text.t('cancel'),
  );
  if (confirmed != true) return false;
  await settings.put(_introKey, true);
  return true;
}

/// 打开相机，拍不了时在这里提示。取消或拍不了返回 null。预览页的重拍也走这里。
Future<CapturedPhoto?> takePhoto(BuildContext context, AppText text) async {
  final userId = SignalProtocolService().currentUserId;
  // 看说明的时候可能来了电话
  if (userId == null || _refused(context, text)) return null;
  try {
    return await PhotoCapture.take(userId);
  } on CameraException catch (e) {
    if (!context.mounted) return null;
    switch (e.problem) {
      case CameraProblem.denied:
        final open = await showConfirmDialog(
          context,
          text.t('take_photo'),
          text.t('call_camera_denied'),
          confirmText: text.t('call_open_settings'),
          cancelText: text.t('cancel'),
        );
        if (open == true) await openPhotoSettings();
      case CameraProblem.restricted:
        showSnackBar(context, text.t('photo_restricted'),
            kind: ToastKind.error);
      case CameraProblem.notFound:
        showSnackBar(context, text.t('call_camera_not_found'),
            kind: ToastKind.error);
      case CameraProblem.failed:
        showSnackBar(context, text.t('photo_take_failed'),
            kind: ToastKind.error);
    }
    return null;
  }
}

Future<void> _previewAndSend(
    BuildContext context, WidgetRef ref, CapturedPhoto photo) async {
  // 拍照时来了电话：预览页不能盖住通话画面，等电话结束
  while (photoCallActive()) {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (!context.mounted) return photo.delete();
  }
  final result = await Navigator.of(context).push(
      MaterialPageRoute<PhotoPreviewResult>(
          fullscreenDialog: true,
          builder: (_) => PhotoPreviewScreen(photo: photo)));
  // 没有选人就关掉的，预览页自己删照片
  if (result == null) return;
  if (!context.mounted) return result.photo.delete();
  ref
      .read(photoOutboxProvider.notifier)
      .send(result.photo, result.caption, result.recipients);
  if (result.recipients.length > 1) {
    showSnackBar(
        context,
        AppText(ref.read(appLanguageProvider))
            .t('photo_sending_many')
            .replaceAll('{count}', '${result.recipients.length}'));
    return;
  }
  final (:target, :name, :avatar) = result.recipients.single;
  final conversationId =
      target.isGroup ? null : ref.read(loadedConversationsProvider)?[target.id]?.id;
  // 不等聊天页关掉，这期间要能再拍
  openChatRoute<void>(
    context,
    target: target,
    builder: (_) => target.isGroup
        ? GroupChatScreen(groupId: target.id)
        : ChatScreen(
            conversationId: conversationId,
            contactId: target.id,
            contactName: name!,
            contactAvatar: avatar,
          ),
  );
}
