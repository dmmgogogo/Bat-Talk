// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import 'legacy_message_cache.dart';
import 'local_store.dart';
import 'message_cache_service.dart';

/// 聊天的本机状态（置顶消息、「仅为我删除」的记录、会话置顶和归档、群归档）的键，带环境和账号前缀：
/// 同一台手机先后登录互相聊天的两个账号，会话 id 是相同的。
///
/// 同一个 box 里群聊和表情面板的键本来就带用户 id，不经过这里。
class ChatLocalState {
  /// [account] 默认当前账号，创建时取定；没有登录时 [key] 和 [open] 抛 [StateError]。
  ChatLocalState({String? account})
      : this._(account ?? MessageCacheService.currentAccount);
  ChatLocalState._(this._account)
      : _revision = MessageCacheService.revisionOf(_account);

  static const String boxName = 'chat_local_state';
  static const String _hidden = 'hidden_msgs_';
  static const String _legacyPinnedMessage = 'pinned_msg_';

  final String? _account;
  final int _revision;

  String key(String name) =>
      '${_account ?? (throw StateError('没有登录，不能读写聊天的本机状态'))}$name';

  String get pinnedConversations => key('pinned_conversations');
  String get archivedConversations => key('archived_conversations');
  String get archivedGroups => key('archived_groups');

  /// 手动标记为未读的私聊（联系人 id）和群。
  String get unreadMarkChats => key('unread_mark_chats');
  String get unreadMarkGroups => key('unread_mark_groups');

  /// [chat] 是 `conv_<会话 id>`，还没有会话时是 `contact_<联系人 id>`。
  String pinnedMessage(String chat) => key('pinned_msg_$chat');
  String hiddenMessages(String chat) => key('$_hidden$chat');

  /// 保存 [chat] 的置顶消息，null 表示取消置顶。里面有明文，创建之后已经退出登录的不写。
  Future<void> savePinnedMessage(String chat, Map<String, Object?>? message) async {
    final box = await open();
    if (_revision != MessageCacheService.revisionOf(_account)) return;
    message == null
        ? await box.delete(pinnedMessage(chat))
        : await box.put(pinnedMessage(chat), message);
  }

  /// 没发完的照片名单，见 photo_outbox_store.dart。
  String get unsentPhotos => key('unsent_photos');

  /// 创建之后已经退出登录的不写。
  Future<void> saveUnsentPhotos(List<Map<String, Object?>> photos) async {
    final box = await open();
    if (_revision != MessageCacheService.revisionOf(_account)) return;
    photos.isEmpty
        ? await box.delete(unsentPhotos)
        : await box.put(unsentPhotos, photos);
  }

  /// 删掉全部置顶消息和没发完的照片名单，并压缩文件：Hive 的删除只追加一条记录，明文还留在文件里。
  Future<void> clearPinned() async {
    final box = await open();
    final prefix = key('pinned_msg_');
    await box.deleteAll([
      for (final k in box.keys)
        if (k is String && (k.startsWith(prefix) || k == unsentPhotos)) k
    ]);
    await box.compact();
  }

  /// 打开 box，并处理升级前不分账号的旧数据：「仅为我删除」的记录、会话置顶和归档，能确证是
  /// 当前账号的才归它，其余的留着等主人登录；置顶消息里有明文，直接删。
  Future<Box> open() async {
    key('');
    final box = await LocalStore.openBox(boxName);
    // 认不出的留在 box 里，同一次运行不重复认
    final checked = _checked[box] ??= {};
    if (checked.contains(_account)) return box;
    try {
      await box.deleteAll([
        for (final k in box.keys)
          if (k is String && k.startsWith(_legacyPinnedMessage)) k
      ]);
      await _claimLegacy(box);
      checked.add(_account!);
    } catch (e) {
      debugPrint('处理旧的聊天本机状态失败，下次再试: ${e.runtimeType}');
    }
    return box;
  }

  static final _checked = Expando<Set<String>>();
  static const _legacyLists = ['pinned_conversations', 'archived_conversations'];

  Future<void> _claimLegacy(Box box) async {
    final hidden = [
      for (final k in box.keys)
        if (k is String && k.startsWith(_hidden)) k
    ];
    final ids = {
      for (final name in _legacyLists)
        if (box.get(name) case final List old) ...old.map((id) => '$id'),
      for (final k in hidden)
        if (k.startsWith('${_hidden}conv_'))
          k.substring('${_hidden}conv_'.length),
    };
    if (ids.isEmpty && hidden.isEmpty) return;

    final others = _otherAccounts();
    final all = others.isEmpty;
    final mine = {
      for (final id in ids)
        if (all || await _isMine(id, others)) id
    };
    // 从这里起每个键的读和写之间没有 await：同时打开的几处不会互相盖掉
    for (final name in _legacyLists) {
      if (box.get(name) case final List old) {
        await _move(box, name, [
          for (final id in old)
            if (mine.contains('$id')) id
        ], [
          for (final id in old)
            if (!mine.contains('$id')) id
        ]);
      }
    }
    for (final k in hidden) {
      // 还没有会话的（contact_）看不出是谁的
      final claimed =
          all || mine.contains(k.substring(_hidden.length).split('conv_').last);
      if (box.get(k) case final List old when claimed) {
        await _move(box, k, old, const []);
      }
    }
  }

  Future<void> _move(Box box, String name, List claimed, List rest) =>
      Future.wait([
        if (claimed.isNotEmpty)
          box.put(
              key(name),
              {
                ...claimed,
                if (box.get(key(name)) case final List current) ...current,
              }.toList()),
        rest.isEmpty ? box.delete(name) : box.put(name, rest),
      ]);

  /// 这台手机上登录过的其他账号的前缀和身份公钥指纹。手机上密钥永不删除，只有一个账号就全是它的。
  Map<String, Set<String>> _otherAccounts() {
    final prefix = RegExp(r'^(?:prod|dev)_u\d+_');
    final others = <String, Set<String>>{};
    for (final name in [AppConfig.keysBox, AppConfig.sessionsBox]) {
      for (final k in Hive.box(name).keys) {
        final account = k is String ? prefix.stringMatch(k) : null;
        if (account == null || account == _account) continue;
        others[account] ??= LegacyMessageCache.fingerprintsOf(account);
      }
    }
    return others;
  }

  /// 会话 [id] 有当前账号的消息缓存，它就在这个会话里；规则见 [LegacyMessageCache]。
  /// 对方也在这台手机上登录过的，两个账号的会话 id 相同，看不出是谁置顶的，不认。
  Future<bool> _isMine(String id, Map<String, Set<String>> others) async {
    final conversation = int.tryParse(id);
    if (conversation == null ||
        !await Hive.boxExists('chat_msg_$_account$id')) {
      return false;
    }
    final messages = await MessageCacheService(account: _account)
        .getChatMessages(conversation);
    return messages.isNotEmpty &&
        !messages.any((m) => others.entries.any((other) =>
            other.key.endsWith('_u${m['sender_user_id']}_') ||
            LegacyMessageCache.sealedWith(
                other.value, m['encrypted_content'])));
  }
}
