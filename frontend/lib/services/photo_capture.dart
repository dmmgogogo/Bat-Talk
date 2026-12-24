// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hive/hive.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import '../platform/desktop_caps.dart';
import '../utils/photo_metadata.dart';
import 'local_content_cleaner.dart';
import 'photo_outbox_store.dart';
import 'unsent_messages.dart' show newClientMsgId;

/// 拍好、已经去掉拍摄信息的照片。只在应用的临时目录里，用完要 [delete]。
class CapturedPhoto {
  const CapturedPhoto(this.path);

  final String path;

  Future<void> delete() => _deleteQuietly(path);
}

enum CameraProblem { denied, restricted, notFound, failed }

class CameraException implements Exception {
  const CameraException(this.problem);

  final CameraProblem problem;

  @override
  String toString() => 'Camera ${problem.name}';
}

Future<void> _deleteQuietly(String path) async {
  try {
    await File(path).delete();
  } on PathNotFoundException {
    // 已经没有了
  } catch (e) {
    debugPrint('删除照片临时文件失败: $e');
  }
}

/// 从聊天列表拍照。照片不进系统相册。
class PhotoCapture {
  PhotoCapture._();

  /// 临时目录里的子目录名，退出登录时由 [LocalContentCleaner] 清掉。
  static const folder = LocalContentCleaner.photoDir;

  /// 相机打开期间记着是谁打开的。安卓可能在这时回收应用，下次启动据此取回；
  /// 聊天页、换头像时丢的照片也在同一个地方，没有这个标记就不能拿。
  static const _pendingKey = 'photo_capture_pending';

  static final _picker = ImagePicker();
  static Future<void>? _swept;

  @visibleForTesting
  static void debugReset() => _swept = null;

  /// 清掉上次运行留下的照片，还能重试的（见 [PhotoOutboxStore]）除外。
  static Future<void> _sweep() async {
    try {
      final temp = (await getTemporaryDirectory()).path;
      final kept = {
        for (final photo in await PhotoOutboxStore.load())
          if (!photo.imageSent)
            if (await PhotoOutboxStore.usablePath(photo) case final path?) path
      };
      for (final name in [folder, LocalContentCleaner.imageDir]) {
        final dir = Directory('$temp/$name');
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(followLinks: false)) {
          if (!kept.contains(entity.path)) await entity.delete(recursive: true);
        }
      }
    } catch (e) {
      debugPrint('清理上次的照片失败: $e');
    }
  }

  static const _channel = MethodChannel('secure_chat/push');

  /// 收起打开着的系统相机，等于用户点了取消。没有打开时什么都不做。
  static Future<void> dismissCamera() async {
    if (!DesktopCaps.camera) return;
    try {
      await _channel.invokeMethod<void>('dismissCamera');
    } catch (e) {
      debugPrint('收起相机失败: $e');
    }
  }

  /// 打开系统相机。取消返回 null，打不开抛 [CameraException]。
  static Future<CapturedPhoto?> take(int userId) async {
    await (_swept ??= _sweep());
    final settings = Hive.box(AppConfig.settingsBox);
    final epoch = LocalContentCleaner.epoch;
    await settings.put(_pendingKey, userId);
    try {
      // 尺寸和质量同聊天页
      final file = await _picker.pickImage(
        source: ImageSource.camera,
        maxWidth: 1920,
        maxHeight: 1920,
        imageQuality: 85,
        requestFullMetadata: false,
      );
      return file == null ? null : await _adopt(file, epoch);
    } on PlatformException catch (e) {
      throw CameraException(switch (e.code) {
        'camera_access_denied' => CameraProblem.denied,
        'camera_access_restricted' => CameraProblem.restricted,
        'no_available_camera' => CameraProblem.notFound,
        _ => CameraProblem.failed,
      });
    } on CameraException {
      rethrow;
    } catch (e) {
      debugPrint('拍照失败: $e');
      throw const CameraException(CameraProblem.failed);
    } finally {
      await settings.delete(_pendingKey);
    }
  }

  /// 进入聊天列表时调用：清掉上次留下的，取回安卓回收应用时丢掉的那张。
  static Future<CapturedPhoto?> recover(int? userId) async {
    await (_swept ??= _sweep());
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    final settings = Hive.box(AppConfig.settingsBox);
    final owner = settings.get(_pendingKey);
    if (owner == null) return null;
    final epoch = LocalContentCleaner.epoch;
    try {
      await settings.delete(_pendingKey);
      final file = (await _picker.retrieveLostData()).file;
      if (file == null) return null;
      if (owner != userId) {
        await _deleteOriginals(file.path);
        return null;
      }
      return await _adopt(file, epoch);
    } catch (e) {
      debugPrint('取回照片失败: $e');
      return null;
    }
  }

  /// 去掉拍摄信息后另存一份，插件写的都删掉。途中退出了登录返回 null。
  static Future<CapturedPhoto?> _adopt(XFile file, int epoch) async {
    CapturedPhoto? photo;
    try {
      final clean = stripPhotoMetadata(await file.readAsBytes());
      if (epoch != LocalContentCleaner.epoch) return null;
      final dir = Directory('${(await getTemporaryDirectory()).path}/$folder');
      await dir.create(recursive: true);
      // 文件名会随消息发给对方，用随机的
      photo = CapturedPhoto('${dir.path}/photo_${newClientMsgId()}.jpg');
      await File(photo.path).writeAsBytes(clean, flush: true);
      if (epoch == LocalContentCleaner.epoch) return photo;
      await photo.delete();
      return null;
    } catch (_) {
      await photo?.delete(); // 磁盘满时不留半截
      // 途中退出了登录，文件已经被清掉
      if (epoch != LocalContentCleaner.epoch) return null;
      rethrow;
    } finally {
      await _deleteOriginals(file.path);
    }
  }

  /// 安卓的缩放图叫 scaled_原名，相机写的原图在同一个目录里。
  static Future<void> _deleteOriginals(String path) async {
    await _deleteQuietly(path);
    final slash = path.lastIndexOf('/') + 1;
    final name = path.substring(slash);
    if (name.startsWith('scaled_')) {
      await _deleteQuietly('${path.substring(0, slash)}${name.substring(7)}');
    }
  }
}
