// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:dio/dio.dart';
import 'package:image_picker/image_picker.dart';
import 'api_service.dart';
import 'outgoing_image.dart';

class UserService {
  final ApiService _apiService = ApiService();

  /// 获取当前用户个人信息
  Future<Map<String, dynamic>> getProfile() async {
    final response = await _apiService.get('/auth/profile');
    // 后端返回格式: {code: 200, data: {...}, msg: "success"}
    final result = response.data as Map<String, dynamic>;
    return result['data'] as Map<String, dynamic>;
  }

  /// 更新个人信息
  Future<Map<String, dynamic>> updateProfile({
    String? nickname,
    String? avatarUrl,
  }) async {
    final data = <String, dynamic>{};
    if (nickname != null) data['nickname'] = nickname;
    if (avatarUrl != null) data['avatar_url'] = avatarUrl;

    final response = await _apiService.put('/auth/profile', data: data);
    // 后端返回格式: {code: 200, data: {...}, msg: "success"}
    final result = response.data as Map<String, dynamic>;
    return result['data'] as Map<String, dynamic>;
  }

  /// 上传头像文件
  Future<String> uploadAvatar(XFile file) async {
    final image = await cleanImage(await file.readAsBytes(), maxSide: 1024);
    final formData = FormData.fromMap({
      'avatar': MultipartFile.fromBytes(
        image.bytes,
        filename: 'avatar${image.extension}', // 服务器只看后缀
      ),
    });

    final response = await _apiService.upload('/auth/avatar', formData);
    final result = response.data as Map<String, dynamic>;
    final data = result['data'] as Map<String, dynamic>;
    return data['avatar_url'] as String;
  }
}
