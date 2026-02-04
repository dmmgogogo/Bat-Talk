import 'package:secure_chat/services/api_service.dart';

class UserService {
  final ApiService _apiService = ApiService();

  /// 获取当前用户个人信息
  Future<Map<String, dynamic>> getProfile() async {
    final response = await _apiService.get('/auth/profile');
    return response.data as Map<String, dynamic>;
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
    return response.data as Map<String, dynamic>;
  }
}
