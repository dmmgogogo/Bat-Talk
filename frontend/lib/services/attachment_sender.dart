// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart' show XFile;

import '../config/app_config.dart';
import '../models/message_model.dart';
import 'message_service.dart';
import 'outgoing_image.dart';
import 'signal_protocol_service.dart';

/// 发送附件的共用步骤：聊天页和拍照转发都走这里。
class AttachmentSender {
  AttachmentSender(this._messages);

  final MessageService _messages;
  final SignalProtocolService _signal = SignalProtocolService();

  /// 加密并上传，返回要端到端加密的消息正文。每次调用用新的附件密钥，
  /// 发给几个会话就调几次，不能共用。
  ///
  /// 按图片发的先去掉定位、机型、时间等；按文件发的是用户要的原文件，不改。
  Future<String> upload(XFile file,
      {required int messageType,
      void Function(int sent, int total)? onSendProgress}) async {
    Future<Map<String, dynamic>> send(XFile file) => _messages
        .uploadEncryptedFile(file, onSendProgress: onSendProgress);
    final result = messageType == AppConfig.messageTypeImage
        ? await withCleanImage(file, send)
        : await send(file);
    return jsonEncode({
      'url': result['url'],
      'name': result['name'],
      'size': result['size'],
      'file_key': result['file_key'],
      'file_iv': result['file_iv'],
    });
  }

  /// 加密并发出一条私聊消息，返回要加进列表的消息和服务器的响应。
  /// 公钥变更、身份只读由加密入口拦下。[checkAccount] 在账号变了之后抛异常。
  /// 会重发的消息要传 [mid] 和 [clientMsgId]，重发时不变，服务端据此去重。
  Future<(Message, Map<String, dynamic>)> sendPrivate({
    required int contactId,
    required String plaintext,
    required int messageType,
    required void Function() checkAccount,
    Uint8List? mid,
    String? clientMsgId,
  }) async {
    checkAccount();
    final encryptedContent = await _signal.encryptMessage(
      plaintext: plaintext,
      recipientUserId: contactId,
      messageType: messageType,
      mid: mid,
    );
    checkAccount();
    final myId = _signal.currentUserId!;
    final result = await _messages.sendMessage(
      recipientUserId: contactId,
      encryptedContent: encryptedContent,
      messageType: messageType,
      clientMsgId: clientMsgId,
    );
    final message = Message(
      id: result['message_id'],
      messageKey: result['message_key'],
      senderUserId: myId,
      senderDeviceId: AppConfig.defaultDeviceId,
      encryptedContent: encryptedContent,
      messageType: messageType,
      isPreKeyMessage: false,
      sentAt: result['sent_at'],
      decryptedContent: plaintext,
    );
    return (message, result);
  }
}
