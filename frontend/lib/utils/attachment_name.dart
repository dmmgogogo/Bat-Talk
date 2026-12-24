// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../config/app_config.dart';
import 'truncate_preview.dart';

/// 附件文件名、类型和保存路径。
///
/// payload 里的 name 和 url 都由对方填写，用来拼本机路径之前必须先经过这里。

/// 落盘文件名的 UTF-8 长度上限（iOS、Android 文件系统的单个文件名上限是 255 字节）
const int _maxFileNameBytes = 200;

/// 后缀超过这个长度就不当后缀处理
const int _maxExtensionBytes = 16;

/// 语音消息允许的后缀
const Set<String> _voiceExtensions = {
  '.m4a', '.aac', '.wav', '.mp3', '.ogg', '.opus', '.webm', //
};

/// 图片后缀，大小上限单独计算
const Set<String> _imageExtensions = {'.jpg', '.jpeg', '.png', '.gif', '.webp'};

/// 允许发送和打开的后缀，与改用 .bin 上传之前后端接受的名单一致
const Set<String> _fileExtensions = {
  ..._imageExtensions,
  '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', //
  '.txt', '.csv', '.json', '.xml', '.html', '.zip', '.rar', '.7z', //
  '.mp3', '.mp4', '.mov', '.avi', //
  '.m4a', '.aac', '.webm', '.ogg', '.wav', '.opus', //
};

/// AES-GCM 密文比明文多出的认证标签长度
const int _gcmTagBytes = 16;

/// 控制字符（C0、DEL、C1）、行段分隔符，以及能让后缀倒着显示的双向文字控制符
final RegExp _invisibleChars = RegExp(
    r'[\u0000-\u001f\u007f-\u009f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]');

/// 发送前的检查：可以发送返回 null，否则返回错误文案的 key。
///
/// 上传用的是随机文件名，服务器看不到真实类型，只能在加密前由客户端检查。
/// 服务器按密文大小计算上限，所以这里把认证标签也算进去。
String? attachmentRejectReason(String name, int size) {
  final ext = _extensionOf(name);
  if (!_fileExtensions.contains(ext)) return 'attachment_type_unsupported';
  final uploadSize = size + _gcmTagBytes;
  if (_imageExtensions.contains(ext)) {
    return uploadSize > AppConfig.maxImageSize
        ? 'attachment_image_too_large'
        : null;
  }
  return uploadSize > AppConfig.maxFileSize
      ? 'attachment_file_too_large'
      : null;
}

/// 上传加密附件用的文件名：32 位随机十六进制加 [extension]，不带任何原文件信息。
///
/// 只有语音传真实后缀：旧版 iOS 按 URL 后缀识别音频格式，.bin 播不了。
String randomUploadFileName({String extension = '.bin'}) {
  final random = Random.secure();
  final hex = List.generate(
      16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  return '$hex$extension';
}

/// 显示的文件名最多这么多个字符，超过时省略中间
const int _maxDisplayName = 28;

/// 界面上显示的文件名：去掉控制字符和双向文字控制符，连续空白压成一个，
/// 过长时省略中间，防止伪装后缀或把真实后缀挤到看不见的地方。
String displayFileName(String? raw, {required String fallback}) {
  final name = removeLoneSurrogates(raw ?? '')
      .replaceAll(_invisibleChars, '')
      .replaceAll(RegExp(r'[\s\u200b\u2800\ufeff]+'), ' ')
      .trim();
  if (name.isEmpty) return fallback;
  final chars = name.runes.toList();
  if (chars.length <= _maxDisplayName) return name;
  const tail = 12;
  return '${String.fromCharCodes(chars.take(_maxDisplayName - tail - 1))}…'
      '${String.fromCharCodes(chars.skip(chars.length - tail))}';
}

/// 只能分享、不能直接打开的文件：网页会执行里面的脚本。[path] 是落盘后的路径。
bool isShareOnlyFile(String path) =>
    const {'.html', '.xml'}.contains(_extensionOf(path));

/// 清洗对方给的文件名，结果可以直接当作单个文件名使用。
///
/// 去掉路径分隔符、控制字符和开头的点（`..` 因此变成空名），
/// 超长时截短主名并保留后缀，空名返回 [fallback]。
String sanitizeFileName(String? raw, {String fallback = 'file'}) {
  final name = (raw ?? '')
      .replaceAll(_invisibleChars, '')
      .replaceAll(RegExp(r'[/\\]'), '')
      .replaceFirst(RegExp(r'^[\s.]+'), '')
      .trimRight();
  if (name.isEmpty) return fallback;
  if (utf8.encode(name).length <= _maxFileNameBytes) return name;

  final dot = name.lastIndexOf('.');
  var ext = dot > 0 ? name.substring(dot) : '';
  if (utf8.encode(ext).length > _maxExtensionBytes) ext = '';
  final stem = name.substring(0, name.length - ext.length);
  return _truncateUtf8(stem, _maxFileNameBytes - utf8.encode(ext).length) + ext;
}

/// 文件消息的保存路径：清洗 [rawName]，后缀不在白名单里就补 .bin，
/// 避免对方用 .apk 之类的后缀让系统直接按安装包打开。
String attachmentSavePath(String dirPath, String? rawName) {
  final name = sanitizeFileName(rawName);
  final allowed = _fileExtensions.contains(_extensionOf(name));
  return resolveInDirectory(dirPath, allowed ? name : '$name.bin');
}

/// 准备附件的保存位置：[tempDir]/attachments/<URL 哈希>/<清洗后的文件名>。
///
/// 与语音、图片缓存分开存放；不同消息的同名附件互不覆盖，同一附件重复下载只留一份。
Future<String> prepareAttachmentPath(Directory tempDir,
    {required String url, required String? rawName}) async {
  final id = sha256.convert(utf8.encode(url)).toString().substring(0, 32);
  final dir = Directory('${tempDir.path}/attachments/$id');
  final path = attachmentSavePath(dir.path, rawName);
  await dir.create(recursive: true);
  return path;
}

/// 拼出 [dirPath] 下的 [name]，结果不在该目录内时抛 [ArgumentError]
String resolveInDirectory(String dirPath, String name) {
  final path = '$dirPath/$name';
  final base = Uri.directory(dirPath).normalizePath().path;
  final target = Uri.file(path).normalizePath().path;
  if (target == base || !target.startsWith(base)) {
    throw ArgumentError('文件路径超出目标目录');
  }
  return path;
}

/// 语音解密后落盘用的后缀（iOS 靠后缀识别音频格式）。
///
/// 先看 payload 的 [name]，再看 [url]（旧消息的 URL 带原后缀），
/// 都不在白名单里时用 .m4a，即移动端的录音格式。
String voiceFileExtension({String? name, required String url}) {
  for (final source in [name ?? '', Uri.tryParse(url)?.path ?? '']) {
    final ext = _extensionOf(source);
    if (_voiceExtensions.contains(ext)) return ext;
  }
  return '.m4a';
}

String _extensionOf(String name) {
  final dot = name.lastIndexOf('.');
  return dot < 0 ? '' : name.substring(dot).toLowerCase();
}

/// 按完整字符截断，不会把多字节字符切成两半
String _truncateUtf8(String text, int maxBytes) {
  final buffer = StringBuffer();
  var used = 0;
  for (final rune in text.runes) {
    final char = String.fromCharCode(rune);
    used += utf8.encode(char).length;
    if (used > maxBytes) break;
    buffer.write(char);
  }
  return buffer.toString();
}
