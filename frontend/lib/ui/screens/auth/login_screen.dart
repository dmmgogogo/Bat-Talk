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
  final _answerController = TextEditingController();
  final _usernameController = TextEditingController();

  bool _isLoading = false;
  bool _challengeShown = false;
  String _mathProblem = '';
  String _mathToken = '';
  bool _isRegister = false;
  bool _eulaAccepted = false;
  String? _errorMessage;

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
    _answerController.dispose();
    _usernameController.dispose();
    super.dispose();
  }

  Future<void> _getMathChallenge() async {
    if (_phoneController.text.isEmpty) {
      setState(() => _errorMessage = _text.t('login_phone_required'));
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final scene = _isRegister ? 'register' : 'login';
      final data = await _authService.getMathChallenge(
        _phoneController.text.trim(),
        scene: scene,
      );
      if (mounted) {
        setState(() {
          _mathProblem = data['problem'] as String? ?? '';
          _mathToken = data['math_token'] as String? ?? '';
          _challengeShown = true;
        });
      }
    } catch (e) {
      setState(
          () => _errorMessage = e.toString().replaceAll('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _submit() async {
    final answerStr = _answerController.text.trim();
    if (answerStr.isEmpty) {
      setState(() => _errorMessage = _text.t('login_answer_required'));
      return;
    }
    final answer = int.tryParse(answerStr);
    if (answer == null) {
      setState(() => _errorMessage = _text.t('login_answer_invalid'));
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
      final phone = _phoneController.text.trim();
      if (_isRegister) {
        final user = await _authService.verifySMS(
          phone,
          answer,
          _mathToken,
          _usernameController.text.trim(),
        );
        ref.read(currentUserProvider.notifier).state = user;
      } else {
        final user = await _authService.login(phone, answer, _mathToken);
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
                    const Image(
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
                      enabled: !_challengeShown,
                    ),
                    const SizedBox(height: 16),

                    // 口算题与答案输入
                    if (_challengeShown) ...[
                      Text(
                        text.t('login_math_question'),
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _mathProblem,
                        style: theme.textTheme.headlineSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _answerController,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: text.t('login_math_answer_label'),
                          hintText: text.t('login_math_answer_hint'),
                          prefixIcon: const Icon(Icons.calculate),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],

                    // 用户名输入（注册时显示）
                    if (_challengeShown && _isRegister) ...[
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
                    if (!_challengeShown)
                      ElevatedButton(
                        onPressed: _isLoading ? null : _getMathChallenge,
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
                            : Text(text.t('login_math_get_problem')),
                      )
                    else
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ElevatedButton(
                            onPressed: _isLoading ? null : _submit,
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
                            onPressed: _isLoading
                                ? null
                                : () async {
                                    setState(() {
                                      _answerController.clear();
                                      _errorMessage = null;
                                    });
                                    await _getMathChallenge();
                                  },
                            child: Text(text.t('login_math_refresh')),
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
                              _challengeShown = false;
                              _mathProblem = '';
                              _mathToken = '';
                              _errorMessage = null;
                              _eulaAccepted = false;
                            });
                            _answerController.clear();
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
