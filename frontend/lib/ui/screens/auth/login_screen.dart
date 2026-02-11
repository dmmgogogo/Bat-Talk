import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../services/auth_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../config/app_config.dart';
import '../../../providers/auth_provider.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  static const AssetImage _batLogo = AssetImage('assets/icon/bat-talk.png');
  final _phoneController = TextEditingController();
  final _codeController = TextEditingController();
  final _usernameController = TextEditingController();

  bool _isLoading = false;
  bool _codeSent = false;
  bool _isRegister = false;
  bool _eulaAccepted = false;
  String? _errorMessage;
  int _countdown = 0;

  final AuthService _authService = AuthService();
  final SignalProtocolService _signalService = SignalProtocolService();
  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    precacheImage(_batLogo, context);
  }

  @override
  void dispose() {
    _phoneController.dispose();
    _codeController.dispose();
    _usernameController.dispose();
    super.dispose();
  }

  Future<void> _sendCode() async {
    if (_phoneController.text.isEmpty) {
      setState(() => _errorMessage = _text.t('login_phone_required'));
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      if (_isRegister) {
        await _authService.register(_phoneController.text);
      } else {
        await _authService.sendSMS(_phoneController.text, codeType: 'login');
      }

      setState(() {
        _codeSent = true;
        _countdown = 60;
      });

      // 倒计时
      _startCountdown();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(_text.t('login_code_sent'))),
        );
      }
    } catch (e) {
      setState(
          () => _errorMessage = e.toString().replaceAll('Exception: ', ''));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  void _startCountdown() {
    Future.delayed(const Duration(seconds: 1), () {
      if (_countdown > 0 && mounted) {
        setState(() => _countdown--);
        _startCountdown();
      }
    });
  }

  Future<void> _login() async {
    if (_codeController.text.isEmpty) {
      setState(() => _errorMessage = _text.t('login_code_required'));
      return;
    }

    if (_isRegister && _usernameController.text.isEmpty) {
      setState(() => _errorMessage = _text.t('login_username_required'));
      return;
    }

    if (_isRegister && !_eulaAccepted) {
      setState(() => _errorMessage = _text.t('eula_must_accept'));
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      if (_isRegister) {
        final user = await _authService.verifySMS(
          _phoneController.text,
          _codeController.text,
          _usernameController.text,
        );
        ref.read(currentUserProvider.notifier).state = user;
      } else {
        final user = await _authService.login(
          _phoneController.text,
          _codeController.text,
        );
        ref.read(currentUserProvider.notifier).state = user;
      }

      // 初始化密钥
      await _signalService.initializeKeys(deviceId: AppConfig.defaultDeviceId);

      if (mounted) {
        Navigator.of(context).pushReplacementNamed('/home');
      }
    } catch (e) {
      setState(
          () => _errorMessage = e.toString().replaceAll('Exception: ', ''));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);

    return Scaffold(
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
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Align(
                      alignment: Alignment.centerRight,
                      child: PopupMenuButton<AppLanguage>(
                        icon: const Icon(Icons.language),
                        tooltip: text.t('language'),
                        onSelected: (lang) => ref
                            .read(appLanguageProvider.notifier)
                            .setLanguage(lang),
                        itemBuilder: (context) => [
                          PopupMenuItem(
                            value: AppLanguage.en,
                            child: Text(text.t('language_english')),
                          ),
                          PopupMenuItem(
                            value: AppLanguage.zh,
                            child: Text(text.t('language_chinese')),
                          ),
                          PopupMenuItem(
                            value: AppLanguage.ja,
                            child: Text(text.t('language_japanese')),
                          ),
                        ],
                      ),
                    ),
                    // Logo
                    Image(
                      image: _batLogo,
                      width: 80,
                      height: 80,
                      fit: BoxFit.contain,
                    ),
                    const SizedBox(height: 16),

                    Text(
                      text.t('login_slogan'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 48),

                    // 手机号输入
                    TextField(
                      controller: _phoneController,
                      keyboardType: TextInputType.phone,
                      decoration: InputDecoration(
                        labelText: text.t('login_phone_label'),
                        prefixIcon: const Icon(Icons.phone),
                        border: const OutlineInputBorder(),
                      ),
                      enabled: !_codeSent,
                    ),
                    const SizedBox(height: 16),

                    // 验证码输入（已发送后显示）
                    if (_codeSent) ...[
                      TextField(
                        controller: _codeController,
                        keyboardType: TextInputType.number,
                        maxLength: 6,
                        decoration: InputDecoration(
                          labelText: text.t('login_code_label'),
                          prefixIcon: const Icon(Icons.security),
                          border: const OutlineInputBorder(),
                          counterText: '',
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],

                    // 用户名输入（注册时显示）
                    if (_codeSent && _isRegister) ...[
                      TextField(
                        controller: _usernameController,
                        decoration: InputDecoration(
                          labelText: text.t('login_username_label'),
                          prefixIcon: const Icon(Icons.person),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],

                    // EULA 同意勾选（注册时显示）
                    if (_isRegister) ...[
                      _buildEulaCheckbox(text, theme),
                      const SizedBox(height: 12),
                    ],

                    // 错误信息
                    if (_errorMessage != null) ...[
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
                      const SizedBox(height: 16),
                    ],

                    // 主按钮
                    if (!_codeSent)
                      ElevatedButton(
                        onPressed: _isLoading ? null : _sendCode,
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
                            : Text(_isRegister
                                ? text.t('login_send_code')
                                : text.t('login_get_code')),
                      )
                    else
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ElevatedButton(
                            onPressed: _isLoading ? null : _login,
                            style: ElevatedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(vertical: 16),
                            ),
                            child: _isLoading
                                ? const SizedBox(
                                    height: 20,
                                    width: 20,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2),
                                  )
                                : Text(_isRegister
                                    ? text.t('login_register')
                                    : text.t('login_login')),
                          ),
                          const SizedBox(height: 12),
                          TextButton(
                            onPressed: _countdown > 0
                                ? null
                                : () {
                                    setState(() => _codeSent = false);
                                    _codeController.clear();
                                  },
                            child: Text(_countdown > 0
                                ? text
                                    .t('login_resend_countdown')
                                    .replaceAll('{seconds}', '$_countdown')
                                : text.t('login_resend_code')),
                          ),
                        ],
                      ),

                    const SizedBox(height: 24),

                    // 切换注册/登录
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(_isRegister
                            ? text.t('login_has_account')
                            : text.t('login_no_account')),
                        TextButton(
                          onPressed: () {
                            setState(() {
                              _isRegister = !_isRegister;
                              _codeSent = false;
                              _errorMessage = null;
                              _eulaAccepted = false;
                            });
                            _codeController.clear();
                            _usernameController.clear();
                          },
                          child: Text(_isRegister
                              ? text.t('login_switch_to_login')
                              : text.t('login_switch_to_register')),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEulaCheckbox(AppText text, ThemeData theme) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 24,
          height: 24,
          child: Checkbox(
            value: _eulaAccepted,
            onChanged: (value) {
              setState(() => _eulaAccepted = value ?? false);
            },
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: RichText(
            text: TextSpan(
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
              children: [
                TextSpan(text: text.t('eula_prefix')),
                TextSpan(
                  text: text.t('eula_terms'),
                  style: TextStyle(
                    color: theme.colorScheme.primary,
                    decoration: TextDecoration.underline,
                  ),
                  recognizer: TapGestureRecognizer()
                    ..onTap = () => _openUrl('${AppConfig.baseUrl}/terms'),
                ),
                TextSpan(text: text.t('eula_and')),
                TextSpan(
                  text: text.t('eula_privacy'),
                  style: TextStyle(
                    color: theme.colorScheme.primary,
                    decoration: TextDecoration.underline,
                  ),
                  recognizer: TapGestureRecognizer()
                    ..onTap = () => _openUrl('${AppConfig.baseUrl}/privacy'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }
}
