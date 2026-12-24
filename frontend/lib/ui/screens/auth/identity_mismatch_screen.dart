// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../services/call_service.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/websocket_service.dart';
import '../../../utils/dialogs.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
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
        destructive: true,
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
      if (result != KeyGateResult.ready) {
        CallService().endForDeviceRemoval();
        WebSocketService().disconnect();
      }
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
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      canPop: !_isLoading,
      child: Scaffold(
        backgroundColor: SettingsColors.background(context),
        appBar: SettingsGateAppBar(
          title: text.t('migration_prompt_title'),
          actionLabel: text.t('logout'),
          onAction: _isLoading ? null : () => logoutFromKeyGate(context, ref),
        ),
        body: SettingsPanel(children: [
          SettingsHero(
            icon: Icons.gpp_maybe_rounded,
            color: SettingsIconColors.danger,
            title: text.t('identity_mismatch_heading'),
          ),
          SettingsTextCard(text.t('identity_mismatch_body')),
          if (_errorMessage != null) ...[
            const SizedBox(height: 14),
            KeyGateErrorBox(_errorMessage!),
          ],
          const SizedBox(height: 22),
          SettingsPrimaryButton(
            label: text.t('identity_mismatch_continue'),
            loading: _isLoading,
            onPressed: _continue,
          ),
          const SizedBox(height: 10),
          SettingsSecondaryButton(
            label: text.t('identity_mismatch_view_history'),
            onPressed: _isLoading ? null : _viewHistory,
          ),
        ]),
      ),
    );
  }
}
