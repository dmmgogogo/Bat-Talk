import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import '../../../providers/auth_provider.dart';
import '../../../providers/user_provider.dart';
import '../../../services/auth_service.dart';
import '../../../utils/dialogs.dart';
import '../../../config/app_config.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../theme/theme_skin_provider.dart';
import '../../widgets/debug_tap_to_reveal.dart';
import '../debug/debug_log_screen.dart';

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
    Future.microtask(
        () => ref.read(userProfileProvider.notifier).loadProfile());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final profileAsync = ref.watch(userProfileProvider);
    final currentSkin = ref.watch(appThemeSkinProvider);
    final currentLanguage = ref.watch(appLanguageProvider);
    final text = AppText(currentLanguage);

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.language),
          onPressed: () => _showLanguagePicker(currentLanguage),
          tooltip: text.t('language'),
        ),
        title: Text(text.t('profile_title')),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: _handleLogout,
          ),
        ],
      ),
      body: AppSkin.background(
        child: profileAsync.when(
          data: (profile) {
            if (profile == null) {
              return Center(child: Text(text.t('not_logged_in')));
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
                    title: text.t('basic_info'),
                    children: [
                      _buildInfoTile(
                        icon: Icons.person,
                        label: text.t('username'),
                        value: profile.username,
                        theme: theme,
                      ),
                      _buildInfoTile(
                        icon: Icons.badge,
                        label: text.t('nickname'),
                        value: profile.nickname.isEmpty
                            ? text.t('not_set')
                            : profile.nickname,
                        theme: theme,
                        onTap: () => _editNickname(profile.nickname, text),
                      ),
                      _buildInfoTile(
                        icon: Icons.phone,
                        label: text.t('phone'),
                        value: _maskPhoneNumber(profile.phoneNumber),
                        theme: theme,
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // 账号信息卡片
                  _buildInfoCard(
                    title: text.t('account_info'),
                    children: [
                      _buildInfoTile(
                        icon: Icons.calendar_today,
                        label: text.t('register_time'),
                        value: _formatDate(profile.createdAt),
                        theme: theme,
                      ),
                      _buildInfoTile(
                        icon: Icons.access_time,
                        label: text.t('last_login'),
                        value: profile.lastLoginAt > 0
                            ? _formatDate(profile.lastLoginAt)
                            : text.t('never_logged_in'),
                        theme: theme,
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  _buildInfoCard(
                    title: text.t('appearance_settings'),
                    children: [
                      _buildInfoTile(
                        icon: Icons.palette_outlined,
                        label: text.t('theme_style'),
                        value: _skinLabel(currentSkin, text),
                        theme: theme,
                        onTap: () => _showSkinPicker(currentSkin, text),
                      ),
                      _buildInfoTile(
                        icon: Icons.translate,
                        label: text.t('language_settings'),
                        value: _languageLabel(currentLanguage, text),
                        theme: theme,
                        onTap: () => _showLanguagePicker(currentLanguage),
                      ),
                    ],
                  ),

                  // 删除账号
                  const SizedBox(height: 24),
                  _buildDeleteAccountButton(text, theme),

                  // 版本号（点击 10 次打开调试日志）
                  const SizedBox(height: 32),
                  Center(
                    child: DebugTapToReveal(
                      requiredTaps: 10,
                      showCountdownHint: false,
                      onUnlocked: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const DebugLogScreen(),
                          ),
                        );
                      },
                      child: Text(
                        '${AppConfig.appName} v${AppConfig.appVersion}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant
                              .withOpacity(0.4),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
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
                Text('${text.t('load_failed')}: $error'),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () =>
                      ref.read(userProfileProvider.notifier).refresh(),
                  child: Text(text.t('retry')),
                ),
              ],
            ),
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
    return Container(
      decoration: AppSkin.panelDecoration(context),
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
  Future<void> _editNickname(String currentNickname, AppText text) async {
    final controller = TextEditingController(text: currentNickname);
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(text.t('edit_nickname')),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(
            labelText: text.t('nickname'),
            hintText: text.t('nickname_hint'),
          ),
          maxLength: 50,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(text.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(text.t('confirm')),
          ),
        ],
      ),
    );

    if (result != null && mounted) {
      try {
        showLoadingDialog(context, message: text.t('saving'));
        await ref.read(userProfileProvider.notifier).updateProfile(
              nickname: result,
            );
        if (mounted) {
          Navigator.pop(context); // 关闭loading
          showSnackBar(context, text.t('nickname_updated'));
        }
      } catch (e) {
        if (mounted) {
          Navigator.pop(context); // 关闭loading
          showErrorDialog(context, text.t('update_failed'), e.toString());
        }
      }
    }
  }

  String _skinLabel(AppThemeSkin skin, AppText text) {
    switch (skin) {
      case AppThemeSkin.classic:
        return text.t('theme_classic');
      case AppThemeSkin.darkTech:
        return text.t('theme_dark_tech');
      case AppThemeSkin.stellarGray:
        return text.t('theme_stellar_gray');
    }
  }

  Future<void> _showSkinPicker(AppThemeSkin currentSkin, AppText text) async {
    final result = await showModalBottomSheet<AppThemeSkin>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            RadioListTile<AppThemeSkin>(
              value: AppThemeSkin.classic,
              groupValue: currentSkin,
              title: Text(text.t('theme_classic')),
              onChanged: (value) => Navigator.pop(context, value),
            ),
            RadioListTile<AppThemeSkin>(
              value: AppThemeSkin.darkTech,
              groupValue: currentSkin,
              title: Text(text.t('theme_dark_tech')),
              onChanged: (value) => Navigator.pop(context, value),
            ),
            RadioListTile<AppThemeSkin>(
              value: AppThemeSkin.stellarGray,
              groupValue: currentSkin,
              title: Text(text.t('theme_stellar_gray')),
              onChanged: (value) => Navigator.pop(context, value),
            ),
          ],
        ),
      ),
    );

    if (result != null && mounted) {
      await ref.read(appThemeSkinProvider.notifier).setSkin(result);
    }
  }

  String _languageLabel(AppLanguage language, AppText text) {
    switch (language) {
      case AppLanguage.en:
        return text.t('language_english');
      case AppLanguage.zh:
        return text.t('language_chinese');
      case AppLanguage.ja:
        return text.t('language_japanese');
    }
  }

  Future<void> _showLanguagePicker(AppLanguage currentLanguage) async {
    final text = AppText(currentLanguage);
    final result = await showModalBottomSheet<AppLanguage>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            RadioListTile<AppLanguage>(
              value: AppLanguage.en,
              groupValue: currentLanguage,
              title: Text(text.t('language_english')),
              onChanged: (value) => Navigator.pop(context, value),
            ),
            RadioListTile<AppLanguage>(
              value: AppLanguage.zh,
              groupValue: currentLanguage,
              title: Text(text.t('language_chinese')),
              onChanged: (value) => Navigator.pop(context, value),
            ),
            RadioListTile<AppLanguage>(
              value: AppLanguage.ja,
              groupValue: currentLanguage,
              title: Text(text.t('language_japanese')),
              onChanged: (value) => Navigator.pop(context, value),
            ),
          ],
        ),
      ),
    );

    if (result != null && mounted) {
      await ref.read(appLanguageProvider.notifier).setLanguage(result);
    }
  }

  /// 显示头像操作选项
  Future<void> _showAvatarActionSheet() async {
    if (!mounted) return;
    final text = AppText(ref.read(appLanguageProvider));

    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: Text(text.t('pick_from_gallery')),
              onTap: () async {
                Navigator.pop(context);
                await _pickAndUploadAvatar(ImageSource.gallery);
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera),
              title: Text(text.t('take_photo')),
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
    final text = AppText(ref.read(appLanguageProvider));
    final file = await _imagePicker.pickImage(
      source: source,
      maxWidth: 1024,
      maxHeight: 1024,
      imageQuality: 85,
    );

    if (file == null || !mounted) return;

    try {
      showLoadingDialog(context, message: text.t('uploading_avatar'));
      await ref.read(userProfileProvider.notifier).updateAvatarFile(file);
      if (mounted) {
        Navigator.pop(context); // 关闭loading
        showSnackBar(context, text.t('avatar_updated'));
      }
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // 关闭loading
        showErrorDialog(context, text.t('upload_failed'), e.toString());
      }
    }
  }

  /// 构建删除账号按钮
  Widget _buildDeleteAccountButton(AppText text, ThemeData theme) {
    return Center(
      child: TextButton.icon(
        onPressed: () => _handleDeleteAccount(text),
        icon: const Icon(Icons.delete_forever, color: Colors.red),
        label: Text(
          text.t('delete_account'),
          style: const TextStyle(color: Colors.red),
        ),
      ),
    );
  }

  /// 处理删除账号
  Future<void> _handleDeleteAccount(AppText text) async {
    // 第一步确认
    final firstConfirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(text.t('delete_account')),
        content: Text(text.t('delete_account_warning')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(text.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: Text(text.t('delete_account_continue')),
          ),
        ],
      ),
    );

    if (firstConfirm != true || !mounted) return;

    // 第二步：输入 DELETE 确认
    final controller = TextEditingController();
    final finalConfirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(text.t('delete_account_confirm_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(text.t('delete_account_confirm_hint')),
            const SizedBox(height: 16),
            TextField(
              controller: controller,
              decoration: const InputDecoration(
                hintText: 'DELETE',
                border: OutlineInputBorder(),
              ),
              autofocus: true,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(text.t('cancel')),
          ),
          TextButton(
            onPressed: () {
              if (controller.text == 'DELETE') {
                Navigator.pop(context, true);
              }
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: Text(text.t('delete_account_final')),
          ),
        ],
      ),
    );

    if (finalConfirm != true || !mounted) return;

    // 执行删除
    try {
      showLoadingDialog(context, message: text.t('delete_account_loading'));
      await _authService.deleteAccount();
      if (!mounted) return;
      Navigator.pop(context); // 关闭loading
      ref.read(currentUserProvider.notifier).state = null;
      Navigator.pushReplacementNamed(context, '/login');
    } catch (e) {
      if (mounted) {
        Navigator.pop(context); // 关闭loading
        showErrorDialog(
            context, text.t('delete_account_failed'), e.toString());
      }
    }
  }

  /// 退出登录
  Future<void> _handleLogout() async {
    final text = AppText(ref.read(appLanguageProvider));
    final confirmed = await showConfirmDialog(
      context,
      text.t('logout_title'),
      text.t('logout_confirm'),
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
