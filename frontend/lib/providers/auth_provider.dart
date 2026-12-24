// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/user_model.dart';
import '../services/auth_service.dart';

/// 认证状态 Provider
final authServiceProvider = Provider((ref) => AuthService());

/// 当前用户 Provider
final currentUserProvider = StateProvider.autoDispose<User?>((ref) => null);

/// 登录状态 Provider
final isLoggedInProvider = Provider<bool>((ref) {
  return ref.watch(authServiceProvider).isLoggedIn();
});

/// 用户 ID Provider。autoDispose 让换账号后重新读取，否则一直是启动后第一个登录的账号，
/// 聊天页会把自己和对方的消息画反。
final userIdProvider = Provider.autoDispose<int?>((ref) {
  return ref.watch(authServiceProvider).getCurrentUserId();
});
