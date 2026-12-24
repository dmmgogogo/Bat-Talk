// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 通话记录：从本机私聊缓存汇总、本机解密；未接判断、删除、清空、换账号、
// 改名、已删除的好友、点一行的去向（呼叫）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/call_history_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/chat_local_state.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/start_call.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/home/calls_tab.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'contact_key_test_helpers.dart';
import 'sync_test_helpers.dart';

const _me = 42, _bob = 900, _conv = 7;

String _plain(bool connected, String reason, [int seconds = 0]) => jsonEncode(
    {'duration': seconds, 'reason': reason, 'connected': connected});

Message _msg(int id, String? text,
        {int from = _bob, int type = 10, int? at, String sealed = 'x'}) =>
    Message(
      id: id,
      messageKey: 'k$id',
      senderUserId: from,
      senderDeviceId: 'd',
      encryptedContent: sealed,
      messageType: type,
      isPreKeyMessage: false,
      sentAt: at ?? 1700000000 + id,
      decryptedContent: text,
    );

Future<void> _save(List<Message> messages,
        {int conv = _conv, int user = _me}) =>
    MessageCacheService(account: prefixOf(user))
        .saveChatMessages(conv, [for (final m in messages) m.toJson()]);

Conversation _conversation(int id, int contact, String name) => Conversation(
    id: id,
    contactUserId: contact,
    contactUsername: 'u$contact',
    contactDisplayName: name,
    lastMessage: '',
    lastMessageType: 10,
    lastActiveAt: 0,
    unreadCount: 0);

Friend _friend(int id, String name,
        [FriendStatus status = FriendStatus.accepted]) =>
    Friend(
        userId: id,
        username: 'u$id',
        nickname: name,
        status: status,
        isInitiator: false,
        createdAt: DateTime(2026));

class _Friends extends FriendService {
  List<Friend>? list;
  @override
  Future<List<Friend>> getFriendList() async =>
      list ?? (throw Exception('offline'));
}

class _Conversations extends ConversationsNotifier {
  _Conversations(this.list) : super(MessageService());
  final List<Conversation>? list;
  @override
  Future<List<Conversation>> fetchConversations() async =>
      list ?? (throw Exception('offline'));
}

class _Routes extends NavigatorObserver {
  final pushed = <Route<dynamic>>[];
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      pushed.add(route);
}

void main() {
  group('数据', () {
    final signal = SignalProtocolService();
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('bat_talk_calls');
      Hive.init(dir.path);
      await Hive.openBox(AppConfig.keysBox);
      await Hive.openBox(AppConfig.sessionsBox);
      await Hive.openBox(AppConfig.settingsBox);
      await signal.initialize(
          userId: _me, deviceId: AppConfig.defaultDeviceId);
    });
    tearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });

    // 每一轮都真的读写一次磁盘：机器忙时被测代码的读写变慢，这里也跟着变慢
    Future<void> settle() async {
      final probe = File('${dir.path}/settle.tmp');
      for (var i = 0; i < 20; i++) {
        await probe.writeAsString('$i', flush: true);
        await probe.readAsString();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await probe.delete();
    }

    CallHistoryNotifier open(
        [Future<Message> Function(Message, int)? decrypt]) {
      final n = CallHistoryNotifier(open: decrypt);
      addTearDown(n.dispose);
      return n;
    }

    List<int> ids(CallHistoryNotifier n) =>
        [for (final r in n.state.records) r.messageId];

    test('不在会话列表里的会话也从磁盘读出；只取通话；倒序；来新消息时增量更新', () async {
      await _save([_msg(3, _plain(true, 'hangup', 80)), _msg(2, 'hi', type: 1)]);
      await _save([_msg(5, _plain(false, 'timeout'), from: 901)], conv: 8);
      await Hive.close(); // 重新打开应用
      Hive.init(dir.path);
      for (final b in [AppConfig.keysBox, AppConfig.settingsBox]) {
        await Hive.openBox(b);
      }
      final n = open();
      expect(n.state.ready, isFalse);
      await settle();
      expect(n.state.ready, isTrue);
      expect(ids(n), [5, 3]);
      expect(n.state.records.last.seconds, 80);
      await _save([
        _msg(9, _plain(false, 'busy'), from: _me),
        _msg(3, _plain(true, 'hangup', 80)),
      ]);
      await settle();
      expect(ids(n), [9, 5, 3]);
      expect(n.state.records.first.incoming, isFalse);
    });

    group('读完关掉缓存', () {
      String box(int conv) => 'chat_msg_${prefixOf(_me)}$conv';
      // 每条用没出现过的会话 id：打开过的会一直开着
      Future<void> onDisk(int conv) async {
        final b = await Hive.openBox(box(conv));
        await b.put('messages', [_msg(1, _plain(false, 'timeout')).toJson()]);
        await b.close();
      }

      Future<int> read(int conv) async =>
          (await MessageCacheService().loadChatCalls(conv, _me)).calls.length;

      test('原本没打开的关掉，打开着的不动；关了还能照常读写', () async {
        await onDisk(101);
        await onDisk(102);
        await MessageCacheService().getChatMessages(102);
        final n = open();
        await settle();
        expect(n.state.records, hasLength(2));
        expect(Hive.isBoxOpen(box(101)), isFalse);
        expect(Hive.isBoxOpen(box(102)), isTrue);
        await _save([_msg(5, 'hi', type: 1)], conv: 101);
        await settle();
        expect(Hive.isBoxOpen(box(101)), isTrue, reason: '写入方打开的不关');
        expect(await MessageCacheService().getChatMessages(101), hasLength(1));
      });

      test('读的各个阶段有人写入、打开、再读：都不丢、不报错', () async {
        for (var i = 0; i < 40; i++) {
          final conv = 200 + i;
          await onDisk(conv);
          final cache = MessageCacheService();
          final first = read(conv);
          final second = read(conv);
          // 错开不同的时间，覆盖打开途中、关闭途中
          for (var j = 0; j < i; j++) {
            await Future<void>.delayed(Duration.zero);
          }
          await cache.updateChatMessages(
              conv, (all) => [_msg(2, 'new', type: 1).toJson(), ...all]);
          expect(await first, 1);
          expect(await second, 1);
          await Hive.box(box(conv)).close();
          expect(await cache.getChatMessages(conv), hasLength(2),
              reason: '第 $i 次：重新打开后还在');
        }
      });

      test('正在关闭的那一刻写入：等关好再打开，不丢', () async {
        await onDisk(302);
        final cache = MessageCacheService();
        final outer = Zone.current;
        Future<void>? write;
        // 每执行完一步看一眼：box 已经关了、还没从 Hive 里摘掉时开始写
        void check() {
          if (write != null ||
              !Hive.isBoxOpen(box(302)) ||
              Hive.box(box(302)).isOpen) {
            return;
          }
          write = outer.run(() => cache.updateChatMessages(
              302, (all) => [_msg(2, 'new', type: 1).toJson(), ...all]));
        }

        final calls = await runZoned(() => read(302),
            zoneSpecification: ZoneSpecification(
              run: <R>(Zone self, ZoneDelegate parent, Zone zone, R Function() f) {
                final result = parent.run(zone, f);
                check();
                return result;
              },
              runUnary: <R, T>(Zone self, ZoneDelegate parent, Zone zone,
                  R Function(T) f, T arg) {
                final result = parent.runUnary(zone, f, arg);
                check();
                return result;
              },
            ));
        expect(calls, 1);
        expect(write, isNotNull, reason: '要真的碰上关闭途中');
        await write;
        expect(await cache.getChatMessages(302), hasLength(2));
      });

      test('别人先开始打开、还没打开完：不关', () async {
        await onDisk(301);
        final loading = MessageCacheService().getChatMessages(301);
        expect(await read(301), 1);
        expect(await loading, hasLength(1));
        expect(Hive.isBoxOpen(box(301)), isTrue);
      });

      test('读的途中删除：文件删干净；账号作废后不再打开', () async {
        for (var i = 0; i < 20; i++) {
          final conv = 400 + i;
          await onDisk(conv);
          final reading = read(conv);
          for (var j = 0; j < i; j++) {
            await Future<void>.delayed(Duration.zero);
          }
          await MessageCacheService().clearChatMessages(conv);
          await reading;
          expect(await Hive.boxExists(box(conv)), isFalse, reason: '第 $i 次');
        }
        await onDisk(450);
        final cache = MessageCacheService();
        MessageCacheService.revoke(prefixOf(_me));
        expect((await cache.loadChatCalls(450, _me)).calls, isEmpty);
      });
    });

    test('未接：呼入且没接通才算；自己拒接、呼出没人接、解不开的不算', () async {
      bool missed(String? text, {bool incoming = true}) => CallRecord.parse(
              text,
              messageId: 1,
              contactId: _bob,
              sentAt: 1,
              incoming: incoming)
          .missed;
      for (final reason in ['timeout', 'offline', 'busy', 'hangup', 'error']) {
        expect(missed(_plain(false, reason)), isTrue, reason: reason);
        expect(missed(_plain(false, reason), incoming: false), isFalse);
      }
      expect(missed(_plain(true, 'hangup')), isFalse);
      expect(missed(_plain(false, 'rejected')), isFalse);
      for (final bad in [null, '', '[]', '{}', '{"connected":"no"}']) {
        expect(missed(bad), isFalse, reason: '$bad');
      }
    });

    test('类型：没有 media 的算语音', () {
      CallMedia media(String text) => CallRecord.parse(text,
              messageId: 1, contactId: 2, sentAt: 3, incoming: true)
          .media;
      expect(media(_plain(true, 'hangup')), CallMedia.voice);
      expect(media('{"connected":true,"media":"video"}'), CallMedia.video);
    });

    test('只有密文时在本机解密，明文不写回缓存', () async {
      final me = await Person.create(), bob = await Person.create();
      final keys = Hive.box(AppConfig.keysBox);
      await keys.put('${prefixOf(_me)}local_keypair', await me.storedJson());
      await signal.initialize(
          userId: _me, deviceId: AppConfig.defaultDeviceId);
      final source = FakeKeySource()..current[_bob] = bob.key.base64;
      signal.contactKeys.source = source;
      await signal.encryptMessage(plaintext: '{}', recipientUserId: _bob);
      final calls = source.calls;
      final sealed = await bob.sealTo(me.key, _plain(false, 'timeout'));
      await _save([_msg(1, null, sealed: sealed)]);
      final n = open();
      await settle();
      expect(n.state.records.single.outcome, CallOutcome.noAnswer);
      expect(n.state.records.single.missed, isTrue);
      expect(source.calls, calls, reason: '不联网');
      final cached = await MessageCacheService().getChatMessages(_conv);
      expect(cached.single.containsKey('decrypted_content'), isFalse);
    });

    test('密钥未确认、解不开的只知道呼入呼出；重放的不显示', () async {
      await _save([_msg(3, null), _msg(2, null), _msg(1, null)]);
      final n = open((m, _) async => switch (m.id) {
            3 => throw const DuplicateMessageException(),
            2 => m.copyWith(
                decryptedContent: _plain(false, 'timeout'),
                unconfirmedKey: true),
            _ => m,
          });
      await settle();
      expect(ids(n), [2, 1]);
      expect({for (final r in n.state.records) r.outcome},
          {CallOutcome.unknown});
    });

    test('删除消息、清除聊天记录后消失；「仅为我删除」的重新同步回来也不显示', () async {
      final a = _msg(1, _plain(false, 'timeout'));
      final b = _msg(2, _plain(true, 'hangup', 5));
      await _save([b, a]);
      final n = open();
      await settle();
      expect(ids(n), [2, 1]);
      await MessageCacheService().updateChatMessages(
          _conv, (all) => [for (final m in all) if (m['message_id'] != 2) m]);
      await settle();
      expect(ids(n), [1]);

      final local = ChatLocalState();
      await (await local.open())
          .put(local.hiddenMessages('conv_$_conv'), ['k2']);
      await _save([b, a]);
      await settle();
      expect(ids(n), [1], reason: '缓存里又有 k2，仍不显示');

      await MessageCacheService().clearChatMessages(_conv);
      await settle();
      expect(n.state.records, isEmpty);
    });

    test('换账号：同一个会话 id 互不相见；登出、被移除后马上清空', () async {
      await _save([_msg(1, _plain(false, 'timeout'))]);
      await _save([_msg(2, _plain(true, 'hangup'))], user: 43);
      final mine = open();
      await settle();
      expect(ids(mine), [1]);

      MessageCacheService.revoke(prefixOf(_me));
      await settle();
      expect(mine.state.records, isEmpty);
      await signal.initialize(userId: 43, deviceId: AppConfig.defaultDeviceId);
      mine.setContacts({_conv: _bob});
      await settle();
      expect(mine.state.records, isEmpty, reason: '旧账号的不再读');

      final other = open();
      await settle();
      expect(ids(other), [2]);
    });

    test('解密途中换了账号，结果作废', () async {
      await _save([_msg(1, null)]);
      final n = open((m, _) async {
        await signal.initialize(
            userId: 43, deviceId: AppConfig.defaultDeviceId);
        return m.copyWith(decryptedContent: _plain(false, 'timeout'));
      });
      await settle();
      expect(n.state.records, isEmpty);
    });
  });

  group('页面', () {
    late _Friends friends;
    late _Routes routes;
    late FakeSyncServer server;
    late List<Conversation>? conversations;
    final now = DateTime.now();
    int at(int minutesAgo) =>
        now.subtract(Duration(minutes: minutesAgo)).millisecondsSinceEpoch ~/
        1000;

    setUpAll(() async {
      for (final l in ['zh_CN', 'en_US', 'ja_JP']) {
        await initializeDateFormatting(l);
      }
    });
    setUp(() async {
      mockPlugins();
      final dir = Directory.systemTemp.createTempSync('bat_talk_calls_ui');
      addTearDown(() => dir.deleteSync(recursive: true));
      Hive.init(dir.path);
      await (await openMemoryBox(AppConfig.settingsBox))
          .put('app_language', 'zh');
      for (final b in [
        AppConfig.userBox,
        AppConfig.keysBox,
        ChatLocalState.boxName,
        for (final c in [1, 2, 3, 4]) 'chat_msg_${prefixOf(_me)}$c',
      ]) {
        await openMemoryBox(b);
      }
      await SignalProtocolService().initialize(
          userId: _me, deviceId: AppConfig.defaultDeviceId);
      friends = _Friends()
        ..list = [
          _friend(1, '林小满'),
          _friend(2, 'Marcus Chen'),
          _friend(4, '周远', FriendStatus.blocked),
        ];
      conversations = [
        _conversation(1, 1, '旧名字'),
        _conversation(2, 2, 'Marcus Chen'),
        _conversation(3, 3, '陈默'),
        _conversation(4, 4, '周远'),
      ];
      routes = _Routes();
      server = FakeSyncServer();
    });
    tearDown(() async {
      DesktopLayout.debugOverride = null;
      LocalStore.debugReset();
      await Hive.close();
    });

    Future<void> fill() async {
      await _save([
        _msg(13, _plain(false, 'timeout'), from: 1, at: at(2)),
        _msg(12, _plain(false, 'hangup'), from: 1, at: at(3)),
        _msg(11, _plain(true, 'hangup', 754), from: _me, at: at(60 * 24 * 2)),
      ], conv: 1);
      await _save([
        _msg(22, _plain(true, 'hangup', 80), from: 2, at: at(5)),
        _msg(21, _plain(false, 'timeout'), from: _me, at: at(60 * 24 * 3)),
      ], conv: 2);
      await _save([
        _msg(31, _plain(false, 'busy'), from: 3, at: at(60 * 24 * 4)),
      ], conv: 3);
      await _save([
        _msg(41, _plain(false, 'rejected'), from: 4, at: at(60 * 24 * 9)),
      ], conv: 4);
    }

    final boundary = GlobalKey();
    Future<void> show(WidgetTester tester,
        {ThemeData? theme, Size size = const Size(390, 844)}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          friendServiceProvider.overrideWithValue(friends),
          conversationsProvider
              .overrideWith((ref) => _Conversations(conversations)),
          syncCoordinatorProvider.overrideWithValue(SyncCoordinator.test(
              api: server,
              currentAccount: () => (prefix: prefixOf(_me), userId: _me))),
        ],
        child: RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme ?? AppSkin.classicBlueTheme(),
            navigatorObservers: [routes],
            home: const CallsTab(),
          ),
        ),
      ));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      routes.pushed.clear();
    }

    Widget opened(WidgetTester tester) =>
        (routes.pushed.single as MaterialPageRoute<dynamic>)
            .builder(tester.element(find.byType(CallsTab)));

    testWidgets('合并、名字取最新、未接筛选', (tester) async {
      await fill();
      await show(tester);
      expect(find.text('林小满'), findsNWidgets(2));
      expect(find.text('旧名字'), findsNothing);
      expect(find.text('未接来电 (2)'), findsOneWidget);
      expect(find.text('呼入 · 1:20'), findsOneWidget);
      expect(find.text('呼出 · 12:34'), findsOneWidget);
      expect(find.text('呼出 · 未接听'), findsOneWidget);
      expect(find.text('呼入 · 已拒接'), findsOneWidget);
      final error = AppSkin.classicBlueTheme().colorScheme.error;
      expect(tester.widget<Text>(find.text('林小满').first).style!.color, error);
      expect(tester.widget<Text>(find.text('Marcus Chen').first).style!.color,
          isNot(error));

      await tester.tap(find.text('未接'));
      await tester.pump();
      expect(find.text('林小满'), findsOneWidget);
      expect(find.text('陈默'), findsOneWidget);
      expect(find.text('Marcus Chen'), findsNothing);
      expect(server.markedRead, isEmpty);
      expect(server.calls, isEmpty);
    });

    testWidgets('点一行呼叫好友；已删除、已屏蔽的不拨', (tester) async {
      await fill();
      await show(tester);
      Future<void> refused(String name, String message) async {
        await tester.tap(find.text(name));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.text(message), findsOneWidget);
        expect(routes.pushed, isEmpty);
        ScaffoldMessenger.of(tester.element(find.byType(CallsTab)))
            .removeCurrentSnackBar();
        await tester.pump();
      }

      await refused('陈默', '对方不是你的好友，无法呼叫');
      await refused('周远', '你已屏蔽对方，取消屏蔽后才能呼叫');
      await tester.tap(find.text('林小满').first);
      final call = (opened(tester) as CallScreen).call;
      expect((
            call.contactId,
            call.contactName,
            call.controller.isOutgoing,
            call.controller.startsWithVideo
          ),
          (1, '林小满', true, false));
    });

    /// 只记下要拨什么，不真的拨。确认过摄像头说明。
    Future<List<(int, bool)>> recordCalls() async {
      await Hive.box(AppConfig.settingsBox)
          .put('call_camera_intro_confirmed', true);
      final calls = <(int, bool)>[];
      presentCall = (_, call, {onReady}) async =>
          calls.add((call.contactId, call.video));
      addTearDown(() => presentCall = pushCallScreen);
      return calls;
    }

    testWidgets('按记录的类型回拨；长按菜单两种都能选', (tester) async {
      final calls = await recordCalls();
      await _save([
        _msg(52, '{"duration":9,"reason":"hangup","connected":true,"media":"video"}',
            from: 2, at: at(1)),
        _msg(51, _plain(true, 'hangup', 80), from: 2, at: at(5)),
      ], conv: 2);
      await show(tester);
      final rows = find.text('Marcus Chen');
      expect(rows, findsNWidgets(2), reason: '视频和语音不合并');
      await tester.tap(rows.first);
      await tester.pumpAndSettle();
      await tester.tap(rows.last);
      await tester.pumpAndSettle();
      expect(calls, [(2, true), (2, false)]);

      calls.clear();
      for (final kind in ['语音通话', '视频通话']) {
        await tester.longPress(rows.last);
        await tester.pumpAndSettle();
        await tester.tap(find.text(kind));
        await tester.pumpAndSettle();
      }
      expect(calls, [(2, false), (2, true)]);
    });

    testWidgets('身份只读时不拨，提示与聊天页相同', (tester) async {
      final signal = SignalProtocolService();
      await tester.runAsync(() async {
        final me = await Person.create();
        await Hive.box(AppConfig.keysBox)
            .put('${prefixOf(_me)}local_keypair', await me.storedJson());
        await signal.initialize(
            userId: _me, deviceId: AppConfig.defaultDeviceId);
        await makeReadOnly(_me);
      });
      expect(signal.identityReadOnly, isTrue);
      await fill();
      await show(tester);
      await tester.tap(find.text('林小满').first);
      await tester.pump();
      expect(find.text(const AppText(AppLanguage.zh).t('identity_read_only')),
          findsOneWidget);
      expect(routes.pushed, isEmpty);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('好友列表没加载出来时不拨', (tester) async {
      await fill();
      friends.list = null;
      await show(tester);
      expect(find.text('旧名字'), findsNWidgets(2));
      await tester.tap(find.text('旧名字').first);
      await tester.pump();
      expect(find.text('加载好友失败'), findsOneWidget);
      expect(routes.pushed, isEmpty);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('「i」打开聊天；新通话选好友后呼叫', (tester) async {
      await fill();
      await show(tester);
      await tester.tap(find.byIcon(Icons.info_outline).at(1));
      final chat = opened(tester) as ChatScreen;
      expect((chat.contactId, chat.conversationId), (2, 2));
      await tester.pumpWidget(const SizedBox());

      await show(tester);
      await tester.tap(find.byTooltip('新通话'));
      await tester.pumpAndSettle();
      expect(find.text('@u4'), findsNothing, reason: '已屏蔽的不能选');
      routes.pushed.clear();
      final calls = await recordCalls();
      await tester.tap(find.text('@u2'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty, reason: '还要选语音或视频');
      await tester.tap(find.text('视频通话'));
      await tester.pumpAndSettle();
      expect(calls, [(2, true)]);
    });

    testWidgets('电脑左栏：有新通话，右键菜单能打开聊天，也能打电话', (tester) async {
      DesktopLayout.debugOverride = true;
      await tester.runAsync(LocalStore.init);
      await fill();
      await show(tester, size: const Size(280, 700));
      expect(find.byTooltip('新通话'), findsOneWidget);
      await tester.tap(find.text('陈默'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      expect(find.text('打开聊天'), findsOneWidget);
      expect(find.text('语音通话'), findsOneWidget);
      routes.pushed.clear();
      await tester.tap(find.text('打开聊天'));
      expect((opened(tester) as ChatScreen).contactId, 3);
    });

    testWidgets('空状态；断网且没有记录时可以重试；有本机记录照常显示', (tester) async {
      await show(tester);
      expect(find.text('暂无通话'), findsOneWidget);
      await tester.tap(find.text('未接'));
      await tester.pump();
      expect(find.text('没有未接来电'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      conversations = null;
      friends.list = null;
      await show(tester);
      expect(find.text('重试'), findsOneWidget);
      await fill();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('重试'), findsNothing);
      expect(find.text('用户 2'), findsWidgets);
    });

    for (final lang in ['en', 'ja']) {
      testWidgets('$lang 窄栏不溢出', (tester) async {
        await Hive.box(AppConfig.settingsBox).put('app_language', lang);
        await fill();
        await show(tester, size: const Size(280, 700));
        expect(tester.takeException(), isNull);
        expect(find.textContaining('calls_'), findsNothing);
      });
    }

    // CALLS_SHOTS=<目录> 时出图
    final shots = Platform.environment['CALLS_SHOTS'];
    testWidgets('截图', (tester) async {
      await tester.runAsync(() async {
        Future<void> font(String family, String path) async {
          final bytes = await File(path).readAsBytes();
          await (FontLoader(family)
                ..addFont(Future.value(ByteData.sublistView(bytes))))
              .load();
        }

        await font('CJK', '/System/Library/Fonts/Hiragino Sans GB.ttc');
        await font('IBM Plex Mono', '/System/Library/Fonts/Hiragino Sans GB.ttc');
        await font(
            'MaterialIcons',
            '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/'
            'material_fonts/MaterialIcons-Regular.otf');
      });
      Future<void> shoot(String name) => tester.runAsync(() async {
            final image = await (boundary.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary)
                .toImage(pixelRatio: 2);
            final png = await image.toByteData(format: ui.ImageByteFormat.png);
            await Directory(shots!).create(recursive: true);
            await File('$shots/$name.png')
                .writeAsBytes(png!.buffer.asUint8List());
          });
      ThemeData cjk(ThemeData t) =>
          t.copyWith(textTheme: t.textTheme.apply(fontFamily: 'CJK'));
      final themes = {
        'blue': cjk(AppSkin.classicBlueTheme()),
        'night': cjk(AppSkin.classicNightTheme()),
      };
      Future<void> clear() async {
        for (final c in [1, 2, 3, 4]) {
          await _save([], conv: c);
        }
        await tester.pumpWidget(const SizedBox());
      }

      for (final MapEntry(:key, value: theme) in themes.entries) {
        for (final (prefix, desktop, size) in [
          ('phone', false, const Size(390, 844)),
          ('mac340', true, const Size(340, 700)),
        ]) {
          DesktopLayout.debugOverride = desktop;
          await tester.runAsync(LocalStore.init);
          await fill();
          await show(tester, theme: theme, size: size);
          await shoot('$prefix-$key-all');
          await tester.tap(find.text('未接'));
          await tester.pump();
          await shoot('$prefix-$key-missed');
          await clear();
          await show(tester, theme: theme, size: size);
          await shoot('$prefix-$key-empty');
          await clear();
        }
      }
    }, skip: shots == null);
  });
}
