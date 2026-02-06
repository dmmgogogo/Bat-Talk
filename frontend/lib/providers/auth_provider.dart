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

/// 用户 ID Provider
final userIdProvider = Provider<int?>((ref) {
  return ref.watch(authServiceProvider).getCurrentUserId();
});
