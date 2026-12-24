// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import '../utils/json_utils.dart';

/// 群组角色枚举
enum GroupRole {
  owner, // 群主
  admin, // 管理员
  member, // 普通成员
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

  /// 界面上的叫法，AppText 的键。
  String get labelKey {
    switch (this) {
      case GroupRole.owner:
        return 'group_role_owner';
      case GroupRole.admin:
        return 'group_role_admin';
      case GroupRole.member:
        return 'group_role_member';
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
/// 群成员上限（含自己），和服务端的 social.GroupMaxMembers 一致。
const int groupMaxMembers = 500;

class Group {
  final int id;
  final String groupName;
  final String? description;
  final String? avatar;
  final int ownerId;
  final int memberCount;
  final int maxMembers;
  final bool isPrivate;
  final GroupRole? myRole; // 当前用户的角色
  final bool? isMuted; // 当前用户是否被禁言
  final int? unreadCount; // 未读消息数
  final DateTime createdAt;
  final DateTime? lastMessageAt; // 最后一条聊天消息时间（无消息为 null），群列表按它排活跃度

  Group({
    required this.id,
    required this.groupName,
    this.description,
    this.avatar,
    required this.ownerId,
    required this.memberCount,
    required this.maxMembers,
    required this.isPrivate,
    this.myRole,
    this.isMuted,
    this.unreadCount,
    required this.createdAt,
    this.lastMessageAt,
  });

  Group copyWith({int? unreadCount}) {
    return Group(
      id: id,
      groupName: groupName,
      description: description,
      avatar: avatar,
      ownerId: ownerId,
      memberCount: memberCount,
      maxMembers: maxMembers,
      isPrivate: isPrivate,
      myRole: myRole,
      isMuted: isMuted,
      unreadCount: unreadCount ?? this.unreadCount,
      createdAt: createdAt,
      lastMessageAt: lastMessageAt,
    );
  }

  factory Group.fromJson(Map<String, dynamic> json) {
    final createdAtRaw = json['created_at'];
    final createdAt = _parseDateTime(createdAtRaw);

    return Group(
      id: JsonUtils.getInt(json, 'id'),
      groupName: JsonUtils.getString(json, 'group_name', defaultValue: '未命名群组'),
      description: JsonUtils.getStringOrNull(json, 'description'),
      avatar: JsonUtils.getStringOrNull(json, 'avatar'),
      ownerId: JsonUtils.getInt(json, 'owner_id'),
      memberCount: JsonUtils.getInt(json, 'member_count', defaultValue: 1),
      maxMembers: JsonUtils.getInt(json, 'max_members', defaultValue: 500),
      isPrivate: JsonUtils.getBool(json, 'is_private'),
      myRole: json['my_role'] != null
          ? GroupRoleExtension.fromString(json['my_role'] as String)
          : null,
      isMuted: json['is_muted'] as bool?,
      unreadCount: JsonUtils.getIntOrNull(json, 'unread_count'),
      createdAt: createdAt,
      // 解析不了就当没有，不能像 created_at 那样回退成「现在」，否则该群会被顶到最上面
      lastMessageAt: json['last_message_at'] is String
          ? DateTime.tryParse(json['last_message_at'] as String)?.toLocal()
          : null,
    );
  }

  static DateTime _parseDateTime(dynamic value) {
    if (value == null) return DateTime.now();
    if (value is int) {
      // 兼容秒级时间戳
      return DateTime.fromMillisecondsSinceEpoch(value * 1000);
    }
    if (value is String && value.isNotEmpty) {
      // 兼容后端返回的 RFC3339 字符串
      return DateTime.tryParse(value)?.toLocal() ?? DateTime.now();
    }
    return DateTime.now();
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
  final String? nickname; // 群昵称
  final String _displayName; // 后端计算：群昵称 > 全局昵称 > username
  final String? avatar;
  final GroupRole role;
  final DateTime joinedAt;
  final DateTime? mutedUntil; // 禁言截止时间
  final bool isMuted;

  GroupMember({
    required this.userId,
    required this.username,
    this.nickname,
    required String displayName,
    this.avatar,
    required this.role,
    required this.joinedAt,
    this.mutedUntil,
    required this.isMuted,
  }) : _displayName = displayName;

  factory GroupMember.fromJson(Map<String, dynamic> json) {
    final joinedAt = _parseDateTime(json['joined_at']);
    final mutedUntil = _parseNullableDateTime(json['muted_until']);
    final isMutedByTime =
        mutedUntil != null && mutedUntil.isAfter(DateTime.now());
    final username = JsonUtils.getString(json, 'username', defaultValue: '未知用户');

    return GroupMember(
      userId: JsonUtils.getInt(json, 'user_id'),
      username: username,
      nickname: JsonUtils.getStringOrNull(json, 'nickname'),
      displayName: JsonUtils.getString(json, 'display_name', defaultValue: username),
      avatar: JsonUtils.getStringOrNull(json, 'avatar') ??
          JsonUtils.getStringOrNull(json, 'avatar_url'),
      role: GroupRoleExtension.fromString(
        JsonUtils.getString(json, 'role', defaultValue: 'member'),
      ),
      joinedAt: joinedAt,
      mutedUntil: mutedUntil,
      isMuted: JsonUtils.getBool(json, 'is_muted', defaultValue: isMutedByTime),
    );
  }

  static DateTime _parseDateTime(dynamic value) {
    if (value == null) return DateTime.now();
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value * 1000);
    if (value is String && value.isNotEmpty) {
      return DateTime.tryParse(value)?.toLocal() ?? DateTime.now();
    }
    return DateTime.now();
  }

  static DateTime? _parseNullableDateTime(dynamic value) {
    if (value == null) return null;
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value * 1000);
    if (value is String && value.isNotEmpty) {
      return DateTime.tryParse(value)?.toLocal();
    }
    return null;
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

  /// 显示名称（后端计算：群昵称 > 全局昵称 > username）
  String get displayName => _displayName;
}

/// 群组消息模型
class GroupMessage {
  final int id;
  final int groupId;
  final int fromUserId;
  final String fromUsername;
  final String? fromDisplayName;
  final int messageType;
  final String ciphertext;
  final String messageKey;
  final String? encryptedMetadata;
  final bool isRecalled;
  final int? readCount;
  final DateTime sentAt;
  /// 系统通知文本（非 null 时此条消息为系统提示，不解密、不显示气泡）
  final String? systemNotice;

  GroupMessage({
    required this.id,
    required this.groupId,
    required this.fromUserId,
    required this.fromUsername,
    this.fromDisplayName,
    required this.messageType,
    required this.ciphertext,
    required this.messageKey,
    this.encryptedMetadata,
    required this.isRecalled,
    this.readCount,
    required this.sentAt,
    this.systemNotice,
  });

  bool get isSystemNotice => systemNotice != null;

  /// 发送者显示名（群昵称 > 全局昵称 > username）
  String get senderName =>
      fromDisplayName?.isNotEmpty == true ? fromDisplayName! : fromUsername;

  factory GroupMessage.fromJson(Map<String, dynamic> json) {
    return GroupMessage(
      id: JsonUtils.getInt(json, 'id'),
      groupId: JsonUtils.getInt(json, 'group_id'),
      fromUserId: JsonUtils.getInt(json, 'from_user_id'),
      fromUsername: JsonUtils.getString(json, 'from_username', defaultValue: '未知用户'),
      fromDisplayName: JsonUtils.getStringOrNull(json, 'from_display_name'),
      messageType: JsonUtils.getInt(json, 'message_type', defaultValue: 1),
      ciphertext: JsonUtils.getString(json, 'ciphertext', defaultValue: ''),
      messageKey: JsonUtils.getString(json, 'message_key', defaultValue: ''),
      encryptedMetadata: JsonUtils.getStringOrNull(json, 'encrypted_metadata'),
      isRecalled: JsonUtils.getBool(json, 'is_recalled'),
      readCount: JsonUtils.getIntOrNull(json, 'read_count'),
      sentAt: _parseDateTime(json['sent_at']),
      systemNotice: JsonUtils.getStringOrNull(json, 'system_notice'),
    );
  }

  static DateTime _parseDateTime(dynamic value) {
    if (value == null) return DateTime.now();
    if (value is int) return JsonUtils.dateFromSeconds(value);
    if (value is String && value.isNotEmpty) {
      return DateTime.tryParse(value)?.toLocal() ?? DateTime.now();
    }
    return DateTime.now();
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'group_id': groupId,
      'from_user_id': fromUserId,
      'from_username': fromUsername,
      'from_display_name': fromDisplayName,
      'message_type': messageType,
      'ciphertext': ciphertext,
      'message_key': messageKey,
      'encrypted_metadata': encryptedMetadata,
      'is_recalled': isRecalled,
      'read_count': readCount,
      'sent_at': sentAt.millisecondsSinceEpoch ~/ 1000,
      if (systemNotice != null) 'system_notice': systemNotice,
    };
  }
}
