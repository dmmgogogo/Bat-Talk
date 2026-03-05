// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'conversation_model.dart';

// **************************************************************************
// TypeAdapterGenerator
// **************************************************************************

class ConversationAdapter extends TypeAdapter<Conversation> {
  @override
  final int typeId = 1;

  @override
  Conversation read(BinaryReader reader) {
    final numOfFields = reader.readByte();
    final fields = <int, dynamic>{
      for (int i = 0; i < numOfFields; i++) reader.readByte(): reader.read(),
    };
    return Conversation(
      id: fields[0] as int,
      contactUserId: fields[1] as int,
      contactUsername: fields[2] as String,
      contactDisplayName: (fields[8] as String?) ?? fields[2] as String,
      contactAvatar: fields[3] as String?,
      lastMessage: fields[4] as String,
      lastMessageType: fields[5] as int,
      lastActiveAt: fields[6] as int,
      unreadCount: fields[7] as int,
    );
  }

  @override
  void write(BinaryWriter writer, Conversation obj) {
    writer
      ..writeByte(9)
      ..writeByte(0)
      ..write(obj.id)
      ..writeByte(1)
      ..write(obj.contactUserId)
      ..writeByte(2)
      ..write(obj.contactUsername)
      ..writeByte(8)
      ..write(obj.contactDisplayName)
      ..writeByte(3)
      ..write(obj.contactAvatar)
      ..writeByte(4)
      ..write(obj.lastMessage)
      ..writeByte(5)
      ..write(obj.lastMessageType)
      ..writeByte(6)
      ..write(obj.lastActiveAt)
      ..writeByte(7)
      ..write(obj.unreadCount);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ConversationAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}
