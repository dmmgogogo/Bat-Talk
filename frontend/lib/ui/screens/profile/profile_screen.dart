import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:secure_chat/providers/auth_provider.dart';
import 'package:secure_chat/providers/user_provider.dart';
import 'package:secure_chat/services/auth_service.dart';
import 'package:secure_chat/utils/dialogs.dart';

class ProfileScreen extends ConsumerStatefulWidget {
  const ProfileScreen({super.key});

  @override
  ConsumerState<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends ConsumerState<ProfileScreen> {
  final ImagePicker _imagePicker = ImagePicker();
  final AuthService _authService = AuthService();

  @override
  void initState() {
    super.initState();
    // 加载用户信息
    Future.microtask(() => ref.read(userProfileProvider.notifier).loadProfile());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final profileAsync = ref.watch(userProfileProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('个人中心'),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: _handleLogout,
          ),
        ],
      ),
      body: profileAsync.when(
        data: (profile) {
          if (profile == null) {
            return const Center(child: Text('未登录'));
          }

          return RefreshIndicator(
            onRefresh: () => ref.read(userProfileProvider.notifier).refresh(),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                // 头像区域
                _buildAvatarSection(profile, theme),
                const SizedBox(height: 24),

                // 基本信息卡片
                _buildInfoCard(
                  title: '基本信息',
                  children: [
                    _buildInfoTile(
                      icon: Icons.person,
                      label: '用户名',
                      value: profile.username,
                      theme: theme,
                    ),
                    _buildInfoTile(
                      icon: Icons.badge,
                      label: '昵称',
                      value: profile.nickname.isEmpty ? '未设置' : profile.nickname,
                      theme: theme,
                      onTap: () => _editNickname(profile.nickname),
                    ),
                    _buildInfoTile(
                      icon: Icons.phone,
                      label: '手机号',
                      value: _maskPhoneNumber(profile.phoneNumber),
                      theme: theme,
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // 账号信息卡片
                _buildInfoCard(
                  title: '账号信息',
                  children: [
                    _buildInfoTile(
                      icon: Icons.calendar_today,
                      label: '注册时间',
                      value: _formatDate(profile.createdAt),
                      theme: theme,
                    ),
                    _buildInfoTile(
                      icon: Icons.access_time,
                      label: '最后登录',
                      value: profile.lastLoginAt > 0
                          ? _formatDate(profile.lastLoginAt)
                          : '从未登录',
                      theme: theme,
                    ),
                  ],
                ),
              ],
            ),
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, stack) => Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline, size: 64, color: Colors.red),
              const SizedBox(height: 16),
              Text('加载失败: $error'),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: () => ref.read(userProfileProvider.notifier).refresh(),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 构建头像区域
  Widget _buildAvatarSection(profile, ThemeData theme) {
    return Center(
      child: Column(
        children: [
          Stack(
            children: [
              CircleAvatar(
                radius: 60,
                backgroundColor: theme.colorScheme.primaryContainer,
                backgroundImage: profile.avatarUrl.isNotEmpty
                    ? NetworkImage(profile.avatarUrl)
                    : null,
                child: profile.avatarUrl.isEmpty
                    ? Text(
                        profile.username[0].toUpperCase(),
                        style: TextStyle(
                          fontSize: 48,
                          color: theme.colorScheme.onPrimaryContainer,
                        ),
                      )
                    : null,
              ),
              Positioned(
                right: 0,
                bottom: 0,
                child: CircleAvatar(
                  radius: 18,
                  backgroundColor: theme.colorScheme.primary,
                  child: IconButton(
                    icon: Icon(
                      Icons.camera_alt,
                      size: 18,
                      color: theme.colorScheme.onPrimary,
                    ),
                    onPressed: _showAvatarActionSheet,
                    padding: EdgeInsets.zero,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            profile.displayName,
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '@${profile.username}',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 构建信息卡片
  Widget _buildInfoCard({
    required String title,
    required List<Widget> children,
  }) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
            ),
            const SizedBox(height: 16),
            ...children,
          ],
        ),
      ),
    );
  }

  /// 构建信息行
  Widget _buildInfoTile({
    required IconData icon,
    required String label,
    required String value,
    required ThemeData theme,
    VoidCallback? onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    value,
                    style: theme.textTheme.bodyLarge,
                  ),
                ],
              ),
            ),
            if (onTap != null)
              Icon(
                Icons.chevron_right,
                color: theme.colorScheme.onSurfaceVariant,
              ),
          ],
        ),
      ),
    );
  }

  /// 编辑昵称
  Future<void> _editNickname(String currentNickname) async {
    final controller = TextEditingController(text: currentNickname);
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('编辑昵称'),
        content: TextField(
          controller: controller,
          decoration: const InputDecoration(
            labelText: '昵称',
            hintText: '请输入昵称',
          ),
          maxLength: 50,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );

    if (result != null && mounted) {
      try {
        showLoadingDialog(context, message: '保存中...');
        await ref.read(userProfileProvider.notifier).updateProfile(
              nickname: result,
            );
        if (mounted) {
          Navigator.pop(context); // 关闭loading
          showSnackBar(context, '昵称更新成功');
        }
      } catch (e) {
        if (mounted) {
          Navigator.pop(context); // 关闭loading
          showErrorDialog(context, '更新失败', e.toString());
        }
      }
    }
  }

  /// 显示头像操作选项
  Future<void> _showAvatarActionSheet() async {
    if (!mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: const Text('从相册选择'),
              onTap: () async {
                Navigator.pop(context);
                await _pickAndUploadAvatar(ImageSource.gallery);
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera),
              title: const Text('拍照'),
              onTap: () async {
                Navigator.pop(context);
                await _pickAndUploadAvatar(ImageSource.camera);
              },
            ),
          ],
        ),
      ),
    );
  }

  /// 选择并上传头像
  Future<void> _pickAndUploadAvatar(ImageSource source) async {
    final file = await _imagePicker.pickImage(
      source: source,
      maxWidth: 1024,
      maxHeight: 1024,
      imageQuality: 85,
    );

    if (file == null || !mounted) return;

    try {
      showLoadingDialog(context, message: '上传头像中...');
      await ref.read(userProfileProvider.notifier).updateAvatarFile(file);
      if (mounted) {
        Navigator.pop(context); // 关闭loading
        showSnackBar(context, '头像更新成功');
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // 关闭loading
        showErrorDialog(context, '上传失败', e.toString());
      }
    }
  }

  /// 退出登录
  Future<void> _handleLogout() async {
    final confirmed = await showConfirmDialog(
      context,
      '退出登录',
      '确定要退出登录吗？',
    );

    if (confirmed == true && mounted) {
      await _authService.logout();
      if (!mounted) return;
      ref.read(currentUserProvider.notifier).state = null;
      Navigator.pushReplacementNamed(context, '/login');
    }
  }

  /// 隐藏手机号中间4位
  String _maskPhoneNumber(String phone) {
    if (phone.length == 11) {
      return '${phone.substring(0, 3)}****${phone.substring(7)}';
    }
    return phone;
  }

  /// 格式化时间戳
  String _formatDate(int timestamp) {
    final date = DateTime.fromMillisecondsSinceEpoch(timestamp * 1000);
    return DateFormat('yyyy-MM-dd HH:mm').format(date);
  }
}
