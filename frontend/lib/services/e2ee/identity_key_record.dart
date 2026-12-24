// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 联系人公钥记录的状态机（docs/e2ee-hardening-implementation.md 1.3「公钥记录」）。
///
/// 只有不可变数据和纯函数，存取由调用方负责。状态转移返回新记录，不抛
/// [IdentityKeyChangedException]：调用方要**先保存新记录**（里面有 pending），
/// 再用 [IdentityKeyRecord.requireUsableKey] 取钥，由它抛出。
///
/// 界面显示状态时**先看 pending，再看 verified**：有未确认的变更时，verified 说的
/// 仍是旧的当前钥，可能为 true，这时必须显示「公钥已变更」，不能显示「已验证」。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'e2ee_exceptions.dart';
import 'e2ee_primitives.dart';

const int _recordVersion = 1;

/// 32 字节 X25519 公钥，不可变，按内容比较。
class IdentityPublicKey {
  /// 标准 Base64。
  final String base64;

  const IdentityPublicKey._(this.base64);

  /// 长度不是 32 字节抛 [E2eeInvalidInputException]。
  factory IdentityPublicKey(Uint8List bytes) {
    requireLength(bytes, kE2eeKeyLength, '公钥');
    return IdentityPublicKey._(base64Encode(bytes));
  }

  /// 解析 Base64 公钥（服务器返回或本机保存的）。不合法抛 [E2eeMalformedException]。
  factory IdentityPublicKey.fromBase64(String text) {
    if (strictBase64Decode(text, '公钥').length != kE2eeKeyLength) {
      throw const E2eeMalformedException('公钥长度不对');
    }
    return IdentityPublicKey._(text);
  }

  Uint8List get bytes => base64Decode(base64);

  String get fingerprint => identityKeyFingerprint(bytes);

  @override
  bool operator ==(Object other) =>
      other is IdentityPublicKey && other.base64 == base64;

  @override
  int get hashCode => base64.hashCode;
}

/// 看到一把公钥之后的结果。
enum IdentityKeyObservation {
  /// 第一次见到，已记为当前钥，未验证。
  firstSeen,

  /// 与当前钥相同。
  unchanged,

  /// 服务器把钥换回了当前钥，待确认的变更已撤销。
  restored,

  /// 与当前钥不同（或升级时与旧缓存不一致），等用户确认。加密和分发必须停止。
  changed,
}

/// 某个联系人的公钥记录。
class IdentityKeyRecord {
  /// 已接受的公钥。只有升级时与旧缓存不一致、还没确认过，才会为 null。
  final IdentityPublicKey? current;

  /// 用户确认换钥之前用过的公钥，从旧到新，不含 [current]。
  final List<IdentityPublicKey> history;

  /// 等待用户确认的新公钥。
  final IdentityPublicKey? pending;

  /// 用户核对过安全码的那把公钥。
  final IdentityPublicKey? _verifiedKey;

  /// 曾经出现过变更，但没有被确认（之后换回了旧钥，或仍在等待）。
  /// 用户确认变更或重新核对安全码后清除。
  final bool changeSeen;

  /// 用户确认换钥的次数，跨设备合并时用。升级前的记录没有这个字段，按 0。
  final int gen;

  /// 本账号另一台设备记录的公钥，与 [current] 冲突、还没处理。只存本机，不同步。
  /// 不为 null 时一定有 [pending]：服务器把钥换回 [current] 也不能解除，要用户确认。
  final IdentityPublicKey? syncConflict;

  IdentityKeyRecord._({
    required this.current,
    List<IdentityPublicKey> history = const [],
    this.pending,
    IdentityPublicKey? verifiedKey,
    this.changeSeen = false,
    this.gen = 0,
    this.syncConflict,
  })  : history = List.unmodifiable(history),
        _verifiedKey = verifiedKey;

  /// 当前钥是否已验证。验证绑定到具体那把公钥，换钥后自动失效。
  /// 有 [pending] 时可能仍为 true，界面要先看 [pending]。
  bool get verified => _verifiedKey != null && _verifiedKey == current;

  /// 可用于加密和分发的公钥。有未确认的变更时抛 [IdentityKeyChangedException]。
  IdentityPublicKey requireUsableKey() {
    final key = current;
    if (key == null || pending != null) {
      throw const IdentityKeyChangedException();
    }
    return key;
  }

  String toJson() => jsonEncode({
        'v': _recordVersion,
        'current': current?.base64,
        'history': [for (final key in history) key.base64],
        'pending': pending?.base64,
        'verified': _verifiedKey?.base64,
        'change_seen': changeSeen,
        'gen': gen,
        if (syncConflict != null) 'sync_conflict': syncConflict!.base64,
      });

  /// 内容不合法或自相矛盾抛 [E2eeMalformedException]。
  /// 调用方不能把读不出来当成「第一次见到」，否则等于静默接受新公钥。
  factory IdentityKeyRecord.fromJson(String text) {
    final json = StrictJson.parse(text, '公钥记录')..requireVersion(_recordVersion);
    IdentityPublicKey? read(String field) {
      final value = json.stringOrNull(field);
      return value == null ? null : IdentityPublicKey.fromBase64(value);
    }

    final current = read('current');
    final pending = read('pending');
    final verifiedKey = read('verified');
    final syncConflict = read('sync_conflict');
    final history =
        json.stringList('history').map(IdentityPublicKey.fromBase64).toList();
    if ((current == null && (pending == null || history.isNotEmpty)) ||
        (current != null && current == pending) ||
        (verifiedKey != null && verifiedKey != current) ||
        (syncConflict != null &&
            (pending == null || current == null || syncConflict == current)) ||
        history.contains(current) ||
        history.toSet().length != history.length) {
      throw const E2eeMalformedException('公钥记录自相矛盾');
    }
    return IdentityKeyRecord._(
      current: current,
      history: history,
      pending: pending,
      verifiedKey: verifiedKey,
      changeSeen: json.boolean('change_seen'),
      gen: json.uint32OrNull('gen') ?? 0,
      syncConflict: syncConflict,
    );
  }

  /// 要同步给其他设备的部分。还没有接受过任何公钥时为 null。
  SyncedIdentityRecord? get synced {
    final key = current;
    return key == null
        ? null
        : SyncedIdentityRecord(
            current: key, history: history, verified: verified, gen: gen);
  }

  /// 采用合并结果 [merged]，解除冲突。[local] 是合并前的本机记录，没有时为 null。
  ///
  /// 从服务器看到、还没确认的变更保留；另一台设备已经确认过的那把除外。
  factory IdentityKeyRecord.merged(
      IdentityKeyRecord? local, SyncedIdentityRecord merged) {
    final key = merged.current;
    final keep = local?.pending != null &&
        local!.pending != key &&
        local.pending != local.syncConflict;
    return IdentityKeyRecord._(
      current: key,
      history: merged.history,
      pending: keep ? local.pending : null,
      verifiedKey: merged.verified ? key : null,
      changeSeen: keep || (local?.current == key && local!.changeSeen),
      gen: merged.gen,
    );
  }

  /// 另一台设备记录了不同的公钥 [other]：当前钥不变，等用户确认。
  IdentityKeyRecord withSyncConflict(IdentityPublicKey other) =>
      IdentityKeyRecord._(
        current: current,
        history: history,
        pending: other,
        verifiedKey: _verifiedKey,
        changeSeen: true,
        gen: gen,
        syncConflict: other,
      );
}

/// 公钥记录里跨设备同步的部分（docs/multi-device-implementation.md 5.2）。
/// 编解码和合并在 identity_record_sync_codec.dart。
class SyncedIdentityRecord {
  final IdentityPublicKey current;
  final List<IdentityPublicKey> history;

  /// [current] 是否已核对安全码。
  final bool verified;
  final int gen;

  /// [history] 含 [current] 或有重复时抛 [E2eeMalformedException]。
  SyncedIdentityRecord({
    required this.current,
    List<IdentityPublicKey> history = const [],
    this.verified = false,
    this.gen = 0,
  }) : history = List.unmodifiable(history) {
    if (history.contains(current) ||
        history.toSet().length != history.length) {
      throw const E2eeMalformedException('同步的公钥记录自相矛盾');
    }
  }

  /// 历史按集合比较：顺序只影响试解的先后，不值得为它上传。
  @override
  bool operator ==(Object other) =>
      other is SyncedIdentityRecord &&
      other.current == current &&
      other.verified == verified &&
      other.gen == gen &&
      other.history.length == history.length &&
      other.history.toSet().containsAll(history);

  @override
  int get hashCode =>
      Object.hash(current, verified, gen, Object.hashAllUnordered(history));
}

/// 处理一把从服务器看到的公钥，返回新记录和结果。
///
/// [record] 为 null 表示还没有记录。[conflictsWithLegacyCache] 只在这时有意义：
/// 用 [seen] 算出的会话密钥与本机旧缓存不一致时传 true，直接进 pending，要用户确认；
/// 一致或没有缓存传 false。
(IdentityKeyRecord, IdentityKeyObservation) observeIdentityKey(
  IdentityKeyRecord? record,
  IdentityPublicKey seen, {
  bool conflictsWithLegacyCache = false,
}) {
  if (record == null) {
    return conflictsWithLegacyCache
        ? (
            IdentityKeyRecord._(current: null, pending: seen, changeSeen: true),
            IdentityKeyObservation.changed,
          )
        : (
            IdentityKeyRecord._(current: seen),
            IdentityKeyObservation.firstSeen,
          );
  }
  final same = seen == record.current;
  if (same && record.pending == null) {
    return (record, IdentityKeyObservation.unchanged);
  }
  // 与另一台设备的冲突不由服务器解除：换回当前钥时仍要用户确认
  final pending = same ? record.syncConflict : seen;
  return (
    IdentityKeyRecord._(
      current: record.current,
      history: record.history,
      pending: pending,
      verifiedKey: record._verifiedKey,
      changeSeen: true,
      gen: record.gen,
      syncConflict: record.syncConflict,
    ),
    pending == null
        ? IdentityKeyObservation.restored
        : IdentityKeyObservation.changed,
  );
}

/// 用户确认变更。[shownKey] 是界面上显示给用户的那把公钥，与 pending 不同就抛
/// [IdentityKeyMismatchException]，记录不变。
///
/// 旧钥进 history，新钥未验证，[IdentityKeyRecord.gen] 加一。与另一台设备的冲突一并
/// 清除，还有冲突的话下次合并时会再标出来。
IdentityKeyRecord confirmIdentityKeyChange(
  IdentityKeyRecord record, {
  required IdentityPublicKey shownKey,
}) {
  if (record.pending == null || record.pending != shownKey) {
    throw const IdentityKeyMismatchException('要确认的公钥已经变化');
  }
  final old = record.current;
  return IdentityKeyRecord._(
    current: shownKey,
    history: [
      // 换回以前用过的钥时，把它从历史里移出来
      for (final key in record.history)
        if (key != shownKey) key,
      if (old != null) old,
    ],
    gen: record.gen + 1,
  );
}

/// 与另一台设备冲突时，用户决定保留本机的当前钥。[shownKey] 是界面上显示的当前钥，
/// [rejectedKey] 是另一台设备的那把，有一把对不上就抛 [IdentityKeyMismatchException]。
///
/// 另一把进 history、gen 加一：合并时按继承关系，两台设备都会采用本机这把。
/// 不改变是否已验证。
IdentityKeyRecord keepCurrentIdentityKey(
  IdentityKeyRecord record, {
  required IdentityPublicKey shownKey,
  required IdentityPublicKey rejectedKey,
}) {
  if (record.current != shownKey ||
      record.syncConflict != rejectedKey ||
      record.pending != rejectedKey) {
    throw const IdentityKeyMismatchException('要保留的公钥已经变化');
  }
  return IdentityKeyRecord._(
    current: record.current,
    history: [
      for (final key in record.history)
        if (key != rejectedKey) key,
      rejectedKey,
    ],
    verifiedKey: record._verifiedKey,
    gen: record.gen + 1,
  );
}

/// 标记已验证。[verifiedKey] 是核对安全码时用的那把公钥，必须等于当前钥，
/// 且没有未确认的变更，否则抛 [IdentityKeyMismatchException]。
/// 同时清除 changeSeen：核对过的就是当前钥，之前的变更提示不再需要。
IdentityKeyRecord markIdentityKeyVerified(
  IdentityKeyRecord record, {
  required IdentityPublicKey verifiedKey,
}) {
  if (record.pending != null || record.current != verifiedKey) {
    throw const IdentityKeyMismatchException('核对的公钥不是当前公钥');
  }
  return IdentityKeyRecord._(
    current: record.current,
    history: record.history,
    verifiedKey: verifiedKey,
    gen: record.gen,
  );
}
