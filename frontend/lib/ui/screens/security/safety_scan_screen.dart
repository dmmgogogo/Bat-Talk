import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';

/// 用相机扫对方屏幕上的安全码，返回扫到的原文。
///
/// 只支持相机：从相册或聊天图片识别的话，图片本身可能是中间人发来的，核对就没有意义。
class SafetyScanScreen extends ConsumerStatefulWidget {
  const SafetyScanScreen({super.key});

  @override
  ConsumerState<SafetyScanScreen> createState() => _SafetyScanScreenState();
}

class _SafetyScanScreenState extends ConsumerState<SafetyScanScreen> {
  final MobileScannerController _scanner = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
  );
  bool _done = false;

  @override
  void dispose() {
    _scanner.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null || raw.isEmpty) continue;
      _done = true;
      Navigator.of(context).pop(raw);
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    return Scaffold(
      appBar: AppBar(title: Text(text.t('safety_title'))),
      body: AppSkin.background(
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  text.t('safety_scan_hint'),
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
                          text.t('safety_scan_no_camera'),
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
