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
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/contact_key_service.dart';
import 'package:bat_talk/services/e2ee/safety_number.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/message_cache_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/e2ee/identity_key_record.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/screens/chat/contact_info_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_composer.dart';
import 'package:bat_talk/ui/screens/chat/widgets/voice_recorder_button.dart';
import 'package:bat_talk/ui/screens/security/contact_security_screen.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/widgets/empty_state.dart';
import 'package:bat_talk/ui/widgets/sonar/encryption_hairline.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/utils/debug_log_buffer.dart';
import 'package:file_picker/file_picker.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:bat_talk/ui/theme/tg_chat_metrics.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'contact_key_test_helpers.dart';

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
      {ThemeData? theme}) async {
    mockPlugins();
    tester.view.physicalSize = const Size(400, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      overrides: [
        userIdProvider.overrideWithValue(uid),
        friendServiceProvider.overrideWithValue(_NoFriends()),
      ],
      child: MaterialApp(
          theme: theme ?? AppSkin.classicBlueTheme(), home: screen),
    ));
    await settle(tester);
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
    expect(find.text(t.t('safety_scan')), findsNothing);
  }

  const security = ContactSecurityScreen(contactId: bobId, contactName: 'Bob');
  const chat =
      ChatScreen(conversationId: convId, contactId: bobId, contactName: 'Bob');
  final confirm = find.widgetWithText(FilledButton, t.t('confirm'));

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
      await tester.tap(find.text(t.t('safety_mark_verified')));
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
    await tester.tap(find.text(t.t('safety_mark_verified')));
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
      // 聊天栏对未验证的联系人也显示这句，不能说「只有你们读得到」
      expect(l.t('sonar_chat_e2ee'), isNot(contains('{name}')));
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

  testWidgets('聊天页：未验证只标识；公钥变了换成阻断横幅，发不出去，点横幅去核对',
      (tester) async {
    await prepare(tester);
    await tester.runAsync(() => contacts.refresh(bobId));
    await show(tester, chat);
    final banner =
        t.t('contact_key_changed_banner').replaceAll('{name}', 'Bob');
    expect(find.text(t.t('contact_unverified')), findsOneWidget);
    expect(find.text(banner), findsNothing);

    await changeKey(tester, mallory);
    await settle(tester);
    expect(find.text(banner), findsOneWidget);
    expect(find.text(t.t('sonar_chat_e2ee').replaceAll('{name}', 'Bob')),
        findsNothing);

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

  group('桌面聊天页顶栏', () {
    final e2ee = t.t('sonar_chat_e2ee');
    final header = find.byType(ChatDesktopHeader);
    final hairline = find.byType(EncryptionHairline);
    Finder inHeader(String s) =>
        find.descendant(of: header, matching: find.textContaining(s));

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
            .ancestor(of: find.byType(EmptyState), matching: find.byType(Padding))
            .first)
        .padding
        .resolve(TextDirection.ltr)
        .top;

    testWidgets('没有整行条，状态在胶囊里，点击进资料页，再进安全码页', (tester) async {
      await prepare(tester);
      await tester.runAsync(() => contacts.refresh(bobId));
      await showDesktop(tester, chat);
      expect(hairline, findsNothing);
      expect(inHeader(e2ee), findsOneWidget);
      expect(inHeader(t.t('contact_unverified')), findsOneWidget);
      expect(topGap(tester), 52);

      unawaited(contacts.markVerified(bobId, verifiedKey: bob.key));
      await settle(tester);
      expect(inHeader(t.t('contact_unverified')), findsNothing);
      final verified = inHeader(t.t('contact_verified'));
      expect(tester.widget<Text>(verified).style!.color,
          TgChatColors.of(tester.element(header)).glassAccent);

      await tester.tap(verified);
      await settle(tester);
      expect(find.byType(ContactInfoScreen), findsOneWidget);
      await tester.tap(find.text(t.t('safety_title')));
      await settle(tester);
      expect(find.byType(ContactSecurityScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('公钥变了：阻断横幅还在，限宽居中，列表跟着让位', (tester) async {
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
      expect(inHeader(e2ee), findsNothing);
      expect(inHeader(t.t('contact_key_changed_chip')), findsOneWidget);

      await tester.tap(banner);
      await settle(tester);
      expect(find.byType(ContactSecurityScreen), findsOneWidget);
      await close(tester);
    });

    testWidgets('窄栏、长名字、三种语言：未验证都完整显示', (tester) async {
      for (final language in AppLanguage.values) {
        await prepare(tester);
        await tester.runAsync(() async {
          await settings.put('app_language', language.name);
          await contacts.refresh(bobId);
        });
        await showDesktop(
            tester,
            ChatScreen(
                conversationId: convId,
                contactId: bobId,
                contactName: 'Bartholomew ' * 6),
            width: 400);
        final status = inHeader(AppText(language).t('contact_unverified'));
        expect(status, findsOneWidget, reason: language.name);
        final paragraph = tester.renderObject<RenderParagraph>(
            find.descendant(of: status, matching: find.byType(RichText)));
        expect(paragraph.didExceedMaxLines, isFalse, reason: language.name);
        expect(tester.getRect(status).right,
            lessThan(tester.getRect(header).right - 10));
        expect(tester.takeException(), isNull);
        await close(tester);
      }
    });

    testWidgets('手机不变：仍是单独一条', (tester) async {
      await prepare(tester);
      await tester.runAsync(() => contacts.refresh(bobId));
      await show(tester, chat);
      expect(header, findsNothing);
      expect(hairline, findsOneWidget);
      expect(tester.getSize(hairline).width, 380);
      expect(topGap(tester), greaterThan(80));
      await changeKey(tester, mallory);
      final banner = find.text(
          t.t('contact_key_changed_banner').replaceAll('{name}', 'Bob'));
      expect(
          tester
              .getSize(find.ancestor(of: banner, matching: find.byType(InkWell)))
              .width,
          380);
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
}
