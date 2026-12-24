// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';

import 'package:flutter/foundation.dart' show setEquals;

import '../../models/group_model.dart';
import '../../models/message_model.dart';
import '../message_id_ledger.dart';
import '../message_service.dart';

/// 两种消息在合并、排序上的差别。
abstract class MessageRules<T> {
  const MessageRules();

  int idOf(T m);
  String keyOf(T m);
  int senderOf(T m);

  /// 新的在前。
  int compare(T a, T b);

  /// 本机已有 [local]，又拉到同一条 [fetched]。
  T combine(T local, T fetched);

  List<T> dedupe(List<T> messages);

  /// 本机插入、服务器上没有的（群聊页的系统通知）。
  bool isLocalOnly(T m) => idOf(m) < 0;

  int? serverIdOf(T m) => serverMessageId(idOf(m));

  /// 把 [incoming] 合并进 [local]。都有服务端 id 的按 id 认，否则按 message_key 认
  /// （WebSocket 推来的可能没有 id）；同一个 mid 只留 id 最小的。
  List<T> merge(List<T> local, Iterable<T> incoming) {
    final merged = [...local];
    final byId = <int, int>{};
    final byKey = <String, int>{};
    for (final (i, m) in merged.indexed) {
      final id = serverIdOf(m);
      if (id != null) byId[id] = i;
      if (keyOf(m).isNotEmpty) byKey[keyOf(m)] = i;
    }
    for (final m in incoming) {
      final id = serverIdOf(m);
      var at = id == null ? null : byId[id];
      if (at == null && byKey[keyOf(m)] != null) {
        final candidate = byKey[keyOf(m)]!;
        if (id == null || serverIdOf(merged[candidate]) == null) at = candidate;
      }
      if (at != null) {
        merged[at] = combine(merged[at], m);
      } else {
        at = merged.length;
        merged.add(m);
        if (keyOf(m).isNotEmpty) byKey[keyOf(m)] = at;
      }
      if (id != null) byId[id] = at;
    }
    return dedupe(merged)..sort(compare);
  }
}

/// 同一秒内的按 id 排；还没有服务端 id 的算最新。
int _compare(int sentA, int idA, int sentB, int idB) {
  final bySentAt = sentB.compareTo(sentA);
  return bySentAt != 0 ? bySentAt : idB.compareTo(idA);
}

class PrivateMessageRules extends MessageRules<Message> {
  const PrivateMessageRules();

  @override
  int idOf(Message m) => m.id;
  @override
  String keyOf(Message m) => m.messageKey;
  @override
  int senderOf(Message m) => m.senderUserId;
  @override
  int compare(Message a, Message b) => _compare(a.sentAt, a.id, b.sentAt, b.id);

  /// 本机解开过的内容保留（包括用户主动查看、只在内存里的未确认内容），其余以服务器为准。
  @override
  Message combine(Message local, Message fetched) {
    if (local.decryptedContent == null ||
        (local.unconfirmedKey &&
            fetched.decryptedContent != null &&
            !fetched.unconfirmedKey)) {
      return fetched.copyWith(readAt: fetched.readAt ?? local.readAt);
    }
    return local.copyWith(
      id: serverMessageId(fetched.id) ?? local.id,
      sentAt: fetched.sentAt,
      deliveredAt: fetched.deliveredAt,
      readAt: fetched.readAt,
      mid: fetched.mid,
    );
  }

  @override
  List<Message> dedupe(List<Message> messages) =>
      [...MessageService.dedupe(messages)];
}

/// 群消息在界面上才解密，这里没有 mid，重放由群聊页识别。
class GroupMessageRules extends MessageRules<GroupMessage> {
  const GroupMessageRules();

  @override
  int idOf(GroupMessage m) => m.id;
  @override
  String keyOf(GroupMessage m) => m.messageKey;
  @override
  int senderOf(GroupMessage m) => m.fromUserId;
  @override
  int compare(GroupMessage a, GroupMessage b) => _compare(
      a.sentAt.millisecondsSinceEpoch ~/ 1000,
      a.id,
      b.sentAt.millisecondsSinceEpoch ~/ 1000,
      b.id);
  @override
  GroupMessage combine(GroupMessage local, GroupMessage fetched) => fetched;

  /// 本机插入的系统通知，服务器下发了对应的那条之后去掉。
  @override
  List<GroupMessage> dedupe(List<GroupMessage> messages) {
    if (!messages.any(isLocalOnly)) return [...messages];
    final server = [
      for (final m in messages)
        if (serverIdOf(m) != null) m
    ];
    return [
      for (final m in messages)
        if (!isLocalOnly(m) || !_coveredByServer(m, server)) m
    ];
  }

  /// 服务器写通知和推送几乎同时。
  static const _noticeWindow = Duration(seconds: 10);

  static bool _coveredByServer(GroupMessage local, List<GroupMessage> server) {
    final notice = _parseNotice(local);
    if (notice == null) {
      // 旧版存的是拼好的文字，认不出对应哪条：这个时间服务器已经有消息就以服务器为准
      return server.any((m) => !m.sentAt.isAfter(local.sentAt)) &&
          server.any((m) => !m.sentAt.isBefore(local.sentAt));
    }
    return server.any((m) =>
        m.sentAt.difference(local.sentAt).abs() <= _noticeWindow &&
        _sameNotice(notice, _parseNotice(m)));
  }

  static Map<String, dynamic>? _parseNotice(GroupMessage m) {
    try {
      final data = jsonDecode(m.systemNotice ?? '');
      return data is Map<String, dynamic> && data['action'] is String
          ? data
          : null;
    } on FormatException {
      return null;
    }
  }

  static bool _sameNotice(Map<String, dynamic> a, Map<String, dynamic>? b) {
    if (b == null || a['action'] != b['action']) return false;
    // 被移除的人，通知里可能是群昵称、推送里是全局昵称，只比操作者
    if (a['action'] == 'kicked') return a['operator'] == b['operator'];
    Set<String> names(Map<String, dynamic> n) => {
          if (n['names'] case final List list)
            for (final v in list) '$v'
          else
            '${n['name']}'
        };
    return setEquals(names(a), names(b));
  }
}
