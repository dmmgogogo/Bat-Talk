// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 安全码页和聊天页的界面：人工核对、变更确认、阻断横幅、未确认密钥的消息。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/auth_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/models/user_profile.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/providers/user_provider.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/e2ee/safety_number.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/e2ee/identity_key_record.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/chat/contact_info_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_composer.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_header.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_security.dart';
import 'package:bat_talk/ui/screens/chat/widgets/voice_recorder_button.dart';
import 'package:bat_talk/ui/screens/security/contact_security_screen.dart';
import 'package:bat_talk/ui/screens/security/safety_widgets.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/chat_wallpaper.dart';
import 'package:bat_talk/ui/widgets/empty_state.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:file_picker/file_picker.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/ui/theme/tg_chat_metrics.dart';
import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'contact_key_test_helpers.dart';
import 'sync_test_helpers.dart';

class _NoFriends extends FriendService {
  @override
  Future<List<Friend>> getFriendList() async => [];
}

class _Conversations extends ConversationsNotifier {
  _Conversations() : super(MessageService());

  @override
  Future<List<Conversation>> fetchConversations() async => [
        Conversation(
          id: 55,
          contactUserId: 900,
          contactUsername: 'bob',
          contactDisplayName: 'Bob',
          contactAvatar: null,
          lastMessage: '',
          lastMessageType: 1,
          lastActiveAt: 1,
          unreadCount: 3,
        ),
      ];
}

/// 两页历史：缓存里是 id 10 起的，服务器上可以还有更早的。
class _Pages implements MessageService {
  List<Message> older = [];
  bool offline = false;
  final before = <int?>[];

  @override
  Stream<int> get contactKeyChanges => const Stream.empty();

  @override
  Future<Message> redecryptLocally(Message message, int contactUserId) async =>
      message;

  @override
  Future<List<Message>> getMessages(
      {required int conversationId,
      required int contactUserId,
      int? beforeMessageId,
      int? afterMessageId,
      int limit = 20}) async {
    before.add(beforeMessageId);
    if (offline) throw Exception('offline');
    return [
      for (final m in older)
        if (m.id < beforeMessageId!) m
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 记下打开着的列表，测试里可以像重建缓存那样整体换掉。
class _Sync extends SyncCoordinator {
  _Sync(FakeSyncServer api, int uid)
      : super.test(
            api: api,
            currentAccount: () => (prefix: prefixOf(uid), userId: uid));
  late LiveMessages<Message> live;

  @override
  void attachPrivate(
      int conversationId, int contactUserId, LiveMessages<Message> live) {
    this.live = live;
    super.attachPrivate(conversationId, contactUserId, live);
  }
}

class _Channel implements WebSocketChannel {
  final _incoming = StreamController<dynamic>();
  @override
  Stream<dynamic> get stream => _incoming.stream;
  @override
  Future<void> get ready async {}
  @override
  WebSocketSink get sink => _Sink();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Sink implements WebSocketSink {
  @override
  void add(dynamic data) {}
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Me extends UserProfileNotifier {
  _Me() {
    state = AsyncValue.data(UserProfile(
        userId: 1,
        username: 'chenyu',
        nickname: '陈雨',
        avatarUrl: '',
        phoneNumber: '',
        createdAt: 0,
        lastLoginAt: 0));
  }
}

void main() {
  const bobId = 900, convId = 55;
  final signal = SignalProtocolService();
  final contacts = signal.contactKeys;
  const t = AppText(AppLanguage.zh);
  late Box keys, settings;
  late FakeKeySource server;
  late Person me, bob, mallory;
  var uid = 9000;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('contact_ui')).path);
    keys = await openMemoryBox(AppConfig.keysBox);
    settings = await openMemoryBox(AppConfig.settingsBox);
    await openMemoryBox(AppConfig.sessionsBox);
    await openMemoryBox(AppConfig.userBox);
    await openMemoryBox('chat_local_state');
    await openMemoryBox('sync_state');
  });

  Future<void> prepare(WidgetTester tester) async {
    await tester.runAsync(() async {
      await keys.clear();
      await settings.put('app_language', 'zh');
      uid++;
      me = await Person.create();
      bob = await Person.create();
      mallory = await Person.create();
      server = FakeKeySource()..current[bobId] = bob.key.base64;
      contacts
        ..resetForTest()
        ..source = server;
      await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
      await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
      await openMemoryBox('chat_msg_${prefixOf(uid)}$convId');
    });
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 25; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> show(WidgetTester tester, Widget screen,
      {ThemeData? theme,
      List<Override> overrides = const [],
      Size size = const Size(400, 1400),
      bool settled = true}) async {
    mockPlugins();
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      overrides: [
        userIdProvider.overrideWithValue(uid),
        friendServiceProvider.overrideWithValue(_NoFriends()),
        userProfileProvider.overrideWith((ref) => _Me()),
        ...overrides,
      ],
      child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme ?? AppSkin.classicBlueTheme(),
          home: Consumer(builder: (_, ref, __) {
            ref.watch(userProfileProvider); // 首页一直开着它
            return screen;
          })),
    ));
    if (settled) await settle(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  // 不能放进 runAsync：记录的写入排在界面（假时钟）的写入后面，会互相等
  Future<void> changeKey(WidgetTester tester, Person to) async {
    server.current[bobId] = to.key.base64;
    unawaited(contacts.refresh(bobId));
    await settle(tester);
    expect(contacts.stateOf(bobId).record!.pending, to.key);
  }

  void expectDigits(Person contact) {
    final digits = computeSafetyNumber(
      SafetyParty(userId: uid, publicKey: me.key.bytes),
      SafetyParty(userId: bobId, publicKey: contact.key.bytes),
    );
    for (final group in formatSafetyNumber(digits).split(' ')) {
      expect(find.text(group), findsWidgets);
    }
  }

  void expectStale() {
    expect(find.text(t.t('safety_changed_again')), findsOneWidget);
    expect(find.textContaining(RegExp(r'^\d{5}$')), findsNothing);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.text(t.t('safety_confirm_change')), findsNothing);
    expect(find.text(t.t('safety_mark_verified')), findsNothing);
    expect(find.text(t.t('safety_digits_match')), findsNothing);
    expect(find.text(t.t('safety_scan')), findsNothing);
  }

  const security = ContactSecurityScreen(contactId: bobId, contactName: 'Bob');
  const chat =
      ChatScreen(conversationId: convId, contactId: bobId, contactName: 'Bob');
  final confirm = find.widgetWithText(TgDialogButton, t.t('confirm'));

  for (final theme in {
    '经典蓝': AppSkin.classicBlueTheme(),
    '声呐': AppSkin.sonarDarkTheme(),
  }.entries) {
    testWidgets('${theme.key}：不用相机，人工核对 60 位数字后标记已验证', (tester) async {
      await prepare(tester);
      await show(tester, security, theme: theme.value);
      expectDigits(bob);
      expect(find.byType(QrImageView), findsOneWidget);
      expect(find.text(t.t('contact_unverified')), findsOneWidget);
      await tester.tap(find.text(t.t('safety_digits_match')));
      await settle(tester);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
      await tester.tap(confirm);
      await settle(tester);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.verified);
      expect(find.text(t.t('contact_verified')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  }

  testWidgets('三种语言都放得下，变更页不显示标记已验证和二维码', (tester) async {
    await prepare(tester);
    await tester.runAsync(() async {
      await contacts.refresh(bobId);
      await contacts.markVerified(bobId, verifiedKey: bob.key);
    });
    await changeKey(tester, mallory);
    for (final lang in AppLanguage.values) {
      await tester.runAsync(() => settings.put('app_language', lang.code));
      final l = AppText(lang);
      await show(tester, security, theme: AppSkin.sonarDarkTheme());
      expectDigits(mallory);
      expect(find.text(l.t('contact_key_changed_chip')), findsOneWidget);
      expect(find.text(l.t('contact_verified')), findsNothing);
      expect(find.text(l.t('safety_mark_verified')), findsNothing);
      expect(find.text(l.t('safety_digits_match')), findsNothing);
      expect(find.byType(QrImageView), findsNothing);
      expect(tester.takeException(), isNull);
    }
    await close(tester);
  });

  for (final keepLocal in [true, false]) {
    testWidgets('另一台设备记录了不同的密钥：列出两把，选${keepLocal ? '保留本机' : '另一台设备'}的，一次生效',
        (tester) async {
      await prepare(tester);
      await tester.runAsync(() async {
        await contacts.refresh(bobId);
        await contacts.mergeRemoteRecords(
            {bobId: SyncedIdentityRecord(current: mallory.key)},
            asUserId: uid);
      });
      // 三种语言都放得下；服务器给的仍是本机当前钥，打开页面时核对一次也不解除
      for (final language in [AppLanguage.en, AppLanguage.ja, AppLanguage.zh]) {
        await tester
            .runAsync(() => settings.put('app_language', language.code));
        await show(tester,
            const ContactSecurityScreen(contactId: bobId, contactName: 'Bob'));
        expect(tester.takeException(), isNull);
        expect(find.text(AppText(language).t('md_record_conflict')),
            findsOneWidget);
      }
      expectDigits(mallory);
      expectDigits(bob);
      final button = find.text(
          t.t(keepLocal ? 'md_record_keep_local' : 'md_record_use_other'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await settle(tester);
      expect(contacts.stateOf(bobId).blocked, isTrue, reason: '还没确认');
      await tester.tap(find.text(t.t('confirm')));
      await settle(tester);
      final record = contacts.stateOf(bobId).record!;
      expect(record.current, keepLocal ? bob.key : mallory.key);
      expect((record.gen, record.pending), (1, null));
      expect(find.text(t.t('md_record_conflict')), findsNothing);
      await close(tester);
    });
  }

  testWidgets('查看期间待确认的公钥又变了：收起数字和按钮，点了重新核对才换', (tester) async {
    await prepare(tester);
    final third = (await tester.runAsync(Person.create))!;
    await tester.runAsync(() => contacts.refresh(bobId));
    await changeKey(tester, mallory);
    await show(tester, security);
    expectDigits(mallory);
    await changeKey(tester, third);
    expectStale();
    await tester.tap(find.text(t.t('safety_recheck')));
    await settle(tester);
    expect(contacts.stateOf(bobId).record!.current, bob.key);
    expect(contacts.stateOf(bobId).record!.pending, third.key);
    expectDigits(third);

    await tester.tap(find.text(t.t('safety_confirm_change')));
    await settle(tester);
    await tester.tap(confirm);
    await settle(tester);
    expect(contacts.stateOf(bobId).record!.current, third.key);
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
    await close(tester);
  });

  testWidgets('查看期间从待确认换回当前钥：不自动换数字，也不冒出标记按钮', (tester) async {
    await prepare(tester);
    await tester.runAsync(() => contacts.refresh(bobId));
    await changeKey(tester, mallory);
    await show(tester, security);
    expectDigits(mallory);
    server.current[bobId] = bob.key.base64;
    unawaited(contacts.refresh(bobId));
    await settle(tester);
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
    expectStale();
    await tester.tap(find.text(t.t('safety_recheck')));
    await settle(tester);
    expectDigits(bob);
    expect(find.text(t.t('safety_change_seen')), findsOneWidget);
    await close(tester);
  });

  testWidgets('查看当前钥期间出现变更：同样要重新核对', (tester) async {
    await prepare(tester);
    await show(tester, security);
    expectDigits(bob);
    await changeKey(tester, mallory);
    expectStale();
    await tester.tap(find.text(t.t('safety_recheck')));
    await settle(tester);
    expectDigits(mallory);
    expect(find.text(t.t('safety_confirm_change')), findsOneWidget);
    await close(tester);
  });

  testWidgets('打开页面时向服务器核对出变更：也不自动换数字', (tester) async {
    await prepare(tester);
    await tester.runAsync(() => contacts.refresh(bobId));
    final reply = Completer<String>();
    server.onCurrent = (_) => reply.future;
    await show(tester, security);
    expectDigits(bob);
    reply.complete(mallory.key.base64);
    await settle(tester);
    expect(contacts.stateOf(bobId).record!.pending, mallory.key);
    expectStale();
    await close(tester);
  });

  testWidgets('询问弹窗开着时公钥变了又换回来：点确认也不生效', (tester) async {
    await prepare(tester);
    await show(tester, security);
    await tester.tap(find.text(t.t('safety_digits_match')));
    await settle(tester);
    await changeKey(tester, mallory);
    server.current[bobId] = bob.key.base64;
    unawaited(contacts.refresh(bobId));
    await settle(tester);
    expect(contacts.stateOf(bobId).record!.pending, isNull);
    await tester.tap(confirm);
    await settle(tester);
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
    expectStale();
    await close(tester);
  });

  testWidgets('记录变了但页面还没收到通知：确认时用的仍是屏幕上那把，不生效', (tester) async {
    await prepare(tester);
    final third = (await tester.runAsync(Person.create))!;
    await tester.runAsync(() => contacts.refresh(bobId));
    await changeKey(tester, mallory);
    await show(tester, security);
    await tester.tap(find.text(t.t('safety_confirm_change')));
    await settle(tester);
    final record = jsonDecode(keys.get(recordKey(uid, bobId)) as String) as Map;
    record['pending'] = third.key.base64;
    unawaited(keys.put(recordKey(uid, bobId), jsonEncode(record)));
    await tester.tap(confirm);
    await settle(tester);
    expect(contacts.stateOf(bobId).record!.current, bob.key);
    expect(contacts.stateOf(bobId).record!.pending, third.key);
    expectStale();
    await close(tester);
  });

  testWidgets('已验证的联系人有过变更：也提示', (tester) async {
    await prepare(tester);
    await tester.runAsync(() async {
      await contacts.refresh(bobId);
      await contacts.markVerified(bobId, verifiedKey: bob.key);
    });
    await show(tester, security);
    expect(find.text(t.t('safety_change_seen')), findsNothing);
    await changeKey(tester, mallory);
    server.current[bobId] = bob.key.base64;
    await show(tester, security);
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.verified);
    // 打开时从待确认换回了当前钥，先要重新核对
    await tester.tap(find.text(t.t('safety_recheck')));
    await settle(tester);
    expect(find.text(t.t('contact_verified')), findsOneWidget);
    expect(find.text(t.t('safety_change_seen')), findsOneWidget);

    await tester.tap(find.text(t.t('safety_change_dismiss')));
    await settle(tester);
    expect(find.text(t.t('safety_change_seen')), findsNothing);
    expect(find.text(t.t('contact_verified')), findsOneWidget);
    expect(contacts.stateOf(bobId).record!.changeSeen, isFalse);
    await close(tester);
  });

  testWidgets('身份只读：不显示数字、二维码和按钮，说明原因；查看期间变成只读也一样',
      (tester) async {
    void expectReadOnly() {
      expect(find.text(t.t('safety_read_only')), findsOneWidget);
      expect(find.textContaining(RegExp(r'^\d{5}$')), findsNothing);
      expect(find.byType(QrImageView), findsNothing);
      expect(find.bySubtype<ButtonStyleButton>(), findsNothing);
    }

    await prepare(tester);
    await tester.runAsync(() => contacts.refresh(bobId));
    await tester.runAsync(() => makeReadOnly(uid));
    await show(tester, security);
    expectReadOnly();
    await close(tester);

    await prepare(tester);
    await show(tester, security);
    expectDigits(bob);
    await tester.runAsync(() => makeReadOnly(uid));
    await settle(tester);
    expectReadOnly();
    await close(tester);
  });

  test('核对相关的文案三种语言都有，用词统一', () {
    for (final lang in AppLanguage.values) {
      final l = AppText(lang);
      final word = switch (lang) {
        AppLanguage.zh => '验证',
        AppLanguage.ja => '検証',
        AppLanguage.en => 'verified',
      };
      for (final key in [
        'contact_unverified',
        'contact_verified',
        'safety_verified_body',
        'safety_mark_verified',
        'safety_digits_match',
        'safety_mark_done',
        'safety_scan_match',
        'group_pending_hint_member',
        'group_pending_unverified_title',
        'group_pending_unverified_body',
        'safety_read_only',
      ]) {
        expect(l.t(key).toLowerCase(), contains(word), reason: '$lang $key');
      }
      expect(l.t('safety_recheck'), isNot('safety_recheck'));
      // 对未验证的联系人也显示，不能说「只有你们读得到」；
      // 通话信令还是明文时不能提通话
      for (final key in [
        'chat_e2ee_notice',
        'chat_e2ee_notice_calls',
        'group_e2ee_notice',
      ]) {
        expect(l.t(key), isNot(key));
        expect(l.t(key).split('\n'), hasLength(2), reason: '$lang $key');
        expect(l.t(key).toLowerCase(),
            isNot(matches(RegExp('已验证|verified|確認済み'))), reason: '$lang $key');
        expect(l.t(key).toLowerCase(),
            isNot(matches(RegExp('只有|only|だけ|のみ'))), reason: '$lang $key');
      }
      expect(l.t('chat_e2ee_notice').toLowerCase(),
          isNot(matches(RegExp('call|通话|通話'))));
    }
  });

  testWidgets('离线：用本机记录显示安全码', (tester) async {
    await prepare(tester);
    await tester.runAsync(() => contacts.refresh(bobId));
    server.offline = true;
    await show(tester, security);
    expectDigits(bob);
    expect(find.text(t.t('safety_offline')), findsOneWidget);
    await close(tester);
  });

  // 名字旁的图标：种类、图形、读屏文字
  void expectSecurity(
      WidgetTester tester, ChatSecurity kind, IconData icon, String label) {
    final found = find.byType(ChatSecurityIcon);
    expect(tester.widget<ChatSecurityIcon>(found).security, kind);
    expect(find.descendant(of: found, matching: find.byIcon(icon)),
        findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('(^|\n)${RegExp.escape(label)}(\n|\$)')),
        findsOneWidget);
  }

  void expectUnverified(WidgetTester tester) => expectSecurity(
      tester, ChatSecurity.locked, Icons.lock_rounded, '端到端加密，未验证');

  test('每种公钥状态都有图标，绿盾只给核对过的', () {
    const expected = {
      ContactKeyStatus.unknown: (ChatSecurity.locked, '端到端加密，未验证'),
      ContactKeyStatus.unverified: (ChatSecurity.locked, '端到端加密，未验证'),
      ContactKeyStatus.verified: (ChatSecurity.verified, '端到端加密，已验证'),
      ContactKeyStatus.changed: (ChatSecurity.warning, '密钥已变更'),
      ContactKeyStatus.unreadable: (ChatSecurity.warning, '密钥记录异常'),
    };
    expect(expected.keys, unorderedEquals(ContactKeyStatus.values));
    expected.forEach((status, want) {
      final icon = ChatSecurityIcon.contact(status, t);
      expect((icon.security, icon.label), want, reason: '$status');
    });
  });

  testWidgets('聊天页：未验证只标识；公钥变了换成阻断横幅，发不出去，点横幅去核对',
      (tester) async {
    await prepare(tester);
    await tester.runAsync(() => contacts.refresh(bobId));
    await show(tester, chat);
    final banner =
        t.t('contact_key_changed_banner').replaceAll('{name}', 'Bob');
    expectUnverified(tester);
    expect(find.text(banner), findsNothing);

    await changeKey(tester, mallory);
    await settle(tester);
    expect(find.text(banner), findsOneWidget);
    expectSecurity(tester, ChatSecurity.warning, Icons.warning_rounded,
        t.t('contact_key_changed_chip'));

    server.currentCalls.clear();
    await tester.enterText(find.byType(TextField), 'secret');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await settle(tester);
    expect(find.text(t.t('contact_key_changed_error')), findsOneWidget);
    expect(find.text('secret'), findsOneWidget);
    expect(server.calls, 0);

    await tester.tap(find.text(banner));
    await settle(tester);
    expect(find.byType(ContactSecurityScreen), findsOneWidget);
    await close(tester);
  });

  testWidgets('聊天页：本机记录损坏也是警告图标加横幅，发不出去', (tester) async {
    await prepare(tester);
    await tester.runAsync(() async {
      await contacts.refresh(bobId);
      final key = keys.keys.firstWhere((k) =>
          '$k'.startsWith(prefixOf(uid)) && '$k'.endsWith('_$bobId'));
      await keys.put(key, 'broken');
    });
    expect(contacts.stateOf(bobId).status, ContactKeyStatus.unreadable);
    await show(tester, chat);
    expectSecurity(tester, ChatSecurity.warning, Icons.warning_rounded,
        t.t('contact_key_unreadable_chip'));
    expect(
        find.text(t
            .t('contact_key_unreadable_banner')
            .replaceAll('{name}', 'Bob')),
        findsOneWidget);
    server.currentCalls.clear();
    await tester.enterText(find.byType(TextField), 'secret');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await settle(tester);
    expect(find.text(t.t('contact_key_unreadable_error')), findsOneWidget);
    expect(find.text('secret'), findsOneWidget);
    await close(tester);
  });

  group('聊天记录顶端的加密说明', () {
    final notice = find.byType(ChatE2eeNotice);
    Message msg(int id) => Message(
          id: id,
          messageKey: 'k$id',
          senderUserId: bobId,
          senderDeviceId: '',
          encryptedContent: 'x',
          decryptedContent: 'm$id',
          messageType: 1,
          isPreKeyMessage: false,
          sentAt: 1700000000 + id,
        );

    Future<_Pages> open(WidgetTester tester,
        {List<Message> older = const [],
        bool offline = false,
        SyncCoordinator Function()? sync,
        int count = 3}) async {
      final pages = _Pages()
        ..older = older
        ..offline = offline;
      await prepare(tester);
      await tester.runAsync(() async {
        await contacts.refresh(bobId);
        await MessageCacheService(account: prefixOf(uid)).saveChatMessages(
            convId, [for (var i = 0; i < count; i++) msg(10 + i).toJson()]);
      });
      await show(tester, chat, overrides: [
        messagesProvider.overrideWith((ref, key) =>
            MessagesNotifier(pages, key.conversationId, key.contactUserId,
                sync: sync?.call())),
      ]);
      return pages;
    }

    for (final id in [convId, null]) {
      testWidgets('空聊天（${id == null ? '还没有会话' : '没有消息'}）：只有一张小卡片，点了进安全码页',
          (tester) async {
        await prepare(tester);
        await tester.runAsync(() => contacts.refresh(bobId));
        await show(
            tester,
            ChatScreen(
                contactId: bobId, contactName: 'Bob', conversationId: id),
            overrides: [
              messagesProvider.overrideWith((ref, key) => MessagesNotifier(
                  _Pages(), key.conversationId, key.contactUserId)),
            ]);
        expect(notice, findsOneWidget);
        expect(find.byType(EmptyState), findsNothing);
        expect(find.textContaining(t.t('no_messages')), findsNothing);
        final words = tester
            .widget<RichText>(
                find.descendant(of: notice, matching: find.byType(RichText)).first)
            .text
            .toPlainText(includePlaceholders: false);
        expect(words, t.t('chat_e2ee_notice_calls'));
        // 键盘弹起、屏幕很矮时也不溢出
        tester.view.physicalSize = const Size(375, 330);
        await settle(tester);
        expect(tester.takeException(), isNull);
        await tester.tap(notice);
        await settle(tester);
        expect(find.byType(ContactSecurityScreen), findsOneWidget);
        await close(tester);
      });
    }

    testWidgets('不满一屏：确认没有更早的才显示，在最早一条上面，点了进安全码页',
        (tester) async {
      final pages = await open(tester, older: [msg(4), msg(5)]);
      expect(pages.before, [10, 4]);
      expect(find.text('m4'), findsOneWidget);
      expect(notice, findsOneWidget);
      expect(tester.getRect(notice).bottom,
          lessThan(tester.getRect(find.text('m4')).top));
      await tester.tap(notice);
      await settle(tester);
      expect(find.byType(ContactSecurityScreen), findsOneWidget);
      await close(tester);
    });

    Future<void> reconnect(WidgetTester tester) async {
      String seg(Object m) => base64Url.encode(utf8.encode(jsonEncode(m)));
      await tester.runAsync(() => Hive.box(AppConfig.userBox).put(
          'token', '${seg({'a': 1})}.${seg({'exp': 9999999999})}.signature'));
      addTearDown(() => Hive.box(AppConfig.userBox).delete('token'));
      final ws = WebSocketService()..resetForTest();
      ws.channelFactory = (_) => _Channel();
      addTearDown(ws.resetForTest);
      await tester.runAsync(ws.connect);
      await settle(tester);
    }

    testWidgets('断网：只请求一次，键盘弹起也不再请求，隔几秒才能重试', (tester) async {
      final pages = await open(tester, offline: true);
      expect(find.text('m10'), findsOneWidget);
      expect(notice, findsNothing);
      expect(pages.before, [10]);
      Future<void> keyboard(double height) async {
        tester.view.viewInsets = FakeViewPadding(bottom: height);
        await settle(tester);
      }

      await keyboard(300);
      expect(pages.before, [10]);
      await tester.pump(MessagesNotifier.historyRetryDelay);
      expect(pages.before, [10]);
      await keyboard(0);
      expect(pages.before, [10, 10]);
      expect(notice, findsNothing);
      await close(tester);
    });

    testWidgets('恢复网络：重连后马上补查一次，说明出现；再重连不再查', (tester) async {
      final pages = await open(tester, offline: true);
      expect(pages.before, [10]);
      pages.offline = false;
      await reconnect(tester);
      expect(pages.before, [10, 10]);
      expect(notice, findsOneWidget);
      await reconnect(tester);
      expect(pages.before, [10, 10]);
      WebSocketService().disconnect();
      await close(tester);
    });

    testWidgets('第一次同步没结束不补历史，新消息先到', (tester) async {
      final gate = Completer<void>();
      final server = FakeSyncServer()
        ..private[convId] = [for (var i = 10; i < 14; i++) msg(i)]
        ..onCall = (_) => gate.future;
      final pages = await open(tester, sync: () => _Sync(server, uid));
      expect(find.text('m10'), findsOneWidget);
      expect(server.calls, isNotEmpty);
      expect(pages.before, isEmpty);
      expect(notice, findsNothing);
      gate.complete();
      await settle(tester);
      expect(find.text('m13'), findsOneWidget);
      expect(pages.before, [10]);
      expect(notice, findsOneWidget);
      await close(tester);
    });

    testWidgets('重建缓存后列表变短：说明消失，重新确认到顶才回来', (tester) async {
      final server = FakeSyncServer()
        ..private[convId] = [for (var i = 10; i < 13; i++) msg(i)];
      late _Sync sync;
      final pages =
          await open(tester, sync: () => sync = _Sync(server, uid));
      expect(notice, findsOneWidget);
      pages.offline = true;
      unawaited(sync.live.replace([msg(12)]));
      await settle(tester);
      expect(find.text('m10'), findsNothing);
      expect(find.text('m12'), findsOneWidget);
      expect(notice, findsNothing);

      pages
        ..offline = false
        ..older = [msg(10), msg(11)];
      await reconnect(tester);
      expect(find.text('m10'), findsOneWidget);
      expect(notice, findsOneWidget);
      WebSocketService().disconnect();
      await close(tester);
    });

    testWidgets('满屏：滚到最上面才看得到，随消息滚走', (tester) async {
      await open(tester, count: 80);
      expect(notice, findsNothing);
      for (var i = 0; i < 6; i++) {
        await tester.drag(find.byType(ListView), const Offset(0, 1200));
        await settle(tester);
      }
      expect(notice, findsOneWidget);
      expect(tester.getRect(notice).top,
          greaterThan(tester.getRect(find.byType(ChatHeader)).bottom));
      await tester.drag(find.byType(ListView), const Offset(0, -1000));
      await settle(tester);
      expect(notice.hitTestable(), findsNothing);
      await close(tester);
    });
  });

  group('聊天页顶栏', () {
    final header = find.byType(ChatDesktopHeader);
    final icon = find.byType(ChatSecurityIcon);

    Future<void> showDesktop(WidgetTester tester, Widget screen,
        {double width = 1000}) async {
      DesktopLayout.debugOverride = true;
      addTearDown(() => DesktopLayout.debugOverride = null);
      await show(tester, screen);
      tester.view.physicalSize = Size(width, 700);
      await settle(tester);
    }

    // 消息列表给顶部浮层留的空白
    double topGap(WidgetTester tester) => tester
        .widget<Padding>(find
            .ancestor(of: find.byType(ChatE2eeNotice), matching: find.byType(Padding))
            .first)
        .padding
        .resolve(TextDirection.ltr)
        .top;

    testWidgets('桌面：图标在名字右边，有悬停提示，点击进资料页，再进安全码页',
        (tester) async {
      await prepare(tester);
      await tester.runAsync(() => contacts.refresh(bobId));
      await showDesktop(tester, chat);
      expectUnverified(tester);
      expect(
          tester
              .widget<Tooltip>(
                  find.descendant(of: icon, matching: find.byType(Tooltip)))
              .message,
          '端到端加密，未验证');
      expect(find.descendant(of: header, matching: find.textContaining('加密')),
          findsNothing);
      expect(topGap(tester), 52);

      unawaited(contacts.markVerified(bobId, verifiedKey: bob.key));
      await settle(tester);
      expectSecurity(tester, ChatSecurity.verified, Icons.verified_user_rounded,
          '端到端加密，已验证');
      expect(tester.widget<Icon>(find.byIcon(Icons.verified_user_rounded)).color,
          TgChatColors.of(tester.element(header)).glassVerified);

      await tester.tap(icon);
      await settle(tester);
      expect(find.byType(ContactInfoScreen), findsOneWidget);
      expect(find.text(t.t('contact_verified')), findsOneWidget);
      await tester.tap(find.text(t.t('safety_title')));
      await settle(tester);
      expect(find.byType(ContactSecurityScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('桌面公钥变了：阻断横幅还在，限宽居中，列表跟着让位', (tester) async {
      await prepare(tester);
      await tester.runAsync(() => contacts.refresh(bobId));
      await showDesktop(tester, chat, width: 1400);
      await changeKey(tester, mallory);
      final banner = find.ancestor(
          of: find.text(t
              .t('contact_key_changed_banner')
              .replaceAll('{name}', 'Bob')),
          matching: find.byType(InkWell));
      final rect = tester.getRect(banner);
      expect(rect.width, lessThanOrEqualTo(480));
      expect(rect.center.dx, moreOrLessEquals(700, epsilon: 1));
      expect(topGap(tester), greaterThanOrEqualTo(rect.bottom));
      expectSecurity(tester, ChatSecurity.warning, Icons.warning_rounded,
          t.t('contact_key_changed_chip'));

      await tester.tap(banner);
      await settle(tester);
      expect(find.byType(ContactSecurityScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('窄栏、长名字、三种语言：只省略名字，图标完整、同一行居中',
        (tester) async {
      final longName = 'Bartholomew ' * 6;
      for (final desktop in [true, false]) {
        for (final language in AppLanguage.values) {
          await prepare(tester);
          await tester.runAsync(() async {
            await settings.put('app_language', language.name);
            await contacts.refresh(bobId);
          });
          final screen = ChatScreen(
              conversationId: convId, contactId: bobId, contactName: longName);
          if (desktop) {
            await showDesktop(tester, screen, width: 400);
          } else {
            DesktopLayout.debugOverride = null;
            await show(tester, screen);
          }
          final bar = desktop ? header : find.byType(ChatHeader);
          final name =
              find.descendant(of: bar, matching: find.text(longName));
          final reason = '$desktop ${language.name}';
          expect(
              tester
                  .renderObject<RenderParagraph>(find.descendant(
                      of: name, matching: find.byType(RichText)))
                  .didExceedMaxLines,
              isTrue,
              reason: reason);
          final rect = tester.getRect(icon), nameRect = tester.getRect(name);
          expect(rect.size, const Size(13, 13), reason: reason);
          expect(rect.left, greaterThanOrEqualTo(nameRect.right));
          expect(rect.center.dy, moreOrLessEquals(nameRect.center.dy, epsilon: 1));
          final capsule = tester.getRect(
              find.ancestor(of: icon, matching: find.byType(InkWell)).first);
          expect(rect.right, lessThan(capsule.right - 10), reason: reason);
          expect(tester.takeException(), isNull);
          await close(tester);
        }
      }
    });

    for (final (name, theme) in [
      ('经典蓝', AppSkin.classicBlueTheme()),
      ('夜间', AppSkin.classicNightTheme()),
    ]) {
      testWidgets('手机$name：灰绿橙三种图标在玻璃底上都看得清', (tester) async {
        await prepare(tester);
        await show(tester, chat, theme: theme);
        final glass = tester
            .widgetList<DecoratedBox>(find.descendant(
                of: find
                    .ancestor(of: icon, matching: find.byType(GlassSurface))
                    .first,
                matching: find.byType(DecoratedBox)))
            .map((b) => b.decoration)
            .whereType<BoxDecoration>()
            .firstWhere((d) => d.color != null)
            .color!;
        final at = tester.getCenter(icon);
        final meta = theme.extension<ChatBubbleMeta>()!;
        final colors = TgChatColors.forTheme(theme);
        // 顶栏下面可能是背景，也可能滚过两种气泡
        for (final (where, under) in [
          (
            '背景',
            ChatWallpaperPalette.of(theme)!.colorAt(at.dx / 400, at.dy / 1400)
          ),
          ('发出的气泡', meta.sentBgColor),
          ('收到的气泡', meta.receivedBgColor),
        ]) {
          final back = Color.alphaBlend(glass, under).computeLuminance();
          for (final color in [
            colors.glassSecondary,
            colors.glassVerified,
            colors.glassWarning,
          ]) {
            final l = [color.computeLuminance(), back]..sort();
            expect((l[1] + 0.05) / (l[0] + 0.05), greaterThanOrEqualTo(3),
                reason: '$where $color');
          }
        }
        await close(tester);
      });
    }

    testWidgets('手机：没有整条，点图标进资料页；密钥变了横幅占满宽', (tester) async {
      await prepare(tester);
      await tester.runAsync(() => contacts.refresh(bobId));
      await show(tester, chat);
      expect(header, findsNothing);
      expectUnverified(tester);
      expect(topGap(tester), ChatHeader.height);
      await tester.tap(icon);
      await settle(tester);
      expect(find.byType(ContactInfoScreen), findsOneWidget);
      expect(find.text(t.t('contact_unverified')), findsOneWidget);
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await settle(tester);
      await changeKey(tester, mallory);
      final banner = find.text(
          t.t('contact_key_changed_banner').replaceAll('{name}', 'Bob'));
      final box = find.ancestor(of: banner, matching: find.byType(InkWell));
      expect(tester.getSize(box).width, 380);
      expect(topGap(tester), greaterThanOrEqualTo(tester.getRect(box).bottom));
      await close(tester);
    });
  });

  group('只读', () {
    const readPath = '/messages/conversation-read';

    testWidgets('进聊天页和回前台：不上报已读、不连 WebSocket；平时会',
        (tester) async {
      var connects = 0;
      final ws = WebSocketService()..resetForTest();
      ws.channelFactory = (_) {
        connects++;
        throw Exception('no network');
      };
      addTearDown(ws.resetForTest);
      String seg(Object m) => base64Url.encode(utf8.encode(jsonEncode(m)));
      await tester.runAsync(() => Hive.box(AppConfig.userBox).put(
          'token', '${seg({'a': 1})}.${seg({'exp': 9999999999})}.signature'));
      addTearDown(() => Hive.box(AppConfig.userBox).delete('token'));
      for (final readOnly in [false, true]) {
        await prepare(tester);
        if (readOnly) await tester.runAsync(() => makeReadOnly(uid));
        DebugLogBuffer.instance.clear();
        connects = 0;
        await show(tester, chat);
        backgroundAndResume(tester);
        await settle(tester);
        expect(requestCount(readPath), readOnly ? 0 : greaterThan(0));
        expect(connects, readOnly ? 0 : greaterThan(0));
        ws.disconnect();
        await close(tester);
      }
    });

    testWidgets('清未读：只清本地，不上报', (tester) async {
      for (final readOnly in [false, true]) {
        await prepare(tester);
        if (readOnly) await tester.runAsync(() => makeReadOnly(uid));
        DebugLogBuffer.instance.clear();
        final list = _Conversations();
        await settle(tester);
        expect(list.clearUnread(bobId), isTrue);
        expect(list.state.value!.single.unreadCount, 0);
        await settle(tester);
        expect(requestCount(readPath), readOnly ? 0 : 1);
        list.dispose();
      }
      await close(tester);
    });

    testWidgets('附件、语音、拨号都在入口拦下', (tester) async {
      await prepare(tester);
      await tester.runAsync(() => makeReadOnly(uid));
      final picker = FakeFilePicker('/nonexistent');
      FilePicker.platform = picker;
      await show(tester, chat);
      for (final entry in ['take_photo', 'pick_from_gallery', 'attach_file',
          'voice_call']) {
        await tester.tap(entry == 'voice_call'
            ? find.byType(SkinAvatar)
            : find.byIcon(Icons.attach_file_rounded));
        await settle(tester);
        await tester.tap(find.text(t.t(entry)));
        await settle(tester);
        expect(find.text(t.t('identity_read_only')), findsOneWidget,
            reason: entry);
        await tester.pump(const Duration(seconds: 3));
        await settle(tester);
      }
      expect(find.byType(CallScreen), findsNothing);
      // 拨号在资料页里，回到聊天页
      await tester.tap(find.byType(SettingsBackButton));
      await settle(tester);
      expect(picker.calls, 0);
      await tester.tap(find.byType(VoiceRecorderButton));
      await tester.pump();
      expect(find.byType(VoiceRecordingPanel), findsNothing);
      await close(tester);
    });

    testWidgets('选文件期间变成只读：不上传；平时会上传', (tester) async {
      final file = (await tester.runAsync(() async {
        final dir = await Directory.systemTemp.createTemp('pick');
        return File('${dir.path}/a.txt').writeAsString('x');
      }))!;
      for (final readOnly in [false, true]) {
        await prepare(tester);
        FilePicker.platform = FakeFilePicker(file.path,
            beforeReturn: () async {
          // 不走写入锁：在假时钟里排过队，之后的用例会一直等它
            if (readOnly) {
              await keys.put('${prefixOf(uid)}identity_mismatch', true);
            }
        });
        DebugLogBuffer.instance.clear();
        await show(tester, chat);
        await tester.tap(find.byIcon(Icons.attach_file_rounded));
        await settle(tester);
        await tester.tap(find.text(t.t('attach_file')));
        await settle(tester);
        expect(requestCount('/messages/upload'), readOnly ? 0 : 1);
        await close(tester);
      }
    });
  });

  testWidgets('未确认密钥的消息：先占位，主动查看后一直标注，不落盘；确认后标注消失',
      (tester) async {
    await prepare(tester);
    await tester.runAsync(() async {
      await contacts.refresh(bobId);
      server.byFingerprint[mallory.fp] = mallory.key.base64;
      await MessageCacheService().saveChatMessages(convId, [
        Message(
          id: 1,
          messageKey: 'm1',
          senderUserId: bobId,
          senderDeviceId: 'd',
          encryptedContent: await mallory.sealTo(me.key, 'who am i'),
          messageType: AppConfig.messageTypeText,
          isPreKeyMessage: false,
          sentAt: 1000,
        ).toJson(),
      ]);
    });
    await show(tester, chat);
    expect(find.text(t.t('msg_unconfirmed_key')), findsOneWidget);
    expect(server.fingerprintCalls, isEmpty);

    await tester.tap(find.text(t.t('msg_unconfirmed_key')));
    await settle(tester);
    await tester.tap(find.text(t.t('msg_unconfirmed_view')));
    await settle(tester);
    expect(find.text('who am i'), findsOneWidget);
    expect(find.text(t.t('msg_unconfirmed_label')), findsOneWidget);
    Future<Map<String, dynamic>> cached() async =>
        (await MessageCacheService().getChatMessages(convId)).single;
    expect((await tester.runAsync(cached))!.containsKey('decrypted_content'),
        isFalse);

    await changeKey(tester, mallory);
    unawaited(contacts.confirmChange(bobId, shownKey: mallory.key));
    await settle(tester);
    expect(find.text('who am i'), findsOneWidget);
    expect(find.text(t.t('msg_unconfirmed_label')), findsNothing);
    await close(tester);
  });

  group('安全码页布局', () {
    void useMac(bool mac) {
      DesktopLayout.debugOverride = mac;
      addTearDown(() => DesktopLayout.debugOverride = null);
    }

    double extent(WidgetTester tester) => tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .maxScrollExtent;

    Finder qr() => find.byType(QrImageView);
    Finder digit() => find.textContaining(RegExp(r'^\d{5}$')).first;

    // 窗口本身，以及去掉左栏后的右栏
    for (final size in const [
      Size(1298, 779),
      Size(1000, 667),
      Size(966, 779),
      Size(668, 667),
    ]) {
      testWidgets('Mac ${size.width}×${size.height}：左二维码右数字，三种语言都不用滚动',
          (tester) async {
        useMac(true);
        // 测试字体的字母是整格宽，会多折行；用打包的等宽字体，仍比系统字体宽
        await tester.runAsync(() => (FontLoader('IBM Plex Mono')
              ..addFont(File('assets/fonts/IBMPlexMono-Regular.ttf')
                  .readAsBytes()
                  .then((b) => ByteData.sublistView(b))))
            .load());
        final base = AppSkin.classicBlueTheme();
        final theme = base.copyWith(
            textTheme: base.textTheme.apply(fontFamily: 'IBM Plex Mono'));
        await prepare(tester);
        await tester.runAsync(() => contacts.refresh(bobId));
        for (final verified in [false, true]) {
          if (verified) {
            unawaited(contacts.markVerified(bobId, verifiedKey: bob.key));
            await settle(tester);
          }
          for (final lang in AppLanguage.values) {
            await tester.runAsync(() => settings.put('app_language', lang.code));
            await show(tester, security, size: size, theme: theme);
            expect(tester.takeException(), isNull);
            expect(extent(tester), 0, reason: '$lang');
            expect(tester.getRect(qr()).right,
                lessThan(tester.getRect(digit()).left));
            final button = find.text(
                AppText(lang).t(verified ? 'safety_scan' : 'safety_digits_match'));
            expect(tester.getRect(button).bottom, lessThan(size.height));
          }
        }
        await close(tester);
      });
    }

    testWidgets('手机：上下排列；三种语言、超长名字、两倍字号都不溢出，能滚到按钮', (tester) async {
      useMac(false);
      await prepare(tester);
      await tester.runAsync(() => contacts.refresh(bobId));
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      for (final lang in AppLanguage.values) {
        await tester.runAsync(() => settings.put('app_language', lang.code));
        await show(
            tester,
            ContactSecurityScreen(
                contactId: bobId, contactName: 'Bartholomew' * 12),
            size: const Size(375, 667));
        expect(tester.takeException(), isNull);
        expect(tester.getRect(qr()).bottom,
            lessThan(tester.getRect(digit()).top));
        await tester
            .ensureVisible(find.text(AppText(lang).t('safety_digits_match')));
        expect(tester.takeException(), isNull);
      }
      await close(tester);
    });

    testWidgets('没核对过时，除了标记按钮哪里都不出现「已验证」和对勾', (tester) async {
      await prepare(tester);
      for (final lang in AppLanguage.values) {
        await tester.runAsync(() => settings.put('app_language', lang.code));
        final l = AppText(lang);
        await show(tester, security);
        expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
        expect(find.text(l.t('contact_unverified')), findsOneWidget);
        expect(find.byIcon(Icons.check_rounded), findsNothing);
        final word = l.t('contact_verified').toLowerCase();
        final hits = [
          for (final e in find.byType(Text).evaluate())
            if (((e.widget as Text).data ?? '').toLowerCase().contains(word) &&
                (e.widget as Text).data != l.t('contact_unverified'))
              (e.widget as Text).data
        ];
        expect(hits, [l.t('safety_digits_match')], reason: '$lang');
      }
      await close(tester);
    });

    testWidgets('取消确认不会标记；验证后显示对勾，没有标记按钮', (tester) async {
      await prepare(tester);
      await show(tester, security);
      await tester.tap(find.text(t.t('safety_digits_match')));
      await settle(tester);
      await tester.tap(find.text(t.t('cancel')));
      await settle(tester);
      expect(contacts.stateOf(bobId).status, ContactKeyStatus.unverified);
      expect(find.byIcon(Icons.check_rounded), findsNothing);
      unawaited(contacts.markVerified(bobId, verifiedKey: bob.key));
      await settle(tester);
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
      expect(find.text(t.t('safety_digits_match')), findsNothing);
      expect(find.text(t.t('safety_scan')), findsOneWidget);
      await close(tester);
    });

    testWidgets('变更、记录损坏、没有密钥、只读：不画锁和对勾', (tester) async {
      void expectNoLock() {
        expect(find.byIcon(Icons.lock_rounded), findsNothing);
        expect(find.byIcon(Icons.check_rounded), findsNothing);
        expect(qr(), findsNothing);
        expect(find.text(t.t('safety_digits_match')), findsNothing);
      }

      await prepare(tester);
      await tester.runAsync(() async {
        await contacts.refresh(bobId);
        await contacts.markVerified(bobId, verifiedKey: bob.key);
      });
      await changeKey(tester, mallory);
      await show(tester, security);
      expect(find.text(t.t('contact_key_changed_chip')), findsOneWidget);
      expect(
          find.text(
              t.t('safety_changed_body').replaceAll('{name}', 'Bob')),
          findsOneWidget);
      expectNoLock();
      unawaited(keys.put(recordKey(uid, bobId), 'broken'));
      await show(tester, security);
      expect(find.text(t.t('contact_key_unreadable_chip')), findsOneWidget);
      expect(find.text(t.t('safety_rebuild')), findsOneWidget);
      expectNoLock();
      await close(tester);

      await prepare(tester);
      server.offline = true;
      await show(tester, security);
      expect(find.text(t.t('safety_unknown_body')), findsOneWidget);
      expect(find.text(t.t('retry')), findsOneWidget);
      expectNoLock();
      await close(tester);

      await prepare(tester);
      await tester.runAsync(() async {
        await contacts.refresh(bobId);
        await contacts.markVerified(bobId, verifiedKey: bob.key);
        await makeReadOnly(uid);
      });
      await show(tester, security);
      expect(find.text(t.t('contact_verified')), findsNothing);
      expectNoLock();
      await close(tester);
    });

    testWidgets('读屏一组一组念，每组逐位念', (tester) async {
      final handle = tester.ensureSemantics();
      await prepare(tester);
      await show(tester, security);
      expect(find.bySemanticsLabel(RegExp(r'^\d( \d){4}$')), findsNWidgets(12));
      handle.dispose();
      await close(tester);
    });

    testWidgets('减弱动态效果时连线直接到位', (tester) async {
      await prepare(tester);
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      await show(tester, security);
      expect(
          tester
              .widget<TweenAnimationBuilder<double>>(
                  find.byType(TweenAnimationBuilder<double>).first)
              .duration,
          Duration.zero);
      await close(tester);
    });

    testWidgets('加载中：没有状态胶囊、锁和对勾', (tester) async {
      await prepare(tester);
      await tester.runAsync(() async {
        await contacts.refresh(bobId);
        await contacts.markVerified(bobId, verifiedKey: bob.key);
      });
      await show(tester, security, settled: false);
      expect(find.byType(SafetyHeader), findsOneWidget);
      expect(find.byType(QrImageView), findsNothing);
      for (final key in [
        'contact_verified',
        'contact_unverified',
        'contact_key_changed_chip',
        'contact_key_unreadable_chip',
      ]) {
        expect(find.text(t.t(key)), findsNothing);
      }
      // 只有自己头像可能用到的人像图标
      expect(
          find.descendant(
              of: find.byType(SafetyHeader),
              matching: find.byWidgetPredicate(
                  (w) => w is Icon && w.icon != Icons.person_rounded)),
          findsNothing);
      await settle(tester);
      expect(find.text(t.t('contact_verified')), findsOneWidget);
      await close(tester);
    });

    testWidgets('宽窗口两倍字号：三种语言、超长名字、两组安全码都不溢出，名字显示全', (tester) async {
      useMac(true);
      await prepare(tester);
      await tester.runAsync(() => contacts.refresh(bobId));
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      final page = ContactSecurityScreen(
          contactId: bobId, contactName: '${'Bartholomew' * 8}甲');
      for (final conflict in [false, true]) {
        if (conflict) {
          unawaited(contacts.mergeRemoteRecords(
              {bobId: SyncedIdentityRecord(current: mallory.key)},
              asUserId: uid));
          await settle(tester);
        }
        for (final lang in AppLanguage.values) {
          await tester.runAsync(() => settings.put('app_language', lang.code));
          await show(tester, page, size: const Size(668, 667));
          expect(tester.takeException(), isNull);
          expect(find.byType(SafetyDigits), findsNWidgets(conflict ? 2 : 1));
          final name = tester.renderObject<RenderParagraph>(find.descendant(
              of: find.text(page.contactName),
              matching: find.byType(RichText)));
          expect((name.maxLines, name.didExceedMaxLines), (null, false));
        }
      }
      await close(tester);
    });

    testWidgets('二维码有三种语言的读屏说明', (tester) async {
      final handle = tester.ensureSemantics();
      await prepare(tester);
      for (final lang in AppLanguage.values) {
        await tester.runAsync(() => settings.put('app_language', lang.code));
        await show(tester, security);
        final label =
            AppText(lang).t('safety_qr_label').replaceAll('{name}', 'Bob');
        expect(label, contains('Bob'));
        expect(find.bySemanticsLabel(label), findsOneWidget);
      }
      handle.dispose();
      await close(tester);
    });

    for (final (name, theme) in [
      ('经典蓝', AppSkin.classicBlueTheme()),
      ('夜间', AppSkin.classicNightTheme()),
    ]) {
      testWidgets('$name：胶囊文字对比度够；正在变更等四种是红色，换回来的不是', (tester) async {
        final error = theme.colorScheme.error;

        void expectPill(String key) {
          final label = find.text(t.t(key));
          final text = tester.widget<Text>(label);
          final box = tester
              .widget<Container>(find
                  .ancestor(of: label, matching: find.byType(Container))
                  .first)
              .decoration as BoxDecoration;
          final ground = Color.alphaBlend(box.color!,
              SettingsColors.background(tester.element(label)));
          final a = text.style!.color!.computeLuminance();
          final b = ground.computeLuminance();
          final ratio = a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
          expect(ratio, greaterThanOrEqualTo(4.5), reason: key);
        }

        void expectRed() {
          expect(tester.widget<Icon>(find.byIcon(Icons.priority_high_rounded)).color,
              error);
          expect(tester.widget<SafetyNotice>(find.byType(SafetyNotice)).color,
              error);
        }

        await prepare(tester);
        await show(tester, security, theme: theme);
        expectPill('contact_unverified');
        await changeKey(tester, mallory);
        expectStale();
        expectRed();
        await show(tester, security, theme: theme);
        expectPill('contact_key_changed_chip');
        expectRed();

        server.current[bobId] = bob.key.base64;
        unawaited(contacts.refresh(bobId));
        await settle(tester);
        await show(tester, security, theme: theme);
        final seen = tester.widget<SafetyNotice>(find.byType(SafetyNotice));
        expect(seen.paragraphs, [t.t('safety_change_seen')]);
        expect(seen.color, isNot(error));

        unawaited(contacts.markVerified(bobId, verifiedKey: bob.key));
        await settle(tester);
        expectPill('contact_verified');
        unawaited(contacts.mergeRemoteRecords(
            {bobId: SyncedIdentityRecord(current: mallory.key)},
            asUserId: uid));
        await settle(tester);
        await show(tester, security, theme: theme);
        expect(find.text(t.t('md_record_conflict')), findsOneWidget);
        expectRed();
        unawaited(keys.put(recordKey(uid, bobId), 'broken'));
        await show(tester, security, theme: theme);
        expectPill('contact_key_unreadable_chip');
        await close(tester);

        await prepare(tester);
        await tester.runAsync(() async {
          await contacts.refresh(bobId);
          await makeReadOnly(uid);
        });
        await show(tester, security, theme: theme);
        expectRed();
        await close(tester);
      });
    }
  });
}
