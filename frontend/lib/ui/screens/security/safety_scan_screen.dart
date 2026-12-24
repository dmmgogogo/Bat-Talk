// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../../platform/desktop_caps.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/settings/settings_form.dart';
import '../../widgets/settings/settings_list.dart';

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
      backgroundColor: SettingsColors.background(context),
      appBar: SettingsAppBar(title: text.t('safety_title')),
      body: SettingsPanel(children: [
        Text(
          text.t('safety_scan_hint'),
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: DesktopLayout.enabled ? TgMac.text : 15,
              height: 1.45,
              color: theme.colorScheme.onSurface),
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
                  text.t('safety_scan_no_camera'),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}
