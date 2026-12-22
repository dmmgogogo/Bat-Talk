import 'dart:async';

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
  final UserService _userService;
  bool _hidingPushSender = false;

  UserProfileNotifier({UserService? service})
      : _userService = service ?? UserService(),
        super(const AsyncValue.data(null));

  /// 加载用户信息
  Future<void> loadProfile() async {
    state = const AsyncValue.loading();
    try {
      final response = await _userService.getProfile();
      final profile = UserProfile.fromJson(response);
      state = AsyncValue.data(profile);
      if (response['notification_preview'] == true) {
        unawaited(_hidePushSender());
      }
    } catch (e, stack) {
      state = AsyncValue.error(e, stack);
    }
  }

  /// 推送里不显示发送者，固定关闭、不再提供开关。服务器上这一项默认是开的，所以读到
  /// 开着就关掉一次；失败不提示，下次加载资料时再试。
  Future<void> _hidePushSender() async {
    if (_hidingPushSender) return;
    _hidingPushSender = true;
    try {
      await _userService.hidePushSender();
    } catch (_) {
    } finally {
      _hidingPushSender = false;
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
