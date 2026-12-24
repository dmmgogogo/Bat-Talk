// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:logger/logger.dart';
import '../utils/debug_log_buffer.dart';

/// compute() isolate 入口 — 不能访问单例/Logger
EncryptedFileResult encryptBytesInIsolate(Uint8List plainBytes) {
  final key = enc.Key.fromSecureRandom(32);
  final iv = enc.IV.fromSecureRandom(16);
  final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.gcm));
  final encrypted = encrypter.encryptBytes(plainBytes, iv: iv);
  return EncryptedFileResult(
    encryptedBytes: encrypted.bytes,
    fileKey: key.base64,
    fileIv: iv.base64,
  );
}

/// 文件级端到端加密服务 (AES-256-GCM)
///
/// 用于在上传前加密文件内容，下载后解密。
/// 每个文件使用独立的随机密钥和 IV，密钥通过 Signal Protocol
/// 消息元数据传递给接收方，服务器永远看不到明文。
class FileCryptoService {
  static final FileCryptoService _instance = FileCryptoService._internal();
  factory FileCryptoService() => _instance;
  FileCryptoService._internal();

  final Logger _logger = createLogger();

  /// 加密文件字节
  ///
  /// 返回 [EncryptedFileResult] 包含加密后的字节、密钥和 IV。
  /// 密钥和 IV 需要放入消息 payload（会被 Signal Protocol 二次加密）。
  EncryptedFileResult encryptBytes(Uint8List plainBytes) {
    // 生成随机 256 位密钥和 128 位 IV
    final key = enc.Key.fromSecureRandom(32); // AES-256
    final iv = enc.IV.fromSecureRandom(16);

    final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.gcm));
    final encrypted = encrypter.encryptBytes(plainBytes, iv: iv);

    _logger.i('文件加密完成: ${plainBytes.length} → ${encrypted.bytes.length} bytes');

    return EncryptedFileResult(
      encryptedBytes: encrypted.bytes,
      fileKey: key.base64,
      fileIv: iv.base64,
    );
  }

  /// 解密文件字节
  ///
  /// [encryptedBytes] 从服务器下载的加密文件
  /// [fileKey] 从消息 payload 中获取的 base64 编码密钥
  /// [fileIv] 从消息 payload 中获取的 base64 编码 IV
  Uint8List decryptBytes(Uint8List encryptedBytes, String fileKey, String fileIv) {
    final key = enc.Key.fromBase64(fileKey);
    final iv = enc.IV.fromBase64(fileIv);

    final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.gcm));
    final decrypted = encrypter.decryptBytes(
      enc.Encrypted(encryptedBytes),
      iv: iv,
    );

    _logger.i('文件解密完成: ${encryptedBytes.length} → ${decrypted.length} bytes');

    return Uint8List.fromList(decrypted);
  }

  /// 判断消息 payload 是否包含文件加密信息
  static bool isEncryptedFile(Map<String, dynamic> payload) {
    return payload.containsKey('file_key') && payload.containsKey('file_iv');
  }
}

/// 文件加密结果
class EncryptedFileResult {
  /// 加密后的文件字节
  final Uint8List encryptedBytes;

  /// AES 密钥（base64），需放入消息 payload
  final String fileKey;

  /// IV（base64），需放入消息 payload
  final String fileIv;

  const EncryptedFileResult({
    required this.encryptedBytes,
    required this.fileKey,
    required this.fileIv,
  });
}
