import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/auth_provider.dart';
import '../../../providers/user_provider.dart';
import '../../../services/auth_service.dart';
import '../../../utils/dialogs.dart';
import '../../desktop/desktop_logout_dialog.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../theme/theme_skin_provider.dart';
import '../../widgets/debug_tap_to_reveal.dart';
import '../../widgets/settings/settings_dialogs.dart';
import '../../widgets/settings/settings_list.dart';
import '../../widgets/update_tile.dart';
import '../auth/set_password_screen.dart';
import '../debug/debug_log_screen.dart';
import '../devices/device_list_screen.dart';
import '../help/help_feedback_screen.dart';
import 'appearance_screen.dart';
import 'language_screen.dart';
import 'my_profile_screen.dart';
import 'profile_actions.dart';
import 'profile_header.dart';
import 'support_sheet.dart';

/// 设置主页。手机上是整页的分组卡片；电脑双栏时是左栏的平铺列表，子页面在右栏打开、
/// 对应的行高亮。
class ProfileScreen extends ConsumerStatefulWidget {
  const ProfileScreen({super.key});

  @override
  ConsumerState<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends ConsumerState<ProfileScreen>
    with ProfileActions, SupportSheet {
  final AuthService _authService = AuthService();

  /// 电脑上切到设置标签时把焦点放到列表上，按 Tab 就能走到各行；两栏的焦点范围是分开的，
  /// 不这样做焦点会一直停在右栏。
  final _listFocus = FocusNode(debugLabel: '设置列表', skipTraversal: true);
  bool _wasVisible = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(
        () => ref.read(userProfileProvider.notifier).loadProfile());
  }

  @override
  void dispose() {
    _listFocus.dispose();
    super.dispose();
  }

  /// 没有密码的老账号进首页前会被要求先设，断网查不到时才会放进来；
  /// 这时密码行显示「未设置」。缓存未知（null）时按已设置处理。
  bool get _accountHasPassword => _authService.hasPassword() != false;

  Future<void> _open(String page, Widget screen) =>
      openSettingsRoute<void>(context, page: page, builder: (_) => screen);

  void _openMyProfile() => _open('profile', const MyProfileScreen());

  Future<void> _openPassword() async {
    await _open('password', const SetPasswordScreen(isForced: false));
    // 设置成功后缓存变为 true，刷新密码行
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final sidebar = DesktopNav.isWide(context);
    // 首页的四个标签同时挂载，不在当前标签时不可见
    final visible = Visibility.of(context);
    if (sidebar && visible && !_wasVisible) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _listFocus.requestFocus();
      });
    }
    _wasVisible = visible;
    final list = ValueListenableBuilder<String?>(
      valueListenable: DesktopNav.settingsPage,
      builder: (context, page, _) => _buildList(sidebar ? page : null),
    );
    if (sidebar) {
      return Scaffold(
        appBar: AppBar(
          toolbarHeight: 56,
          centerTitle: true,
          automaticallyImplyLeading: false,
          title: Text(
            AppText(ref.watch(appLanguageProvider)).t('settings'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
        ),
        body: SettingsSidebar(
            child: Focus(focusNode: _listFocus, child: list)),
      );
    }
    return Scaffold(
      backgroundColor: SettingsColors.background(context),
      body: list,
    );
  }

  /// [current] 是右栏正开着的子页面，只有双栏时不为空。
  Widget _buildList(String? current) {
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final skin = ref.watch(appThemeSkinProvider);
    final state = ref.watch(userProfileProvider);
    final profile = state.valueOrNull;
    final hasPassword = _accountHasPassword;
    final cs = Theme.of(context).colorScheme;

    SettingsRow row(String page, IconData icon, Color color, String title,
            {String? value, VoidCallback? onTap, Widget? screen}) =>
        SettingsRow(
          icon: icon,
          iconColor: color,
          title: text.t(title),
          value: value,
          selected: current == page,
          onTap: onTap ?? () => _open(page, screen!),
        );

    final supportLevel = profile == null || !profile.isSupporter
        ? 0
        : resolveSupportLevel(profile);

    final sidebar = DesktopNav.isWide(context);
    return SettingsGap(
      gap: Tg.cardGap,
      child: SettingsListView(
      top: sidebar
          ? 6
          : MediaQuery.paddingOf(context).top + TgChat.infoAvatarTop,
      onRefresh: () => ref.read(userProfileProvider.notifier).refresh(),
      children: [
        // 资料没加载出来时，下面的设置照样能用
        if (profile == null)
          ProfileUnavailable(state: state, text: text)
        else
          ProfileHeader(
            profile: profile,
            avatarTooltip: text.t('settings_change_photo'),
            onAvatar: changeAvatar,
            onOpen: _openMyProfile,
          ),
        // 电脑左栏的头像上有相机角标
        if (!sidebar && profile != null)
          SettingsGroup(children: [
            SettingsActionRow(
              icon: Icons.add_a_photo_outlined,
              title: text.t('settings_change_photo'),
              onTap: changeAvatar,
            ),
          ]),
        SettingsGroup(children: [
          row('profile', Icons.account_circle, SettingsIconColors.red,
              'settings_my_profile',
              onTap: _openMyProfile),
        ]),
        SettingsGroup(children: [
          row('password', Icons.lock, SettingsIconColors.grey,
              hasPassword ? 'change_password_title' : 'set_password_action',
              value: hasPassword ? null : text.t('password_not_set'),
              onTap: _openPassword),
          row('devices', Icons.devices, SettingsIconColors.orange,
              'md_list_title',
              screen: const DeviceListScreen()),
        ]),
        SettingsGroup(children: [
          row('appearance', Icons.brush, SettingsIconColors.cyan,
              'appearance_settings',
              value: skinLabel(skin, text), screen: const AppearanceScreen()),
          row('language', Icons.language, SettingsIconColors.purple, 'language',
              value: languageNativeName(language),
              screen: const LanguageScreen()),
        ]),
        SettingsGroup(children: [
          if (DesktopCaps.iap)
            SettingsRow(
              icon: Icons.favorite,
              iconColor: SettingsIconColors.red,
              title: text.t('support_me'),
              trailing:
                  supportLevel > 0 ? SupportBadge(level: supportLevel) : null,
              onTap: profile == null
                  ? null
                  : () => showSupportSheet(profile, text),
            ),
          row('help', Icons.chat_bubble, SettingsIconColors.green,
              'help_feedback',
              screen: const HelpFeedbackScreen()),
          // 语言从本机读取，换语言时要重建
          UpdateTile(key: ValueKey(language)),
        ]),
        SettingsGroup(children: [
          SettingsDangerRow(
            icon: Icons.logout,
            title: text.t('logout'),
            onTap: _handleLogout,
          ),
        ]),
        Center(
          child: TextButton(
            onPressed: () => _handleDeleteAccount(text),
            child: Text(
              text.t('delete_account'),
              style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
            ),
          ),
        ),
        const SizedBox(height: 6),
        // 版本号（点击 10 次打开调试日志）
        Center(
          child: DebugTapToReveal(
            requiredTaps: 10,
            showCountdownHint: false,
            onUnlocked: () => _open('debug', const DebugLogScreen()),
            child: Text(
              '${AppConfig.appName} v${AppConfig.appVersion}',
              style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
            ),
          ),
        ),
        // 首页的底栏浮在列表上面，列表已按它的高度留白，这里再离开一段
        const SizedBox(height: 16),
      ],
      ),
    );
  }

  /// 删除账号：先说明后果，再要求输入 DELETE。
  Future<void> _handleDeleteAccount(AppText text) async {
    final confirmed = await showSettingsConfirm(
      context,
      title: text.t('delete_account'),
      messages: [text.t('delete_account_warning')],
      confirmText: text.t('delete_account_continue'),
      cancelText: text.t('cancel'),
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    final typed = await showSettingsInput(
      context,
      title: text.t('delete_account_confirm_title'),
      message: text.t('delete_account_confirm_hint'),
      placeholder: 'DELETE',
      mustEqual: 'DELETE',
      confirmText: text.t('delete_account_final'),
      cancelText: text.t('cancel'),
      destructive: true,
    );
    if (typed == null || !mounted) return;

    final closeLoading =
        showLoadingDialog(context, message: text.t('delete_account_loading'));
    try {
      await _authService.deleteAccount();
      closeLoading();
      _backToLogin();
    } catch (e) {
      closeLoading();
      if (mounted) {
        showErrorDialog(context, text.t('delete_account_failed'), e.toString());
      }
    }
  }

  Future<void> _handleLogout() async {
    final text = AppText(ref.read(appLanguageProvider));
    final confirmed = await (DesktopCaps.isDesktop
        ? showDesktopLogoutDialog(context, text)
        : showSettingsConfirm(
            context,
            title: text.t('logout_title'),
            messages: [text.t('logout_confirm')],
            confirmText: text.t('logout'),
            cancelText: text.t('cancel'),
            destructive: true,
          ));
    if (confirmed != true || !mounted) return;
    await _authService.logout(wipeKeys: true);
    _backToLogin();
  }

  void _backToLogin() {
    if (!mounted) return;
    ref.read(currentUserProvider.notifier).state = null;
    Navigator.of(context, rootNavigator: true).pushReplacementNamed('/login');
  }
}
