// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../config/app_config.dart';
import '../models/conversation_model.dart';
import '../models/message_model.dart';
import '../services/device_identity.dart';
import '../services/message_cache_service.dart';
import '../services/message_id_ledger.dart';
import '../services/message_service.dart';
import '../services/signal_protocol_service.dart';
import '../services/sync/message_rules.dart';
import '../services/sync/sync_coordinator.dart';
import '../services/sync/sync_models.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';

/// 消息服务 Provider
final messageServiceProvider = Provider((ref) => MessageService());

/// 消息同步
final syncCoordinatorProvider = Provider((ref) => SyncCoordinator());

/// 会话列表 Provider
final conversationsProvider = StateNotifierProvider.autoDispose<ConversationsNotifier,
    AsyncValue<List<Conversation>>>((ref) {
  return ConversationsNotifier(ref.watch(messageServiceProvider));
});

class ConversationsNotifier
    extends StateNotifier<AsyncValue<List<Conversation>>> {
  final MessageService _messageService;

  ConversationsNotifier(this._messageService)
      : super(const AsyncValue.loading()) {
    loadConversations();
  }

  /// 拉取会话列表。抽成独立方法是给测试替身留的接缝，
  /// 这样测试仍然会走真实的 loadConversations。
  @protected
  Future<List<Conversation>> fetchConversations() => AuthSession.isPending
      ? _localConversations()
      : _messageService.getConversations();

  /// 待授权时（如身份在别处重置过、进来看历史）列出本机有缓存的会话。名字在服务器上，只能显示编号。
  Future<List<Conversation>> _localConversations() async {
    final label = AppText(AppLanguageNotifier.currentLanguage())
        .t('local_history_user');
    return [
      for (final c
          in await MessageCacheService().cachedChats(AuthSession.userId ?? 0))
        Conversation(
          id: c.id,
          contactUserId: c.contactId,
          contactUsername: '$label ${c.contactId}',
          contactDisplayName: '$label ${c.contactId}',
          lastMessage: '',
          lastMessageType: AppConfig.messageTypeText,
          lastActiveAt: c.lastAt,
          unreadCount: 0,
        ),
    ];
  }

  /// 为双方删除整段对话（服务端删掉双方的全部消息）。
  /// 和 [fetchConversations] 一样，单独抽出来是给测试替身留的接缝
  /// （MessageService 是私有构造的单例，测试里没法替换）。
  Future<void> deleteConversationForBoth(int conversationId) =>
      _messageService.deleteConversationForBoth(conversationId);

  /// 只为我删除整段对话（服务端记水位，对方不受影响），接缝用途同上。
  Future<void> clearConversationForMe(int conversationId) =>
      _messageService.clearConversationForMe(conversationId);

  Future<void> loadConversations() async {
    state = const AsyncValue.loading();
    try {
      final conversations = await fetchConversations();
      if (!mounted) return;
      state = AsyncValue.data(conversations);
    } catch (e, stack) {
      if (mounted) state = AsyncValue.error(e, stack);
    }
  }

  Future<void> refresh() async {
    await loadConversations();
  }

  /// 本机改过列表的次数，和正在上报的已读：刷新拿到的可能是它们之前的旧数据。
  int _localChanges = 0;
  Future<void> _marking = Future.value();

  /// 刷新但不显示加载状态（同步时用）。失败时保留原来的列表并抛异常。
  Future<void> refreshQuietly() async {
    for (var i = 0; i < 3; i++) {
      await _marking;
      final changes = _localChanges;
      final List<Conversation> conversations;
      try {
        conversations = await fetchConversations();
      } catch (e, stack) {
        if (mounted && state is! AsyncData) state = AsyncValue.error(e, stack);
        rethrow;
      }
      if (!mounted) return;
      if (changes != _localChanges && i < 2) continue;
      state = AsyncValue.data(conversations);
      return;
    }
  }

  /// 收到新消息时更新会话列表（本地更新，不请求服务器）。
  /// [countUnread] 为 false 时只更新最后消息和排序：用户正停在这个会话里，消息当场就读了。
  void onNewMessage({
    required int fromUserId,
    required String lastMessage,
    required int timestamp,
    bool countUnread = true,
  }) {
    final currentState = state;
    if (currentState is! AsyncData<List<Conversation>>) return;
    _localChanges++;

    final conversations = [...currentState.value];
    final index = conversations.indexWhere(
      (c) => c.contactUserId == fromUserId,
    );

    if (index >= 0) {
      // 已有会话：更新未读数 + 最后消息 + 置顶
      final updated = conversations[index].copyWith(
        unreadCount: conversations[index].unreadCount + (countUnread ? 1 : 0),
        lastMessage: lastMessage,
        lastActiveAt: timestamp,
      );
      conversations.removeAt(index);
      conversations.insert(0, updated); // 移到最前面
    } else {
      // 新会话：刷新整个列表以获取完整数据
      loadConversations();
      return;
    }

    state = AsyncValue.data(conversations);
  }

  /// 自己发出一条消息后更新预览、时间和排序，不算未读。
  void onMessageSent(Message message, {required int contactUserId}) {
    Conversation? known;
    for (final c in state.valueOrNull ?? const <Conversation>[]) {
      if (c.contactUserId == contactUserId) known = c;
    }
    if (known == null) {
      // 新会话，或列表还在加载、拿到的可能是发出之前的
      unawaited(refreshQuietly().catchError(
          (Object e) => debugPrint('发出消息后刷新会话列表失败: $e')));
      return;
    }
    // 等响应期间已经显示了对方更新的消息。服务器的时间按秒取整，留 1 秒
    if (known.lastActiveAt > message.sentAt + 1) return;
    onNewMessage(
      fromUserId: contactUserId,
      lastMessage: MessageService.messagePreview(
          message.decryptedContent ?? '', message.messageType),
      timestamp: message.sentAt,
      countUnread: false,
    );
  }

  /// 清除指定会话的未读数（本地 + 通知后端标记已读）。
  /// 身份钥只读时只清本地：账号在另一台设备上使用，不能把那台的未读清掉。
  /// 返回 false 表示当前列表还没就绪、什么都没做，调用方别报「已标记为已读」。
  bool clearUnread(int contactUserId) {
    final currentState = state;
    if (currentState is! AsyncData<List<Conversation>>) return false;
    _localChanges++;

    int? conversationId;
    final conversations = currentState.value.map((c) {
      if (c.contactUserId == contactUserId) {
        conversationId = c.id;
        return c.copyWith(unreadCount: 0);
      }
      return c;
    }).toList();

    state = AsyncValue.data(conversations);

    // 通知后端标记该会话所有消息为已读
    if (conversationId != null && !SignalProtocolService().identityReadOnly) {
      // 接连清几个会话时要等全部上报完，刷新拿到的才是新的
      _marking = Future.wait(
          [_marking, _messageService.markConversationRead(conversationId!)]);
    }
    return conversationId != null;
  }
}

/// 自己发出的私聊消息，服务器已经收下：更新会话预览，打开着的聊天页加上这一条。
/// 发送的页面可能已经关了，所以从 [container] 里取。
void showSentPrivateMessage(ProviderContainer container, Message message,
    {required int contactUserId, required int? conversationId}) {
  if (container.exists(conversationsProvider)) {
    container
        .read(conversationsProvider.notifier)
        .onMessageSent(message, contactUserId: contactUserId);
  }
  if (conversationId == null) return;
  final messages = messagesProvider(ChatKey(conversationId, contactUserId));
  if (!container.exists(messages)) return;
  final notifier = container.read(messages.notifier);
  notifier.addMessage(message);
  unawaited(notifier.confirmSent(message));
}

/// 消息列表 Provider 参数
class ChatKey {
  final int conversationId;
  final int contactUserId;

  const ChatKey(this.conversationId, this.contactUserId);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ChatKey &&
          conversationId == other.conversationId &&
          contactUserId == other.contactUserId;

  @override
  int get hashCode => Object.hash(conversationId, contactUserId);
}

/// 消息列表 Provider（按会话 ID + 联系人 ID）
final messagesProvider = StateNotifierProvider.autoDispose.family<MessagesNotifier,
    AsyncValue<List<Message>>, ChatKey>((ref, key) {
  return MessagesNotifier(
      ref.watch(messageServiceProvider), key.conversationId, key.contactUserId,
      sync: ref.watch(syncCoordinatorProvider));
});

class MessagesNotifier extends StateNotifier<AsyncValue<List<Message>>> {
  final MessageService _messageService;
  final int conversationId;
  final int contactUserId;
  final MessageCacheService _cache;
  final SyncCoordinator _sync;
  static const _rules = PrivateMessageRules();

  /// 打开期间这个会话的列表归本类管，同步的结果都经过它。
  late final LiveMessages<Message> _live = LiveMessages(
    current: () => state.valueOrNull ?? const [],
    replace: _replaceFromSync,
  );

  late final StreamSubscription<int> _keyChanges;

  MessagesNotifier(this._messageService, this.conversationId, this.contactUserId,
      {SyncCoordinator? sync})
      : _sync = sync ?? SyncCoordinator(),
        _cache = MessageCacheService(
            account: (sync ?? SyncCoordinator()).currentAccount()?.prefix),
        super(const AsyncValue.loading()) {
    // 公钥记录变化后（例如用户确认了新密钥），原来解不开的消息可能能解开了
    _keyChanges = _messageService.contactKeyChanges
        .where((id) => id == contactUserId)
        .listen((_) => _retryUndecrypted());
    _loadWithCache();
  }

  @override
  void dispose() {
    _keyChanges.cancel();
    _sync.detach(_live);
    historyStart.dispose();
    _historyRetry?.cancel();
    super.dispose();
  }

  static String _messageId(Message m) =>
      m.messageKey.isNotEmpty ? m.messageKey : 'id_${m.id}';

  /// 自己刚发出的 v3 消息已加入列表：登记服务端 ID，并记下 mid。
  Future<void> confirmSent(Message message) async {
    if (!SignalProtocolService.isV3(message.encryptedContent)) return;
    _applyDecrypted({_messageId(message): await _redecrypt(message)});
  }

  /// 是重放的返回 null。
  Future<Message?> _redecrypt(Message message) async {
    try {
      return await _messageService.redecryptLocally(message, contactUserId);
    } on DuplicateMessageException {
      return null;
    }
  }

  /// 重试没有解开、或密钥未确认的消息。只用本机的钥，不联网。
  Future<void> _retryUndecrypted() async {
    if (!mounted) return; // 本机缓存还没读完，聊天页就关了
    final current = state;
    if (current is! AsyncData<List<Message>>) return;
    final updated = <String, Message?>{};
    await const MessageIdLedger().batch(() async {
      for (final m in current.value) {
        if (m.decryptedContent != null && !m.unconfirmedKey) continue;
        final result = await _redecrypt(m);
        if (result == null ||
            result.decryptedContent != m.decryptedContent ||
            result.unconfirmedKey != m.unconfirmedKey) {
          updated[_messageId(m)] = result;
        }
      }
    });
    _applyDecrypted(updated);
  }

  /// 用户主动查看用未确认的密钥加密的消息。内容只留在内存里，一直带标记。
  Future<void> viewUnconfirmed(Message message) async {
    final result =
        await _messageService.viewWithUnconfirmedKey(message, contactUserId);
    _applyDecrypted({_messageId(message): result});
  }

  /// 换成 [updated] 里的结果；值为 null 的是重放，移除。
  void _applyDecrypted(Map<String, Message?> updated) {
    final live = state;
    if (!mounted || updated.isEmpty || live is! AsyncData<List<Message>>) {
      return;
    }
    final messages = MessageService.dedupe([
      for (final m in live.value)
        if (!updated.containsKey(_messageId(m)))
          m
        else if (updated[_messageId(m)] case final d?)
          m.copyWith(
            decryptedContent: d.decryptedContent,
            unconfirmedKey: d.unconfirmedKey,
            mid: d.mid,
          ),
    ]);
    state = AsyncValue.data(messages);
    _persistToCache(messages);
  }

  Future<void> _loadWithCache() async {
    try {
      await _cache.loadChat(conversationId, (cached) {
        if (!mounted) return;
        if (cached.isNotEmpty) {
          state = AsyncValue.data(
              _rules.merge(const [], cached.map(Message.fromJson)));
        }
        _sync.attachPrivate(conversationId, contactUserId, _live);
      });
    } catch (e) {
      debugPrint('读取私聊缓存异常: $e');
      if (!mounted) return;
      _sync.attachPrivate(conversationId, contactUserId, _live);
    }
    try {
      await _retryUndecrypted();
      await loadMessages();
    } finally {
      _firstSync.complete();
    }
  }

  /// 收到对方的已读回执：把我发出、尚未已读、且服务端 ID 不大于 [maxReadId] 的消息标为已读。
  /// 按 ID 而不按时间判断：同一秒内刚发出、对方还没读的消息不会被误标。
  void markMineRead({required int maxReadId, required int readAt}) {
    final current = state;
    if (current is! AsyncData<List<Message>>) return;
    var changed = false;
    final updated = current.value.map((m) {
      if (!_isUnreadMine(m) || m.id > maxReadId) return m;
      changed = true;
      return m.copyWith(readAt: readAt);
    }).toList();
    if (!changed) return;
    state = AsyncValue.data(updated);
    _persistToCache(updated);
  }

  bool _isUnreadMine(Message m) =>
      m.senderUserId != contactUserId && m.readAt == null;

  /// 写盘失败要抛出去，同步才不会推进游标。
  Future<void> _replaceFromSync(List<Message> messages) {
    state = AsyncValue.data(messages);
    return _cache.updateChatMessages(
        conversationId, (_) => [for (final m in messages) m.toJson()]);
  }

  /// 列表里有没有这条消息。推送被判为重放、列表里却没有时要补拉。
  bool contains({required String messageKey, int? messageId}) =>
      (state.valueOrNull ?? const []).any((m) =>
          (messageKey.isNotEmpty && m.messageKey == messageKey) ||
          (messageId != null && m.id == messageId));

  void _persistToCache(List<Message> messages) {
    final jsonList = messages.map((m) => m.toJson()).toList();
    _cache.saveChatMessages(conversationId, jsonList);
  }

  /// 增量同步并对账。已有列表时失败只记日志，列表不变。
  Future<void> loadMessages() async {
    if (!mounted) return;
    if (state is AsyncError) state = const AsyncValue.loading();
    try {
      await _sync.syncPrivate(conversationId, contactUserId, reconcile: true);
      if (mounted && state is! AsyncData) state = const AsyncValue.data([]);
    } on SyncUnavailableException {
      // 身份只读或待授权：只看本机历史
      if (mounted && state is! AsyncData) state = const AsyncValue.data([]);
    } catch (e, stack) {
      debugPrint('同步私聊消息失败: $e');
      if (mounted && state is! AsyncData) state = AsyncValue.error(e, stack);
    }
  }

  bool _loadingMore = false;

  final _firstSync = Completer<void>();

  /// 打开后的第一次同步结束，不论成败。在这之前不往前翻：翻页和同步排同一个队，
  /// 先翻页会让新消息晚到。
  Future<void> get firstSync => _firstSync.future;

  /// 翻页失败后隔这么久才能再试，否则断网时布局每变一次就请求一次。
  static const historyRetryDelay = Duration(seconds: 5);
  Timer? _historyRetry;

  /// 服务器确认过没有比它更早的消息的那条 id，没确认过为 null。
  final historyStart = ValueNotifier<int?>(null);

  static int? _oldestId(List<Message> messages) {
    int? oldest;
    for (final m in messages) {
      final id = serverMessageId(m.id);
      if (id != null && (oldest == null || id < oldest)) oldest = id;
    }
    return oldest;
  }

  /// [messages] 是否已经到最早处。重建缓存后列表可能变短，所以要和当时的 id 比。
  bool reachedStart(List<Message> messages) {
    final start = historyStart.value, oldest = _oldestId(messages);
    return start != null && oldest != null && oldest <= start;
  }

  /// 翻页和同步排队执行，合并进当时的列表，失败时保留原列表。
  /// 返回有没有翻到更早的消息。[retryNow] 不等 [historyRetryDelay]。
  Future<bool> loadMore({bool retryNow = false}) async {
    if (!_firstSync.isCompleted) return false;
    if (retryNow) _historyRetry?.cancel();
    if (_historyRetry?.isActive ?? false) return false;
    if (_loadingMore || state is! AsyncData<List<Message>>) return false;
    if (reachedStart(_live.current())) return false;
    _loadingMore = true;
    var loaded = false;
    try {
      await _sync.runExclusive(privateCursorKey(conversationId), () async {
        if (!mounted) return;
        final oldest = _oldestId(_live.current());
        if (oldest == null) return;
        final older = await _messageService.getMessages(
          conversationId: conversationId,
          contactUserId: contactUserId,
          beforeMessageId: oldest,
        );
        if (!mounted) return;
        if (older.isEmpty) {
          historyStart.value = oldest;
          return;
        }
        final merged = _rules.merge(_live.current(), older);
        state = AsyncValue.data(merged);
        _persistToCache(merged);
        loaded = (_oldestId(merged) ?? oldest) < oldest;
      });
    } catch (e) {
      debugPrint('加载更早的私聊消息失败: $e');
      if (mounted) _historyRetry = Timer(historyRetryDelay, () {});
    } finally {
      _loadingMore = false;
    }
    return loaded;
  }

  void addMessage(Message message) {
    final currentState = state;
    if (currentState is AsyncData<List<Message>>) {
      final existing = currentState.value;
      if (contains(
          messageKey: message.messageKey,
          messageId: serverMessageId(message.id))) {
        return;
      }
      final updated = _rules.merge(existing, [message]);
      state = AsyncValue.data(updated);
      _persistToCache(updated);
    }
  }

  void removeMessage(int messageId, {String? messageKey}) {
    final currentState = state;
    if (currentState is AsyncData<List<Message>>) {
      final updated = currentState.value
          .where((m) =>
              m.id != messageId &&
              (messageKey == null ||
                  messageKey.isEmpty ||
                  m.messageKey != messageKey))
          .toList();
      state = AsyncValue.data(updated);
      _persistToCache(updated);
    }
  }
}
