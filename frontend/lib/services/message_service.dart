import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show compute, kIsWeb, visibleForTesting;
import 'package:image_picker/image_picker.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../config/app_config.dart';
import '../models/message_model.dart';
import '../models/conversation_model.dart';
import 'api_service.dart';
import 'file_crypto_service.dart';
import 'signal_protocol_service.dart';

/// 消息服务
class MessageService {
  final ApiService _apiService = ApiService();
  final SignalProtocolService _signalService = SignalProtocolService();
  final Logger _logger = createLogger();
  static final MessageService _instance = MessageService._internal();

  factory MessageService() => _instance;
  MessageService._internal();

  /// 发送消息
  Future<Map<String, dynamic>> sendMessage({
    required int recipientUserId,
    required String encryptedContent,
    required int messageType,
    String? recipientDeviceId,
    bool isPreKeyMessage = false,
  }) async {
    try {
      final response = await _apiService.post(
        '/messages/send',
        data: {
          'recipient_user_id': recipientUserId,
          'recipient_device_id': recipientDeviceId ?? AppConfig.defaultDeviceId,
          'encrypted_content': encryptedContent,
          'message_type': messageType,
          'is_prekey_message': isPreKeyMessage,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        _logger.i('消息发送成功: ${data['message_id']}');
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '发送失败');
      }
    } on DioException catch (e) {
      _logger.e('发送消息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 上传消息附件（图片/文件）
  ///
  /// 返回 {"url": "...", "name": "...", "size": 12345}
  Future<Map<String, dynamic>> uploadMessageFile(XFile file) async {
    try {
      final MultipartFile multipartFile;
      if (kIsWeb) {
        // Web 平台只能用 bytes
        final bytes = await file.readAsBytes();
        multipartFile = MultipartFile.fromBytes(
          bytes,
          filename: file.name,
        );
      } else {
        // iOS/Android 使用文件路径，更可靠
        multipartFile = await MultipartFile.fromFile(
          file.path,
          filename: file.name,
        );
      }
      final formData = FormData.fromMap({
        'file': multipartFile,
      });

      final response = await _apiService.upload('/messages/upload', formData);

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        _logger.i('文件上传成功: ${data['name']}');
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '上传失败');
      }
    } on DioException catch (e) {
      _logger.e('上传文件失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 上传原始字节数据（Web 端语音消息专用）
  ///
  /// Web 端的 record 包返回 blob URL，无法可靠地通过 XFile 传递文件名，
  /// 因此直接传 bytes + filename 绕过 XFile。
  Future<Map<String, dynamic>> uploadBytes({
    required List<int> bytes,
    required String filename,
  }) async {
    try {
      final multipartFile = MultipartFile.fromBytes(
        bytes,
        filename: filename,
      );
      final formData = FormData.fromMap({'file': multipartFile});

      final response = await _apiService.upload('/messages/upload', formData);

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        _logger.i('字节上传成功: ${data['name']}');
        return data;
      } else {
        throw Exception(response.data['msg'] ?? '上传失败');
      }
    } on DioException catch (e) {
      _logger.e('字节上传失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 加密上传文件（E2EE）
  ///
  /// 先用 AES-256-GCM 加密文件内容，再上传密文。
  /// 返回 {"url": "...", "name": "...", "size": 12345, "file_key": "...", "file_iv": "..."}
  Future<Map<String, dynamic>> uploadEncryptedFile(
    XFile file, {
    void Function(int sent, int total)? onSendProgress,
  }) async {
    try {
      final bytes = await file.readAsBytes();
      final result = await compute(
        encryptBytesInIsolate,
        Uint8List.fromList(bytes),
      );

      final multipartFile = MultipartFile.fromBytes(
        result.encryptedBytes.toList(),
        filename: file.name,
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
      final result = await compute(
        encryptBytesInIsolate,
        Uint8List.fromList(bytes),
      );

      final multipartFile = MultipartFile.fromBytes(
        result.encryptedBytes.toList(),
        filename: filename,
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

  /// 根据消息类型生成会话列表预览文本
  ///
  /// 对于文本消息，解密后截取前 30 字符
  /// 对于图片/文件消息，显示 [图片] / [文件] 等占位符
  @visibleForTesting
  static String messagePreview(String decryptedContent, int messageType) {
    switch (messageType) {
      case AppConfig.messageTypeImage:
        return '[图片]';
      case AppConfig.messageTypeVideo:
        return '[视频]';
      case AppConfig.messageTypeFile:
        return '[文件]';
      case AppConfig.messageTypeAudio:
        return '[语音]';
      case AppConfig.messageTypeCall:
        return '[通话]';
      case AppConfig.messageTypeSticker:
        return '[贴纸]';
      default:
        return decryptedContent.length > 30
            ? '${decryptedContent.substring(0, 30)}...'
            : decryptedContent;
    }
  }

  /// 获取会话列表
  Future<List<Conversation>> getConversations({
    int page = 1,
    int pageSize = 20,
  }) async {
    try {
      final response = await _apiService.get(
        '/messages/conversations',
        queryParameters: {
          'page': page,
          'page_size': pageSize,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final conversationsList = data['conversations'] as List?;

        // 处理 null 或空列表
        if (conversationsList == null || conversationsList.isEmpty) {
          _logger.i('获取会话列表成功: 暂无会话');
          return [];
        }

        final conversations = conversationsList
            .map((json) => Conversation.fromJson(json))
            .toList();

        // 解密每个会话的最后一条消息预览
        final decrypted = <Conversation>[];
        for (final conv in conversations) {
          if (conv.lastMessage.isNotEmpty) {
            // 非文本消息直接显示类型占位符，无需解密
            if (conv.lastMessageType != AppConfig.messageTypeText) {
              decrypted.add(conv.copyWith(
                lastMessage: messagePreview('', conv.lastMessageType),
              ));
              continue;
            }
            try {
              final plaintext = await _signalService.decryptMessage(
                encryptedContent: conv.lastMessage,
                contactUserId: conv.contactUserId,
              );
              final preview = messagePreview(plaintext, conv.lastMessageType);
              decrypted.add(conv.copyWith(lastMessage: preview));
            } catch (e) {
              // 解密失败，显示占位符而非密文
              decrypted.add(conv.copyWith(lastMessage: '[加密消息]'));
            }
          } else {
            decrypted.add(conv);
          }
        }

        _logger.i('获取会话列表成功: ${decrypted.length} 个');
        return decrypted;
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取会话列表失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取消息历史（使用 Signal Protocol 解密）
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
          return [];
        }

        // 解密消息
        final messages = <Message>[];
        for (var json in messagesList) {
          final message = Message.fromJson(json);

          // 解密时使用 contactUserId（对方的 ID），而非 senderUserId
          // ECDH: X25519(我的私钥, 对方公钥) → 会话密钥
          // 无论消息是我发的还是对方发的，会话密钥都是同一个
          try {
            final decrypted = await _signalService.decryptMessage(
              encryptedContent: message.encryptedContent,
              contactUserId: contactUserId,
            );
            messages.add(message.copyWith(decryptedContent: decrypted));
          } catch (e) {
            _logger.e('解密消息 ${message.id} 失败 (contact=$contactUserId, sender=${message.senderUserId}): $e');
            // 解密失败的消息仍加入列表，UI 层会显示加密原文
            messages.add(message);
          }
        }

        _logger.i('获取消息历史成功: ${messages.length} 条 (contact=$contactUserId)');
        return messages;
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取消息历史失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 取会话最近 [limit] 条消息的已读时间（秒），键为 message_key（为空时用 `id_<消息ID>`）。
  /// 只用来刷新本地已读状态，不解密内容。
  Future<Map<String, int>> getReadTimes({
    required int conversationId,
    int limit = 50,
  }) async {
    final response = await _apiService.get(
      '/messages/history',
      queryParameters: {'conversation_id': conversationId, 'limit': limit},
    );
    if (response.data['code'] != 200) {
      throw Exception(response.data['msg'] ?? '获取失败');
    }
    final messagesList =
        response.data['data']?['messages'] as List? ?? const [];
    final readTimes = <String, int>{};
    for (final json in messagesList) {
      final message = Message.fromJson(json as Map<String, dynamic>);
      if (message.readAt == null) continue;
      final key = message.messageKey.isNotEmpty
          ? message.messageKey
          : 'id_${message.id}';
      readTimes[key] = message.readAt!;
    }
    return readTimes;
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
        final messages = <Message>[];
        for (var json in messagesList) {
          final message = Message.fromJson(json);

          // 拉取的消息发送者就是联系人
          try {
            final decrypted = await _signalService.decryptMessage(
              encryptedContent: message.encryptedContent,
              contactUserId: message.senderUserId,
            );
            messages.add(message.copyWith(decryptedContent: decrypted));
          } catch (e) {
            _logger.e('解密消息 ${message.id} 失败: $e');
            // 解密失败的消息仍加入列表，UI 层会显示加密原文
            messages.add(message);
          }
        }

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
      throw Exception(_handleError(e));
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
      throw Exception(_handleError(e));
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
