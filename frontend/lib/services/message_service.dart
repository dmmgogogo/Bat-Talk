// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:image_picker/image_picker.dart';
import 'package:logger/logger.dart';
import '../utils/attachment_name.dart';
import '../utils/debug_log_buffer.dart';
import '../utils/exceptions.dart';
import '../utils/json_utils.dart';
import '../utils/truncate_preview.dart';
import '../config/app_config.dart';
import '../models/message_model.dart';
import '../models/conversation_model.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import 'api_service.dart';
import 'file_crypto_service.dart';
import 'message_id_ledger.dart';
import 'signal_protocol_service.dart';
import 'sync/sync_models.dart';

/// 消息服务
class MessageService {
  final ApiService _apiService = ApiService();
  final SignalProtocolService _signalService = SignalProtocolService();
  final Logger _logger = createLogger();
  static const _ledger = MessageIdLedger();
  static final MessageService _instance = MessageService._internal();

  factory MessageService() => _instance;
  MessageService._internal();

  /// 发送消息。[clientMsgId] 每条消息一个，重发同一条时不变，服务端据此去重。
  /// 成功后记为本机主动联系过对方；通话记录是通话结束后自动发的，不算。
  Future<Map<String, dynamic>> sendMessage({
    required int recipientUserId,
    required String encryptedContent,
    required int messageType,
    String? recipientDeviceId,
    bool isPreKeyMessage = false,
    String? clientMsgId,
  }) async {
    final myId = _signalService.currentUserId;
    try {
      final response = await _apiService.post(
        '/messages/send',
        data: {
          'recipient_user_id': recipientUserId,
          'recipient_device_id': recipientDeviceId ?? AppConfig.defaultDeviceId,
          'encrypted_content': encryptedContent,
          'message_type': messageType,
          'is_prekey_message': isPreKeyMessage,
          if (clientMsgId != null) 'client_msg_id': clientMsgId,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        _logger.i('消息发送成功: ${data['message_id']}');
        if (messageType != AppConfig.messageTypeCall) {
          await _signalService.contactKeys
              .markContacted([recipientUserId], asUserId: myId);
        }
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '发送失败');
      }
    } on DioException catch (e) {
      _logger.e('发送消息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 加密上传文件（E2EE）
  ///
  /// 先用 AES-256-GCM 加密文件内容，再上传密文。
  /// 上传时用随机文件名，真实文件名只在返回值里，由调用方放进加密 payload。
  /// 语音消息传 [isVoice]。类型或大小不允许时，加密前就抛 [AppException]。
  /// 返回 {"url": "...", "name": "...", "size": 12345, "file_key": "...", "file_iv": "..."}
  Future<Map<String, dynamic>> uploadEncryptedFile(
    XFile file, {
    bool isVoice = false,
    void Function(int sent, int total)? onSendProgress,
  }) async {
    try {
      _checkAttachment(file.name, await file.length());
      final bytes = await file.readAsBytes();
      final result = await compute(
        encryptBytesInIsolate,
        Uint8List.fromList(bytes),
      );

      final multipartFile = MultipartFile.fromBytes(
        result.encryptedBytes.toList(),
        filename: randomUploadFileName(extension: isVoice ? '.m4a' : '.bin'),
      );
      final formData = FormData.fromMap({'file': multipartFile});
      final response = await _apiService.upload(
        '/messages/upload',
        formData,
        onSendProgress: onSendProgress,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        _logger.i('加密文件上传成功: ${data['name']}');
        return {
          'url': data['url'],
          'name': file.name,
          'size': bytes.length,
          'file_key': result.fileKey,
          'file_iv': result.fileIv,
        };
      } else {
        throw Exception(response.data['msg'] ?? '上传失败');
      }
    } on DioException catch (e) {
      _logger.e('加密文件上传失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 加密上传原始字节数据（E2EE）- Web 端语音消息专用
  ///
  /// 返回 {"url": "...", "name": "...", "size": 12345, "file_key": "...", "file_iv": "..."}
  Future<Map<String, dynamic>> uploadEncryptedBytes({
    required List<int> bytes,
    required String filename,
    void Function(int sent, int total)? onSendProgress,
  }) async {
    try {
      _checkAttachment(filename, bytes.length);
      final result = await compute(
        encryptBytesInIsolate,
        Uint8List.fromList(bytes),
      );

      final multipartFile = MultipartFile.fromBytes(
        result.encryptedBytes.toList(),
        filename: randomUploadFileName(extension: '.wav'),
      );
      final formData = FormData.fromMap({'file': multipartFile});
      final response = await _apiService.upload(
        '/messages/upload',
        formData,
        onSendProgress: onSendProgress,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        _logger.i('加密字节上传成功: ${data['name']}');
        return {
          'url': data['url'],
          'name': filename,
          'size': bytes.length,
          'file_key': result.fileKey,
          'file_iv': result.fileIv,
        };
      } else {
        throw Exception(response.data['msg'] ?? '上传失败');
      }
    } on DioException catch (e) {
      _logger.e('加密字节上传失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 类型或大小不允许发送时抛出当前语言的提示
  void _checkAttachment(String name, int size) {
    final reason = attachmentRejectReason(name, size);
    if (reason != null) {
      throw AppException(
          AppText(AppLanguageNotifier.currentLanguage()).t(reason));
    }
  }

  /// 根据消息类型生成会话列表预览文本
  ///
  /// 对于文本消息，解密后截取前 30 字符
  /// 对于图片/文件消息，显示 [图片] / [文件] 等占位符
  static String messagePreview(String decryptedContent, int messageType) {
    final text = AppText(AppLanguageNotifier.currentLanguage());
    switch (messageType) {
      case AppConfig.messageTypeImage:
        return text.t('preview_image');
      case AppConfig.messageTypeVideo:
        return text.t('preview_video');
      case AppConfig.messageTypeFile:
        return text.t('preview_file');
      case AppConfig.messageTypeAudio:
        return text.t('preview_audio');
      case AppConfig.messageTypeCall:
        return text.t('preview_call');
      case AppConfig.messageTypeSticker:
        return text.t('preview_sticker');
      default:
        return truncatePreview(decryptedContent, 30);
    }
  }

  static const int _conversationPageSize = 100;

  /// 获取全部会话，最近活跃的在前。服务器分页返回，这里一直翻到最后一页：
  /// 界面没有「加载更多」，少拉一页，后面的会话就从列表里消失了。
  Future<List<Conversation>> getConversations() async {
    try {
      // 翻页途中来了新消息，后面的会往后挤，同一个会话可能出现两次
      final rows = <int, Map<String, dynamic>>{};
      for (var page = 1;; page++) {
        final response = await _apiService.get(
          '/messages/conversations',
          queryParameters: {'page': page, 'page_size': _conversationPageSize},
        );
        if (response.data['code'] != 200) {
          throw Exception(response.data['msg'] ?? '获取失败');
        }
        final list = response.data['data']['conversations'] as List? ?? const [];
        for (final json in list.cast<Map<String, dynamic>>()) {
          rows.putIfAbsent(JsonUtils.getInt(json, 'conversation_id'), () => json);
        }
        if (list.length < _conversationPageSize) break;
      }

      // 解密每个会话的最后一条消息预览
      // 同时发起：要查的联系人公钥由 ContactKeySource 合并成一次请求
      final decrypted = await _ledger
          .batch(() => Future.wait([for (final json in rows.values) _withPreview(json)]));

      _logger.i('获取会话列表成功: ${decrypted.length} 个');
      return decrypted;
    } on DioException catch (e) {
      _logger.e('获取会话列表失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 会话列表的一行，最后一条消息换成预览。
  ///
  /// 旧后端不返回最后一条消息的 ID 和发送者，这时核对不了是不是重放。
  Future<Conversation> _withPreview(Map<String, dynamic> json) async {
    final conv = Conversation.fromJson(json);
    if (conv.lastMessage.isEmpty) return conv;
    // 旧格式的非文本消息直接显示类型占位符，无需解密；v3 要先核对类型和发送者
    if (conv.lastMessageType != AppConfig.messageTypeText &&
        !SignalProtocolService.isV3(conv.lastMessage)) {
      return conv.copyWith(
          lastMessage: messagePreview('', conv.lastMessageType));
    }
    final senderId = JsonUtils.getInt(json, 'last_message_sender_id');
    try {
      final result = await _signalService.decryptMessage(
        encryptedContent: conv.lastMessage,
        contactUserId: conv.contactUserId,
        senderUserId: senderId > 0 ? senderId : null,
        messageType: conv.lastMessageType,
        messageId: serverMessageId(JsonUtils.getInt(json, 'last_message_id')),
        messageKey: null,
      );
      // 预览里放不下「未经确认」的标注，所以不显示内容
      if (result.unconfirmedKey) throw const UnconfirmedKeyException();
      return conv.copyWith(
          lastMessage: messagePreview(result.text, conv.lastMessageType));
    } on UnconfirmedKeyException {
      return conv.copyWith(
          lastMessage: AppText(AppLanguageNotifier.currentLanguage())
              .t('msg_unconfirmed_key'));
    } catch (e) {
      // 解密失败或是重放的，显示占位符而非内容
      return conv.copyWith(lastMessage: '[加密消息]');
    }
  }

  /// 同一个 mid 只留服务端 ID 最小的那条。
  static List<Message> dedupe(List<Message> messages) => keepSmallestId(
      messages,
      midOf: (m) => m.mid,
      senderOf: (m) => m.senderUserId,
      idOf: (m) => m.id);

  /// 获取消息历史（使用 Signal Protocol 解密），重放的已去掉。
  ///
  /// [contactUserId] 聊天对方的 userId，用于正确选择 ECDH 会话密钥。
  /// 重要：解密时必须使用联系人 ID（对方），而不是消息的 senderUserId。
  /// 因为无论消息是自己发的还是对方发的，都使用同一个 ECDH 派生的会话密钥。
  Future<List<Message>> getMessages({
    required int conversationId,
    required int contactUserId,
    int? beforeMessageId,
    int? afterMessageId,
    int limit = 20,
  }) async =>
      (await getMessagePage(
        conversationId: conversationId,
        contactUserId: contactUserId,
        beforeMessageId: beforeMessageId,
        afterMessageId: afterMessageId,
        limit: limit,
      ))
          .messages;

  /// 同 [getMessages]，带上同步要用的原始 id 和游标。
  Future<SyncPage<Message>> getMessagePage({
    required int conversationId,
    required int contactUserId,
    int? beforeMessageId,
    int? afterMessageId,
    int limit = 20,
  }) async {
    try {
      final queryParams = {
        'conversation_id': conversationId,
        'limit': limit,
      };
      if (beforeMessageId != null) {
        queryParams['before_message_id'] = beforeMessageId;
      }
      if (afterMessageId != null) {
        queryParams['after_message_id'] = afterMessageId;
      }

      final response = await _apiService.get(
        '/messages/history',
        queryParameters: queryParams,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final messagesList = data['messages'] as List?;

        // 处理 null 或空列表
        if (messagesList == null || messagesList.isEmpty) {
          _logger.i('获取消息历史成功: 暂无消息');
          return const SyncPage(
              messages: [], ids: [], hasMore: false, nextAfterId: null);
        }

        // 解密消息
        final opened = <Message>[];
        final ids = <int>[];
        await _ledger.batch(() async {
          for (var json in messagesList) {
            // 明文只能来自本机解密，不采用响应里的
            final message = Message.fromServer(json);
            ids.add(message.id);

            // 解密时使用 contactUserId（对方的 ID），而非 senderUserId
            // ECDH: X25519(我的私钥, 对方公钥) → 会话密钥
            // 无论消息是我发的还是对方发的，会话密钥都是同一个
            try {
              opened.add(await open(message, contactUserId));
            } on DuplicateMessageException {
              _logger.w('丢弃重放的消息 ${message.id} (contact=$contactUserId)');
            } catch (e) {
              _logger.e('解密消息 ${message.id} 失败 (contact=$contactUserId, sender=${message.senderUserId}): $e');
              // 解密失败的消息仍加入列表，UI 层会显示加密原文
              opened.add(message);
            }
          }
        });
        final messages = dedupe(opened);

        _logger.i('获取消息历史成功: ${messages.length} 条 (contact=$contactUserId)');
        return SyncPage(
          messages: messages,
          ids: ids,
          hasMore: data['has_more'] == true,
          nextAfterId: SyncEvent.asInt(data['next_after_id']),
        );
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取消息历史失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 解密一条消息。密钥未确认时不抛异常，返回带标记、没有内容的消息。
  /// 是重放的抛 [DuplicateMessageException]。
  Future<Message> open(Message message, int contactUserId,
      {bool localOnly = false}) async {
    try {
      final result = await _signalService.decryptMessage(
        encryptedContent: message.encryptedContent,
        contactUserId: contactUserId,
        senderUserId: message.senderUserId,
        messageType: message.messageType,
        messageId: serverMessageId(message.id),
        messageKey: message.messageKey,
        localOnly: localOnly,
      );
      return message.copyWith(
        decryptedContent: result.text,
        unconfirmedKey: result.unconfirmedKey,
        mid: result.mid,
      );
    } on UnconfirmedKeyException {
      return message.copyWith(unconfirmedKey: true);
    }
  }

  /// 联系人公钥记录有变化的通知（联系人 ID）。
  Stream<int> get contactKeyChanges => _signalService.contactKeys.changes;

  /// 只用本机的钥重试解密（从缓存读出、或公钥记录变化之后），不联网。
  /// 仍解不开时返回原消息；是重放的抛 [DuplicateMessageException]。
  Future<Message> redecryptLocally(Message message, int contactUserId) async {
    try {
      return await open(message, contactUserId, localOnly: true);
    } on DuplicateMessageException {
      rethrow;
    } catch (_) {
      return message;
    }
  }

  /// 用户主动查看用未确认的密钥加密的消息，返回的消息一直带标记。
  Future<Message> viewWithUnconfirmedKey(
      Message message, int contactUserId) async {
    final result = await _signalService.decryptWithUnconfirmedKey(
      encryptedContent: message.encryptedContent,
      contactUserId: contactUserId,
      senderUserId: message.senderUserId,
      messageType: message.messageType,
    );
    return message.copyWith(
        decryptedContent: result.text, unconfirmedKey: true);
  }

  /// 更新消息状态
  Future<int> updateMessageStatus({
    required List<int> messageIds,
    required String status, // 'delivered' 或 'read'
  }) async {
    try {
      final response = await _apiService.put(
        '/messages/status',
        data: {
          'message_ids': messageIds,
          'status': status,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final updatedCount = data['updated_count'];
        _logger.i('消息状态更新成功: $updatedCount 条');
        return updatedCount;
      } else {
        throw Exception(response.data['msg'] ?? '更新失败');
      }
    } on DioException catch (e) {
      _logger.e('更新消息状态失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 标记会话所有消息为已读
  Future<void> markConversationRead(int conversationId) async {
    try {
      final response = await _apiService.post(
        '/messages/conversation-read',
        data: {
          'conversation_id': conversationId,
        },
      );

      if (response.data['code'] == 200) {
        final updatedCount = response.data['data']?['updated_count'] ?? 0;
        _logger.i('标记会话已读成功: conversation=$conversationId, count=$updatedCount');
      } else {
        _logger.w('标记会话已读失败: ${response.data['msg']}');
      }
    } catch (e) {
      _logger.w('标记会话已读异常: $e');
      // 不抛异常，标记已读失败不应阻止用户操作
    }
  }

  /// 拉取新消息（使用 Signal Protocol 解密）
  ///
  /// 拉取的新消息都是从对方发来的，所以 senderUserId 就是联系人 ID
  Future<List<Message>> pullNewMessages({
    int? afterMessageId,
    int limit = 50,
  }) async {
    try {
      final queryParams = {'limit': limit};
      if (afterMessageId != null) {
        queryParams['after_message_id'] = afterMessageId;
      }

      final response = await _apiService.get(
        '/messages/pull',
        queryParameters: queryParams,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final messagesList = data['messages'] as List?;

        // 处理 null 或空列表
        if (messagesList == null || messagesList.isEmpty) {
          _logger.i('拉取新消息成功: 暂无新消息');
          return [];
        }

        // 解密消息
        final opened = <Message>[];
        await _ledger.batch(() async {
          for (var json in messagesList) {
            // 明文只能来自本机解密，不采用响应里的
            final message = Message.fromServer(json);

            // 拉取的消息发送者就是联系人
            try {
              opened.add(await open(message, message.senderUserId));
            } on DuplicateMessageException {
              _logger.w('丢弃重放的消息 ${message.id}');
            } catch (e) {
              _logger.e('解密消息 ${message.id} 失败: $e');
              // 解密失败的消息仍加入列表，UI 层会显示加密原文
              opened.add(message);
            }
          }
        });
        final messages = dedupe(opened);

        _logger.i('拉取新消息成功: ${messages.length} 条');
        return messages;
      } else {
        throw Exception(response.data['msg'] ?? '拉取失败');
      }
    } on DioException catch (e) {
      _logger.e('拉取新消息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 删除整段对话：双方的全部消息都从服务器物理删除，对方会实时收到通知（参照 Telegram「为我和对方删除」）
  Future<void> deleteConversationForBoth(int conversationId) async {
    try {
      final response = await _apiService.post(
        '/messages/delete-conversation',
        data: {'conversation_id': conversationId},
      );
      if (response.data['code'] == 200) {
        final count = response.data['data']?['deleted_count'] ?? 0;
        _logger.i('删除整段对话成功: conversation=$conversationId, count=$count');
      } else {
        throw Exception(response.data['msg'] ?? '删除失败');
      }
    } on DioException catch (e) {
      _logger.e('删除整段对话失败', error: e);
      throw NetworkException.wrap(e, _handleError(e));
    }
  }

  /// 只为我删除整段对话（参照 Telegram 不勾选「为我和对方删除」）：服务端记下我的删除水位，
  /// 水位及之前的消息以后不再返回给我，对方不受影响；对方再发消息时只有新消息回来。
  Future<void> clearConversationForMe(int conversationId) async {
    try {
      final response = await _apiService.post(
        '/messages/clear-conversation-for-me',
        data: {'conversation_id': conversationId},
      );
      if (response.data['code'] == 200) {
        final upTo = response.data['data']?['cleared_up_to_message_id'];
        _logger.i('只为我删除对话成功: conversation=$conversationId, cleared_up_to=$upTo');
      } else {
        throw Exception(response.data['msg'] ?? '删除失败');
      }
    } on DioException catch (e) {
      _logger.e('只为我删除对话失败', error: e);
      throw NetworkException.wrap(e, _handleError(e));
    }
  }

  /// 删除消息（双向物理删除）
  Future<void> deleteMessageForEveryone(int messageId) async {
    try {
      final response = await _apiService.post(
        '/messages/delete',
        data: {'message_id': messageId},
      );
      if (response.data['code'] != 200) {
        throw Exception(response.data['msg'] ?? '删除失败');
      }
    } on DioException catch (e) {
      _logger.e('删除消息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 错误处理
  String _handleError(DioException e) {
    if (e.response != null) {
      final data = e.response?.data;
      if (data is Map && data.containsKey('msg')) {
        return data['msg'];
      }
      return '请求失败: ${e.response?.statusCode}';
    } else {
      return '网络错误';
    }
  }
}
