import 'dart:convert';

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
      nonNegativeInt(json['duration']),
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

/// 不是有限的非负数时返回 0。
int nonNegativeInt(Object? value) =>
    value is num && value.isFinite && value > 0 ? value.toInt() : 0;

/// 附件的下载地址；不是本服务主机上 `/uploads/messages/` 下的文件时返回 null。
Uri? trustedAttachmentUri(String url) =>
    attachmentUriOn(AppConfig.baseUrl, AppConfig.resolveFileUrl(url));

/// [resolved] 是完整地址。返回值的协议、主机、端口一律取自 [baseUrl]。
Uri? attachmentUriOn(String baseUrl, String resolved) {
  final base = Uri.parse(baseUrl);
  final uri = Uri.tryParse(resolved);
  if (uri == null || uri.host != base.host || uri.userInfo.isNotEmpty) {
    return null;
  }
  if (!uri.path.startsWith('/uploads/messages/')) return null;
  final List<String> segments;
  try {
    segments = uri.pathSegments;
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
  // 编码过的分隔符和上级目录，服务器解码后可能跳出目录
  if (segments.any((s) => s == '..' || s.contains(RegExp(r'[/\\%]')))) {
    return null;
  }
  return base.replace(path: uri.path);
}
