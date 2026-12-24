// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugPrint, kIsWeb, listEquals;
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../utils/exceptions.dart';
import '../utils/photo_metadata.dart';
import 'local_content_cleaner.dart';
import 'unsent_messages.dart' show newClientMsgId;

/// 发出去的图片都先经过这里：去掉定位、机型、时间等，方向不变。
///
/// JPEG、PNG、GIF、WebP 只去信息，画面不重新压缩，动图仍是动图；HEIC 等其他能解开的
/// 静态图转成 PNG，最长边 [maxSide]。处理不了的抛 [AppException]，不会原样发出去。
Future<({Uint8List bytes, String extension})> cleanImage(Uint8List source,
    {int maxSide = 1920}) async {
  try {
    final clean = stripImageMetadata(source);
    if (clean != null) return clean;
  } on FormatException catch (e) {
    debugPrint('图片不完整，改为重新编码: $e');
  }
  try {
    return (bytes: await _encodePng(source, maxSide), extension: '.png');
  } catch (e) {
    debugPrint('图片处理不了: $e');
    throw AppException(
        AppText(AppLanguageNotifier.currentLanguage()).t('image_unreadable'));
  }
}

Future<Uint8List> _encodePng(Uint8List source, int maxSide) async {
  final codec = await ui.instantiateImageCodec(source);
  try {
    // 动图转出来只剩一帧，宁可不发
    if (codec.frameCount > 1) throw const FormatException('Animated');
    var image = (await codec.getNextFrame()).image;
    final scale = maxSide / math.max(image.width, image.height);
    if (scale < 1) {
      final width = math.max(1, (image.width * scale).round());
      final height = math.max(1, (image.height * scale).round());
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawImageRect(
          image,
          ui.Rect.fromLTWH(
              0, 0, image.width.toDouble(), image.height.toDouble()),
          ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
          ui.Paint()..filterQuality = ui.FilterQuality.medium);
      final picture = recorder.endRecording();
      final original = image;
      image = await picture.toImage(width, height);
      picture.dispose();
      original.dispose();
    }
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return stripImageMetadata(png!.buffer.asUint8List())!.bytes;
  } finally {
    codec.dispose();
  }
}

/// 把 [file] 处理好再交给 [send]。处理过的副本在临时目录里，[send] 结束就删。
Future<T> withCleanImage<T>(
    XFile file, Future<T> Function(XFile clean) send) async {
  file = await _animatedOriginal(file);
  if (await file.length() > AppConfig.maxFileSize) {
    throw AppException(AppText(AppLanguageNotifier.currentLanguage())
        .t('attachment_image_too_large'));
  }
  final source = await file.readAsBytes();
  final clean = await cleanImage(source);
  final name = _rename(file.name, clean.extension);
  if (name == file.name && listEquals(clean.bytes, source)) return send(file);
  if (kIsWeb) {
    return send(XFile.fromData(clean.bytes, name: name));
  }
  // 名字要原样发给对方，所以各放一个目录
  final dir = Directory('${(await getTemporaryDirectory()).path}/'
      '${LocalContentCleaner.imageDir}/${newClientMsgId()}');
  try {
    await dir.create(recursive: true);
    final copy = File('${dir.path}/$name');
    await copy.writeAsBytes(clean.bytes, flush: true);
    return await send(XFile(copy.path));
  } finally {
    try {
      await dir.delete(recursive: true);
    } on PathNotFoundException {
      // 途中退出登录，已经清掉了
    } catch (e) {
      debugPrint('删除图片副本失败: $e');
    }
  }
}

/// 安卓的 image_picker 缩放动图时只画了第一帧，换回它留在 <缓存>/<UUID>/ 里的原图。
Future<XFile> _animatedOriginal(XFile picked) async {
  final match = RegExp(r'^(.*)/scaled_([^/]+\.(gif|webp))$', caseSensitive: false)
      .firstMatch(picked.path);
  if (kIsWeb || match == null) return picked;
  File? newest;
  DateTime? at;
  final uuid = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');
  await for (final dir in Directory(match[1]!).list(followLinks: false)) {
    if (dir is! Directory || !uuid.hasMatch(dir.path.split('/').last)) continue;
    final file = File('${dir.path}/${match[2]}');
    if (!await file.exists()) continue;
    final modified = await file.lastModified();
    if (at == null || modified.isAfter(at)) (newest, at) = (file, modified);
  }
  if (newest == null || await newest.length() > AppConfig.maxImageSize) {
    return picked;
  }
  return isAnimatedImage(await newest.readAsBytes())
      ? XFile(newest.path)
      : picked;
}

/// 后缀与内容一致，否则对方按后缀打不开。
String _rename(String name, String extension) {
  final dot = name.lastIndexOf('.');
  final old = dot < 0 ? '' : name.substring(dot).toLowerCase();
  if (old == extension || (old == '.jpeg' && extension == '.jpg')) return name;
  return '${dot < 0 ? name : name.substring(0, dot)}$extension';
}
