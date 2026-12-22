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
import '../../theme/app_skin.dart';
import 'identity_mismatch_screen.dart';
import 'migration_prompt_screen.dart';
import 'reset_identity_screen.dart';
import 'set_password_screen.dart';

/// 登录闸门的结果对应的页面，放行时返回 null（进首页）。
Widget? keyGateScreen(KeyGateResult result) => switch (result) {
      KeyGateResult.ready => null,
      KeyGateResult.needsMigrationPrompt => const MigrationPromptScreen(),
      KeyGateResult.identityMismatch => const IdentityMismatchScreen(),
      KeyGateResult.needsResetPassword => const ResetIdentityScreen(),
      KeyGateResult.needsActivation => const VerifyDeviceScreen(),
    };

/// 在询问页或重置页处理完之后：放行就启动网络服务进首页，否则换到对应页面。
/// 没有密码的老账号放行后先去设密码。要等到返回再恢复按钮，期间会查一次服务器。
///
/// 先过闸门再设密码：设密码会让这个账号的其他设备全部下线，放在前面会把正要用来
/// 授权的旧手机踢下线；重置和扫码授权需要密码时，那两页自己会引导去设。
Future<void> leaveKeyGate(BuildContext context, KeyGateResult result) async {
  final next = keyGateScreen(result);
  if (next != null) {
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => next),
      (route) => false,
    );
    return;
  }
  final auth = AuthService();
  final navigator = Navigator.of(context, rootNavigator: true);
  final wasLoggedIn = auth.isLoggedIn();
  final mustSetPassword = await auth.mustSetPassword();
  // 查的时候发现登录态已失效：拦截器已打开登录页
  if (!navigator.mounted || (wasLoggedIn && !auth.isLoggedIn())) return;
  if (mustSetPassword) {
    navigator.pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const SetPasswordScreen(isForced: true)),
      (route) => false,
    );
    return;
  }
  // 钥已在本机：现在才启动 WS、通话、设备注册
  auth.startPostLoginNetworkServices();
  navigator.pushNamedAndRemoveUntil('/home', (route) => false);
}

/// 在闸门页面上退出登录。
Future<void> logoutFromKeyGate(BuildContext context, WidgetRef ref) async {
  final text = AppText(ref.read(appLanguageProvider));
  final confirmed = await (DesktopCaps.isDesktop
      ? showDesktopLogoutDialog(context, text)
      : showConfirmDialog(
          context,
          text.t('logout_title'),
          text.t('logout_confirm'),
          confirmText: text.t('confirm'),
          cancelText: text.t('cancel'),
        ));
  if (confirmed != true || !context.mounted) return;

  // 账号正在另一台手机上使用：不停用设备，否则停掉的是那台手机的推送
  await AuthService().logout(deactivateDevice: false, wipeKeys: true);
  if (!context.mounted) return;
  ref.read(currentUserProvider.notifier).state = null;
  Navigator.of(context, rootNavigator: true)
      .pushNamedAndRemoveUntil('/login', (route) => false);
}

/// 闸门页面里的错误提示框。
class KeyGateErrorBox extends StatelessWidget {
  const KeyGateErrorBox(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(message, style: TextStyle(color: colors.onErrorContainer)),
    );
  }
}

/// 「正在验证设备」页：本机有钥，但向服务器证明时网络失败（规格 6.7）。
/// 只能重试或退出登录，不能返回，也不启动网络服务。
class VerifyDeviceScreen extends ConsumerStatefulWidget {
  const VerifyDeviceScreen({super.key});

  @override
  ConsumerState<VerifyDeviceScreen> createState() => _VerifyDeviceScreenState();
}

class _VerifyDeviceScreenState extends ConsumerState<VerifyDeviceScreen> {
  bool _isLoading = false;

  /// 重新过一遍闸门：停留期间账号的钥可能已经在别处变了。
  Future<void> _retry() async {
    setState(() => _isLoading = true);
    try {
      final result = await IdentityKeyGate().onColdStart();
      if (!mounted || result == KeyGateResult.needsActivation) return;
      await leaveKeyGate(context, result);
    } catch (_) {
      // 留在这一页，仍显示失败。登录态已失效的，拦截器会打开登录页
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
      child: Scaffold(
        appBar: AppBar(
          title: Text(text.t('md_verify_title')),
          automaticallyImplyLeading: false,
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
                      Icon(Icons.phonelink_lock,
                          size: 44, color: theme.colorScheme.primary),
                      const SizedBox(height: 14),
                      Text(
                        text.t('md_verify_body'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (_isLoading)
                        const Center(child: CircularProgressIndicator())
                      else
                        KeyGateErrorBox(text.t('md_verify_network_failed')),
                      const SizedBox(height: 24),
                      ElevatedButton(
                        onPressed: _isLoading ? null : _retry,
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                        child: Text(text.t('md_verify_retry')),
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
