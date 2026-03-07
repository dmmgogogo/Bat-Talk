import '../utils/json_utils.dart';

class UserProfile {
  final int userId;
  final String username;
  final String nickname;
  final String emojiStatus;
  final String avatarUrl;
  final String phoneNumber;
  final int createdAt;
  final int lastLoginAt;
  final int vip;
  final double supportTotalAmount;
  final int supportLevel;
  final bool notificationPreview;

  UserProfile({
    required this.userId,
    required this.username,
    required this.nickname,
    this.emojiStatus = '',
    required this.avatarUrl,
    required this.phoneNumber,
    required this.createdAt,
    required this.lastLoginAt,
    this.vip = 0,
    this.supportTotalAmount = 0,
    this.supportLevel = 0,
    this.notificationPreview = true,
  });

  factory UserProfile.fromJson(Map<String, dynamic> json) {
    return UserProfile(
      userId: JsonUtils.getInt(json, 'user_id'),
      username: JsonUtils.getString(json, 'username', defaultValue: 'unknown'),
      nickname: JsonUtils.getString(json, 'nickname'),
      emojiStatus: JsonUtils.getString(json, 'emoji_status'),
      avatarUrl: JsonUtils.getString(json, 'avatar_url'),
      phoneNumber: JsonUtils.getString(json, 'phone_number'),
      createdAt: JsonUtils.getInt(json, 'created_at'),
      lastLoginAt: JsonUtils.getInt(json, 'last_login_at'),
      vip: JsonUtils.getInt(json, 'vip', defaultValue: 0),
      supportTotalAmount:
          JsonUtils.getDouble(json, 'support_total_amount', defaultValue: 0),
      supportLevel: JsonUtils.getInt(json, 'support_level', defaultValue: 0),
      notificationPreview:
          JsonUtils.getBool(json, 'notification_preview', defaultValue: true),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'user_id': userId,
      'username': username,
      'nickname': nickname,
      'emoji_status': emojiStatus,
      'avatar_url': avatarUrl,
      'phone_number': phoneNumber,
      'created_at': createdAt,
      'last_login_at': lastLoginAt,
      'vip': vip,
      'support_total_amount': supportTotalAmount,
      'support_level': supportLevel,
      'notification_preview': notificationPreview,
    };
  }

  /// 显示名称（昵称优先，否则用户名）
  String get displayName => nickname.isNotEmpty ? nickname : username;

  bool get isSupporter => supportTotalAmount > 0 || vip > 0;
}
