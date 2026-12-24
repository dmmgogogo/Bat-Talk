// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/auth_service.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../utils/dialogs.dart';
import '../../desktop/desktop_logout_dialog.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import 'key_gate_screen.dart';

/// 出错提示放在哪一行下面；[general] 放在按钮上方。
enum _ErrorAt { old, fresh, confirm, general }

/// 设置 / 修改登录密码
///
/// isForced=true：进首页之前强制设置，不可返回（唯一出口是登出）
///   - 没有密码的老账号：不显示旧密码框
///   - 用管理员生成的临时密码登录的：刚登录时直接用它，应用重启过就要填
/// isForced=false：主动修改密码，显示旧密码框，可返回
///   （账号本身没有密码时——如管理员重置过——同样不显示旧密码框）
class SetPasswordScreen extends ConsumerStatefulWidget {
  final bool isForced;

  const SetPasswordScreen({super.key, required this.isForced});

  @override
  ConsumerState<SetPasswordScreen> createState() => _SetPasswordScreenState();
}

class _SetPasswordScreenState extends ConsumerState<SetPasswordScreen> {
  final _oldPasswordController = TextEditingController();
  final _newPasswordController = TextEditingController();
  final _confirmController = TextEditingController();
  final _newFocus = FocusNode();
  final _confirmFocus = FocusNode();
  final AuthService _authService = AuthService();

  bool _isLoading = false;
  bool _obscurePassword = true;
  String? _errorMessage;
  _ErrorAt _errorAt = _ErrorAt.general;

  /// 账号当前是否已有密码（缓存值，冷启动时已用 /auth/profile 刷新）。
  /// 未知时按「有密码」处理，保持原有的旧密码校验。
  bool _accountHasPassword = true;

  /// 要改掉的是管理员生成的临时密码。
  late final bool _isTemporary;

  /// 密码已经改好，只差进入下一页。
  bool _saved = false;

  /// 「主动修改」且账号确实有密码，或临时密码不在内存里时，才需要填当前密码。
  /// 管理员置空 password_hash 后账号无密码可填，后端也允许 old_password 为空。
  bool get _needOldPassword => _isTemporary
      ? !_saved && _authService.temporaryPassword == null
      : !widget.isForced && _accountHasPassword;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void initState() {
    super.initState();
    _isTemporary = widget.isForced && _authService.mustChangePassword;
    if (widget.isForced) _authService.passwordSetupPending = true;
    final cached = _authService.hasPassword();
    _accountHasPassword = cached ?? true;
    // 缓存未知（刚升级、冷启动刷新还没回来）：向服务器确认，
    // 免得让没有密码的老账号去填一个根本不存在的当前密码。
    if (cached == null) {
      _authService.refreshHasPassword().then((has) {
        if (mounted) setState(() => _accountHasPassword = has);
      }).catchError((Object _) {});
    }
  }

  @override
  void dispose() {
    // 改好之后又被要求改的，标记属于新打开的那一页
    if (widget.isForced && !_saved) {
      _authService.passwordSetupPending = false;
      _authService.forgetTemporaryPassword();
    }
    _oldPasswordController.dispose();
    _newPasswordController.dispose();
    _confirmController.dispose();
    _newFocus.dispose();
    _confirmFocus.dispose();
    super.dispose();
  }

  void _fail(_ErrorAt at, String message) => setState(() {
        _errorAt = at;
        _errorMessage = message;
      });

  /// 这一行下面要显示的错误。
  String? _errorOf(_ErrorAt at) => _errorAt == at ? _errorMessage : null;

  void _clearError(String _) {
    if (_errorMessage != null) setState(() => _errorMessage = null);
  }

  Future<void> _submit() async {
    if (_isLoading) return;
    if (_saved) return _run(_enterApp);
    final newPassword = _newPasswordController.text;

    if (_needOldPassword && _oldPasswordController.text.isEmpty) {
      _fail(_ErrorAt.old, _text.t('login_password_required'));
      return;
    }
    if (newPassword.isEmpty) {
      _fail(_ErrorAt.fresh, _text.t('login_password_required'));
      return;
    }
    if (newPassword != _confirmController.text) {
      _fail(_ErrorAt.confirm, _text.t('login_password_mismatch'));
      return;
    }
    // 后端也不收，但只会说强度不足
    if (_isTemporary &&
        newPassword ==
            (_authService.temporaryPassword ?? _oldPasswordController.text)) {
      _fail(_ErrorAt.fresh, _text.t('temp_password_same'));
      return;
    }
    // 这里拿不到手机号，手机号相关规则交给后端校验（ValidatePassword 会带上手机号）
    final errKey = AuthService.validatePasswordKey(newPassword, '');
    if (errKey != null) {
      _fail(_ErrorAt.fresh, _text.t(errKey));
      return;
    }

    await _run(() async {
      await _authService.setPassword(
        oldPassword: _needOldPassword
            ? _oldPasswordController.text
            : (_isTemporary ? _authService.temporaryPassword : null),
        newPassword: newPassword,
      );

      if (!mounted) return;
      showSnackBar(context, _text.t('set_password_success'),
          kind: ToastKind.success);

      if (_isTemporary) {
        _saved = true;
        _authService.passwordSetupPending = false;
        await _enterApp();
      } else if (widget.isForced) {
        // 设密码前一直没连 WS，拿到新 token 之后再启动
        _authService.passwordSetupPending = false;
        _authService.startPostLoginNetworkServices();
        Navigator.of(context, rootNavigator: true)
            .pushReplacementNamed('/home');
      } else {
        Navigator.of(context).pop();
      }
    });
  }

  /// 改掉临时密码之后：登录时跳过的闸门现在过，再进首页或对应页面。
  Future<void> _enterApp() async {
    final userId = _authService.getCurrentUserId();
    if (userId == null) return; // 登录态已失效，拦截器已打开登录页
    KeyGateResult gate;
    try {
      gate = await _authService.prepareIdentityKeyAfterAuth(userId,
          isRegistration: false);
    } catch (_) {
      if (!_authService.isLoggedIn()) return;
      gate = IdentityKeyGate().localResult();
    }
    if (!mounted || !_authService.isLoggedIn()) return;
    await leaveKeyGate(context, gate);
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      await action();
    } catch (e) {
      if (!mounted) return; // 登录态失效时拦截器已打开登录页
      _fail(_ErrorAt.general, e.toString().replaceAll('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _logout() async {
    final text = _text;
    final warning = text.t(_isTemporary
        ? 'temp_password_logout_warning'
        : 'set_password_logout_warning_body');
    // 强制模式下用户还没有密码：开关 reject_login_without_password 打开时
    // 登出即再也登不回来（登录被 2701 拒，设置密码端点又要 token），必须警告
    final confirmed = await (DesktopCaps.isDesktop
        ? showDesktopLogoutDialog(
            context,
            text,
            warning: widget.isForced ? warning : null,
          )
        : showConfirmDialog(
            context,
            widget.isForced
                ? text.t('set_password_logout_warning_title')
                : text.t('logout_title'),
            widget.isForced ? warning : text.t('logout_confirm'),
            destructive: true,
          ));

    if (confirmed != true || !mounted) return;

    // 要先改密码的还没有注册过设备
    await _authService.logout(
        deactivateDevice: !_isTemporary, wipeKeys: true);
    if (!mounted) return;
    ref.read(currentUserProvider.notifier).state = null;
    Navigator.of(context, rootNavigator: true)
        .pushNamedAndRemoveUntil('/login', (route) => false);
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final forced = widget.isForced;
    final generalError = _errorOf(_ErrorAt.general);

    return PopScope(
      // 强制设置时禁止返回（系统返回键 / iOS 侧滑），避免绕过
      canPop: !forced,
      child: Scaffold(
        backgroundColor: SettingsColors.background(context),
        appBar: (forced
            ? SettingsGateAppBar(
                title: text.t(_isTemporary
                    ? 'change_password_title'
                    : 'set_password_title'),
                actionLabel: text.t('logout'),
                onAction: _isLoading ? null : _logout,
              )
            : SettingsAppBar(
                title: text.t(_accountHasPassword
                    ? 'change_password_title'
                    : 'set_password_title'))) as PreferredSizeWidget,
        body: AutofillGroup(
          child: SettingsListView(children: [
            SettingsHero(
              icon: Icons.lock_rounded,
              color: SettingsIconColors.blue,
              title: forced
                  ? text.t(_isTemporary
                      ? 'temp_password_heading'
                      : 'set_password_forced_heading')
                  : null,
              subtitle: text.t(!forced
                  ? 'set_password_other_devices'
                  : !_isTemporary
                      ? 'set_password_desc'
                      : _needOldPassword
                          ? 'temp_password_desc_ask'
                          : 'temp_password_desc'),
            ),
            // 当前密码
            if (_needOldPassword)
              SettingsGroup(children: [
                SettingsFieldRow(
                  controller: _oldPasswordController,
                  label: text.t('set_password_old_label'),
                  nextFocus: _newFocus,
                  obscure: _obscurePassword,
                  enabled: !_isLoading,
                  error: _errorOf(_ErrorAt.old),
                  onChanged: _clearError,
                  autofillHints: const [AutofillHints.password],
                ),
              ]),
            SettingsGroup(
              footer: text.t('set_password_rules'),
              children: [
                SettingsFieldRow(
                  controller: _newPasswordController,
                  focusNode: _newFocus,
                  label: text.t('set_password_new_label'),
                  nextFocus: _confirmFocus,
                  obscure: _obscurePassword,
                  onToggleObscure: () =>
                      setState(() => _obscurePassword = !_obscurePassword),
                  toggleTooltip: text.t(
                      _obscurePassword ? 'password_show' : 'password_hide'),
                  enabled: !_isLoading,
                  error: _errorOf(_ErrorAt.fresh),
                  onChanged: _clearError,
                  autofillHints: const [AutofillHints.newPassword],
                ),
                SettingsFieldRow(
                  controller: _confirmController,
                  focusNode: _confirmFocus,
                  label: text.t('login_password_confirm_label'),
                  onSubmitted: _submit,
                  obscure: _obscurePassword,
                  enabled: !_isLoading,
                  error: _errorOf(_ErrorAt.confirm),
                  onChanged: _clearError,
                  autofillHints: const [AutofillHints.newPassword],
                ),
              ],
            ),
            if (generalError != null) ...[
              SettingsErrorNotice(generalError),
              const SizedBox(height: 14),
            ],
            SettingsPrimaryButton(
              label: text.t('set_password_save'),
              loading: _isLoading,
              onPressed: _submit,
            ),
            SettingsNotes([
              if (forced)
                (Icons.devices_rounded, text.t('set_password_other_devices')),
              (Icons.info_outline_rounded, text.t('set_password_warning')),
            ]),
          ]),
        ),
      ),
    );
  }
}
