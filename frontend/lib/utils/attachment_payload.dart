// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../config/app_config.dart';

/// 图片、文件、语音消息的明文 JSON。全部由发送者填写：类型不对的字段按缺省处理。
class AttachmentPayload {
  final String url;
  final String? name;
  final int size;

  /// 语音时长，秒。
  final int duration;
  final String? fileKey;
  final String? fileIv;

  const AttachmentPayload._(this.url, this.name, this.size, this.duration,
      this.fileKey, this.fileIv);

  /// 不是 JSON 对象，或没有 url 时返回 null。
  static AttachmentPayload? parse(String? plaintext) {
    final json = tryDecodeJsonObject(plaintext);
    final url = _string(json?['url']);
    if (json == null || url == null) return null;
    return AttachmentPayload._(
      url,
      _string(json['name']),
      nonNegativeInt(json['size']),
      nonNegativeInt(json['duration'], max: maxDurationSeconds),
      _string(json['file_key']),
      _string(json['file_iv']),
    );
  }

  bool get isEncrypted => fileKey != null && fileIv != null;

  /// 地址指向本服务的附件目录。否则不能加载：对方可以借此拿到本机 IP。
  bool get isTrusted => trustedAttachmentUri(url) != null;

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}

/// 解析 JSON 对象，不是对象时返回 null。
Map<String, dynamic>? tryDecodeJsonObject(String? text) {
  if (text == null) return null;
  try {
    final json = jsonDecode(text);
    return json is Map<String, dynamic> ? json : null;
  } on FormatException {
    return null;
  }
}

/// 显示的时长上限（秒）：再大就是乱写的，会把气泡撑破。
const int maxDurationSeconds = 99 * 3600;

/// 不是有限的非负数时返回 0，超过 [max] 时返回 [max]。
int nonNegativeInt(Object? value, {int? max}) {
  if (value is! num || !value.isFinite || value <= 0) return 0;
  return max != null && value > max ? max : value.toInt();
}

/// 附件的下载地址；畸形，或不是本服务主机上 `/uploads/messages/` 下的文件时返回 null。
Uri? trustedAttachmentUri(String url) =>
    attachmentUriOn(AppConfig.baseUrl, AppConfig.resolveFileUrl(url));

/// 附件目录下恰好一段文件名，不含编码字符。
final RegExp _attachmentPath = RegExp(r'^/uploads/messages/[A-Za-z0-9._-]+$');

/// [resolved] 是完整地址。返回值的协议、主机、端口一律取自 [baseUrl]。
Uri? attachmentUriOn(String baseUrl, String resolved) {
  final base = Uri.parse(baseUrl);
  final uri = Uri.tryParse(resolved);
  if (uri == null || uri.host != base.host || uri.userInfo.isNotEmpty) {
    return null;
  }
  // Uri 解析时已经消去 `.`、`..`，剩下的路径里不会再有
  if (!_attachmentPath.hasMatch(uri.path)) return null;
  return base.replace(path: uri.path);
}

/// 解密后的附件在本机缓存里的名字（不含后缀）。
String attachmentCacheKey(String url, String? fileKey, String? fileIv) =>
    sha256.convert(utf8.encode('$url|$fileKey|$fileIv')).toString();
