import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../services/auth_service.dart';
import 'key_gate_screen.dart';
import 'set_password_screen.dart';
import '../../../models/user_model.dart';
import '../../../config/app_config.dart';
import '../../../providers/auth_provider.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/tg/tg_widgets.dart';
import '../profile/language_screen.dart' show languageNativeName;

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  static const AssetImage _batLogo = AssetImage('assets/icon/bat-talk.png');
  final _phoneController = TextEditingController();
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _passwordConfirmController = TextEditingController();
  static const List<_DialCodeOption> _dialCodeOptions = [
    _DialCodeOption('+1', 'United States / Canada'),
    _DialCodeOption('+7', 'Russia / Kazakhstan'),
    _DialCodeOption('+20', 'Egypt'),
    _DialCodeOption('+27', 'South Africa'),
    _DialCodeOption('+30', 'Greece'),
    _DialCodeOption('+31', 'Netherlands'),
    _DialCodeOption('+32', 'Belgium'),
    _DialCodeOption('+33', 'France'),
    _DialCodeOption('+34', 'Spain'),
    _DialCodeOption('+36', 'Hungary'),
    _DialCodeOption('+39', 'Italy'),
    _DialCodeOption('+40', 'Romania'),
    _DialCodeOption('+41', 'Switzerland'),
    _DialCodeOption('+43', 'Austria'),
    _DialCodeOption('+44', 'United Kingdom'),
    _DialCodeOption('+45', 'Denmark'),
    _DialCodeOption('+46', 'Sweden'),
    _DialCodeOption('+47', 'Norway'),
    _DialCodeOption('+48', 'Poland'),
    _DialCodeOption('+49', 'Germany'),
    _DialCodeOption('+51', 'Peru'),
    _DialCodeOption('+52', 'Mexico'),
    _DialCodeOption('+53', 'Cuba'),
    _DialCodeOption('+54', 'Argentina'),
    _DialCodeOption('+55', 'Brazil'),
    _DialCodeOption('+56', 'Chile'),
    _DialCodeOption('+57', 'Colombia'),
    _DialCodeOption('+58', 'Venezuela'),
    _DialCodeOption('+60', 'Malaysia'),
    _DialCodeOption('+61', 'Australia'),
    _DialCodeOption('+62', 'Indonesia'),
    _DialCodeOption('+63', 'Philippines'),
    _DialCodeOption('+64', 'New Zealand'),
    _DialCodeOption('+65', 'Singapore'),
    _DialCodeOption('+66', 'Thailand'),
    _DialCodeOption('+81', 'Japan'),
    _DialCodeOption('+82', 'South Korea'),
    _DialCodeOption('+84', 'Vietnam'),
    _DialCodeOption('+86', 'China'),
    _DialCodeOption('+90', 'Turkey'),
    _DialCodeOption('+91', 'India'),
    _DialCodeOption('+92', 'Pakistan'),
    _DialCodeOption('+93', 'Afghanistan'),
    _DialCodeOption('+94', 'Sri Lanka'),
    _DialCodeOption('+95', 'Myanmar'),
    _DialCodeOption('+98', 'Iran'),
    _DialCodeOption('+212', 'Morocco'),
    _DialCodeOption('+213', 'Algeria'),
    _DialCodeOption('+216', 'Tunisia'),
    _DialCodeOption('+218', 'Libya'),
    _DialCodeOption('+351', 'Portugal'),
    _DialCodeOption('+352', 'Luxembourg'),
    _DialCodeOption('+353', 'Ireland'),
    _DialCodeOption('+354', 'Iceland'),
    _DialCodeOption('+355', 'Albania'),
    _DialCodeOption('+358', 'Finland'),
    _DialCodeOption('+359', 'Bulgaria'),
    _DialCodeOption('+370', 'Lithuania'),
    _DialCodeOption('+371', 'Latvia'),
    _DialCodeOption('+372', 'Estonia'),
    _DialCodeOption('+380', 'Ukraine'),
    _DialCodeOption('+420', 'Czech Republic'),
    _DialCodeOption('+852', 'Hong Kong'),
    _DialCodeOption('+853', 'Macau'),
    _DialCodeOption('+855', 'Cambodia'),
    _DialCodeOption('+886', 'Taiwan'),
  ];
  String _selectedDialCode = '+1';

  bool _isLoading = false;
  bool _isRegister = false;
  bool _eulaAccepted = false;
  bool _obscurePassword = true;
  String? _errorMessage;

  final AuthService _authService = AuthService();
  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    precacheImage(_batLogo, context);
  }

  @override
  void dispose() {
    _phoneController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _passwordConfirmController.dispose();
    super.dispose();
  }

  void _toggleMode() {
    setState(() {
      _isRegister = !_isRegister;
      _errorMessage = null;
      _eulaAccepted = false;
    });
    _usernameController.clear();
    _passwordController.clear();
    _passwordConfirmController.clear();
  }

  /// 显示、隐藏密码的按钮。不参与 Tab 和键盘「下一项」，否则会停在它上面而不是下一个输入框。
  Widget _buildObscureToggle({double? size}) => ExcludeFocus(
        child: IconButton(
          icon: Icon(
            _obscurePassword ? Icons.visibility_off : Icons.visibility,
            size: size,
          ),
          onPressed: () =>
              setState(() => _obscurePassword = !_obscurePassword),
        ),
      );

  Future<void> _submit() async {
    if (_isLoading) return; // 回车也会走到这里
    final phoneError = _validatePhone();
    if (phoneError != null) {
      setState(() => _errorMessage = phoneError);
      return;
    }

    if (_isRegister && _usernameController.text.isEmpty) {
      setState(() => _errorMessage = _text.t('login_username_required'));
      return;
    }

    if (_isRegister && RegExp(r'\s').hasMatch(_usernameController.text)) {
      setState(() => _errorMessage = _text.t('login_username_no_spaces'));
      return;
    }

    if (_isRegister && _usernameController.text.trim().runes.length < 6) {
      setState(() => _errorMessage = _text.t('login_username_length_invalid'));
      return;
    }

    final password = _passwordController.text;
    // 登录也必须填。没设过密码的老用户不知道填什么，这时就告诉他找谁；不查账号，谁看到的都一样
    if (password.isEmpty) {
      setState(() => _errorMessage = _text.t(
          _isRegister ? 'login_password_required' : 'login_password_empty'));
      return;
    }

    // 仅注册时做强度校验：登录时把校验交给后端，
    // 否则将来调整规则会把用老密码的用户永久拦在门外。
    if (_isRegister) {
      if (password != _passwordConfirmController.text) {
        setState(() => _errorMessage = _text.t('login_password_mismatch'));
        return;
      }
      final errKey =
          AuthService.validatePasswordKey(password, _buildFullPhoneNumber());
      if (errKey != null) {
        setState(() => _errorMessage = _text.t(errKey));
        return;
      }
    }

    if (_isRegister && !_eulaAccepted) {
      setState(() => _errorMessage = _text.t('eula_must_accept'));
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    _authService.enteringApp = true;

    try {
      final phone = _buildFullPhoneNumber();
      User user;
      if (_isRegister) {
        user = await _authService.verifySMS(
          phone,
          _usernameController.text.trim(),
          password,
        );
      } else {
        user = await _authService.login(phone, password);
      }
      ref.read(currentUserProvider.notifier).state = user;

      // 用临时密码登录的先改密码：改掉之前服务器不放行闸门要用的接口，改完由那一页过闸门
      if (_openChangePassword()) return;

      // 登录闸门（ADR 0002）：登录且本机无钥时先问要不要迁移，问完才生成；
      // 注册时等钥生成并落盘再进首页，避免首页和 WS 在钥就绪前就开始解密
      final gate = await _authService.prepareIdentityKeyAfterAuth(
        user.id,
        isRegistration: _isRegister,
      );
      if (!mounted || _openChangePassword()) return;
      final gateScreen = keyGateScreen(gate);
      if (gateScreen != null) {
        Navigator.of(context, rootNavigator: true).pushReplacement(
          MaterialPageRoute(builder: (_) => gateScreen),
        );
        return;
      }

      // 没有密码的老账号先设密码再进首页，设完由那一页启动网络服务。
      // 缓存是刚才登录响应里带回来的，不用再查
      if (_authService.hasPassword() == false) {
        Navigator.of(context, rootNavigator: true).pushReplacement(
          MaterialPageRoute(
              builder: (_) => const SetPasswordScreen(isForced: true)),
        );
        return;
      }

      // WS / 通话 / 设备注册在后台启动（不 await）
      _authService.startPostLoginNetworkServices();
      Navigator.of(context, rootNavigator: true)
          .pushReplacementNamed('/home');
    } catch (e) {
      if (!mounted) return;
      setState(
          () => _errorMessage = e.toString().replaceAll('Exception: ', ''));
    } finally {
      _authService.enteringApp = false;
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// 要先改密码就打开那一页，返回是否打开了。
  bool _openChangePassword() {
    if (!_authService.mustChangePassword || !mounted) return false;
    Navigator.of(context, rootNavigator: true).pushReplacement(
      MaterialPageRoute(builder: (_) => const SetPasswordScreen(isForced: true)),
    );
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);

    // 声呐皮肤：结构化重排登录页视觉，复用现有 controller/校验/提交逻辑。
    // 其它皮肤保持下方原实现不变。
    if (isSonarSkin(context)) {
      // 桌面默认的紧凑密度会把输入框压到 44 高，和写死 52 高的区号框、按钮对不齐
      return Theme(
        data: theme.copyWith(visualDensity: VisualDensity.standard),
        child: Scaffold(
          body: _buildSonarLogin(context, theme, text),
        ),
      );
    }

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
                      child: _buildLanguageMenu(text),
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

                    // 手机号输入（区号 + 本地号码）
                    Row(
                      children: [
                        SizedBox(
                          width: 104,
                          child: InkWell(
                            onTap: () => _showDialCodePicker(text),
                            borderRadius: BorderRadius.circular(12),
                            child: InputDecorator(
                              decoration: InputDecoration(
                                labelText: text.t('login_country_code_label'),
                                border: const OutlineInputBorder(),
                              ),
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Text(_selectedDialCode, maxLines: 1),
                                  const Align(
                                    alignment: Alignment.centerRight,
                                    heightFactor: 1,
                                    child: Icon(Icons.arrow_drop_down),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: TextField(
                            controller: _phoneController,
                            textInputAction: TextInputAction.next,
                            keyboardType: TextInputType.phone,
                            decoration: InputDecoration(
                              labelText: text.t('login_phone_label'),
                              hintText: text.t('login_phone_hint'),
                              prefixIcon: const Icon(Icons.phone),
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),

                    // 用户名输入（注册时显示）
                    if (_isRegister) ...[
                      TextField(
                        controller: _usernameController,
                        textInputAction: TextInputAction.next,
                        decoration: InputDecoration(
                          labelText: text.t('login_username_label'),
                          prefixIcon: const Icon(Icons.person),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],

                    // 密码输入（登录与注册都需要）
                    TextField(
                      controller: _passwordController,
                      textInputAction: _isRegister
                          ? TextInputAction.next
                          : TextInputAction.done,
                      onSubmitted: _isRegister ? null : (_) => _submit(),
                      obscureText: _obscurePassword,
                      decoration: InputDecoration(
                        labelText: text.t('login_password_label'),
                        hintText: _isRegister
                            ? text.t('login_password_hint')
                            : null,
                        prefixIcon: const Icon(Icons.lock),
                        suffixIcon: _buildObscureToggle(),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),

                    // 确认密码（仅注册）
                    if (_isRegister) ...[
                      TextField(
                        controller: _passwordConfirmController,
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) => _submit(),
                        obscureText: _obscurePassword,
                        decoration: InputDecoration(
                          labelText: text.t('login_password_confirm_label'),
                          prefixIcon: const Icon(Icons.lock_outline),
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
                    ElevatedButton(
                      onPressed: _isLoading ? null : _submit,
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                      ),
                      child: _isLoading
                          ? const SizedBox(
                              height: 20,
                              width: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(_isRegister
                              ? text.t('login_register')
                              : text.t('login_login')),
                    ),

                    const SizedBox(height: 24),

                    // 切换注册/登录
                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(_isRegister
                            ? text.t('login_has_account')
                            : text.t('login_no_account')),
                        TextButton(
                          onPressed: _isLoading ? null : _toggleMode,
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

  // ===== 声呐皮肤登录布局（仅 sonar 生效，复用全部现有字段与提交逻辑）=====

  Widget _buildSonarLogin(BuildContext context, ThemeData theme, AppText text) {
    final cs = theme.colorScheme;
    final primaryLabel =
        _isRegister ? text.t('login_register') : text.t('login_login');

    // 语言按钮固定在安全区右上角，不放进居中的滚动内容里：
    // 否则它跟着内容一起居中，注册模式内容变长时位置还会上下跳。
    return AppSkin.background(
      child: SafeArea(
        child: Stack(
          children: [
            Center(
              child: SingleChildScrollView(
                // 顶部留出语言按钮的高度，内容静止时不会压在按钮下面
                padding: const EdgeInsets.fromLTRB(32, 56, 32, 24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Center(child: _SonarEchoLogo(logo: _batLogo)),
                      const SizedBox(height: 20),
                      Text(
                        'BAT TALK',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 23,
                          fontWeight: FontWeight.w500,
                          letterSpacing: 3,
                          color: cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        text.t('sonar_login_tagline'),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 14.5,
                          letterSpacing: 0.6,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 36),

                      // 区号 + 手机号一行
                      // （复用 _selectedDialCode / _phoneController）
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          InkWell(
                            onTap: () => _showDialCodePicker(text),
                            borderRadius: BorderRadius.circular(13),
                            child: Container(
                              width: 88,
                              height: 52,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 10),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(13),
                                border: Border.all(color: cs.outline),
                              ),
                              // 区号在整个框里居中，箭头靠右，不挤占文字的位置
                              child: Stack(
                                alignment: Alignment.center,
                                children: [
                                  Text(
                                    _selectedDialCode,
                                    maxLines: 1,
                                    style: sonarMono(
                                      context,
                                      fontSize: 13,
                                      color: cs.onSurface,
                                    ),
                                  ),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: Icon(
                                      Icons.expand_more,
                                      size: 18,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: SizedBox(
                              height: 52,
                              child: TextField(
                                controller: _phoneController,
                                textInputAction: TextInputAction.next,
                                keyboardType: TextInputType.phone,
                                decoration: _sonarInput(
                                  context,
                                  icon: Icons.phone_outlined,
                                  hint: text.t('login_phone_hint'),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),

                      // 用户名（仅注册，复用 _usernameController）
                      if (_isRegister) ...[
                        const SizedBox(height: 12),
                        SizedBox(
                          height: 52,
                          child: TextField(
                            controller: _usernameController,
                            textInputAction: TextInputAction.next,
                            decoration: _sonarInput(
                              context,
                              icon: Icons.person_outline,
                              hint: text.t('login_username_label'),
                            ),
                          ),
                        ),
                      ],

                      // 密码（复用 _passwordController / _obscurePassword）
                      const SizedBox(height: 12),
                      SizedBox(
                        height: 52,
                        child: TextField(
                          controller: _passwordController,
                          textInputAction: _isRegister
                              ? TextInputAction.next
                              : TextInputAction.done,
                          onSubmitted: _isRegister ? null : (_) => _submit(),
                          obscureText: _obscurePassword,
                          decoration: _sonarInput(
                            context,
                            icon: Icons.lock_outline,
                            hint: _isRegister
                                ? text.t('login_password_hint')
                                : text.t('login_password_label'),
                            suffixIcon: _buildObscureToggle(size: 20),
                          ),
                        ),
                      ),

                      // 确认密码（仅注册，复用 _passwordConfirmController）
                      if (_isRegister) ...[
                        const SizedBox(height: 12),
                        SizedBox(
                          height: 52,
                          child: TextField(
                            controller: _passwordConfirmController,
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _submit(),
                            obscureText: _obscurePassword,
                            decoration: _sonarInput(
                              context,
                              icon: Icons.lock_outline,
                              hint: text.t('login_password_confirm_label'),
                            ),
                          ),
                        ),
                      ],

                      // EULA 同意（仅注册，复用现有 _buildEulaCheckbox）
                      if (_isRegister) ...[
                        const SizedBox(height: 12),
                        _buildEulaCheckbox(text, theme),
                      ],

                      // 错误提示（复用 _errorMessage）
                      if (_errorMessage != null) ...[
                        const SizedBox(height: 16),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: cs.errorContainer,
                            borderRadius: BorderRadius.circular(13),
                          ),
                          child: Text(
                            _errorMessage!,
                            style: TextStyle(
                              color: cs.onErrorContainer,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],

                      const SizedBox(height: 20),

                      // 主按钮（复用 _submit）
                      SizedBox(
                        height: 52,
                        child: ElevatedButton(
                          onPressed: _isLoading ? null : _submit,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: cs.primary,
                            foregroundColor: cs.onPrimary,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(13),
                            ),
                          ),
                          child: _isLoading
                              ? SizedBox(
                                  height: 20,
                                  width: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: cs.onPrimary,
                                  ),
                                )
                              : Text(
                                  primaryLabel,
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 2,
                                  ),
                                ),
                        ),
                      ),

                      const SizedBox(height: 8),

                      // 注册/登录切换（复用现有切换逻辑）
                      Wrap(
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            _isRegister
                                ? text.t('login_has_account')
                                : text.t('login_no_account'),
                            style: TextStyle(
                              color: cs.onSurfaceVariant,
                              fontSize: 13,
                            ),
                          ),
                          TextButton(
                            onPressed: _isLoading ? null : _toggleMode,
                            child: Text(
                              _isRegister
                                  ? text.t('login_switch_to_login')
                                  : text.t('login_switch_to_register'),
                            ),
                          ),
                        ],
                      ),

                      const SizedBox(height: 20),

                      // 底部隐私说明
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.lock_outline,
                            size: 14,
                            color: cs.onSurfaceVariant,
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              text.t('sonar_login_privacy'),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              top: 4,
              right: 12,
              child: _buildLanguageMenu(text),
            ),
          ],
        ),
      ),
    );
  }

  /// 登录页右上角的语言切换：圆钮下面弹出圆角菜单，当前语言打勾。
  Widget _buildLanguageMenu(AppText text) {
    final colors = TgColors.of(context);
    final cs = Theme.of(context).colorScheme;
    final current = ref.watch(appLanguageProvider);
    return PopupMenuButton<AppLanguage>(
      tooltip: text.t('language'),
      position: PopupMenuPosition.under,
      offset: const Offset(0, 8),
      color: colors.card,
      surfaceTintColor: Colors.transparent,
      elevation: 16,
      shadowColor: Colors.black.withValues(alpha: 0.35),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Tg.cardRadius),
        side: BorderSide(color: colors.glassBorder, width: Tg.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      constraints: const BoxConstraints(minWidth: 200),
      menuPadding: const EdgeInsets.symmetric(vertical: 6),
      onSelected: (lang) =>
          ref.read(appLanguageProvider.notifier).setLanguage(lang),
      // 用各语言自己的名称：看不懂当前语言的人也要能找到自己的
      itemBuilder: (context) => [
        for (final language in AppLanguage.values)
          PopupMenuItem(
            value: language,
            height: 46,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Semantics(
              selected: language == current,
              child: Row(children: [
                SizedBox(
                  width: 32,
                  child: language == current
                      ? Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Icon(Icons.check_rounded,
                              size: 22, color: cs.primary),
                        )
                      : null,
                ),
                Flexible(
                  child: Text(languageNativeName(language),
                      style: TextStyle(
                          fontSize: 17,
                          letterSpacing: 0,
                          fontWeight: FontWeight.w400,
                          color: cs.onSurface)),
                ),
              ]),
            ),
          ),
      ],
      // 点击由外层处理，这里只要圆钮的样子
      child: IgnorePointer(
        child: ExcludeSemantics(
          child: TgButton(
              icon: Icons.language, size: Tg.buttonSize, onPressed: () {}),
        ),
      ),
    );
  }

  InputDecoration _sonarInput(
    BuildContext context, {
    required IconData icon,
    String? hint,
    Widget? suffixIcon,
  }) {
    final cs = Theme.of(context).colorScheme;
    return InputDecoration(
      isDense: true,
      filled: true,
      fillColor: cs.surfaceContainerHighest,
      hintText: hint,
      hintStyle:
          TextStyle(color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
      prefixIcon: Icon(icon, size: 20, color: cs.onSurfaceVariant),
      suffixIcon: suffixIcon,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(13),
        borderSide: BorderSide(color: cs.outline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(13),
        borderSide: BorderSide(color: cs.outline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(13),
        borderSide: BorderSide(color: cs.primary, width: 1.5),
      ),
    );
  }

  String _buildFullPhoneNumber() {
    final localRaw = _phoneController.text.trim();
    final localDigits = localRaw.replaceAll(RegExp(r'[^\d]'), '');
    return '$_selectedDialCode$localDigits';
  }

  String? _validatePhone() {
    final localRaw = _phoneController.text.trim();
    if (localRaw.isEmpty) {
      return _text.t('login_phone_required');
    }
    if (_isRegister && RegExp(r'\s').hasMatch(localRaw)) {
      return _text.t('login_phone_no_spaces');
    }
    final localDigits = localRaw.replaceAll(RegExp(r'[^\d]'), '');
    final totalDigits =
        _selectedDialCode.replaceAll(RegExp(r'[^\d]'), '').length +
            localDigits.length;

    if (localDigits.isEmpty) {
      return _text.t('login_phone_invalid');
    }
    if (totalDigits < 8 || totalDigits > 15) {
      return _text.t('login_phone_length_invalid');
    }
    return null;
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

  Future<void> _showDialCodePicker(AppText text) async {
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => _DialCodePickerSheet(
        text: text,
        options: _dialCodeOptions,
      ),
    );

    if (selected == null || !mounted || selected == _selectedDialCode) return;
    setState(() => _selectedDialCode = selected);
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }
}

/// 声呐 logo：黑底方角 + 蝙蝠图标，外套一圈向外扩散淡出的「回声环」。
/// 仅登录页 sonar 皮肤使用；动效为设计允许的呼吸/回声类，约 3.2s 循环。
class _SonarEchoLogo extends StatefulWidget {
  final ImageProvider logo;

  const _SonarEchoLogo({required this.logo});

  @override
  State<_SonarEchoLogo> createState() => _SonarEchoLogoState();
}

class _SonarEchoLogoState extends State<_SonarEchoLogo>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3200),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    const double logoSize = 88;
    return SizedBox(
      width: 140,
      height: 140,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 回声环：从 logo 尺寸向外扩散并淡出（scale 1→1.55，opacity .5→0）。
          AnimatedBuilder(
            animation: _controller,
            builder: (context, child) {
              final t = _controller.value;
              return Opacity(
                opacity: 0.5 * (1 - t),
                child: Transform.scale(
                  scale: 1 + 0.55 * t,
                  child: child,
                ),
              );
            },
            child: Container(
              width: logoSize,
              height: logoSize,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(26),
                border: Border.all(
                  color: primary.withValues(alpha: 0.26),
                  width: 1,
                ),
              ),
            ),
          ),
          // logo 主体：黑底方角 + 蝙蝠图标。
          Container(
            width: logoSize,
            height: logoSize,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: const Color(0xFF000000),
              borderRadius: BorderRadius.circular(24),
            ),
            child: Image(
              image: widget.logo,
              width: 68,
              height: 52,
              fit: BoxFit.contain,
            ),
          ),
        ],
      ),
    );
  }
}

class _DialCodeOption {
  final String code;
  final String country;

  const _DialCodeOption(this.code, this.country);
}

class _DialCodePickerSheet extends StatefulWidget {
  final AppText text;
  final List<_DialCodeOption> options;

  const _DialCodePickerSheet({
    required this.text,
    required this.options,
  });

  @override
  State<_DialCodePickerSheet> createState() => _DialCodePickerSheetState();
}

class _DialCodePickerSheetState extends State<_DialCodePickerSheet> {
  String _keyword = '';

  @override
  Widget build(BuildContext context) {
    final filtered = widget.options.where((option) {
      if (_keyword.isEmpty) return true;
      return option.code.toLowerCase().contains(_keyword) ||
          option.country.toLowerCase().contains(_keyword);
    }).toList();

    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.72,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: TextField(
                onChanged: (value) =>
                    setState(() => _keyword = value.trim().toLowerCase()),
                decoration: InputDecoration(
                  hintText: widget.text.t('login_country_code_search_hint'),
                  prefixIcon: const Icon(Icons.search),
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  widget.text.t('login_country_code_select'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        widget.text.t('login_country_code_no_results'),
                      ),
                    )
                  : ListView.separated(
                      itemCount: filtered.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final item = filtered[index];
                        return ListTile(
                          title: Text('${item.code}  ${item.country}'),
                          onTap: () => Navigator.of(context).pop(item.code),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
