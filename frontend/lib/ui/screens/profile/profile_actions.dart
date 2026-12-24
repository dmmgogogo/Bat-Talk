// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../platform/desktop_caps.dart';
import '../../../providers/user_provider.dart';
import '../../../utils/dialogs.dart';
import '../call/phone_call.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_dialogs.dart';

/// 隐藏手机号中间 4 位。
String maskPhoneNumber(String phone) => phone.length == 11
    ? '${phone.substring(0, 3)}****${phone.substring(7)}'
    : phone;

/// 设置主页和「我的资料」页共用的操作：换头像、改昵称。
mixin ProfileActions<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  final ImagePicker _imagePicker = ImagePicker();

  AppText get _text => AppText(ref.read(appLanguageProvider));

  /// 电脑没有拍照，直接打开选图片；手机先选来源。
  Future<void> changeAvatar() async {
    final text = _text;
    final source = DesktopCaps.camera
        ? await showSettingsActionSheet<ImageSource>(
            context,
            actions: [
              (text.t('take_photo'), ImageSource.camera),
              (text.t('pick_from_gallery'), ImageSource.gallery),
            ],
            cancelText: text.t('cancel'),
          )
        : ImageSource.gallery;
    if (source == null || !mounted) return;
    if (source == ImageSource.camera && refuseCameraInCall(context)) return;
    final file = await _imagePicker.pickImage(
      source: source,
      maxWidth: 1024,
      maxHeight: 1024,
      imageQuality: 85,
    );
    if (file == null || !mounted) return;
    await _save(
      () => ref.read(userProfileProvider.notifier).updateAvatarFile(file),
      loading: text.t('uploading_avatar'),
      done: text.t('avatar_updated'),
      failed: text.t('upload_failed'),
    );
  }

  Future<void> editNickname(String current) async {
    final text = _text;
    final result = await showSettingsInput(
      context,
      title: text.t('edit_nickname'),
      initial: current,
      placeholder: text.t('nickname_hint'),
      maxLength: 50,
      confirmText: text.t('save'),
      cancelText: text.t('cancel'),
    );
    if (result == null || !mounted) return;
    await _save(
      () =>
          ref.read(userProfileProvider.notifier).updateProfile(nickname: result),
      loading: text.t('saving'),
      done: text.t('nickname_updated'),
      failed: text.t('update_failed'),
    );
  }

  Future<void> _save(
    Future<void> Function() action, {
    required String loading,
    required String done,
    required String failed,
  }) async {
    final closeLoading = showLoadingDialog(context, message: loading);
    try {
      await action();
      closeLoading();
      if (mounted) showSnackBar(context, done, kind: ToastKind.success);
    } catch (e) {
      closeLoading();
      if (mounted) showErrorToast(context, failed, e);
    }
  }
}
