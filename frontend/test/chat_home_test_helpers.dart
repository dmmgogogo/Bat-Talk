// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 聊天列表长按、编辑和切页用例共用的资料：真实的消息、群、密钥服务，只有列表数据是假的，
// 发出去的网络请求全部记下来并当场失败。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/user_profile.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/providers/user_provider.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/utils/exceptions.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'contact_key_test_helpers.dart';
import 'sync_test_helpers.dart';

const kMe = 1;
const kAlice = DetailTarget.chat(7), kBob = DetailTarget.chat(8);
const kLong = DetailTarget.chat(10), kNew = DetailTarget.chat(11);

/// 群 7 和联系人 7 编号相同。群 9 是我建的。
const kHike = DetailTarget.group(7), kMine = DetailTarget.group(9);

final _now = DateTime.now().subtract(const Duration(hours: 2));
int _at(int minutes) =>
    _now.add(Duration(minutes: minutes)).millisecondsSinceEpoch ~/ 1000;

/// 记下全部请求的地址，都不真的发。
class NetworkRecorder extends HttpOverrides {
  final requests = <String>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client(requests);
}

class _Client implements HttpClient {
  _Client(this.requests);
  final List<String> requests;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    requests.add('$method ${url.path}');
    throw const SocketException('测试不联网');
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class HomeData {
  List<Conversation> chats = [
    _chat(7, '林小满', '那我先把车票订了', at: 60, unread: 3),
    _chat(8, '周远', '[文件]', at: 40),
    _chat(10, '许知行', '读后感写好了', at: 30),
    _chat(11, '新认识的朋友', '', at: 5),
  ];
  List<Group> groups = [
    _group(7, '周末登山小队', owner: 5, at: 50, unread: 5),
    _group(9, '读书会', owner: kMe, at: 20),
  ];

  /// 列表接口的调用次数。
  int chatFetches = 0, groupFetches = 0, friendFetches = 0;
  final calls = <String>[];

  /// 设了就等它完成才返回删除、退群的结果。
  Completer<void>? hold;

  /// 从第几次删除起断网，null 表示不断。
  int? offlineFrom;
  int _deletes = 0;

  Future<void> _request() async {
    final n = _deletes++;
    await hold?.future;
    if (offlineFrom != null && n >= offlineFrom!) {
      throw NetworkException('网络错误');
    }
  }

  /// 消息同步的服务器，请求记在 [FakeSyncServer.calls]。
  final sync = FakeSyncServer();

  /// 这些会话的删除会失败。
  final failing = <int>{};
  final failingGroups = <int>{};
}

Conversation _chat(int id, String name, String last,
        {required int at, int unread = 0}) =>
    Conversation(
      id: id,
      contactUserId: id,
      contactUsername: 'user$id',
      contactDisplayName: name,
      lastMessage: last,
      lastMessageType: 1,
      lastActiveAt: _at(at),
      unreadCount: unread,
    );

Group _group(int id, String name,
        {required int owner, required int at, int unread = 0}) =>
    Group(
      id: id,
      groupName: name,
      ownerId: owner,
      memberCount: 6,
      maxMembers: 500,
      isPrivate: false,
      unreadCount: unread,
      createdAt: _now,
      lastMessageAt: _now.add(Duration(minutes: at)),
    );

class _Chats extends ConversationsNotifier {
  _Chats(this.data) : super(MessageService());
  final HomeData data;

  @override
  Future<List<Conversation>> fetchConversations() async {
    data.chatFetches++;
    return [...data.chats];
  }

  Future<void> _delete(String how, int id) async {
    data.calls.add('$how $id');
    await data._request();
    if (data.failing.contains(id)) throw Exception('断网');
    data.chats.removeWhere((c) => c.id == id);
  }

  @override
  Future<void> deleteConversationForBoth(int conversationId) =>
      _delete('both', conversationId);

  @override
  Future<void> clearConversationForMe(int conversationId) =>
      _delete('me', conversationId);
}

class _Groups extends GroupService {
  _Groups(this.data);
  final HomeData data;

  @override
  Future<List<Group>> getUserGroups() async {
    data.groupFetches++;
    return [...data.groups];
  }

  /// 清除记录时问服务器最新一条是哪条。
  @override
  Future<List<GroupMessage>> getGroupMessages(
          {required int groupId,
          int limit = 20,
          int offset = 0,
          int? afterMessageId}) async =>
      [
        GroupMessage(
          id: 56,
          groupId: groupId,
          fromUserId: 6,
          fromUsername: '小棠',
          messageType: 1,
          ciphertext: '',
          messageKey: 'g56',
          isRecalled: false,
          sentAt: _now,
        )
      ];

  @override
  Future<void> leaveGroup(int groupId) async {
    data.calls.add('leave $groupId');
    await data._request();
    if (data.failingGroups.contains(groupId)) throw Exception('断网');
    data.groups.removeWhere((g) => g.id == groupId);
  }

  @override
  Future<void> deleteGroup(int groupId) async =>
      data.calls.add('dissolve $groupId');

  @override
  Future<void> markAllGroupMessagesRead(int groupId) async =>
      data.calls.add('read g$groupId');
}

class _Friends extends FriendService {
  _Friends(this.data);
  final HomeData data;

  @override
  Future<List<Friend>> getFriendList() async {
    data.friendFetches++;
    return [];
  }

  @override
  Future<List<Friend>> getPendingRequests() async => [];
}

class _Profile extends UserProfileNotifier {
  @override
  Future<void> loadProfile() async => state = AsyncValue.data(UserProfile(
      userId: kMe,
      username: 'me',
      nickname: '阿禾',
      avatarUrl: '',
      phoneNumber: '',
      createdAt: 1700000000,
      lastLoginAt: 1700000000));
}

class LocalSet extends LocalGroupSetNotifier {
  LocalSet(super.prefix) : super(userId: kMe);
}

List<Override> homeOverrides(HomeData data) => [
      conversationsProvider.overrideWith((ref) => _Chats(data)),
      groupServiceProvider.overrideWithValue(_Groups(data)),
      friendServiceProvider.overrideWithValue(_Friends(data)),
      userProfileProvider.overrideWith((ref) => _Profile()),
      groupPinProvider.overrideWith((ref) => LocalSet('pinned_groups')),
      groupMuteProvider.overrideWith((ref) => LocalSet('muted_groups')),
      userIdProvider.overrideWithValue(kMe),
      syncCoordinatorProvider.overrideWithValue(SyncCoordinator.test(
          api: data.sync,
          openState: (_) async => MemorySyncState(),
          currentAccount: () => (prefix: prefixOf(kMe), userId: kMe))),
      groupMessagesProvider.overrideWith((ref, id) => GroupMessagesNotifier(
          ref.watch(groupServiceProvider), id,
          currentUserId: () => kMe)),
    ];

const kLongText = '这本书我断断续续读了三个星期。开头几章节奏很慢，讲的都是小镇上的日常：'
    '早市、修船、晒网、雨天。等到中段才发现，那些不起眼的细节全是后来的伏笔。\n\n'
    '最喜欢的一段是主角在灯塔里等了一整夜，天亮时才明白自己等的不是船，而是一个可以留下来的理由。'
    '作者没有把话说满，只写了海面的颜色一点一点变浅。\n\n'
    '如果你最近也觉得事情太多，可以试试每天睡前读十页，不要赶进度。读完我们再约时间聊，'
    '我想听听你怎么看最后那封没有寄出去的信。';

/// 准备本机数据：缓存里的私聊明文、群聊密文和群密钥。
Future<void> seedHome() async {
  mockPlugins();
  MessageCacheService.debugAccount = prefixOf(kMe);
  await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
  for (final name in [
    AppConfig.userBox,
    AppConfig.keysBox,
    AppConfig.sessionsBox,
    'chat_local_state',
    'sync_state',
    'mids_${prefixOf(kMe)}',
    for (final id in [7, 8, 10, 11]) 'chat_msg_${prefixOf(kMe)}$id',
    for (final id in [7, 9]) 'group_msg_${prefixOf(kMe)}$id',
  ]) {
    await openMemoryBox(name);
  }
  final signal = SignalProtocolService();
  await signal.initialize(userId: kMe, deviceId: AppConfig.defaultDeviceId);
  signal.sendV3 = false;
  await signal.saveGroupKey(7, Uint8List(32)..[0] = 9, 1);

  Map<String, dynamic> message(int id, int from, String text, int at,
          {int type = 1, bool read = false}) =>
      {
        'message_id': id,
        'message_key': 'k$id',
        'sender_user_id': from,
        'sender_device_id': 'd',
        'encrypted_content': '',
        'message_type': type,
        'sent_at': _at(at),
        if (read) 'read_at': _at(at),
        'decrypted_content': text,
      };
  String file(String name) => jsonEncode({
        'url': '/uploads/messages/a.bin',
        'name': name,
        'size': 482133,
        'file_key': base64Encode(Uint8List(32)),
        'file_iv': base64Encode(Uint8List(16)),
        'duration': 9,
      });
  final cache = MessageCacheService();
  await cache.saveChatMessages(7, [
    message(9, 7, '那我先把车票订了', 60),
    message(8, 7, '好呀，早上八点在南门见', 59),
    message(7, kMe, '周六去植物园吗？听说郁金香开了', 57, read: true),
    message(6, 7, file('garden.jpg'), 40, type: AppConfig.messageTypeImage),
    message(5, kMe, '这个角度真好看', 39, read: true),
    message(4, 7, file('voice.m4a'), 30, type: AppConfig.messageTypeAudio),
    message(3, kMe, '收到，晚点回你', 20, read: true),
    message(2, 7, '上次说的菜谱我找到了', 10),
    for (var i = 0; i < 12; i++) message(100 - i, 7, '更早的第 $i 条', -10 - i),
  ]);
  await cache.saveChatMessages(8, [
    message(22, 8, file('行程安排.pdf'), 40, type: AppConfig.messageTypeFile),
    message(21, kMe, '发我看看', 38, read: true),
  ]);
  await cache.saveChatMessages(10, [
    message(31, 10, kLongText, 30),
    message(30, kMe, '书看完了吗？', 28, read: true),
  ]);

  final names = {5: '老周', 6: '小棠', kMe: '阿禾'};
  final rows = <Map<String, dynamic>>[];
  for (final (id, from, text, at) in [
    (56, 6, '我带头灯和急救包', 50),
    (55, 5, '收到，路线图晚上发群里', 49),
    (54, 5, '周日早上六点集合，别迟到', 48),
    (53, kMe, '我来负责买水和面包', 45),
    (52, 6, '山顶风大，大家多带一件外套', 40),
    (51, 5, '天气预报说周日是晴天', 38),
  ]) {
    rows.add(GroupMessage(
      id: id,
      groupId: 7,
      fromUserId: from,
      fromUsername: names[from]!,
      messageType: 1,
      ciphertext: await signal.encryptGroupMessage(
          plaintext: text, groupId: 7, messageType: 1),
      messageKey: 'g$id',
      isRecalled: false,
      readCount: from == kMe ? 2 : 0,
      sentAt: _now.add(Duration(minutes: at)),
    ).toJson());
  }
  await cache.saveGroupMessages(7, rows);
}
