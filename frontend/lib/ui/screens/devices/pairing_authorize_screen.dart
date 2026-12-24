// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../../platform/desktop_caps.dart';
import '../../../services/pairing/pairing_sender.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import '../auth/key_gate_screen.dart';

/// 旧设备一侧：警告 → 扫码 → 确认 → 显示配对码（规格 6.5 的 O）。
///
/// 授权二维码只在这个页面里扫，其他入口扫到的不触发任何动作。
class PairingAuthorizeScreen extends ConsumerStatefulWidget {
  const PairingAuthorizeScreen(
      {super.key,
      @visibleForTesting this.sender,
      @visibleForTesting this.scanner});

  /// 测试里换成接了假服务器的。
  final PairingSender? sender;

  /// 测试环境没有摄像头，换成占位的。
  final Widget? scanner;

  @override
  ConsumerState<PairingAuthorizeScreen> createState() =>
      _PairingAuthorizeScreenState();
}

class _PairingAuthorizeScreenState
    extends ConsumerState<PairingAuthorizeScreen> {
  late final PairingSender _sender = widget.sender ?? PairingSender();

  /// 用户看过警告后才创建，在那之前不碰摄像头。
  MobileScannerController? _scanner;
  bool _warned = false;

  @override
  void initState() {
    super.initState();
    _sender.addListener(_onChanged);
  }

  @override
  void dispose() {
    _sender.removeListener(_onChanged);
    _sender.dispose();
    _scanner?.dispose();
    super.dispose();
  }

  void _onChanged() {
    // 回到扫码时，扫码组件重新挂上会自己启动摄像头
    if (_sender.stage == PairingSenderStage.checking) _scanner?.stop();
    if (mounted) setState(() {});
  }

  void _acceptWarning() => setState(() => _warned = true);

  void _onDetect(BarcodeCapture capture) {
    for (final barcode in capture.barcodes) {
      final content = barcode.rawValue;
      if (content != null && content.isNotEmpty) {
        // 原样交出去，不去掉空白：空格是 Base45 的合法字符
        _sender.onScanned(content);
        return;
      }
    }
  }

  Future<void> _pasteForDebug() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (mounted) await _sender.submitQr(data?.text ?? '');
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText(ref.watch(appLanguageProvider));
    return Scaffold(
      backgroundColor: SettingsColors.background(context),
      appBar: SettingsAppBar(title: text.t('md_auth_entry')),
      body: SettingsPanel(children: _content(text)),
    );
  }

  List<Widget> _content(AppText text) {
    if (!_warned) {
      return _sender.canAuthorize
          ? _buildWarning(text)
          : [KeyGateErrorBox(text.t('md_auth_gate_blocked'))];
    }
    return switch (_sender.stage) {
      PairingSenderStage.scanning => _buildScan(text),
      PairingSenderStage.checking ||
      PairingSenderStage.sending =>
        const [Center(child: CircularProgressIndicator())],
      PairingSenderStage.confirm => _buildConfirm(text),
      PairingSenderStage.waiting => [
          const Center(child: CircularProgressIndicator()),
          const SizedBox(height: 16),
          _hint(text.t('md_auth_waiting')),
        ],
      PairingSenderStage.showingCode => _buildCode(text, mac: DesktopLayout.enabled),
      PairingSenderStage.done => [
          SettingsHero(
            icon: Icons.check_rounded,
            color: SettingsIconColors.green,
            title: text.t('md_auth_done'),
          ),
          SettingsPrimaryButton(
            label: text.t('confirm'),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      PairingSenderStage.unconfirmed => _buildFailed(text, 'md_auth_unconfirmed'),
      PairingSenderStage.failed =>
        _buildFailed(text, _sender.errorKey ?? 'md_auth_failed'),
    };
  }

  List<Widget> _buildWarning(AppText text) => [
        SettingsHero(
          icon: Icons.priority_high_rounded,
          color: SettingsIconColors.orange,
          title: text.t('md_auth_warning_title'),
        ),
        SettingsTextCard(text.t('md_auth_warning_body')),
        const SizedBox(height: 22),
        SettingsPrimaryButton(
          label: text.t('md_auth_warning_continue'),
          onPressed: _acceptWarning,
        ),
      ];

  List<Widget> _buildScan(AppText text) => [
        _hint(text.t('md_auth_scan_hint')),
        const SizedBox(height: 16),
        AspectRatio(
          aspectRatio: 1,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: widget.scanner ??
                MobileScanner(
                  controller: _scanner ??= MobileScannerController(
                      formats: const [BarcodeFormat.qrCode]),
                  onDetect: _onDetect,
                  errorBuilder: (context, error) => Container(
                    color:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    padding: const EdgeInsets.all(16),
                    alignment: Alignment.center,
                    child: Text(text.t('migration_err_camera'),
                        textAlign: TextAlign.center),
                  ),
                ),
          ),
        ),
        if (_sender.errorKey case final key?) ...[
          const SizedBox(height: 16),
          KeyGateErrorBox(text.t(key)),
        ],
        if (kDebugMode) ...[
          const SizedBox(height: 12),
          TextButton(
            onPressed: _pasteForDebug,
            child: const Text('DEBUG_PAIR_PASTE'),
          ),
        ],
      ];

  List<Widget> _buildConfirm(AppText text) {
    final name = _sender.peerName;
    final type = _sender.peerType;
    // 名称是对方给的，最后代入，免得里面的 {type} 被当成占位符
    final peer = text
        .t('md_auth_peer')
        .replaceAll('{type}', type.isEmpty ? '?' : type)
        .replaceAll('{name}', name.isEmpty ? text.t('md_list_unnamed') : name);
    return [
      SettingsHero(
        icon: switch (type) {
          'iOS' => Icons.phone_iphone_rounded,
          'Android' => Icons.phone_android_rounded,
          'macOS' => Icons.laptop_mac_rounded,
          'Windows' => Icons.desktop_windows_rounded,
          _ => Icons.devices_other_rounded,
        },
        color: SettingsIconColors.blue,
        title: peer,
      ),
      SettingsTextCard(text.t('md_auth_warning_body')),
      const SizedBox(height: 22),
      SettingsPrimaryButton(
          label: text.t('md_auth_confirm'), onPressed: _sender.authorize),
      const SizedBox(height: 10),
      SettingsSecondaryButton(
        label: text.t('cancel'),
        onPressed: () => Navigator.of(context).pop(),
      ),
    ];
  }

  List<Widget> _buildCode(AppText text, {required bool mac}) => [
        _hint(text.t('md_auth_code_hint')),
        const SizedBox(height: 18),
        SettingsCard(
          padding:
              EdgeInsets.symmetric(horizontal: 16, vertical: mac ? 16 : 26),
          // 不能选中复制：只该由用户看着输到另一台设备上
          child: SelectionContainer.disabled(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                _sender.shortCode ?? '',
                style: TextStyle(
                  fontSize: mac ? 32 : 44,
                  fontWeight: FontWeight.w600,
                  letterSpacing: mac ? 8 : 10,
                  color: Theme.of(context).colorScheme.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
      ];

  List<Widget> _buildFailed(AppText text, String key) => [
        KeyGateErrorBox(text.t(key)),
        const SizedBox(height: 20),
        SettingsPrimaryButton(
            label: text.t('md_pair_restart'), onPressed: _sender.restart),
      ];

  Widget _hint(String message) => Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(
            fontSize: DesktopLayout.enabled ? TgMac.text : 16,
            height: 1.45,
            color: Theme.of(context).colorScheme.onSurface),
      );
}
