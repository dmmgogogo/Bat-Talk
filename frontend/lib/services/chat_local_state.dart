import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';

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

  /// 打开 box，并处理升级前不分账号的旧数据：「仅为我删除」的记录、会话置顶和归档
  /// 归当前账号；置顶消息里有明文，直接删。
  Future<Box> open() async {
    key('');
    final box = await LocalStore.openBox(boxName);
    try {
      final legacy = [
        for (final k in box.keys)
          if (k is String &&
              (k == 'pinned_conversations' ||
                  k == 'archived_conversations' ||
                  k.startsWith(_legacyPinnedMessage) ||
                  k.startsWith(_hidden)))
            k
      ];
      if (legacy.isEmpty) return box;
      await box.putAll({
        for (final k in legacy)
          if (!k.startsWith(_legacyPinnedMessage))
            if (box.get(k) case final List old)
              key(k): {
                ...old,
                if (box.get(key(k)) case final List current) ...current,
              }.toList()
      });
      await box.deleteAll(legacy);
    } catch (e) {
      debugPrint('处理旧的聊天本机状态失败，下次再试: $e');
    }
    return box;
  }
}
