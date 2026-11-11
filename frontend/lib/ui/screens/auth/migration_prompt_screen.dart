import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/auth_service.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

/// 登录后本机没有身份钥时的询问页（ADR 0002）：要不要从旧手机迁移。
///
/// 停在这一页期间不生成、不上传身份钥，也不启动 WS。只有选「不迁移」才生成新钥。
/// 不能返回（唯一出口是「不迁移」、迁移或退出登录）。
class MigrationPromptScreen extends ConsumerStatefulWidget {
  /// 「从旧手机迁移」入口，由 S5 接线；为 null 时不显示这个选项。
  final Future<void> Function(BuildContext context)? onMigrate;

  const MigrationPromptScreen({super.key, this.onMigrate});

  @override
  ConsumerState<MigrationPromptScreen> createState() =>
      _MigrationPromptScreenState();
}

class _MigrationPromptScreenState extends ConsumerState<MigrationPromptScreen> {
  bool _isLoading = false;
  String? _errorMessage;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  Future<void> _decline() async {
    final text = _text;
    final confirmed = await showConfirmDialog(
      context,
      text.t('migration_prompt_decline_confirm_title'),
      text.t('migration_prompt_decline_confirm_body'),
      confirmText: text.t('confirm'),
      cancelText: text.t('cancel'),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      await IdentityKeyGate().declineMigration();
      // 钥已在本机：现在才启动 WS、通话、设备注册；冷启动停在这页时跳过的
      // 「是否已设密码」缓存刷新也补上（失败静默）
      AuthService().startPostLoginNetworkServices();
      AuthService().refreshHasPassword().catchError((Object _) => true);
      if (!mounted) return;
      Navigator.of(context).pushNamedAndRemoveUntil('/home', (route) => false);
    } catch (_) {
      if (mounted) {
        setState(() => _errorMessage = text.t('migration_prompt_failed'));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _migrate() async {
    final onMigrate = widget.onMigrate;
    if (onMigrate == null) return;
    await onMigrate(context);
  }

  Future<void> _logout() async {
    final text = _text;
    final confirmed = await showConfirmDialog(
      context,
      text.t('logout_title'),
      text.t('logout_confirm'),
      confirmText: text.t('confirm'),
      cancelText: text.t('cancel'),
    );
    if (confirmed != true || !mounted) return;

    // 这台手机还没注册设备：不停用设备，否则停掉的是旧手机那一行
    await AuthService().logout(deactivateDevice: false);
    if (!mounted) return;
    ref.read(currentUserProvider.notifier).state = null;
    Navigator.of(context).pushNamedAndRemoveUntil('/login', (route) => false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      canPop: false,
      child: Scaffold(
        appBar: AppBar(
          title: Text(text.t('migration_prompt_title')),
          automaticallyImplyLeading: false,
          actions: [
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
                      Icon(Icons.phonelink_lock,
                          size: 44, color: theme.colorScheme.primary),
                      const SizedBox(height: 14),
                      Text(
                        text.t('migration_prompt_heading'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        text.t('migration_prompt_body'),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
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
                      if (widget.onMigrate != null) ...[
                        ElevatedButton(
                          onPressed: _isLoading ? null : _migrate,
                          style: ElevatedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                          ),
                          child: Text(text.t('migration_prompt_migrate')),
                        ),
                        const SizedBox(height: 12),
                      ],
                      OutlinedButton(
                        onPressed: _isLoading ? null : _decline,
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                        child: _isLoading
                            ? const SizedBox(
                                height: 20,
                                width: 20,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Text(text.t('migration_prompt_decline')),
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
