// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 换机迁移界面层用到的辅助：PIN 生成、后台 Isolate 编解码、二维码构造、
/// PIN 错误次数限制、异常到三语文案键的映射。不含界面代码，便于单测。
library;

import 'dart:isolate';
import 'dart:math';

import 'package:qr_flutter/qr_flutter.dart';

import 'key_migration_service.dart';
import 'migration_codec.dart';
import '../key_service.dart';
import '../signal_protocol_service.dart';
import 'identity_key_gate.dart';

/// 迁移码在旧手机上显示的有效时长（之后清掉码和 PIN，需重新生成）。
const Duration kMigrationCodeTtl = Duration(seconds: 60);

/// 新手机上同一个迁移码最多试几次 PIN（之后作废，需旧手机重新出码）。
const int kMaxPinAttempts = 5;

/// 生成 [kMigrationPinLength] 位随机数字 PIN（Random.secure）。
String generateMigrationPin([Random? random]) {
  final r = random ?? Random.secure();
  final out = StringBuffer();
  for (var i = 0; i < kMigrationPinLength; i++) {
    out.writeCharCode(0x30 + r.nextInt(10));
  }
  return out.toString();
}

/// 把解出来的载荷里的私钥和全部群密钥字节清零（导入完成或失败后调用）。
void wipeMigrationPayload(MigrationPayload payload) {
  payload.identityPrivateKey.fillRange(0, payload.identityPrivateKey.length, 0);
  for (final g in payload.groups) {
    for (final v in g.versions) {
      v.key.fillRange(0, v.key.length, 0);
    }
  }
}

/// 在后台 Isolate 里出码（Argon2id 很耗时，不能卡住界面）。
Future<String> encodeMigrationInBackground(
        MigrationPayload payload, String pin) =>
    Isolate.run(() => encodeMigration(payload, pin));

/// 在后台 Isolate 里解码，异常原样抛出（类型保留）。
Future<MigrationPayload> decodeMigrationInBackground(String code, String pin) =>
    Isolate.run(() => decodeMigration(code, pin));

/// 用字母数字模式构造二维码，版本取能装下的最小值，纠错级别 L。
///
/// qr_flutter 默认按字节模式编码，版本 40 只能装 2953 字节；迁移码是 Base45
/// （全部落在 QR 字母数字字符集内），用字母数字模式能装 4296 个字符，
/// 与 [fitsInSingleQr] 的口径一致。装不下抛 [InputTooLongException]。
QrCode buildMigrationQrCode(String code) {
  for (var type = 1; type <= 40; type++) {
    final qr = QrCode(type, QrErrorCorrectLevel.L)..addAlphaNumeric(code);
    try {
      QrImage(qr);
      return qr;
    } on InputTooLongException {
      if (type == 40) rethrow;
    }
  }
  throw StateError('unreachable');
}

/// 新机输 PIN 的错误次数限制。
class PinAttemptLimiter {
  PinAttemptLimiter({this.maxAttempts = kMaxPinAttempts});

  final int maxAttempts;
  int _failures = 0;

  int get failures => _failures;
  int get remaining => maxAttempts - _failures;
  bool get exhausted => _failures >= maxAttempts;

  /// 记一次 PIN 错误，返回是否已用完次数。
  bool recordFailure() {
    _failures++;
    return exhausted;
  }

  void reset() => _failures = 0;
}

/// 把迁移流程里可能出现的异常映射到 app_text 的文案键。
///
/// 异常的 toString 不是给用户看的（混淆包里类型名会变），界面只显示这里的文案。
String migrationErrorTextKey(Object error) {
  if (error is MigrationWrongPinOrCorrupt) return 'migration_err_wrong_pin';
  if (error is MigrationInvalidPinFormat) return 'migration_err_pin_format';
  if (error is MigrationUnsupportedVersion) {
    return 'migration_err_unsupported_version';
  }
  if (error is MigrationFormatException ||
      error is MigrationParamsOutOfRange) {
    return 'migration_err_not_a_code';
  }
  if (error is MigrationKeyDerivationFailed) return 'migration_err_generic';
  if (error is ImportRejectedException) {
    switch (error.reason) {
      case ImportRejectionReason.envMismatch:
        return 'migration_err_env_mismatch';
      case ImportRejectionReason.accountMismatch:
        return 'migration_err_account_mismatch';
      case ImportRejectionReason.serverFingerprintMismatch:
        return 'migration_err_server_fp_mismatch';
      case ImportRejectionReason.localKeyDiffers:
        return 'migration_err_local_key_differs';
      case ImportRejectionReason.serverUnreachable:
        return 'migration_err_server_unreachable';
    }
  }
  if (error is NoIdentityKeyException) return 'migration_err_no_local_key';
  return 'migration_err_generic';
}

/// 把重置身份流程里可能出现的异常映射到 app_text 的文案键。
String resetIdentityErrorTextKey(Object error) {
  if (error is IdentityServerUnreachableException) {
    return 'reset_identity_err_unreachable';
  }
  if (error is IdentityKeyUploadException) {
    switch (error.code) {
      case null:
        return 'reset_identity_err_network';
      case IdentityKeyUploadException.codePasswordIncorrect:
        return 'reset_identity_err_password';
      case IdentityKeyUploadException.codePasswordRequired:
        return 'login_password_required';
      case IdentityKeyUploadException.codePasswordNotSet:
        return 'reset_identity_need_password';
      case IdentityKeyUploadException.codeTooFrequent:
        return 'reset_identity_err_too_frequent';
    }
  }
  return 'reset_identity_err_generic';
}
