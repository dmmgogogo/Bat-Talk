import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'dart:math' as math;
import '../../../utils/exceptions.dart';
import '../../../models/user_profile.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/auth_provider.dart';
import '../../../providers/user_provider.dart';
import '../../../services/auth_service.dart';
import '../../../services/support_service.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/debug_log_buffer.dart';
import '../../../config/app_config.dart';
import '../../desktop/desktop_logout_dialog.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../theme/theme_skin_provider.dart';
import '../../widgets/debug_tap_to_reveal.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/safety_waveform.dart';
import '../../widgets/update_tile.dart';
import '../auth/set_password_screen.dart';
import '../debug/debug_log_screen.dart';
import '../devices/device_list_screen.dart';
import '../help/help_feedback_screen.dart';
import '../migration/export_migration_screen.dart';

class ProfileScreen extends ConsumerStatefulWidget {
  const ProfileScreen({super.key});

  @override
  ConsumerState<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends ConsumerState<ProfileScreen> {
  static const List<double> _supportAmounts = [
    1,
    5,
    10,
    50,
    100,
    300,
    500,
    1000,
  ];

  final ImagePicker _imagePicker = ImagePicker();
  final AuthService _authService = AuthService();
  final SupportService _supportService = SupportService();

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

    // 声呐皮肤：无 AppBar，内联大标题 + 结构化「我的」布局。早返回以保证其它皮肤原样。
    if (isSonarSkin(context)) {
      return _buildSonarProfile(
          theme, profileAsync, currentSkin, currentLanguage, text);
    }

    return Scaffold(
      body: AppSkin.background(
        child: profileAsync.when(
          data: (profile) {
            if (profile == null) {
              return Center(child: Text(text.t('not_logged_in')));
            }

            return RefreshIndicator(
              onRefresh: () => ref.read(userProfileProvider.notifier).refresh(),
              child: ListView(
                padding: EdgeInsets.fromLTRB(
                    16, MediaQuery.paddingOf(context).top + 12, 16, 100),
                children: [
                  // 头像区域
                  _buildAvatarSection(profile, theme, text),
                  const SizedBox(height: 14),

                  // 基本信息卡片
                  _buildInfoCard(
                    title: '',
                    children: [
                      _buildInfoTile(
                        icon: Icons.emoji_emotions_outlined,
                        label: text.t('emoji_status'),
                        value: profile.emojiStatus.isNotEmpty
                            ? profile.emojiStatus
                            : text.t('emoji_status_hint'),
                        theme: theme,
                        onTap: () => _showEmojiPicker(profile, text),
                      ),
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
                        trailingLabel: text.t('edit_nickname'),
                      ),
                      _buildInfoTile(
                        icon: Icons.phone,
                        label: text.t('phone'),
                        value: _maskPhoneNumber(profile.phoneNumber),
                        theme: theme,
                      ),
                      _buildInfoTile(
                        icon: Icons.lock_outline,
                        label: text.t('login_password_label'),
                        value: _accountHasPassword
                            ? '••••••••'
                            : text.t('password_not_set'),
                        theme: theme,
                        onTap: _openChangePassword,
                        trailingLabel: _accountHasPassword
                            ? text.t('change_password_title')
                            : text.t('set_password_action'),
                      ),
                      _buildInfoTile(
                        icon: Icons.phonelink_setup,
                        label: text.t('migration_export_title'),
                        value: '',
                        theme: theme,
                        onTap: _openMigrationExport,
                      ),
                      _buildInfoTile(
                        icon: Icons.devices,
                        label: text.t('md_list_title'),
                        value: '',
                        theme: theme,
                        onTap: _openDeviceList,
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // 账号信息卡片
                  _buildInfoCard(
                    title: '',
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
                    title: '',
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
                      _buildSwitchTile(
                        icon: Icons.visibility_outlined,
                        label: text.t('notification_preview'),
                        subtitle: text.t('notification_preview_hint'),
                        value: profile.notificationPreview,
                        theme: theme,
                        onChanged: (val) => _toggleNotificationPreview(val),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  // 帮助与反馈（官方账号入口）
                  _buildInfoCard(
                    title: '',
                    children: [
                      _buildInfoTile(
                        icon: Icons.help_outline,
                        label: text.t('section_support'),
                        value: text.t('help_feedback'),
                        theme: theme,
                        onTap: _openHelpFeedback,
                      ),
                    ],
                  ),
                  if (DesktopCaps.isDesktop) ...[
                    const SizedBox(height: 16),
                    _buildInfoCard(
                      title: '',
                      children: [
                        Column(children: [
                          _buildInfoTile(
                            icon: Icons.info_outline,
                            label: text.t('about_version'),
                            value: AppConfig.appVersion,
                            theme: theme,
                          ),
                          const UpdateTile(),
                        ]),
                      ],
                    ),
                  ] else ...[
                    const SizedBox(height: 16),
                    _buildInfoCard(
                        title: '', children: const [UpdateTile()]),
                  ],

                  // 登出 / 删除账号
                  const SizedBox(height: 24),
                  FractionallySizedBox(
                    widthFactor: 0.5,
                    child: _buildLogoutButton(text, theme),
                  ),
                  const SizedBox(height: 16),
                  FractionallySizedBox(
                    widthFactor: 0.5,
                    child: _buildDeleteAccountButton(text, theme),
                  ),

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
                              .withValues(alpha: 0.4),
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
                Text('${text.t('load_failed')}: ${errorText(error)}'),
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

  // ===== 声呐皮肤：结构化「我的」屏 =====

  /// 声呐皮肤下的整屏骨架（无 AppBar，底栏由 home 提供）。
  Widget _buildSonarProfile(
    ThemeData theme,
    AsyncValue<UserProfile?> profileAsync,
    AppThemeSkin currentSkin,
    AppLanguage currentLanguage,
    AppText text,
  ) {
    return Scaffold(
      body: profileAsync.when(
        data: (profile) {
          if (profile == null) {
            return Center(child: Text(text.t('not_logged_in')));
          }
          return RefreshIndicator(
            onRefresh: () => ref.read(userProfileProvider.notifier).refresh(),
            child: _sonarProfileBody(
                profile, theme, currentSkin, currentLanguage, text),
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, stack) => Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline, size: 64, color: Colors.red),
              const SizedBox(height: 16),
              Text('${text.t('load_failed')}: ${errorText(error)}'),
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
    );
  }

  /// 声呐皮肤「我的」内容：大标题、资料头、身份波形、设置列表、退出、版本号。
  Widget _sonarProfileBody(
    UserProfile profile,
    ThemeData theme,
    AppThemeSkin currentSkin,
    AppLanguage currentLanguage,
    AppText text,
  ) {
    final cs = theme.colorScheme;
    // 头像/波形种子用稳定身份标识（用户名），非任何安全值。
    final seed = profile.username;
    final monogram = profile.displayName.isNotEmpty
        ? profile.displayName[0].toUpperCase()
        : 'U';

    return ListView(
      padding: EdgeInsets.only(
        bottom: MediaQuery.paddingOf(context).bottom + 110,
      ),
      children: [
        // 顶部：只留右上角编辑圆钮（不放页面标题，把空间让给居中的资料头）
        Padding(
          padding: EdgeInsets.fromLTRB(
              24, MediaQuery.paddingOf(context).top + 10, 16, 0),
          child: Row(
            children: [
              const Spacer(),
              _sonarRoundIconButton(
                Icons.edit_outlined,
                () => _editNickname(profile.nickname, text),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        // 资料头：大圆头像 + 昵称(+ 心情 emoji) + 「手机号 · @handle」，整体居中（对齐 Telegram）
        Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              children: [
                GestureDetector(
                  onTap: _showAvatarActionSheet,
                  child: SkinAvatar(
                    seed: seed,
                    label: monogram,
                    size: 96,
                    avatarUrl: profile.avatarUrl,
                    echoRing: true,
                    circle: true,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Flexible(
                      child: Text(
                        profile.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.4,
                          color: cs.onSurface,
                        ),
                      ),
                    ),
                    if (profile.emojiStatus.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(profile.emojiStatus,
                          style: const TextStyle(fontSize: 20)),
                    ],
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  // 手机号已在这里展示，账号分组内不再重复列一行；
                  // 未绑定手机号时只留 @handle，不留空的分隔点。
                  _sonarIdentityLine(profile),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: sonarMono(context, fontSize: 13, color: cs.primary),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        // 赞助入口：整条醒目卡片（免费项目靠赞助维持，需要高可见度）
        if (DesktopCaps.iap) ...[
          _sonarSupportCard(profile, theme, text),
          const SizedBox(height: 18),
        ],
        Divider(height: 1, thickness: 1, color: theme.dividerColor),
        const SizedBox(height: 20),
        // 身份波形区：指纹图标 + 标题 + 波形 + 提示（装饰性身份标记，非安全校验；不显示编造 hex）
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.fingerprint, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  Text(
                    text.t('sonar_my_safety_code'),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: cs.primary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              SafetyWaveform(seed: seed, color: cs.primary, height: 46),
              const SizedBox(height: 14),
              Text(
                text.t('sonar_safety_hint'),
                style: TextStyle(
                  fontSize: 12,
                  height: 1.7,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        // 设置列表按语义分组，每组包成带边框的圆角区块（iOS inset grouped 风格）
        _sonarSection(text.t('section_account'), [
          _sonarSettingRow(
            icon: Icons.emoji_emotions_outlined,
            label: text.t('emoji_status'),
            value: profile.emojiStatus.isNotEmpty
                ? profile.emojiStatus
                : text.t('emoji_status_hint'),
            onTap: () => _showEmojiPicker(profile, text),
          ),
          _sonarSettingRow(
            icon: Icons.calendar_today,
            label: text.t('register_time'),
            value: _formatDate(profile.createdAt),
            wrapValue: true,
          ),
          _sonarSettingRow(
            icon: Icons.access_time,
            label: text.t('last_login'),
            value: profile.lastLoginAt > 0
                ? _formatDate(profile.lastLoginAt)
                : text.t('never_logged_in'),
            wrapValue: true,
          ),
          _sonarSettingRow(
            icon: Icons.lock_outline,
            label: text.t('login_password_label'),
            value: _accountHasPassword ? '••••••••' : text.t('password_not_set'),
            onTap: _openChangePassword,
          ),
          _sonarSettingRow(
            icon: Icons.phonelink_setup,
            label: text.t('migration_export_title'),
            value: '',
            onTap: _openMigrationExport,
          ),
          _sonarSettingRow(
            icon: Icons.devices,
            label: text.t('md_list_title'),
            value: '',
            onTap: _openDeviceList,
          ),
        ]),
        const SizedBox(height: 22),
        _sonarSection(text.t('section_preferences'), [
          _sonarSettingRow(
            icon: Icons.palette_outlined,
            label: text.t('theme_style'),
            value: _skinLabel(currentSkin, text),
            onTap: () => _showSkinPicker(currentSkin, text),
          ),
          _sonarSettingRow(
            icon: Icons.translate,
            label: text.t('language_settings'),
            value: _languageLabel(currentLanguage, text),
            onTap: () => _showLanguagePicker(currentLanguage),
          ),
          _sonarSettingRow(
            icon: Icons.visibility_outlined,
            label: text.t('notification_preview'),
            trailing: Switch.adaptive(
              value: profile.notificationPreview,
              onChanged: _toggleNotificationPreview,
            ),
          ),
        ]),
        const SizedBox(height: 22),
        _sonarSection(text.t('section_support'), [
          if (DesktopCaps.iap)
            _sonarSettingRow(
              icon: Icons.bolt,
              label: text.t('support_me'),
              onTap: () => _showSupportSheet(profile, text),
            ),
          _sonarSettingRow(
            icon: Icons.help_outline,
            label: text.t('help_feedback'),
            onTap: _openHelpFeedback,
          ),
        ]),
        if (DesktopCaps.isDesktop) ...[
          const SizedBox(height: 22),
          _sonarSection(text.t('about_title'), [
            Column(children: [
              _sonarSettingRow(
                icon: Icons.info_outline,
                label: text.t('about_version'),
                value: AppConfig.appVersion,
              ),
              const UpdateTile(),
            ]),
          ]),
        ] else ...[
          const SizedBox(height: 22),
          _sonarSection(text.t('about_title'), const [UpdateTile()]),
        ],
        const SizedBox(height: 28),
        // 退出登录（居中，muted）
        Center(
          child: TextButton.icon(
            onPressed: _handleLogout,
            icon: Icon(Icons.logout, size: 18, color: cs.onSurfaceVariant),
            label: Text(
              text.t('logout'),
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
          ),
        ),
        // 删除账号：低强调入口（与其它皮肤保持一致，满足可删号合规要求）。
        Center(
          child: TextButton(
            onPressed: () => _handleDeleteAccount(text),
            child: Text(
              text.t('delete_account'),
              style: TextStyle(
                fontSize: 12.5,
                color: cs.error.withValues(alpha: 0.8),
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),
        // 版本号（点击 10 次打开调试日志）
        Center(
          child: DebugTapToReveal(
            requiredTaps: 10,
            showCountdownHint: false,
            onUnlocked: () {
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const DebugLogScreen()),
              );
            },
            child: Text(
              '${AppConfig.appName} v${AppConfig.appVersion}',
              style: sonarMono(
                context,
                fontSize: 11,
                color: cs.onSurfaceVariant.withValues(alpha: 0.5),
              ),
            ),
          ),
        ),
        const SizedBox(height: 16),
      ],
    );
  }

  /// 声呐皮肤圆形图标按钮（标题行右上角用）。
  Widget _sonarRoundIconButton(IconData icon, VoidCallback onTap) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHighest,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(9),
          child: Icon(icon, size: 20, color: cs.onSurfaceVariant),
        ),
      ),
    );
  }

  /// 资料头副行：「手机号 · @用户名」，未绑定手机号时只显示 @用户名。
  String _sonarIdentityLine(UserProfile profile) {
    final phone = _maskPhoneNumber(profile.phoneNumber).trim();
    final handle = '@${profile.username}';
    return phone.isEmpty ? handle : '$phone · $handle';
  }

  /// 声呐皮肤设置分组：小字标题 + 带边框的圆角区块，块内行之间用内缩分隔线。
  Widget _sonarSection(String label, List<Widget> rows) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(30, 0, 30, 8),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.6,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
        Container(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: theme.dividerColor),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (var i = 0; i < rows.length; i++) ...[
                // 分隔线从文案处起（左缩 = 行内边距 16 + 图标 20 + 间距 16）
                if (i > 0)
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: 52,
                    color: theme.dividerColor,
                  ),
                rows[i],
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// 声呐皮肤赞助卡片：整条高亮入口。已赞助者展示等级徽章，其余展示副标 + chevron。
  Widget _sonarSupportCard(
      UserProfile profile, ThemeData theme, AppText text) {
    final cs = theme.colorScheme;
    final supportLevel = _resolveSupportLevel(profile);
    final isSupporter = profile.isSupporter && supportLevel > 0;

    return Padding(
      // 与下方设置分组卡片同宽对齐
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: InkWell(
        onTap: () => _showSupportSheet(profile, text),
        borderRadius: BorderRadius.circular(16),
        child: Container(
          // 右边距与下方各行相同，箭头对齐
          padding: const EdgeInsets.fromLTRB(14, 9, 16, 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            color: cs.primary.withValues(alpha: 0.08),
            border: Border.all(
              color: cs.primary.withValues(alpha: 0.30),
            ),
          ),
          child: Row(
            children: [
              Icon(Icons.bolt, size: 18, color: cs.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isSupporter
                          ? _supportLevelName(supportLevel, text)
                          : text.t('support_me'),
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      text.t('support_card_subtitle'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.3,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (isSupporter)
                _AnimatedSupportBadge(level: supportLevel)
              else
                Icon(Icons.chevron_right,
                    size: 18, color: cs.primary.withValues(alpha: 0.7)),
            ],
          ),
        ),
      ),
    );
  }

  void _openHelpFeedback() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const HelpFeedbackScreen()),
    );
  }

  /// 声呐皮肤紧凑设置行：图标 + 标题 + 右值/开关 + chevron。
  /// 行间分隔线与外框由 [_sonarSection] 负责。
  Widget _sonarSettingRow({
    required IconData icon,
    required String label,
    String? value,
    VoidCallback? onTap,
    Widget? trailing,
    // 桌面左栏窄：[value] 要完整显示，和 [label] 一行放不下时换到下一行
    bool wrapValue = false,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (wrapValue && DesktopLayout.enabled && value != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
        child: Row(
          children: [
            Icon(icon, size: 20, color: cs.onSurfaceVariant),
            const SizedBox(width: 16),
            Expanded(
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 3,
                children: [
                  Text(label,
                      style: TextStyle(fontSize: 14.5, color: cs.onSurface)),
                  Text(value,
                      style:
                          TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                ],
              ),
            ),
          ],
        ),
      );
    }
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
        child: Row(
          children: [
            Icon(icon, size: 20, color: cs.onSurfaceVariant),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                label,
                style: TextStyle(fontSize: 14.5, color: cs.onSurface),
              ),
            ),
            if (value != null && value.isNotEmpty) ...[
              const SizedBox(width: 12),
              // 不能用 Flexible：文字不满时剩下的空白会留在箭头右边
              Expanded(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                ),
              ),
            ],
            if (trailing != null) trailing,
            if (onTap != null && trailing == null) ...[
              const SizedBox(width: 6),
              Icon(Icons.chevron_right,
                  size: 18,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
            ],
          ],
        ),
      ),
    );
  }

  /// 构建头像区域
  Widget _buildAvatarSection(
      UserProfile profile, ThemeData theme, AppText text) {
    final supportLevel = _resolveSupportLevel(profile);
    final isSupporter = profile.isSupporter && supportLevel > 0;

    return Center(
      child: Column(
        children: [
          Stack(
            children: [
              CircleAvatar(
                radius: 50,
                backgroundColor: theme.colorScheme.primaryContainer,
                // 服务器给的是相对路径，要补成完整地址才能加载
                backgroundImage: profile.avatarUrl.isNotEmpty
                    ? NetworkImage(AppConfig.resolveFileUrl(profile.avatarUrl))
                    : null,
                child: profile.avatarUrl.isEmpty
                    ? Text(
                        profile.username[0].toUpperCase(),
                        style: AppSkin.avatarMonogramStyle(fontSize: 40),
                      )
                    : null,
              ),
              Positioned(
                right: 0,
                bottom: 0,
                child: CircleAvatar(
                  radius: 16,
                  backgroundColor: theme.colorScheme.primary,
                  child: IconButton(
                    icon: Icon(
                      Icons.camera_alt,
                      size: 16,
                      color: theme.colorScheme.onPrimary,
                    ),
                    onPressed: _showAvatarActionSheet,
                    padding: EdgeInsets.zero,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flexible(
                child: Text(
                  profile.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              if (profile.emojiStatus.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  profile.emojiStatus,
                  style: const TextStyle(fontSize: 22),
                ),
              ],
              if (DesktopCaps.iap) ...[
                const SizedBox(width: 8),
                if (isSupporter)
                  _AnimatedSupportBadge(
                    level: supportLevel,
                  )
                else
                  _ShakySupportBadge(
                    label: text.t('support_me'),
                    secondaryColor: theme.colorScheme.secondary,
                    primaryColor: theme.colorScheme.primary,
                    onTap: () => _showSupportSheet(profile, text),
                  ),
              ],
            ],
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

  int _resolveSupportLevel(UserProfile profile) {
    if (profile.supportLevel > 0) {
      return profile.supportLevel.clamp(1, 9);
    }
    return _resolveVipLevel(profile.supportTotalAmount);
  }

  String _supportLevelName(int level, AppText text) {
    return switch (level) {
      1 => text.t('support_level_1'),
      2 => text.t('support_level_2'),
      3 => text.t('support_level_3'),
      4 => text.t('support_level_4'),
      5 => text.t('support_level_5'),
      _ => 'VIP$level',
    };
  }

  /// 构建信息卡片
  Widget _buildInfoCard({
    required String title,
    required List<Widget> children,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(left: 12, bottom: 8),
            child: Text(
              title.toUpperCase(),
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.6,
              ),
            ),
          ),
        ],
        Container(
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: cs.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (int i = 0; i < children.length; i++) ...[
                children[i],
                if (i < children.length - 1)
                  Divider(
                    height: 0.5,
                    thickness: 0.5,
                    indent: 52,
                    color: cs.outlineVariant.withValues(alpha: 0.5),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// 构建信息行
  Widget _buildInfoTile({
    required IconData icon,
    required String label,
    required String value,
    required ThemeData theme,
    VoidCallback? onTap,
    String? trailingLabel,
  }) {
    final cs = theme.colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            if (onTap != null && trailingLabel != null) ...[
              const SizedBox(width: 10),
              Text(
                trailingLabel,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.primary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
            if (onTap != null && trailingLabel == null)
              Icon(
                Icons.chevron_right,
                size: 20,
                color: cs.onSurfaceVariant.withValues(alpha: 0.5),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSwitchTile({
    required IconData icon,
    required String label,
    required String subtitle,
    required bool value,
    required ThemeData theme,
    required ValueChanged<bool> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(
        children: [
          Icon(icon, size: 20, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant.withAlpha(150),
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          Switch.adaptive(
            value: value,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  /// 关掉 showLoadingDialog。它开在根导航上，桌面上本页在左栏的导航里，
  /// 用 Navigator.pop(context) 关掉的是本页。
  void _closeLoading() =>
      Navigator.of(context, rootNavigator: true).pop();

  void _toggleNotificationPreview(bool value) async {
    try {
      await ref
          .read(userProfileProvider.notifier)
          .updateProfile(notificationPreview: value);
    } catch (_) {}
  }

  static const List<String> _commonEmojis = [
    '😊', '😎', '🥰', '😴', '🤔', '😤', '🥳', '😇',
    '🔥', '💪', '🎯', '🚀', '✨', '🌙', '☀️', '🌈',
    '💻', '📚', '🎮', '🎵', '🏃', '🧘', '☕', '🍕',
    '❤️', '💜', '💙', '💚', '🤍', '🖤', '💛', '🧡',
  ];

  Future<void> _showEmojiPicker(UserProfile profile, AppText text) async {
    final result = await showModalBottomSheet<String>(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        text.t('emoji_status'),
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (profile.emojiStatus.isNotEmpty)
                      TextButton(
                        onPressed: () => Navigator.pop(context, ''),
                        child: Text(
                          text.t('emoji_clear'),
                          style: const TextStyle(color: Colors.red),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 8,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                  ),
                  itemCount: _commonEmojis.length,
                  itemBuilder: (context, index) {
                    final emoji = _commonEmojis[index];
                    final isSelected = emoji == profile.emojiStatus;
                    return GestureDetector(
                      onTap: () => Navigator.pop(context, emoji),
                      child: Container(
                        alignment: Alignment.center,
                        decoration: isSelected
                            ? BoxDecoration(
                                borderRadius: BorderRadius.circular(10),
                                color: theme.colorScheme.primary
                                    .withValues(alpha: 0.2),
                                border: Border.all(
                                  color: theme.colorScheme.primary,
                                  width: 1.5,
                                ),
                              )
                            : null,
                        child: Text(emoji, style: const TextStyle(fontSize: 26)),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );

    if (result == null || !mounted) return;

    try {
      showLoadingDialog(context, message: text.t('saving'));
      await ref.read(userProfileProvider.notifier).updateProfile(
            emojiStatus: result,
          );
      if (mounted) {
        _closeLoading();
        showSnackBar(context, result.isEmpty
            ? text.t('emoji_clear')
            : '$result');
      }
    } catch (e) {
      if (mounted) {
        _closeLoading();
        showErrorDialog(context, text.t('update_failed'), e.toString());
      }
    }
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
          _closeLoading();
          showSnackBar(context, text.t('nickname_updated'));
        }
      } catch (e) {
        if (mounted) {
          _closeLoading();
          showErrorDialog(context, text.t('update_failed'), e.toString());
        }
      }
    }
  }

  /// 没有密码的老账号进首页前会被要求先设，断网查不到时才会放进来；
  /// 这时密码行显示「未设置」。缓存未知（null）时按已设置处理。
  bool get _accountHasPassword => _authService.hasPassword() != false;

  /// 打开「迁移到新手机」（出迁移码）
  void _openMigrationExport() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const ExportMigrationScreen()),
    );
  }

  /// 打开登录设备列表（授权新设备、下线设备）
  void _openDeviceList() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const DeviceListScreen()),
    );
  }

  /// 打开设置/修改密码页（非强制，可返回；有密码时需验证当前密码）
  void _openChangePassword() {
    Navigator.of(context)
        .push(
          MaterialPageRoute(
            builder: (_) => const SetPasswordScreen(isForced: false),
          ),
        )
        .then((_) {
      // 设置成功后缓存变为 true，刷新密码行
      if (mounted) setState(() {});
    });
  }

  String _skinLabel(AppThemeSkin skin, AppText text) {
    switch (skin) {
      case AppThemeSkin.modernBusiness:
        return text.t('theme_modern_business');
      case AppThemeSkin.cream:
        return text.t('theme_cream');
      case AppThemeSkin.graphitePurple:
        return text.t('theme_graphite_purple');
      case AppThemeSkin.sonar:
        return text.t('theme_sonar');
      case AppThemeSkin.sonarWarm:
        return text.t('theme_sonar_warm');
      case AppThemeSkin.sonarMidnight:
        return text.t('theme_sonar_midnight');
      case AppThemeSkin.classicBlue:
        return text.t('theme_classic_blue');
      case AppThemeSkin.classicNight:
        return text.t('theme_classic_night');
    }
  }

  Future<void> _showSkinPicker(AppThemeSkin currentSkin, AppText text) async {
    final result = await showModalBottomSheet<AppThemeSkin>(
      context: context,
      // 放大字体时默认高度可能被撑爆，故允许滚动。
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final skin in selectableSkins)
                RadioListTile<AppThemeSkin>(
                  value: skin,
                  groupValue: currentSkin,
                  title: Text(_skinLabel(skin, text)),
                  onChanged: (value) => Navigator.pop(context, value),
                ),
            ],
          ),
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

  Future<void> _showSupportSheet(UserProfile profile, AppText text) async {
    final isIos = defaultTargetPlatform == TargetPlatform.iOS;
    double amount = 1;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) {
          final amountIndex = _amountIndex(amount);
          final supportLevel = _resolveVipLevel(amount);
          final levelName = _supportLevelName(supportLevel, text);
          final levelText = text
              .t('support_level_label')
              .replaceAll('{level}', supportLevel.toString());
          final sliderT = _supportAmounts.length <= 1
              ? 0.0
              : (amountIndex / (_supportAmounts.length - 1))
                  .clamp(0.0, 1.0)
                  .toDouble();
          final sliderColor = Color.lerp(
            const Color(0xFF35A8FF),
            const Color(0xFF0D4FD8),
            sliderT,
          )!;
          final amountBadgeColor = Color.lerp(
            const Color(0xFF2A8DFF),
            const Color(0xFFFF3B30),
            sliderT,
          )!;
          final moodIcon = _supportMoodIcon(amount);
          final moodColor = _supportMoodColor(amount);

          return SafeArea(
            child: Container(
              margin: const EdgeInsets.all(12),
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(22),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          text.t('support_title'),
                          style: Theme.of(context)
                              .textTheme
                              .titleLarge
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  Text(
                    text.t('support_subtitle'),
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 14),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      color: Theme.of(context)
                          .colorScheme
                          .primary
                          .withValues(alpha: 0.08),
                    ),
                    child: Row(
                      children: [
                        // 与资料页头像同一组件：相对路径要补成完整地址，裸 NetworkImage 加载不出来
                        SkinAvatar(
                          seed: profile.username,
                          label: profile.displayName.isNotEmpty
                              ? profile.displayName[0].toUpperCase()
                              : '?',
                          size: 44,
                          avatarUrl: profile.avatarUrl,
                          circle: true,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '@${profile.username}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  AnimatedContainer(
                                    duration: const Duration(milliseconds: 180),
                                    curve: Curves.easeOut,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: amountBadgeColor,
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Text(
                                      '\$${amount.toStringAsFixed(2)}',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '$levelText · $levelName',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 220),
                          transitionBuilder: (child, animation) {
                            return ScaleTransition(
                                scale: animation, child: child);
                          },
                          child: Icon(
                            moodIcon,
                            key: ValueKey<IconData>(moodIcon),
                            size: 21,
                            color: moodColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(text.t('support_drag_amount')),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: sliderColor,
                      inactiveTrackColor: sliderColor.withValues(alpha: 0.2),
                      thumbColor: sliderColor,
                      overlayColor: sliderColor.withValues(alpha: 0.2),
                      activeTickMarkColor: sliderColor,
                      inactiveTickMarkColor:
                          sliderColor.withValues(alpha: 0.35),
                    ),
                    child: Slider(
                      value: amountIndex.toDouble(),
                      min: 0,
                      max: (_supportAmounts.length - 1).toDouble(),
                      divisions: _supportAmounts.length - 1,
                      label: amount.toStringAsFixed(0),
                      onChanged: (value) {
                        final nextAmount = _supportAmounts[value.round()];
                        setSheetState(() => amount = nextAmount);
                      },
                    ),
                  ),
                  Text(
                    isIos
                        ? text.t('support_payment_ios')
                        : text.t('support_payment_android'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 14),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: sliderColor,
                        foregroundColor: Colors.white,
                      ),
                      onPressed: () => _onSupportPay(
                        amount,
                        isIos,
                        text,
                        sheetContext: context,
                      ),
                      child: Text(text.t('support_pay_now')),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _onSupportPay(
    double amount,
    bool isIos,
    AppText text, {
    required BuildContext sheetContext,
  }) async {
    void logStep(String message) {
      final line =
          '[IAP] ${DateTime.now().toIso8601String().substring(11, 19)} $message';
      DebugLogBuffer.instance.add(line);
    }

    if (!isIos) {
      Navigator.pop(sheetContext);
      showSnackBar(
        context,
        '${text.t('support_payment_pending')} (Stripe, \$${amount.toStringAsFixed(2)})',
      );
      return;
    }

    showLoadingDialog(context, message: text.t('support_payment_processing'));
    try {
      await _supportService.purchaseIOSSupport(
        amount: amount,
        onDebugEvent: logStep,
      );
      if (mounted) {
        _closeLoading();
      }
      if (sheetContext.mounted) {
        Navigator.pop(sheetContext); // support sheet
      }
      if (mounted) {
        showSnackBar(
          context,
          '${text.t('support_payment_success')} \$${amount.toStringAsFixed(2)}',
        );
      }
    } catch (e) {
      logStep('error=$e');
      if (mounted) {
        _closeLoading();
        showSnackBar(
          context,
          '${text.t('support_payment_failed')}: ${errorText(e)}',
        );
      }
    }
  }

  double _nearestSupportAmount(double amount) {
    var nearest = _supportAmounts.first;
    var minDiff = (amount - nearest).abs();
    for (final candidate in _supportAmounts.skip(1)) {
      final diff = (amount - candidate).abs();
      if (diff < minDiff) {
        minDiff = diff;
        nearest = candidate;
      }
    }
    return nearest;
  }

  int _amountIndex(double amount) {
    for (var i = 0; i < _supportAmounts.length; i++) {
      if ((_supportAmounts[i] - amount).abs() < 0.001) {
        return i;
      }
    }
    return _supportAmounts.indexOf(_nearestSupportAmount(amount));
  }

  int _resolveVipLevel(double totalAmount) {
    if (totalAmount >= 1000) return 9;
    if (totalAmount >= 500) return 8;
    if (totalAmount >= 300) return 7;
    if (totalAmount >= 100) return 6;
    if (totalAmount >= 50) return 5;
    if (totalAmount >= 30) return 4;
    if (totalAmount >= 10) return 3;
    if (totalAmount >= 5) return 2;
    if (totalAmount >= 1) return 1;
    return 0;
  }

  IconData _supportMoodIcon(double amount) {
    if (amount < 5) return Icons.sentiment_satisfied_alt;
    if (amount < 10) return Icons.sentiment_very_satisfied;
    if (amount < 50) return Icons.emoji_emotions;
    if (amount < 100) return Icons.celebration_rounded;
    if (amount < 300) return Icons.local_fire_department_rounded;
    if (amount < 500) return Icons.whatshot;
    if (amount < 1000) return Icons.rocket_launch_rounded;
    return Icons.auto_awesome_rounded;
  }

  Color _supportMoodColor(double amount) {
    if (amount < 5) return const Color(0xFF6FE3FF);
    if (amount < 10) return const Color(0xFF55CBFF);
    if (amount < 50) return const Color(0xFF43B3FF);
    if (amount < 100) return const Color(0xFF3E8FFF);
    if (amount < 300) return const Color(0xFF8F7BFF);
    if (amount < 500) return const Color(0xFFFFA23F);
    if (amount < 1000) return const Color(0xFFFF7C61);
    return const Color(0xFFFF5C72);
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
            if (DesktopCaps.camera)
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
        _closeLoading();
        showSnackBar(context, text.t('avatar_updated'));
      }
    } catch (e) {
      if (mounted) {
        _closeLoading();
        showErrorDialog(context, text.t('upload_failed'), e.toString());
      }
    }
  }

  /// 构建删除账号按钮
  Widget _buildDeleteAccountButton(AppText text, ThemeData theme) {
    return ElevatedButton.icon(
      onPressed: () => _handleDeleteAccount(text),
      icon: const Icon(Icons.delete_forever, color: Colors.white, size: 18),
      label: Text(
        text.t('delete_account'),
        style: const TextStyle(color: Colors.white),
      ),
      style: ElevatedButton.styleFrom(
        backgroundColor: Colors.red,
        foregroundColor: Colors.white,
        elevation: 0,
        shadowColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
        minimumSize: const Size(double.infinity, 48),
        alignment: Alignment.center,
      ),
    );
  }

  Widget _buildLogoutButton(AppText text, ThemeData theme) {
    return ElevatedButton.icon(
      onPressed: _handleLogout,
      icon: Icon(Icons.logout, color: theme.colorScheme.onSurface, size: 18),
      label: Text(
        text.t('logout'),
        style: TextStyle(color: theme.colorScheme.onSurface),
      ),
      style: ElevatedButton.styleFrom(
        backgroundColor: theme.colorScheme.surfaceContainerHighest,
        foregroundColor: theme.colorScheme.onSurface,
        elevation: 0,
        shadowColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
        minimumSize: const Size(double.infinity, 48),
        alignment: Alignment.center,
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
      _closeLoading();
      ref.read(currentUserProvider.notifier).state = null;
      Navigator.of(context, rootNavigator: true)
          .pushReplacementNamed('/login');
    } catch (e) {
      if (mounted) {
        _closeLoading();
        showErrorDialog(context, text.t('delete_account_failed'), e.toString());
      }
    }
  }

  /// 退出登录
  Future<void> _handleLogout() async {
    final text = AppText(ref.read(appLanguageProvider));
    final confirmed = await (DesktopCaps.isDesktop
        ? showDesktopLogoutDialog(context, text)
        : showConfirmDialog(
            context,
            text.t('logout_title'),
            text.t('logout_confirm'),
          ));

    if (confirmed == true && mounted) {
      await _authService.logout(wipeKeys: true);
      if (!mounted) return;
      ref.read(currentUserProvider.notifier).state = null;
      Navigator.of(context, rootNavigator: true)
          .pushReplacementNamed('/login');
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

class _AnimatedSupportBadge extends StatefulWidget {
  final int level;

  const _AnimatedSupportBadge({
    required this.level,
  });

  @override
  State<_AnimatedSupportBadge> createState() => _AnimatedSupportBadgeState();
}

class _AnimatedSupportBadgeState extends State<_AnimatedSupportBadge>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _controller;
  bool _isInForeground = true;
  bool _isAnimating = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1500),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isInForeground = state == AppLifecycleState.resumed;
    _syncAnimation();
  }

  void _syncAnimation() {
    final shouldAnimate = _isInForeground && TickerMode.of(context);
    if (shouldAnimate == _isAnimating) return;
    _isAnimating = shouldAnimate;
    if (_isAnimating) {
      _controller.repeat(reverse: true);
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _syncAnimation();
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final scale = 0.96 + (_controller.value * 0.08);
        return Transform.scale(
          scale: scale,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              gradient: LinearGradient(
                colors: [
                  Color.lerp(
                    const Color(0xFF47D7FF),
                    const Color(0xFFFFD56A),
                    _controller.value,
                  )!,
                  Color.lerp(
                    const Color(0xFF7A7BFF),
                    const Color(0xFFFF6A8B),
                    _controller.value,
                  )!,
                ],
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.workspace_premium,
                  size: 14,
                  color: Colors.white,
                ),
                const SizedBox(width: 4),
                Text(
                  'Lv.${widget.level}',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ShakySupportBadge extends StatefulWidget {
  final String label;
  final Color secondaryColor;
  final Color primaryColor;
  final VoidCallback onTap;

  const _ShakySupportBadge({
    required this.label,
    required this.secondaryColor,
    required this.primaryColor,
    required this.onTap,
  });

  @override
  State<_ShakySupportBadge> createState() => _ShakySupportBadgeState();
}

class _ShakySupportBadgeState extends State<_ShakySupportBadge>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _controller;
  bool _isInForeground = true;
  bool _isAnimating = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2800),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isInForeground = state == AppLifecycleState.resumed;
    _syncAnimation();
  }

  void _syncAnimation() {
    final shouldAnimate = _isInForeground && TickerMode.of(context);
    if (shouldAnimate == _isAnimating) return;
    _isAnimating = shouldAnimate;
    if (_isAnimating) {
      _controller.repeat();
    } else {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _syncAnimation();
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = _controller.value;
        final burst = (t - 0.78) / 0.17;
        final burstActive = burst >= 0 && burst <= 1;
        final x = burstActive ? math.sin(burst * 10 * math.pi) * 2.6 : 0.0;
        final scale =
            burstActive ? 1.0 + (0.03 * (1 - (burst - 0.5).abs())) : 1.0;

        return Transform.translate(
          offset: Offset(x, 0),
          child: Transform.scale(
            scale: scale,
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(14),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  gradient: LinearGradient(
                    colors: [
                      widget.secondaryColor.withValues(alpha: 0.26),
                      widget.primaryColor.withValues(alpha: 0.22),
                    ],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  border: Border.all(
                    color: widget.secondaryColor.withValues(alpha: 0.75),
                    width: 1.2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: widget.secondaryColor.withValues(alpha: 0.3),
                      blurRadius: 12,
                      spreadRadius: 0.5,
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.bolt,
                      size: 13,
                      color: widget.secondaryColor,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      widget.label,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: widget.secondaryColor,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.2,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
