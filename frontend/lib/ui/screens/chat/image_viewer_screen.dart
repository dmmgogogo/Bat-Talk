// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/desktop_caps.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import 'widgets/encrypted_image.dart';

/// 全屏图片查看器
///
/// 支持加密和非加密图片。
class ImageViewerScreen extends ConsumerWidget {
  final String imageUrl;
  final String? heroTag;
  final String? fileKey;
  final String? fileIv;

  const ImageViewerScreen({
    super.key,
    required this.imageUrl,
    this.heroTag,
    this.fileKey,
    this.fileIv,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.watch(appLanguageProvider));

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        elevation: 0,
        leadingWidth: DesktopLayout.enabled
            ? TgMac.trafficLights + kToolbarHeight
            : null,
        leading: Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            width: kToolbarHeight,
            child: IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.pop(context),
            ),
          ),
        ),
      ),
      body: Center(
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 4.0,
          child: heroTag != null
              ? Hero(
                  tag: heroTag!,
                  child: _buildImage(text),
                )
              : _buildImage(text),
        ),
      ),
    );
  }

  Widget _buildImage(AppText text) {
    return EncryptedImage(
      imageUrl: imageUrl,
      fileKey: fileKey,
      fileIv: fileIv,
      loadUnencrypted: true, // 用户点开才会到这里
      fit: BoxFit.contain,
      placeholder: (context, url) => const Center(
        child: CircularProgressIndicator(color: Colors.white),
      ),
      errorWidget: (context, url, error) => Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.broken_image, size: 64, color: Colors.white54),
          const SizedBox(height: 16),
          Text(
            text.t('image_load_failed'),
            style: TextStyle(color: Colors.white.withValues(alpha: 0.7)),
          ),
        ],
      ),
    );
  }
}
