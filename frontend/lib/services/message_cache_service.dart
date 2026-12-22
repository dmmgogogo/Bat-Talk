import 'package:hive/hive.dart';
import 'package:flutter/foundation.dart';

/// 消息本地缓存服务（基于 Hive）
///
/// 为私聊和群聊提供本地消息持久化，支持：
/// - 读取缓存实现秒开（不再等 loading）
/// - 写入新消息到本地
/// - 同步时原子地修改（增量同步的游标见 services/sync）
class MessageCacheService {
  static final MessageCacheService _instance = MessageCacheService._internal();
  factory MessageCacheService() => _instance;
  MessageCacheService._internal();

  static const int _maxCachedMessages = 200;

  /// 私聊 box name
  static String _chatBoxName(int conversationId) => 'chat_msg_$conversationId';

  /// 群聊 box name
  static String _groupBoxName(int groupId) => 'group_msg_$groupId';

  /// 打开或获取 box（懒加载）
  Future<Box> _openBox(String name) async {
    if (Hive.isBoxOpen(name)) {
      return Hive.box(name);
    }
    return await Hive.openBox(name);
  }

  static List<Map<String, dynamic>> _decode(Box box) {
    try {
      return [
        for (final m in box.get('messages') as List? ?? const [])
          Map<String, dynamic>.from(m as Map)
      ];
    } catch (e) {
      debugPrint('消息缓存损坏，按空处理: $e');
      return [];
    }
  }

  /// 读出缓存交给 [onLoaded]，读取和回调之间没有 await：
  /// 聊天页在回调里接管这个会话，中间不会漏掉别处对缓存的修改。
  Future<void> loadChat(int conversationId,
          void Function(List<Map<String, dynamic>>) onLoaded) async =>
      onLoaded(_decode(await _openBox(_chatBoxName(conversationId))));

  /// 同 [loadChat]，群聊用。
  Future<void> loadGroup(
          int groupId, void Function(List<Map<String, dynamic>>) onLoaded) async =>
      onLoaded(_decode(await _openBox(_groupBoxName(groupId))));

  /// 修改私聊缓存，写盘失败抛异常（同步要等写成功才能推进游标）。
  /// [change] 返回 null 表示不写。读取、[change]、写入之间没有 await。
  Future<void> updateChatMessages(
          int conversationId,
          List<Map<String, dynamic>>? Function(List<Map<String, dynamic>>)
              change) =>
      _update(_chatBoxName(conversationId), change);

  /// 同 [updateChatMessages]，群聊用。
  Future<void> updateGroupMessages(
          int groupId,
          List<Map<String, dynamic>>? Function(List<Map<String, dynamic>>)
              change) =>
      _update(_groupBoxName(groupId), change);

  Future<void> _update(
      String name,
      List<Map<String, dynamic>>? Function(List<Map<String, dynamic>>)
          change) async {
    final box = await _openBox(name);
    final current = _decode(box);
    final messages = change(current);
    if (messages == null || (messages.isEmpty && current.isEmpty)) return;
    await box.put('messages', messages.take(_maxCachedMessages).toList());
  }

  /// 清空群聊本地缓存
  Future<void> clearGroupMessages(int groupId) async {
    final box = await _openBox(_groupBoxName(groupId));
    await box.delete('messages');
  }

  // ==================== 私聊 ====================

  /// 读取私聊缓存消息（返回 JSON list，newest first）
  Future<List<Map<String, dynamic>>> getChatMessages(int conversationId) async {
    try {
      final box = await _openBox(_chatBoxName(conversationId));
      final raw = box.get('messages');
      if (raw == null) return [];
      return (raw as List).cast<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    } catch (e) {
      debugPrint('读取私聊缓存失败: $e');
      return [];
    }
  }

  /// 写入私聊缓存消息（整体替换，已按 newest first 排序）
  Future<void> saveChatMessages(int conversationId, List<Map<String, dynamic>> messages) async {
    try {
      final box = await _openBox(_chatBoxName(conversationId));
      final trimmed = messages.length > _maxCachedMessages
          ? messages.sublist(0, _maxCachedMessages)
          : messages;
      await box.put('messages', trimmed);
    } catch (e) {
      debugPrint('写入私聊缓存失败: $e');
    }
  }

  /// 清空私聊本地缓存（会话被删除时调用，避免下次进入仍读到旧消息）。
  ///
  /// 只调 deleteBoxFromDisk：它自己会处理 box 已打开的情况。
  /// 手动 open/clear/close 会把别的调用方正拿着的单例 box 关掉，
  /// 导致它们的读写抛 "Box has already been closed" 并被静默吞掉。
  Future<void> clearChatMessages(int conversationId) async {
    try {
      await Hive.deleteBoxFromDisk(_chatBoxName(conversationId));
    } catch (e) {
      debugPrint('清空私聊缓存失败: $e');
    }
    // 置顶消息以明文存在聊天页的本机状态里（见 ChatScreen._pinnedKey），
    // 会话被删时一并清掉，否则会话回来后置顶横幅还显示已删内容。
    // 逐条「仅为我删除」的隐藏记录（hidden_msgs_conv_*）不在这里清：它按 messageKey 过滤，
    // 对方之后发来的新消息 key 都不同，留着不会误藏；删除对话本身也不需要动它。
    try {
      final box = await _openBox('chat_local_state');
      await box.delete('pinned_msg_conv_$conversationId');
    } catch (e) {
      debugPrint('清理会话本机状态失败: $e');
    }
  }

  // ==================== 群聊 ====================

  /// 读取群聊缓存消息（返回 JSON list，newest first）
  Future<List<Map<String, dynamic>>> getGroupMessages(int groupId) async {
    try {
      final box = await _openBox(_groupBoxName(groupId));
      final raw = box.get('messages');
      if (raw == null) return [];
      return (raw as List).cast<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    } catch (e) {
      debugPrint('读取群聊缓存失败: $e');
      return [];
    }
  }

  /// 写入群聊缓存消息（整体替换，已按 newest first 排序）
  Future<void> saveGroupMessages(int groupId, List<Map<String, dynamic>> messages) async {
    try {
      final box = await _openBox(_groupBoxName(groupId));
      final trimmed = messages.length > _maxCachedMessages
          ? messages.sublist(0, _maxCachedMessages)
          : messages;
      await box.put('messages', trimmed);
    } catch (e) {
      debugPrint('写入群聊缓存失败: $e');
    }
  }

  /// 获取群聊最新消息 ID（导出密钥时按活跃程度排序用，不能当同步游标）
  Future<int?> getGroupLatestMessageId(int groupId) async {
    final messages = await getGroupMessages(groupId);
    if (messages.isEmpty) return null;
    return messages.first['id'] as int?;
  }
}
