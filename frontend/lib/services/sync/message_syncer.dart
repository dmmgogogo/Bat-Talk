// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'message_rules.dart';
import 'sync_models.dart';

/// 对账要移除的消息：本地有、[page] 里没有，而且 id 在「页内最小 id 到 next_after_id」之间。
/// 更大的 id 可能只是还没提交或刚推送过来，不能当成已删除；没有 next_after_id 就一条也不移除。
Set<int> deletedByReconcile(Iterable<int> localIds, SyncPage<Object?> page) {
  final min = page.minId, max = page.nextAfterId;
  if (min == null || max == null) return const {};
  final present = page.ids.toSet();
  return {
    for (final id in localIds)
      if (id >= min && id <= max && !present.contains(id)) id
  };
}

/// 一个会话的消息同步（规格 3.1、3.5）。同一个会话同时只能有一个在运行，由调用方保证。
class MessageSyncer<T> {
  MessageSyncer({
    required this.cursorKey,
    required this.state,
    required this.fetcher,
    required this.store,
    required this.rules,
    required this.isActive,
    this.pageSize = 100,
    this.initialPageSize = 100,
  });

  static const int initialCount = 200;
  static const int reconcileCount = 50;

  final String cursorKey;
  final SyncState state;
  final MessageFetcher<T> fetcher;
  final MessageStore<T> store;
  final MessageRules<T> rules;

  /// 还是不是开始时的账号。每次请求之后、写入之前都要看。
  final bool Function() isActive;

  final int pageSize;
  final int initialPageSize;

  void _check() {
    if (!isActive()) throw const SyncAbortedException();
  }

  /// [canInitialize] 为 false（还没有事件游标）时照样拉取显示，但不写初始化标记，下次重来：
  /// 先初始化消息、后取事件游标的话，两步之间的删除就漏了。
  Future<void> run({required bool reconcile, required bool canInitialize}) async {
    _check();
    if (state.cursorOf(cursorKey) == null) {
      await _initialize(canInitialize);
      return;
    }
    await _increment();
    if (reconcile) await _reconcile();
  }

  Future<void> _initialize(bool markInitialized) async {
    bool same(T a, T b) {
      final idA = rules.serverIdOf(a), idB = rules.serverIdOf(b);
      if (idA != null && idB != null) return idA == idB;
      return rules.keyOf(a) == rules.keyOf(b) && rules.idOf(a) == rules.idOf(b);
    }

    final before = await store.read();
    _check();
    final first = await fetcher.latest(initialPageSize);
    _check();
    final fetched = [...first.messages];
    var last = first;
    var count = first.ids.length;
    while (count < initialCount && last.hasMore && last.minId != null) {
      last = await fetcher.latest(initialPageSize, before: last.minId);
      _check();
      fetched.addAll(last.messages);
      count += last.ids.length;
      if (last.ids.isEmpty) break;
    }
    await store.update((current) {
      _check();
      // 旧缓存整体替换；拉取期间刚收到或刚发出的，以及只在本机有的系统通知保留
      final arrived = [
        for (final m in current)
          if (rules.isLocalOnly(m) || !before.any((b) => same(b, m))) m
      ];
      return rules.merge(arrived, fetched);
    });
    _check();
    if (markInitialized) {
      await state.initialize(cursorKey, first.nextAfterId ?? 0);
    }
  }

  Future<void> _increment() async {
    var saved = state.cursorOf(cursorKey)!;
    var after = saved;
    var advancing = true;
    while (true) {
      final page = await fetcher.after(after, pageSize);
      _check();
      final maxId = page.maxId;
      if (maxId == null) return;
      if (page.messages.isNotEmpty) {
        await store.update((current) {
          _check();
          return rules.merge(current, page.messages);
        });
        _check();
      }
      final next = page.nextAfterId;
      if (advancing && next != null && next > saved) {
        saved = next;
        await state.advance(cursorKey, saved);
        _check();
      }
      if (next == null || next < maxId) advancing = false;
      // maxId 没变大说明服务器没按 after 过滤，再拉也是同一页
      if (!page.hasMore || maxId <= after) return;
      after = maxId;
    }
  }

  Future<void> _reconcile() async {
    final page = await fetcher.latest(reconcileCount);
    _check();
    await store.update((current) {
      _check();
      final deleted = deletedByReconcile(
          [for (final m in current) rules.serverIdOf(m)].nonNulls, page);
      return rules.merge([
        for (final m in current)
          if (!deleted.contains(rules.serverIdOf(m))) m
      ], page.messages);
    });
  }
}
