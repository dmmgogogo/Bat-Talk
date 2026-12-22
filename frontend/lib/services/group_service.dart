import 'package:dio/dio.dart';
import 'package:image_picker/image_picker.dart';
import 'package:logger/logger.dart';
import '../utils/exceptions.dart';
import '../utils/debug_log_buffer.dart';
import '../models/group_model.dart';
import 'api_service.dart';

/// 重新申请群密钥失败。
class GroupKeyRerequestException implements Exception {
  /// 与 backend/conf/error_code.go 一致
  static const int codeTooFrequent = 2105;

  final int? code;
  final String message;

  const GroupKeyRerequestException(this.code, this.message);

  @override
  String toString() => message;
}

class GroupService {
  final ApiService _apiService = ApiService();
  final Logger _logger = createLogger();

  /// 创建群组
  Future<int> createGroup({
    required String groupName,
    String? description,
    String? avatar,
    bool isPrivate = false,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/create',
        data: {
          'group_name': groupName,
          if (description != null) 'description': description,
          if (avatar != null) 'avatar': avatar,
          'is_private': isPrivate,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        final groupId = (data['group_id'] ?? (data['group']?['id'])) as int?;
        if (groupId == null) {
          throw Exception('创建群组响应缺少 group_id');
        }
        _logger.i('群组创建成功: $groupId');
        return groupId;
      } else {
        throw Exception(response.data['msg'] ?? '创建群组失败');
      }
    } on DioException catch (e) {
      _logger.e('创建群组失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取群组信息
  Future<Group> getGroup(int groupId) async {
    try {
      final response = await _apiService.get(
        '/groups/info',
        queryParameters: {'group_id': groupId},
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        // API 返回 {data: {group: {...}}}，需要取 group 层
        final groupJson = data['group'] as Map<String, dynamic>? ?? data;
        final group = Group.fromJson(groupJson);
        _logger.i('获取群组信息成功: ${group.groupName}');
        return group;
      } else {
        throw Exception(response.data['msg'] ?? '获取群组信息失败');
      }
    } on DioException catch (e) {
      _logger.e('获取群组信息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 更新群组信息
  Future<void> updateGroup({
    required int groupId,
    String? groupName,
    String? description,
    String? avatar,
  }) async {
    try {
      final response = await _apiService.put(
        '/groups/update',
        data: {
          'group_id': groupId,
          if (groupName != null) 'group_name': groupName,
          if (description != null) 'description': description,
          if (avatar != null) 'avatar': avatar,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('群组信息更新成功');
      } else {
        throw Exception(response.data['msg'] ?? '更新群组信息失败');
      }
    } on DioException catch (e) {
      _logger.e('更新群组信息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 上传群组头像，返回服务端返回的 avatar URL
  Future<String> uploadGroupAvatar(int groupId, XFile file) async {
    try {
      final bytes = await file.readAsBytes();
      final formData = FormData.fromMap({
        'group_id': groupId,
        'avatar': MultipartFile.fromBytes(
          bytes,
          filename: file.name,
        ),
      });

      final response = await _apiService.upload('/groups/avatar', formData);
      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>?;
        final avatar = data?['avatar'] as String?;
        if (avatar == null || avatar.isEmpty) {
          throw Exception('服务端未返回头像地址');
        }
        _logger.i('群组头像上传成功');
        return avatar;
      } else {
        throw Exception(response.data['msg'] ?? '上传群组头像失败');
      }
    } on DioException catch (e) {
      _logger.e('上传群组头像失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 删除群组
  Future<void> deleteGroup(int groupId) async {
    try {
      final response = await _apiService.delete(
        '/groups/delete?group_id=$groupId',
      );

      if (response.data['code'] == 200) {
        _logger.i('群组已删除');
      } else {
        throw Exception(response.data['msg'] ?? '删除群组失败');
      }
    } on DioException catch (e) {
      _logger.e('删除群组失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取用户的群组列表
  Future<List<Group>> getUserGroups() async {
    try {
      final response = await _apiService.get('/groups/list');

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final groupsList = data['groups'] as List?;

        if (groupsList == null || groupsList.isEmpty) {
          _logger.i('获取群组列表成功: 暂无群组');
          return [];
        }

        final groups = groupsList
            .map((json) => Group.fromJson(json))
            .toList();
        _logger.i('获取群组列表成功: ${groups.length} 个群组');
        return groups;
      } else {
        throw Exception(response.data['msg'] ?? '获取群组列表失败');
      }
    } on DioException catch (e) {
      _logger.e('获取群组列表失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 加入群组
  Future<void> joinGroup({
    required int groupId,
    String? inviteCode,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/join',
        data: {
          'group_id': groupId,
          if (inviteCode != null) 'invite_code': inviteCode,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('加入群组成功');
      } else {
        throw Exception(response.data['msg'] ?? '加入群组失败');
      }
    } on DioException catch (e) {
      _logger.e('加入群组失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 通过邀请码加入群组
  Future<void> joinGroupByInviteCode({
    required String inviteCode,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/join',
        data: {
          'invite_code': inviteCode,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('通过邀请码加入群组成功');
      } else {
        throw Exception(response.data['msg'] ?? '加入群组失败');
      }
    } on DioException catch (e) {
      _logger.e('通过邀请码加入群组失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 退出群组
  Future<void> leaveGroup(int groupId) async {
    try {
      final response = await _apiService.post(
        '/groups/leave',
        data: {'group_id': groupId},
      );

      if (response.data['code'] == 200) {
        _logger.i('已退出群组');
      } else {
        throw Exception(response.data['msg'] ?? '退出群组失败');
      }
    } on DioException catch (e) {
      _logger.e('退出群组失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取群组成员列表
  Future<List<GroupMember>> getGroupMembers(int groupId) async {
    try {
      final response = await _apiService.get(
        '/groups/members',
        queryParameters: {'group_id': groupId},
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final membersList = data['members'] as List?;

        if (membersList == null || membersList.isEmpty) {
          _logger.i('获取群成员列表成功: 暂无成员');
          return [];
        }

        final members = membersList
            .map((json) => GroupMember.fromJson(json))
            .toList();
        _logger.i('获取群成员列表成功: ${members.length} 个成员');
        return members;
      } else {
        throw Exception(response.data['msg'] ?? '获取群成员列表失败');
      }
    } on DioException catch (e) {
      _logger.e('获取群成员列表失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 邀请成员
  Future<void> inviteMember({
    required int groupId,
    required List<int> userIds,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/invite',
        data: {
          'group_id': groupId,
          'user_ids': userIds,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('邀请成员成功');
      } else {
        throw Exception(response.data['msg'] ?? '邀请成员失败');
      }
    } on DioException catch (e) {
      _logger.e('邀请成员失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 移除成员
  Future<void> removeMember({
    required int groupId,
    required int userId,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/remove-member',
        data: {
          'group_id': groupId,
          'user_id': userId,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('移除成员成功');
      } else {
        throw Exception(response.data['msg'] ?? '移除成员失败');
      }
    } on DioException catch (e) {
      _logger.e('移除成员失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 更新成员角色
  Future<void> updateMemberRole({
    required int groupId,
    required int userId,
    required GroupRole role,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/update-role',
        data: {
          'group_id': groupId,
          'user_id': userId,
          'role': role.name,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('更新成员角色成功');
      } else {
        throw Exception(response.data['msg'] ?? '更新成员角色失败');
      }
    } on DioException catch (e) {
      _logger.e('更新成员角色失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 禁言成员
  Future<void> muteMember({
    required int groupId,
    required int userId,
    required int duration,  // 秒
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/mute-member',
        data: {
          'group_id': groupId,
          'user_id': userId,
          'duration': duration,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('禁言成员成功');
      } else {
        throw Exception(response.data['msg'] ?? '禁言成员失败');
      }
    } on DioException catch (e) {
      _logger.e('禁言成员失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 取消禁言
  Future<void> unmuteMember({
    required int groupId,
    required int userId,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/unmute-member',
        data: {
          'group_id': groupId,
          'user_id': userId,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('取消禁言成功');
      } else {
        throw Exception(response.data['msg'] ?? '取消禁言失败');
      }
    } on DioException catch (e) {
      _logger.e('取消禁言失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 发送群组消息。[messageKey] 是每条消息一个的随机值（32 位十六进制），
  /// 重发同一条时不变，服务端据此去重。
  Future<int> sendGroupMessage({
    required int groupId,
    required int messageType,
    required String ciphertext,
    required String messageKey,
    String? encryptedMetadata,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/messages/send',
        data: {
          'group_id': groupId,
          'message_type': messageType,
          'ciphertext': ciphertext,
          'client_msg_id': messageKey,
          if (encryptedMetadata != null) 'encrypted_metadata': encryptedMetadata,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        final messageId = (data['message_id'] as num).toInt();
        _logger.i('群组消息发送成功: $messageId');
        return messageId;
      } else if (response.data['code'] == 2507) {
        throw MessageRecalledException(response.data['msg'] ?? '这条消息已撤回');
      } else {
        throw Exception(response.data['msg'] ?? '发送群组消息失败');
      }
    } on DioException catch (e) {
      _logger.e('发送群组消息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取群组消息列表
  Future<List<GroupMessage>> getGroupMessages({
    required int groupId,
    int limit = 20,
    int offset = 0,
    int? afterMessageId,
  }) async {
    try {
      final params = <String, dynamic>{
        'group_id': groupId,
        'limit': limit,
        'offset': offset,
      };
      if (afterMessageId != null) {
        params['after_message_id'] = afterMessageId;
      }
      final response = await _apiService.get(
        '/groups/messages/list',
        queryParameters: params,
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final messagesList = data['messages'] as List?;

        if (messagesList == null || messagesList.isEmpty) {
          _logger.i('获取群组消息成功: 暂无消息');
          return [];
        }

        final messages = messagesList
            .map((json) => GroupMessage.fromJson(json))
            .toList();
        _logger.i('获取群组消息成功: ${messages.length} 条');
        return messages;
      } else {
        throw Exception(response.data['msg'] ?? '获取群组消息失败');
      }
    } on DioException catch (e) {
      _logger.e('获取群组消息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 撤回群组消息
  Future<void> recallGroupMessage({
    required int groupId,
    required int messageId,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/messages/recall',
        data: {
          'group_id': groupId,
          'message_id': messageId,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('消息撤回成功');
      } else {
        throw Exception(response.data['msg'] ?? '撤回消息失败');
      }
    } on DioException catch (e) {
      _logger.e('撤回消息失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 标记群组消息为已读
  Future<void> markGroupMessageAsRead({
    required int groupId,
    required int messageId,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/messages/mark-read',
        data: {
          'group_id': groupId,
          'message_id': messageId,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('标记消息已读成功');
      } else {
        throw Exception(response.data['msg'] ?? '标记消息已读失败');
      }
    } on DioException catch (e) {
      _logger.e('标记消息已读失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 标记群组所有消息为已读
  Future<void> markAllGroupMessagesRead(int groupId) async {
    try {
      final response = await _apiService.post(
        '/groups/messages/mark-all-read',
        data: {
          'group_id': groupId,
        },
      );

      if (response.data['code'] == 200) {
        final count = response.data['data']?['updated_count'] ?? 0;
        _logger.i('批量标记群消息已读: group=$groupId, count=$count');
      } else {
        _logger.w('批量标记群消息已读失败: ${response.data['msg']}');
      }
    } catch (e) {
      _logger.w('批量标记群消息已读异常: $e');
      // 不抛异常，不阻止用户操作
    }
  }

  // ============= 群组密钥 API =============

  /// 分发群密钥给指定成员，返回服务器没有保存的成员和原因。全部没保存时抛异常。
  Future<Map<int, String>> distributeGroupKey({
    required int groupId,
    required int keyVersion,
    required List<Map<String, dynamic>> keys,
  }) async {
    try {
      final response = await _apiService.post(
        '/groups/distribute-key',
        data: {
          'group_id': groupId,
          'key_version': keyVersion,
          'keys': keys,
        },
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        final count = (data['distributed_count'] as num?)?.toInt() ?? 0;
        _logger.i('群密钥分发成功: groupId=$groupId, count=$count');
        return {
          for (final r in data['rejected'] as List? ?? const [])
            (r['user_id'] as num).toInt(): '${r['reason']}',
        };
      } else {
        throw Exception(response.data['msg'] ?? '分发群密钥失败');
      }
    } on DioException catch (e) {
      _logger.e('分发群密钥失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 删掉服务器上给自己的群密钥包裹，重新等群主或管理员确认。
  /// 失败抛 [GroupKeyRerequestException]。
  Future<void> rerequestGroupKey(int groupId) async {
    try {
      final response = await _apiService
          .post('/groups/rerequest-key', data: {'group_id': groupId});
      if (response.data['code'] != 200) {
        throw GroupKeyRerequestException(
            (response.data['code'] as num?)?.toInt(),
            response.data['msg']?.toString() ?? '');
      }
    } on DioException catch (e) {
      final data = e.response?.data;
      final code = data is Map ? data['code'] : null;
      throw GroupKeyRerequestException(
          code is num ? code.toInt() : null, _handleError(e));
    }
  }

  /// 获取自己的加密群密钥
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async {
    try {
      final response = await _apiService.get(
        '/groups/fetch-key',
        queryParameters: {'group_id': groupId},
      );

      if (response.data['code'] == 200) {
        final data = response.data['data'] as Map<String, dynamic>;
        if (data['has_key'] == true) {
          _logger.i('获取群密钥成功: groupId=$groupId');
          return data;
        }
        _logger.i('群密钥不存在: groupId=$groupId');
        return null;
      } else {
        throw Exception(response.data['msg'] ?? '获取群密钥失败');
      }
    } on DioException catch (e) {
      _logger.e('获取群密钥失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取群密钥分发状态（哪些成员缺少密钥）
  Future<Map<String, dynamic>> getGroupKeyStatus(int groupId) async {
    try {
      final response = await _apiService.get(
        '/groups/key-status',
        queryParameters: {'group_id': groupId},
      );

      if (response.data['code'] == 200) {
        return response.data['data'] as Map<String, dynamic>;
      } else {
        throw Exception(response.data['msg'] ?? '获取群密钥状态失败');
      }
    } on DioException catch (e) {
      _logger.e('获取群密钥状态失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 错误处理
  String _handleError(DioException error) {
    if (error.response?.data != null) {
      return error.response!.data['msg'] ?? '请求失败';
    }
    
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return '网络连接超时';
      case DioExceptionType.connectionError:
        return '无法连接到服务器';
      default:
        return '网络错误';
    }
  }

  Future<void> dissolveGroup(int groupId) async {
    try {
      final response = await _apiService.delete(
        '/groups/delete',
        data: {'group_id': groupId},
      );
      if (response.data['code'] == 200) {
        _logger.i('解散群组成功: $groupId');
      } else {
        throw Exception(response.data['msg'] ?? '解散群组失败');
      }
    } on DioException catch (e) {
      _logger.e('解散群组失败', error: e);
      throw Exception(_handleError(e));
    }
  }
}
