import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/auth_service.dart';
import '../../../utils/dialogs.dart';
import '../../desktop/desktop_logout_dialog.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

/// 设置 / 修改登录密码
///
/// isForced=true：没有密码的老账号进首页之前强制设置，不显示旧密码框，不可返回（唯一出口是登出）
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
  final AuthService _authService = AuthService();

  bool _isLoading = false;
  bool _obscurePassword = true;
  String? _errorMessage;

  /// 账号当前是否已有密码（缓存值，冷启动时已用 /auth/profile 刷新）。
  /// 未知时按「有密码」处理，保持原有的旧密码校验。
  bool _accountHasPassword = true;

  /// 只有「主动修改」且账号确实有密码时才需要填当前密码。
  /// 管理员置空 password_hash 后账号无密码可填，后端也允许 old_password 为空。
  bool get _needOldPassword => !widget.isForced && _accountHasPassword;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void initState() {
    super.initState();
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
    if (widget.isForced) _authService.passwordSetupPending = false;
    _oldPasswordController.dispose();
    _newPasswordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final newPassword = _newPasswordController.text;

    if (_needOldPassword && _oldPasswordController.text.isEmpty) {
      setState(() => _errorMessage = _text.t('login_password_required'));
      return;
    }
    if (newPassword.isEmpty) {
      setState(() => _errorMessage = _text.t('login_password_required'));
      return;
    }
    if (newPassword != _confirmController.text) {
      setState(() => _errorMessage = _text.t('login_password_mismatch'));
      return;
    }
    // 这里拿不到手机号，手机号相关规则交给后端校验（ValidatePassword 会带上手机号）
    final errKey = AuthService.validatePasswordKey(newPassword, '');
    if (errKey != null) {
      setState(() => _errorMessage = _text.t(errKey));
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      await _authService.setPassword(
        oldPassword: _needOldPassword ? _oldPasswordController.text : null,
        newPassword: newPassword,
      );

      if (!mounted) return;
      showSnackBar(context, _text.t('set_password_success'));

      if (widget.isForced) {
        // 设密码前一直没连 WS，拿到新 token 之后再启动
        _authService.passwordSetupPending = false;
        _authService.startPostLoginNetworkServices();
        Navigator.of(context, rootNavigator: true)
            .pushReplacementNamed('/home');
      } else {
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (!mounted) return; // 登录态失效时拦截器已打开登录页
      setState(
          () => _errorMessage = e.toString().replaceAll('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _logout() async {
    final text = _text;
    // 强制模式下用户还没有密码：开关 reject_login_without_password 打开时
    // 登出即再也登不回来（登录被 2701 拒，设置密码端点又要 token），必须警告
    final confirmed = await (DesktopCaps.isDesktop
        ? showDesktopLogoutDialog(
            context,
            text,
            warning: widget.isForced
                ? text.t('set_password_logout_warning_body')
                : null,
          )
        : showConfirmDialog(
            context,
            widget.isForced
                ? text.t('set_password_logout_warning_title')
                : text.t('logout_title'),
            widget.isForced
                ? text.t('set_password_logout_warning_body')
                : text.t('logout_confirm'),
          ));

    if (confirmed != true || !mounted) return;

    await _authService.logout(wipeKeys: true);
    if (!mounted) return;
    ref.read(currentUserProvider.notifier).state = null;
    Navigator.of(context, rootNavigator: true)
        .pushNamedAndRemoveUntil('/login', (route) => false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      // 强制设置时禁止返回（系统返回键 / iOS 侧滑），避免绕过
      canPop: !widget.isForced,
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.isForced
              ? text.t('set_password_title')
              : text.t('change_password_title')),
          automaticallyImplyLeading: !widget.isForced,
          actions: [
            if (widget.isForced)
              TextButton(
                onPressed: _isLoading ? null : _logout,
                child: Text(text.t('logout')),
              ),
          ],
        ),
        body: AppSkin.background(
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24.0),
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 460),
                  padding: const EdgeInsets.all(22),
                  decoration: AppSkin.panelDecoration(context),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (widget.isForced) ...[
                        Text(
                          text.t('set_password_desc'),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],

                      // 密码不可找回的醒目提示
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.errorContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              size: 20,
                              color: theme.colorScheme.onErrorContainer,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                text.t('set_password_warning'),
                                style: TextStyle(
                                  color: theme.colorScheme.onErrorContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 20),

                      // 当前密码（仅主动修改且账号已有密码时需要）
                      if (_needOldPassword) ...[
                        TextField(
                          controller: _oldPasswordController,
                          obscureText: _obscurePassword,
                          decoration: InputDecoration(
                            labelText: text.t('set_password_old_label'),
                            prefixIcon: const Icon(Icons.lock_outline),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],

                      TextField(
                        controller: _newPasswordController,
                        obscureText: _obscurePassword,
                        decoration: InputDecoration(
                          labelText: text.t('set_password_new_label'),
                          hintText: text.t('login_password_hint'),
                          prefixIcon: const Icon(Icons.lock),
                          suffixIcon: IconButton(
                            icon: Icon(_obscurePassword
                                ? Icons.visibility_off
                                : Icons.visibility),
                            onPressed: () => setState(
                                () => _obscurePassword = !_obscurePassword),
                          ),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),

                      TextField(
                        controller: _confirmController,
                        obscureText: _obscurePassword,
                        onSubmitted: (_) {
                          if (!_isLoading) _submit();
                        },
                        decoration: InputDecoration(
                          labelText: text.t('login_password_confirm_label'),
                          prefixIcon: const Icon(Icons.lock_outline),
                          border: const OutlineInputBorder(),
                        ),
                      ),

                      // 错误信息
                      if (_errorMessage != null) ...[
                        const SizedBox(height: 16),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.errorContainer,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            _errorMessage!,
                            style: TextStyle(
                                color: theme.colorScheme.onErrorContainer),
                          ),
                        ),
                      ],

                      const SizedBox(height: 24),
                      ElevatedButton(
                        onPressed: _isLoading ? null : _submit,
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                        child: _isLoading
                            ? const SizedBox(
                                height: 20,
                                width: 20,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Text(text.t('set_password_submit')),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
