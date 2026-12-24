// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../utils/debug_log_buffer.dart';

/// 下载并解密后留在本机的图片和语音（见 EncryptedImage、AudioService）。
///
/// 服务器上的密文一直在，消息里带着地址和密钥，删掉之后再看会重新下载。同一个临时目录里
/// 还有正在发送的图片、文件和本机录音，那些没有第二份，不算在内。
class AttachmentCache {
  AttachmentCache._();

  /// 路径里有本机用户名和附件标识，日志只记异常类型和系统错误码。
  static void _log(String what, Object e) {
    final code = e is FileSystemException ? e.osError?.errorCode : null;
    DebugLogBuffer.instance.add(
        '[AttachmentCache] $what: ${e.runtimeType}${code == null ? '' : ' $code'}');
  }

  static Stream<File> _files() async* {
    final temp = await getTemporaryDirectory();
    final images = Directory('${temp.path}/encrypted_images');
    if (await images.exists()) {
      await for (final entity in images.list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.dec')) yield entity;
      }
    }
    await for (final entity in temp.list(followLinks: false)) {
      if (entity is File &&
          entity.path.split('/').last.startsWith('dec_voice_')) {
        yield entity;
      }
    }
  }

  /// 占用的字节数。读不到时返回 null。
  static Future<int?> size() async {
    try {
      var total = 0;
      await for (final file in _files()) {
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file) total += stat.size;
      }
      return total;
    } catch (e) {
      _log('统计失败', e);
      return null;
    }
  }

  /// 目录本身留着，图片缓存记住了它的路径。有删不掉的，删完其余的返回 false。
  static Future<bool> clear() async {
    var done = true;
    try {
      for (final file in await _files().toList()) {
        try {
          await file.delete();
        } on PathNotFoundException {
          // 已经没有了
        } catch (e) {
          done = false;
          _log('删除失败', e);
        }
      }
    } catch (e) {
      _log('清理失败', e);
      return false;
    }
    return done;
  }
}
