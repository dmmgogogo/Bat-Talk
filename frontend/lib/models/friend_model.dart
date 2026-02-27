import '../utils/json_utils.dart';

/// 好友状态枚举
enum FriendStatus {
  pending, // 等待确认
  accepted, // 已接受
  rejected, // 已拒绝
  blocked, // 已屏蔽
  deleted, // 已删除
}

extension FriendStatusExtension on FriendStatus {
  String get name {
    switch (this) {
      case FriendStatus.pending:
        return 'pending';
      case FriendStatus.accepted:
        return 'accepted';
      case FriendStatus.rejected:
        return 'rejected';
      case FriendStatus.blocked:
        return 'blocked';
      case FriendStatus.deleted:
        return 'deleted';
    }
  }

  String get displayName {
    switch (this) {
      case FriendStatus.pending:
        return '待确认';
      case FriendStatus.accepted:
        return '已添加';
      case FriendStatus.rejected:
        return '已拒绝';
      case FriendStatus.blocked:
        return '已屏蔽';
      case FriendStatus.deleted:
        return '已删除';
    }
  }

  static FriendStatus fromString(String status) {
    switch (status.toLowerCase()) {
      case 'pending':
        return FriendStatus.pending;
      case 'accepted':
        return FriendStatus.accepted;
      case 'rejected':
        return FriendStatus.rejected;
      case 'blocked':
        return FriendStatus.blocked;
      case 'deleted':
        return FriendStatus.deleted;
      default:
        return FriendStatus.pending;
    }
  }
}

/// 好友信息模型
class Friend {
  final int userId;
  final String username;
  final String? nickname;
  final String? avatar;
  final FriendStatus status;
  final bool isInitiator;
  final String? message;
  final DateTime createdAt;
  final DateTime? lastSeenAt;

  Friend({
    required this.userId,
    required this.username,
    this.nickname,
    this.avatar,
    required this.status,
    required this.isInitiator,
    this.message,
    required this.createdAt,
    this.lastSeenAt,
  });

  factory Friend.fromJson(Map<String, dynamic> json) {
    final lastSeenTs = JsonUtils.getInt(json, 'last_seen_at');
    return Friend(
      userId: JsonUtils.getInt(json, 'user_id'),
      username: JsonUtils.getString(json, 'username', defaultValue: 'unknown'),
      nickname: JsonUtils.getStringOrNull(json, 'nickname'),
      avatar: JsonUtils.getStringOrNull(json, 'avatar'),
      status: FriendStatusExtension.fromString(
        JsonUtils.getString(json, 'status', defaultValue: 'pending'),
      ),
      isInitiator: JsonUtils.getBool(json, 'is_initiator'),
      message: JsonUtils.getStringOrNull(json, 'message'),
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        JsonUtils.getInt(json, 'created_at') * 1000,
      ),
      lastSeenAt: lastSeenTs > 0
          ? DateTime.fromMillisecondsSinceEpoch(lastSeenTs * 1000)
          : null,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'user_id': userId,
      'username': username,
      'nickname': nickname,
      'avatar': avatar,
      'status': status.name,
      'is_initiator': isInitiator,
      'message': message,
      'created_at': createdAt.millisecondsSinceEpoch ~/ 1000,
      'last_seen_at': lastSeenAt != null
          ? lastSeenAt!.millisecondsSinceEpoch ~/ 1000
          : 0,
    };
  }

  String get displayName => nickname?.isNotEmpty == true ? nickname! : username;
}
