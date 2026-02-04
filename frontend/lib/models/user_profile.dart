import 'package:secure_chat/utils/json_utils.dart';

class UserProfile {
  final int userId;
  final String username;
  final String nickname;
  final String avatarUrl;
  final String phoneNumber;
  final int createdAt;
  final int lastLoginAt;

  UserProfile({
    required this.userId,
    required this.username,
    required this.nickname,
    required this.avatarUrl,
    required this.phoneNumber,
    required this.createdAt,
    required this.lastLoginAt,
  });

  factory UserProfile.fromJson(Map<String, dynamic> json) {
    return UserProfile(
      userId: JsonUtils.getInt(json, 'user_id'),
      username: JsonUtils.getString(json, 'username', defaultValue: 'unknown'),
      nickname: JsonUtils.getString(json, 'nickname'),
      avatarUrl: JsonUtils.getString(json, 'avatar_url'),
      phoneNumber: JsonUtils.getString(json, 'phone_number'),
      createdAt: JsonUtils.getInt(json, 'created_at'),
      lastLoginAt: JsonUtils.getInt(json, 'last_login_at'),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'user_id': userId,
      'username': username,
      'nickname': nickname,
      'avatar_url': avatarUrl,
      'phone_number': phoneNumber,
      'created_at': createdAt,
      'last_login_at': lastLoginAt,
    };
  }

  /// 显示名称（昵称优先，否则用户名）
  String get displayName => nickname.isNotEmpty ? nickname : username;
}
