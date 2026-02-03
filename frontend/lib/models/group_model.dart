/// 群组角色枚举
enum GroupRole {
  owner,   // 群主
  admin,   // 管理员
  member,  // 普通成员
}

extension GroupRoleExtension on GroupRole {
  String get name {
    switch (this) {
      case GroupRole.owner:
        return 'owner';
      case GroupRole.admin:
        return 'admin';
      case GroupRole.member:
        return 'member';
    }
  }

  String get displayName {
    switch (this) {
      case GroupRole.owner:
        return '群主';
      case GroupRole.admin:
        return '管理员';
      case GroupRole.member:
        return '成员';
    }
  }

  static GroupRole fromString(String role) {
    switch (role.toLowerCase()) {
      case 'owner':
        return GroupRole.owner;
      case 'admin':
        return GroupRole.admin;
      case 'member':
        return GroupRole.member;
      default:
        return GroupRole.member;
    }
  }
}

/// 群组信息模型
class Group {
  final int id;
  final String groupName;
  final String? description;
  final String? avatar;
  final int ownerId;
  final int memberCount;
  final int maxMembers;
  final bool isPrivate;
  final String? inviteCode;
  final GroupRole? myRole;       // 当前用户的角色
  final bool? isMuted;           // 当前用户是否被禁言
  final int? unreadCount;        // 未读消息数
  final DateTime createdAt;

  Group({
    required this.id,
    required this.groupName,
    this.description,
    this.avatar,
    required this.ownerId,
    required this.memberCount,
    required this.maxMembers,
    required this.isPrivate,
    this.inviteCode,
    this.myRole,
    this.isMuted,
    this.unreadCount,
    required this.createdAt,
  });

  factory Group.fromJson(Map<String, dynamic> json) {
    return Group(
      id: json['id'] as int,
      groupName: json['group_name'] as String,
      description: json['description'] as String?,
      avatar: json['avatar'] as String?,
      ownerId: json['owner_id'] as int,
      memberCount: json['member_count'] as int,
      maxMembers: json['max_members'] as int,
      isPrivate: json['is_private'] as bool,
      inviteCode: json['invite_code'] as String?,
      myRole: json['my_role'] != null 
          ? GroupRoleExtension.fromString(json['my_role'] as String)
          : null,
      isMuted: json['is_muted'] as bool?,
      unreadCount: json['unread_count'] as int?,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        (json['created_at'] as int) * 1000,
      ),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'group_name': groupName,
      'description': description,
      'avatar': avatar,
      'owner_id': ownerId,
      'member_count': memberCount,
      'max_members': maxMembers,
      'is_private': isPrivate,
      'invite_code': inviteCode,
      'my_role': myRole?.name,
      'is_muted': isMuted,
      'unread_count': unreadCount,
      'created_at': createdAt.millisecondsSinceEpoch ~/ 1000,
    };
  }
}

/// 群组成员信息模型
class GroupMember {
  final int userId;
  final String username;
  final String? nickname;  // 群昵称
  final String? avatar;
  final GroupRole role;
  final DateTime joinedAt;
  final DateTime? mutedUntil;  // 禁言截止时间
  final bool isMuted;

  GroupMember({
    required this.userId,
    required this.username,
    this.nickname,
    this.avatar,
    required this.role,
    required this.joinedAt,
    this.mutedUntil,
    required this.isMuted,
  });

  factory GroupMember.fromJson(Map<String, dynamic> json) {
    return GroupMember(
      userId: json['user_id'] as int,
      username: json['username'] as String,
      nickname: json['nickname'] as String?,
      avatar: json['avatar'] as String?,
      role: GroupRoleExtension.fromString(json['role'] as String),
      joinedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['joined_at'] as int) * 1000,
      ),
      mutedUntil: json['muted_until'] != null
          ? DateTime.fromMillisecondsSinceEpoch(
              (json['muted_until'] as int) * 1000,
            )
          : null,
      isMuted: json['is_muted'] as bool,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'user_id': userId,
      'username': username,
      'nickname': nickname,
      'avatar': avatar,
      'role': role.name,
      'joined_at': joinedAt.millisecondsSinceEpoch ~/ 1000,
      'muted_until': mutedUntil?.millisecondsSinceEpoch ?? 1000,
      'is_muted': isMuted,
    };
  }

  /// 显示名称（群昵称优先，否则用户名）
  String get displayName => nickname?.isNotEmpty == true ? nickname! : username;
}

/// 群组消息模型
class GroupMessage {
  final int id;
  final int groupId;
  final int fromUserId;
  final String fromUsername;
  final int messageType;
  final String ciphertext;
  final String messageKey;
  final String? encryptedMetadata;
  final bool isRecalled;
  final int? readCount;
  final DateTime sentAt;

  GroupMessage({
    required this.id,
    required this.groupId,
    required this.fromUserId,
    required this.fromUsername,
    required this.messageType,
    required this.ciphertext,
    required this.messageKey,
    this.encryptedMetadata,
    required this.isRecalled,
    this.readCount,
    required this.sentAt,
  });

  factory GroupMessage.fromJson(Map<String, dynamic> json) {
    return GroupMessage(
      id: json['id'] as int,
      groupId: json['group_id'] as int,
      fromUserId: json['from_user_id'] as int,
      fromUsername: json['from_username'] as String,
      messageType: json['message_type'] as int,
      ciphertext: json['ciphertext'] as String,
      messageKey: json['message_key'] as String,
      encryptedMetadata: json['encrypted_metadata'] as String?,
      isRecalled: json['is_recalled'] as bool,
      readCount: json['read_count'] as int?,
      sentAt: DateTime.fromMillisecondsSinceEpoch(
        (json['sent_at'] as int) * 1000,
      ),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'group_id': groupId,
      'from_user_id': fromUserId,
      'from_username': fromUsername,
      'message_type': messageType,
      'ciphertext': ciphertext,
      'message_key': messageKey,
      'encrypted_metadata': encryptedMetadata,
      'is_recalled': isRecalled,
      'read_count': readCount,
      'sent_at': sentAt.millisecondsSinceEpoch ~/ 1000,
    };
  }
}
