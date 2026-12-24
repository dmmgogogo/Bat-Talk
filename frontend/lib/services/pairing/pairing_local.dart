// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../device_identity.dart';
import '../identity_record_sync_service.dart';
import '../key_migration/identity_key_gate.dart';
import '../key_migration/key_migration_service.dart';
import '../key_migration/migration_codec.dart';
import '../signal_protocol_service.dart';
import 'pairing_codec.dart';

/// 扫码授权用到的本机状态和存储。
class PairingLocal {
  const PairingLocal();

  /// 当前账号。没有登录、或加密服务和登录态不是同一个账号时为 null。
  int? get userId {
    final id = SignalProtocolService().currentUserId;
    if (id == null || AuthSession.token.isEmpty) return null;
    final session = Hive.box(AppConfig.userBox).get('user_id');
    return num.tryParse('$session')?.toInt() == id ? id : null;
  }

  /// 本机能不能授权别的设备：正式会话，且本机的钥就是服务器当前的钥。
  bool get canAuthorize =>
      userId != null &&
      AuthSession.isAuthorized &&
      IdentityKeyGate().localResult() == KeyGateResult.ready &&
      !SignalProtocolService().identityKeyUploadPending;

  /// 服务器当前的身份指纹，没有时为 null，查不到抛异常。
  Future<String?> serverFingerprint() =>
      KeyMigrationService.fetchOwnServerFingerprint();

  /// 旧设备：身份钥、全部群密钥和公钥记录。返回的是副本，用完要 wipe。
  Future<PairingPayload> exportPayload() async {
    final signal = SignalProtocolService();
    final uid = userId;
    if (uid == null || !canAuthorize) {
      throw StateError('本机当前不能授权新设备');
    }
    final fingerprint = signal.localIdentityFingerprint();
    final records = await IdentityRecordSyncService().exportRecords();
    final pair = await signal.loadKeyPair();
    final privateKey = Uint8List.fromList(await pair.extractPrivateKeyBytes());
    final payload = PairingPayload(
      userId: uid,
      privateKey: privateKey,
      publicKey: await x25519PublicKey(privateKey),
      // 前缀随账号变，从这里到下面的核对之间不能有等待
      groups: signal.currentUserId == uid
          ? KeyMigrationService().exportAllGroupKeys()
          : const [],
      records: records.toJson(),
    );
    if (userId != uid ||
        !canAuthorize ||
        payload.fingerprint != fingerprint ||
        signal.localIdentityFingerprint() != fingerprint) {
      payload.wipe();
      throw const IdentityAccountChangedException();
    }
    return payload;
  }

  /// 新设备：写入身份钥、群密钥和公钥记录。写入前再查一次服务器指纹。
  /// 任何一步失败，身份钥和群密钥都还原。
  Future<void> importPayload(
    PairingPayload payload, {
    required int userId,
    required Future<String?> Function() fetchServerFingerprint,
  }) async {
    final records = IdentityRecordsExport.fromJson(payload.records);
    await KeyMigrationService().importPayload(
      migrationPayloadOf(payload),
      currentUserId: userId,
      fetchServerFingerprint: fetchServerFingerprint,
      alsoWrite: () =>
          IdentityRecordSyncService().importRecords(records, userId: userId),
    );
  }
}

/// 换成导入服务的格式，共用同一份密钥字节。
MigrationPayload migrationPayloadOf(PairingPayload payload) => MigrationPayload(
      env: AppConfig.currentEnvironment,
      userId: payload.userId,
      identityPrivateKey: payload.privateKey,
      groups: payload.groups,
    );
