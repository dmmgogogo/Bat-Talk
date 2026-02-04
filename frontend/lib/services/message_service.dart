import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../config/app_config.dart';
import '../models/message_model.dart';
import '../models/conversation_model.dart';
import 'api_service.dart';
import 'signal_protocol_service.dart';

/// 消息服务
class MessageService {
  final ApiService _apiService = ApiService();
  final SignalProtocolService _signalService = SignalProtocolService();
  final Logger _logger = Logger();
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
        _logger.i('获取会话列表成功: ${conversations.length} 个');
        return conversations;
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取会话列表失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取消息历史（使用 Signal Protocol 解密）
  Future<List<Message>> getMessages({
    required int conversationId,
    int? beforeMessageId,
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

          // 使用 Signal Protocol 解密
          try {
            final decrypted = await _signalService.decryptMessage(
              encryptedContent: message.encryptedContent,
              senderUserId: message.senderUserId,
              senderDeviceId: message.senderDeviceId,
            );
            messages.add(message.copyWith(decryptedContent: decrypted));
          } catch (e) {
            _logger.w('解密消息 ${message.id} 失败: $e');
            // 解密失败，保持原样（显示[加密消息]）
            messages.add(message);
          }
        }

        _logger.i('获取消息历史成功: ${messages.length} 条');
        return messages;
      } else {
        throw Exception(response.data['msg'] ?? '获取失败');
      }
    } on DioException catch (e) {
      _logger.e('获取消息历史失败', error: e);
      throw Exception(_handleError(e));
    }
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

  /// 拉取新消息（使用 Signal Protocol 解密）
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

          // 使用 Signal Protocol 解密
          try {
            final decrypted = await _signalService.decryptMessage(
              encryptedContent: message.encryptedContent,
              senderUserId: message.senderUserId,
              senderDeviceId: message.senderDeviceId,
            );
            messages.add(message.copyWith(decryptedContent: decrypted));
          } catch (e) {
            _logger.w('解密消息 ${message.id} 失败: $e');
            // 解密失败，保持原样（显示[加密消息]）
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
