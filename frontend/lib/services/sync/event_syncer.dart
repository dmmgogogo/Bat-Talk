// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'sync_models.dart';

/// 同步事件的拉取（规格 3.6）。
class EventSyncer {
  EventSyncer({
    required this.state,
    required this.fetch,
    required this.apply,
    required this.rebuild,
    required this.isActive,
  });

  final SyncState state;

  /// `after_id` 为 null 时只取初始游标。
  final Future<SyncEventPage> Function(int? afterId) fetch;

  /// 应用一条事件。同一条会应用多次，结果必须一样；抛异常时游标不动，下次重来。
  final Future<void> Function(SyncEvent event) apply;

  /// 游标太旧、中间的事件已被清理：清掉全部消息缓存和会话游标。
  final Future<void> Function() rebuild;

  final bool Function() isActive;

  void _check() {
    if (!isActive()) throw const SyncAbortedException();
  }

  /// 没有事件游标时取初始值。必须在初始化任何会话之前完成。
  Future<void> ensureInitialized() async {
    _check();
    if (state.cursorOf(eventCursorKey) != null) return;
    await _takeInitialCursor();
  }

  Future<void> _takeInitialCursor() async {
    final next = (await fetch(null)).nextAfterId;
    _check();
    if (next == null) throw const FormatException('同步事件没有返回初始游标');
    await state.initialize(eventCursorKey, next);
  }

  /// 拉取并应用。返回 true 表示重建过，调用方要重新同步各会话。
  Future<bool> run() async {
    _check();
    final cursor = state.cursorOf(eventCursorKey);
    if (cursor == null) {
      await _takeInitialCursor();
      return false;
    }
    var saved = cursor;
    var after = saved;
    var advancing = true;
    while (true) {
      final page = await fetch(after);
      _check();
      if (saved < page.minAvailableId - 1) {
        await rebuild();
        _check();
        await _takeInitialCursor();
        return true;
      }
      var maxId = after;
      for (final event in page.events) {
        await apply(event);
        _check();
        if (event.id > maxId) maxId = event.id;
      }
      // 没有更多时 next 是全表水位，可以大于本页最大 id
      final next = page.nextAfterId;
      if (advancing && next != null && next > saved) {
        saved = next;
        await state.advance(eventCursorKey, saved);
        _check();
      }
      if (next == null || next < maxId) advancing = false;
      if (!page.hasMore || maxId <= after) return false;
      after = maxId;
    }
  }
}
