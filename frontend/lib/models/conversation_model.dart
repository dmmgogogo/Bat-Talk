// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:hive/hive.dart';
import '../utils/json_utils.dart';

part 'conversation_model.g.dart';

@HiveType(typeId: 1)
class Conversation {
  @HiveField(0)
  final int id;

  @HiveField(1)
  final int contactUserId;

  @HiveField(2)
  final String contactUsername;

  @HiveField(8)
  final String contactDisplayName;

  @HiveField(3)
  final String? contactAvatar;

  @HiveField(4)
  final String lastMessage;

  @HiveField(5)
  final int lastMessageType;

  @HiveField(6)
  final int lastActiveAt;

  @HiveField(7)
  final int unreadCount;

  /// 服务器上最后一条消息的 id，不存本机。旧后端不返回时为 0。
  final int lastMessageId;

  Conversation({
    required this.id,
    required this.contactUserId,
    required this.contactUsername,
    required this.contactDisplayName,
    this.contactAvatar,
    required this.lastMessage,
    required this.lastMessageType,
    required this.lastActiveAt,
    required this.unreadCount,
    this.lastMessageId = 0,
  });

  factory Conversation.fromJson(Map<String, dynamic> json) {
    return Conversation(
      id: JsonUtils.getInt(json, 'conversation_id'),
      contactUserId: JsonUtils.getInt(json, 'contact_user_id'),
      contactUsername: JsonUtils.getString(json, 'contact_username', defaultValue: 'unknown'),
      contactDisplayName: JsonUtils.getString(
        json,
        'contact_display_name',
        defaultValue: JsonUtils.getString(
          json,
          'contact_username',
          defaultValue: 'unknown',
        ),
      ),
      contactAvatar: JsonUtils.getStringOrNull(json, 'contact_avatar'),
      lastMessage: JsonUtils.getString(json, 'last_message'),
      lastMessageType: JsonUtils.getInt(json, 'last_message_type', defaultValue: 1),
      lastActiveAt: JsonUtils.getInt(json, 'last_active_at'),
      unreadCount: JsonUtils.getInt(json, 'unread_count'),
      lastMessageId: JsonUtils.getInt(json, 'last_message_id'),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'conversation_id': id,
      'contact_user_id': contactUserId,
      'contact_username': contactUsername,
      'contact_display_name': contactDisplayName,
      'contact_avatar': contactAvatar,
      'last_message': lastMessage,
      'last_message_type': lastMessageType,
      'last_active_at': lastActiveAt,
      'unread_count': unreadCount,
    };
  }

  Conversation copyWith({
    int? id,
    int? contactUserId,
    String? contactUsername,
    String? contactDisplayName,
    String? contactAvatar,
    String? lastMessage,
    int? lastMessageType,
    int? lastActiveAt,
    int? unreadCount,
    int? lastMessageId,
  }) {
    return Conversation(
      id: id ?? this.id,
      contactUserId: contactUserId ?? this.contactUserId,
      contactUsername: contactUsername ?? this.contactUsername,
      contactDisplayName: contactDisplayName ?? this.contactDisplayName,
      contactAvatar: contactAvatar ?? this.contactAvatar,
      lastMessage: lastMessage ?? this.lastMessage,
      lastMessageType: lastMessageType ?? this.lastMessageType,
      lastActiveAt: lastActiveAt ?? this.lastActiveAt,
      unreadCount: unreadCount ?? this.unreadCount,
      lastMessageId: lastMessageId ?? this.lastMessageId,
    );
  }
}
