import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../../services/auth_service.dart';
import '../../../services/key_migration/identity_key_gate.dart';
import '../../../services/key_migration/key_migration_service.dart';
import '../../../services/key_migration/migration_codec.dart';
import '../../../services/key_migration/migration_flow.dart';
import '../../../services/signal_protocol_service.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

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
      await IdentityKeyGate().completeMigration();
      _code = null;
      // 钥已在本机：现在才启动 WS、通话、设备注册
      AuthService().startPostLoginNetworkServices();
      AuthService().refreshHasPassword().catchError((Object _) => true);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(text.t('migration_import_success'))),
      );
      Navigator.of(context).pushNamedAndRemoveUntil('/home', (route) => false);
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
        appBar: AppBar(title: Text(text.t('migration_import_title'))),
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
                    children: _code == null
                        ? _buildScanStep(theme, text)
                        : _buildPinStep(theme, text),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildScanStep(ThemeData theme, AppText text) {
    return [
      Text(
        text.t('migration_import_scan_hint'),
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 16),
      AspectRatio(
        aspectRatio: 1,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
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
        _errorBox(theme, _error!),
      ],
    ];
  }

  List<Widget> _buildPinStep(ThemeData theme, AppText text) {
    return [
      Icon(Icons.qr_code_2, size: 44, color: theme.colorScheme.primary),
      const SizedBox(height: 12),
      Text(
        text.t('migration_import_pin_title'),
        textAlign: TextAlign.center,
        style: theme.textTheme.titleMedium,
      ),
      const SizedBox(height: 8),
      Text(
        text.t('migration_import_pin_hint'),
        textAlign: TextAlign.center,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 16),
      TextField(
        controller: _pinController,
        enabled: !_working,
        autofocus: true,
        keyboardType: TextInputType.number,
        textAlign: TextAlign.center,
        maxLength: kMigrationPinLength,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        style: theme.textTheme.headlineSmall?.copyWith(letterSpacing: 8),
        decoration: InputDecoration(
          labelText: text.t('migration_import_pin_label'),
          border: const OutlineInputBorder(),
          counterText: '',
        ),
        onSubmitted: (_) => _import(),
      ),
      if (_error != null) ...[
        const SizedBox(height: 16),
        _errorBox(theme, _error!),
      ],
      const SizedBox(height: 20),
      ElevatedButton(
        onPressed: _working ? null : _import,
        style: ElevatedButton.styleFrom(
          padding: const EdgeInsets.symmetric(vertical: 16),
        ),
        child: _working
            ? const SizedBox(
                height: 20,
                width: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Text(text.t('migration_import_submit')),
      ),
      const SizedBox(height: 8),
      TextButton(
        onPressed: _working ? null : () => _rescan(clearError: true),
        child: Text(text.t('migration_import_rescan')),
      ),
    ];
  }

  Widget _errorBox(ThemeData theme, String message) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        message,
        style: TextStyle(color: theme.colorScheme.onErrorContainer),
      ),
    );
  }
}
