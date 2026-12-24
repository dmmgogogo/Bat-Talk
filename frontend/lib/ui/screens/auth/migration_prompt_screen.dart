// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../platform/desktop_caps.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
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
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: SettingsColors.background(context),
        appBar: SettingsGateAppBar(
          title: text.t('migration_prompt_title'),
          actionLabel: text.t('logout'),
          onAction: _isLoading ? null : () => logoutFromKeyGate(context, ref),
        ),
        body: SettingsPanel(children: [
          SettingsHero(
            icon: Icons.phonelink_lock_rounded,
            color: SettingsIconColors.blue,
            title: text.t('migration_prompt_heading'),
          ),
          SettingsTextCard(text.t('migration_prompt_body')),
          if (_errorMessage != null) ...[
            const SizedBox(height: 14),
            KeyGateErrorBox(_errorMessage!),
          ],
          const SizedBox(height: 22),
          SettingsPrimaryButton(
            label: text.t('md_prompt_authorize'),
            loading: _isLoading,
            onPressed: _authorize,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 22),
            child: Text(
              text.t('md_prompt_authorize_version'),
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 13,
                  height: 1.35,
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
          ),
          if (DesktopCaps.migrationImport || DesktopCaps.resetIdentity)
            SettingsGroup(children: [
              if (DesktopCaps.migrationImport)
                SettingsRow(
                  icon: Icons.qr_code_scanner_rounded,
                  iconColor: SettingsIconColors.green,
                  title: text.t('md_prompt_scan_migration'),
                  onTap: _isLoading ? null : _migrate,
                ),
              if (DesktopCaps.resetIdentity)
                SettingsDangerRow(
                  icon: Icons.restart_alt_rounded,
                  title: text.t('migration_prompt_reset'),
                  onTap: _isLoading ? null : _reset,
                ),
            ]),
          if (!DesktopCaps.resetIdentity)
            Text(
              text.t('desktop_reset_identity_on_phone'),
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 13,
                  height: 1.35,
                  color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
        ]),
      ),
    );
  }
}
