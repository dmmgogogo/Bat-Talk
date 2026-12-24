// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 公钥记录跨设备同步的编解码和合并（docs/multi-device-implementation.md 5.2、5.3）。
///
/// 只有纯函数，不联网、不读写本机存储。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'canonical_encoder.dart';
import 'e2ee_exceptions.dart';
import 'e2ee_primitives.dart';
import 'identity_key_record.dart';

const String _label = 'BT-IKR-v1';
const int _blobVersion = 1;

typedef SyncedIdentityRecords = Map<int, SyncedIdentityRecord>;

/// 同步的全部内容。`ownedGroups` 是自己创建的群，见
/// SignalProtocolService.isOwnGroup：同步给其他设备后，服务器隐瞒「你是群主」也没用。
typedef SyncedIdentityData = ({
  SyncedIdentityRecords contacts,
  Set<int> ownedGroups
});

// ============= JSON =============

/// `{"<uid>": {"current","history","verified","gen"}}`，uid 升序。
/// 同步的明文和扫码授权的载荷（6.3 的 `identity_records`）共用。
Map<String, Object?> identityRecordsToJson(SyncedIdentityRecords records) => {
      for (final uid in records.keys.toList()..sort())
        '$uid': {
          'current': records[uid]!.current.base64,
          'history': [for (final key in records[uid]!.history) key.base64],
          'verified': records[uid]!.verified,
          'gen': records[uid]!.gen,
        },
    };

/// 任何一条不合法都抛 [E2eeMalformedException]，不跳过。
SyncedIdentityRecords identityRecordsFromJson(Object? json) {
  if (json is! Map<String, dynamic>) {
    throw const E2eeMalformedException('公钥记录不是 JSON 对象');
  }
  final records = <int, SyncedIdentityRecord>{};
  for (final MapEntry(key: text, :value) in json.entries) {
    final uid = int.tryParse(text);
    if (uid == null || uid <= 0 || '$uid' != text) {
      throw const E2eeMalformedException('公钥记录的用户 ID 不合法');
    }
    final entry = StrictJson.parse(jsonEncode(value), '公钥记录');
    records[uid] = SyncedIdentityRecord(
      current: IdentityPublicKey.fromBase64(entry.string('current')),
      history: entry
          .stringList('history')
          .map(IdentityPublicKey.fromBase64)
          .toList(),
      verified: entry.boolean('verified'),
      gen: entry.uint32('gen'),
    );
  }
  return records;
}

/// `owned_groups`：升序的群 id。
List<int> ownedGroupsToJson(Set<int> groups) => groups.toList()..sort();

/// 缺失按空处理，其余不合法的抛 [E2eeMalformedException]。
Set<int> ownedGroupsFromJson(Object? json) {
  if (json == null) return {};
  if (json is! List || json.any((id) => id is! int || id <= 0)) {
    throw const E2eeMalformedException('owned_groups 不合法');
  }
  return json.cast<int>().toSet();
}

// ============= 加解密 =============

Uint8List _info(int userId) => (CanonicalEncoder()
      ..string(_label)
      ..uint64(userId))
    .toBytes();

/// 版本号在认证范围内：服务器不能把旧密文标成新版本。
Uint8List _aad(int userId, int version, String identityFingerprint) =>
    (CanonicalEncoder()
          ..string(_label)
          ..uint64(userId)
          ..uint64(version)
          ..string(identityFingerprint))
        .toBytes();

/// 返回上传用的 `blob`（Base64）。[privateKey] 是 32 字节身份私钥。
Future<String> encryptIdentityRecords({
  required SyncedIdentityData data,
  required Uint8List privateKey,
  required int userId,
  required int version,
  required String identityFingerprint,
  FixedIv? fixedIv,
}) async {
  final sealed = await seal(
    inputKey: privateKey,
    info: _info(userId),
    aad: _aad(userId, version, identityFingerprint),
    plaintext: utf8.encode(jsonEncode({
      'contacts': identityRecordsToJson(data.contacts),
      'owned_groups': ownedGroupsToJson(data.ownedGroups),
    })),
    fixedIv: fixedIv,
  );
  return encodeEnvelope({
    'v': _blobVersion,
    'iv': base64Encode(sealed.iv),
    'ct': base64Encode(sealed.ciphertext),
  });
}

/// 解不开、格式不对都抛 [E2eeException]。
Future<SyncedIdentityData> decryptIdentityRecords({
  required String blob,
  required Uint8List privateKey,
  required int userId,
  required int version,
  required String identityFingerprint,
}) async {
  final json = decodeEnvelope(blob, version: _blobVersion);
  final clear = await open(
    inputKey: privateKey,
    info: _info(userId),
    aad: _aad(userId, version, identityFingerprint),
    iv: json.iv(),
    ciphertext: json.ciphertext('ct'),
  );
  final Object? plain;
  try {
    plain = jsonDecode(strictUtf8Decode(clear, '公钥记录'));
  } on FormatException {
    throw const E2eeMalformedException('公钥记录不是合法的 JSON');
  }
  if (plain is! Map) throw const E2eeMalformedException('公钥记录不是 JSON 对象');
  return (
    contacts: identityRecordsFromJson(plain['contacts']),
    ownedGroups: ownedGroupsFromJson(plain['owned_groups']),
  );
}

/// `ikr_hash`：对 Base64 解码后的 `blob` 算 SHA-256，小写十六进制。
String identityBlobHash(String blob) =>
    hexLower(crypto.sha256.convert(strictBase64Decode(blob, 'blob')).bytes);

// ============= 合并 =============

/// 合并同一个联系人的两份记录，交换参数结果不变。冲突返回 null。
///
/// 先看继承关系，再看 gen：没有继承关系时 gen 大不代表另一边确认过这把钥。
SyncedIdentityRecord? mergeSyncedRecords(
    SyncedIdentityRecord a, SyncedIdentityRecord b) {
  if (a.current == b.current) {
    return SyncedIdentityRecord(
      current: a.current,
      history: _mergeHistory(a, b, a.current),
      verified: a.verified || b.verified,
      gen: a.gen > b.gen ? a.gen : b.gen,
    );
  }
  final aReplaced = b.history.contains(a.current);
  final bReplaced = a.history.contains(b.current);
  final SyncedIdentityRecord winner;
  if (aReplaced != bReplaced) {
    winner = aReplaced ? b : a;
  } else if (aReplaced && a.gen != b.gen) {
    winner = a.gen > b.gen ? a : b;
  } else {
    return null;
  }
  return SyncedIdentityRecord(
    current: winner.current,
    history: _mergeHistory(a, b, winner.current),
    verified: winner.verified,
    gen: winner.gen,
  );
}

/// 并集，不含 [current]。以较长的一份为底，另一份多出来的接在后面。
List<IdentityPublicKey> _mergeHistory(SyncedIdentityRecord a,
    SyncedIdentityRecord b, IdentityPublicKey current) {
  String order(SyncedIdentityRecord r) => [
        r.history.length.toString().padLeft(10, '0'),
        for (final key in r.history) key.base64,
      ].join('|');
  final (first, second) = order(a).compareTo(order(b)) >= 0 ? (a, b) : (b, a);
  return {...first.history, ...second.history}
      .where((key) => key != current)
      .toList();
}

/// 把远端的一条并进本机记录。[remote] 为 null 表示远端没有这个联系人。
///
/// `record` 是合并后的本机记录；`upload` 是远端应有的内容，null 表示不上传这一条。
/// 冲突时本机当前钥不变，`upload` 原样保留远端那一条，否则两台设备会轮流覆盖对方。
({IdentityKeyRecord? record, SyncedIdentityRecord? upload}) mergeIntoLocal(
    IdentityKeyRecord? local, SyncedIdentityRecord? remote) {
  if (remote == null) {
    final conflicted = local?.syncConflict != null;
    return (record: local, upload: conflicted ? null : local?.synced);
  }
  // 升级比对不一致、或记录损坏后重建，正等用户确认的这把钥：另一台设备只是第一次见到
  // 它，用户没有确认过，不能算替这台确认了
  if (local != null &&
      local.current == null &&
      local.pending == remote.current &&
      remote.gen == 0 &&
      !remote.verified) {
    return (record: local, upload: remote);
  }
  final mine = local?.synced;
  final merged = mine == null ? remote : mergeSyncedRecords(mine, remote);
  if (merged == null) {
    return (record: local!.withSyncConflict(remote.current), upload: remote);
  }
  return (record: IdentityKeyRecord.merged(local, merged), upload: merged);
}
