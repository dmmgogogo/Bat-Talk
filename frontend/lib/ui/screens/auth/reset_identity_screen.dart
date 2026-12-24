// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../services/auth_service.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/key_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import 'key_gate_screen.dart';
import 'migration_prompt_screen.dart';
import 'set_password_screen.dart';

/// 重置身份的确认页：写明后果，输入登录密码后才执行。
///
/// 两种入口：询问页点「重置身份」；上次重置没完成（新钥已在本机、还没确认上传），
/// 登录或冷启动直接到这里，重新输入密码后用同一把新钥重传。
/// 密码只在输入框和这次请求里，不落盘、不写日志。
class ResetIdentityScreen extends ConsumerStatefulWidget {
  const ResetIdentityScreen({super.key});

  @override
  ConsumerState<ResetIdentityScreen> createState() =>
      _ResetIdentityScreenState();
}

class _ResetIdentityScreenState extends ConsumerState<ResetIdentityScreen> {
  final _passwordController = TextEditingController();
  bool _isLoading = false;
  bool _obscurePassword = true;
  String? _errorMessage;

  /// 账号有没有登录密码。未知时按有处理，由后端判断。
  bool _hasPassword = true;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  /// 上次的重置还没完成
  bool get _resuming =>
      SignalProtocolService().pendingIdentityUpload?.reset ?? false;

  @override
  void initState() {
    super.initState();
    _hasPassword = AuthService().hasPassword() ?? true;
    // 缓存可能过时（在别的设备上设过，或被管理员清空），向服务器确认
    _refreshHasPassword();
  }

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _refreshHasPassword() async {
    try {
      final has = await AuthService().refreshHasPassword();
      if (mounted) setState(() => _hasPassword = has);
    } catch (_) {
      // 查不到就按缓存显示，提交时后端还会判断
    }
  }

  Future<void> _setPassword() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
          builder: (_) => const SetPasswordScreen(isForced: false)),
    );
    if (!mounted) return;
    setState(() {
      _hasPassword = AuthService().hasPassword() ?? true;
      _errorMessage = null;
    });
  }

  Future<void> _submit() async {
    if (_isLoading) return;
    final text = _text;
    final password = _passwordController.text;
    if (password.isEmpty) {
      setState(() => _errorMessage = text.t('login_password_required'));
      return;
    }
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final result = await IdentityKeyGate().resetIdentity(password);
      _passwordController.clear();
      if (!mounted) return;
      await leaveKeyGate(context, result);
    } catch (e) {
      if (!mounted) return;
      if (e is IdentityKeyUploadException) {
        if (e.code == IdentityKeyUploadException.codePasswordIncorrect) {
          _passwordController.clear();
        }
        if (e.code == IdentityKeyUploadException.codePasswordNotSet) {
          _passwordController.clear();
          _hasPassword = false;
          // 引导去设密码的页面靠这个缓存决定要不要填旧密码
          _refreshHasPassword();
        }
      }
      setState(() => _errorMessage = text.t(resetIdentityErrorTextKey(e)));
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// 回询问页。新钥已经生成时先归档它，否则本机有钥，不能再从旧手机迁移。
  Future<void> _back() async {
    if (_isLoading) return;
    final text = _text;
    setState(() => _isLoading = true);
    try {
      await IdentityKeyGate().abandonReset();
      if (!mounted) return;
      final navigator = Navigator.of(context);
      if (navigator.canPop()) {
        navigator.pop();
      } else {
        navigator.pushReplacement(
          MaterialPageRoute(builder: (_) => const MigrationPromptScreen()),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _errorMessage = text.t('reset_identity_err_generic'));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        backgroundColor: SettingsColors.background(context),
        appBar: SettingsGateAppBar(
          title: text.t('reset_identity_title'),
          // 上次没重置完、直接打开这一页时下面没有别的页面，也要能回询问页
          showBack: true,
          onBack: _isLoading ? null : _back,
          actionLabel: text.t('logout'),
          onAction: _isLoading ? null : () => logoutFromKeyGate(context, ref),
        ),
        body: SettingsPanel(children: [
          SettingsHero(
            icon: Icons.priority_high_rounded,
            color: SettingsIconColors.danger,
            subtitle: _resuming ? text.t('reset_identity_resume') : null,
          ),
          SettingsTextCard(
            text.t('reset_identity_body'),
            warning: text.t('md_reset_owned_groups'),
          ),
          const SizedBox(height: 22),
          if (_hasPassword)
            SettingsCard(
              padding: EdgeInsets.zero,
              child: SettingsFieldRow(
                controller: _passwordController,
                label: text.t('login_password_label'),
                enabled: !_isLoading,
                obscure: _obscurePassword,
                onToggleObscure: () =>
                    setState(() => _obscurePassword = !_obscurePassword),
                toggleTooltip: text
                    .t(_obscurePassword ? 'password_show' : 'password_hide'),
                onSubmitted: _submit,
              ),
            )
          else
            SettingsTextCard(text.t('reset_identity_need_password')),
          if (_errorMessage != null) ...[
            const SizedBox(height: 14),
            KeyGateErrorBox(_errorMessage!),
          ],
          const SizedBox(height: 22),
          SettingsPrimaryButton(
            label: text.t(
                _hasPassword ? 'reset_identity_submit' : 'set_password_action'),
            destructive: _hasPassword,
            loading: _isLoading,
            onPressed: _hasPassword ? _submit : _setPassword,
          ),
        ]),
      ),
    );
  }
}
