import 'dart:async';
import 'dart:io';

import 'package:hive/hive.dart';
import 'package:flutter/foundation.dart';

import '../config/app_config.dart';
import 'chat_local_state.dart';
import 'local_store.dart';
import 'signal_protocol_service.dart';

/// 消息本地缓存服务（基于 Hive）
///
/// 为私聊和群聊提供本地消息持久化，支持：
/// - 读取缓存实现秒开（不再等 loading）
/// - 写入新消息到本地
/// - 同步时原子地修改（增量同步的游标见 services/sync）
///
/// 每个账号各存一份：同一台手机先后登录互相聊天的两个账号，会话 id 是相同的。
/// 账号在创建时取定，之后切换账号，手里的实例也不会写到新账号里。
class MessageCacheService {
  /// [account] 是环境加账号的前缀（如 `prod_u1_`，与游标、密钥相同），默认当前账号。
  MessageCacheService({String? account})
      : this._(account ?? currentAccount);
  MessageCacheService._(this._account) : _revision = _revisions[_account] ?? 0;

  final String? _account;

  /// 账号的缓存被清掉过几次。退出时还开着的聊天页手里是旧实例，不能再把明文写回来。
  static final Map<String?, int> _revisions = {};
  final int _revision;
  bool get _revoked => _revision != revisionOf(_account);

  /// [account] 被 [revoke] 过几次。
  static int revisionOf(String? account) => _revisions[account] ?? 0;

  /// 作废 [account] 现有的全部实例，之后它们只能读不能写。
  static void revoke(String account) {
    _revisions[account] = (_revisions[account] ?? 0) + 1;
    _chatChanges.add((account: account, conversationId: null));
  }

  /// 用户 [userId] 的前缀，与 [SignalProtocolService.keyStoragePrefix] 相同。
  static String accountPrefix(int userId) =>
      '${AppConfig.isProduction ? 'prod' : 'dev'}_u${userId}_';

  /// 当前账号的前缀，没有登录时为 null。
  static String? get currentAccount {
    final signal = SignalProtocolService();
    return signal.currentUserId == null
        ? debugAccount
        : signal.keyStoragePrefix;
  }

  /// 测试里没有初始化加密服务时用的账号。
  @visibleForTesting
  static String? debugAccount;

  String get _prefix =>
      _account ?? (throw StateError('没有登录，不能读写消息缓存'));

  static const int _maxCachedMessages = 200;

  static final _groupChanges =
      StreamController<({String account, int groupId})>.broadcast();

  /// 某个群的缓存写过了，群列表据此更新最后一条消息。
  static Stream<({String account, int groupId})> get groupChanges =>
      _groupChanges.stream;

  void _groupChanged(int groupId) {
    if (_account case final account?) {
      _groupChanges.add((account: account, groupId: groupId));
    }
  }

  static final _chatChanges =
      StreamController<({String account, int? conversationId})>.broadcast();

  /// 某个私聊会话的缓存写过或删掉了，通话记录据此更新。
  /// conversationId 为 null 表示这个账号的缓存整个作废（退出登录、被移除）。
  static Stream<({String account, int? conversationId})> get chatChanges =>
      _chatChanges.stream;

  void _chatChanged(int conversationId) {
    if (_account case final account?) {
      _chatChanges.add((account: account, conversationId: conversationId));
    }
  }

  /// 私聊 box name
  String _chatBox(int conversationId) => 'chat_msg_$_prefix$conversationId';

  /// 群聊 box name
  String _groupBox(int groupId) => 'group_msg_$_prefix$groupId';

  static const String _legacyRemovedKey = 'legacy_message_cache_removed';
  static final RegExp _legacyFile =
      RegExp(r'^((?:chat|group)_msg_)(\d+)\.(hive|hivec|lock)$');

  /// 处理旧版不分账号的缓存文件，只做一次；没做完的下次启动再做。不抛异常。
  /// 要在使用缓存之前做完。
  ///
  /// 还登录着的升级上来的账号（[account]）：改名归到它名下。身份在别处重置过、停在换机询问页的，
  /// 换证后从服务器拉不到历史，本机这份是唯一能看的；正常的同步一次就整体换成服务器的。
  /// 没有登录着的就删掉，不知道该归谁。
  static Future<void> adoptLegacyBoxes({String? account}) async {
    if (kIsWeb) return;
    try {
      final settings = Hive.box(AppConfig.settingsBox);
      final path = settings.path;
      if (path == null || settings.get(_legacyRemovedKey) == true) return;
      var failed = false;
      await for (final file in File(path).parent.list()) {
        final match = _legacyFile.firstMatch(file.uri.pathSegments.last);
        if (file is! File || match == null) continue;
        try {
          final target = File(
              '${file.parent.path}/${match[1]}$account${match[2]}.${match[3]}');
          if (account == null || match[3] == 'lock' || await target.exists()) {
            await file.delete();
          } else {
            await file.rename(target.path);
          }
        } catch (e) {
          failed = true;
          debugPrint('处理旧消息缓存失败: $e');
        }
      }
      if (!failed) await settings.put(_legacyRemovedKey, true);
    } catch (e) {
      debugPrint('处理旧消息缓存失败: $e');
    }
  }

  /// 删掉 [account] 的全部消息缓存。有删不掉的，删完其余的再抛异常。
  /// 游标要先清，见 LocalContentCleaner。
  /// [stopped] 返回 true 时停下。
  static Future<void> deleteAll(String account, bool Function() stopped) async {
    final path = Hive.box(AppConfig.settingsBox).path;
    if (path == null) return; // Web 没有文件
    final file = RegExp(
        '^((?:chat|group)_msg_${RegExp.escape(account)}\\d+)\\.(?:hive|hivec|lock)\$');
    final names = {
      await for (final entity in File(path).parent.list())
        if (file.firstMatch(entity.uri.pathSegments.last)?.group(1)
            case final name?)
          name
    };
    Object? error;
    for (final name in names) {
      if (stopped()) return;
      try {
        await deleteBox(name);
      } catch (e) {
        error = e;
      }
    }
    if (error != null) throw error;
  }

  /// 读通话记录以外打开过的 box，一直开着；只为读通话记录打开的读完就关。
  static final _kept = <String>{};

  /// 正在读通话记录（从打开到关闭完成）或正在删除的 box。
  static final _busy = <String, Future<void>>{};

  /// 独占 [name]。Hive 关闭途中取到的 box 不能用，这时重新打开或删除会和它争同一个文件。
  static Future<T> _exclusive<T>(
      String name, Future<T> Function() action) async {
    // 等完要马上占住，中间不能有 await
    while (_busy[name] != null) {
      await _busy[name];
    }
    final done = Completer<void>();
    _busy[name] = done.future;
    try {
      return await action();
    } finally {
      _busy.remove(name);
      done.complete();
    }
  }

  /// 从磁盘删掉一个消息缓存 box。
  static Future<void> deleteBox(String name) =>
      _exclusive(name, () => Hive.deleteBoxFromDisk(name));

  /// 打开或获取 box（懒加载）
  Future<Box> _openBox(String name) async {
    _kept.add(name); // 在第一个 await 之前，正在读通话记录的看到就不关了
    while (_busy[name] != null) {
      await _busy[name];
    }
    if (Hive.isBoxOpen(name)) {
      return Hive.box(name);
    }
    return await LocalStore.openBox(name);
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
      onLoaded(_decode(await _openBox(_chatBox(conversationId))));

  /// 同 [loadChat]，群聊用。
  Future<void> loadGroup(
          int groupId, void Function(List<Map<String, dynamic>>) onLoaded) async =>
      onLoaded(_decode(await _openBox(_groupBox(groupId))));

  /// 修改私聊缓存，写盘失败抛异常（同步要等写成功才能推进游标）。
  /// [change] 返回 null 表示不写。读取、[change]、写入之间没有 await。
  Future<void> updateChatMessages(
          int conversationId,
          List<Map<String, dynamic>>? Function(List<Map<String, dynamic>>)
              change) async {
    if (await _update(_chatBox(conversationId), change)) {
      _chatChanged(conversationId);
    }
  }

  /// 同 [updateChatMessages]，群聊用。
  Future<void> updateGroupMessages(
          int groupId,
          List<Map<String, dynamic>>? Function(List<Map<String, dynamic>>)
              change) async {
    if (await _update(_groupBox(groupId), change)) _groupChanged(groupId);
  }

  /// 返回有没有写。
  Future<bool> _update(
      String name,
      List<Map<String, dynamic>>? Function(List<Map<String, dynamic>>)
          change) async {
    final box = await _openBox(name);
    if (_revoked) throw StateError('已退出登录，不能写消息缓存');
    final current = _decode(box);
    final messages = change(current);
    if (messages == null || (messages.isEmpty && current.isEmpty)) return false;
    await box.put('messages', messages.take(_maxCachedMessages).toList());
    return true;
  }

  /// 清空群聊本地缓存，只留下本机插入的系统通知（负数 id）：服务器没有，清了拉不回来
  Future<void> clearGroupMessages(int groupId) => updateGroupMessages(
      groupId,
      (current) => [
            for (final m in current)
              if (m['id'] case final int id when id < 0) m
          ]);

  // ==================== 私聊 ====================

  /// 读取私聊缓存消息（返回 JSON list，newest first）
  Future<List<Map<String, dynamic>>> getChatMessages(int conversationId) async {
    try {
      final box = await _openBox(_chatBox(conversationId));
      final raw = box.get('messages');
      if (raw == null) return [];
      return (raw as List).cast<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
    } catch (e) {
      debugPrint('读取私聊缓存失败: $e');
      return [];
    }
  }

  /// 本机有缓存的私聊会话。会话列表只取第一页，更早的会话也可能有缓存。
  Future<Set<int>> cachedChatIds() => _cachedIds('chat');

  /// 本机有缓存的群。
  Future<Set<int>> cachedGroupIds() => _cachedIds('group');

  /// 待授权、拉不到会话列表时，从缓存里列出能看的私聊，最近的在前。
  /// 对方是从消息的发送者看出来的，全是自己发的看不出来，不列。
  Future<List<({int id, int contactId, int lastAt})>> cachedChats(
      int myUserId) async {
    final chats = <({int id, int contactId, int lastAt})>[];
    for (final id in await cachedChatIds()) {
      int? contactId;
      var lastAt = 0;
      for (final m in await getChatMessages(id)) {
        final sender = m['sender_user_id'], sentAt = m['sent_at'];
        if (sender is int && sender > 0 && sender != myUserId) {
          contactId ??= sender;
        }
        if (sentAt is int && sentAt > lastAt) lastAt = sentAt;
      }
      if (contactId != null) {
        chats.add((id: id, contactId: contactId, lastAt: lastAt));
      }
    }
    return chats..sort((a, b) => b.lastAt.compareTo(a.lastAt));
  }

  Future<Set<int>> _cachedIds(String kind) async {
    final path = Hive.box(AppConfig.settingsBox).path;
    if (path == null) return {}; // Web 没有文件
    final file =
        RegExp('^${kind}_msg_${RegExp.escape(_prefix)}(\\d+)\\.hivec?\$');
    return {
      await for (final entity in File(path).parent.list())
        if (file.firstMatch(entity.uri.pathSegments.last)?.group(1)
            case final id?)
          int.parse(id)
    };
  }

  /// 只取缓存里的通话记录，其他消息不解析；没有缓存时不创建。
  /// contactId 是从消息的发送者看出来的对方，全是 [myUserId] 发的时为 null。
  Future<({List<Map<String, dynamic>> calls, int? contactId})> loadChatCalls(
      int conversationId, int myUserId) async {
    final name = _chatBox(conversationId);
    return _exclusive(name, () async {
      final calls = <Map<String, dynamic>>[];
      int? contactId;
      final wasOpen = Hive.isBoxOpen(name);
      // 作废之后文件正在删，不能再打开
      if (!wasOpen && (_revoked || !await Hive.boxExists(name))) {
        return (calls: calls, contactId: null);
      }
      final box = await LocalStore.openBox(name);
      try {
        for (final m in box.get('messages') as List? ?? const []) {
          if (m is! Map) continue;
          final sender = m['sender_user_id'];
          if (sender is int && sender > 0 && sender != myUserId) {
            contactId ??= sender;
          }
          if (m['message_type'] == AppConfig.messageTypeCall) {
            calls.add(Map<String, dynamic>.from(m));
          }
        }
      } finally {
        // 每个打开的 box 占三个文件句柄，还把全部消息留在内存里
        if (!wasOpen && !_kept.contains(name)) await box.close();
      }
      return (calls: calls, contactId: contactId);
    });
  }

  /// 写入私聊缓存消息（整体替换，已按 newest first 排序）
  Future<void> saveChatMessages(int conversationId, List<Map<String, dynamic>> messages) async {
    try {
      final box = await _openBox(_chatBox(conversationId));
      if (_revoked) return;
      final trimmed = messages.length > _maxCachedMessages
          ? messages.sublist(0, _maxCachedMessages)
          : messages;
      await box.put('messages', trimmed);
    } catch (e) {
      debugPrint('写入私聊缓存失败: $e');
    }
    _chatChanged(conversationId);
  }

  /// 清空私聊本地缓存（会话被删除时调用，避免下次进入仍读到旧消息）。
  ///
  /// 只调 [deleteBox]：它自己会处理 box 已打开的情况。
  /// 手动 open/clear/close 会把别的调用方正拿着的单例 box 关掉，
  /// 导致它们的读写抛 "Box has already been closed" 并被静默吞掉。
  Future<void> clearChatMessages(int conversationId) async {
    try {
      await deleteBox(_chatBox(conversationId));
    } catch (e) {
      debugPrint('清空私聊缓存失败: $e');
    }
    _chatChanged(conversationId);
    // 置顶消息以明文存在聊天页的本机状态里（见 ChatScreen._pinnedKey），
    // 会话被删时一并清掉，否则会话回来后置顶横幅还显示已删内容。
    // 逐条「仅为我删除」的隐藏记录（hidden_msgs_conv_*）不在这里清：它按 messageKey 过滤，
    // 对方之后发来的新消息 key 都不同，留着不会误藏；删除对话本身也不需要动它。
    try {
      final local = ChatLocalState(account: _prefix);
      await (await local.open())
          .delete(local.pinnedMessage('conv_$conversationId'));
    } catch (e) {
      debugPrint('清理会话本机状态失败: $e');
    }
  }

  // ==================== 群聊 ====================

  /// 读取群聊缓存消息（返回 JSON list，newest first）
  Future<List<Map<String, dynamic>>> getGroupMessages(int groupId) async {
    try {
      final box = await _openBox(_groupBox(groupId));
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
      final box = await _openBox(_groupBox(groupId));
      if (_revoked) return;
      final trimmed = messages.length > _maxCachedMessages
          ? messages.sublist(0, _maxCachedMessages)
          : messages;
      await box.put('messages', trimmed);
    } catch (e) {
      debugPrint('写入群聊缓存失败: $e');
    }
    // 没写成也要通知：清除历史的锚点可能已经变了
    _groupChanged(groupId);
  }

  /// 获取群聊最新消息 ID（导出密钥时按活跃程度排序用，不能当同步游标）
  Future<int?> getGroupLatestMessageId(int groupId) async {
    final messages = await getGroupMessages(groupId);
    if (messages.isEmpty) return null;
    return messages.first['id'] as int?;
  }
}
