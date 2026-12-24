// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 1.9.0 的消息缓存不分账号，同一台手机换过账号时各归各的。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/services/chat_local_state.dart';
import 'package:bat_talk/services/legacy_message_cache.dart';
import 'package:bat_talk/services/local_content_cleaner.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

import 'contact_key_test_helpers.dart';

const _jia = 101, _yi = 102, _friend = 900;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Person jia, yi, friend;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bat_talk_legacy_cache');
    Hive.init(dir.path);
    await Hive.openBox(AppConfig.settingsBox);
    await Hive.openBox(AppConfig.keysBox);
    await Hive.openBox(AppConfig.sessionsBox);
    jia = await Person.create();
    yi = await Person.create();
    friend = await Person.create();
    for (final (id, person) in [(_jia, jia), (_yi, yi)]) {
      await Hive.box(AppConfig.keysBox)
          .put('${prefixOf(id)}local_keypair', await person.storedJson());
    }
  });
  tearDown(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Map<String, dynamic> chat(int id, int sender, String content) => Message(
        id: id,
        messageKey: 'k$id',
        senderUserId: sender,
        senderDeviceId: AppConfig.defaultDeviceId,
        encryptedContent: content,
        messageType: 1,
        isPreKeyMessage: false,
        sentAt: 1000 + id,
        decryptedContent: '明文$id',
      ).toJson();
  Map<String, dynamic> groupMsg(int id, int sender) => GroupMessage(
        id: id,
        groupId: 0,
        fromUserId: sender,
        fromUsername: 'x',
        messageType: 1,
        ciphertext: 'c',
        messageKey: 'g$id',
        isRecalled: false,
        sentAt: DateTime(2026),
      ).toJson();

  /// 1.9.0 写的文件。
  Future<void> old(String name, List<Map<String, dynamic>> messages) async {
    final box = await Hive.openBox(name);
    await box.put('messages', messages);
    await box.close();
  }

  List<String> unclaimed() => [
        for (final f in dir.listSync())
          if (RegExp(r'^(chat|group)_msg_\d+\.hive$')
              .hasMatch(f.uri.pathSegments.last))
            f.uri.pathSegments.last
      ]..sort();
  MessageCacheService cacheOf(int userId) =>
      MessageCacheService(account: prefixOf(userId));

  test('甲聊过、乙登录：只收不发的、群聊都不归乙，也不出现在乙的列表里；甲再登录认领回来', () async {
    await old('chat_msg_1', [chat(1, _jia, 'x'), chat(2, _friend, 'x')]);
    // 甲只收不发：靠密文外层的收件人指纹
    await old('chat_msg_2', [
      chat(3, _friend, await friend.sealTo(jia.key, 'hi')),
    ]);
    await old('group_msg_3', [groupMsg(1, _jia), groupMsg(2, _friend)]);
    // 甲只收不发的群：靠本机有群密钥
    await old('group_msg_4', [groupMsg(3, _friend)]);
    await Hive.box(AppConfig.keysBox)
        .put('${prefixOf(_jia)}group_key_4', '{}');
    const all = [
      'chat_msg_1.hive', 'chat_msg_2.hive', 'group_msg_3.hive', //
      'group_msg_4.hive',
    ];

    await LegacyMessageCache.claim(_yi);
    expect(unclaimed(), all, reason: '不删、不改名');
    expect(await cacheOf(_yi).cachedChatIds(), isEmpty);
    expect(await cacheOf(_yi).cachedGroupIds(), isEmpty);
    expect(await cacheOf(_yi).cachedChats(_yi), isEmpty);
    expect(await cacheOf(_yi).getChatMessages(1), isEmpty);
    expect((await cacheOf(_yi).loadChatCalls(1, _yi)).calls, isEmpty);
    // 乙退出登录，清的是乙的，不动甲的
    await LocalContentCleaner.wipe(prefixOf(_yi));
    expect(unclaimed(), all);

    await LegacyMessageCache.claim(_jia);
    expect(unclaimed(), isEmpty);
    expect(await cacheOf(_jia).cachedChatIds(), {1, 2});
    expect(await cacheOf(_jia).cachedGroupIds(), {3, 4});
    expect(await cacheOf(_jia).getChatMessages(1), hasLength(2));
    expect(await cacheOf(_yi).cachedChatIds(), isEmpty);
  });

  test('乙自己的照样归乙：发过的、只收不发的、归档旧钥收的', () async {
    final retired = await Person.create();
    await Hive.box(AppConfig.keysBox).put(
        '${prefixOf(_yi)}archived_keypair_${retired.fp}',
        await retired.storedJson());
    await old('chat_msg_1', [chat(1, _yi, 'x')]);
    await old('chat_msg_2',
        [chat(2, _friend, await friend.sealTo(yi.key, 'hi'))]);
    await old('chat_msg_3',
        [chat(3, _friend, await friend.sealTo(retired.key, 'hi'))]);
    await old('chat_msg_4', [chat(4, _jia, 'x')]);
    await LegacyMessageCache.claim(_yi);
    expect(await cacheOf(_yi).cachedChatIds(), {1, 2, 3});
    expect(unclaimed(), ['chat_msg_4.hive']);
  });

  test('认不出的留着：v1 没有指纹、空的、损坏的；登录态没变不重复打开，换了钥再认一次', () async {
    await old('chat_msg_1', [
      chat(1, _friend, await friend.sealTo(yi.key, 'hi', v2: false)),
    ]);
    await old('chat_msg_2', []);
    final broken = File('${dir.path}/chat_msg_3.hive')
      ..writeAsBytesSync([200, 1, 0, 0, 9, 9, 9, 9]);
    final before = broken.readAsBytesSync();
    await LegacyMessageCache.claim(_yi);
    expect(unclaimed(), hasLength(3));
    expect(broken.readAsBytesSync(), before, reason: '不能截断');

    final retired = await Person.create();
    await old('chat_msg_4',
        [chat(4, _friend, await friend.sealTo(retired.key, 'hi'))]);
    broken.deleteSync();
    await LegacyMessageCache.claim(_yi);
    expect(unclaimed(), contains('chat_msg_4.hive'));
    await Hive.box(AppConfig.keysBox).put(
        '${prefixOf(_yi)}archived_keypair_${retired.fp}',
        await retired.storedJson());
    await LegacyMessageCache.claim(_yi);
    expect(unclaimed(), isNot(contains('chat_msg_4.hive')));
  });

  test('新版已经有这个会话的缓存：用新的，自己的旧文件删掉', () async {
    await cacheOf(_yi).saveChatMessages(1, [chat(9, _friend, 'new')]);
    await old('chat_msg_1', [chat(1, _yi, 'x')]);
    await LegacyMessageCache.claim(_yi);
    expect(unclaimed(), isEmpty);
    expect((await cacheOf(_yi).getChatMessages(1)).single['message_id'], 9);
  });

  group('1.9.0 的会话置顶、归档、仅为我删除', () {
    Future<Box> state() => Hive.openBox(ChatLocalState.boxName);
    ChatLocalState stateOf(int userId) =>
        ChatLocalState(account: prefixOf(userId));

    test('换过账号：先登录的乙只拿到能确证是自己的，其余留着，甲登录后认领回来', () async {
      await old('chat_msg_1', [chat(1, _jia, 'x')]);
      await old('chat_msg_2',
          [chat(2, _friend, await friend.sealTo(yi.key, 'hi'))]);
      final box = await state();
      await box.putAll({
        'pinned_conversations': [1, 2, 3], // 3 没有缓存，看不出是谁的
        'archived_conversations': [1],
        'hidden_msgs_conv_1': ['a'],
        'hidden_msgs_conv_2': ['b'],
        'hidden_msgs_contact_900': ['c'],
        'pinned_msg_conv_1': {'text': '明文'},
        '${prefixOf(_yi)}pinned_conversations': [8],
      });
      await LegacyMessageCache.claim(_yi);
      await Future.wait([stateOf(_yi).open(), stateOf(_yi).open()]);
      expect(box.toMap(), {
        'pinned_conversations': [1, 3],
        'archived_conversations': [1],
        'hidden_msgs_conv_1': ['a'],
        'hidden_msgs_contact_900': ['c'],
        '${prefixOf(_yi)}pinned_conversations': [2, 8],
        '${prefixOf(_yi)}hidden_msgs_conv_2': ['b'],
      });

      await LegacyMessageCache.claim(_jia);
      await stateOf(_jia).open();
      expect(box.toMap(), {
        'pinned_conversations': [3],
        'hidden_msgs_contact_900': ['c'],
        '${prefixOf(_yi)}pinned_conversations': [2, 8],
        '${prefixOf(_yi)}hidden_msgs_conv_2': ['b'],
        '${prefixOf(_jia)}pinned_conversations': [1],
        '${prefixOf(_jia)}archived_conversations': [1],
        '${prefixOf(_jia)}hidden_msgs_conv_1': ['a'],
      });
    });

    test('甲乙互相聊的会话，两边 id 相同，看不出是谁置顶的：谁登录都不归', () async {
      // 对方发过的，和只有自己发、靠密文外层看出对方的
      await cacheOf(_yi).saveChatMessages(1, [chat(1, _jia, 'x')]);
      await cacheOf(_yi).saveChatMessages(
          2, [chat(2, _yi, await yi.sealTo(jia.key, 'hi'))]);
      final box = await state();
      await box.put('pinned_conversations', [1, 2]);
      await stateOf(_yi).open();
      await stateOf(_jia).open();
      expect(box.toMap(), {
        'pinned_conversations': [1, 2]
      });
    });

    test('只登录过一个账号：不看缓存，全归它', () async {
      await Hive.box(AppConfig.keysBox).delete('${prefixOf(_jia)}local_keypair');
      final box = await state();
      await box.putAll({
        'pinned_conversations': [1],
        'archived_conversations': [2],
        'hidden_msgs_contact_900': ['c'],
      });
      await stateOf(_yi).open();
      expect(box.toMap(), {
        '${prefixOf(_yi)}pinned_conversations': [1],
        '${prefixOf(_yi)}archived_conversations': [2],
        '${prefixOf(_yi)}hidden_msgs_contact_900': ['c'],
      });
    });

    test('读不到密钥时不认领，之后还能再认', () async {
      final box = await state();
      await box.put('pinned_conversations', [1]);
      await Hive.box(AppConfig.keysBox).close();
      await stateOf(_yi).open();
      expect(box.toMap(), {
        'pinned_conversations': [1]
      });
      final keys = await Hive.openBox(AppConfig.keysBox);
      await keys.delete('${prefixOf(_jia)}local_keypair');
      await stateOf(_yi).open();
      expect(box.keys, ['${prefixOf(_yi)}pinned_conversations']);
    });
  });

  test('还没打开 settings 时不抛', () async {
    await Hive.close();
    await LegacyMessageCache.claim(_yi);
  });
}
