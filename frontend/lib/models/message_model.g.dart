// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'message_model.dart';

// **************************************************************************
// TypeAdapterGenerator
// **************************************************************************

class MessageAdapter extends TypeAdapter<Message> {
  @override
  final int typeId = 2;

  @override
  Message read(BinaryReader reader) {
    final numOfFields = reader.readByte();
    final fields = <int, dynamic>{
      for (int i = 0; i < numOfFields; i++) reader.readByte(): reader.read(),
    };
    return Message(
      id: fields[0] as int,
      messageKey: fields[1] as String,
      senderUserId: fields[2] as int,
      senderDeviceId: fields[3] as String,
      encryptedContent: fields[4] as String,
      messageType: fields[5] as int,
      isPreKeyMessage: fields[6] as bool,
      sentAt: fields[7] as int,
      deliveredAt: fields[8] as int?,
      readAt: fields[9] as int?,
      decryptedContent: fields[10] as String?,
    );
  }

  @override
  void write(BinaryWriter writer, Message obj) {
    writer
      ..writeByte(11)
      ..writeByte(0)
      ..write(obj.id)
      ..writeByte(1)
      ..write(obj.messageKey)
      ..writeByte(2)
      ..write(obj.senderUserId)
      ..writeByte(3)
      ..write(obj.senderDeviceId)
      ..writeByte(4)
      ..write(obj.encryptedContent)
      ..writeByte(5)
      ..write(obj.messageType)
      ..writeByte(6)
      ..write(obj.isPreKeyMessage)
      ..writeByte(7)
      ..write(obj.sentAt)
      ..writeByte(8)
      ..write(obj.deliveredAt)
      ..writeByte(9)
      ..write(obj.readAt)
      ..writeByte(10)
      ..write(obj.decryptedContent);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MessageAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}
