import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../platform/desktop_caps.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../devices/pairing_request_screen.dart';
import '../migration/import_migration_screen.dart';
import 'key_gate_screen.dart';
import 'reset_identity_screen.dart';

/// 登录后本机没有身份钥时的询问页（ADR 0002、多端规格 6.7）：钥从哪里来。
///
/// 停在这一页期间不生成、不上传身份钥，也不启动 WS。只有选「重置身份」才生成新钥。
/// 不能返回（出口是用已登录的设备授权、扫旧手机的迁移码、重置身份或退出登录）。
class MigrationPromptScreen extends ConsumerStatefulWidget {
  const MigrationPromptScreen({super.key});

  @override
  ConsumerState<MigrationPromptScreen> createState() =>
      _MigrationPromptScreenState();
}

class _MigrationPromptScreenState extends ConsumerState<MigrationPromptScreen> {
  bool _isLoading = false;
  String? _errorMessage;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  /// 重置身份：服务器上有钥时去确认页输密码；没有钥（或归档钥就是服务器当前的钥）
  /// 不算重置，处理完直接进首页。
  Future<void> _reset() async {
    final text = _text;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final result = await IdentityKeyGate().beginReset();
      if (!mounted) return;
      if (result == KeyGateResult.needsResetPassword) {
        // 压在询问页上面，返回时仍能选迁移
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ResetIdentityScreen()),
        );
      } else {
        await leaveKeyGate(context, result);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _errorMessage = text.t(resetIdentityErrorTextKey(e)));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// 用已登录的设备授权。授权页导入成功后自己离开闸门；
  /// 钥已写入、页面却直接返回了，就在这里接着走挑战。
  Future<void> _authorize() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const PairingRequestScreen()),
    );
    if (!mounted || !SignalProtocolService().hasIdentityKey()) return;
    final text = _text;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final result = await IdentityKeyGate().completeMigration();
      if (mounted) await leaveKeyGate(context, result);
    } catch (_) {
      if (mounted) setState(() => _errorMessage = text.t('md_pair_failed'));
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// 从旧手机迁移：扫码导入成功后由导入页离开闸门；返回则仍停在这一页。
  Future<void> _migrate() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const ImportMigrationScreen()),
    );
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
                        KeyGateErrorBox(_errorMessage!),
                      ],
                      const SizedBox(height: 24),
                      ElevatedButton(
                        onPressed: _isLoading ? null : _authorize,
                        style: ElevatedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                        child: Text(text.t('md_prompt_authorize')),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        text.t('md_prompt_authorize_version'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      if (DesktopCaps.migrationImport) ...[
                        const SizedBox(height: 12),
                        OutlinedButton(
                          onPressed: _isLoading ? null : _migrate,
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                          ),
                          child: Text(text.t('md_prompt_scan_migration')),
                        ),
                      ],
                      const SizedBox(height: 12),
                      if (DesktopCaps.resetIdentity)
                        OutlinedButton(
                          onPressed: _isLoading ? null : _reset,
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
                              : Text(text.t('migration_prompt_reset')),
                        )
                      else
                        Text(
                          text.t('desktop_reset_identity_on_phone'),
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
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
