import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../../../config/app_config.dart';
import '../../../../services/file_crypto_service.dart';

/// 加密图片组件
///
/// 支持加密和非加密两种模式：
/// - 有 [fileKey] + [fileIv] 时：下载密文 → AES 解密 → 显示
/// - 无加密信息时：使用 CachedNetworkImage 直接加载（向后兼容旧消息）
class EncryptedImage extends StatefulWidget {
  final String imageUrl;
  final String? fileKey;
  final String? fileIv;
  final BoxFit fit;
  final Widget Function(BuildContext, String)? placeholder;
  final Widget Function(BuildContext, String, dynamic)? errorWidget;

  const EncryptedImage({
    super.key,
    required this.imageUrl,
    this.fileKey,
    this.fileIv,
    this.fit = BoxFit.cover,
    this.placeholder,
    this.errorWidget,
  });

  @override
  State<EncryptedImage> createState() => _EncryptedImageState();
}

class _EncryptedImageState extends State<EncryptedImage> {
  // 内存缓存（同一 URL 不重复下载）
  static final Map<String, Uint8List> _memCache = {};

  Uint8List? _imageBytes;
  bool _loading = true;
  String? _error;

  bool get _isEncrypted => widget.fileKey != null && widget.fileIv != null;

  @override
  void initState() {
    super.initState();
    if (_isEncrypted) {
      _loadEncryptedImage();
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
    _loading = _isEncrypted;
    setState(() {});

    if (_isEncrypted) {
      _loadEncryptedImage();
    }
  }

  Future<void> _loadEncryptedImage() async {
    final resolvedUrl = AppConfig.resolveFileUrl(widget.imageUrl);
    final cacheKey = '$resolvedUrl|${widget.fileKey}|${widget.fileIv}';

    // 检查内存缓存
    if (_memCache.containsKey(cacheKey)) {
      if (mounted) {
        setState(() {
          _imageBytes = _memCache[cacheKey];
          _loading = false;
        });
      }
      return;
    }

    try {
      // 下载加密文件
      final response = await Dio().get<List<int>>(
        resolvedUrl,
        options: Options(responseType: ResponseType.bytes),
      );

      // 解密
      final crypto = FileCryptoService();
      final decrypted = crypto.decryptBytes(
        Uint8List.fromList(response.data!),
        widget.fileKey!,
        widget.fileIv!,
      );

      // 缓存到内存
      _memCache[cacheKey] = decrypted;

      if (mounted) {
        setState(() {
          _imageBytes = decrypted;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // 非加密模式：直接用 CachedNetworkImage
    if (!_isEncrypted) {
      final url = AppConfig.resolveFileUrl(widget.imageUrl);
      return CachedNetworkImage(
        imageUrl: url,
        fit: widget.fit,
        placeholder: widget.placeholder,
        errorWidget: widget.errorWidget,
      );
    }

    // 加密模式
    if (_loading) {
      return widget.placeholder?.call(context, widget.imageUrl) ??
          const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    if (_error != null || _imageBytes == null) {
      return widget.errorWidget?.call(context, widget.imageUrl, _error) ??
          const Center(child: Icon(Icons.broken_image));
    }

    return Image.memory(
      _imageBytes!,
      fit: widget.fit,
    );
  }
}
