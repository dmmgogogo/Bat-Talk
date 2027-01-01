// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import '../models/user_profile.dart';
import '../services/user_service.dart';

/// 用户信息状态管理
final userProfileProvider =
    StateNotifierProvider.autoDispose<UserProfileNotifier, AsyncValue<UserProfile?>>(
  (ref) => UserProfileNotifier(),
);

class UserProfileNotifier extends StateNotifier<AsyncValue<UserProfile?>> {
  final UserService _userService = UserService();

  UserProfileNotifier() : super(const AsyncValue.data(null));

  /// 加载用户信息
  Future<void> loadProfile() async {
    state = const AsyncValue.loading();
    try {
      final response = await _userService.getProfile();
      final profile = UserProfile.fromJson(response);
      state = AsyncValue.data(profile);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

  /// 更新用户信息
  Future<void> updateProfile({
    String? nickname,
    String? avatarUrl,
  }) async {
    try {
      final response = await _userService.updateProfile(
        nickname: nickname,
        avatarUrl: avatarUrl,
      );
      final profile = UserProfile.fromJson(response);
      state = AsyncValue.data(profile);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      rethrow;
    }
  }

  /// 悄悄刷新：不显示加载中，失败时保留原来的。
  Future<void> refreshQuietly() async {
    try {
      final profile = UserProfile.fromJson(await _userService.getProfile());
      if (mounted) state = AsyncValue.data(profile);
    } catch (_) {}
  }

  /// 刷新
  Future<void> refresh() => loadProfile();

  /// 上传头像并更新资料
  Future<void> updateAvatarFile(XFile file) async {
    try {
      final avatarUrl = await _userService.uploadAvatar(file);
      final response = await _userService.updateProfile(avatarUrl: avatarUrl);
      final profile = UserProfile.fromJson(response);
      state = AsyncValue.data(profile);
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
      rethrow;
    }
  }
}
