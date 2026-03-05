import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' as crypto;
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:path_provider/path_provider.dart';
import '../../../../config/app_config.dart';
import '../../../../services/file_crypto_service.dart';

/// 加密图片组件
///
/// 支持加密和非加密两种模式：
/// - 有 [fileKey] + [fileIv] 时：下载密文 → AES 解密 → 显示
/// - 无加密信息时：使用 CachedNetworkImage 直接加载（向后兼容旧消息）
///
/// 缓存三级结构：内存 → 磁盘 → 网络下载解密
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
  static final Map<String, Uint8List> _memCache = {};
  static String? _diskCacheDir;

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

  static String _cacheKeyHash(String url, String fileKey, String fileIv) {
    final raw = '$url|$fileKey|$fileIv';
    return crypto.sha256.convert(utf8.encode(raw)).toString();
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

  Future<void> _loadEncryptedImage() async {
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
        final hash = _cacheKeyHash(resolvedUrl, widget.fileKey!, widget.fileIv!);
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

    // L3: 网络下载 + 解密
    try {
      final response = await Dio().get<List<int>>(
        resolvedUrl,
        options: Options(responseType: ResponseType.bytes),
      );

      final crypto = FileCryptoService();
      final decrypted = crypto.decryptBytes(
        Uint8List.fromList(response.data!),
        widget.fileKey!,
        widget.fileIv!,
      );

      // 写入内存缓存
      _memCache[memKey] = decrypted;

      // 异步写入磁盘缓存
      if (!kIsWeb) {
        _writeDiskCache(resolvedUrl, widget.fileKey!, widget.fileIv!, decrypted);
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
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  static Future<void> _writeDiskCache(
      String url, String fileKey, String fileIv, Uint8List bytes) async {
    try {
      final dirPath = await _getDiskCacheDir();
      final hash = _cacheKeyHash(url, fileKey, fileIv);
      await File('$dirPath/$hash.dec').writeAsBytes(bytes);
    } catch (_) {
      // 写入失败不影响功能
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
