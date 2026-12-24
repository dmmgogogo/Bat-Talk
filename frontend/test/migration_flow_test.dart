// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 换机迁移 S5：界面层辅助（PIN、二维码、错误次数、后台 Isolate 解码、异常→文案）。
import 'dart:math';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/key_migration/identity_key_gate.dart';
import 'package:bat_talk/services/key_migration/key_migration_service.dart';
import 'package:bat_talk/services/key_migration/migration_codec.dart';
import 'package:bat_talk/services/key_migration/migration_flow.dart';
import 'package:bat_talk/services/key_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';

const _fast = Argon2Params(memoryKiB: 1024, iterations: 1, parallelism: 1);

MigrationPayload _payload() => MigrationPayload(
      env: AppConfig.currentEnvironment,
      userId: 42,
      identityPrivateKey: Uint8List.fromList(List.generate(32, (i) => i + 1)),
      groups: [
        MigrationGroup(groupId: 7, versions: [
          MigrationGroupKeyVersion(
              version: 1, key: Uint8List.fromList(List.filled(32, 9))),
        ]),
      ],
    );

void main() {
  group('PIN', () {
    test('6 位 ASCII 数字，能通过解码端的规范化', () {
      final r = Random(1);
      for (var i = 0; i < 2000; i++) {
        final pin = generateMigrationPin(r);
        expect(pin, matches(RegExp(r'^[0-9]{6}$')));
        expect(normalizeMigrationPin(pin), pin);
      }
    });

    test('每一位 0–9 都会出现（不是固定或偏向某些数字）', () {
      final r = Random(2);
      final seen = List.generate(kMigrationPinLength, (_) => <int>{});
      for (var i = 0; i < 500; i++) {
        final pin = generateMigrationPin(r);
        for (var j = 0; j < pin.length; j++) {
          seen[j].add(pin.codeUnitAt(j) - 0x30);
        }
      }
      for (final s in seen) {
        expect(s.length, 10);
      }
    });
  });

  group('二维码', () {
    test('用字母数字模式：4296 个 Base45 字符能装进一张码（字节模式装不下）', () {
      final code = List.filled(kMaxQrAlphanumericChars, 'A').join();
      final qr = buildMigrationQrCode(code);
      expect(qr.typeNumber, 40);
      // 对照：qr_flutter 默认的字节模式装不下同样长度
      expect(
          () => QrImage(QrCode.fromData(
              data: code, errorCorrectLevel: QrErrorCorrectLevel.L)),
          throwsA(isA<InputTooLongException>()));
    });

    test('超过 4296 个字符抛 InputTooLongException', () {
      final code = List.filled(kMaxQrAlphanumericChars + 1, 'A').join();
      expect(() => buildMigrationQrCode(code),
          throwsA(isA<InputTooLongException>()));
    });

    test('短码取最小版本', () {
      expect(buildMigrationQrCode('ABC').typeNumber, 1);
    });
  });

  test('PIN 错误次数：第 5 次用完，reset 后重新计数', () {
    final l = PinAttemptLimiter();
    for (var i = 1; i < kMaxPinAttempts; i++) {
      expect(l.recordFailure(), isFalse);
      expect(l.remaining, kMaxPinAttempts - i);
    }
    expect(l.recordFailure(), isTrue);
    expect(l.exhausted, isTrue);
    l.reset();
    expect(l.exhausted, isFalse);
    expect(l.remaining, kMaxPinAttempts);
  });

  test('wipeMigrationPayload 把私钥和群密钥清零', () {
    final p = _payload();
    wipeMigrationPayload(p);
    expect(p.identityPrivateKey.every((b) => b == 0), isTrue);
    expect(p.groups.single.versions.single.key.every((b) => b == 0), isTrue);
  });

  group('后台 Isolate 解码', () {
    test('能解回原载荷', () async {
      final code = await encodeMigrationWithNonce(_payload(), '123456',
          params: _fast,
          salt: List.filled(kMigrationSaltLength, 1),
          nonce: List.filled(kMigrationNonceLength, 2));
      final p = await decodeMigrationInBackground(code, '123456');
      expect(p.userId, 42);
      expect(p.identityPrivateKey, _payload().identityPrivateKey);
      expect(p.groups.single.groupId, 7);
    });

    test('PIN 错时异常类型穿过 Isolate 保留（界面靠类型计错误次数）', () async {
      final code = await encodeMigrationWithNonce(_payload(), '123456',
          params: _fast,
          salt: List.filled(kMigrationSaltLength, 1),
          nonce: List.filled(kMigrationNonceLength, 2));
      await expectLater(decodeMigrationInBackground(code, '654321'),
          throwsA(isA<MigrationWrongPinOrCorrupt>()));
    });
  });

  group('异常 → 文案', () {
    final cases = <Object, String>{
      const MigrationWrongPinOrCorrupt(): 'migration_err_wrong_pin',
      const MigrationInvalidPinFormat(): 'migration_err_pin_format',
      const MigrationUnsupportedVersion(9): 'migration_err_unsupported_version',
      const MigrationFormatException('x'): 'migration_err_not_a_code',
      const MigrationParamsOutOfRange('x'): 'migration_err_not_a_code',
      const MigrationKeyDerivationFailed('x'): 'migration_err_generic',
      const ImportRejectedException(ImportRejectionReason.envMismatch):
          'migration_err_env_mismatch',
      const ImportRejectedException(ImportRejectionReason.accountMismatch):
          'migration_err_account_mismatch',
      const ImportRejectedException(
              ImportRejectionReason.serverFingerprintMismatch):
          'migration_err_server_fp_mismatch',
      const ImportRejectedException(ImportRejectionReason.localKeyDiffers):
          'migration_err_local_key_differs',
      const ImportRejectedException(ImportRejectionReason.serverUnreachable):
          'migration_err_server_unreachable',
      const NoIdentityKeyException(): 'migration_err_no_local_key',
      StateError('x'): 'migration_err_generic',
    };

    final resetCases = <Object, String>{
      const IdentityServerUnreachableException():
          'reset_identity_err_unreachable',
      const IdentityKeyUploadException(null, ''): 'reset_identity_err_network',
      const IdentityKeyUploadException(2702, ''): 'reset_identity_err_password',
      const IdentityKeyUploadException(2704, ''): 'login_password_required',
      const IdentityKeyUploadException(2701, ''): 'reset_identity_need_password',
      const IdentityKeyUploadException(2105, ''):
          'reset_identity_err_too_frequent',
      const IdentityKeyUploadException(500, ''): 'reset_identity_err_generic',
      StateError('x'): 'reset_identity_err_generic',
    };

    test('重置身份的异常映射到对应文案键', () {
      resetCases.forEach((e, key) =>
          expect(resetIdentityErrorTextKey(e), key, reason: '$e'));
    });

    test('每种异常映射到对应文案键', () {
      cases.forEach((e, key) => expect(migrationErrorTextKey(e), key,
          reason: '${e.runtimeType}'));
    });

    test('界面用到的迁移文案在三种语言里都有', () {
      final keys = {
        ...cases.values,
        'migration_err_too_many_attempts',
        'migration_err_camera',
        'group_key_wrong_identity',
        ...resetCases.values,
        'migration_prompt_reset',
        'identity_read_only',
        'identity_mismatch_heading',
        'identity_mismatch_body',
        'identity_mismatch_continue',
        'identity_mismatch_view_history',
        'identity_mismatch_continue_title',
        'identity_mismatch_continue_body',
        'identity_mismatch_failed',
        'identity_mismatch_banner',
        'group_key_untrusted',
        'group_key_trust_title',
        'group_key_trust_body',
        'group_key_trust',
        'group_key_trust_later',
        'group_key_trust_stale',
        'group_key_needs_trust',
        'reset_identity_title',
        'reset_identity_resume',
        'reset_identity_body',
        'reset_identity_submit',
      };
      // t() 缺词时回退英文，所以中日文要和英文不同才算有
      const en = AppText(AppLanguage.en);
      for (final k in keys) {
        expect(en.t(k), isNot(k), reason: 'en 缺 $k');
        for (final lang in [AppLanguage.zh, AppLanguage.ja]) {
          expect(AppText(lang).t(k), isNot(en.t(k)), reason: '$lang 缺 $k');
        }
      }
    });
  });
}
