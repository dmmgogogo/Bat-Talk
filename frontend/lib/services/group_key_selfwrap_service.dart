// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../utils/debug_log_buffer.dart';
import 'group_service.dart';
import 'identity_record_sync_service.dart';
import 'signal_protocol_service.dart';

/// 群主给自己包一份群密钥，供自己的其他设备取用（规格 4.2、4.3）。
class GroupKeySelfWrapService {
  GroupKeySelfWrapService({
    GroupService? groups,
    int? Function()? sessionUserId,
    this.interval = const Duration(milliseconds: 200),
  })  : _groups = groups ?? GroupService(),
        _sessionUserId =
            sessionUserId ?? (() => const RecordSyncNetwork().sessionUserId);

  final GroupService _groups;
  final int? Function() _sessionUserId;

  /// 逐群检查时的间隔。
  final Duration interval;

  final _signal = SignalProtocolService();
  final _logger = createLogger();

  static Future<void>? _running;

  Box get _box => Hive.box(AppConfig.keysBox);

  static String _pendingPrefix(String prefix) => '${prefix}gk_selfwrap_pending_';

  static String _doneKey(String prefix, String fingerprint, int groupId) =>
      '${prefix}gk_selfwrap_done_${fingerprint}_$groupId';

  /// 建群成功后、生成群密钥之前调用：记下这个群是本机建的、自包还没上传。
  /// 先写标记再上传，中途被杀也会在下次启动时补传。
  Future<void> markCreated(int groupId) async {
    await _box.put(
        '${_pendingPrefix(_signal.keyStoragePrefix)}$groupId', true);
    await _signal.markOwnGroup(groupId);
  }

  /// 上传刚建的群的自包。失败不抛异常，由 [run] 重试。
  Future<void> uploadCreated(int groupId) async {
    try {
      final me = _identity();
      final key = await _signal.currentGroupKey(groupId);
      if (me == null || key == null) return;
      await _upload(me, groupId, key.key, key.version);
    } catch (e) {
      _logger.w('群密钥自包上传失败，稍后重试: group=$groupId, err=$e');
    }
  }

  /// 补传本机有密钥、自己是群主的群的自包，已传过的跳过。
  /// F3 在闸门放行后的启动和 WebSocket 重连时调用，可以重复调用，失败不抛异常。
  Future<void> run() =>
      _running ??= _run().whenComplete(() => _running = null);

  Future<void> _run() async {
    try {
      final me = _identity();
      if (me == null) return;
      final pendingPrefix = _pendingPrefix(me.prefix);
      final pending = {
        for (final key in _box.keys)
          if (key is String && key.startsWith(pendingPrefix))
            if (int.tryParse(key.substring(pendingPrefix.length))
                case final id?)
              id,
      };
      var owned = const <int>[];
      try {
        // 服务器谎报群主没有害处：自包只有我自己解得开
        owned = [
          for (final group in await _groups.getUserGroups())
            if (group.ownerId == me.userId) group.id,
        ];
      } catch (e) {
        _logger.w('取群列表失败，只重试刚建的群: $e');
      }
      var first = true;
      for (final id in {...pending, ...owned}) {
        final known = pending.contains(id);
        if (!known &&
            _box.get(_doneKey(me.prefix, me.fingerprint, id)) == true) {
          if (_identity() == me) await _signal.markOwnGroup(id);
          continue;
        }
        if (_identity() != me) return;
        if (_signal.groupKeyConflicts.contains(id)) continue;
        final key = await _signal.currentGroupKey(id);
        // 服务器只收版本 1
        if (key == null || key.version != 1) continue;
        if (!first) await Future<void>.delayed(interval);
        first = false;
        if (_identity() != me) return;
        try {
          if (known || await _needsUpload(me, id, key.key)) {
            await _upload(me, id, key.key, key.version);
          }
        } catch (e) {
          _logger.w('群密钥自包补传失败: group=$id, err=$e');
        }
      }
    } catch (e) {
      _logger.w('群密钥自包检查失败: $e');
    }
  }

  /// 服务器上没有自包、或解不开时要上传。已有能用的就记下，以后不再检查。
  Future<bool> _needsUpload(
      _Identity me, int groupId, Uint8List groupKey) async {
    final data = await _groups.fetchGroupKey(groupId);
    if (data == null) return true;
    final own = await _signal.unwrapOwnGroupKey(
      encryptedGroupKey: data['encrypted_key'] as String,
      groupId: groupId,
      keyVersion: (data['key_version'] as num).toInt(),
    );
    if (own == null) return true;
    if (listEquals(own, groupKey)) {
      if (_identity() == me) await _markDone(me, groupId);
    } else {
      // 不知道哪把是对的，不覆盖另一台设备传的
      _logger.w('自包里的群密钥与本机的不同，不处理: group=$groupId');
    }
    return false;
  }

  Future<void> _upload(
      _Identity me, int groupId, Uint8List groupKey, int keyVersion) async {
    final wrapped = await _signal.wrapGroupKeyForSelf(
        groupKey: groupKey, groupId: groupId, keyVersion: keyVersion);
    if (_identity() != me) throw const IdentityAccountChangedException();
    final rejected = await _groups.distributeGroupKey(
      groupId: groupId,
      keyVersion: keyVersion,
      keys: [
        {'user_id': me.userId, 'encrypted_key': wrapped},
      ],
    );
    if (rejected.isNotEmpty) throw StateError('服务器没有保存: $rejected');
    await _markDone(me, groupId);
  }

  /// 自包已在服务器上，而且这个群是本机建的、或服务器说我是群主：记为自己的群。
  Future<void> _markDone(_Identity me, int groupId) async {
    if (_identity() == me) await _signal.markOwnGroup(groupId);
    await _box.put(_doneKey(me.prefix, me.fingerprint, groupId), true);
    await _box.delete('${_pendingPrefix(me.prefix)}$groupId');
  }

  /// 现在能不能上传：正式登录、本机的钥就是服务器当前的钥。不能时为 null。
  _Identity? _identity() {
    final userId = _signal.currentUserId;
    if (userId == null ||
        _sessionUserId() != userId ||
        !_signal.isIdentityKeyReady ||
        _signal.identityKeyUploadPending) {
      return null;
    }
    return (
      userId: userId,
      prefix: _signal.keyStoragePrefix,
      fingerprint: _signal.localIdentityFingerprint()!,
    );
  }
}

typedef _Identity = ({int userId, String prefix, String fingerprint});
