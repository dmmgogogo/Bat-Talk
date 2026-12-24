// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:hive/hive.dart';

import '../local_store.dart';
import 'sync_models.dart';

/// 存在 Hive 的 `sync_state` 里，键是「账号前缀 + 游标名」。
class HiveSyncState implements SyncState {
  HiveSyncState._(this._box, this._prefix);

  static const String boxName = 'sync_state';
  static const String _init = '_init';

  final Box _box;
  final String _prefix;

  static Future<SyncState> open(SyncAccount account) async =>
      HiveSyncState._(await LocalStore.openBox(boxName), account.prefix);

  @override
  int? cursorOf(String key) {
    if (_box.get('$_prefix$key$_init') != true) return null;
    final v = _box.get('$_prefix$key');
    return v is int ? v : null;
  }

  @override
  Future<void> advance(String key, int cursor) =>
      _box.put('$_prefix$key', cursor);

  @override
  Future<void> initialize(String key, int cursor) =>
      _box.putAll({'$_prefix$key': cursor, '$_prefix$key$_init': true});

  @override
  Iterable<String> get initializedKeys => [
        for (final k in _box.keys)
          if (k is String && k.startsWith(_prefix) && k.endsWith(_init))
            k.substring(_prefix.length, k.length - _init.length)
      ];

  @override
  Future<void> reset(Iterable<String> keys) => _box.deleteAll([
        for (final key in keys) ...['$_prefix$key$_init', '$_prefix$key'],
      ]);
}
