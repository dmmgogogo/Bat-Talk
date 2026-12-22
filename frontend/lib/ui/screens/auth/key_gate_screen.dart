import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/auth_service.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import 'identity_mismatch_screen.dart';
import 'migration_prompt_screen.dart';
import 'reset_identity_screen.dart';

/// 登录闸门的结果对应的页面，放行时返回 null（进首页）。
Widget? keyGateScreen(KeyGateResult result) => switch (result) {
      KeyGateResult.ready => null,
      KeyGateResult.needsMigrationPrompt => const MigrationPromptScreen(),
      KeyGateResult.identityMismatch => const IdentityMismatchScreen(),
      KeyGateResult.needsResetPassword => const ResetIdentityScreen(),
    };

/// 在询问页或重置页处理完之后：放行就启动网络服务进首页，否则换到对应页面。
void leaveKeyGate(BuildContext context, KeyGateResult result) {
  final next = keyGateScreen(result);
  if (next != null) {
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => next),
      (route) => false,
    );
    return;
  }
  // 钥已在本机：现在才启动 WS、通话、设备注册；冷启动停在闸门页时跳过的
  // 「是否已设密码」缓存刷新也补上（失败静默）
  AuthService().startPostLoginNetworkServices();
  AuthService().refreshHasPassword().catchError((Object _) => true);
  Navigator.of(context).pushNamedAndRemoveUntil('/home', (route) => false);
}

/// 在闸门页面上退出登录。
Future<void> logoutFromKeyGate(BuildContext context, WidgetRef ref) async {
  final text = AppText(ref.read(appLanguageProvider));
  final confirmed = await showConfirmDialog(
    context,
    text.t('logout_title'),
    text.t('logout_confirm'),
    confirmText: text.t('confirm'),
    cancelText: text.t('cancel'),
  );
  if (confirmed != true || !context.mounted) return;

  // 账号正在另一台手机上使用：不停用设备，否则停掉的是那台手机的推送
  await AuthService().logout(deactivateDevice: false);
  if (!context.mounted) return;
  ref.read(currentUserProvider.notifier).state = null;
  Navigator.of(context).pushNamedAndRemoveUntil('/login', (route) => false);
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
