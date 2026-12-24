// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:path_provider/path_provider.dart';
import '../../../../utils/exceptions.dart';
import '../../../../config/app_config.dart';
import '../../../../services/attachment_service.dart';
import '../../../../services/local_content_cleaner.dart';
import '../../../../utils/attachment_payload.dart';

/// 下面的 [EncryptedImage] 只显示本机已有的图，没有的不下载。
class LocalImagesOnly extends InheritedWidget {
  const LocalImagesOnly({super.key, required super.child});

  static bool of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<LocalImagesOnly>() != null;

  @override
  bool updateShouldNotify(LocalImagesOnly oldWidget) => false;
}

/// 加密图片组件
///
/// - 有 [fileKey] + [fileIv] 时：下载密文 → AES 解密 → 显示
/// - 没有时不自动下载，只显示占位；用户点开后（[loadUnencrypted]）才加载
///
/// 地址不可信时不发请求。缓存三级结构：内存 → 磁盘 → 网络下载解密
class EncryptedImage extends StatefulWidget {
  final String imageUrl;
  final String? fileKey;
  final String? fileIv;
  final bool loadUnencrypted;
  final BoxFit fit;
  final Widget Function(BuildContext, String)? placeholder;
  final Widget Function(BuildContext, String, dynamic)? errorWidget;

  const EncryptedImage({
    super.key,
    required this.imageUrl,
    this.fileKey,
    this.fileIv,
    this.loadUnencrypted = false,
    this.fit = BoxFit.cover,
    this.placeholder,
    this.errorWidget,
  });

  /// 清掉内存里解密后的图片（退出登录时）。
  static void clearMemory() => _EncryptedImageState._memCache.clear();

  @override
  State<EncryptedImage> createState() => _EncryptedImageState();
}

class _EncryptedImageState extends State<EncryptedImage> {
  static final Map<String, Uint8List> _memCache = {};
  static String? _diskCacheDir;

  Uint8List? _imageBytes;
  late bool _loading = _shouldLoad;
  String? _error;

  /// 本机没有，又不许下载。
  bool _notLocal = false;

  bool get _shouldLoad =>
      widget.loadUnencrypted ||
      (widget.fileKey != null && widget.fileIv != null);

  @override
  void initState() {
    super.initState();
    if (_shouldLoad) {
      _loadImage();
    }
  }

  @override
  void didUpdateWidget(covariant EncryptedImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final imageChanged = oldWidget.imageUrl != widget.imageUrl ||
        oldWidget.fileKey != widget.fileKey ||
        oldWidget.fileIv != widget.fileIv;
    if (!imageChanged) return;

    _imageBytes = null;
    _error = null;
    _loading = _shouldLoad;
    setState(() {});

    if (_shouldLoad) {
      _loadImage();
    }
  }

  static Future<String> _getDiskCacheDir() async {
    if (_diskCacheDir != null) return _diskCacheDir!;
    final dir = await getTemporaryDirectory();
    final cacheDir = Directory('${dir.path}/encrypted_images');
    if (!cacheDir.existsSync()) {
      cacheDir.createSync(recursive: true);
    }
    _diskCacheDir = cacheDir.path;
    return _diskCacheDir!;
  }

  Future<void> _loadImage() async {
    // 先查地址再查缓存：不可信的地址不能靠缓存显示出来
    if (trustedAttachmentUri(widget.imageUrl) == null) {
      setState(() {
        _error = const UntrustedAttachmentException().toString();
        _loading = false;
      });
      return;
    }
    final resolvedUrl = AppConfig.resolveFileUrl(widget.imageUrl);
    final memKey = '$resolvedUrl|${widget.fileKey}|${widget.fileIv}';

    // L1: 内存缓存
    if (_memCache.containsKey(memKey)) {
      if (mounted) {
        setState(() {
          _imageBytes = _memCache[memKey];
          _loading = false;
        });
      }
      return;
    }

    // L2: 磁盘缓存（Web 不支持文件系统）
    if (!kIsWeb) {
      try {
        final dirPath = await _getDiskCacheDir();
        final hash = attachmentCacheKey(resolvedUrl, widget.fileKey, widget.fileIv);
        final file = File('$dirPath/$hash.dec');
        if (file.existsSync()) {
          final bytes = await file.readAsBytes();
          _memCache[memKey] = bytes;
          if (mounted) {
            setState(() {
              _imageBytes = bytes;
              _loading = false;
            });
          }
          return;
        }
      } catch (_) {
        // 磁盘读取失败，继续走网络
      }
    }

    if (!mounted) return;
    if (LocalImagesOnly.of(context)) {
      setState(() {
        _notLocal = true;
        _loading = false;
      });
      return;
    }

    // L3: 网络下载 + 解密
    final epoch = LocalContentCleaner.epoch;
    try {
      final decrypted = await const AttachmentService().download(
        widget.imageUrl,
        fileKey: widget.fileKey,
        fileIv: widget.fileIv,
      );

      // 下载途中已退出登录，不留下解密内容
      if (epoch != LocalContentCleaner.epoch) return;

      // 写入内存缓存
      _memCache[memKey] = decrypted;

      // 异步写入磁盘缓存
      if (!kIsWeb) {
        _writeDiskCache(resolvedUrl, widget.fileKey, widget.fileIv, decrypted);
      }

      if (mounted) {
        setState(() {
          _imageBytes = decrypted;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = errorText(e);
          _loading = false;
        });
      }
    }
  }

  static Future<void> _writeDiskCache(
      String url, String? fileKey, String? fileIv, Uint8List bytes) async {
    try {
      final dirPath = await _getDiskCacheDir();
      final hash = attachmentCacheKey(url, fileKey, fileIv);
      await File('$dirPath/$hash.dec').writeAsBytes(bytes);
    } catch (_) {
      // 写入失败不影响功能
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_shouldLoad) {
      return const SizedBox(
        width: 180,
        height: 120,
        child: Center(child: Icon(Icons.no_encryption_outlined)),
      );
    }

    if (_loading) {
      return widget.placeholder?.call(context, widget.imageUrl) ??
          const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (_notLocal) {
      return const SizedBox(
        width: 180,
        height: 120,
        child: Center(child: Icon(Icons.image_outlined)),
      );
    }

    if (_error != null || _imageBytes == null) {
      return widget.errorWidget?.call(context, widget.imageUrl, _error) ??
          const Center(child: Icon(Icons.broken_image));
    }

    return Image.memory(
      _imageBytes!,
      fit: widget.fit,
      errorBuilder: (context, error, _) =>
          widget.errorWidget?.call(context, widget.imageUrl, error) ??
          const Center(child: Icon(Icons.broken_image)),
    );
  }
}
