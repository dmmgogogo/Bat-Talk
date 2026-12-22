import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../services/auth_service.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/key_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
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
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(text.t('reset_identity_title')),
          leading: BackButton(onPressed: _isLoading ? null : _back),
          actions: [
            TextButton(
              onPressed:
                  _isLoading ? null : () => logoutFromKeyGate(context, ref),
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
                      Icon(Icons.warning_amber_rounded,
                          size: 44, color: theme.colorScheme.error),
                      const SizedBox(height: 14),
                      if (_resuming) ...[
                        Text(
                          text.t('reset_identity_resume'),
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 12),
                      ],
                      Text(
                        text.t('reset_identity_body'),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        text.t('md_reset_owned_groups'),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                      const SizedBox(height: 20),
                      if (_hasPassword)
                        TextField(
                          controller: _passwordController,
                          enabled: !_isLoading,
                          obscureText: _obscurePassword,
                          enableSuggestions: false,
                          autocorrect: false,
                          decoration: InputDecoration(
                            labelText: text.t('login_password_label'),
                            prefixIcon: const Icon(Icons.lock_outline),
                            suffixIcon: IconButton(
                              icon: Icon(_obscurePassword
                                  ? Icons.visibility_off
                                  : Icons.visibility),
                              onPressed: () => setState(
                                  () => _obscurePassword = !_obscurePassword),
                            ),
                            border: const OutlineInputBorder(),
                          ),
                          onSubmitted: (_) => _submit(),
                        )
                      else
                        Text(text.t('reset_identity_need_password')),
                      if (_errorMessage != null) ...[
                        const SizedBox(height: 16),
                        KeyGateErrorBox(_errorMessage!),
                      ],
                      const SizedBox(height: 24),
                      ElevatedButton(
                        onPressed: _isLoading
                            ? null
                            : (_hasPassword ? _submit : _setPassword),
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
                            : Text(text.t(_hasPassword
                                ? 'reset_identity_submit'
                                : 'set_password_action')),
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
