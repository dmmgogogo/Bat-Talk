import 'package:hive/hive.dart';

import '../utils/json_utils.dart';
part 'message_model.g.dart';

@HiveType(typeId: 2)
class Message {
  @HiveField(0)
  final int id;

  @HiveField(1)
  final String messageKey;

  @HiveField(2)
  final int senderUserId;

  @HiveField(3)
  final String senderDeviceId;

  @HiveField(4)
  final String encryptedContent;

  @HiveField(5)
  final int messageType;

  @HiveField(6)
  final bool isPreKeyMessage;

  @HiveField(7)
  final int sentAt;

  @HiveField(8)
  final int? deliveredAt;

  @HiveField(9)
  final int? readAt;

  @HiveField(10)
  final String? decryptedContent; // 解密后的内容（本地缓存）

  Message({
    required this.id,
    required this.messageKey,
    required this.senderUserId,
    required this.senderDeviceId,
    required this.encryptedContent,
    required this.messageType,
    required this.isPreKeyMessage,
    required this.sentAt,
    this.deliveredAt,
    this.readAt,
    this.decryptedContent,
  });

  factory Message.fromJson(Map<String, dynamic> json) {
    return Message(
      id: JsonUtils.getInt(json, 'message_id'),
      messageKey: JsonUtils.getString(json, 'message_key', defaultValue: ''),
      senderUserId: JsonUtils.getInt(json, 'sender_user_id'),
      senderDeviceId: JsonUtils.getString(json, 'sender_device_id', defaultValue: ''),
      encryptedContent: JsonUtils.getString(json, 'encrypted_content', defaultValue: ''),
      messageType: JsonUtils.getInt(json, 'message_type'),
      isPreKeyMessage: JsonUtils.getBool(json, 'is_prekey_message', defaultValue: false),
      sentAt: JsonUtils.getInt(json, 'sent_at'),
      deliveredAt: JsonUtils.getIntOrNull(json, 'delivered_at'),
      readAt: JsonUtils.getIntOrNull(json, 'read_at'),
      decryptedContent: JsonUtils.getStringOrNull(json, 'decrypted_content'),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'message_id': id,
      'message_key': messageKey,
      'sender_user_id': senderUserId,
      'sender_device_id': senderDeviceId,
      'encrypted_content': encryptedContent,
      'message_type': messageType,
      'is_prekey_message': isPreKeyMessage,
      'sent_at': sentAt,
      'delivered_at': deliveredAt,
      'read_at': readAt,
      if (decryptedContent != null) 'decrypted_content': decryptedContent,
    };
  }

  Message copyWith({
    int? id,
    String? messageKey,
    int? senderUserId,
    String? senderDeviceId,
    String? encryptedContent,
    int? messageType,
    bool? isPreKeyMessage,
    int? sentAt,
    int? deliveredAt,
    int? readAt,
    String? decryptedContent,
  }) {
    return Message(
      id: id ?? this.id,
      messageKey: messageKey ?? this.messageKey,
      senderUserId: senderUserId ?? this.senderUserId,
      senderDeviceId: senderDeviceId ?? this.senderDeviceId,
      encryptedContent: encryptedContent ?? this.encryptedContent,
      messageType: messageType ?? this.messageType,
      isPreKeyMessage: isPreKeyMessage ?? this.isPreKeyMessage,
      sentAt: sentAt ?? this.sentAt,
      deliveredAt: deliveredAt ?? this.deliveredAt,
      readAt: readAt ?? this.readAt,
      decryptedContent: decryptedContent ?? this.decryptedContent,
    );
  }

  bool get isDelivered => deliveredAt != null;
  bool get isRead => readAt != null;
  bool get isSent => deliveredAt == null && readAt == null;
}
