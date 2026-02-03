class User {
  final int id;
  final String phoneNumber;
  final String username;
  final String? avatarUrl;
  final String status;
  final String? signature;
  final DateTime createdAt;

  User({
    required this.id,
    required this.phoneNumber,
    required this.username,
    this.avatarUrl,
    required this.status,
    this.signature,
    required this.createdAt,
  });

  factory User.fromJson(Map<String, dynamic> json) {
    return User(
      id: json['id'],
      phoneNumber: json['phone_number'],
      username: json['username'],
      avatarUrl: json['avatar_url'],
      status: json['status'] ?? 'offline',
      signature: json['signature'],
      createdAt: DateTime.parse(json['created_at']),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'phone_number': phoneNumber,
      'username': username,
      'avatar_url': avatarUrl,
      'status': status,
      'signature': signature,
      'created_at': createdAt.toIso8601String(),
    };
  }
}

class LoginResponse {
  final int userId;
  final String token;
  final String refreshToken;
  final int expiresIn;

  LoginResponse({
    required this.userId,
    required this.token,
    required this.refreshToken,
    required this.expiresIn,
  });

  factory LoginResponse.fromJson(Map<String, dynamic> json) {
    return LoginResponse(
      userId: json['user_id'],
      token: json['token'],
      refreshToken: json['refresh_token'],
      expiresIn: json['expires_in'],
    );
  }
}
