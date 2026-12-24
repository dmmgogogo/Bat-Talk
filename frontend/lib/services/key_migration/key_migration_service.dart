// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

/// 换机密钥迁移：导出与导入（服务层，不含界面）。
///
/// 结论依据 docs/key-migration-implementation.md 第 2 节第 1 条、第 5、6 节：
/// - 导出逐群校验，不合规的群跳过，不让整次出码失败；先带自己是群主的群，再按最近活跃。
/// - 导入只在两条同时成立时写盘：①载荷指纹 = 服务器当前指纹；②本机无钥，或本机指纹 = 载荷指纹。
/// - 导入不上传公钥（载荷指纹本来就等于服务器指纹）。
/// - 写入与 [SignalProtocolService.generateIdentityKey] 共用同一把写入锁。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../key_service.dart';
import '../signal_protocol_service.dart';
import 'migration_codec.dart';

// ============= 导出结果 =============

/// 群没有带上的原因。
enum NotIncludedReason {
  /// 自己是群主：服务器上没有自己的包裹，没带上就永久丢失。
  ownerLost,

  /// 普通成员：新机进群后通常能从服务器拉回，但不保证。
  memberMaybeRecoverable,
}

/// 群被跳过（数据不合规）的原因。
enum SkippedReason {
  /// 本机存储无法解析。
  unreadable,

  /// 没有任何密钥版本。
  noVersions,

  /// 版本数超过 255。
  tooManyVersions,

  /// 版本号不在 0..65535。
  versionOutOfRange,

  /// 密钥不是 32 字节。
  badKeyLength,

  /// 同一版本号对应了不同的密钥。
  conflictingDuplicateVersion,
}

class NotIncludedGroup {
  final int groupId;
  final NotIncludedReason reason;
  const NotIncludedGroup(this.groupId, this.reason);
}

class SkippedGroup {
  final int groupId;
  final SkippedReason reason;
  final bool isOwner;
  const SkippedGroup(this.groupId, this.reason, {required this.isOwner});
}

/// 导出计划：载荷 + 带上 / 没带上 / 跳过的群清单，供界面展示和用户确认。
///
/// 持有私钥和群密钥的副本，用完（交给 encode 之后）由调用方调用 [wipe] 清零。
class MigrationExportPlan {
  final MigrationPayload payload;

  /// 带上的群，按装入顺序。
  final List<int> included;

  /// 因装不下没带上的群，按优先级顺序。
  final List<NotIncludedGroup> notIncluded;

  /// 数据不合规被跳过的群。
  final List<SkippedGroup> skipped;

  const MigrationExportPlan({
    required this.payload,
    required this.included,
    required this.notIncluded,
    required this.skipped,
  });

  /// 有群主的群没带上（含不合规跳过的群主群），界面需要明确提示会丢失。
  bool get losesOwnerGroups =>
      notIncluded.any((g) => g.reason == NotIncludedReason.ownerLost) ||
      skipped.any((g) => g.isOwner);

  /// 把载荷里的私钥和全部群密钥字节清零。
  void wipe() {
    payload.identityPrivateKey.fillRange(
        0, payload.identityPrivateKey.length, 0);
    for (final g in payload.groups) {
      for (final v in g.versions) {
        v.key.fillRange(0, v.key.length, 0);
      }
    }
  }
}

// ============= 导入结果 =============

enum ImportRejectionReason {
  /// 载荷环境（正式服 / 开发服）与本机不符。
  envMismatch,

  /// 载荷账号与当前登录账号不符（含导入期间切换了账号）。
  accountMismatch,

  /// 载荷公钥指纹不是服务器当前指纹（旧机的钥已不是服务器当前钥，或服务器无钥）。
  serverFingerprintMismatch,

  /// 本机已有另一把身份钥（新手机已生成过新钥）。
  localKeyDiffers,

  /// 查不到服务器当前指纹（网络或服务异常）。
  serverUnreachable,
}

/// 导入在写盘前被拒绝，本机什么都没改。
///
/// toString 不是给用户看的，界面按 [reason] 映射到多语言文案。
class ImportRejectedException implements Exception {
  final ImportRejectionReason reason;
  const ImportRejectedException(this.reason);

  @override
  String toString() => 'Key migration import rejected: ${reason.name}';
}

/// 同一群同一版本，本机与载荷的密钥不同；以本机为准。
class GroupKeyConflict {
  final int groupId;
  final int version;
  const GroupKeyConflict(this.groupId, this.version);
}

class ImportResult {
  /// 载荷（= 本机现在）的身份钥指纹。
  final String fingerprint;

  /// 是否写入了身份钥（false 表示本机原本就有同一把钥，只合并了群密钥）。
  final bool identityKeyWritten;

  /// 每个群新加入的版本号。
  final Map<int, List<int>> addedVersions;

  /// 同版本密钥不同的冲突（保留本机）。
  final List<GroupKeyConflict> conflicts;

  /// 本机已有存储无法解析、因此未改动的群。
  final List<int> untouchedUnreadableGroups;

  const ImportResult({
    required this.fingerprint,
    required this.identityKeyWritten,
    required this.addedVersions,
    required this.conflicts,
    required this.untouchedUnreadableGroups,
  });
}

// ============= 服务 =============

class _LocalVersion {
  final int version;
  final Uint8List key;
  _LocalVersion(this.version, this.key);
}

class KeyMigrationService {
  KeyMigrationService({SignalProtocolService? signal})
      : _signal = signal ?? SignalProtocolService();

  final SignalProtocolService _signal;
  final X25519 _x25519 = X25519();

  /// 测试缝：替换导入时的批量写入（可模拟写到一半失败）。
  @visibleForTesting
  Future<void> Function(Box box, Map<String, String> entries)? debugPutAll;

  /// 测试缝：导入写盘后、自检前调用；抛错即模拟自检失败。
  @visibleForTesting
  Future<void> Function()? debugBeforeSelfCheck;

  /// 测试缝：导入在锁内读完本机状态、写盘之前调用（并发测试用）。
  @visibleForTesting
  Future<void> Function()? debugAfterLocalCheck;

  static const String _groupListInfix = 'group_keys_';
  static const String _groupCurrentInfix = 'group_key_';

  // ------------- 导出 -------------

  /// 构建导出计划。只读，不改 keys box。
  ///
  /// [isOwnerByGroupId]：自己是不是群主；缺省按非群主。
  /// [groupIdsByRecentActivity]：最近活跃在前。不在其中的本机群排在最后（按群 ID 升序）。
  ///
  /// 选群：群主的群在前、其余在后，各自按活跃度排序；逐个尝试加入并用 [fitsInSingleQr]
  /// 判断，装不下的群跳过（列入 [MigrationExportPlan.notIncluded]），继续尝试后面的群，
  /// 免得一个版本特别多的群挤掉后面所有群。
  ///
  /// 本机无身份钥抛 [NoIdentityKeyException]。
  Future<MigrationExportPlan> buildExportPlan({
    required Map<int, bool> isOwnerByGroupId,
    required List<int> groupIdsByRecentActivity,
  }) async {
    final userId = _signal.currentUserId;
    if (userId == null) {
      throw StateError('SignalProtocolService 未初始化');
    }
    final prefix = _signal.keyStoragePrefix;

    // loadKeyPair 返回的是服务缓存对象：不 destroy，只复制私钥字节
    final keyPair = await _signal.loadKeyPair();
    final privateKey =
        Uint8List.fromList(await keyPair.extractPrivateKeyBytes());
    try {
      return _buildExportPlan(
          userId, prefix, privateKey, isOwnerByGroupId, groupIdsByRecentActivity);
    } catch (_) {
      privateKey.fillRange(0, privateKey.length, 0);
      rethrow;
    }
  }

  MigrationExportPlan _buildExportPlan(
    int userId,
    String prefix,
    Uint8List privateKey,
    Map<int, bool> isOwnerByGroupId,
    List<int> groupIdsByRecentActivity,
  ) {
    final box = Hive.box(AppConfig.keysBox);
    final groupIds = _localGroupIds(box, prefix);

    bool isOwner(int gid) => isOwnerByGroupId[gid] ?? false;

    final valid = <int, MigrationGroup>{};
    final skipped = <SkippedGroup>[];
    for (final gid in groupIds) {
      final versionsOrReason = _readExportVersions(box, prefix, gid);
      if (versionsOrReason is SkippedReason) {
        skipped.add(SkippedGroup(gid, versionsOrReason, isOwner: isOwner(gid)));
      } else {
        valid[gid] = MigrationGroup(
            groupId: gid,
            versions: versionsOrReason as List<MigrationGroupKeyVersion>);
      }
    }

    // 排序：活跃度名次（不在列表里的排最后，再按 gid）
    final rank = <int, int>{};
    for (var i = 0; i < groupIdsByRecentActivity.length; i++) {
      rank.putIfAbsent(groupIdsByRecentActivity[i], () => i);
    }
    int compare(int a, int b) {
      final ra = rank[a] ?? 1 << 62;
      final rb = rank[b] ?? 1 << 62;
      if (ra != rb) return ra.compareTo(rb);
      return a.compareTo(b);
    }

    final owners = valid.keys.where(isOwner).toList()..sort(compare);
    final members = valid.keys.where((g) => !isOwner(g)).toList()
      ..sort(compare);
    final ordered = [...owners, ...members];

    const env = AppConfig.currentEnvironment;
    final chosen = <MigrationGroup>[];
    final notIncluded = <NotIncludedGroup>[];
    for (final gid in ordered) {
      final candidate = MigrationPayload(
        env: env,
        userId: userId,
        identityPrivateKey: privateKey,
        groups: [...chosen, valid[gid]!],
      );
      if (fitsInSingleQr(candidate)) {
        chosen.add(valid[gid]!);
        continue;
      }
      notIncluded.add(NotIncludedGroup(
          gid,
          isOwner(gid)
              ? NotIncludedReason.ownerLost
              : NotIncludedReason.memberMaybeRecoverable));
      // 没带上的群的密钥副本立即清零
      for (final v in valid[gid]!.versions) {
        v.key.fillRange(0, v.key.length, 0);
      }
    }

    return MigrationExportPlan(
      payload: MigrationPayload(
        env: env,
        userId: userId,
        identityPrivateKey: privateKey,
        groups: chosen,
      ),
      included: chosen.map((g) => g.groupId).toList(),
      notIncluded: notIncluded,
      skipped: skipped,
    );
  }

  /// 本机有群密钥的全部群 ID（列表键或当前键任一存在）。
  Set<int> _localGroupIds(Box box, String prefix) {
    final ids = <int>{};
    final listPrefix = '$prefix$_groupListInfix';
    final currentPrefix = '$prefix$_groupCurrentInfix';
    for (final k in box.keys) {
      final s = k.toString();
      String? rest;
      if (s.startsWith(listPrefix)) {
        rest = s.substring(listPrefix.length);
      } else if (s.startsWith(currentPrefix)) {
        rest = s.substring(currentPrefix.length);
      }
      if (rest == null) continue;
      final gid = int.tryParse(rest);
      if (gid != null && gid >= 0) ids.add(gid);
    }
    return ids;
  }

  /// 读一个群的全部版本（列表 + 当前键并集），返回版本列表或 [SkippedReason]。
  Object _readExportVersions(Box box, String prefix, int gid) {
    final List<_LocalVersion> local;
    try {
      local = _readLocalVersions(box, prefix, gid);
    } catch (_) {
      return SkippedReason.unreadable;
    }
    try {
      return _validateExportVersions(local);
    } finally {
      // 中间读出的密钥字节用完清零（返回值是另外复制的）
      for (final v in local) {
        v.key.fillRange(0, v.key.length, 0);
      }
    }
  }

  Object _validateExportVersions(List<_LocalVersion> local) {
    if (local.isEmpty) return SkippedReason.noVersions;

    final byVersion = <int, Uint8List>{};
    for (final v in local) {
      if (v.version < 0 || v.version > 0xFFFF) {
        return SkippedReason.versionOutOfRange;
      }
      if (v.key.length != kMigrationKeyLength) {
        return SkippedReason.badKeyLength;
      }
      final existing = byVersion[v.version];
      if (existing != null) {
        if (!_bytesEqual(existing, v.key)) {
          return SkippedReason.conflictingDuplicateVersion;
        }
        continue;
      }
      byVersion[v.version] = v.key;
    }
    if (byVersion.length > 255) return SkippedReason.tooManyVersions;

    final versions = byVersion.keys.toList()..sort();
    return [
      for (final ver in versions)
        MigrationGroupKeyVersion(
            version: ver, key: Uint8List.fromList(byVersion[ver]!)),
    ];
  }

  /// 读本机一个群的全部版本：列表里的 + 当前键（可能重复，交给调用方去重）。
  /// 存储无法解析抛异常。
  List<_LocalVersion> _readLocalVersions(Box box, String prefix, int gid) {
    final out = <_LocalVersion>[];
    final listRaw = box.get('$prefix$_groupListInfix$gid');
    if (listRaw != null) {
      for (final e in jsonDecode(listRaw as String) as List) {
        out.add(_parseEntry(e as Map<String, dynamic>));
      }
    }
    final currentRaw = box.get('$prefix$_groupCurrentInfix$gid');
    if (currentRaw != null) {
      out.add(_parseEntry(
          jsonDecode(currentRaw as String) as Map<String, dynamic>));
    }
    return out;
  }

  _LocalVersion _parseEntry(Map<String, dynamic> e) {
    final version = (e['version'] as num).toInt();
    final key = Uint8List.fromList(base64Decode(e['key'] as String));
    return _LocalVersion(version, key);
  }

  /// 本机全部群、全部版本的密钥，扫码授权用（不受一张二维码的容量限制）。
  /// 解析不了的群和不合规的版本跳过；同一版本有两把不同的密钥时取当前在用的那把。
  /// 返回的是副本，用完由调用方清零。
  List<MigrationGroup> exportAllGroupKeys() {
    final box = Hive.box(AppConfig.keysBox);
    final prefix = _signal.keyStoragePrefix;
    final groups = <MigrationGroup>[];
    for (final gid in _localGroupIds(box, prefix).toList()..sort()) {
      final List<_LocalVersion> local;
      try {
        local = _readLocalVersions(box, prefix, gid);
      } catch (_) {
        continue;
      }
      final byVersion = <int, Uint8List>{};
      // 当前在用的排在最后，倒着读先取到它
      for (final v in local.reversed) {
        if (v.version < 0 ||
            v.version > 0xFFFFFFFF ||
            v.key.length != kMigrationKeyLength) {
          continue;
        }
        byVersion.putIfAbsent(v.version, () => v.key);
      }
      if (gid == 0 || byVersion.isEmpty) continue;
      groups.add(MigrationGroup(groupId: gid, versions: [
        for (final version in byVersion.keys.toList()..sort())
          MigrationGroupKeyVersion(version: version, key: byVersion[version]!),
      ]));
    }
    return groups;
  }

  // ------------- 导入 -------------

  /// 导入载荷。
  ///
  /// 校验全部在写盘前完成，任一不通过抛 [ImportRejectedException]，本机不改：
  /// env → userId → 服务器指纹（[fetchServerFingerprint] 抛错算不可达，返回 null 表示
  /// 服务器无身份钥，按指纹不符处理）→ 本机无钥或本机指纹相同。
  ///
  /// 写盘：备份将改动的键 → 一次 putAll → 清身份钥与会话缓存 → loadKeyPair 自检指纹。
  /// 任何一步失败按备份还原（原来没有的键删除）、再清一次缓存后重新抛出。
  ///
  /// 群当前指针（group_key_$gid）：本机没有时取合并后最高版本；本机已有时，
  /// 只有载荷新增的版本高于本机当前指针才改指向合并后最高版本，否则不动。
  /// 载荷没给某个群带来新版本时，这个群一个键都不改。
  ///
  /// 环境直接与编译期的 [AppConfig.currentEnvironment] 比较（写入前缀也由它决定）。
  ///
  /// [alsoWrite] 在同一把写入锁里、自检通过后执行，用来写其他随身份钥一起来的数据；
  /// 它抛错时身份钥和群密钥同样还原。它不能再取写入锁。
  ///
  /// 不上传公钥。
  Future<ImportResult> importPayload(
    MigrationPayload p, {
    required int currentUserId,
    required Future<String?> Function() fetchServerFingerprint,
    Future<void> Function()? alsoWrite,
  }) async {
    if (p.env != AppConfig.currentEnvironment) {
      throw const ImportRejectedException(ImportRejectionReason.envMismatch);
    }
    if (p.userId != currentUserId || _signal.currentUserId != currentUserId) {
      throw const ImportRejectedException(
          ImportRejectionReason.accountMismatch);
    }
    if (p.identityPrivateKey.length != kMigrationKeyLength) {
      throw ArgumentError.value(
          p.identityPrivateKey.length, 'identityPrivateKey', '必须 32 字节');
    }
    // 前缀在入口取定：之后的网络等待期间即使切了账号，也不会写到别人名下
    final prefix = _signal.keyStoragePrefix;
    final identityKey = '${prefix}local_keypair';

    final seed = Uint8List.fromList(p.identityPrivateKey);
    final List<int> publicKeyBytes;
    try {
      final derived = await _x25519.newKeyPairFromSeed(seed);
      publicKeyBytes =
          List<int>.from((await derived.extractPublicKey()).bytes);
      derived.destroy();
    } finally {
      seed.fillRange(0, seed.length, 0);
    }
    final payloadFp = _signal.computeKeyFingerprint(publicKeyBytes);

    // 先在锁外看一次本机钥：注定被拒时不必再去查服务器。
    // 锁内还会再查一次。
    _checkLocalIdentity(Hive.box(AppConfig.keysBox), identityKey, payloadFp);

    String? serverFp;
    try {
      serverFp = await fetchServerFingerprint();
    } catch (_) {
      throw const ImportRejectedException(
          ImportRejectionReason.serverUnreachable);
    }
    if (serverFp == null || serverFp.toLowerCase() != payloadFp) {
      throw const ImportRejectedException(
          ImportRejectionReason.serverFingerprintMismatch);
    }

    return _signal.runWithKeyWriteLock(() async {
      if (_signal.currentUserId != currentUserId) {
        throw const ImportRejectedException(
            ImportRejectionReason.accountMismatch);
      }
      final box = Hive.box(AppConfig.keysBox);

      // 锁内直接读 box 再判断一次本机状态（不信内存缓存）
      final writeIdentity = !_checkLocalIdentity(box, identityKey, payloadFp);

      final entries = <String, String>{};
      if (writeIdentity) {
        entries[identityKey] = jsonEncode({
          'publicKey': base64Encode(publicKeyBytes),
          'privateKey': base64Encode(p.identityPrivateKey),
        });
      }

      final added = <int, List<int>>{};
      final conflicts = <GroupKeyConflict>[];
      final unreadable = <int>[];
      for (final g in p.groups) {
        final merged = _mergeGroup(box, prefix, g, conflicts);
        if (merged == null) {
          unreadable.add(g.groupId);
          continue;
        }
        entries.addAll(merged.entries);
        if (merged.added.isNotEmpty) added[g.groupId] = merged.added;
      }

      if (debugAfterLocalCheck != null) await debugAfterLocalCheck!();

      if (entries.isEmpty) {
        await alsoWrite?.call();
        return ImportResult(
          fingerprint: payloadFp,
          identityKeyWritten: false,
          addedVersions: added,
          conflicts: conflicts,
          untouchedUnreadableGroups: unreadable,
        );
      }

      // 备份：记下每个将改动的键原来有没有、值是什么
      final backup = <String, Object?>{};
      final existed = <String>{};
      for (final k in entries.keys) {
        if (box.containsKey(k)) {
          existed.add(k);
          backup[k] = box.get(k);
        }
      }

      try {
        if (debugPutAll != null) {
          await debugPutAll!(box, entries);
        } else {
          await box.putAll(entries);
        }
        await _signal.invalidateIdentityKeyCaches();
        if (debugBeforeSelfCheck != null) await debugBeforeSelfCheck!();
        final check = await _signal.loadKeyPair();
        final checkFp = _signal
            .computeKeyFingerprint((await check.extractPublicKey()).bytes);
        if (checkFp != payloadFp) {
          throw StateError('导入后自检失败：本机指纹与载荷不符');
        }
        // 上面比的是存下来的公钥；私钥写坏了要重算公钥才看得出来
        if (writeIdentity &&
            await _publicFingerprintOf(await check.extractPrivateKeyBytes()) !=
                payloadFp) {
          throw StateError('导入后自检失败：写入的私钥与公钥不符');
        }
        await alsoWrite?.call();
      } catch (_) {
        // 逐键还原；某个键还原失败也继续还原其余键，最后一定清缓存，
        // 抛出的始终是原始错误
        try {
          for (final k in entries.keys) {
            try {
              if (existed.contains(k)) {
                await box.put(k, backup[k]);
              } else {
                await box.delete(k);
              }
            } catch (_) {}
          }
        } finally {
          try {
            await _signal.invalidateIdentityKeyCaches();
          } catch (_) {}
        }
        rethrow;
      }

      return ImportResult(
        fingerprint: payloadFp,
        identityKeyWritten: writeIdentity,
        addedVersions: added,
        conflicts: conflicts,
        untouchedUnreadableGroups: unreadable,
      );
    });
  }

  Future<String> _publicFingerprintOf(List<int> privateKey) async {
    final pair = await _x25519.newKeyPairFromSeed(privateKey);
    return _signal
        .computeKeyFingerprint((await pair.extractPublicKey()).bytes);
  }

  /// 判断本机身份钥：本机无钥返回 false；本机钥指纹等于 [payloadFp] 返回 true；
  /// 本机钥不同或不可读（按「不同」处理，不覆盖）抛 [ImportRejectedException]。
  bool _checkLocalIdentity(Box box, String identityKey, String payloadFp) {
    final stored = box.get(identityKey);
    if (stored == null) return false;
    String? localFp;
    try {
      final data = jsonDecode(stored as String) as Map<String, dynamic>;
      localFp = _signal
          .computeKeyFingerprint(base64Decode(data['publicKey'] as String));
    } catch (_) {
      localFp = null;
    }
    if (localFp != payloadFp) {
      throw const ImportRejectedException(
          ImportRejectionReason.localKeyDiffers);
    }
    return true;
  }

  /// 计算一个群合并后要写的键值。本机存储无法解析时返回 null（不动这个群）。
  ({Map<String, String> entries, List<int> added})? _mergeGroup(
    Box box,
    String prefix,
    MigrationGroup g,
    List<GroupKeyConflict> conflicts,
  ) {
    final gid = g.groupId;
    final listKey = '$prefix$_groupListInfix$gid';
    final currentKey = '$prefix$_groupCurrentInfix$gid';

    final List<dynamic> list;
    Map<String, dynamic>? current;
    try {
      final listRaw = box.get(listKey);
      list = listRaw == null
          ? <dynamic>[]
          : List<dynamic>.from(jsonDecode(listRaw as String) as List);
      final currentRaw = box.get(currentKey);
      if (currentRaw != null) {
        current = jsonDecode(currentRaw as String) as Map<String, dynamic>;
      }
      // 校验能解析
      for (final e in list) {
        _parseEntry(e as Map<String, dynamic>);
      }
      if (current != null) _parseEntry(current);
    } catch (_) {
      return null;
    }

    final localKeys = <int, Uint8List>{};
    for (final e in list) {
      final v = _parseEntry(e as Map<String, dynamic>);
      localKeys.putIfAbsent(v.version, () => v.key);
    }
    // 当前键的版本不在列表里（旧数据只有当前键，或列表缺了这一版）：
    // 一旦要重写列表就必须把它并进去，否则 getAllGroupKeys 读列表时会丢掉这一版
    var currentMissingFromList = false;
    int? currentVersion;
    if (current != null) {
      final v = _parseEntry(current);
      currentVersion = v.version;
      currentMissingFromList = !localKeys.containsKey(v.version);
      localKeys.putIfAbsent(v.version, () => v.key);
    }

    final now = DateTime.now().toIso8601String();
    final newList = List<dynamic>.from(list);
    if (currentMissingFromList) newList.add(current);
    final added = <int>[];
    for (final kv in g.versions) {
      final local = localKeys[kv.version];
      if (local != null) {
        if (!_bytesEqual(local, kv.key)) {
          conflicts.add(GroupKeyConflict(gid, kv.version));
        }
        continue;
      }
      newList.add({
        'key': base64Encode(kv.key),
        'version': kv.version,
        'created_at': now,
      });
      localKeys[kv.version] = kv.key;
      added.add(kv.version);
    }

    final entries = <String, String>{};
    // 载荷没带来新版本就不动这个群（旧数据只有当前键时 getAllGroupKeys 会回退读它）
    if (added.isEmpty) {
      return (entries: entries, added: added);
    }
    entries[listKey] = jsonEncode(newList);

    final maxVersion = localKeys.keys.reduce((a, b) => a > b ? a : b);
    final maxAdded = added.reduce((a, b) => a > b ? a : b);
    if (currentVersion == null || maxAdded > currentVersion) {
      entries[currentKey] = jsonEncode({
        'key': base64Encode(localKeys[maxVersion]!),
        'version': maxVersion,
        'created_at': now,
      });
    }
    return (entries: entries, added: added);
  }

  /// 查服务器上自己当前在用的身份公钥指纹（`GET /keys/status` 的
  /// `identity_key_fingerprint` 字段）。只读，不消耗 PreKey。
  ///
  /// 返回 null：服务器上没有在用的钥（导入按「指纹不符」拒绝）。
  /// 网络或接口出错、后端还没有这个字段：抛异常（导入按「不可达」拒绝）。
  static Future<String?> fetchOwnServerFingerprint() async {
    final status =
        await KeyService().getKeyStatus(deviceId: AppConfig.defaultDeviceId);
    return parseServerFingerprint(status);
  }

  /// 从 `/keys/status` 的 data 里取指纹，见 [fetchOwnServerFingerprint]。
  ///
  /// 字段缺失（后端没部署新版本）或类型不对时抛 [FormatException]，
  /// 不能当成「服务器没有钥」，否则会误报指纹不符。
  static String? parseServerFingerprint(Map<String, dynamic> status) {
    if (!status.containsKey('identity_key_fingerprint')) {
      throw const FormatException('keys/status 缺少 identity_key_fingerprint');
    }
    final fp = status['identity_key_fingerprint'];
    if (fp is! String) {
      throw const FormatException('identity_key_fingerprint 不是字符串');
    }
    if (fp.isEmpty) return null;
    return fp.toLowerCase();
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
