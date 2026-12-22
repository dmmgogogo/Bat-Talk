import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/websocket_service.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import 'key_gate_screen.dart';

/// 说明页：账号的身份已在其他设备上重置，本机的钥不再是服务器当前的钥。
///
/// 可以先看本机的聊天记录（只读），也可以继续：归档本机旧钥，去询问页选迁移或重置身份。
/// 登录、冷启动时是根页面；使用中发现不一致，或从首页提示条点进来时压在首页上面。
class IdentityMismatchScreen extends ConsumerStatefulWidget {
  const IdentityMismatchScreen({super.key});

  @override
  ConsumerState<IdentityMismatchScreen> createState() =>
      _IdentityMismatchScreenState();
}

class _IdentityMismatchScreenState
    extends ConsumerState<IdentityMismatchScreen> {
  bool _isLoading = false;
  String? _errorMessage;

  Future<void> _continue() async {
    final text = AppText(ref.read(appLanguageProvider));
    // 停留期间不一致可能已被清除，那就不用确认，直接放行
    if (SignalProtocolService().identityMismatch) {
      final confirmed = await showConfirmDialog(
        context,
        text.t('identity_mismatch_continue_title'),
        text.t('identity_mismatch_continue_body'),
        confirmText: text.t('confirm'),
        cancelText: text.t('cancel'),
      );
      if (confirmed != true || !mounted) return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final result = await IdentityKeyGate().archiveMismatchedKey();
      // 归档后本机没有当前钥，询问页期间不连 WS
      if (result != KeyGateResult.ready) WebSocketService().disconnect();
      if (!mounted) return;
      await leaveKeyGate(context, result);
    } catch (_) {
      if (mounted) {
        setState(() => _errorMessage = text.t('identity_mismatch_failed'));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _viewHistory() {
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop();
    } else {
      Navigator.of(context, rootNavigator: true)
          .pushReplacementNamed('/home');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      canPop: !_isLoading,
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
                      Icon(Icons.gpp_maybe_outlined,
                          size: 44, color: theme.colorScheme.error),
                      const SizedBox(height: 14),
                      Text(
                        text.t('identity_mismatch_heading'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        text.t('identity_mismatch_body'),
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
                        onPressed: _isLoading ? null : _continue,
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
                            : Text(text.t('identity_mismatch_continue')),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: _isLoading ? null : _viewHistory,
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                        ),
                        child: Text(text.t('identity_mismatch_view_history')),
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
