// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/conversation_model.dart';
import '../models/message_model.dart';
import '../services/chat_local_state.dart';
import '../services/message_cache_service.dart';
import '../services/message_id_ledger.dart';
import '../services/message_service.dart';
import '../services/signal_protocol_service.dart';
import '../utils/attachment_payload.dart';
import 'message_provider.dart';

enum CallMedia { voice, video }

/// 通话的结果，来自主叫发的记录。
enum CallOutcome {
  connected,

  /// 被叫拒接。对方设备自动回绝（时间相差太多、版本太旧等）的也是这个，分不出来。
  declined,

  /// 没人接，或对方不在线。
  noAnswer,
  busy,

  /// 主叫在接通前挂断。
  cancelled,
  failed,

  /// 没接通，原因不认识。
  notConnected,

  /// 记录解不开，或密钥未确认。
  unknown,
}

/// 一条通话记录。只在内存里，不落盘。名字和头像不在这里，显示时取最新的。
@immutable
class CallRecord {
  const CallRecord({
    required this.messageId,
    required this.contactId,
    required this.sentAt,
    required this.incoming,
    required this.outcome,
    this.media = CallMedia.voice,
    this.seconds = 0,
  });

  /// [content] 是记录的明文 `{duration, reason, connected}`，解不开时为 null。
  /// 视频通话的记录带 `media: "video"`，没有这一项的都是语音。
  factory CallRecord.parse(String? content,
      {required int messageId,
      required int contactId,
      required int sentAt,
      required bool incoming}) {
    final data = tryDecodeJsonObject(content);
    final outcome = switch (data?['connected']) {
      true => CallOutcome.connected,
      false => switch (data?['reason']) {
          'rejected' => CallOutcome.declined,
          'timeout' || 'offline' => CallOutcome.noAnswer,
          'busy' => CallOutcome.busy,
          'hangup' => CallOutcome.cancelled,
          'error' => CallOutcome.failed,
          _ => CallOutcome.notConnected,
        },
      _ => CallOutcome.unknown,
    };
    return CallRecord(
      messageId: messageId,
      contactId: contactId,
      sentAt: sentAt,
      incoming: incoming,
      outcome: outcome,
      media: data?['media'] == 'video' ? CallMedia.video : CallMedia.voice,
      seconds: outcome == CallOutcome.connected
          ? nonNegativeInt(data?['duration'], max: maxDurationSeconds)
          : 0,
    );
  }

  final int messageId;
  final int contactId;

  /// 秒。
  final int sentAt;
  final bool incoming;
  final CallOutcome outcome;
  final CallMedia media;
  final int seconds;

  /// 未接来电。自己拒接的不算；解不开的不知道，也不算。
  bool get missed =>
      incoming &&
      !const {
        CallOutcome.connected,
        CallOutcome.declined,
        CallOutcome.unknown,
      }.contains(outcome);

  (int, int, int, bool, CallOutcome, CallMedia, int) get _values =>
      (messageId, contactId, sentAt, incoming, outcome, media, seconds);

  @override
  bool operator ==(Object other) =>
      other is CallRecord && other._values == _values;

  @override
  int get hashCode => _values.hashCode;
}

@immutable
class CallHistory {
  const CallHistory({this.ready = false, this.records = const []});

  /// 本机的缓存都读过一遍了。
  final bool ready;

  /// 新的在前。
  final List<CallRecord> records;
}

/// 通话记录，从本机的私聊消息缓存汇总，在本机解密，不联网、不上报已读。
final callHistoryProvider =
    StateNotifierProvider.autoDispose<CallHistoryNotifier, CallHistory>((ref) {
  final notifier = CallHistoryNotifier();
  ref.listen(conversationsProvider, (_, next) {
    // 刷新途中是 loading，保留现有的
    if (next is AsyncData<List<Conversation>>) {
      notifier.setContacts({for (final c in next.value) c.id: c.contactUserId});
    }
  }, fireImmediately: true);
  return notifier;
});

class CallHistoryNotifier extends StateNotifier<CallHistory> {
  CallHistoryNotifier({
    Future<Message> Function(Message message, int contactUserId)? open,
    Stream<int>? contactKeyChanges,
  })  : _open = open ?? MessageService().redecryptLocally,
        super(const CallHistory()) {
    _cacheChanges = MessageCacheService.chatChanges
        .where((e) => e.account == _account)
        .listen((e) {
      if (e.conversationId case final id?) {
        _enqueue(id);
      } else {
        _byConversation.clear();
        _opened.clear();
        state = const CallHistory(ready: true);
      }
    });
    // 确认了新密钥之后，原来解不开的可能能解开了
    _keyChanges = (contactKeyChanges ?? MessageService().contactKeyChanges)
        .listen((contactId) {
      for (final e in _byConversation.entries.toList()) {
        if (e.value.any((r) => r.contactId == contactId)) _enqueue(e.key);
      }
    });
    _loadAll();
  }

  final Future<Message> Function(Message message, int contactUserId) _open;

  /// 创建时的账号。退出或换账号之后不再读，也不接受途中的结果。
  final String? _account = MessageCacheService.currentAccount;
  final int _revision =
      MessageCacheService.revisionOf(MessageCacheService.currentAccount);
  late final int? _userId = int.tryParse(
      RegExp(r'_u(\d+)_$').firstMatch(_account ?? '')?.group(1) ?? '');

  late final StreamSubscription<Object?> _cacheChanges;
  late final StreamSubscription<int> _keyChanges;

  /// 会话 id → 联系人 id，来自会话列表。
  Map<int, int> _contacts = const {};
  final _byConversation = <int, List<CallRecord>>{};

  /// 缓存里只有密文、已经解开的记录，免得会话每来一条消息都重解一遍。
  final _opened = <(int, int, String), Message>{};

  /// 逐个会话读，不同时打开一大批文件。
  Future<void> _tail = Future.value();
  final _queued = <int>{};

  @override
  void dispose() {
    _cacheChanges.cancel();
    _keyChanges.cancel();
    super.dispose();
  }

  bool get _isCurrent =>
      mounted &&
      _account != null &&
      _account == MessageCacheService.currentAccount &&
      _revision == MessageCacheService.revisionOf(_account);

  Future<void> _loadAll() async {
    try {
      if (_isCurrent) {
        (await MessageCacheService(account: _account).cachedChatIds())
            .forEach(_enqueue);
      }
    } catch (e) {
      debugPrint('列出私聊缓存失败: ${e.runtimeType}');
    }
    await _tail;
    if (_isCurrent) _publish(ready: true);
  }

  void setContacts(Map<int, int> contacts) {
    final before = _contacts;
    _contacts = contacts;
    for (final id in contacts.keys) {
      if (before[id] != contacts[id]) _enqueue(id);
    }
  }

  void _enqueue(int conversationId) {
    if (!_queued.add(conversationId)) return;
    _tail = _tail.then((_) {
      _queued.remove(conversationId); // 读的途中又有变化，要再读一次
      return _load(conversationId);
    });
  }

  Future<void> _load(int conversationId) async {
    if (!_isCurrent) return;
    try {
      final records = await const MessageIdLedger()
          .batch(() => _read(conversationId));
      if (!_isCurrent) return;
      if (listEquals(_byConversation[conversationId] ?? const [], records)) {
        return;
      }
      _byConversation[conversationId] = records;
      _publish();
    } catch (e) {
      // 只记类型：异常里可能带着内容
      debugPrint('读取通话记录失败: conv=$conversationId, ${e.runtimeType}');
    }
  }

  Future<List<CallRecord>> _read(int conversationId) async {
    final userId = _userId;
    if (userId == null) return const [];
    final cached = await MessageCacheService(account: _account)
        .loadChatCalls(conversationId, userId);
    final contactId = _contacts[conversationId] ?? cached.contactId;
    if (cached.calls.isEmpty || contactId == null || !_isCurrent) {
      return const [];
    }
    // 「仅为我删除」的消息重新同步后会回到缓存里，聊天页也是按这份记录过滤的
    final keys = ChatLocalState(account: _account);
    final local = await keys.open();
    final hidden = {
      for (final chat in ['conv_$conversationId', 'contact_$contactId'])
        ...?(local.get(keys.hiddenMessages(chat)) as List?)
    };
    final messages = <Message>[];
    for (final json in cached.calls) {
      final m = Message.fromJson(json);
      if (m.messageKey.isNotEmpty && hidden.contains(m.messageKey)) continue;
      if (m.senderUserId != userId && m.senderUserId != contactId) continue;
      if (m.decryptedContent != null) {
        messages.add(m);
        continue;
      }
      if (!_isCurrent) return const [];
      final key = (conversationId, m.id, m.messageKey);
      try {
        final opened = _opened[key] ?? await _open(m, contactId);
        if (opened.decryptedContent != null && !opened.unconfirmedKey) {
          _opened[key] = opened;
        }
        messages.add(opened);
      } on DuplicateMessageException {
        continue; // 服务器重放的，聊天页也不显示
      }
    }
    return [
      for (final m in MessageService.dedupe(messages))
        CallRecord.parse(
          m.unconfirmedKey ? null : m.decryptedContent,
          messageId: m.id,
          contactId: contactId,
          sentAt: m.sentAt,
          incoming: m.senderUserId != userId,
        )
    ];
  }

  void _publish({bool? ready}) {
    state = CallHistory(
      ready: ready ?? state.ready,
      records: [for (final r in _byConversation.values) ...r]
        ..sort((a, b) => a.sentAt != b.sentAt
            ? b.sentAt.compareTo(a.sentAt)
            : b.messageId.compareTo(a.messageId)),
    );
  }
}
