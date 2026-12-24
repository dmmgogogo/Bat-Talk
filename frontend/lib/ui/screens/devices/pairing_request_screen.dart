// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/pairing/pairing_codec.dart';
import '../../../services/pairing/pairing_receiver.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import '../auth/key_gate_screen.dart';
import '../auth/set_password_screen.dart';
import '../../../utils/dialogs.dart';

/// 新设备一侧的授权页：显示二维码、输入配对码（规格 6.5 的 N）。
///
/// 从迁移询问页进入，此时本机没有身份钥。导入成功后自己离开闸门。
class PairingRequestScreen extends ConsumerStatefulWidget {
  const PairingRequestScreen({super.key, @visibleForTesting this.receiver});

  /// 测试里换成接了假服务器的。
  final PairingReceiver? receiver;

  @override
  ConsumerState<PairingRequestScreen> createState() =>
      _PairingRequestScreenState();
}

class _PairingRequestScreenState extends ConsumerState<PairingRequestScreen>
    with WidgetsBindingObserver {
  late final PairingReceiver _receiver = widget.receiver ?? PairingReceiver();
  final TextEditingController _codeController = TextEditingController();

  /// 输入的不是 6 位数字。
  bool _badFormat = false;

  /// 钥已写入，换正式会话时出错，可以重试。
  bool _finishFailed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _receiver.addListener(_onChanged);
    _receiver.start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _receiver.removeListener(_onChanged);
    _receiver.dispose();
    _codeController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // inactive 只是下拉通知中心、弹系统对话框，不算切后台
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _receiver.onBackground();
    } else if (state == AppLifecycleState.resumed) {
      _receiver.onForeground();
    }
  }

  void _onChanged() {
    if (!mounted) return;
    if (_receiver.stage != PairingReceiverStage.enterCode) {
      _codeController.clear();
      _badFormat = false;
    }
    setState(() {});
    if (_receiver.stage == PairingReceiverStage.imported) _finish();
  }

  Future<void> _submit() async {
    final accepted = await _receiver.submitCode(_codeController.text);
    if (mounted && !accepted) setState(() => _badFormat = true);
  }

  /// 换成正式会话，离开闸门。
  Future<void> _finish() async {
    if (_finishFailed) setState(() => _finishFailed = false);
    try {
      final result = await IdentityKeyGate().completeMigration();
      if (!mounted) return;
      // 其他结果是钥已写入、但还没换成正式会话
      if (result == KeyGateResult.ready) {
        showToastOn(ScaffoldMessenger.of(context),
            AppText(ref.read(appLanguageProvider)).t('md_pair_success'),
            kind: ToastKind.success);
      }
      await leaveKeyGate(context, result);
    } catch (_) {
      if (mounted) setState(() => _finishFailed = true);
    }
  }

  Future<void> _setPassword() async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => const SetPasswordScreen(isForced: false)));
    if (mounted) _receiver.start();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    final stage = _receiver.stage;

    return PopScope(
      // 写入期间不能离开；写完后只能从 _finish 离开
      canPop: stage != PairingReceiverStage.importing &&
          stage != PairingReceiverStage.imported,
      child: Scaffold(
        backgroundColor: SettingsColors.background(context),
        appBar: SettingsAppBar(title: text.t('md_pair_title')),
        body: SettingsPanel(children: switch (stage) {
          PairingReceiverStage.creating ||
          PairingReceiverStage.verifying ||
          PairingReceiverStage.importing =>
            const [_Progress()],
          PairingReceiverStage.imported => _finishFailed
              ? [
                  KeyGateErrorBox(text.t('md_pair_failed')),
                  const SizedBox(height: 20),
                  SettingsPrimaryButton(
                      label: text.t('md_verify_retry'), onPressed: _finish),
                  const SizedBox(height: 10),
                  SettingsSecondaryButton(
                    label: text.t('logout'),
                    onPressed: () => logoutFromKeyGate(context, ref),
                  ),
                ]
              : const [_Progress()],
          PairingReceiverStage.showingCode => _buildQr(text),
          PairingReceiverStage.enterCode => _buildCode(text),
          PairingReceiverStage.failed => _buildFailed(text),
        }),
      ),
    );
  }

  List<Widget> _buildQr(AppText text) => [
        // 二维码固定白底，夜间皮肤下也能扫
        Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 300),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(24),
            ),
            child: AspectRatio(
              aspectRatio: 1,
              child: QrImageView.withQr(
                // 内容都在二维码的字母数字字符集里
                qr: buildMigrationQrCode(_receiver.qr!),
                backgroundColor: Colors.white,
                padding: EdgeInsets.zero,
              ),
            ),
          ),
        ),
        const SizedBox(height: 22),
        Text(
          text.t('md_pair_qr_hint'),
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: DesktopLayout.enabled ? TgMac.text : 15,
              height: 1.5,
              color: Theme.of(context).colorScheme.onSurface),
        ),
        if (kDebugMode) ...[
          const SizedBox(height: 12),
          TextButton(
            onPressed: () =>
                Clipboard.setData(ClipboardData(text: _receiver.qr ?? '')),
            child: const Text('DEBUG_PAIR_COPY'),
          ),
        ],
      ];

  List<Widget> _buildCode(AppText text) => [
        SettingsHero(
          icon: Icons.dialpad_rounded,
          color: SettingsIconColors.blue,
          title: text.t('md_pair_code_title'),
          subtitle: text.t('md_pair_code_hint'),
        ),
        SettingsCodeField(
          controller: _codeController,
          length: kPairingCodeLength,
          label: text.t('md_pair_code_hint'),
          error: _badFormat ? text.t('md_pair_code_format') : null,
          onSubmitted: _submit,
        ),
        const SizedBox(height: 22),
        SettingsPrimaryButton(label: text.t('confirm'), onPressed: _submit),
      ];

  List<Widget> _buildFailed(AppText text) {
    final needPassword = _receiver.errorKey == 'md_pair_need_password';
    return [
      KeyGateErrorBox(text.t(_receiver.errorKey ?? 'md_pair_failed')),
      const SizedBox(height: 20),
      SettingsPrimaryButton(
        label: text.t(needPassword ? 'set_password_action' : 'md_pair_restart'),
        onPressed: needPassword ? _setPassword : _receiver.start,
      ),
    ];
  }
}

class _Progress extends StatelessWidget {
  const _Progress();

  @override
  Widget build(BuildContext context) => const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
}
