// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:logger/logger.dart';

import '../utils/debug_log_buffer.dart';
import 'local_store.dart';

/// 服务端消息 ID；本机临时 ID（毫秒时间戳）、占位通知（负数）和 0 都返回 null。
int? serverMessageId(int id) => id > 0 && id < 1000000000000 ? id : null;

/// v3 消息的 `mid → 最小服务端 ID`，用来识别服务器重放的消息
/// （docs/e2ee-hardening-implementation.md 1.4「去重」）。
///
/// 每个账号一个 Hive box，键是「会话|发送者|mid」，一条记录几十字节。
/// 值是服务端 ID；还没有 ID 时是 message_key（WebSocket 推送）或空串（本机刚加密）。
///
/// 永久保存：清空聊天、删除会话、退出登录都不能清，否则服务器可以把旧消息换个 ID
/// 重新发一遍。只能登记解密成功后返回的 mid。
class MessageIdLedger {
  const MessageIdLedger();

  static final Logger _logger = createLogger();

  /// 已登记、还没写盘的记录（box 名 → 记录），判断时优先于 box 里的。
  static final Map<String, Map<String, Object>> _pending = {};
  static int _batches = 0;

  static String boxName(String accountPrefix) => 'mids_$accountPrefix';

  static String _key(String conversation, int sender, String mid) =>
      '$conversation|$sender|$mid';

  /// 本机发送前登记，写盘成功才返回。重发时已经登记过的不动，可能已经有服务端 ID 了。
  Future<void> registerSent(String accountPrefix, String conversation,
      int sender, String mid) async {
    final name = boxName(accountPrefix);
    final box = await LocalStore.openBox(name);
    final key = _key(conversation, sender, mid);
    if (box.containsKey(key) || (_pending[name]?.containsKey(key) ?? false)) {
      return;
    }
    await box.put(key, '');
  }

  /// 登记收到的消息，返回它能不能显示。同一个 mid 只认 ID 最小的那条。
  ///
  /// [id] 是服务端 ID；没有时（WebSocket 推送）靠 [messageKey] 认出同一条。
  Future<bool> claim(
      String accountPrefix, String conversation, int sender, String mid,
      {required int? id, required String messageKey}) async {
    final name = boxName(accountPrefix);
    final box = await LocalStore.openBox(name);
    // 从这里到登记之间不能有 await：首页和聊天页会同时登记同一条推送
    final key = _key(conversation, sender, mid);
    final known = _pending[name]?[key] ?? box.get(key);
    if (known is int) {
      if (id == null || id > known) return false;
      if (id == known) return true;
    } else if (known != null && id == null) {
      return known == messageKey;
    }
    (_pending[name] ??= {})[key] = id ?? messageKey;
    if (_batches == 0) await _flush();
    return true;
  }

  /// [body] 里登记的记录攒到结束时一次写盘。一次处理多条消息时用。
  Future<T> batch<T>(Future<T> Function() body) async {
    _batches++;
    try {
      return await body();
    } finally {
      _batches--;
      await _flush();
    }
  }

  /// 写盘失败的留在内存里，本次运行内仍然有效，下次一起再写。
  static Future<void> _flush() async {
    for (final name in _pending.keys.toList()) {
      Map<String, Object>? entries;
      try {
        final box = await LocalStore.openBox(name);
        entries = _pending.remove(name);
        // putAll 在第一个 await 之前就更新了内存，之后 box.get 能读到
        if (entries != null) await box.putAll(entries);
      } catch (e) {
        _logger.e('消息去重记录写盘失败', error: e);
        if (entries != null) {
          _pending[name] = {...entries, ...?_pending[name]};
        }
      }
    }
  }
}

/// 列表里同一个发送者的同一个 mid 只留服务端 ID 最小的一条；没有服务端 ID 的排在最后。
List<T> keepSmallestId<T>(List<T> messages,
    {required String? Function(T) midOf,
    required int Function(T) senderOf,
    required int Function(T) idOf}) {
  const noId = 1 << 52;
  int rank(T m) => serverMessageId(idOf(m)) ?? noId;
  (int, String)? keyOf(T m) {
    final mid = midOf(m);
    return mid == null ? null : (senderOf(m), mid);
  }

  final smallest = <(int, String), int>{};
  for (final m in messages) {
    final key = keyOf(m);
    if (key == null) continue;
    final id = rank(m);
    if (id < (smallest[key] ?? noId + 1)) smallest[key] = id;
  }
  if (smallest.isEmpty) return messages;
  final kept = <(int, String)>{};
  return [
    for (final m in messages)
      if (keyOf(m) case final key?)
        if (rank(m) == smallest[key] && kept.add(key)) m else ...[]
      else
        m,
  ];
}
