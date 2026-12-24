// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/key_migration_service.dart';
import '../../../services/key_migration/migration_codec.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';
import '../auth/key_gate_screen.dart';
import '../../../utils/dialogs.dart';

/// 新手机：扫旧手机的迁移码 → 输 PIN → 导入身份钥和群密钥 → 进首页。
///
/// 从迁移询问页进入，此时本机没有身份钥、WS 还没连。导入成功才清「待迁移」标记、
/// 启动网络服务。失败时本机不改（导入服务按备份回滚），可以重扫或回到询问页。
class ImportMigrationScreen extends ConsumerStatefulWidget {
  const ImportMigrationScreen({super.key});

  @override
  ConsumerState<ImportMigrationScreen> createState() =>
      _ImportMigrationScreenState();
}

class _ImportMigrationScreenState extends ConsumerState<ImportMigrationScreen> {
  final MobileScannerController _scanner = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
  );
  final TextEditingController _pinController = TextEditingController();
  final PinAttemptLimiter _limiter = PinAttemptLimiter();

  /// 扫到的迁移码（原样保存，不 trim：空格是 Base45 的合法字符）
  String? _code;

  /// PIN 错满次数作废的码：本页再扫到也不接受，需要旧手机重新出码
  final Set<String> _burnedCodes = {};
  bool _working = false;
  String? _error;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void dispose() {
    _scanner.dispose();
    _pinController.dispose();
    _code = null;
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_code != null || _working) return;
    String? raw;
    for (final b in capture.barcodes) {
      if (b.rawValue != null && b.rawValue!.isNotEmpty) {
        raw = b.rawValue;
        break;
      }
    }
    if (raw == null) return;
    if (_burnedCodes.contains(raw)) {
      final text = _text;
      setState(() => _error = text.t('migration_err_too_many_attempts'));
      return;
    }
    _scanner.stop();
    setState(() {
      _code = raw;
      _error = null;
      _pinController.clear();
      _limiter.reset();
    });
  }

  /// 回到扫码。扫码组件重新挂上时会自己启动摄像头（控制器 autoStart），
  /// 这里不能再手动 start，否则会重复启动。
  void _rescan({bool clearError = false}) {
    setState(() {
      _code = null;
      if (clearError) _error = null;
      _pinController.clear();
      _limiter.reset();
    });
  }

  Future<void> _import() async {
    final text = _text;
    final code = _code;
    if (code == null || _working) return;
    final pin = _pinController.text;
    if (normalizeMigrationPin(pin) == null) {
      setState(() => _error = text.t('migration_err_pin_format'));
      return;
    }

    setState(() {
      _working = true;
      _error = null;
    });
    try {
      final payload = await decodeMigrationInBackground(code, pin);
      try {
        final userId = SignalProtocolService().currentUserId;
        if (userId == null) throw StateError('SignalProtocolService 未初始化');
        await KeyMigrationService().importPayload(
          payload,
          currentUserId: userId,
          fetchServerFingerprint: KeyMigrationService.fetchOwnServerFingerprint,
        );
      } finally {
        wipeMigrationPayload(payload);
      }
      final result = await IdentityKeyGate().completeMigration();
      _code = null;
      if (!mounted) return;
      showToastOn(ScaffoldMessenger.of(context),
          text.t('migration_import_success'),
          kind: ToastKind.success);
      // 钥已在本机：放行才启动 WS、通话、设备注册并进首页，待授权没通过时去对应页面
      await leaveKeyGate(context, result);
    } on MigrationWrongPinOrCorrupt {
      if (!mounted) return;
      if (_limiter.recordFailure()) {
        // 次数用完：这个码作废，回到扫码，需要旧手机重新出码
        _burnedCodes.add(code);
        setState(() => _error = text.t('migration_err_too_many_attempts'));
        _rescan();
      } else {
        setState(() => _error = text
            .t('migration_err_wrong_pin')
            .replaceAll('{count}', '${_limiter.remaining}'));
      }
    } catch (e) {
      if (!mounted) return;
      final key = migrationErrorTextKey(e);
      setState(() => _error = text.t(key));
      // 扫到的不是迁移码 / 版本不支持：直接回到扫码
      if (key == 'migration_err_not_a_code' ||
          key == 'migration_err_unsupported_version') {
        _rescan();
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));

    return PopScope(
      canPop: !_working,
      child: Scaffold(
        backgroundColor: SettingsColors.background(context),
        appBar: SettingsAppBar(title: text.t('migration_import_title')),
        body: SettingsPanel(
          children: _code == null
              ? _buildScanStep(theme, text)
              : _buildPinStep(text),
        ),
      ),
    );
  }

  List<Widget> _buildScanStep(ThemeData theme, AppText text) {
    return [
      Text(
        text.t('migration_import_scan_hint'),
        textAlign: TextAlign.center,
        style: TextStyle(
            fontSize: 15, height: 1.45, color: theme.colorScheme.onSurface),
      ),
      const SizedBox(height: 16),
      AspectRatio(
        aspectRatio: 1,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: MobileScanner(
            controller: _scanner,
            onDetect: _onDetect,
            errorBuilder: (context, error) => Container(
              color: theme.colorScheme.surfaceContainerHighest,
              padding: const EdgeInsets.all(16),
              alignment: Alignment.center,
              child: Text(
                text.t('migration_err_camera'),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ),
      ),
      if (_error != null) ...[
        const SizedBox(height: 16),
        SettingsErrorNotice(_error!),
      ],
    ];
  }

  List<Widget> _buildPinStep(AppText text) {
    return [
      SettingsHero(
        icon: Icons.dialpad_rounded,
        color: SettingsIconColors.blue,
        title: text.t('migration_import_pin_title'),
        subtitle: text.t('migration_import_pin_hint'),
      ),
      SettingsCodeField(
        controller: _pinController,
        length: kMigrationPinLength,
        label: text.t('migration_import_pin_label'),
        enabled: !_working,
        onSubmitted: _import,
      ),
      if (_error != null) ...[
        const SizedBox(height: 14),
        SettingsErrorNotice(_error!),
      ],
      const SizedBox(height: 22),
      SettingsPrimaryButton(
        label: text.t('migration_import_submit'),
        loading: _working,
        onPressed: _import,
      ),
      const SizedBox(height: 10),
      SettingsSecondaryButton(
        label: text.t('migration_import_rescan'),
        onPressed: _working ? null : () => _rescan(clearError: true),
      ),
    ];
  }
}
