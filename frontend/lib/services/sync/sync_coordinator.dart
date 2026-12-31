// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../../config/app_config.dart';
import '../../models/group_model.dart';
import '../../models/message_model.dart';
import '../../utils/attachment_payload.dart' show tryDecodeJsonObject;
import '../../utils/debug_log_buffer.dart';
import '../chat_local_state.dart';
import '../device_identity.dart';
import '../local_store.dart';
import '../message_cache_service.dart';
import '../message_id_ledger.dart';
import '../signal_protocol_service.dart';
import '../unsent_messages.dart';
import '../websocket_service.dart';
import 'event_syncer.dart';
import 'message_rules.dart';
import 'message_syncer.dart';
import 'sync_api.dart';
import 'sync_models.dart';
import 'sync_state_store.dart';

/// 私聊推送里带的服务端 id，旧后端不带时为 null。
int? pushedMessageId(WsMessage message) =>
    serverMessageId(SyncEvent.asInt(message.metadata?['message_id']) ?? 0);

/// 同步要用、但归首页管的东西：会话和群列表、未读数、其他服务。由 `HomeScreen` 提供。
abstract class SyncHost {
  /// 当前会话列表：会话 id → 联系人 id。还没加载出来时为空。
  Map<int, int> get conversations;

  /// 服务器上这个会话最后一条消息的 id，不知道时为 0。
  int lastMessageIdOf(int conversationId);

  /// 当前群列表。
  Iterable<int> get groupIds;

  /// 从服务器刷新列表，不显示加载状态。预览、排序、未读数都以服务器为准。
  Future<void> refreshConversations();
  Future<void> refreshGroups();

  /// 群消息在另一台设备上读过了：id 不大于 [upToId] 的全部，或只有 [messageId] 一条。
  void onGroupRead(int groupId, {int? upToId, int? messageId});

  Future<void> syncIdentityRecord();
  Future<void> fetchGroupKey(int groupId);
}

/// 打开着的聊天页持有这个会话的列表，它会整份写回缓存；
/// 打开期间的修改都要经过它，直接写缓存会被盖掉。
class LiveMessages<T> implements MessageStore<T> {
  LiveMessages({required this.current, required this.replace});

  final List<T> Function() current;

  /// 同步地换掉列表，返回写盘的 Future。
  final Future<void> Function(List<T> messages) replace;

  @override
  Future<List<T>> read() async => current();

  @override
  Future<void> update(List<T> Function(List<T> current) change) =>
      replace(change(current()));
}

/// 消息和同步事件的增量拉取（规格 3.4 到 3.6）。
///
/// 所有写入都核对账号：开始之后登出、换账号或变成只读，就中止。
class SyncCoordinator {
  factory SyncCoordinator() => _instance;
  SyncCoordinator._()
      : _api = const SyncApi(),
        _openState = HiveSyncState.open,
        currentAccount = defaultAccount;
  static final SyncCoordinator _instance = SyncCoordinator._();

  @visibleForTesting
  SyncCoordinator.test({
    required SyncApi api,
    required this.currentAccount,
    Future<SyncState> Function(SyncAccount account)? openState,
  })  : _api = api,
        _openState = openState ?? HiveSyncState.open;

  /// 同一目标的多次触发在这段时间内合并。
  static const Duration mergeWindow = Duration(milliseconds: 300);

  /// [syncAll] 总是对账最近活跃的这么多个私聊，更早的只在有新消息时拉。
  static const int _alwaysSynced = 20;

  /// 连续这么多个会话失败（多半是断网）就停下，等下次重连。
  static const int _maxFailures = 3;

  final _logger = createLogger();
  final SyncApi _api;
  final Future<SyncState> Function(SyncAccount account) _openState;

  /// 当前可以同步的账号，不能同步时为 null。
  SyncAccount? Function() currentAccount;

  SyncHost? _host;

  /// 首页销毁（登出）时加一，进行中的同步据此中止。
  int _generation = 0;

  final _live = <String, LiveMessages<Object?>>{};

  /// 打开着的会话怎么同步。
  final _openTargets = <String, Future<void> Function()>{};
  final _tails = <String, Future<void>>{};
  final _queued = <String, _QueuedSync>{};
  final _timers = <String, Timer>{};
  Future<void>? _syncingAll;
  bool _syncAllAgain = false;

  final _pinChanges = StreamController<int>.broadcast();

  /// 会话的置顶消息被删除（会话 id），聊天页据此收起置顶横幅。
  Stream<int> get pinRemoved => _pinChanges.stream;

  /// 身份只读、待授权、没登录时为 null。登录中途 token 已经是新账号、加密服务还是
  /// 旧账号时也为 null。
  static SyncAccount? defaultAccount() {
    try {
      if (AuthSession.token.isEmpty || !AuthSession.isAuthorized) return null;
      final signal = SignalProtocolService();
      final userId = signal.currentUserId;
      if (userId == null || !signal.isIdentityKeyReady) return null;
      final saved = Hive.box(AppConfig.userBox).get('user_id');
      if (SyncEvent.asInt(saved) != userId) return null;
      return (
        prefix: MessageCacheService.accountPrefix(userId),
        userId: userId
      );
    } on HiveError {
      return null;
    }
  }

  bool get canSync => currentAccount() != null;

  void attachHost(SyncHost host) => _host = host;

  /// 首页销毁时调用，中止进行中的同步。新首页可能已经接上，这时什么都不做。
  void detachHost(SyncHost host) {
    if (!identical(_host, host)) return;
    _host = null;
    _generation++;
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    _queued.clear();
    _answeredCalls.clear();
    _syncAllAgain = false;
  }

  void attachPrivate(
      int conversationId, int contactUserId, LiveMessages<Message> live) {
    final key = privateCursorKey(conversationId);
    _live[key] = live;
    _openTargets[key] =
        () => syncPrivate(conversationId, contactUserId, reconcile: true);
  }

  void attachGroup(int groupId, LiveMessages<GroupMessage> live) {
    final key = groupCursorKey(groupId);
    _live[key] = live;
    _openTargets[key] = () => syncGroup(groupId, reconcile: true);
  }

  void detach(LiveMessages<Object?> live) {
    for (final key in _live.keys.toList()) {
      if (!identical(_live[key], live)) continue;
      _live.remove(key);
      _openTargets.remove(key);
    }
  }

  bool Function() _session() {
    final account = currentAccount(), generation = _generation;
    if (account == null) throw const SyncUnavailableException();
    return () => generation == _generation && currentAccount() == account;
  }

  // ============= 触发 =============

  /// WebSocket 每次连上后调用：依次拉同步事件、会话和群列表、各会话增量。
  /// 正在进行时再调用，等这一轮结束后再来一轮。失败只记日志。
  Future<void> syncAll() {
    if (_syncingAll != null) {
      _syncAllAgain = true;
      return _syncingAll!;
    }
    return _syncingAll = () async {
      do {
        _syncAllAgain = false;
        try {
          await _syncAllOnce();
        } catch (e) {
          _logger.w('同步中止: $e');
        }
      } while (_syncAllAgain);
      _syncingAll = null;
    }();
  }

  Future<void> _syncAllOnce() async {
    if (!canSync) return;
    final isActive = _session();
    Future<bool> attempt(String what, Future<void> Function() action) async {
      if (!isActive()) throw const SyncAbortedException();
      try {
        await action();
        return true;
      } on SyncAbortedException {
        rethrow;
      } catch (e) {
        _logger.w('同步$what失败: $e');
        return false;
      } finally {
        if (!isActive()) throw const SyncAbortedException();
      }
    }

    // 事件失败不挡住消息：删除、已读晚一点生效，新消息仍要能看到
    await attempt('事件', () => _pullEvents(refreshLists: false));
    final host = _host;
    if (host != null) {
      await attempt('会话列表', host.refreshConversations);
      await attempt('群列表', host.refreshGroups);
    }
    final state = await _openState(currentAccount()!);
    if (!isActive()) throw const SyncAbortedException();
    // 没同步过的旧会话不在这里拉，打开时再拉
    bool hasNew(int id) {
      final cursor = state.cursorOf(privateCursorKey(id));
      return cursor != null && host!.lastMessageIdOf(id) > cursor;
    }

    final targets = <String, Future<void> Function()>{
      // 打开着的排在最前；它可能不在会话列表里
      ..._openTargets,
      for (final (i, MapEntry(key: id, value: contact))
          in (host?.conversations ?? const <int, int>{}).entries.indexed)
        if (i < _alwaysSynced || hasNew(id))
          privateCursorKey(id): () => syncPrivate(id, contact, reconcile: true),
      for (final id in host?.groupIds ?? const <int>[])
        groupCursorKey(id): () => syncGroup(id, reconcile: true),
    };
    var failures = 0;
    for (final MapEntry(:key, value: sync) in targets.entries) {
      if (await attempt(' $key ', sync)) {
        failures = 0;
      } else if (++failures == _maxFailures) {
        _logger.w('连续 $failures 个会话同步失败，等下次重连');
        return;
      }
    }
  }

  /// 收到 [WsMessageType.selfSync] 时调用，按 `metadata.kind` 拉对应的数据，
  /// 同一目标 300 毫秒内的多次触发合并成一次。
  void handleSelfSync(WsMessage message) {
    final data = message.metadata ?? const {};
    final conversationId = SyncEvent.asInt(data['conversation_id']);
    final groupId = SyncEvent.asInt(data['group_id']);
    switch (data['kind']) {
      case 'private' when conversationId != null:
        _schedule(privateCursorKey(conversationId), () async {
          // 先刷新列表：预览和排序要更新，会话也可能还不在列表里
          await _host?.refreshConversations();
          final contact = _host?.conversations[conversationId];
          if (contact != null) {
            await syncPrivate(conversationId, contact);
          } else {
            await _openTargets[privateCursorKey(conversationId)]?.call();
          }
        });
      case 'group' when groupId != null:
        _schedule(groupCursorKey(groupId), () async {
          await _host?.refreshGroups();
          await syncGroup(groupId);
        });
      case 'events':
        requestEvents();
      case 'identity_record':
        _schedule('identity_record', () async => _host?.syncIdentityRecord());
      case 'group_key' when groupId != null:
        _schedule('group_key_$groupId',
            () async => _host?.fetchGroupKey(groupId));
        // 在另一台设备上新建的群，那边只会发这一条
        if (!(_host?.groupIds.contains(groupId) ?? true)) requestGroupList();
    }
  }

  /// 稍后刷新一次群列表。多次触发合并，刷新逐个执行，免得旧结果后到盖掉新的。
  void requestGroupList() => _schedule(
      'group_list',
      () => runExclusive('group_list', () async => _host?.refreshGroups()));

  /// 收到对方的 `message` 推送。推送本身由页面显示，这里补拉并推进游标。
  void onPrivatePush(int contactUserId) =>
      _schedule('contact_$contactUserId', () async {
        final host = _host;
        if (host == null) return;
        int? find() {
          for (final e in host.conversations.entries) {
            if (e.value == contactUserId) return e.key;
          }
          return null;
        }

        if (find() == null) await host.refreshConversations();
        final id = find();
        if (id != null) await syncPrivate(id, contactUserId);
      });

  void onGroupPush(int groupId) =>
      _schedule('group_push_$groupId', () => syncGroup(groupId));

  /// 稍后拉一次同步事件。
  void requestEvents() => _schedule('events', _pullEvents);

  void _schedule(String key, Future<void> Function() action) {
    if (!canSync || _timers.containsKey(key)) return;
    final isActive = _session();
    _timers[key] = Timer(mergeWindow, () async {
      _timers.remove(key);
      if (!isActive()) return;
      try {
        await action();
      } catch (e) {
        _logger.w('同步 $key 失败: $e');
      }
    });
  }

  // ============= 会话 =============

  /// 拉一个私聊会话。[reconcile] 为 true 时再对账最近一页（重连、进入会话）。
  /// 失败抛异常；不能同步时抛 [SyncUnavailableException]。
  Future<void> syncPrivate(int conversationId, int contactUserId,
          {bool reconcile = false}) =>
      _enqueue(
        privateCursorKey(conversationId),
        reconcile,
        (account, state, isActive) => MessageSyncer<Message>(
          cursorKey: privateCursorKey(conversationId),
          state: state,
          fetcher: _PrivateFetcher(_api, conversationId, contactUserId,
              onMessages: (messages) {
            if (!isActive()) return;
            _readAnsweredCalls(contactUserId, messages);
            for (final m in messages) {
              if (m.senderUserId != account.userId) continue;
              UnsentMessages.onReceived(account.userId,
                  messageKey: m.messageKey, mid: m.mid);
            }
          }),
          store: _privateStore(account, conversationId),
          rules: const PrivateMessageRules(),
          isActive: isActive,
        ),
      );

  final _answeredCalls = <int>{};

  /// 接通过的通话，记录不算未读。服务器看不到记录的内容，只能由收到的一方标为已读；
  /// 自己的其他设备靠同步事件更新。没标成的，下次对账（重连、进入会话）再标。
  void _readAnsweredCalls(int contactUserId, List<Message> messages) {
    final ids = [
      for (final m in messages)
        if (m.messageType == AppConfig.messageTypeCall &&
            m.senderUserId == contactUserId &&
            m.readAt == null &&
            serverMessageId(m.id) != null &&
            tryDecodeJsonObject(m.decryptedContent)?['connected'] == true)
          m.id
    ];
    if (ids.isEmpty) return;
    _answeredCalls.addAll(ids);
    _schedule('answered_calls', () async {
      final ids = _answeredCalls.toList();
      _answeredCalls.clear();
      if (await _api.markRead(ids) > 0) await _host?.refreshConversations();
    });
  }

  /// 拉一个群，参数同 [syncPrivate]。
  Future<void> syncGroup(int groupId, {bool reconcile = false}) => _enqueue(
        groupCursorKey(groupId),
        reconcile,
        (account, state, isActive) => MessageSyncer<GroupMessage>(
          cursorKey: groupCursorKey(groupId),
          state: state,
          fetcher: _GroupFetcher(_api, groupId, onMessages: (messages) {
            if (!isActive()) return;
            for (final m in messages) {
              if (m.fromUserId != account.userId) continue;
              UnsentMessages.onReceived(account.userId,
                  messageKey: m.messageKey);
            }
          }),
          store: _groupStore(account, groupId),
          rules: const GroupMessageRules(),
          isActive: isActive,
          // 群接口一页最多 200 条，一次拉完，不用按偏移翻页（翻页途中有新消息会错位）
          initialPageSize: MessageSyncer.initialCount,
        ),
      );

  /// 正在运行的不能算数（触发它的数据可能在它拉完之后才出现），要再排一次；
  /// 已排队、还没开始的合并。
  Future<void> _enqueue<T>(
      String key,
      bool reconcile,
      MessageSyncer<T> Function(
              SyncAccount account, SyncState state, bool Function() isActive)
          build) async {
    final account = currentAccount();
    final isActive = _session();
    final queued = _queued[key];
    if (queued != null && queued.account == account) {
      queued.reconcile |= reconcile;
      return queued.done;
    }
    final entry = _QueuedSync(account!, reconcile);
    _queued[key] = entry;
    entry.done = () async {
      try {
        try {
          await _ensureEventCursor(account, isActive);
        } on SyncAbortedException {
          rethrow;
        } catch (e) {
          _logger.w('取同步事件游标失败: $e');
        }
        await runExclusive(key, () async {
          if (identical(_queued[key], entry)) _queued.remove(key);
          final state = await _openState(account);
          await build(account, state, isActive).run(
            reconcile: entry.reconcile,
            canInitialize: state.cursorOf(eventCursorKey) != null,
          );
        });
      } finally {
        if (identical(_queued[key], entry)) _queued.remove(key);
      }
    }();
    return entry.done;
  }

  /// 对同一个会话的同步、翻页、删除排队执行：请求途中插进来的删除，
  /// 会被随后写入的旧结果带回来。
  Future<T> runExclusive<T>(String key, Future<T> Function() action) {
    final previous = _tails[key] ?? Future<void>.value();
    final done = Completer<void>();
    _tails[key] = done.future;
    return previous.then((_) => action()).whenComplete(() {
      done.complete();
      if (identical(_tails[key], done.future)) _tails.remove(key);
    });
  }

  MessageStore<Message> _privateStore(
          SyncAccount account, int conversationId) =>
      _ResolvingStore(
        () => _live[privateCursorKey(conversationId)] as MessageStore<Message>?,
        _CacheStore<Message>(
          (change) => MessageCacheService(account: account.prefix)
              .updateChatMessages(conversationId, change),
          Message.fromJson,
          (m) => m.toJson(),
        ),
      );

  MessageStore<GroupMessage> _groupStore(SyncAccount account, int groupId) {
    return _ResolvingStore(
      () => _live[groupCursorKey(groupId)] as MessageStore<GroupMessage>?,
      _CacheStore<GroupMessage>(
        (change) async {
          // 本机「清除历史记录」的锚点，见 GroupMessagesNotifier
          final local = await LocalStore.openBox('chat_local_state');
          await MessageCacheService(account: account.prefix)
              .updateGroupMessages(groupId, (current) {
            final v =
                local.get('group_cleared_before_${account.userId}_$groupId');
            final cleared = v is int ? v : 0;
            return change(current)
                ?.where((m) =>
                    (m['id'] as int) <= 0 || (m['id'] as int) > cleared)
                .toList();
          });
        },
        GroupMessage.fromJson,
        (m) => m.toJson(),
      ),
    );
  }

  // ============= 事件 =============

  static const String _eventsLock = 'events';

  EventSyncer _eventSyncer(
          SyncAccount account, SyncState state, bool Function() isActive,
          {Future<void> Function(SyncEvent)? apply}) =>
      EventSyncer(
        state: state,
        fetch: _api.events,
        apply: apply ?? (_) async {},
        rebuild: () => _rebuild(account, state, isActive),
        isActive: isActive,
      );

  /// 不能在会话的锁里调用：应用事件时会反过来等会话的锁。
  Future<void> _ensureEventCursor(
      SyncAccount account, bool Function() isActive) async {
    final state = await _openState(account);
    if (state.cursorOf(eventCursorKey) != null) return;
    await runExclusive(
        _eventsLock, () => _eventSyncer(account, state, isActive).ensureInitialized());
  }

  /// [syncAll] 随后会刷新列表、同步各会话，传 [refreshLists] = false。
  Future<void> _pullEvents({bool refreshLists = true}) async {
    final account = currentAccount();
    final isActive = _session();
    var conversationsChanged = false, groupsChanged = false;
    final rebuilt = await runExclusive(_eventsLock, () async {
      final state = await _openState(account!);
      return _eventSyncer(account, state, isActive, apply: (event) async {
        await _apply(account, event, isActive);
        event.type.startsWith('group_')
            ? groupsChanged = true
            : conversationsChanged = true;
      }).run();
    });
    if (!refreshLists) return;
    if (rebuilt) {
      unawaited(syncAll());
      return;
    }
    // 本机列表里只有未读总数，算不出读到某一条之后还剩几条，以服务器为准
    if (conversationsChanged) await _host?.refreshConversations();
    if (groupsChanged) await _host?.refreshGroups();
  }

  /// 字段不全的事件和不认识的类型跳过，不能让它挡住后面的。
  Future<void> _apply(SyncAccount account, SyncEvent event,
      bool Function() isActive) async {
    final conversationId = event.intOf('conversation_id');
    final groupId = event.intOf('group_id');
    final messageId = event.intOf('message_id');
    final upTo = event.intOf('up_to_message_id');
    if (const {
      'message_deleted',
      'conversation_deleted',
      'conversation_cleared',
      'group_message_recalled',
    }.contains(event.type)) {
      UnsentMessages.onDeleted(account.userId);
    }
    switch (event.type) {
      case 'message_deleted' when conversationId != null && messageId != null:
        await _removePrivate(
            account,
            conversationId, (id, sender) => id == messageId, isActive);
      case 'conversation_deleted' when conversationId != null && upTo != null:
        final from = event.intOf('from_user_id') ?? 0;
        await _removePrivate(
            account,
            conversationId,
            (id, sender) => id <= upTo && (from == 0 || sender == from),
            isActive);
      case 'conversation_cleared' when conversationId != null && upTo != null:
        await _removePrivate(
            account,
            conversationId, (id, sender) => id <= upTo, isActive);
      case 'group_message_recalled' when groupId != null && messageId != null:
        await runExclusive(
            groupCursorKey(groupId),
            () => _groupStore(account, groupId).update((current) {
                  if (!isActive()) throw const SyncAbortedException();
                  return [
                    for (final m in current)
                      if (m.id != messageId) m
                  ];
                }));
        // 被撤回的不再算未读
        _host?.onGroupRead(groupId, messageId: messageId);
      case 'group_read' when groupId != null && upTo != null:
        _host?.onGroupRead(groupId, upToId: upTo);
      case 'group_message_read' when groupId != null && messageId != null:
        _host?.onGroupRead(groupId, messageId: messageId);
    }
  }

  Future<void> _removePrivate(SyncAccount account, int conversationId,
          bool Function(int id, int sender) matches, bool Function() isActive) =>
      runExclusive(privateCursorKey(conversationId), () async {
        void check() {
          if (!isActive()) throw const SyncAbortedException();
        }

        bool hit(int id, int sender) =>
            serverMessageId(id) != null && matches(id, sender);
        final removedKeys = <String>{};
        await _privateStore(account, conversationId).update((current) {
          check();
          return [
            for (final m in current)
              if (hit(m.id, m.senderUserId))
                ...() {
                  if (m.messageKey.isNotEmpty) removedKeys.add(m.messageKey);
                  return const <Message>[];
                }()
              else
                m
          ];
        });
        // 置顶的消息以明文单独存着（见 ChatScreen._pinnedKey），一并删掉
        final keys = ChatLocalState(account: account.prefix);
        final local = await keys.open();
        check();
        final key = keys.pinnedMessage('conv_$conversationId');
        final pinned = local.get(key);
        if (pinned is Map &&
            (hit(SyncEvent.asInt(pinned['id']) ?? 0,
                    SyncEvent.asInt(pinned['sender_user_id']) ?? 0) ||
                removedKeys.contains(pinned['message_key']))) {
          await local.delete(key);
          _pinChanges.add(conversationId);
        }
      });

  /// 离线超过事件保留期：中间的删除已经查不到了，全部消息缓存和会话游标作废。
  /// 打开着的会话先留着旧列表，重新初始化时整体替换。
  Future<void> _rebuild(SyncAccount account, SyncState state,
      bool Function() isActive) async {
    final cache = MessageCacheService(account: account.prefix);
    _logger.w('同步事件游标已过期，重建消息缓存');
    for (final key in state.initializedKeys.toList()) {
      final id = int.tryParse(key.substring(key.indexOf('_') + 1));
      if (id == null) continue;
      final isPrivate = key == privateCursorKey(id);
      if (!isPrivate && key != groupCursorKey(id)) continue;
      await runExclusive(key, () async {
        if (!isActive()) throw const SyncAbortedException();
        if (isPrivate) {
          // 会话的置顶也一起清掉：它可能已被删除，无从核对
          if (!_live.containsKey(key)) await cache.clearChatMessages(id);
          final keys = ChatLocalState(account: account.prefix);
          await (await keys.open()).delete(keys.pinnedMessage('conv_$id'));
          _pinChanges.add(id);
        } else if (!_live.containsKey(key)) {
          await cache.clearGroupMessages(id);
        }
        await state.reset([key]);
      });
    }
  }
}

class _QueuedSync {
  _QueuedSync(this.account, this.reconcile);
  final SyncAccount account;
  bool reconcile;
  late final Future<void> done;
}

/// 每次访问时才决定用打开着的列表还是缓存：同步途中聊天页可能打开或关闭。
class _ResolvingStore<T> implements MessageStore<T> {
  _ResolvingStore(this._live, this._cache);
  final MessageStore<T>? Function() _live;
  final _CacheStore<T> _cache;

  @override
  Future<List<T>> read() async => _live()?.read() ?? _cache.read();

  @override
  Future<void> update(List<T> Function(List<T> current) change) async {
    if (_live() case final live?) return live.update(change);
    // 打开缓存要等一下，期间聊天页可能刚好接管
    MessageStore<T>? opened;
    await _cache.updateUnless(() => (opened = _live()) != null, change);
    await opened?.update(change);
  }
}

class _CacheStore<T> {
  _CacheStore(this._update, this._decode, this._encode);

  final Future<void> Function(
      List<Map<String, dynamic>>? Function(List<Map<String, dynamic>>)
          change) _update;
  final T Function(Map<String, dynamic> json) _decode;
  final Map<String, dynamic> Function(T message) _encode;

  Future<List<T>> read() async {
    var messages = <T>[];
    await _update((current) {
      messages = current.map(_decode).toList();
      return null;
    });
    return messages;
  }

  Future<void> updateUnless(bool Function() taken,
          List<T> Function(List<T> current) change) =>
      _update((current) => taken()
          ? null
          : change(current.map(_decode).toList()).map(_encode).toList());
}

class _PrivateFetcher implements MessageFetcher<Message> {
  _PrivateFetcher(this._api, this._conversationId, this._contactUserId,
      {required this.onMessages});
  final SyncApi _api;
  final int _conversationId;
  final int _contactUserId;
  final void Function(List<Message> messages) onMessages;

  @override
  Future<SyncPage<Message>> latest(int limit, {int? before}) =>
      _fetch(limit, before: before);

  @override
  Future<SyncPage<Message>> after(int afterId, int limit) =>
      _fetch(limit, after: afterId);

  Future<SyncPage<Message>> _fetch(int limit, {int? before, int? after}) async {
    final page = await _api.privateMessages(
        conversationId: _conversationId,
        contactUserId: _contactUserId,
        limit: limit,
        before: before,
        after: after);
    onMessages(page.messages);
    return page;
  }
}

class _GroupFetcher implements MessageFetcher<GroupMessage> {
  _GroupFetcher(this._api, this._groupId, {required this.onMessages});
  final SyncApi _api;
  final int _groupId;
  final void Function(List<GroupMessage> messages) onMessages;

  @override
  Future<SyncPage<GroupMessage>> latest(int limit, {int? before}) async {
    // 群接口不支持 before：首页已经一次拉够 200 条，走不到这里
    if (before != null) {
      return const SyncPage(
          messages: [], ids: [], hasMore: false, nextAfterId: null);
    }
    return _fetch(limit);
  }

  @override
  Future<SyncPage<GroupMessage>> after(int afterId, int limit) =>
      _fetch(limit, after: afterId);

  Future<SyncPage<GroupMessage>> _fetch(int limit, {int? after}) async {
    final page = await _api.groupMessages(
        groupId: _groupId, limit: limit, after: after);
    onMessages(page.messages);
    return page;
  }
}
