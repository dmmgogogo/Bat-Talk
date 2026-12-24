// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import '../../models/group_model.dart';
import '../../models/message_model.dart';
import '../api_service.dart';
import '../message_service.dart';
import 'sync_models.dart';

/// 同步要用的接口，测试时替换。
class SyncApi {
  const SyncApi();

  static const int eventPageSize = 200;

  Future<SyncPage<Message>> privateMessages({
    required int conversationId,
    required int contactUserId,
    required int limit,
    int? before,
    int? after,
  }) =>
      MessageService().getMessagePage(
        conversationId: conversationId,
        contactUserId: contactUserId,
        beforeMessageId: before,
        afterMessageId: after,
        limit: limit,
      );

  Future<SyncPage<GroupMessage>> groupMessages(
      {required int groupId, required int limit, int? after}) async {
    final data = await _get('/groups/messages/list', {
      'group_id': groupId,
      'limit': limit,
      if (after != null) 'after_message_id': after,
    });
    final messages = [
      for (final json in data['messages'] as List? ?? const [])
        GroupMessage.fromJson(Map<String, dynamic>.from(json as Map))
    ];
    return SyncPage(
      messages: messages,
      ids: [for (final m in messages) m.id],
      hasMore: data['has_more'] == true,
      nextAfterId: SyncEvent.asInt(data['next_after_id']),
    );
  }

  /// 把收到的这些消息标为已读，返回真正改动的条数。
  Future<int> markRead(List<int> messageIds) => MessageService()
      .updateMessageStatus(messageIds: messageIds, status: 'read');

  Future<SyncEventPage> events(int? afterId) async {
    final data = await _get('/sync/events', {
      'limit': eventPageSize,
      if (afterId != null) 'after_id': afterId,
    });
    return SyncEventPage(
      events: [
        for (final json in data['events'] as List? ?? const [])
          if (json is Map)
            SyncEvent(
              id: SyncEvent.asInt(json['id']) ?? 0,
              type: '${json['type']}',
              payload: json['payload'] is Map
                  ? Map<String, dynamic>.from(json['payload'] as Map)
                  : const {},
            )
      ],
      nextAfterId: SyncEvent.asInt(data['next_after_id']),
      hasMore: data['has_more'] == true,
      minAvailableId: SyncEvent.asInt(data['min_available_id']) ?? 0,
    );
  }

  Future<Map> _get(String path, Map<String, dynamic> query) async {
    final body =
        (await ApiService().get(path, queryParameters: query)).data;
    if (body is! Map || body['code'] != 200 || body['data'] is! Map) {
      throw Exception('$path 失败: ${body is Map ? body['msg'] : '响应格式不对'}');
    }
    return body['data'] as Map;
  }
}
