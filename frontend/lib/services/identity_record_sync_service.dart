// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show mapEquals, setEquals, visibleForTesting;
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../main.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../utils/debug_log_buffer.dart';
import '../utils/dialogs.dart';
import 'device_identity.dart';
import 'e2ee/e2ee_exceptions.dart';
import 'e2ee/identity_key_record.dart';
import 'e2ee/identity_record_sync_codec.dart';
import 'key_service.dart';
import 'signal_protocol_service.dart';

/// 同步用到的网络动作和登录态，测试里换成假实现。
class RecordSyncNetwork {
  const RecordSyncNetwork();

  /// 当前正式登录态所属的用户；未登录或待授权为 null。
  int? get sessionUserId => AuthSession.isAuthorized && AuthSession.token != ''
      ? num.tryParse('${Hive.box(AppConfig.userBox).get('user_id')}')?.toInt()
      : null;

  Future<({int version, String identityFp, String blob})> fetch() =>
      KeyService().getRecordSync();

  Future<void> upload({
    required int baseVersion,
    required int version,
    required String identityFp,
    required String blob,
  }) =>
      KeyService().putRecordSync(
          baseVersion: baseVersion,
          version: version,
          identityFp: identityFp,
          blob: blob);
}

/// 一次同步开始时的账号和身份钥。
typedef _Identity = ({
  int userId,
  String prefix,
  String fingerprint,
  Uint8List privateKey
});

/// 扫码授权载荷里与公钥记录有关的四个字段（规格 6.3），键名见 [toJson]。
class IdentityRecordsExport {
  final SyncedIdentityRecords records;

  /// 自己创建的群。
  final Set<int> ownedGroups;

  /// 本机见过的最高版本，没有时为 0。
  final int version;

  /// 该版本 `blob` 的 SHA-256，没有时为空串。
  final String hash;

  const IdentityRecordsExport({
    required this.records,
    required this.ownedGroups,
    required this.version,
    required this.hash,
  });

  Map<String, Object?> toJson() => {
        'identity_records': identityRecordsToJson(records),
        'owned_groups': ownedGroupsToJson(ownedGroups),
        'ikr_version': version,
        'ikr_hash': hash,
      };

  /// 从载荷里取，其余字段不管。不合法抛 [E2eeMalformedException]。
  factory IdentityRecordsExport.fromJson(Map<String, dynamic> payload) {
    final version = payload['ikr_version'];
    final hash = payload['ikr_hash'];
    if (version is! int ||
        version < 0 ||
        hash is! String ||
        !RegExp(version == 0 ? r'^$' : r'^[0-9a-f]{64}$').hasMatch(hash)) {
      throw const E2eeMalformedException('公钥记录的版本或哈希不合法');
    }
    return IdentityRecordsExport(
      records: identityRecordsFromJson(payload['identity_records']),
      ownedGroups: ownedGroupsFromJson(payload['owned_groups']),
      version: version,
      hash: hash,
    );
  }
}

/// 联系人公钥记录和验证状态的跨设备同步（规格第 5 节）。整个 App 只有一个。
class IdentityRecordSyncService {
  factory IdentityRecordSyncService() => _instance;

  static final IdentityRecordSyncService _instance =
      IdentityRecordSyncService._(const RecordSyncNetwork(),
          _showServerDataInvalid, const Duration(seconds: 2));

  @visibleForTesting
  IdentityRecordSyncService.forTest(
    RecordSyncNetwork network, {
    required void Function() onServerDataInvalid,
    Duration uploadDelay = Duration.zero,
  }) : this._(network, onServerDataInvalid, uploadDelay);

  IdentityRecordSyncService._(
      this._network, this._onServerDataInvalid, this._uploadDelay);

  static const _maxAttempts = 3;

  /// 首次记录联系人之前最多等这么久，拉不到就先按本机记录。
  static const _firstRecordTimeout = Duration(seconds: 5);

  /// 这段时间内拉过（不论成败）就不为首次记录再拉：打开会话列表时会连着记录很多人。
  static const _firstRecordInterval = Duration(seconds: 30);

  final RecordSyncNetwork _network;
  final void Function() _onServerDataInvalid;

  /// 本机记录变化后等这么久再上传，合并短时间内的多次变化。
  final Duration _uploadDelay;

  final _signal = SignalProtocolService();
  final _logger = createLogger();
  List<StreamSubscription<void>>? _localChanges;
  Timer? _uploadTimer;
  Future<void>? _running;
  bool _again = false;
  ({int userId, DateTime at})? _lastRun;

  /// 拉取、合并，与远端不同时再上传。
  /// F3 在启动、WebSocket 重连、收到 `self_sync`（kind=identity_record）时调用，
  /// 可以重复调用，失败不抛异常。
  ///
  /// 第一次调用后，本机记录变化也会触发上传，首次记录联系人之前会先拉一次。
  Future<void> sync() {
    _attach();
    if (_running != null) {
      _again = true; // 正在进行的那次可能已经拉完了，完成后再来一次
      return _running!;
    }
    return _running = _run().whenComplete(() => _running = null);
  }

  void _attach() {
    if (_localChanges != null) return;
    void scheduleUpload(void _) {
      _uploadTimer?.cancel();
      _uploadTimer = Timer(_uploadDelay, sync);
    }

    _localChanges = [
      _signal.contactKeys.localChanges.listen(scheduleUpload),
      _signal.ownGroupChanges.listen(scheduleUpload),
    ];
    _signal.contactKeys.beforeFirstRecord = _beforeFirstRecord;
  }

  @visibleForTesting
  void dispose() {
    _uploadTimer?.cancel();
    for (final sub in _localChanges ?? const <StreamSubscription<void>>[]) {
      sub.cancel();
    }
    _localChanges = null;
    _signal.contactKeys.beforeFirstRecord = null;
  }

  Future<void> _beforeFirstRecord() async {
    final last = _lastRun;
    if (_running == null &&
        last != null &&
        last.userId == _signal.currentUserId &&
        DateTime.now().difference(last.at).abs() < _firstRecordInterval) {
      return;
    }
    await (_running ?? sync())
        .timeout(_firstRecordTimeout, onTimeout: () {});
  }

  Future<void> _run() async {
    do {
      _again = false;
      final userId = _signal.currentUserId;
      try {
        await _syncOnce();
      } on IdentityAccountChangedException {
        _logger.i('公钥记录同步期间账号或身份钥变了，中止');
      } catch (e) {
        _logger.w('公钥记录同步失败: $e');
      }
      if (userId != null) _lastRun = (userId: userId, at: DateTime.now());
    } while (_again);
  }

  Future<void> _syncOnce() async {
    final me = await _identity();
    if (me == null) return;
    var reported = false;
    for (var attempt = 0; attempt < _maxAttempts; attempt++) {
      final remote = await _network.fetch();
      _requireSame(me);
      final seen = _seenVersion(me);
      final SyncedIdentityData upload;
      final accepted = await _open(me, remote);
      if (accepted != null) {
        if (remote.version > 0) {
          await _saveSeen(me, remote.version, identityBlobHash(remote.blob));
        }
        final contacts = await _signal.contactKeys
            .mergeRemoteRecords(accepted.contacts, asUserId: me.userId);
        _requireSame(me);
        await _signal.adoptOwnGroups(accepted.ownedGroups);
        _requireSame(me);
        upload = (contacts: contacts, ownedGroups: _signal.ownGroups);
        if (mapEquals(contacts, accepted.contacts) &&
            setEquals(upload.ownedGroups, accepted.ownedGroups)) {
          return;
        }
      } else {
        _logger.e('服务器返回的公钥记录异常: version=${remote.version}, seen=$seen');
        if (!reported) _onServerDataInvalid();
        reported = true;
        upload = (
          contacts: _signal.contactKeys.uploadableRecords(),
          ownedGroups: _signal.ownGroups,
        );
      }
      final version = (seen > remote.version ? seen : remote.version) + 1;
      final blob = await encryptIdentityRecords(
        data: upload,
        privateKey: me.privateKey,
        userId: me.userId,
        version: version,
        identityFingerprint: me.fingerprint,
      );
      _requireSame(me);
      try {
        await _network.upload(
          baseVersion: remote.version,
          version: version,
          identityFp: me.fingerprint,
          blob: blob,
        );
      } on RecordSyncException catch (e) {
        if (e.code != RecordSyncException.codeVersionConflict) rethrow;
        _requireSame(me);
        continue;
      }
      await _saveSeen(me, version, identityBlobHash(blob));
      return;
    }
    _logger.w('公钥记录上传连续冲突，等下次同步');
  }

  /// 防回滚检查（规格 5.5）和解密。任何一项不通过返回 null。
  Future<SyncedIdentityData?> _open(_Identity me,
      ({int version, String identityFp, String blob}) remote) async {
    final seen = _seenVersion(me);
    if (remote.version < seen) return null;
    if (remote.version == 0) {
      return (contacts: <int, SyncedIdentityRecord>{}, ownedGroups: <int>{});
    }
    try {
      if (remote.identityFp != me.fingerprint ||
          (remote.version == seen &&
              identityBlobHash(remote.blob) != _seenHash(me))) {
        return null;
      }
      return await decryptIdentityRecords(
        blob: remote.blob,
        privateKey: me.privateKey,
        userId: me.userId,
        version: remote.version,
        identityFingerprint: me.fingerprint,
      );
    } on E2eeException catch (e) {
      _logger.e('服务器返回的公钥记录解不开: $e');
      return null;
    }
  }

  // ============= 扫码授权用 =============

  /// 本机全部记录，以及见过的最高版本和它的哈希。
  /// 本机身份只读、没有登录或没有身份钥时抛 [StateError]。
  Future<IdentityRecordsExport> exportRecords() async {
    final me = await _identity();
    if (me == null) throw StateError('当前不能导出公钥记录');
    return IdentityRecordsExport(
      records: _signal.contactKeys.exportRecords(),
      ownedGroups: _signal.ownGroups,
      version: _seenVersion(me),
      hash: _seenHash(me),
    );
  }

  /// 新设备导入。身份钥要先写好，[userId] 是载荷所属的账号。
  /// 与本机已有的记录按同一套规则合并，不联网，之后的 [sync] 会接着同步。
  Future<void> importRecords(IdentityRecordsExport data,
      {required int userId}) async {
    if (_signal.currentUserId != userId) {
      throw const IdentityAccountChangedException();
    }
    final box = _box;
    final prefix = _signal.keyStoragePrefix;
    final fingerprint = _signal.localIdentityFingerprint();
    if (fingerprint == null) throw NoIdentityKeyException(userId: userId);
    await _signal.contactKeys
        .mergeRemoteRecords(data.records, asUserId: userId);
    if (_signal.currentUserId != userId) {
      throw const IdentityAccountChangedException();
    }
    await _signal.adoptOwnGroups(data.ownedGroups);
    final seen = box.get(_seenKey(prefix, fingerprint)) as int? ?? 0;
    if (data.version > seen) {
      await box.putAll({
        _hashKey(prefix, fingerprint): data.hash,
        _seenKey(prefix, fingerprint): data.version,
      });
    }
  }

  // ============= 内部 =============

  Box get _box => Hive.box(AppConfig.keysBox);

  static String _seenKey(String prefix, String fp) => '${prefix}ikr_seen_$fp';
  static String _hashKey(String prefix, String fp) => '${prefix}ikr_hash_$fp';

  int _seenVersion(_Identity me) =>
      _box.get(_seenKey(me.prefix, me.fingerprint)) as int? ?? 0;

  String _seenHash(_Identity me) =>
      _box.get(_hashKey(me.prefix, me.fingerprint)) as String? ?? '';

  Future<void> _saveSeen(_Identity me, int version, String hash) =>
      _box.putAll({
        _hashKey(me.prefix, me.fingerprint): hash,
        _seenKey(me.prefix, me.fingerprint): version,
      });

  /// 现在能不能同步：正式登录、本机的钥就是服务器当前的钥。
  bool _allowed(int? userId) =>
      userId != null &&
      _signal.currentUserId == userId &&
      _network.sessionUserId == userId &&
      _signal.hasIdentityKey() &&
      !_signal.identityReadOnly &&
      !_signal.identityKeyUploadPending;

  Future<_Identity?> _identity() async {
    final userId = _signal.currentUserId;
    if (!_allowed(userId)) return null;
    final prefix = _signal.keyStoragePrefix;
    final fingerprint = _signal.localIdentityFingerprint()!;
    final pair = await _signal.loadKeyPair();
    final me = (
      userId: userId!,
      prefix: prefix,
      fingerprint: fingerprint,
      privateKey: Uint8List.fromList(await pair.extractPrivateKeyBytes()),
    );
    _requireSame(me);
    return me;
  }

  void _requireSame(_Identity me) {
    if (!_allowed(me.userId) ||
        _signal.localIdentityFingerprint() != me.fingerprint) {
      throw const IdentityAccountChangedException();
    }
  }

  static void _showServerDataInvalid() {
    final context = navigatorKey.currentContext;
    if (context == null) return;
    showSnackBar(
        context,
        AppText(AppLanguageNotifier.currentLanguage())
            .t('md_record_server_invalid'),
        priority: ToastPriority.important);
  }
}
