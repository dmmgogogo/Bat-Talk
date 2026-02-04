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
    // 处理空字符串转null
    final nickname = json['nickname'];
    final avatarUrl = json['avatar_url'];
    
    return UserProfile(
      userId: json['user_id'] as int,
      username: json['username'] as String,
      nickname: (nickname == null || nickname == '') ? '' : nickname as String,
      avatarUrl: (avatarUrl == null || avatarUrl == '') ? '' : avatarUrl as String,
      phoneNumber: json['phone_number'] as String,
      createdAt: json['created_at'] as int,
      lastLoginAt: json['last_login_at'] as int? ?? 0,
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
