import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../utils/attachment_name.dart';
import '../utils/attachment_payload.dart';
import 'file_crypto_service.dart';
import 'local_content_cleaner.dart';

/// 附件地址不在本服务的附件目录下，没有下载。
class UntrustedAttachmentException implements Exception {
  const UntrustedAttachmentException();

  @override
  String toString() => 'Attachment address is not trusted';
}

/// 消息附件的下载和打开。所有附件下载都经过 [download]。
class AttachmentService {
  const AttachmentService();

  @visibleForTesting
  static Future<Uint8List> Function(Uri uri) fetch = fetchWithoutRedirect;

  @visibleForTesting
  static Future<bool> Function(String path) openFile = (path) async =>
      (await OpenFilex.open(path)).type == ResultType.done;

  @visibleForTesting
  static Future<void> Function(String path) shareFile =
      (path) => Share.shareXFiles([XFile(path)]);

  /// 下载并解密附件。[url] 由发送者填写，不可信时抛 [UntrustedAttachmentException]。
  /// 没有密钥的附件原样返回，只能在用户点击后调用。
  Future<Uint8List> download(String url,
      {String? fileKey, String? fileIv}) async {
    final uri = trustedAttachmentUri(url);
    if (uri == null) throw const UntrustedAttachmentException();
    final bytes = await fetch(uri);
    if (fileKey == null || fileIv == null) return bytes;
    return FileCryptoService().decryptBytes(bytes, fileKey, fileIv);
  }

  /// 不跟随任何重定向：附件由本服务直接返回，跳转只会把请求带到别的主机。
  /// Web 端由浏览器处理跳转，这里管不到。
  @visibleForTesting
  static Future<Uint8List> fetchWithoutRedirect(Uri uri) async {
    final response = await Dio().getUri<List<int>>(
      uri,
      options: Options(
        responseType: ResponseType.bytes,
        followRedirects: false,
        validateStatus: (status) => status == 200,
      ),
    );
    return Uint8List.fromList(response.data!);
  }

  /// 下载并用系统应用打开，打不开时走分享面板。返回 false 表示两样都没成功。
  Future<bool> openAttachment(AttachmentPayload payload) async {
    final epoch = LocalContentCleaner.epoch;
    final bytes = await download(payload.url,
        fileKey: payload.fileKey, fileIv: payload.fileIv);
    if (kIsWeb) {
      return launchUrl(
        Uri.parse(
            'data:application/octet-stream;base64,${base64Encode(bytes)}'),
        mode: LaunchMode.externalApplication,
      );
    }
    final path = await prepareAttachmentPath(await getTemporaryDirectory(),
        url: payload.url, rawName: payload.name);
    if (epoch != LocalContentCleaner.epoch) return false; // 途中已退出登录
    await File(path).writeAsBytes(bytes);
    return present(path);
  }

  @visibleForTesting
  Future<bool> present(String path) async {
    if (!isShareOnlyFile(path) && await openFile(path)) return true;
    try {
      await shareFile(path);
      return true;
    } catch (_) {
      return false;
    }
  }
}
