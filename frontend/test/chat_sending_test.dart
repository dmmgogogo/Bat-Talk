// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 聊天页发送和群状态刷新：排队发送、失败放回、会话预览、等待群密钥提示、入群提示去重。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bat_talk/models/user_profile.dart';
import 'package:bat_talk/providers/user_provider.dart';
import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/services/desktop_prefs.dart';
import 'package:bat_talk/services/chat_visibility.dart';
import 'package:bat_talk/main.dart' show debugOpenNotification, navigatorKey;
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/friend_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/models/message_model.dart';
import 'package:bat_talk/providers/chat_list_provider.dart';
import 'package:bat_talk/providers/friend_provider.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/attachment_service.dart';
import 'package:bat_talk/services/call_control.dart';
import 'package:bat_talk/services/call_media.dart';
import 'package:bat_talk/services/call_service.dart';
import 'package:bat_talk/services/call_signaling.dart';
import 'package:bat_talk/services/chat_drafts.dart';
import 'package:bat_talk/services/e2ee/message_codec_v3.dart';
import 'package:bat_talk/services/friend_service.dart';
import 'package:bat_talk/services/group_key_distributor.dart';
import 'package:bat_talk/services/desktop_notifier.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/identity_record_sync_service.dart';
import 'package:bat_talk/services/local_store.dart';
import 'package:bat_talk/services/message_id_ledger.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/sync/sync_coordinator.dart';
import 'package:bat_talk/services/sync/sync_models.dart';
import 'package:bat_talk/services/unsent_messages.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/i18n/app_language_provider.dart';
import 'package:bat_talk/ui/i18n/app_text.dart';
import 'package:bat_talk/ui/desktop/desktop_call_overlay.dart';
import 'package:bat_talk/ui/screens/call/call_screen.dart';
import 'package:bat_talk/ui/screens/call/incoming_call_overlay.dart';
import 'package:bat_talk/ui/screens/call/start_call.dart';
import 'package:bat_talk/ui/route_stack.dart';
import 'package:bat_talk/ui/screens/chat/chat_screen.dart';
import 'package:bat_talk/ui/widgets/sonar/skin_avatar.dart';
import 'package:bat_talk/ui/widgets/sonar/sonar_bottom_nav.dart';
import 'package:bat_talk/ui/screens/chat/widgets/voice_recorder_button.dart';
import 'package:bat_talk/ui/screens/chat/image_viewer_screen.dart';
import 'package:bat_talk/ui/screens/chat/contact_info_screen.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_bubble.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_composer.dart';
import 'package:bat_talk/ui/screens/chat/widgets/chat_header.dart';
import 'package:bat_talk/ui/screens/chat/widgets/composer_sending.dart';
import 'package:bat_talk/ui/screens/chat/widgets/expression_panel.dart';
import 'package:bat_talk/ui/screens/groups/group_chat_screen.dart';
import 'package:bat_talk/ui/screens/groups/group_info_screen.dart';
import 'package:bat_talk/ui/screens/groups/invite_friends_screen.dart';
import 'package:bat_talk/ui/screens/groups/pending_members_screen.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:bat_talk/ui/desktop/desktop_shell.dart';
import 'package:bat_talk/ui/desktop/desktop_tab_bar.dart';
import 'package:bat_talk/ui/screens/home/home_screen.dart';
import 'package:bat_talk/ui/screens/profile/appearance_screen.dart';
import 'package:bat_talk/ui/screens/security/contact_security_screen.dart';
import 'package:bat_talk/ui/desktop/chat_drop_region.dart';
import 'package:bat_talk/ui/theme/app_skin.dart';
import 'package:bat_talk/ui/theme/tg_mac_metrics.dart';
import 'package:bat_talk/utils/attachment_payload.dart';
import 'package:bat_talk/utils/exceptions.dart';
import 'package:bat_talk/ui/widgets/settings/settings_list.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:bat_talk/ui/widgets/tg/tg_widgets.dart';
import 'package:bat_talk/ui/widgets/tg/tg_confirm.dart';
import 'package:bat_talk/ui/widgets/toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCVideoRenderer;
import 'package:hive/hive.dart';
// 只用来替换系统选择框，随 image_picker 一起装
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'dialog_test_helpers.dart';
import 'contact_key_test_helpers.dart';
import 'sync_test_helpers.dart';

const _gid = 77, _bob = 900, _carol = 901, _conv = 55;

/// 一次发送请求，测试决定什么时候返回、成功还是失败。
class _Request {
  _Request(this.content, this.clientId);
  final String content;
  final String? clientId;
  final done = Completer<int>();
}

class _Messages implements MessageService {
  final requests = <_Request>[];

  @override
  Future<Map<String, dynamic>> sendMessage({
    required int recipientUserId,
    required String encryptedContent,
    required int messageType,
    String? recipientDeviceId,
    bool isPreKeyMessage = false,
    String? clientMsgId,
  }) async {
    final request = _Request(encryptedContent, clientMsgId);
    requests.add(request);
    final id = await request.done.future;
    return {
      'message_id': id,
      'message_key': 'k$id',
      'sent_at': 1000 + id,
      'conversation_id': _conv,
    };
  }

  /// 上传过的本机文件名；[upload] 设置后等它完成才返回。
  final uploads = <String>[];
  Future<void> Function(XFile file)? upload;

  @override
  Future<Map<String, dynamic>> uploadEncryptedFile(XFile file,
      {bool isVoice = false,
      void Function(int sent, int total)? onSendProgress}) async {
    uploads.add(file.name);
    await upload?.call(file);
    final size = File(file.path).lengthSync(); // 上传时副本必须还在
    return {
      'url': '/uploads/messages/${uploads.length}.bin',
      'name': file.name,
      'size': size,
      'file_key': 'k',
      'file_iv': 'v',
    };
  }

  @override
  Stream<int> get contactKeyChanges => const Stream.empty();
  @override
  Future<Message> redecryptLocally(Message message, int contactUserId) =>
      MessageService().redecryptLocally(message, contactUserId);
  @override
  Future<void> markConversationRead(int conversationId) async {
    reads++;
    readIds.add(conversationId);
  }

  final readIds = <int>[];
  int reads = 0;

  /// 服务器上的会话列表，每次查询取走一个结果；没有设置时查询失败。
  final conversations = <Future<List<Conversation>>>[];
  @override
  Future<List<Conversation>> getConversations(
          {int page = 1, int pageSize = 20}) =>
      conversations.removeAt(0);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Conversations extends ConversationsNotifier {
  _Conversations(super.service);
  static bool hidden = false;

  /// 联系人 → 未读数
  static Map<int, int> unread = {};

  @override
  Future<List<Conversation>> fetchConversations() async => hidden ? [] : [
        for (final (id, contact) in [(54, _carol), (_conv, _bob)])
          Conversation(
            id: id,
            contactUserId: contact,
            contactUsername: 'u$contact',
            contactDisplayName: 'U$contact',
            lastMessage: '旧消息',
            lastMessageType: 1,
            lastActiveAt: 500,
            unreadCount: unread[contact] ?? 0,
          ),
      ];
}

class _Groups extends GroupService {
  final requests = <_Request>[];
  List<Map<String, dynamic>> messages = [];
  Set<int> waiting = {};
  int statusCalls = 0, listLoads = 0;
  bool listFails = false;

  /// 设置后，下一次查名单等它完成才返回（返回的是发出请求时的名单）
  Completer<void>? slowStatus;

  @override
  Future<Map<String, dynamic>?> fetchGroupKey(int groupId) async => null;
  Group _group(int id) => Group(
        id: id,
        groupName: 'G',
        ownerId: 1,
        memberCount: 2,
        maxMembers: 500,
        isPrivate: false,
        myRole: role,
        unreadCount: unread,
        createdAt: DateTime(2026),
      );
  int unread = 0;
  GroupRole role = GroupRole.admin;
  @override
  Future<Group> getGroup(int groupId) async =>
      offline ? throw Exception('无法连接到服务器') : _group(groupId);
  @override
  Future<List<Group>> getUserGroups() async {
    listLoads++;
    if (listFails) throw Exception('断网');
    return [_group(_gid), if (second) _group(_gid + 1)];
  }

  /// 群列表里有没有第二个群（编号加一）
  bool second = false;

  /// 设置后，退群、邀请等它完成才返回
  Completer<void>? slow;
  final invited = <int>[];

  @override
  Future<void> dissolveGroup(int groupId) => slow!.future;
  @override
  Future<String> uploadGroupAvatar(int groupId, XFile file) async {
    await slow!.future;
    return '/uploads/a.png';
  }

  @override
  Future<void> updateGroup(
      {required int groupId,
      String? groupName,
      String? description,
      String? avatar}) async {
    if (avatar == null) await slow!.future;
  }

  @override
  Future<void> removeMember({required int groupId, required int userId}) =>
      slow!.future;
  @override
  Future<void> leaveGroup(int groupId) =>
      slow?.future ?? super.leaveGroup(groupId);
  @override
  Future<void> inviteMember(
      {required int groupId, required List<int> userIds}) async {
    invited.addAll(userIds);
    await slow?.future;
  }

  @override
  Future<List<GroupMember>> getGroupMembers(int groupId) async =>
      offline ? throw Exception('无法连接到服务器') : members;
  List<GroupMember> members = [];
  @override
  Future<Map<String, dynamic>> getGroupKeyStatus(int groupId) async {
    statusCalls++;
    final result = {'members_without_key': waiting.toList()};
    final slow = slowStatus;
    slowStatus = null;
    await slow?.future;
    return result;
  }

  @override
  Future<Map<int, String>> distributeGroupKey({
    required int groupId,
    required int keyVersion,
    required List<Map<String, dynamic>> keys,
  }) async {
    waiting = {};
    return {};
  }

  @override
  Future<List<GroupMessage>> getGroupMessages(
          {required int groupId,
          int limit = 20,
          int offset = 0,
          int? afterMessageId}) async {
    // 清除历史先取最新一条
    if (limit == 1) await slow?.future;
    return offline ? throw Exception('无法连接到服务器') : [
        for (final m in messages.reversed)
          if ((m['id'] as int) > (afterMessageId ?? 0)) GroupMessage.fromJson(m)
      ];
  }

  @override
  Future<int> sendGroupMessage({
    required int groupId,
    required int messageType,
    required String ciphertext,
    required String messageKey,
    String? encryptedMetadata,
  }) {
    final request = _Request(ciphertext, messageKey);
    requests.add(request);
    return request.done.future;
  }

  @override
  Future<void> markAllGroupMessagesRead(int groupId) async {
    reads++;
    unread = 0;
  }

  int reads = 0;
  bool offline = false;
}

/// 私聊历史从 [private] 取，群消息从 [_Groups] 取。
class _SyncApi extends GroupServiceSyncApi {
  _SyncApi(super.service, this.private);
  final List<Message> private;
  final eventLog = <SyncEvent>[];

  @override
  Future<SyncEventPage> events(int? afterId) async => SyncEventPage(
      events: afterId == null
          ? []
          : [
              for (final e in eventLog)
                if (e.id > afterId) e
            ],
      nextAfterId: eventLog.isEmpty ? 0 : eventLog.last.id,
      hasMore: false,
      minAvailableId: 0);

  @override
  Future<SyncPage<Message>> privateMessages({
    required int conversationId,
    required int contactUserId,
    required int limit,
    int? before,
    int? after,
  }) async =>
      pageOf(private, (m) => m.id,
          limit: limit, before: before, after: after);
}

/// 只够把通话画面显示出来。
class _Call implements CallService {
  final states = StreamController<CallStateEvent>.broadcast(sync: true);
  @override
  int? remoteUserId;
  @override
  CallState state = CallState.connected;
  @override
  int callDuration = 5;
  @override
  Stream<CallStateEvent> get stateStream => states.stream;
  @override
  final preparation = ValueNotifier(CallPreparation.none);
  @override
  final reconnecting = ValueNotifier(false);
  @override
  final security = ValueNotifier(const CallSecurity(CallSecurityPhase.none));
  @override
  final videoState = ValueNotifier(CallVideoState.none);
  @override
  final audioState = ValueNotifier(const CallAudioState());
  @override
  final videoNotice = ValueNotifier<CallVideoNotice?>(null);
  @override
  final localVideo = ValueNotifier<RTCVideoRenderer?>(null);
  @override
  final remoteVideo = ValueNotifier<RTCVideoRenderer?>(null);
  @override
  final devices = ValueNotifier(const CallDevices());
  void end() {
    state = CallState.ended;
    states.add(CallStateEvent(state: CallState.ended));
  }

  @override
  Future<void> watchDevices() async {}
  @override
  Future<double?> readAudioLevel() async => null;
  @override
  Future<void> ensureInCallAudioReady() async {}
  @override
  void endForDeviceRemoval() {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _NoFriends extends FriendService {
  static List<Friend> friends = [];

  /// 屏蔽请求等它完成才返回
  static Completer<void>? blocking;
  @override
  Future<void> blockFriend(int friendId) => blocking!.future;
  @override
  Future<List<Friend>> getFriendList() async => friends;
}

class _Picker extends ImagePickerPlatform {
  @override
  Future<XFile?> getImageFromSource({
    required ImageSource source,
    ImagePickerOptions options = const ImagePickerOptions(),
  }) async =>
      XFile('/tmp/a.png');
}

class _Channel implements WebSocketChannel {
  final incoming = StreamController<dynamic>();
  @override
  Stream<dynamic> get stream => incoming.stream;
  @override
  Future<void> get ready async {}
  @override
  WebSocketSink get sink => _Sink(this);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Sink implements WebSocketSink {
  _Sink(this.channel);

  final _Channel channel;

  /// 像服务器一样回应心跳，否则回到前台时会当成连接已断去重连
  @override
  void add(dynamic data) {
    if (jsonDecode(data as String)['type'] == WsMessageType.ping) {
      channel.incoming.add(jsonEncode({'type': WsMessageType.pong, 'timestamp': 1}));
    }
  }
  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  final signal = SignalProtocolService();
  const t = AppText(AppLanguage.zh);
  final groupKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
  late Box keys;
  late _Groups groups;
  late _Messages messages;
  late _Channel channel;
  var private = <Message>[];
  late _SyncApi api;
  late Person me, bob;
  var uid = 31000;

  setUpAll(() async {
    Hive.init((await Directory.systemTemp.createTemp('sending')).path);
    // 桌面没有主钥时不让打开 box。和 main.dart 一样，在打开任何 box 之前取
    DesktopLayout.debugOverride = true;
    await LocalStore.init();
    DesktopLayout.debugOverride = null;
    keys = await openMemoryBox(AppConfig.keysBox);
    await openMemoryBox(AppConfig.sessionsBox);
    await (await openMemoryBox(AppConfig.settingsBox)).put('app_language', 'zh');
    String seg(Object m) => base64Url.encode(utf8.encode(jsonEncode(m)));
    await (await openMemoryBox(AppConfig.userBox)).put(
        'token', '${seg({'a': 1})}.${seg({'exp': 9999999999})}.signature');
    await openMemoryBox('chat_local_state');
    await openMemoryBox('sync_state');
  });
  tearDownAll(LocalStore.debugReset);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> show(WidgetTester tester, Widget screen) async {
    await tester.runAsync(() async {
      await keys.clear();
      uid++;
      await openMemoryBox('chat_msg_${prefixOf(uid)}$_conv');
      await openMemoryBox('group_msg_${prefixOf(uid)}$_gid');
      await openMemoryBox(MessageIdLedger.boxName(prefixOf(uid)));
      me = await Person.create();
      bob = await Person.create();
      IdentityRecordSyncService().dispose();
      signal.contactKeys
        ..resetForTest()
        ..source = (FakeKeySource()..current[_bob] = bob.key.base64);
      await keys.put('${prefixOf(uid)}local_keypair', await me.storedJson());
      await signal.initialize(userId: uid, deviceId: AppConfig.defaultDeviceId);
      await Hive.box(AppConfig.userBox).delete('user_id');
      await signal.contactKeys.refresh(_bob);
      await signal.saveGroupKey(_gid, groupKey, 1);
    });
    messages = _Messages();
    final ws = WebSocketService()..resetForTest();
    channel = _Channel();
    ws.channelFactory = (_) => channel;
    addTearDown(ws.resetForTest);
    await tester.runAsync(ws.connect);
    // 连接之后再写：真的单例服务看到登录态完整就会去联网，在假时钟里永远完成不了
    await tester
        .runAsync(() => Hive.box(AppConfig.userBox).put('user_id', uid));
    mockPlugins();
    tester.view.physicalSize = const Size(400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        groupServiceProvider.overrideWithValue(groups),
        messageServiceProvider.overrideWithValue(messages),
        syncCoordinatorProvider.overrideWithValue(SyncCoordinator.test(
            api: api = _SyncApi(groups, private),
            currentAccount: () => (prefix: prefixOf(uid), userId: uid))),
        friendServiceProvider.overrideWithValue(_NoFriends()),
        conversationsProvider.overrideWith((ref) => _Conversations(messages)),
      ],
      // 首页平时一直开着，两个列表不会随聊天页释放
      child: Consumer(builder: (_, ref, child) {
        ref.listen(conversationsProvider, (_, __) {});
        ref.listen(groupListProvider, (_, __) {});
        return child!;
      },
          child: MaterialApp(
              navigatorKey: navigatorKey,
              navigatorObservers: [appRouteStack],
              theme: AppSkin.classicBlueTheme(),
              home: screen)),
    ));
    await settle(tester);
  }

  setUp(() {
    groups = _Groups();
    _NoFriends.friends = [];
    private = [];
  });

  /// 等提示消失。提示和输入框在同一页时，不能盖住它。
  Future<void> waitForSnackBar(WidgetTester tester) async {
    for (final toast in find.byType(ToastBar).evaluate()) {
      final inputs = find.descendant(
          of: find.byWidget(Scaffold.of(toast).widget),
          matching: find.byType(ToastObstacle));
      if (inputs.evaluate().isEmpty) continue;
      final capsule = find.descendant(
          of: find.byWidget(toast.widget),
          matching: find.byType(ToastCapsule));
      expect(tester.getRect(capsule).bottom,
          lessThan(tester.getRect(find.descendant(
              of: inputs, matching: find.byType(TextField))).top));
    }
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
  }

  /// 断线重连。
  Future<void> reconnect(WidgetTester tester) async {
    // 连接前会先联网比对身份钥，测试里跳过
    final ws = WebSocketService()
      ..disconnect()
      ..beforeConnect = null;
    channel = _Channel();
    await tester.runAsync(ws.connect);
    await settle(tester);
    expect(ws.isConnected, isTrue);
  }

  Future<void> close(WidgetTester tester) async {
    WebSocketService().disconnect();
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(seconds: 10));
    }
  }

  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));

  Future<void> useLanguage(WidgetTester tester, AppLanguage language) async {
    await tester.runAsync(() => container(tester)
        .read(appLanguageProvider.notifier)
        .setLanguage(language));
    await settle(tester);
  }

  NavigatorState navigatorKeyOf(WidgetTester tester) =>
      tester.state<NavigatorState>(find.byType(Navigator).first);

  final input = find.byType(TextField);
  String typed(WidgetTester tester) =>
      tester.widget<TextField>(input).controller!.text;

  /// 输入后马上点发送，不等上一条。
  Future<void> send(WidgetTester tester, String text) async {
    await tester.enterText(input, text);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
  }

  Future<void> push(WidgetTester tester, String type,
      Map<String, Object?> metadata, {int timestamp = 1700000000}) async {
    channel.incoming.add(jsonEncode(
        {'type': type, 'timestamp': timestamp, 'metadata': metadata}));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump();
  }

  const chat =
      ChatScreen(conversationId: _conv, contactId: _bob, contactName: 'Bob');
  const group = GroupChatScreen(groupId: _gid);
  Future<String> opened(WidgetTester tester, _Request r) async =>
      (await tester.runAsync(() => bob.openFrom(me.key, r.content)))!;

  testWidgets('私聊慢网络连发三条、中间一条失败：按顺序各发一次，正在输入的不丢', (tester) async {
    await show(tester, chat);
    for (final s in ['一', '二', '三']) {
      await send(tester, s);
      expect(typed(tester), '', reason: '点了发送就清空');
    }
    await tester.enterText(input, '正在写');
    await settle(tester);
    expect(messages.requests, hasLength(1), reason: '上一条没回来，下一条不发');
    messages.requests[0].done.complete(1);
    await settle(tester);
    expect(typed(tester), '正在写');
    messages.requests[1].done.completeError(Exception('断网'));
    await settle(tester);
    expect(typed(tester), '正在写');
    expect(find.textContaining(t.t('send_failed')), findsOneWidget);
    final unsent = find.textContaining('\n二');
    expect(unsent, findsOneWidget, reason: '没放回去的原文在提示里');
    await tester.pump(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 1));
    expect(unsent, findsOneWidget, reason: '不会自己消失');
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.text(t.t('copy')));
    await settle(tester);
    expect(copied, '二');
    expect(unsent, findsNothing);
    messages.requests[2].done.complete(3);
    await settle(tester);
    expect(messages.requests, hasLength(3));
    expect([for (final r in messages.requests) await opened(tester, r)],
        ['一', '二', '三']);
    final shown =
        container(tester).read(messagesProvider(const ChatKey(_conv, _bob)));
    expect(shown.value!.map((m) => m.decryptedContent), ['三', '一']);
    await close(tester);
  });

  testWidgets('私聊失败：输入框空着就放回，接连失败的依次接上，用户改过就不动', (tester) async {
    await show(tester, chat);
    for (final s in ['一', '二', '三']) {
      await send(tester, s);
    }
    for (final (i, expected) in ['一', '一\n二'].indexed) {
      await settle(tester);
      messages.requests[i].done.completeError(Exception('断网'));
      await settle(tester);
      expect(typed(tester), expected);
    }
    await tester.enterText(input, '改过了');
    messages.requests[2].done.completeError(Exception('断网'));
    await settle(tester);
    expect(typed(tester), '改过了');
    await close(tester);
  });

  testWidgets('还没有会话时连发两条并接着输入：发完才换页面，输入的带过去', (tester) async {
    await show(tester, const ChatScreen(contactId: _bob, contactName: 'Bob'));
    await send(tester, '一');
    await send(tester, '二');
    await tester.enterText(input, '正在写');
    await settle(tester);
    messages.requests[0].done.complete(1);
    await settle(tester);
    ChatScreen page() => tester.widget(find.byType(ChatScreen));
    expect(page().conversationId, isNull);
    messages.requests[1].done.complete(2);
    await settle(tester);
    expect(page().conversationId, _conv);
    expect(typed(tester), '正在写');
    expect(messages.requests, hasLength(2));
    // 旧页在新页之后销毁，不能把新页的标记清掉
    expect(WebSocketService().activeContactId, _bob);
    expect(WebSocketService().activeConversationId, _conv);
    await close(tester);
    expect(WebSocketService().activeContactId, isNull);
  });

  Future<void> leave(WidgetTester tester) async {
    unawaited(tester.state<NavigatorState>(find.byType(Navigator)).pushReplacement(
        MaterialPageRoute<void>(builder: (_) => const Scaffold())));
    await settle(tester);
    expect(find.byType(TextField), findsNothing);
  }

  testWidgets('响应回来前就离开：会话列表照样更新、不算未读；排着的发完，失败有提示',
      (tester) async {
    await show(tester, chat);
    for (final s in ['一', '二', '三']) {
      await send(tester, s);
    }
    await settle(tester);
    await leave(tester);
    messages.requests[0].done.complete(1);
    await settle(tester);
    messages.requests[1].done.complete(2);
    await settle(tester);
    final list = container(tester).read(conversationsProvider).value!;
    expect(list.map((c) => c.contactUserId), [_bob, _carol]);
    expect((list[0].lastMessage, list[0].lastActiveAt, list[0].unreadCount),
        ('二', 1002, 0));
    messages.requests[2].done.completeError(Exception('断网'));
    await settle(tester);
    expect(find.textContaining('\n三'), findsOneWidget);
    await close(tester);
  });

  testWidgets('排队期间换了账号：剩下的不再发', (tester) async {
    await show(tester, chat);
    await send(tester, '一');
    await send(tester, '二');
    await settle(tester);
    await tester.runAsync(() async {
      await keys.put(
          '${prefixOf(uid + 5000)}local_keypair', await bob.storedJson());
      await signal.initialize(
          userId: uid + 5000, deviceId: AppConfig.defaultDeviceId);
    });
    messages.requests[0].done.complete(1);
    await settle(tester);
    expect(messages.requests, hasLength(1));
    final list = container(tester).read(conversationsProvider).value!;
    expect(list.map((c) => c.lastMessage), everyElement('旧消息'));
    await close(tester);
  });

  // 登录另一个账号时，token 先换掉，加密服务稍后才切换
  for (final (name, screen) in [('私聊', chat), ('群聊', group)]) {
    for (final (how, change) in <(String, void Function(Box))>[
      ('正在登录另一个账号', (user) => user.put('user_id', uid + 7000)),
      ('已经退出', (user) => user.delete('user_id')),
    ]) {
      testWidgets('$name排队期间$how，加密服务还没切换：剩下的不再发', (tester) async {
        await show(tester, screen);
        await send(tester, '一');
        await send(tester, '二');
        await settle(tester);
        expect(signal.currentUserId, uid);
        change(Hive.box(AppConfig.userBox));
        if (screen == chat) {
          messages.requests[0].done.complete(1);
        } else {
          groups.requests[0].done.complete(1);
        }
        await settle(tester);
        expect(messages.requests.length + groups.requests.length, 1);
        await close(tester);
      });
    }
  }

  testWidgets('群聊慢网络连发三条、中间一条失败，离开后剩下的照样发', (tester) async {
    await show(tester, group);
    for (final s in ['一', '二', '三', '四']) {
      await send(tester, s);
      expect(typed(tester), '');
    }
    await settle(tester);
    expect(groups.requests, hasLength(1));
    groups.requests[0].done.complete(1);
    await settle(tester);
    groups.requests[1].done.completeError(Exception('断网'));
    await settle(tester);
    expect(typed(tester), '二');
    await tester.enterText(input, '正在写');
    groups.requests[2].done.complete(3);
    await settle(tester);
    expect(typed(tester), '正在写');
    await leave(tester);
    groups.requests[3].done.complete(4);
    await settle(tester);
    expect(groups.requests, hasLength(4));
    expect({for (final r in groups.requests) r.content}, hasLength(4));
    await close(tester);
  });

  testWidgets('输入栏：附件在最左，表情在输入框内，语音在最右；有文字时语音换成发送',
      (tester) async {
    for (final screen in [chat, group]) {
      await show(tester, screen);
      final attach = tester.getRect(find.ancestor(
          of: find.byIcon(Icons.attach_file_rounded),
          matching: find.byType(ComposerCircleButton)));
      final field = tester.getRect(input);
      final emoji = tester.getRect(find.byIcon(Icons.emoji_emotions_outlined));
      final voice = tester.getRect(find.byType(VoiceRecorderButton));
      expect(attach.right, lessThan(field.left));
      expect(field.right, lessThanOrEqualTo(emoji.left));
      expect(emoji.right, lessThan(voice.left));
      expect(attach.center.dy, moreOrLessEquals(emoji.center.dy, epsilon: 1));

      await tester.enterText(input, '你好');
      await tester.pump();
      expect(find.byType(VoiceRecorderButton), findsNothing);
      expect(tester.getRect(find.byType(ComposerSendButton)).center,
          voice.center);
      expect(find.byIcon(Icons.attach_file_rounded), findsOneWidget);
      await close(tester);
    }
  });

  final waitingBanner =
      find.text(t.t('group_pending_banner').replaceAll('{count}', '1'));

  testWidgets('等待群密钥提示：分发成功后消失，分发前发出的慢查询晚到也不会带回来',
      (tester) async {
    groups.waiting = {_bob};
    await show(tester, group);
    expect(waitingBanner, findsOneWidget);
    final slow = groups.slowStatus = Completer<void>();
    await push(tester, WsMessageType.groupMemberJoined, {
      'group_id': _gid,
      'new_user_ids': [_bob],
      'new_usernames': {'$_bob': 'Bob'},
      'join_reason': 'invited',
      'inviter_username': 'Me',
    });
    await tester.pump(const Duration(milliseconds: 400));
    expect(groups.slowStatus, isNull, reason: '慢查询已发出');
    unawaited(GroupKeyDistributor(groups).distribute(
        groupId: _gid, memberIds: {_bob}, requireVerified: false));
    await settle(tester);
    expect(groups.waiting, isEmpty);
    expect(waitingBanner, findsNothing);
    slow.complete();
    await settle(tester);
    expect(waitingBanner, findsNothing);
    await close(tester);
  });

  testWidgets('等待群密钥提示：别的管理员分发的，回到前台或收到密钥通知时重新查', (tester) async {
    groups.waiting = {_bob};
    await show(tester, group);
    groups.waiting = {};
    backgroundAndResume(tester);
    await settle(tester);
    expect(waitingBanner, findsNothing);

    groups.waiting = {_bob};
    await push(tester, WsMessageType.groupKeyDistributed, {'group_id': _gid});
    await settle(tester);
    expect(waitingBanner, findsOneWidget);

    // 短时间内多次触发只查一次
    groups.waiting = {};
    groups.statusCalls = 0;
    for (var i = 0; i < 4; i++) {
      await push(tester, WsMessageType.groupMemberRemoved,
          {'group_id': _gid, 'removed_user_id': 5 + i});
    }
    await settle(tester);
    expect(groups.statusCalls, 1);
    expect(waitingBanner, findsNothing);
    await close(tester);
  });

  // 数据照后端实际返回的样子：推送的时间是秒，消息列表的是 RFC3339 字符串
  for (final serverFirst in [false, true]) {
    testWidgets('邀请入群的提示只显示一条（${serverFirst ? '先同步到' : '先收到推送'}）',
        (tester) async {
      await show(tester, group);
      final at = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      Future<void> sync() async {
        groups.messages = [
          {
            'id': 9,
            'group_id': _gid,
            'from_user_id': 0,
            'from_username': '',
            'from_display_name': '',
            'message_type': 6,
            'ciphertext': 'x',
            'message_key': 'sys-$_gid-1',
            'is_recalled': false,
            'sent_at': at
                .add(const Duration(seconds: 1))
                .toUtc()
                .toIso8601String(),
            'system_notice':
                '{"action":"invited","inviter":"Me","names":["Bob","Carol"]}',
          }
        ];
        unawaited(container(tester)
            .read(groupMessagesProvider(_gid).notifier)
            .syncNewMessages());
        await settle(tester);
      }

      final notice = find.text(t
          .t('group_notice_invited')
          .replaceAll('{name}', 'Bob、Carol')
          .replaceAll('{inviter}', 'Me'));
      if (serverFirst) await sync();
      await push(tester, WsMessageType.groupMemberJoined, {
        'group_id': _gid,
        'group_name': 'G',
        'new_user_ids': [_bob, _carol],
        'new_usernames': {'$_bob': 'Bob', '$_carol': 'Carol'},
        'is_self_added': false,
        'join_reason': 'invited',
        'inviter_username': 'Me',
      });
      await settle(tester);
      expect(notice, findsOneWidget);
      if (!serverFirst) await sync();
      expect(notice, findsOneWidget);
      final shown = container(tester).read(groupMessagesProvider(_gid)).value!;
      expect(shown.map((m) => m.id), [9]);
      await close(tester);
    });
  }

  testWidgets('首页：另一台设备建的群、成员变化都刷新群列表，短时间内合并成一次', (tester) async {
    await show(tester, const HomeScreen());
    expect(find.byType(DesktopShell), findsNothing, reason: '手机没有桌面外壳');
    Future<int> loads(List<(String, Map<String, Object?>)> pushes) async {
      groups.listLoads = 0;
      for (final (type, metadata) in pushes) {
        await push(tester, type, metadata);
      }
      await settle(tester);
      return groups.listLoads;
    }

    expect(
        await loads([
          (WsMessageType.selfSync, {'kind': 'group_key', 'group_id': 78})
        ]),
        1);
    expect(
        await loads([
          (WsMessageType.selfSync, {'kind': 'group_key', 'group_id': _gid})
        ]),
        0,
        reason: '已经在列表里');
    expect(
        await loads([
          for (var i = 0; i < 3; i++)
            (
              WsMessageType.groupMemberJoined,
              {'group_id': _gid, 'new_user_ids': [i], 'is_self_added': false}
            ),
          (WsMessageType.groupMemberRemoved, {'group_id': _gid}),
        ]),
        1);
    await close(tester);
  });

  testWidgets('手机首页：打开聊天在当前导航推入一层 MaterialPageRoute，长按是预览和菜单',
      (tester) async {
    await show(tester, const HomeScreen());
    await tester.longPress(find.text('U$_bob'));
    await settle(tester);
    expect(find.byKey(const ValueKey('chat_preview_menu')), findsOneWidget);
    await tester.tapAt(const Offset(3, 20));
    await settle(tester);
    expect(find.byKey(const ValueKey('chat_preview_menu')), findsNothing);

    await tester.tap(find.text('U$_bob'));
    await settle(tester);
    final page = tester.element(find.byType(ChatScreen));
    expect(ModalRoute.of(page), isA<MaterialPageRoute<dynamic>>());
    expect(DesktopNav.current.value, isNull);
    Navigator.of(page).pop();
    await settle(tester);
    expect(Navigator.of(tester.element(find.byType(HomeScreen))).canPop(),
        isFalse, reason: '只推入了一层');
    await close(tester);
  });

  Future<void> showDesktop(WidgetTester tester) async {
    DesktopLayout.debugOverride = true;
    addTearDown(() => DesktopLayout.debugOverride = null);
    await show(tester, const HomeScreen());
    tester.view.physicalSize = const Size(1080, 900);
    await settle(tester);
  }

  // 右栏的标题里也有同样的名字，只在左栏里找
  // 头像首字母可能与名字相同，取后面的名字
  Finder inList(String s) => find
      .descendant(
          of: find.byKey(DesktopNav.masterKey), matching: find.text(s))
      .last;
  bool selected(WidgetTester tester, String name) {
    // 选中行是蓝底白字
    return tester.widget<Text>(inList(name)).style!.color == Colors.white;
  }

  Future<void> rightClick(WidgetTester tester, Finder row) async {
    await tester.tapAt(tester.getCenter(row), buttons: kSecondaryButton);
    await settle(tester);
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey modifier,
      LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(modifier);
    await settle(tester);
  }

  testWidgets('桌面首页：点会话只进右栏，选中态跟随；快捷键按列表顺序切换；⌘F 打开搜索', (tester) async {
    await showDesktop(tester);
    expect(find.byType(DesktopShell), findsOneWidget);
    await tester.tap(inList('U$_carol'));
    await settle(tester);
    ChatScreen shown() => tester.widget<ChatScreen>(find.byType(ChatScreen));
    expect(shown().contactId, _carol);
    expect(DesktopNav.masterKey.currentState!.canPop(), isFalse);
    expect(selected(tester, 'U$_carol'), isTrue);
    expect(selected(tester, 'U$_bob'), isFalse);

    await press(
        tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.tab);
    expect(shown().contactId, _bob);
    expect(selected(tester, 'U$_carol'), isFalse);
    expect(selected(tester, 'U$_bob'), isTrue);
    // 已经是最后一个，停住
    await press(
        tester, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.tab);
    expect(shown().contactId, _bob);

    await press(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyF);
    expect(find.text(t.t('search_hint_conversations')), findsWidgets);
    expect(shown().contactId, _bob, reason: '搜索在左栏，聊天不动');
    await press(
        tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit3);

    await tester.tap(inList('G'));
    await settle(tester);
    expect(find.byType(ChatScreen), findsNothing);
    expect(find.byType(GroupChatScreen), findsOneWidget);
    expect(selected(tester, 'G'), isTrue);
    await close(tester);
  });

  testWidgets('桌面首页：右键和长按是同一个菜单：弹成卡片，置顶后切换顺序跟着变', (tester) async {
    await showDesktop(tester);
    const carol = DetailTarget.chat(_carol),
        bob = DetailTarget.chat(_bob),
        group = DetailTarget.group(_gid);
    expect(DesktopNav.visibleOrder[DesktopTab.chats], [group, carol, bob]);
    await tester.longPress(inList('U$_bob'));
    await settle(tester);
    expect(find.text(t.t('conv_pin')), findsOneWidget);
    await tester.tapAt(const Offset(1070, 890));
    await settle(tester);

    await rightClick(tester, inList('U$_bob'));
    expect(find.byType(BottomSheet), findsNothing);
    await tester.tap(find.text(t.t('conv_pin')));
    await settle(tester);
    expect(DesktopNav.visibleOrder[DesktopTab.chats], [bob, group, carol]);
    expect(find.byType(ChatScreen), findsNothing, reason: '右键不打开会话');

    // 置顶写进了共用的 box，还原
    await rightClick(tester, inList('U$_bob'));
    await tester.tap(find.text(t.t('conv_unpin')));
    await settle(tester);

    await rightClick(tester, inList('G'));
    expect(find.text(t.t('conv_archive')), findsOneWidget);
    await tester.tapAt(const Offset(1070, 890));
    await settle(tester);
    await close(tester);
  });

  testWidgets('桌面首页：退群失败：只关掉等待框，左栏的首页还在', (tester) async {
    await showDesktop(tester);
    await rightClick(tester, inList('G'));
    await settle(tester);
    await tester.tap(find.text(t.t('group_leave')));
    await settle(tester);
    await tester.tap(find.widgetWithText(TgDialogButton, t.t('group_leave')));
    await settle(tester);
    expect(find.text(t.t('group_leaving')), findsNothing);
    expect(find.text(t.t('group_leave_failed')), findsOneWidget);
    await tester.tap(find.text(t.t('ok')));
    await settle(tester);
    expect(inList('G'), findsOneWidget);
    await close(tester);
  });

  test('聊天页只经 openChatRoute 打开', () {
    final direct = RegExp(
        r'(MaterialPageRoute|PageRouteBuilder)(<\w+>)?\(\s*builder: \(\w+\) =>\s*(const )?(Group)?ChatScreen\(');
    for (final f in Directory('lib').listSync(recursive: true)) {
      // 私聊页发出第一条后用 pushReplacement 换掉自己，不走入口
      if (f is! File ||
          !f.path.endsWith('.dart') ||
          f.path.endsWith('/chat_screen.dart')) {
        continue;
      }
      expect(direct.hasMatch(f.readAsStringSync()), isFalse, reason: f.path);
    }
  });

  testWidgets('断网时打开没进过的群：不报错、能返回；重连后加载出群信息', (tester) async {
    groups.offline = true;
    await show(tester, group);
    expect(tester.takeException(), isNull);
    expect(find.byType(ErrorWidget), findsNothing);
    expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsOneWidget);
    expect(find.textContaining('Exception'), findsNothing);
    expect(find.text('G'), findsNothing);
    groups.offline = false;
    await reconnect(tester);
    expect(find.text('G'), findsWidgets);
    await close(tester);
  });

  for (final isGroup in [false, true]) {
    final where = isGroup ? '群聊' : '私聊';
    testWidgets('$where重发：原文沿用同一个 id，改过的和之后的用新的；提示不带 Exception',
        (tester) async {
      await show(tester, isGroup ? group : chat);
      final requests = isGroup ? groups.requests : messages.requests;
      Future<String> attempt(String text, {int? id}) async {
        await send(tester, text);
        await settle(tester);
        final request = requests.last;
        id == null
            ? request.done.completeError(Exception('网络连接超时'))
            : request.done.complete(id);
        await settle(tester);
        expect(request.clientId, matches(RegExp(r'^[0-9a-f]{32}$')));
        if (id == null) {
          expect(find.textContaining('网络连接超时'), findsOneWidget);
          expect(find.textContaining('Exception'), findsNothing);
          await waitForSnackBar(tester);
        }
        return request.clientId!;
      }

      final first = await attempt('你好');
      expect(typed(tester), '你好');
      expect(await attempt('你好'), first, reason: '又失败一次也不变');
      // 改过再改回来、清空再输入，都算又说一遍
      await tester.enterText(input, '你好！');
      final second = await attempt('你好');
      expect(second, isNot(first));
      await tester.enterText(input, '');
      final third = await attempt('你好');
      expect(third, isNot(second));
      expect(await attempt('你好', id: 1), third);
      expect(await attempt('你好', id: 2), isNot(third));
      await close(tester);
    });
  }

  testWidgets('v3 重发：mid 不变，自己不会把它当成重放', (tester) async {
    await show(tester, chat);
    String midOf(_Request r) =>
        (jsonDecode(utf8.decode(base64Decode(r.content))) as Map)['mid']
            as String;
    await send(tester, '你好');
    await settle(tester);
    // 服务端其实收下了，响应丢了；重发之前先同步回来
    private.add(Message(
      id: 7,
      messageKey: 'server',
      senderUserId: uid,
      senderDeviceId: 'd',
      encryptedContent: messages.requests[0].content,
      messageType: 1,
      isPreKeyMessage: false,
      sentAt: 1007,
      decryptedContent: '你好',
      mid: midOf(messages.requests[0]),
    ));
    await tester.runAsync(() => signal.decryptMessage(
        encryptedContent: messages.requests[0].content,
        contactUserId: _bob,
        senderUserId: uid,
        messageType: 1,
        messageId: 7,
        messageKey: null));
    messages.requests[0].done.completeError(Exception('网络连接超时'));
    await settle(tester);
    await waitForSnackBar(tester);
    await send(tester, '你好');
    await settle(tester);
    messages.requests[1].done.complete(7); // 服务端返回已有的那条
    await settle(tester);
    expect(midOf(messages.requests[1]), midOf(messages.requests[0]));
    final shown =
        container(tester).read(messagesProvider(const ChatKey(_conv, _bob)));
    expect(shown.value!.map((m) => (m.id, m.decryptedContent)), [(7, '你好')]);
    // 去重记录没有被重发冲掉：换个 id 的仍算重放
    await tester.runAsync(() => expectLater(
        signal.decryptMessage(
            encryptedContent: messages.requests[0].content,
            contactUserId: _bob,
            senderUserId: uid,
            messageType: 1,
            messageId: 8,
            messageKey: null),
        throwsA(isA<DuplicateMessageException>())));
    await close(tester);
  });

  Message received(int id, {String text = '在吗', int type = 1, int? from}) =>
      Message(
        id: id,
        messageKey: 'r$id',
        senderUserId: from ?? _bob,
        senderDeviceId: 'd',
        encryptedContent: 'c',
        messageType: type,
        isPreKeyMessage: false,
        sentAt: 1000 + id,
        decryptedContent: text,
      );

  testWidgets('私聊开着时补拉到对方消息：上报一次已读；在后台先不报，自己的不报', (tester) async {
    await show(tester, chat);
    Future<int> syncIn(List<Message> added) async {
      messages.reads = 0;
      for (final m in added) {
        private.add(m);
        unawaited(container(tester)
            .read(syncCoordinatorProvider)
            .syncPrivate(_conv, _bob));
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await settle(tester);
      await tester.pump(const Duration(seconds: 2));
      return messages.reads;
    }

    expect(await syncIn([received(1), received(2), received(3)]), 1);
    expect(await syncIn([received(4, from: uid)]), 0);
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    expect(await syncIn([received(5)]), 0);
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    await settle(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(messages.reads, 1);
    // 还没到 2 秒就离开，也要报
    messages.reads = 0;
    private.add(received(6));
    unawaited(container(tester)
        .read(syncCoordinatorProvider)
        .syncPrivate(_conv, _bob));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump();
    expect(messages.reads, 0);
    await leave(tester);
    expect(messages.reads, 1);
    await close(tester);
  });

  testWidgets('手机切到后台时，开着的会话来消息和以前一样不计未读', (tester) async {
    await show(tester, const HomeScreen());
    unawaited(navigatorKeyOf(tester)
        .push(MaterialPageRoute<void>(builder: (_) => chat)));
    await settle(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.message,
      'from_user_id': _bob,
      'ciphertext': 'x',
      'message_key': 'r1',
      'chat_message_type': 1,
      'timestamp': 1700000000,
    }));
    await settle(tester);
    final list = container(tester).read(conversationsProvider).value!;
    expect(list.first.contactUserId, _bob, reason: '预览和排序照常更新');
    expect(list.first.unreadCount, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    await close(tester);
  });

  testWidgets('群聊开着时补拉到消息：上报一次已读，系统通知不报', (tester) async {
    await show(tester, group);
    Future<int> syncIn(int id, int from, {String? notice}) async {
      groups.reads = 0;
      groups.messages.add({
        'id': id,
        'group_id': _gid,
        'from_user_id': from,
        'message_type': notice == null ? 1 : 6,
        'ciphertext': 'x',
        'message_key': 'g$id',
        'sent_at': 1700000000 + id,
        if (notice != null) 'system_notice': notice,
      });
      unawaited(
          container(tester).read(syncCoordinatorProvider).syncGroup(_gid));
      await settle(tester);
      await tester.pump(const Duration(seconds: 2));
      return groups.reads;
    }

    expect(await syncIn(1, _bob), 1);
    expect(await syncIn(2, 0, notice: '{"action":"left","name":"a"}'), 0);
    await close(tester);
  });

  testWidgets('长按消息：输入框没有焦点时也先收起键盘', (tester) async {
    private = [received(1)];
    await show(tester, chat);
    tester.testTextInput.log.clear();
    await tester.longPress(find.text('在吗'));
    await settle(tester);
    expect(find.text(t.t('copy')), findsOneWidget);
    expect(tester.testTextInput.log.map((c) => c.method),
        contains('TextInput.hide'));
    await close(tester);
  });

  /// 记下发给原生的调用。要在 [show] 之后调用，它会重新登记替身。
  List<MethodCall> recordNative(WidgetTester tester,
      {Object? Function(MethodCall call)? reply}) {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('secure_chat/push'), (call) async {
      calls.add(call);
      return reply?.call(call);
    });
    return calls;
  }

  /// 发送确认框的标题
  Finder sendTitle(String title, String name) =>
      find.text(title.replaceAll('{name}', name));

  /// 对方发来一条，内容解不开，聊天页会改从服务器取。
  Future<void> pushFrom(WidgetTester tester, int from, int id) async {
    channel.incoming.add(jsonEncode({
      'type': WsMessageType.message,
      'from_user_id': from,
      'ciphertext': 'x',
      'message_key': 'r$id',
      'chat_message_type': 1,
      'timestamp': 1700000000,
      'metadata': {'message_id': id},
    }));
    await settle(tester);
  }

  void lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
    for (final s in states) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
  }

  const blur = [AppLifecycleState.inactive];
  const hide = [AppLifecycleState.inactive, AppLifecycleState.hidden];

  for (final (name, away, back) in [
    ('失焦', blur, [AppLifecycleState.resumed]),
    ('隐藏', hide, [AppLifecycleState.inactive, AppLifecycleState.resumed]),
  ]) {
    testWidgets('桌面窗口$name时，开着的私聊来消息照计未读和角标，回来后清掉', (tester) async {
      await showDesktop(tester);
      final native = recordNative(tester);
      Object? badge() => native
          .where((c) => c.method == 'setBadge')
          .lastOrNull
          ?.arguments;
      int unread() => container(tester)
          .read(conversationsProvider)
          .value!
          .firstWhere((c) => c.contactUserId == _bob)
          .unreadCount;
      await tester.tap(inList('U$_bob'));
      await settle(tester);
      lifecycle(tester, [AppLifecycleState.resumed]);
      await settle(tester);
      private.add(received(1));
      await pushFrom(tester, _bob, 1);
      expect(unread(), 0, reason: '在前台看着');
      await tester.pump(const Duration(seconds: 3));

      lifecycle(tester, away);
      messages.reads = 0;
      private.add(received(2));
      await pushFrom(tester, _bob, 2);
      await tester.pump(const Duration(seconds: 3));
      expect(unread(), 1);
      expect(badge(), 1);
      expect(messages.reads, 0);

      lifecycle(tester, back);
      await settle(tester);
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(unread(), 0);
      expect(badge(), 0);
      expect(messages.reads, greaterThan(0));
      await close(tester);
    });
  }

  /// 提示音没有播放器：一直不返回，由服务自己超时。
  void silence(WidgetTester tester) =>
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('com.ryanheise.just_audio.methods'),
          (_) => Completer<Object?>().future);

  int unreadOf(WidgetTester tester, int contact) => container(tester)
      .read(conversationsProvider)
      .value!
      .firstWhere((c) => c.contactUserId == contact)
      .unreadCount;

  Future<void> receiveGroup(WidgetTester tester, int id) async {
    groups.messages.add({
      'id': id,
      'group_id': _gid,
      'from_user_id': _bob,
      'message_type': 1,
      'ciphertext': 'x',
      'message_key': 'g$id',
      'sent_at': 1700000000 + id,
    });
    await push(tester, WsMessageType.groupMessage,
        {'group_id': _gid, 'message_id': id, 'from_username': 'bob'});
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
  }

  Future<void> receivePrivate(WidgetTester tester, int id) async {
    private.add(received(id));
    await pushFrom(tester, _bob, id);
    await tester.pump(const Duration(seconds: 3));
  }

  _Call openOverlay() {
    final call = _Call();
    DesktopCallOverlay.serviceFactory = () => call;
    addTearDown(() => DesktopCallOverlay.serviceFactory = CallService.new);
    unawaited(DesktopCallOverlay.open(
        contactId: _carol, contactName: 'Carol', isOutgoing: false));
    return call;
  }

  for (final (name, width) in [('双栏', 1100.0), ('单栏', 600.0)]) {
    testWidgets('桌面$name：通话浮层盖住私聊时来消息计未读、不报已读；收起、结束后补报', (tester) async {
      silence(tester);
      await showDesktop(tester);
      await tester.tap(inList('U$_bob'));
      await settle(tester);
      tester.view.physicalSize = Size(width, 800);
      lifecycle(tester, [AppLifecycleState.resumed]);
      await settle(tester);
      final call = openOverlay();
      await settle(tester);
      messages.reads = 0;
      await receivePrivate(tester, 1);
      expect(unreadOf(tester, _bob), 1);
      expect(messages.reads, 0);
      // 切走再回来，仍盖着
      lifecycle(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await settle(tester);
      await tester.pump(const Duration(seconds: 3));
      expect(messages.reads, 0);

      DesktopCallOverlay.current.value!.collapse();
      await settle(tester);
      expect(unreadOf(tester, _bob), 0);
      expect(messages.reads, greaterThan(0));
      await receivePrivate(tester, 2);
      expect(unreadOf(tester, _bob), 0, reason: '收成条时看得见');

      DesktopCallOverlay.current.value!.expand();
      messages.reads = 0;
      await receivePrivate(tester, 3);
      expect(unreadOf(tester, _bob), 1);
      expect(messages.reads, 0);
      call.end();
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(DesktopCallOverlay.current.value, isNull);
      expect(unreadOf(tester, _bob), 0);
      expect(messages.reads, greaterThan(0));
      await close(tester);
    });
  }

  testWidgets('桌面：通话盖着时来了消息，直接点别的会话：没看到的那个仍是未读', (tester) async {
    silence(tester);
    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    lifecycle(tester, [AppLifecycleState.resumed]);
    openOverlay();
    await settle(tester);
    await receivePrivate(tester, 1);
    messages.readIds.clear();
    await tester.tap(inList('U$_carol'));
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    expect(DesktopCallOverlay.current.value!.expanded, isFalse);
    expect(WebSocketService().activeContactId, _carol);
    expect(messages.readIds, isNot(contains(_conv)));
    expect(unreadOf(tester, _bob), 1);
    await close(tester);
  });

  Future<void> pushPage(WidgetTester tester, Widget page) async {
    unawaited(navigatorKeyOf(tester)
        .push(MaterialPageRoute<void>(builder: (_) => page)));
    await settle(tester);
  }

  CallScreen callPage(_Call call) => CallScreen(
      contactId: _carol,
      contactName: 'Carol',
      isOutgoing: false,
      callService: call);

  testWidgets('手机：通话页盖住私聊时来消息计未读、不报已读，回前台也不报；结束后补报', (tester) async {
    silence(tester);
    await show(tester, const HomeScreen());
    await pushPage(tester, chat);
    final call = _Call();
    await pushPage(tester, callPage(call));
    messages.reads = 0;
    await receivePrivate(tester, 1);
    expect(unreadOf(tester, _bob), 1);
    lifecycle(tester, [AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    expect(messages.reads, 0);
    call.end();
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(unreadOf(tester, _bob), 0);
    expect(messages.reads, greaterThan(0));
    await close(tester);
  });

  for (final desktop in [true, false]) {
    for (final isGroup in [true, false]) {
      testWidgets(
          '${desktop ? '桌面' : '手机'}${isGroup ? '群聊' : '私聊'}：整页盖住时计未读、不报已读，露出来补报；弹窗不算盖住',
          (tester) async {
        silence(tester);
        if (desktop) {
          await showDesktop(tester);
          isGroup
              ? unawaited(openChatRoute<void>(null,
                  target: const DetailTarget.group(_gid),
                  builder: (_) => group))
              : await tester.tap(inList('U$_bob'));
          await settle(tester);
          lifecycle(tester, [AppLifecycleState.resumed]);
        } else {
          await show(tester, const HomeScreen());
          await pushPage(tester, isGroup ? group : chat);
        }
        final native = recordNative(tester);
        final notifier = DesktopNotifier.instance;
        notifier.inForeground = () => true;
        addTearDown(notifier.stop);
        int unread() => isGroup
            ? container(tester).read(groupUnreadProvider)[_gid] ?? 0
            : unreadOf(tester, _bob);
        int reads() => isGroup ? groups.reads : messages.reads;
        void resetReads() => groups.reads = messages.reads = 0;
        // 来一条消息，返回有没有弹通知
        Future<bool> receive(int id) async {
          isGroup ? await receiveGroup(tester, id) : await receivePrivate(tester, id);
          if (!desktop) return false;
          final before =
              native.where((c) => c.method == 'showNotification').length;
          await tester.runAsync(() => notifier.handleMessage(
              container(tester),
              WsMessage(
                  type: isGroup
                      ? WsMessageType.groupMessage
                      : WsMessageType.message,
                  fromUserId: _bob,
                  timestamp: 600,
                  metadata: {if (isGroup) 'group_id': _gid})));
          return native.where((c) => c.method == 'showNotification').length >
              before;
        }

        BuildContext page() => tester.element(
            isGroup ? find.byType(GroupChatScreen) : find.byType(ChatScreen));

        // 弹窗、底部弹层：还看得见
        resetReads();
        unawaited(showDialog<void>(
            context: page(), builder: (_) => const Dialog(child: Text('弹窗'))));
        await settle(tester);
        expect(await receive(1), isFalse);
        expect(unread(), 0, reason: '对话框不算盖住');
        expect(reads(), greaterThan(0));
        Navigator.of(tester.element(find.text('弹窗'))).pop();
        await settle(tester);

        // 两层整页，关掉一层仍盖着
        final navigator = Navigator.of(page());
        for (final name in ['资料页', '安全码页']) {
          unawaited(navigator.push(MaterialPageRoute<void>(
              builder: (_) => Scaffold(body: Text(name)))));
        }
        await settle(tester);
        resetReads();
        expect(await receive(2), desktop);
        expect(unread(), 1);
        navigator.pop();
        await settle(tester);
        await tester.pump(const Duration(seconds: 3));
        expect(reads(), 0);
        expect(unread(), 1);
        lifecycle(tester,
            [AppLifecycleState.inactive, AppLifecycleState.resumed]);
        await settle(tester);
        await tester.pump(const Duration(seconds: 3));
        expect(reads(), 0, reason: '回前台也不报');
        navigator.pop();
        await settle(tester);
        await tester.pump(const Duration(seconds: 3));
        expect(unread(), 0);
        expect(reads(), greaterThan(0));

        // 根导航上的整页也算
        resetReads();
        unawaited(navigatorKeyOf(tester).push(MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('整窗页面')))));
        await settle(tester);
        expect(await receive(3), desktop);
        expect(reads(), 0);
        navigatorKeyOf(tester).pop();
        await settle(tester);
        await tester.pump(const Duration(seconds: 3));
        expect(unread(), 0);
        await close(tester);
      });
    }
  }

  testWidgets('手机：通话中从通知点开的聊天在通话页上面，来消息照常当场已读', (tester) async {
    silence(tester);
    await show(tester, const HomeScreen());
    await pushPage(tester, callPage(_Call()));
    await pushPage(tester, chat);
    messages.reads = 0;
    await receivePrivate(tester, 1);
    expect(unreadOf(tester, _bob), 0);
    expect(messages.reads, greaterThan(0));
    await close(tester);
  });

  for (final desktop in [true, false]) {
    testWidgets('${desktop ? '桌面' : '手机'}：通话盖住群聊时来消息计未读、不报已读，结束后清掉',
        (tester) async {
      silence(tester);
      final call = desktop ? null : _Call();
      if (desktop) {
        await showDesktop(tester);
        unawaited(openChatRoute<void>(null,
            target: const DetailTarget.group(_gid), builder: (_) => group));
        await settle(tester);
        lifecycle(tester, [AppLifecycleState.resumed]);
        openOverlay();
        await settle(tester);
      } else {
        await show(tester, const HomeScreen());
        await pushPage(tester, group);
        await pushPage(tester, callPage(call!));
      }
      groups.reads = 0;
      int unread() => container(tester).read(groupUnreadProvider)[_gid] ?? 0;
      await receiveGroup(tester, 1);
      expect(unread(), 1);
      expect(groups.reads, 0);
      desktop ? DesktopCallOverlay.current.value!.collapse() : call!.end();
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(unread(), 0);
      expect(groups.reads, 1);
      await close(tester);
    });
  }

  testWidgets('桌面开着设置子页面时，刚才那个会话来消息照计未读', (tester) async {
    // 不在看的会话来消息会响提示音，测试环境没有播放器：一直不返回，由服务自己超时
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.ryanheise.just_audio.methods'),
        (_) => Completer<Object?>().future);
    await showDesktop(tester);
    int unread() => container(tester)
        .read(conversationsProvider)
        .value!
        .firstWhere((c) => c.contactUserId == _bob)
        .unreadCount;
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    lifecycle(tester, [AppLifecycleState.resumed]);
    await press(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.comma);
    await tester.tap(find.text(t.t('appearance_settings')));
    await settle(tester);
    expect(find.byType(AppearanceScreen), findsOneWidget);
    expect(find.byType(ChatScreen), findsNothing);
    expect(DesktopNav.current.value, isNull);
    expect(WebSocketService().activeContactId, isNull);

    messages.reads = 0;
    private.add(received(1));
    await pushFrom(tester, _bob, 1);
    await tester.pump(const Duration(seconds: 3));
    expect(unread(), 1);
    expect(messages.reads, 0);
    await close(tester);
  });

  final back = find.byIcon(Icons.arrow_back_ios_new_rounded);
  bool composerFocused(WidgetTester tester) => tester
      .widget<TextField>(find.descendant(
          of: find.byType(ChatScreen), matching: find.byType(TextField)))
      .focusNode!
      .hasFocus;

  testWidgets('桌面切换会话：正在查看的标记是新会话的，输入框有焦点；双栏没有返回键，单栏有', (tester) async {
    await showDesktop(tester);
    final native = recordNative(tester);
    Object? marked() =>
        native.lastWhere((c) => c.method == 'setActiveConversation').arguments;
    await tester.tap(inList('U$_carol'));
    await settle(tester);
    expect(WebSocketService().activeContactId, _carol);
    expect(composerFocused(tester), isTrue);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    expect(WebSocketService().activeContactId, _bob);
    expect(WebSocketService().activeConversationId, _conv);
    expect(marked(), _bob);
    expect(composerFocused(tester), isTrue);
    expect(back, findsNothing);
    expect(tester.getTopLeft(find.byType(ChatDesktopHeader)).dx,
        closeTo(324, 1));

    // 点消息区、滚动之后仍可以接着打字
    await tester.tapAt(const Offset(700, 500));
    await tester.pump();
    expect(composerFocused(tester), isTrue);

    // 盖着下级页时再点同一个会话：回到聊天，焦点给输入框
    await tester.tap(find.descendant(
        of: find.byType(ChatDesktopHeader), matching: find.text('U$_bob')));
    await settle(tester);
    expect(find.byType(ContactInfoScreen), findsOneWidget);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    expect(find.byType(ContactInfoScreen), findsNothing);
    expect(composerFocused(tester), isTrue);

    tester.view.physicalSize = const Size(460, 900);
    await settle(tester);
    expect(back, findsOneWidget);
    await tester.tap(back);
    await settle(tester);
    expect(find.byType(ChatScreen), findsNothing);
    expect(WebSocketService().activeContactId, isNull);
    expect(marked(), isNull);
    await close(tester);
  });

  testWidgets('桌面发出第一条消息后换页：直接换、标记和选中态都在；开着弹窗就等它关了再换',
      (tester) async {
    await showDesktop(tester);
    unawaited(openChatRoute<void>(null,
        target: const DetailTarget.chat(_bob),
        builder: (_) => const ChatScreen(contactId: _bob, contactName: 'Bob')));
    await settle(tester);
    ChatScreen page() => tester.widget(find.byType(ChatScreen));
    final composer = find.descendant(
        of: find.byType(ChatScreen), matching: find.byType(TextField));
    await tester.enterText(composer, '一');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await settle(tester);
    unawaited(showDialog<void>(
        context: tester.element(composer),
        builder: (_) => const AlertDialog(title: Text('弹窗'))));
    await settle(tester);
    messages.requests.single.done.complete(1);
    await settle(tester);
    expect(find.text('弹窗'), findsOneWidget);
    expect(page().conversationId, isNull);
    navigatorKeyOf(tester).pop();
    await settle(tester);
    expect(page().conversationId, _conv);
    final route = ModalRoute.of(tester.element(find.byType(ChatScreen)))!;
    expect((route as PageRoute).transitionDuration, Duration.zero);
    expect(DesktopNav.current.value, const DetailTarget.chat(_bob));
    expect(WebSocketService().activeContactId, _bob);
    expect(composerFocused(tester), isTrue);
    await close(tester);
  });

  final file = received(2,
      text: jsonEncode({
        'url': '/uploads/messages/a.bin',
        'name': '合同.pdf',
        'size': 3,
      }),
      type: AppConfig.messageTypeFile);

  testWidgets('桌面右键消息：弹成卡片；复制可用；附件能在访达中显示，再点不重复保存', (tester) async {
    final downloads = Directory.systemTemp.createTempSync('m6_downloads');
    final fetch = AttachmentService.fetch;
    final directory = AttachmentService.downloadsDirectory;
    var fetched = 0;
    AttachmentService.fetch = (_) async {
      fetched++;
      return Uint8List.fromList([1, 2, 3]);
    };
    AttachmentService.downloadsDirectory = () async => downloads;
    addTearDown(() {
      AttachmentService.fetch = fetch;
      AttachmentService.downloadsDirectory = directory;
      downloads.deleteSync(recursive: true);
    });
    private = [received(1), file];
    await showDesktop(tester);
    final native = recordNative(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);

    await rightClick(tester, find.text('在吗'));
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text(t.t('copy')), findsOneWidget);
    expect(find.text(t.t('desktop_reveal_in_finder')), findsNothing);
    await tester.tap(find.text(t.t('msg_pin')));
    await settle(tester);
    expect(find.text('在吗'), findsNWidgets(2), reason: '出现在置顶栏');
    expect(composerFocused(tester), isTrue, reason: '菜单关掉后焦点回到输入框');

    for (var i = 0; i < 2; i++) {
      await rightClick(tester, find.text('合同.pdf'));
      expect(find.text(t.t('copy')), findsNothing);
      await tester.tap(find.text(t.t('desktop_reveal_in_finder')));
      await settle(tester);
    }
    final path = '${downloads.path}/Bat Talk/合同.pdf';
    expect([
      for (final c in native)
        if (c.method == 'revealInFinder') c.arguments
    ], [path, path]);
    expect(fetched, 1);
    expect(File(path).readAsBytesSync(), [1, 2, 3]);

    // 贴着窗口底边右键也不超出窗口
    tester.view.physicalSize = const Size(1080, 560);
    await settle(tester);
    await rightClick(tester, find.text('合同.pdf'));
    expect(tester.getRect(find.byType(ListTile).last).bottom, lessThan(560));
    expect(tester.takeException(), isNull);
    await tester.tapAt(const Offset(1070, 10));
    await settle(tester);
    await close(tester);
  });

  testWidgets('桌面没有拍照，通话在「…」菜单里；手机都在', (tester) async {
    final call = received(3,
        text: '{"connected":false,"duration":0,"reason":"busy"}',
        type: AppConfig.messageTypeCall);
    private = [call, file];
    await show(tester, chat);
    await tester.tap(find.byIcon(Icons.attach_file_rounded));
    await settle(tester);
    expect(find.text(t.t('take_photo')), findsOneWidget);
    for (final k in ['voice_call', 'call_video', 'block_user', 'report_user']) {
      expect(find.text(t.t(k)), findsNothing, reason: '回形针只放附件');
    }
    await tester.tapAt(const Offset(200, 20));
    await settle(tester);
    // 其余操作点头像进资料页，屏蔽和举报在「更多」里
    await tester.tap(find
        .descendant(
            of: find.byType(ChatScreen), matching: find.byType(SkinAvatar))
        .last);
    await settle(tester);
    expect(find.byType(ContactInfoScreen), findsOneWidget);
    for (final k in ['safety_title', 'voice_call', 'call_video']) {
      expect(find.text(t.t(k)), findsOneWidget, reason: k);
    }
    await tester.tap(find.text(t.t('more')));
    await settle(tester);
    for (final k in ['block_user', 'report_user']) {
      expect(find.text(t.t(k)), findsOneWidget, reason: k);
    }
    await tester.tapAt(const Offset(200, 20));
    await settle(tester);
    await tester.tap(find.byType(SettingsBackButton));
    await settle(tester);
    await tester.longPress(find.text('合同.pdf'));
    await settle(tester);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text(t.t('desktop_reveal_in_finder')), findsNothing);
    await tester.tapAt(const Offset(200, 20));
    await settle(tester);
    await close(tester);

    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    await tester.tap(find.byIcon(Icons.attach_file_rounded));
    await settle(tester);
    expect(find.text(t.t('take_photo')), findsNothing);
    expect(find.text(t.t('voice_call')), findsNothing);
    expect(find.text(t.t('block_user')), findsNothing);
    expect(find.text(t.t('report_user')), findsNothing);
    // 剩下的两个排成一行
    expect(
        {
          for (final k in ['pick_from_gallery', 'attach_file'])
            tester.getTopLeft(find.text(t.t(k))).dy
        },
        hasLength(1));
    await tester.tapAt(const Offset(700, 200));
    await settle(tester);

    // 其余操作在右上角的「…」，菜单贴着按钮弹出
    final more = find.byIcon(Icons.more_horiz_rounded);
    Future<void> choose(String key) async {
      await tester.tap(more);
      await settle(tester);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text(t.t('voice_call')), findsOneWidget);
      expect(find.text(t.t('call_video')), findsOneWidget);
      expect(tester.getTopLeft(find.text(t.t('safety_title'))).dy,
          greaterThan(tester.getBottomLeft(more).dy));
      await tester.tap(find.text(t.t(key)));
      await settle(tester);
    }

    expect(tester.getCenter(more).dx, greaterThan(1000));
    await choose('safety_title');
    expect(find.byType(ContactSecurityScreen), findsOneWidget);
    Navigator.of(tester.element(find.byType(ContactSecurityScreen))).pop();
    await settle(tester);
    await choose('block_user');
    expect(find.byType(TgDialog), findsOneWidget);
    await tester.tap(find.text(t.t('cancel')));
    await settle(tester);
    await choose('report_user');
    await settle(tester);
    expect(find.text(t.t('report_reason_label')), findsOneWidget);
    await tester.tap(find.text(t.t('cancel')));
    await settle(tester);
    expect(find.byType(ChatScreen), findsOneWidget, reason: '关弹窗不关页面');
    await close(tester);
  });

  testWidgets('桌面点图片：盖住整个窗口，Esc 只关图片', (tester) async {
    private = [
      received(4,
          text: jsonEncode({'url': '/uploads/messages/b.bin', 'name': 'b.png'}),
          type: AppConfig.messageTypeImage)
    ];
    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    openChatImage(tester.element(find.byType(ChatScreen)),
        payload: AttachmentPayload.parse(private.single.decryptedContent)!,
        heroTag: 'x');
    await settle(tester);
    expect(tester.getSize(find.byType(ImageViewerScreen)).width, 1080);
    expect(tester.getRect(find.byIcon(Icons.close)).left, greaterThan(80),
        reason: '让开红绿灯');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(ImageViewerScreen), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    await close(tester);
  });

  final composer = find.descendant(
      of: find.byType(ChatScreen), matching: find.byType(TextField));
  TextEditingController composerText(WidgetTester tester) =>
      tester.widget<TextField>(composer).controller!;

  testWidgets('手机输入框：键盘上仍是「发送」，回车键事件不拦截', (tester) async {
    await show(tester, chat);
    final field = tester.widget<TextField>(composer);
    expect(field.textInputAction, TextInputAction.send);
    expect(field.maxLines, 5);
    expect(find.byType(ChatDropRegion), findsOneWidget);
    await tester.enterText(composer, '你好');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(messages.requests, isEmpty);
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await settle(tester);
    expect(messages.requests, hasLength(1));
    messages.requests.single.done.complete(1);
    await settle(tester);
    await close(tester);
  });

  testWidgets('桌面输入框：回车发送，组字中不拦截，Shift+回车在光标处换行，Esc 先收表情面板再关会话',
      (tester) async {
    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    // 空的不发
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(messages.requests, isEmpty);

    await tester.enterText(composer, 'nihao');
    composerText(tester).value = const TextEditingValue(
      text: 'nihao',
      selection: TextSelection.collapsed(offset: 5),
      composing: TextRange(start: 0, end: 5),
    );
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.enter), isFalse,
        reason: '要留给输入法');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(messages.requests, isEmpty);
    expect(find.byType(ChatScreen), findsOneWidget);

    composerText(tester).value = const TextEditingValue(
        text: '你好世界', selection: TextSelection.collapsed(offset: 2));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await settle(tester);
    expect(composerText(tester).text, '你好\n世界');
    expect(composerText(tester).selection.baseOffset, 3);
    expect(messages.requests, isEmpty);

    // 按住回车只发一次
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(composerText(tester).text, '');
    expect(await opened(tester, messages.requests.single), '你好\n世界');
    messages.requests.single.done.complete(1);
    await settle(tester);

    await tester.tap(find.byIcon(Icons.emoji_emotions_outlined));
    await settle(tester);
    expect(find.byIcon(Icons.keyboard), findsOneWidget);
    expect(composerFocused(tester), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byIcon(Icons.keyboard), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(ChatScreen), findsNothing);
    await close(tester);
  });

  testWidgets('电脑：表情面板浮在输入栏右上方，不顶动输入栏，点消息区收起',
      (tester) async {
    for (final screen in [chat, group]) {
      await show(tester, screen);
      tester.view.physicalSize = const Size(760, 560);
      await settle(tester);
      final input = tester.getRect(find.byType(TextField));
      await tester.tap(find.byIcon(Icons.emoji_emotions_outlined));
      await settle(tester);
      expect(tester.getRect(find.byType(TextField)), input, reason: '输入栏不动');
      final panel = tester.getRect(find.byType(ExpressionPanel));
      expect(panel.bottom, lessThan(input.top));
      expect(panel.right, 760 - TgMac.chatInset);
      expect(panel.width, 400);
      expect(panel.top, greaterThan(TgMac.chatInset + TgMac.chatButton));
      expect(tester.takeException(), isNull);
      await tester.tapAt(const Offset(60, 300));
      await settle(tester);
      expect(find.byType(ExpressionPanel), findsNothing);
      await close(tester);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('手机：表情面板仍在输入栏下面，和屏幕一样宽', (tester) async {
    for (final screen in [chat, group]) {
      await show(tester, screen);
      await tester.tap(find.byIcon(Icons.emoji_emotions_outlined));
      await settle(tester);
      final panel = tester.getRect(find.byType(ExpressionPanel));
      expect(panel.top,
          greaterThanOrEqualTo(tester.getRect(find.byType(TextField)).bottom));
      expect(panel.left, 0);
      expect(panel.width, 400);
      expect(panel.bottom, 1200);
      await close(tester);
    }
  });

  /// 临时目录和测试用的文件都放这里，结束时删掉。
  Directory useTempDir(WidgetTester tester) {
    final dir = Directory.systemTemp.createTempSync('m6_files');
    Directory('${dir.path}/tmp').createSync();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel, (_) async => '${dir.path}/tmp');
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      dir.deleteSync(recursive: true);
    });
    return dir;
  }

  List<FileSystemEntity> copiesIn(Directory dir) {
    final sent = Directory('${dir.path}/tmp/attachments');
    return sent.existsSync() ? sent.listSync() : [];
  }

  /// 每条请求来了就让它成功。
  Future<void> finishSends(WidgetTester tester) async {
    for (var i = 0; i < messages.requests.length; i++) {
      if (!messages.requests[i].done.isCompleted) {
        messages.requests[i].done.complete(i + 1);
      }
      await settle(tester);
    }
  }

  // 真的按 ⌘V：快捷键按平台登记，测试环境默认是安卓
  testWidgets('桌面 ⌘V：有图片先确认再发，有文件按文件发，都没有就粘贴文字', (tester) async {
    final dir = useTempDir(tester);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    await showDesktop(tester);
    Object? clipboard = {'imagePng': png};
    recordNative(tester,
        reply: (call) => call.method == 'readClipboard' ? clipboard : null);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
              'Clipboard.getData' => {'text': '粘贴的字'},
              'Clipboard.hasStrings' => {'value': true},
              _ => null,
            });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    final send = find.widgetWithText(TgDialogButton, t.t('desktop_send_confirm'));

    Future<void> paste() =>
        press(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyV);
    await paste();
    expect(sendTitle(t.t('desktop_send_images_title'), 'U$_bob'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(send, findsNothing);
    expect(messages.uploads, isEmpty);
    expect(copiesIn(dir), isEmpty, reason: '取消后不留副本');
    expect(composerText(tester).text, '');

    await paste();
    // 确认按钮有焦点，回车就发
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(messages.uploads.single, matches(r'^image_\d{8}_\d{6}\.png$'));
    await finishSends(tester);
    expect(copiesIn(dir), isEmpty, reason: '发完删掉副本');
    final shown =
        container(tester).read(messagesProvider(const ChatKey(_conv, _bob)));
    expect(shown.value!.single.messageType, AppConfig.messageTypeImage);

    final notes = File('${dir.path}/笔记.txt')..writeAsStringSync('abc');
    clipboard = {
      'files': [notes.path]
    };
    await paste();
    expect(sendTitle(t.t('desktop_send_files_title'), 'U$_bob'), findsOneWidget);
    expect(find.text('笔记.txt'), findsOneWidget);
    await tester.tap(send);
    await settle(tester);
    expect(messages.uploads.last, '笔记.txt');
    await finishSends(tester);
    expect(notes.existsSync(), isTrue);

    clipboard = null;
    await paste();
    expect(send, findsNothing);
    expect(composerText(tester).text, '粘贴的字');
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  Future<void> dragCall(WidgetTester tester, String method, Object? args) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {});
    await settle(tester);
  }

  Future<void> drop(WidgetTester tester, List<FileSystemEntity> files,
      {bool promise = false}) =>
      dragCall(tester, 'performOperation_macos', [
        for (final f in files)
          {
            'path': f.path,
            'apple-bookmark': null,
            'isDirectory': f is Directory,
            'fromPromise': promise,
          }
      ]);

  testWidgets('桌面拖放：提示、确认框；超限的和文件夹标红不发；切走会话后剩下的照发、发完删副本',
      (tester) async {
    final dir = useTempDir(tester);
    File make(String name, int size) {
      final f = File('${dir.path}/$name');
      f.openSync(mode: FileMode.write)
        ..truncateSync(size)
        ..closeSync();
      return f;
    }

    // 图片发之前要读内容，得是真的
    final photo = File('${dir.path}/照片.PNG')
      ..writeAsBytesSync(base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='));
    final notes = make('a.txt', 2048 - photo.lengthSync());
    final big = make('big.zip', AppConfig.maxFileSize + 1);
    final folder = Directory('${dir.path}/文件夹')..createSync();
    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);

    // 左栏不接受
    await dragCall(tester, 'entered', [100.0, 400.0]);
    expect(find.text(t.t('desktop_drop_hint')), findsNothing);
    await dragCall(tester, 'updated', [700.0, 400.0]);
    expect(find.text(t.t('desktop_drop_hint')), findsOneWidget);
    await dragCall(tester, 'exited', null);
    expect(find.text(t.t('desktop_drop_hint')), findsNothing);

    await dragCall(tester, 'entered', [700.0, 400.0]);
    await drop(tester, [photo, big, folder, notes]);
    expect(find.text(t.t('desktop_drop_hint')), findsNothing);
    final red = Theme.of(tester.element(composer)).colorScheme.error;
    for (final s in [
      'big.zip',
      t.t('desktop_send_too_large'),
      '文件夹',
      t.t('attachment_type_unsupported')
    ]) {
      expect(tester.widget<Text>(find.text(s)).style!.color, red, reason: s);
    }
    expect(find.text('共 2 个，2.0 KB'), findsOneWidget);

    final uploading = Completer<void>();
    messages.upload = (_) => uploading.future;
    await tester
        .tap(find.widgetWithText(TgDialogButton, t.t('desktop_send_confirm')));
    await settle(tester);
    expect(messages.uploads, ['照片.PNG'], reason: '逐个发');
    await tester.tap(inList('U$_carol'));
    await settle(tester);
    uploading.complete();
    await settle(tester);
    await finishSends(tester);
    expect(messages.uploads, ['照片.PNG', 'a.txt']);
    expect(messages.requests, hasLength(2));
    final payload =
        jsonDecode(await opened(tester, messages.requests.last)) as Map;
    expect(payload['name'], 'a.txt');
    expect(copiesIn(dir), isEmpty);
    expect(notes.existsSync(), isTrue, reason: '原文件不动');
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('桌面拖放：有弹窗或下级页盖着时不接受；浏览器拖来的临时文件用完删掉', (tester) async {
    final dir = useTempDir(tester);
    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    final send = find.widgetWithText(TgDialogButton, t.t('desktop_send_confirm'));
    for (final root in [true, false]) {
      final promised = File('${dir.path}/p$root.txt')..writeAsStringSync('x');
      unawaited(Navigator.of(tester.element(composer), rootNavigator: root)
          .push(PageRouteBuilder<void>(
              opaque: false, pageBuilder: (_, __, ___) => const SizedBox())));
      await settle(tester);
      await dragCall(tester, 'entered', [700.0, 400.0]);
      expect(find.text(t.t('desktop_drop_hint')), findsNothing);
      await drop(tester, [promised], promise: true);
      expect(send, findsNothing);
      expect(promised.existsSync(), isFalse);
      Navigator.of(tester.element(composer), rootNavigator: root).pop();
      await settle(tester);
    }
    await close(tester);
  });

  testWidgets('桌面发送确认框开着时换了会话：确认框关掉，不发给任何人', (tester) async {
    final dir = useTempDir(tester);
    final notes = File('${dir.path}/a.txt')..writeAsStringSync('x');
    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    await dragCall(tester, 'entered', [700.0, 400.0]);
    await drop(tester, [notes]);
    final title = sendTitle(t.t('desktop_send_files_title'), 'U$_bob');
    expect(title, findsOneWidget);
    debugOpenNotification({
      'type': 'message',
      'from_user_id': _carol,
      'from_display_name': 'U$_carol',
      'conversation_id': 54,
    });
    await settle(tester);
    expect(tester.widget<ChatScreen>(find.byType(ChatScreen)).contactId, _carol);
    expect(title, findsNothing);
    expect(find.byType(TgDialog), findsNothing);
    expect(messages.uploads, isEmpty);
    expect(messages.requests, isEmpty);

    // 之后还能照常拖
    await dragCall(tester, 'entered', [700.0, 400.0]);
    await drop(tester, [notes]);
    expect(sendTitle(t.t('desktop_send_files_title'), 'U$_carol'),
        findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await close(tester);
  });

  Conversation withBob() => Conversation(
        id: _conv,
        contactUserId: _bob,
        contactUsername: 'u',
        contactDisplayName: 'U$_bob',
        lastMessage: '',
        lastMessageType: 1,
        lastActiveAt: 1,
        unreadCount: 1,
      );
  ChatScreen shownChat(WidgetTester tester) =>
      tester.widget<ChatScreen>(find.byType(ChatScreen));
  const tapped = {'type': 'message', 'from_user_id': _bob};

  testWidgets('首页：默认停在聊天，四个标签；聊天角标是私聊加群聊，不含静音的群；好友申请角标在联系人上',
      (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.ryanheise.just_audio.methods'),
        (_) => Completer<Object?>().future);
    for (final desktop in [false, true]) {
      DesktopLayout.debugOverride = desktop;
      addTearDown(() => DesktopLayout.debugOverride = null);
      await show(tester, const HomeScreen());
      await settle(tester);
      final (labels, index) = desktop
          ? switch (tester.widget<DesktopTabBar>(find.byType(DesktopTabBar))) {
              final nav => ([for (final i in nav.items) i.label], nav.currentIndex)
            }
          : switch (tester.widget<SonarBottomNav>(find.byType(SonarBottomNav))) {
              final nav => ([for (final i in nav.items) i.label], nav.currentIndex)
            };
      expect(labels, ['联系人', '通话', '聊天', '设置']);
      expect(index, 2);
      Widget? avatar() => desktop
          ? tester.widget<DesktopTabBar>(find.byType(DesktopTabBar)).items.last.avatar
          : tester.widget<SonarBottomNav>(find.byType(SonarBottomNav)).items.last.avatar;
      container(tester).read(userProfileProvider.notifier).state =
          AsyncValue.data(UserProfile(
              userId: 1, username: 'me', nickname: '阿狸', avatarUrl: '',
              phoneNumber: '13800000000', createdAt: 1, lastLoginAt: 1));
      await tester.pump();
      expect(avatar(), isA<SkinAvatar>().having((a) => a.label, '字', '阿'),
          reason: '「设置」显示自己的头像');
      List<int> badges() => desktop
          ? [
              for (final i in tester
                  .widget<DesktopTabBar>(find.byType(DesktopTabBar))
                  .items)
                i.badge
            ]
          : [
              for (final i in tester
                  .widget<SonarBottomNav>(find.byType(SonarBottomNav))
                  .items)
                i.badge
            ];
      expect(badges(), [0, 0, 0, 0]);
      final c = container(tester);
      c.read(conversationsProvider.notifier).onNewMessage(
          fromUserId: _bob, lastMessage: '1', timestamp: 600);
      c.read(groupUnreadProvider.notifier)
        ..increment(_gid, messageId: 1)
        ..increment(_gid, messageId: 2);
      await settle(tester);
      expect(badges(), [0, 0, 3, 0]);
      await push(tester, WsMessageType.friendRequest, {'from_username': 'x'});
      await settle(tester);
      expect(badges(), [1, 0, 3, 0]);

      await tester.runAsync(
          () => c.read(groupMuteProvider.notifier).toggle(_gid));
      await settle(tester);
      expect(badges(), [1, 0, 1, 0]);
      await tester.runAsync(
          () => c.read(groupMuteProvider.notifier).toggle(_gid));

      // 群列表刷新失败：列表还显示着上次的群，角标不能丢掉群的未读
      groups.unread = 4;
      await c.read(groupListProvider.notifier).refresh();
      await settle(tester);
      final before = badges()[2];
      expect(before, greaterThanOrEqualTo(5));
      groups.listFails = true;
      await c.read(groupListProvider.notifier).refresh();
      await settle(tester);
      expect(badges()[2], before);
      // 这时又来一条群消息，在原来的数上加
      c.read(groupUnreadProvider.notifier).increment(_gid, messageId: 3);
      await settle(tester);
      expect(badges()[2], before + 1);
      groups
        ..listFails = false
        ..unread = 0;

      await tester.tap(desktop ? find.byTooltip('联系人') : find.text('联系人').last);
      await settle(tester);
      expect(badges().first, 0);
      await close(tester);
    }
  });

  testWidgets('点群通知：桌面进右栏，左栏停在聊天，那一行是选中的；手机推入群聊页', (tester) async {
    const payload = {'type': 'group_message', 'group_id': _gid};
    await showDesktop(tester);
    debugOpenNotification(payload);
    await settle(tester);
    expect(find.byType(GroupChatScreen), findsOneWidget);
    expect(selected(tester, 'G'), isTrue);
    expect(selected(tester, 'U$_bob'), isFalse);
    // 切换标签，右栏的会话不变
    await press(
        tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit1);
    expect(find.byType(GroupChatScreen), findsOneWidget);
    await close(tester);

    DesktopLayout.debugOverride = null;
    await show(tester, const HomeScreen());
    debugOpenNotification(payload);
    await settle(tester);
    expect(find.byType(GroupChatScreen), findsOneWidget);
    await close(tester);
  });

  testWidgets('点通知时没带会话 id：列表里已经有了就直接用', (tester) async {
    private = [received(1)];
    await showDesktop(tester);
    debugOpenNotification(tapped);
    await tester.pump();
    await tester.pump();
    expect(shownChat(tester).conversationId, _conv);
    await settle(tester);
    expect(find.text('在吗'), findsOneWidget);
    await close(tester);
  });

  testWidgets('点通知时列表里还没有这个会话：去服务器查，显示刚收到的那条', (tester) async {
    _Conversations.hidden = true;
    addTearDown(() => _Conversations.hidden = false);
    private = [received(1)];
    await showDesktop(tester);
    messages.conversations.add(Future.value([withBob()]));
    debugOpenNotification(tapped);
    await settle(tester);
    expect(shownChat(tester).conversationId, _conv);
    expect(find.text('在吗'), findsOneWidget);
    await close(tester);
  });

  testWidgets('没有会话的聊天页正在查询时来了第一条消息：查完再查一次', (tester) async {
    _Conversations.hidden = true;
    addTearDown(() => _Conversations.hidden = false);
    await showDesktop(tester);
    final first = Completer<List<Conversation>>();
    messages.conversations
        .addAll([first.future, Future.value([withBob()])]);
    debugOpenNotification(tapped);
    await settle(tester);
    expect(shownChat(tester).conversationId, isNull);
    private.add(received(1));
    await pushFrom(tester, _bob, 1);
    first.complete([]);
    await settle(tester);
    expect(shownChat(tester).conversationId, _conv);
    expect(find.text('在吗'), findsOneWidget);
    await close(tester);
  });

  testWidgets('手机：没有会话的聊天页上正在通话，对方发来第一条消息时通话页不被关掉，结束后再换',
      (tester) async {
    _Conversations.hidden = true;
    addTearDown(() => _Conversations.hidden = false);
    await show(tester, const ChatScreen(contactId: _bob, contactName: 'Bob'));
    messages.conversations
        .addAll([for (var i = 0; i < 5; i++) Future.value([withBob()])]);
    final call = Object();
    ChatVisibility.callPageOpened(call);
    addTearDown(() => ChatVisibility.callPageClosed(call));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator).last);
    unawaited(navigator.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('通话中')))));
    await settle(tester);
    expect(find.text('通话中'), findsOneWidget);

    private.add(received(1));
    await pushFrom(tester, _bob, 1);
    await settle(tester);
    expect(find.text('通话中'), findsOneWidget);

    ChatVisibility.callPageClosed(call);
    navigator.pop();
    await settle(tester);
    expect(find.text('通话中'), findsNothing);
    final page = tester.widget<ChatScreen>(find.byType(ChatScreen));
    expect(page.conversationId, _conv);
    await close(tester);
  });

  testWidgets('新会话里一次拖入两个文件：发完才换页面', (tester) async {
    final dir = useTempDir(tester);
    await showDesktop(tester);
    unawaited(openChatRoute<void>(null,
        target: const DetailTarget.chat(_bob),
        builder: (_) => const ChatScreen(contactId: _bob, contactName: 'Bob')));
    await settle(tester);
    ChatScreen page() => tester.widget(find.byType(ChatScreen));
    await dragCall(tester, 'entered', [700.0, 400.0]);
    await drop(tester, [
      for (final n in ['1.txt', '2.txt'])
        File('${dir.path}/$n')..writeAsStringSync(n)
    ]);
    await tester
        .tap(find.widgetWithText(TgDialogButton, t.t('desktop_send_confirm')));
    await settle(tester);
    messages.requests[0].done.complete(1);
    await settle(tester);
    expect(page().conversationId, isNull);
    messages.requests[1].done.complete(2);
    await settle(tester);
    expect(page().conversationId, _conv);
    expect(messages.uploads, ['1.txt', '2.txt']);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  // ============= 群聊 =============

  Map<String, dynamic> groupMessage(int id, String cipher,
          {int type = 1, int from = _bob}) =>
      {
        'id': id,
        'group_id': _gid,
        'from_user_id': from,
        'from_username': 'bob',
        'message_type': type,
        'ciphertext': cipher,
        'message_key': 'g$id',
        'sent_at': 1700000000 + id,
      };

  Future<Map<String, dynamic>> fromBob(WidgetTester tester, int id, String text,
          {int type = 1}) async =>
      groupMessage(
          id,
          (await tester.runAsync(() => encryptGroupV3(
                plaintext: text,
                groupKey: groupKey,
                groupId: _gid,
                senderId: _bob,
                messageType: type,
                mid: newMessageId(),
                keyVersion: 1,
              )))!,
          type: type);

  final groupPage = find.byType(GroupChatScreen);
  final groupInput =
      find.descendant(of: groupPage, matching: find.byType(TextField));
  bool groupFocused(WidgetTester tester) =>
      tester.widget<TextField>(groupInput).focusNode!.hasFocus;

  Future<void> openGroup(WidgetTester tester, {int id = _gid}) async {
    unawaited(openChatRoute<void>(null,
        target: DetailTarget.group(id),
        builder: (_) => GroupChatScreen(groupId: id)));
    await settle(tester);
  }

  testWidgets('桌面窗口失焦时，开着的群来消息照计未读和角标，回来后清掉', (tester) async {
    // 群聊页会响提示音，测试环境没有播放器：一直不返回，由服务自己超时
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.ryanheise.just_audio.methods'),
        (_) => Completer<Object?>().future);
    await showDesktop(tester);
    final native = recordNative(tester);
    Object? badge() =>
        native.where((c) => c.method == 'setBadge').lastOrNull?.arguments;
    await openGroup(tester);
    lifecycle(tester, [AppLifecycleState.resumed]);
    await settle(tester);
    Future<void> receive(int id) async {
      groups.messages.add({
        'id': id,
        'group_id': _gid,
        'from_user_id': _bob,
        'message_type': 1,
        'ciphertext': 'x',
        'message_key': 'g$id',
        'sent_at': 1700000000 + id,
      });
      groups.unread++;
      await push(tester, WsMessageType.groupMessage,
          {'group_id': _gid, 'message_id': id, 'from_username': 'bob'});
      await settle(tester);
    }

    await receive(1);
    expect(badge() ?? 0, 0, reason: '在前台看着');
    await tester.pump(const Duration(seconds: 3));

    lifecycle(tester, blur);
    groups.reads = 0;
    await receive(2);
    await tester.pump(const Duration(seconds: 3));
    expect(badge(), 1);
    expect(groups.reads, 0);

    lifecycle(tester, [AppLifecycleState.resumed]);
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(groups.reads, 1);
    expect(badge(), 0);
    expect(container(tester).read(groupUnreadProvider)[_gid] ?? 0, 0);
    expect(container(tester).read(groupListProvider).value!.first.unreadCount,
        0);
    await close(tester);
  });

  final menuButton = find.byIcon(Icons.more_horiz_rounded);

  testWidgets('桌面群聊：切换会话后标记是新会话的，输入框有焦点；双栏没有返回键，单栏有', (tester) async {
    groups.second = true;
    await showDesktop(tester);
    final native = recordNative(tester);
    Object? marked(String method) =>
        native.lastWhere((c) => c.method == method).arguments;
    final ws = WebSocketService();
    await openGroup(tester);
    expect(ws.activeGroupId, _gid);
    expect(groupFocused(tester), isTrue);
    expect(back, findsNothing);
    expect(tester.getTopLeft(find.byType(ChatDesktopHeader)).dx, closeTo(324, 1));
    expect(find.descendant(of: groupPage, matching: find.text('2 人')),
        findsOneWidget);

    await openGroup(tester, id: _gid + 1);
    expect(ws.activeGroupId, _gid + 1);
    expect(marked('setActiveGroup'), _gid + 1);
    expect(groupFocused(tester), isTrue);

    await tester.tap(inList('U$_bob'));
    await settle(tester);
    expect(ws.activeGroupId, isNull);
    expect(ws.activeContactId, _bob);
    expect(marked('setActiveConversation'), _bob);

    await openGroup(tester);
    expect(ws.activeContactId, isNull);
    expect(ws.activeGroupId, _gid);
    expect(marked('setActiveGroup'), _gid);

    tester.view.physicalSize = const Size(460, 900);
    await settle(tester);
    await tester.tap(back);
    await settle(tester);
    expect(groupPage, findsNothing);
    expect(ws.activeGroupId, isNull);
    expect(marked('setActiveGroup'), isNull);
    await close(tester);
  });

  testWidgets('桌面群聊：菜单弹在按钮下方；群信息、成员、邀请、待确认成员都在右栏里打开',
      (tester) async {
    await showDesktop(tester);
    await openGroup(tester);
    Future<void> choose(String key) async {
      await tester.tap(menuButton);
      await settle(tester);
      expect(find.byType(BottomSheet), findsNothing, reason: '菜单是卡片');
      expect(tester.getRect(find.byType(ListTile).last).bottom, lessThan(900));
      await tester.tap(find.text(t.t(key)));
      await settle(tester);
    }

    void inRightPane(Finder f) {
      expect(f, findsOneWidget);
      expect(tester.getRect(f).left, greaterThanOrEqualTo(324));
      expect(inList('U$_bob'), findsOneWidget, reason: '左栏还在');
    }

    await tester.tap(find.descendant(of: groupPage, matching: find.text('2 人')));
    await settle(tester);
    inRightPane(find.byType(GroupInfoScreen));
    expect(find.text(t.t('group_edit_info')), findsOneWidget);
    tester.view.physicalSize = const Size(1700, 900);
    await settle(tester);
    expect(
        tester
            .getSize(find.widgetWithText(SettingsRow, t.t('group_edit_info')))
            .width,
        lessThanOrEqualTo(674),
        reason: '右栏很宽时不拉满');
    tester.view.physicalSize = const Size(1080, 900);
    await settle(tester);
    await tester.tap(find.byType(SettingsBackButton));
    await settle(tester);
    await choose('group_info');
    inRightPane(find.byType(GroupInfoScreen));
    // 盖着资料页时再点同一个群：回到聊天
    await openGroup(tester);
    expect(find.byType(GroupInfoScreen), findsNothing);
    await choose('group_pending_title');
    inRightPane(find.byType(PendingMembersScreen));
    // 盖着下级页时再点同一个群：回到聊天
    await openGroup(tester);
    expect(find.byType(PendingMembersScreen), findsNothing);
    expect(groupFocused(tester), isTrue);
    await choose('group_invite');
    inRightPane(find.byType(InviteFriendsScreen));

    // 群被解散：盖着下级页时也要关掉群聊页本身
    await push(tester, 'group_dissolved', {'group_id': _gid, 'group_name': 'G'});
    await settle(tester);
    expect(groupPage, findsNothing);
    expect(find.byType(InviteFriendsScreen), findsNothing);
    expect(find.byType(DesktopEmptyDetail), findsOneWidget);
    expect(DesktopNav.current.value, isNull);
    await close(tester);
  });

  testWidgets('桌面邀请好友：成功后关掉等待框和邀请页，群聊页还在', (tester) async {
    _NoFriends.friends = [
      Friend(
          userId: _bob,
          username: 'bob',
          status: FriendStatus.accepted,
          isInitiator: true,
          createdAt: DateTime(2026)),
    ];
    await showDesktop(tester);
    await openGroup(tester);
    await tester.tap(menuButton);
    await settle(tester);
    await tester.tap(find.text(t.t('group_invite')));
    await settle(tester);
    await tester.tap(find.byType(TgCheck));
    await settle(tester);
    groups.slow = Completer();
    await tester.tap(find.text('${t.t('invite_confirm')} (1)'));
    await settle(tester);
    expect(find.text(t.t('inviting')), findsOneWidget);
    groups.slow!.complete();
    await settle(tester);
    expect(groups.invited, [_bob]);
    expect(find.text(t.t('inviting')), findsNothing);
    expect(find.byType(InviteFriendsScreen), findsNothing);
    expect(groupPage, findsOneWidget);
    await close(tester);
  });

  // 五处等待框：打开它的步骤、等待时的文字、失败的提示、成功后群聊页关不关
  final waits = <String,
      (Future<void> Function(WidgetTester), String, String, bool)>{
    '清除历史': (
      (tester) async {
        await tester.tap(menuButton);
        await settle(tester);
        await tester.tap(find.text(t.t('group_clear_history')));
        await settle(tester);
        await tester.tap(find.widgetWithText(
            TgDialogButton, t.t('group_clear_history_action')));
      },
      'group_clear_history',
      'operation_failed',
      false
    ),
    '解散群': (
      (tester) async {
        await tester.tap(menuButton);
        await settle(tester);
        await tester.tap(find.text(t.t('group_dissolve')));
        await settle(tester);
        await tester
            .tap(find.widgetWithText(TgDialogButton, t.t('group_dissolve')));
      },
      'group_dissolving',
      'group_dissolve_failed',
      true
    ),
    '换群头像': (
      (tester) async {
        final picker = ImagePickerPlatform.instance;
        ImagePickerPlatform.instance = _Picker();
        addTearDown(() => ImagePickerPlatform.instance = picker);
        await tester
            .tap(find.descendant(of: groupPage, matching: find.text('2 人')));
        await settle(tester);
        await tester.tap(find.text(t.t('group_set_avatar')));
      },
      'uploading_avatar',
      'group_avatar_upload_failed',
      false
    ),
    '改群资料': (
      (tester) async {
        await tester
            .tap(find.descendant(of: groupPage, matching: find.text('2 人')));
        await settle(tester);
        await tester.tap(find.text(t.t('group_edit_info')));
        await settle(tester);
        await tester.tap(find.widgetWithText(TgDialogButton, t.t('save')));
      },
      'saving',
      'group_info_update_failed',
      false
    ),
    '退群': (
      (tester) async {
        await tester.tap(menuButton);
        await settle(tester);
        await tester.tap(find.text(t.t('group_leave')));
        await settle(tester);
        await tester.tap(find.widgetWithText(TgDialogButton, t.t('group_leave')));
      },
      'group_leaving',
      'group_leave_failed',
      true
    ),
  };
  for (final MapEntry(key: name, value: (start, waiting, failed, closes))
      in waits.entries) {
    testWidgets('桌面$name的等待框：失败、途中换了会话、成功都只关它自己', (tester) async {
      if (name == '解散群') groups.role = GroupRole.owner;
      await showDesktop(tester);
      await openGroup(tester);
      final box = find.byType(CircularProgressIndicator);
      // 改资料、换头像在群资料页里进行，完成后仍停在那里
      final chatPage = find.byType(GroupChatScreen, skipOffstage: false);
      Future<void> begin() async {
        final info = find.byType(SettingsBackButton);
        if (info.evaluate().isNotEmpty) {
          await tester.tap(info);
          await settle(tester);
        }
        groups.slow = Completer();
        await start(tester);
        await settle(tester);
        expect(find.text(t.t(waiting)), findsOneWidget);
        expect(box, findsOneWidget);
      }

      await begin();
      groups.slow!.completeError(Exception('断网'));
      await settle(tester);
      expect(box, findsNothing);
      expect(
          name == '换群头像' || name == '改群资料'
              ? find.text('${t.t(failed)}: 断网')
              : find.text(t.t(failed)),
          findsOneWidget);
      expect(chatPage, findsOneWidget);
      if (find.text(t.t('ok')).evaluate().isNotEmpty) {
        await tester.tap(find.text(t.t('ok')));
      }
      await waitForSnackBar(tester);

      // 等待时点了通知
      await begin();
      unawaited(openChatRoute<void>(null,
          target: const DetailTarget.chat(_bob), builder: (_) => chat));
      await settle(tester);
      groups.slow!.complete();
      await settle(tester);
      expect(box, findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget, reason: '新会话不受影响');

      await openGroup(tester);
      await begin();
      groups.slow!.complete();
      await settle(tester);
      expect(box, findsNothing);
      expect(chatPage, closes ? findsNothing : findsOneWidget);
      expect(find.byType(DesktopShell), findsOneWidget);
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  }

  testWidgets('桌面群聊右键：文字能复制和举报；附件只能在访达中显示和举报，不给复制', (tester) async {
    groups.messages = [
      await fromBob(tester, 1, '在吗'),
      await fromBob(
          tester, 2, jsonEncode({'url': '/uploads/messages/g.bin', 'name': '合同.pdf'}),
          type: AppConfig.messageTypeFile),
    ];
    final downloads = Directory.systemTemp.createTempSync('m6_downloads');
    final fetch = AttachmentService.fetch;
    final directory = AttachmentService.downloadsDirectory;
    AttachmentService.fetch = (_) async => Uint8List.fromList([1, 2, 3]);
    AttachmentService.downloadsDirectory = () async => downloads;
    addTearDown(() {
      AttachmentService.fetch = fetch;
      AttachmentService.downloadsDirectory = directory;
      downloads.deleteSync(recursive: true);
    });
    await showDesktop(tester);
    final native = recordNative(tester);
    await openGroup(tester);
    await rightClick(tester, find.text('在吗'));
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text(t.t('copy')), findsOneWidget);
    expect(find.text(t.t('desktop_reveal_in_finder')), findsNothing);
    await tester.tap(find.text(t.t('report_message')));
    await settle(tester);
    await tester.tap(find.text(t.t('cancel')));
    await settle(tester);
    expect(groupPage, findsOneWidget);
    expect(groupFocused(tester), isTrue);

    await rightClick(tester, find.text('合同.pdf'));
    expect(find.text(t.t('copy')), findsNothing, reason: '明文里有解密密钥');
    expect(find.text(t.t('report_message')), findsOneWidget);
    await tester.tap(find.text(t.t('desktop_reveal_in_finder')));
    await settle(tester);
    expect(native.lastWhere((c) => c.method == 'revealInFinder').arguments,
        '${downloads.path}/Bat Talk/合同.pdf');
    await close(tester);
  });

  testWidgets('手机群聊：有拍照入口，文字长按是底部弹层、附件没有菜单，返回键和回车不变', (tester) async {
    groups.messages = [
      await fromBob(tester, 1, '在吗'),
      await fromBob(
          tester, 2, jsonEncode({'url': '/uploads/messages/g.bin', 'name': '合同.pdf'}),
          type: AppConfig.messageTypeFile),
    ];
    await show(tester, group);
    expect(back, findsOneWidget);
    expect(menuButton, findsNothing);
    expect(find.byType(ChatDesktopHeader), findsNothing);
    expect(groupFocused(tester), isFalse);
    expect(tester.widget<TextField>(input).textInputAction, TextInputAction.send);
    await tester.longPress(find.text('在吗'));
    await settle(tester);
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.tapAt(const Offset(200, 20));
    await settle(tester);
    await tester.tap(find.byIcon(Icons.attach_file_rounded));
    await settle(tester);
    expect(find.text(t.t('take_photo')), findsOneWidget);
    await tester.tapAt(const Offset(200, 20));
    await settle(tester);
    await tester.longPress(find.text('合同.pdf'));
    await settle(tester);
    expect(find.byType(BottomSheet), findsNothing);
    await close(tester);
  });

  for (final isGroup in [false, true]) {
    testWidgets('桌面${isGroup ? '群聊' : '私聊'}改成 ⌘+Return 发送：Return 换行，组字中都不发，改回来立即生效',
        (tester) async {
      final box = Hive.box(AppConfig.settingsBox);
      addTearDown(() async {
        if (box.isOpen) await box.delete(DesktopPref.commandReturn.key);
      });
      await showDesktop(tester);
      if (isGroup) {
        await openGroup(tester);
      } else {
        await tester.tap(inList('U$_bob'));
        await settle(tester);
      }
      final field = isGroup ? groupInput : composer;
      TextEditingController controller() =>
          tester.widget<TextField>(field).controller!;
      int sent() => isGroup ? groups.requests.length : messages.requests.length;
      const command = LogicalKeyboardKey.metaLeft;
      const enter = LogicalKeyboardKey.enter;
      await tester.enterText(field, '你好');
      await press(tester, command, enter);
      expect((sent(), controller().text), (0, '你好'), reason: '默认不管 ⌘+Return');

      // 输入框已经开着，改了马上生效
      await box.put(DesktopPref.commandReturn.key, true);
      await tester.sendKeyEvent(enter);
      await settle(tester);
      expect((sent(), controller().text), (0, '你好\n'));
      await press(tester, LogicalKeyboardKey.shiftLeft, enter);
      expect((sent(), controller().text), (0, '你好\n\n'));

      controller().value = const TextEditingValue(
        text: 'nihao',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      );
      await tester.sendKeyEvent(enter);
      await press(tester, command, enter);
      expect((sent(), controller().text), (0, 'nihao'), reason: '留给输入法');

      controller().value = const TextEditingValue(
          text: '你好', selection: TextSelection.collapsed(offset: 2));
      await press(tester, command, enter);
      await settle(tester);
      expect((sent(), controller().text), (1, ''));
      (isGroup ? groups.requests.single.done : messages.requests.single.done)
          .complete(1);
      await settle(tester);

      await box.put(DesktopPref.commandReturn.key, false);
      await tester.enterText(field, '再见');
      await tester.sendKeyEvent(enter);
      await settle(tester);
      expect((sent(), controller().text), (2, ''));
      (isGroup ? groups.requests.last.done : messages.requests.last.done)
          .complete(2);
      await settle(tester);
      await close(tester);
    });
  }

  testWidgets('桌面群聊输入：组字中回车不发，回车发送，Shift+回车换行；没有拍照入口', (tester) async {
    await showDesktop(tester);
    await openGroup(tester);
    await tester.tap(find.byIcon(Icons.attach_file_rounded));
    await settle(tester);
    expect(find.text(t.t('take_photo')), findsNothing);
    expect(find.text(t.t('attach_file')), findsOneWidget);
    await tester.tapAt(const Offset(700, 30));
    await settle(tester);

    TextEditingController controller() =>
        tester.widget<TextField>(groupInput).controller!;
    controller().value = const TextEditingValue(
      text: 'nihao',
      selection: TextSelection.collapsed(offset: 5),
      composing: TextRange(start: 0, end: 5),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(groups.requests, isEmpty);
    controller().value = const TextEditingValue(
        text: '你好', selection: TextSelection.collapsed(offset: 2));
    await press(tester, LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.enter);
    expect(controller().text, '你好\n');
    expect(groups.requests, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(groups.requests, hasLength(1));
    expect(controller().text, '');
    groups.requests.single.done.complete(1);
    await settle(tester);
    await close(tester);
  });

  testWidgets('桌面群聊：粘贴图片先确认；拖入超限的不发；切走后剩下的照发、发完删副本', (tester) async {
    final dir = useTempDir(tester);
    await showDesktop(tester);
    final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    recordNative(tester,
        reply: (call) =>
            call.method == 'readClipboard' ? {'imagePng': png} : null);
    await openGroup(tester);
    await press(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyV);
    expect(sendTitle(t.t('desktop_send_images_title'), 'G'), findsOneWidget);
    expect(messages.uploads, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(messages.uploads.single, endsWith('.png'));
    groups.requests.single.done.complete(1);
    await settle(tester);

    final a = File('${dir.path}/a.txt')..writeAsStringSync('a');
    final b = File('${dir.path}/b.txt')..writeAsStringSync('b');
    final big = File('${dir.path}/big.zip');
    big.openSync(mode: FileMode.write)
      ..truncateSync(AppConfig.maxFileSize + 1)
      ..closeSync();
    await dragCall(tester, 'entered', [700.0, 400.0]);
    expect(find.text(t.t('desktop_drop_hint')), findsOneWidget);
    await drop(tester, [a, big, b]);
    expect(find.text(t.t('desktop_send_too_large')), findsOneWidget);
    final uploading = Completer<void>();
    messages.upload = (_) => uploading.future;
    await tester
        .tap(find.widgetWithText(TgDialogButton, t.t('desktop_send_confirm')));
    await settle(tester);
    expect(messages.uploads.skip(1), ['a.txt']);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    expect(groupPage, findsNothing);
    uploading.complete();
    await settle(tester);
    for (var i = 1; i < 3; i++) {
      expect(groups.requests, hasLength(i + 1));
      groups.requests[i].done.complete(i + 1);
      await settle(tester);
    }
    expect(messages.uploads.skip(1), ['a.txt', 'b.txt']);
    expect(messages.requests, isEmpty, reason: '不能发到新打开的会话');
    expect(copiesIn(dir), isEmpty);
    expect(tester.takeException(), isNull);
    await close(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('通话记录标明类型，点了按原类型回拨；菜单里两种都有', (tester) async {
    await tester.runAsync(() => Hive.box(AppConfig.settingsBox)
        .put('call_camera_intro_confirmed', true));
    final calls = <(int, bool)>[];
    presentCall = (_, call, {onReady}) async =>
        calls.add((call.contactId, call.video));
    addTearDown(() => presentCall = pushCallScreen);
    String record(String rest) => '{"duration":65,"connected":$rest}';
    private = [
      received(1, text: record('true'), type: AppConfig.messageTypeCall),
      received(2,
          text: record('true,"media":"video"'),
          type: AppConfig.messageTypeCall),
      received(3,
          text: record('false,"reason":"timeout","media":"video"'),
          type: AppConfig.messageTypeCall),
      received(4,
          text: '{"duration":31,"connected":true}',
          type: AppConfig.messageTypeCall),
      received(5,
          text: '{"duration":120,"connected":true}',
          type: AppConfig.messageTypeCall),
    ];
    await show(tester, chat);
    expect(find.text('语音通话 · 31秒'), findsOneWidget);
    expect(find.text('语音通话 · 2分'), findsOneWidget);
    await useLanguage(tester, AppLanguage.en);
    for (final label in [
      'Voice call · 31 sec',
      'Voice call · 2 min',
      'Voice call · 1 min 5 sec',
    ]) {
      expect(find.text(label), findsOneWidget);
    }
    await useLanguage(tester, AppLanguage.zh);
    for (final label in ['语音通话 · 1分5秒', '视频通话 · 1分5秒', '视频通话 · 未接来电']) {
      await tester.tap(find.text(label));
      await settle(tester);
    }
    expect(calls, [(_bob, false), (_bob, true), (_bob, true)]);

    calls.clear();
    for (final key in ['voice_call', 'call_video']) {
      await tester.tap(find
          .descendant(
              of: find.byType(ChatScreen), matching: find.byType(SkinAvatar))
          .last);
      await settle(tester);
      await tester.tap(find.text(t.t(key)));
      await settle(tester);
      await tester.tap(find.byType(SettingsBackButton));
      await settle(tester);
    }
    expect(calls, [(_bob, false), (_bob, true)]);
    await close(tester);
  });

  testWidgets('返回胶囊的未读：不算当前会话和免打扰的群；读完消失', (tester) async {
    _Conversations.unread = {_bob: 5, _carol: 3};
    addTearDown(() => _Conversations.unread = {});
    groups
      ..second = true
      ..unread = 4;
    Finder badge(String s) =>
        find.descendant(of: find.byType(ChatHeader), matching: find.text(s));
    await show(tester, chat);
    expect(badge('11'), findsOneWidget, reason: '3 + 两个群各 4');
    // 打开聊天会清掉它自己的未读，排除的是哪个会话要直接问
    expect(
        container(tester)
            .read(otherUnreadProvider(const DetailTarget.chat(_carol))),
        8);
    expect(
        container(tester)
            .read(otherUnreadProvider(const DetailTarget.group(_gid))),
        7);
    container(tester).read(groupMuteProvider.notifier).toggle(_gid + 1);
    await settle(tester);
    expect(badge('7'), findsOneWidget);
    container(tester).read(groupMuteProvider.notifier).toggle(_gid);
    container(tester).read(conversationsProvider.notifier).clearUnread(_carol);
    await settle(tester);
    expect(
        find.descendant(
            of: find.byType(ChatHeader),
            matching: find.textContaining(RegExp(r'^\d+\+?$'))),
        findsNothing);
    await close(tester);
  });

  testWidgets('私聊连发：同一串挨着、只有最后一条带尾巴；换人或跨天断开', (tester) async {
    private = [
      received(1, text: '一'),
      received(2, text: '二'),
      received(3, text: '三', from: _carol),
    ];
    await show(tester, chat);
    Rect of(String s) => tester.getRect(find.widgetWithText(ChatTextBubble, s));
    BubbleRun run(String s) => tester
        .widget<ChatTextBubble>(find.widgetWithText(ChatTextBubble, s))
        .run;
    expect(of('一').left, 10);
    expect(of('二').top - of('一').bottom, 2);
    expect(of('三').top - of('二').bottom, 8);
    expect(run('一'), (first: true, last: false));
    expect(run('二'), (first: false, last: true));
    expect(run('三'), kSingleBubble);
    await close(tester);
  });

  testWidgets('联系人资料页：每一项都真的能用，没有的功能不摆按钮', (tester) async {
    _NoFriends.friends = [
      Friend(
          userId: _bob,
          username: 'bobby',
          status: FriendStatus.accepted,
          isInitiator: true,
          createdAt: DateTime(2026)),
    ];
    addTearDown(() => _NoFriends.friends = []);
    await show(tester, chat);
    final info = find.byType(ContactInfoScreen);
    await tester.tap(find.descendant(
          of: find.byType(ChatHeader), matching: find.byType(SkinAvatar)));
    await settle(tester);
    expect(info, findsOneWidget);
    expect(find.text('@bobby'), findsOneWidget);
    expect(find.text(t.t('contact_unverified')), findsOneWidget);
    for (final fake in ['静音', '搜索', '媒体', '链接', '动态']) {
      expect(find.descendant(of: info, matching: find.text(fake)), findsNothing);
    }
    await tester.tap(find.text(t.t('safety_title')));
    await settle(tester);
    expect(find.byType(ContactSecurityScreen), findsOneWidget);
    Navigator.of(tester.element(find.byType(ContactSecurityScreen))).pop();
    await settle(tester);
    for (final (key, shown) in [
      ('block_user', find.byType(TgDialog)),
      ('report_user', find.text(t.t('report_reason_label'))),
    ]) {
      await tester.tap(find.text(t.t('more')));
      await settle(tester);
      await tester.tap(find.text(t.t(key)));
      await settle(tester);
      expect(shown, findsOneWidget, reason: key);
      await tester.tap(find.text(t.t('cancel')));
      await settle(tester);
      expect(info, findsOneWidget, reason: '关弹窗不关资料页');
    }
    await close(tester);
  });

  GroupMember member(int id, String name, GroupRole role) => GroupMember(
      userId: id,
      username: 'user$id',
      displayName: name,
      role: role,
      joinedAt: DateTime(2026),
      isMuted: false);

  testWidgets('手机群资料页：旧菜单的每一项都在，静音真的生效，普通成员不能改也不能移除',
      (tester) async {
    groups.members = [
      member(1, '甲', GroupRole.owner),
      member(2, '乙', GroupRole.admin),
      member(3, '丙', GroupRole.member),
    ];
    for (final role in GroupRole.values) {
      groups.role = role;
      await show(tester, group);
      await tester.tap(find.descendant(
          of: find.byType(ChatHeader), matching: find.byType(SkinAvatar)));
      await settle(tester);
      expect(find.byType(GroupInfoScreen), findsOneWidget);
      final canEdit = role != GroupRole.member;
      for (final key in ['group_edit_info', 'group_set_avatar']) {
        expect(find.text(t.t(key)), canEdit ? findsOneWidget : findsNothing);
      }
      for (final key in [
        'group_pending_title',
        'group_security_title',
        'group_invite'
      ]) {
        expect(find.text(t.t(key)), findsOneWidget, reason: '$role $key');
      }
      expect(find.widgetWithText(RoleTag, '群主'), findsOneWidget);
      expect(find.widgetWithText(RoleTag, '管理员'), findsOneWidget);
      expect(find.widgetWithText(RoleTag, '成员'), findsNothing);
      await useLanguage(tester, AppLanguage.en);
      expect(find.widgetWithText(RoleTag, 'owner'), findsOneWidget);
      expect(find.widgetWithText(RoleTag, 'admin'), findsOneWidget);
      await useLanguage(tester, AppLanguage.zh);
      // 群主不能被移除，其余两人管理员以上可以
      expect(find.byTooltip(t.t('kick_member')),
          canEdit ? findsNWidgets(2) : findsNothing);

      final muted = container(tester).read(groupMuteProvider).contains(_gid);
      await tester.tap(find.text(t.t(muted ? 'group_unmute' : 'group_mute')));
      await settle(tester);
      expect(container(tester).read(groupMuteProvider).contains(_gid), !muted);

      await tester.tap(find.text(t.t('more')));
      await settle(tester);
      final owner = role == GroupRole.owner;
      expect(find.text(t.t('group_clear_history')), findsOneWidget);
      expect(find.text(t.t('group_dissolve')),
          owner ? findsOneWidget : findsNothing);
      expect(
          find.text(t.t('group_leave')), owner ? findsNothing : findsOneWidget);
      await tester.tapAt(const Offset(200, 20));
      await settle(tester);
      await close(tester);
    }
  });

  testWidgets('手机群资料页退群：关掉资料页和群聊页；开着资料页时群被解散也一样', (tester) async {
    final chatPage = find.byType(GroupChatScreen, skipOffstage: false);
    final infoPage = find.byType(GroupInfoScreen, skipOffstage: false);
    Future<void> openInfo() async {
      await show(tester, const Scaffold(body: Text('首页')));
      navigatorKey.currentState!
          .push(MaterialPageRoute<void>(builder: (_) => group));
      await settle(tester);
      await tester.tap(find.descendant(
          of: find.byType(ChatHeader), matching: find.byType(SkinAvatar)));
      await settle(tester);
      expect(infoPage, findsOneWidget);
    }

    groups.role = GroupRole.member;
    await openInfo();
    await tester.tap(find.text(t.t('more')));
    await settle(tester);
    await tester.tap(find.text(t.t('group_leave')));
    await settle(tester);
    groups.slow = Completer()..complete();
    await tester.tap(find.widgetWithText(TgDialogButton, t.t('group_leave')));
    await settle(tester);
    expect(chatPage, findsNothing);
    expect(infoPage, findsNothing);
    expect(find.text('首页'), findsOneWidget);
    await waitForSnackBar(tester);
    await close(tester);

    await openInfo();
    await push(tester, 'group_dissolved', {'group_id': _gid, 'group_name': 'G'});
    await settle(tester);
    expect(chatPage, findsNothing);
    expect(infoPage, findsNothing);
    expect(find.text('首页'), findsOneWidget);
    await waitForSnackBar(tester);
    await close(tester);
  });

  final chatPages = find.byType(ChatScreen, skipOffstage: false);
  final groupPages = find.byType(GroupChatScreen, skipOffstage: false);
  final infoPages = find.byType(GroupInfoScreen, skipOffstage: false);
  Finder headerAvatar() => find.descendant(
      of: find.byType(ChatHeader), matching: find.byType(SkinAvatar));

  /// 首页上面打开 [page]，再进它的资料页。
  Future<void> openInfoOver(WidgetTester tester, Widget page) async {
    silence(tester);
    await show(tester, const Scaffold(body: Text('首页')));
    await pushPage(tester, page);
    await tester.tap(headerAvatar());
    await settle(tester);
  }

  testWidgets('一次发几个文件都失败：合成一条写明几个；只有一个时写原因或文件名', (tester) async {
    final dir = useTempDir(tester);
    final files = [
      for (final n in ['a', 'b', 'c'])
        File('${dir.path}/$n.txt')..writeAsStringSync('x')
    ];
    for (final inGroup in [false, true]) {
      for (final (count, leave) in [(3, false), (3, true), (1, false), (1, true)]) {
        final reason = '群聊 $inGroup，$count 个，离开 $leave';
        final uploading = Completer<void>();
        await showDesktop(tester);
        messages.upload = (_) async {
          await uploading.future;
          throw Exception('断网');
        };
        if (inGroup) {
          await openGroup(tester);
        } else {
          await tester.tap(inList('U$_bob'));
          await settle(tester);
        }
        await dragCall(tester, 'entered', [700.0, 400.0]);
        await drop(tester, files.take(count).toList());
        await tester.tap(
            find.widgetWithText(TgDialogButton, t.t('desktop_send_confirm')));
        await settle(tester);
        if (leave) {
          await tester.tap(inList('U$_carol'));
          await settle(tester);
        }
        uploading.complete();
        await settle(tester);
        expect(find.byType(ToastBar), findsOneWidget, reason: reason);
        expect(
            tester.widget<ToastBar>(find.byType(ToastBar)).message,
            count > 1
                ? '$count 个文件发送失败'
                : '${t.t('send_file_failed')}: ${leave ? 'a.txt' : '断网'}',
            reason: reason);
        await waitForSnackBar(tester);
        expect(find.byType(ToastBar), findsNothing);
        await close(tester);
      }
    }
  });

  testWidgets('手机举报、改群资料：安全区和键盘都不挡按钮', (tester) async {
    addTearDown(tester.view.reset);
    await openInfoOver(tester, chat);
    await tester.tap(find.text(t.t('more')));
    await settle(tester);
    await tester.tap(find.text(t.t('report_user')));
    await settle(tester);
    expect(find.text(t.t('report_submit')), findsOneWidget);
    await expectDialogButtonsReachable(tester);
    await close(tester);
    tester.view.reset();

    groups.role = GroupRole.admin;
    await openInfoOver(tester, group);
    await tester.tap(find.text(t.t('group_edit_info')));
    await settle(tester);
    expect(find.text(t.t('save')), findsOneWidget);
    await expectDialogButtonsReachable(tester);
    await close(tester);
  });

  Future<void> endCall(WidgetTester tester, _Call call) async {
    call.end();
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(find.byType(CallScreen), findsNothing);
    expect(find.text('首页'), findsOneWidget);
  }

  for (final notice in ['解散', '被踢']) {
    final (type, extra) = notice == '解散'
        ? ('group_dissolved', <String, Object>{'group_name': 'G'})
        : ('group_member_removed', <String, Object>{'reason': 'kicked'});
    Map<String, Object> data() => {
          'group_id': _gid,
          if (notice == '被踢') 'removed_user_id': uid,
          ...extra,
        };

    testWidgets('手机通话盖着资料页和下级页时群$notice：全部关掉，通话页还在', (tester) async {
      await openInfoOver(tester, group);
      await tester.tap(find.text(t.t('group_invite')));
      await settle(tester);
      expect(find.byType(InviteFriendsScreen), findsOneWidget);
      final call = _Call();
      await pushPage(tester, callPage(call));
      await push(tester, type, data());
      await settle(tester);
      expect(find.byType(CallScreen), findsOneWidget);
      expect(groupPages, findsNothing);
      expect(infoPages, findsNothing);
      expect(find.byType(InviteFriendsScreen, skipOffstage: false),
          findsNothing);
      await endCall(tester, call);
      await close(tester);
    });
  }

  testWidgets('自己被移出群：手机和桌面都关掉群聊页和下级页并提示；别人被移出、自己退出不关',
      (tester) async {
    Future<void> removed(int who, String reason) async {
      await push(tester, 'group_member_removed', {
        'group_id': _gid,
        'removed_user_id': who,
        'removed_username': 'X',
        'reason': reason
      });
      await settle(tester);
    }

    await openInfoOver(tester, group);
    await removed(_carol, 'kicked');
    await removed(uid, 'left');
    expect(infoPages, findsOneWidget);
    await removed(uid, 'kicked');
    expect(find.text(t.t('group_kicked_notice')), findsOneWidget);
    expect(groupPages, findsNothing);
    expect(infoPages, findsNothing);
    expect(find.text('首页'), findsOneWidget);
    await waitForSnackBar(tester);
    await close(tester);

    await showDesktop(tester);
    await openGroup(tester);
    await tester.tap(menuButton);
    await settle(tester);
    await tester.tap(find.text(t.t('group_info')));
    await settle(tester);
    await removed(uid, 'kicked');
    expect(groupPages, findsNothing);
    expect(infoPages, findsNothing);
    expect(find.byType(DesktopEmptyDetail), findsOneWidget);
    expect(DesktopNav.current.value, isNull);
    await waitForSnackBar(tester);
    await close(tester);
  });

  for (final dissolve in [false, true]) {
    final key = dissolve ? 'group_dissolve' : 'group_leave';
    testWidgets('手机${dissolve ? '解散' : '退群'}等待时来电：成功后只关群聊页，通话页还在',
        (tester) async {
      groups.role = dissolve ? GroupRole.owner : GroupRole.member;
      await openInfoOver(tester, group);
      await tester.tap(find.text(t.t('more')));
      await settle(tester);
      await tester.tap(find.text(t.t(key)));
      await settle(tester);
      groups.slow = Completer();
      await tester.tap(find.widgetWithText(TgDialogButton, t.t(key)));
      await settle(tester);
      final call = _Call();
      await pushPage(tester, callPage(call));
      groups.slow!.complete();
      await settle(tester);
      expect(find.byType(CallScreen), findsOneWidget);
      expect(groupPages, findsNothing);
      await endCall(tester, call);
      await close(tester);
    });
  }

  testWidgets('从资料页屏蔽成功：资料页和聊天页一起关；等待时来电不关通话页；失败都留着',
      (tester) async {
    addTearDown(() => _NoFriends.blocking = null);
    final infos = find.byType(ContactInfoScreen, skipOffstage: false);
    Future<void> block() async {
      await tester.tap(find.text(t.t('more')));
      await settle(tester);
      await tester.tap(find.text(t.t('block_user')));
      await settle(tester);
      _NoFriends.blocking = Completer();
      await tester.tap(find.descendant(
          of: find.byType(TgDialog),
          matching: find.widgetWithText(TgDialogButton, t.t('block_user'))));
      await settle(tester);
    }

    await openInfoOver(tester, chat);
    await block();
    _NoFriends.blocking!.completeError(Exception('断网'));
    await settle(tester);
    expect(infos, findsOneWidget);
    expect(chatPages, findsOneWidget);
    await waitForSnackBar(tester);
    await block();
    _NoFriends.blocking!.complete();
    await settle(tester);
    expect(infos, findsNothing);
    expect(chatPages, findsNothing);
    expect(find.text('首页'), findsOneWidget);
    await waitForSnackBar(tester);
    await close(tester);

    await openInfoOver(tester, chat);
    await block();
    final call = _Call();
    await pushPage(tester, callPage(call));
    _NoFriends.blocking!.complete();
    await settle(tester);
    expect(find.byType(CallScreen), findsOneWidget);
    expect(infos, findsNothing);
    expect(chatPages, findsNothing);
    await endCall(tester, call);
    await close(tester);

    await showDesktop(tester);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    await tester.tap(menuButton);
    await settle(tester);
    await tester.tap(find.text(t.t('contact_info')));
    await settle(tester);
    await block();
    _NoFriends.blocking!.complete();
    await settle(tester);
    expect(infos, findsNothing);
    expect(chatPages, findsNothing);
    expect(find.byType(DesktopEmptyDetail), findsOneWidget);
    await waitForSnackBar(tester);
    await close(tester);
  });

  testWidgets('群资料没加载出来：资料页能打开，静音、安全、清除照常；重试成功后才有退群',
      (tester) async {
    groups
      ..offline = true
      ..role = GroupRole.member;
    await openInfoOver(tester, group);
    expect(infoPages, findsOneWidget);
    final muted = container(tester).read(groupMuteProvider).contains(_gid);
    await tester.tap(find.text(t.t(muted ? 'group_unmute' : 'group_mute')));
    await settle(tester);
    expect(container(tester).read(groupMuteProvider).contains(_gid), !muted);
    await tester.tap(find.text(t.t('group_security_title')));
    await settle(tester);
    expect(find.byType(TgDialog), findsOneWidget);
    await tester.tap(find.text(t.t('close')));
    await settle(tester);
    Future<void> more() async {
      await tester.tap(find.text(t.t('more')));
      await settle(tester);
      expect(find.text(t.t('group_clear_history')), findsOneWidget);
      expect(find.text(t.t('group_dissolve')), findsNothing);
    }

    await more();
    expect(find.text(t.t('group_leave')), findsNothing);
    await tester.tapAt(const Offset(200, 20));
    await settle(tester);

    groups.offline = false;
    await tester.tap(find.text(t.t('retry')));
    await settle(tester);
    expect(find.text(t.t('retry')), findsNothing);
    await more();
    expect(find.text(t.t('group_leave')), findsOneWidget);
    await tester.tapAt(const Offset(200, 20));
    await settle(tester);
    await close(tester);
  });

  testWidgets('群资料页开着时群密钥到了又没了：待确认成员跟着出现、消失', (tester) async {
    final hasKey = ValueNotifier(false);
    addTearDown(hasKey.dispose);
    void none() {}
    await show(
        tester,
        GroupInfoScreen(
          groupId: _gid,
          canReviewPending: hasKey,
          onInvite: none,
          onPending: none,
          onSecurity: none,
          onEdit: none,
          onAvatar: none,
          onClearHistory: none,
          onLeave: none,
          onDissolve: none,
          onKick: (_, __) {},
        ));
    final pending = find.text(t.t('group_pending_title'));
    expect(pending, findsNothing);
    hasKey.value = true;
    await tester.pump();
    expect(pending, findsOneWidget);
    hasKey.value = false;
    await tester.pump();
    expect(pending, findsNothing);
    await close(tester);
  });

  final accept = find.text('接听');

  /// 真的来电框，经通话服务的来电状态弹出来。
  Future<void> startRinging(WidgetTester tester) async {
    await tester.runAsync(
        () async => IncomingCallManager().initialize(navigatorKey));
    addTearDown(IncomingCallManager().dispose);
    CallService().debugEmit(
        CallStateEvent(state: CallState.incoming, remoteUserId: _carol));
    await settle(tester);
    expect(accept, findsOneWidget);
  }

  Future<void> stopRinging(WidgetTester tester) async {
    expect(accept, findsOneWidget, reason: '来电框还在，能接听');
    CallService().debugEmit(CallStateEvent(state: CallState.ended));
    await settle(tester);
    expect(accept, findsNothing);
  }

  Future<void> kickMe(WidgetTester tester) async {
    await push(tester, 'group_member_removed',
        {'group_id': _gid, 'removed_user_id': uid, 'reason': 'kicked'});
    await settle(tester);
  }

  testWidgets('手机响铃时被踢、群解散：群聊页和下级页关掉，来电框还在', (tester) async {
    for (final kicked in [true, false]) {
      await openInfoOver(tester, group);
      await tester.tap(find.text(t.t('group_invite')));
      await settle(tester);
      await startRinging(tester);
      kicked
          ? await kickMe(tester)
          : await push(tester, 'group_dissolved',
              {'group_id': _gid, 'group_name': 'G'});
      await settle(tester);
      expect(groupPages, findsNothing);
      expect(infoPages, findsNothing);
      expect(find.byType(InviteFriendsScreen, skipOffstage: false),
          findsNothing);
      await stopRinging(tester);
      expect(find.text('首页'), findsOneWidget);
      await close(tester);
    }
  });

  testWidgets('手机屏蔽、退群、解散请求途中响铃：成功后来电框还在', (tester) async {
    addTearDown(() => _NoFriends.blocking = null);
    for (final key in ['block_user', 'group_leave', 'group_dissolve']) {
      final block = key == 'block_user';
      groups.role =
          key == 'group_dissolve' ? GroupRole.owner : GroupRole.member;
      await openInfoOver(tester, block ? chat : group);
      await tester.tap(find.text(t.t('more')));
      await settle(tester);
      await tester.tap(find.text(t.t(key)));
      await settle(tester);
      final wait = Completer<void>();
      block ? _NoFriends.blocking = wait : groups.slow = wait;
      await tester.tap(find.descendant(
          of: find.byType(TgDialog),
          matching: find.widgetWithText(
              TgDialogButton, t.t(key))));
      await settle(tester);
      await startRinging(tester);
      wait.complete();
      await settle(tester);
      expect(chatPages, findsNothing, reason: key);
      expect(groupPages, findsNothing, reason: key);
      await stopRinging(tester);
      expect(find.text('首页'), findsOneWidget, reason: key);
      await close(tester);
    }
  });

  testWidgets('手机群里从通知打开另一个私聊后被踢：私聊留着，返回直接到首页', (tester) async {
    await openInfoOver(tester, group);
    unawaited(openChatRoute<void>(null,
        target: const DetailTarget.chat(_bob), builder: (_) => chat));
    await settle(tester);
    await kickMe(tester);
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(groupPages, findsNothing);
    expect(infoPages, findsNothing);
    await tester.tap(back);
    await settle(tester);
    expect(find.text('首页'), findsOneWidget);
    await waitForSnackBar(tester);
    await close(tester);
  });

  testWidgets('桌面对话框、菜单开着时被踢：跟着群聊页关掉；来电框留着', (tester) async {
    groups.members = [member(3, '丙', GroupRole.member)];
    Future<void> open(String key) async {
      await tester.tap(menuButton);
      await settle(tester);
      if (key == '菜单') return;
      if (key == 'group_leave') return tester.tap(find.text(t.t(key)));
      await tester.tap(find.text(t.t('group_info')));
      await settle(tester);
      if (key == 'kick_member') {
        await tester.ensureVisible(find.byTooltip(t.t(key)));
        await settle(tester);
        return tester.tap(find.byTooltip(t.t(key)));
      }
      await tester.tap(find.text(t.t(key)));
    }

    for (final (key, role) in [
      ('group_leave', GroupRole.member),
      ('group_edit_info', GroupRole.admin),
      ('kick_member', GroupRole.admin),
      ('more', GroupRole.admin),
      ('菜单', GroupRole.admin),
    ]) {
      groups.role = role;
      await showDesktop(tester);
      await openGroup(tester);
      await open(key);
      await settle(tester);
      final root = navigatorKey.currentState!;
      expect(root.canPop(), isTrue, reason: '$key 在根导航上');
      if (key == 'group_leave') await startRinging(tester);
      await kickMe(tester);
      expect(groupPages, findsNothing, reason: key);
      expect(infoPages, findsNothing, reason: key);
      if (key == 'group_leave') await stopRinging(tester);
      expect(root.canPop(), isFalse, reason: '$key 关掉了');
      expect(find.byType(DesktopShell), findsOneWidget);
      expect(find.byType(DesktopEmptyDetail), findsOneWidget);
      await waitForSnackBar(tester);
      await close(tester);
    }
  });

  testWidgets('手机新会话响铃时对方发来第一条消息：等响完再换页，来电框不受影响', (tester) async {
    silence(tester);
    await show(tester, const Scaffold(body: Text('首页')));
    await pushPage(tester,
        const ChatScreen(contactId: _bob, contactName: 'Bob'));
    await startRinging(tester);
    messages.conversations
        .add(_Conversations(messages).fetchConversations());
    await receivePrivate(tester, 1);
    await stopRinging(tester);
    expect(tester.widget<ChatScreen>(find.byType(ChatScreen)).conversationId,
        _conv);
    await close(tester);
  });

  testWidgets('移除成员后马上返回聊天页：仍提示成功', (tester) async {
    groups
      ..role = GroupRole.owner
      ..members = [member(3, '丙', GroupRole.member)];
    await openInfoOver(tester, group);
    await tester.ensureVisible(find.byTooltip(t.t('kick_member')));
    await tester.tap(find.byTooltip(t.t('kick_member')));
    await settle(tester);
    groups.slow = Completer();
    await tester.tap(find.widgetWithText(TgDialogButton, t.t('confirm')));
    await settle(tester);
    await tester.tap(find.byType(SettingsBackButton));
    await settle(tester);
    expect(infoPages, findsNothing);
    groups.slow!.complete();
    await settle(tester);
    expect(find.text(t.t('kick_member_failed')), findsNothing);
    expect(find.text(t.t('kick_member_success').replaceAll('{name}', '丙')),
        findsOneWidget);
    await waitForSnackBar(tester);
    await close(tester);
  });

  testWidgets('桌面资料页：Tab 到操作按钮上按回车能用', (tester) async {
    await showDesktop(tester);
    await openGroup(tester);
    await tester.tap(menuButton);
    await settle(tester);
    await tester.tap(find.text(t.t('group_info')));
    await settle(tester);
    final muted = container(tester).read(groupMuteProvider).contains(_gid);
    final label = find.text(t.t(muted ? 'group_unmute' : 'group_mute'));
    var reached = false;
    for (var i = 0; i < 12 && !reached; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final focused = primaryFocus?.context;
      reached = focused != null &&
          find
              .ancestor(of: label, matching: find.byWidget(focused.widget))
              .evaluate()
              .isNotEmpty &&
          tester.getSize(find.byWidget(focused.widget)).height < 100;
    }
    expect(reached, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(container(tester).read(groupMuteProvider).contains(_gid), !muted);
    await close(tester);
  });

  testWidgets('忙线的通话记录：主叫看到对方忙，被叫看到自己忙', (tester) async {
    const busy = '{"connected":false,"duration":0,"reason":"busy"}';
    await show(tester, chat);
    private.addAll([
      received(1, text: busy, type: AppConfig.messageTypeCall),
      received(2, text: busy, type: AppConfig.messageTypeCall, from: uid),
    ]);
    unawaited(container(tester)
        .read(syncCoordinatorProvider)
        .syncPrivate(_conv, _bob));
    await settle(tester);
    expect(find.text('语音通话 · 忙线未接'), findsOneWidget);
    expect(find.text('语音通话 · 对方忙线'), findsOneWidget);
    for (final language in AppLanguage.values) {
      final text = AppText(language);
      expect(text.t('call_record_busy_self'), isNot('call_record_busy_self'));
      expect(text.t('call_record_busy_self'), isNot(text.t('call_record_busy')));
    }
    await close(tester);
  });

  for (final isGroup in [false, true]) {
    final where = isGroup ? '群聊' : '私聊';

    /// 服务端其实收下了 [request]，同步回来。
    Future<void> syncBack(WidgetTester tester, _Request request) async {
      final key = 'x-c-${request.clientId}';
      final sync = container(tester).read(syncCoordinatorProvider);
      if (isGroup) {
        groups.messages.add({
          'id': 7,
          'group_id': _gid,
          'from_user_id': uid,
          'message_type': 1,
          'ciphertext': request.content,
          'message_key': key,
          'sent_at': 1700000000,
        });
        unawaited(sync.syncGroup(_gid));
      } else {
        private.add(Message(
          id: 7,
          messageKey: key,
          senderUserId: uid,
          senderDeviceId: 'd',
          encryptedContent: request.content,
          messageType: 1,
          isPreKeyMessage: false,
          sentAt: 1007,
          decryptedContent: '好的',
        ));
        unawaited(sync.syncPrivate(_conv, _bob));
      }
      await settle(tester);
    }

    testWidgets('$where：失败后同步回来，清掉原文和提示；再说一遍照常发出', (tester) async {
      await show(tester, isGroup ? group : chat);
      final requests = isGroup ? groups.requests : messages.requests;
      final failed = find.textContaining(t.t('send_failed'));
      await send(tester, '好的');
      await settle(tester);
      requests[0].done.completeError(Exception('网络连接超时'));
      await settle(tester);
      expect(typed(tester), '好的');
      expect(failed, findsOneWidget);
      await syncBack(tester, requests[0]);
      expect(typed(tester), '');
      expect(failed, findsNothing);
      await send(tester, '好的');
      await settle(tester);
      expect(requests[1].clientId, isNot(requests[0].clientId));
      requests[1].done.complete(8);
      await settle(tester);
      await close(tester);
    });

    testWidgets('$where：响应丢失之前已经同步回来，不算失败；改过的输入不清', (tester) async {
      await show(tester, isGroup ? group : chat);
      final requests = isGroup ? groups.requests : messages.requests;
      await send(tester, '好的');
      await settle(tester);
      await tester.enterText(input, '正在写');
      await syncBack(tester, requests[0]);
      requests[0].done.completeError(Exception('网络连接超时'));
      await settle(tester);
      expect(typed(tester), '正在写');
      expect(find.textContaining(t.t('send_failed')), findsNothing);
      await close(tester);
    });
  }

  testWidgets('原消息在别处删除后：再发当成新消息', (tester) async {
    await show(tester, chat);
    final sync = container(tester).read(syncCoordinatorProvider);
    await send(tester, '好的');
    await settle(tester);
    messages.requests[0].done.completeError(Exception('网络连接超时'));
    await settle(tester);
    api.eventLog.add(const SyncEvent(
        id: 3,
        type: 'message_deleted',
        payload: {'conversation_id': _conv, 'message_id': 7}));
    sync.requestEvents();
    await settle(tester);
    expect(typed(tester), '好的');
    await waitForSnackBar(tester);
    await send(tester, '好的');
    await settle(tester);
    expect(messages.requests[1].clientId,
        isNot(messages.requests[0].clientId));
    messages.requests[1].done.complete(8);
    await settle(tester);
    await close(tester);
  });

  testWidgets('群聊：原消息已撤回，再发时自动换新的 id 发出去', (tester) async {
    await show(tester, group);
    await send(tester, '好的');
    await settle(tester);
    groups.requests[0].done.completeError(Exception('网络连接超时'));
    await settle(tester);
    await waitForSnackBar(tester);
    await send(tester, '好的');
    await settle(tester);
    expect(groups.requests[1].clientId, groups.requests[0].clientId);
    groups.requests[1].done.completeError(MessageRecalledException('已撤回'));
    await settle(tester);
    expect(groups.requests, hasLength(3));
    expect(groups.requests[2].clientId, isNot(groups.requests[0].clientId));
    groups.requests[2].done.complete(9);
    await settle(tester);
    expect(typed(tester), '');
    expect(find.textContaining(t.t('send_failed')), findsNothing);
    await close(tester);
  });

  testWidgets('横幅里的原文：离开页面后点重试沿用 id；退出登录时清掉', (tester) async {
    await show(tester, chat);
    await send(tester, '好的');
    await settle(tester);
    await leave(tester);
    messages.requests[0].done.completeError(Exception('网络连接超时'));
    await settle(tester);
    await tester.tap(find.text(t.t('retry')));
    await settle(tester);
    expect(messages.requests, hasLength(2));
    expect(messages.requests[1].clientId, messages.requests[0].clientId);
    expect(find.textContaining('好的'), findsNothing);
    messages.requests[1].done.completeError(Exception('网络连接超时'));
    await settle(tester);
    expect(find.textContaining('好的'), findsOneWidget);
    signal.endSession(uid);
    await settle(tester);
    expect(find.textContaining('好的'), findsNothing);
    await close(tester);
  });

  for (final isGroup in [false, true]) {
    final where = isGroup ? '群聊' : '私聊';
    final page = isGroup ? group : chat;
    String saved() => ChatDrafts.textOf(uid,
        isGroup: isGroup, id: isGroup ? _gid : _bob);
    Future<void> reopen(WidgetTester tester) async {
      unawaited(navigatorKeyOf(tester).pushReplacement(
          MaterialPageRoute<void>(builder: (_) => page)));
      await settle(tester);
    }

    testWidgets('$where草稿：离开后保留，回来恢复；发送或清空后去掉', (tester) async {
      await show(tester, page);
      await tester.enterText(input, '写到一半');
      await leave(tester);
      expect(saved(), '写到一半');
      // 另一种会话的同号 id 不受影响
      expect(
          ChatDrafts.textOf(uid,
              isGroup: !isGroup, id: isGroup ? _gid : _bob),
          '');
      await reopen(tester);
      expect(typed(tester), '写到一半');
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await settle(tester);
      final requests = isGroup ? groups.requests : messages.requests;
      expect(requests, hasLength(1));
      // 发送中切走再回来：不能又出现在输入框里
      await leave(tester);
      expect(saved(), '');
      await reopen(tester);
      expect(typed(tester), '');
      requests[0].done.complete(8);
      await settle(tester);
      await tester.enterText(input, '不要了');
      await tester.enterText(input, '');
      await leave(tester);
      expect(saved(), '');
      expect(requests, hasLength(1));
      await close(tester);
    });

    testWidgets('$where草稿：放回的原文离开再回来，重发沿用 id；期间同步回来就清掉', (tester) async {
      await show(tester, page);
      final requests = isGroup ? groups.requests : messages.requests;
      await send(tester, '好的');
      await settle(tester);
      requests[0].done.completeError(Exception('网络连接超时'));
      await settle(tester);
      await leave(tester);
      expect(saved(), '好的');
      await reopen(tester);
      expect(typed(tester), '好的');
      await waitForSnackBar(tester);
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await settle(tester);
      expect(requests, hasLength(2));
      expect(requests[1].clientId, requests[0].clientId);
      requests[1].done.completeError(Exception('网络连接超时'));
      await settle(tester);
      await leave(tester);
      expect(saved(), '好的');
      UnsentMessages.onReceived(uid,
          messageKey: 'x-c-${requests[1].clientId}');
      expect(saved(), '');
      await reopen(tester);
      expect(typed(tester), '');
      await close(tester);
    });

    testWidgets('$where草稿：退出登录时清空，还没关的页面不会再写回，下一个账号看不到', (tester) async {
      await show(tester, page);
      final old = uid;
      String savedOf(int user) => ChatDrafts.textOf(user,
          isGroup: isGroup, id: isGroup ? _gid : _bob);
      await tester.enterText(input, '机密');
      signal.endSession(old);
      await tester.pump();
      expect(typed(tester), '');
      await tester.enterText(input, '机密二');
      expect(savedOf(old), '');
      await tester.runAsync(() => signal.initialize(
          userId: old + 1000, deviceId: AppConfig.defaultDeviceId));
      expect(savedOf(old + 1000), '');
      await leave(tester);
      expect(savedOf(old), '');
      expect(savedOf(old + 1000), '');
      // 没有经过退出、直接换了账号
      ChatDrafts.of(old + 1000, isGroup: isGroup, id: 1).edit('机密三');
      await tester.runAsync(() => signal.initialize(
          userId: old, deviceId: AppConfig.defaultDeviceId));
      expect(ChatDrafts.textOf(old + 1000, isGroup: isGroup, id: 1), '');
      await close(tester);
    });
  }

  testWidgets('桌面草稿：切换会话各自保留，列表显示「草稿」；Esc 关会话也留着；开着的不显示', (tester) async {
    await showDesktop(tester);
    final label = '${t.t('draft_label')}: ';
    Finder row(String s) => find.descendant(
        of: find.byKey(DesktopNav.masterKey),
        matching: find.text(s, findRichText: true));
    final box = find.descendant(
        of: find.byKey(DesktopNav.detailKey), matching: input);
    String inBox() => tester.widget<TextField>(box).controller!.text;
    await tester.tap(inList('U$_carol'));
    await settle(tester);
    await tester.enterText(box, '给甲\n第二行');
    await settle(tester);
    expect(row('$label给甲 第二行'), findsNothing);
    await tester.tap(inList('U$_bob'));
    await settle(tester);
    expect(inBox(), '');
    expect(row('$label给甲 第二行'), findsOneWidget);
    final rich = tester.widget<RichText>(row('$label给甲 第二行'));
    Color? red;
    rich.text.visitChildren((s) {
      if (s is TextSpan && s.text == label) red = s.style?.color;
      return true;
    });
    expect(red, AppSkin.classicBlueTheme().colorScheme.error);

    await tester.enterText(box, '给乙');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(ChatScreen), findsNothing);
    expect(row('$label给乙'), findsOneWidget);
    await tester.tap(inList('U$_carol'));
    await settle(tester);
    expect(inBox(), '给甲\n第二行');
    expect(row('$label给甲 第二行'), findsNothing);
    await tester.enterText(box, '');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(row('旧消息'), findsOneWidget);

    // 群列表
    await tester.tap(inList('G'));
    await settle(tester);
    await tester.enterText(box, '给群');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(row('$label给群'), findsOneWidget);
    await close(tester);
  });

  testWidgets('手机草稿：返回后马上再点进去，文字还在；列表显示草稿', (tester) async {
    await show(tester, const HomeScreen());
    await tester.tap(find.text('U$_bob'));
    await settle(tester);
    await tester.enterText(input.last, '没写完');
    navigatorKey.currentState!.pop();
    await tester.pump(const Duration(milliseconds: 20)); // 退场动画还没放完
    unawaited(navigatorKey.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => chat)));
    await settle(tester);
    expect(tester.widget<TextField>(input.last).controller!.text, '没写完');
    navigatorKey.currentState!.pop();
    await settle(tester);
    expect(find.text('${t.t('draft_label')}: 没写完', findRichText: true),
        findsOneWidget);
    await close(tester);
  });

  testWidgets('贴纸：30 秒内重点同一个沿用 id，过后或换一个都是新消息', (tester) async {
    final controller = TextEditingController();
    final draft = ComposerDraft(controller, ChatDraft());
    OutgoingMessage tap(String s) => draft.takeSticker(s, userId: 1, type: 7);
    final a = tap('a')..closeNotice = null;
    draft.stickerFailed(a);
    expect(tap('b'), isNot(same(a)));
    await tester.pump(const Duration(seconds: 29));
    expect(tap('a'), same(a));
    expect(tap('a'), isNot(same(a)));
    draft.stickerFailed(a);
    await tester.pump(const Duration(seconds: 30));
    expect(tap('a'), isNot(same(a)));
    UnsentMessages.track(a);
    draft.stickerFailed(a);
    UnsentMessages.onReceived(1, messageKey: 'x-c-${a.clientId}');
    expect(tap('a'), isNot(same(a)));
    draft.dispose();
    controller.dispose();
  });

  testWidgets('会话不在列表里：离开时照样上报；2 秒内第二次回到前台也报', (tester) async {
    _Conversations.hidden = true;
    addTearDown(() => _Conversations.hidden = false);
    await show(tester, chat);
    void lifecycle(List<AppLifecycleState> states) =>
        states.forEach(tester.binding.handleAppLifecycleStateChanged);
    const away = [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused
    ];
    const back = [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed
    ];
    Future<void> receive(int id) async {
      private.add(received(id));
      unawaited(container(tester)
          .read(syncCoordinatorProvider)
          .syncPrivate(_conv, _bob));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
    }

    lifecycle([...away, ...back]);
    await settle(tester);
    await tester.pump(const Duration(seconds: 2));
    lifecycle(away);
    await receive(1);
    messages.reads = 0;
    lifecycle(back);
    await tester.pump(const Duration(seconds: 2));
    expect(messages.reads, 1);
    await receive(2);
    expect(messages.reads, 1);
    await leave(tester);
    expect(messages.reads, 2);
    await close(tester);
  });
}
