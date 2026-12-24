// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';
import '../models/friend_model.dart';
import 'api_service.dart';

class FriendService {
  final ApiService _apiService = ApiService();
  final Logger _logger = createLogger();

  /// 发送好友请求（通过用户ID）
  Future<void> sendFriendRequest({
    required int friendId,
    String? message,
  }) async {
    try {
      final response = await _apiService.post(
        '/friends/request',
        data: {
          'friend_id': friendId,
          if (message != null) 'message': message,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('好友请求发送成功');
      } else {
        throw Exception(response.data['msg'] ?? '发送好友请求失败');
      }
    } on DioException catch (e) {
      _logger.e('发送好友请求失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 发送好友请求（通过用户名）
  Future<void> sendFriendRequestByUsername({
    required String username,
    String? message,
  }) async {
    try {
      final response = await _apiService.post(
        '/friends/request',
        data: {
          'friend_username': username,
          if (message != null) 'message': message,
        },
      );

      if (response.data['code'] == 200) {
        _logger.i('好友请求发送成功');
      } else {
        throw Exception(response.data['msg'] ?? '发送好友请求失败');
      }
    } on DioException catch (e) {
      _logger.e('发送好友请求失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 接受好友请求
  Future<void> acceptFriendRequest(int friendId) async {
    try {
      final response = await _apiService.post(
        '/friends/accept',
        data: {'friend_id': friendId},
      );

      if (response.data['code'] == 200) {
        _logger.i('已接受好友请求');
      } else {
        throw Exception(response.data['msg'] ?? '接受好友请求失败');
      }
    } on DioException catch (e) {
      _logger.e('接受好友请求失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 拒绝好友请求
  Future<void> rejectFriendRequest(int friendId) async {
    try {
      final response = await _apiService.post(
        '/friends/reject',
        data: {'friend_id': friendId},
      );

      if (response.data['code'] == 200) {
        _logger.i('已拒绝好友请求');
      } else {
        throw Exception(response.data['msg'] ?? '拒绝好友请求失败');
      }
    } on DioException catch (e) {
      _logger.e('拒绝好友请求失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 删除好友
  Future<void> deleteFriend(int friendId) async {
    try {
      final response = await _apiService.delete(
        '/friends/delete?friend_id=$friendId',
      );

      if (response.data['code'] == 200) {
        _logger.i('已删除好友');
      } else {
        throw Exception(response.data['msg'] ?? '删除好友失败');
      }
    } on DioException catch (e) {
      _logger.e('删除好友失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 屏蔽好友
  Future<void> blockFriend(int friendId) async {
    try {
      final response = await _apiService.post(
        '/friends/block',
        data: {'friend_id': friendId},
      );

      if (response.data['code'] == 200) {
        _logger.i('已屏蔽好友');
      } else {
        throw Exception(response.data['msg'] ?? '屏蔽好友失败');
      }
    } on DioException catch (e) {
      _logger.e('屏蔽好友失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 取消屏蔽好友
  Future<void> unblockFriend(int friendId) async {
    try {
      final response = await _apiService.post(
        '/friends/unblock',
        data: {'friend_id': friendId},
      );

      if (response.data['code'] == 200) {
        _logger.i('已取消屏蔽');
      } else {
        throw Exception(response.data['msg'] ?? '取消屏蔽失败');
      }
    } on DioException catch (e) {
      _logger.e('取消屏蔽失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取好友列表
  Future<List<Friend>> getFriendList() async {
    try {
      final response = await _apiService.get('/friends/list');

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final friendsList = data['friends'] as List?;

        if (friendsList == null || friendsList.isEmpty) {
          _logger.i('获取好友列表成功: 暂无好友');
          return [];
        }

        final friends = friendsList
            .map((json) => Friend.fromJson(json))
            .toList();
        _logger.i('获取好友列表成功: ${friends.length} 个好友');
        return friends;
      } else {
        throw Exception(response.data['msg'] ?? '获取好友列表失败');
      }
    } on DioException catch (e) {
      _logger.e('获取好友列表失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 获取待处理的好友请求
  Future<List<Friend>> getPendingRequests() async {
    try {
      final response = await _apiService.get('/friends/requests');

      if (response.data['code'] == 200) {
        final data = response.data['data'];
        final requestsList = data['requests'] as List?; // 修复：从 'friends' 改为 'requests'

        if (requestsList == null || requestsList.isEmpty) {
          _logger.i('获取好友请求成功: 暂无待处理请求');
          return [];
        }

        final requests = requestsList
            .map((json) => Friend.fromJson(json))
            .toList();
        _logger.i('获取好友请求成功: ${requests.length} 个待处理');
        return requests;
      } else {
        throw Exception(response.data['msg'] ?? '获取好友请求失败');
      }
    } on DioException catch (e) {
      _logger.e('获取好友请求失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 检查好友状态
  Future<FriendStatus?> checkFriendStatus(int friendId) async {
    try {
      final response = await _apiService.get(
        '/friends/status',
        queryParameters: {'friend_id': friendId},
      );

      if (response.data['code'] == 200) {
        final status = response.data['data']['status'] as String?;
        if (status != null) {
          return FriendStatusExtension.fromString(status);
        }
        return null;
      } else {
        throw Exception(response.data['msg'] ?? '检查好友状态失败');
      }
    } on DioException catch (e) {
      _logger.e('检查好友状态失败', error: e);
      throw Exception(_handleError(e));
    }
  }

  /// 错误处理
  String _handleError(DioException error) {
    final data = error.response?.data;
    if (data != null) {
      // 网关出错时正文是网页，不是我们的 JSON
      return (data is Map ? data['msg'] : null)?.toString() ?? '请求失败';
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
}
