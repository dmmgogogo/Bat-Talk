// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// 桌面原生桥的 Dart 侧和通知规则（方案 2.1、2.2），原生端用假通道代替。
import 'dart:io';

import 'package:bat_talk/config/app_config.dart';
import 'package:bat_talk/models/conversation_model.dart';
import 'package:bat_talk/models/group_model.dart';
import 'package:bat_talk/platform/desktop_caps.dart';
import 'package:bat_talk/providers/group_provider.dart';
import 'package:bat_talk/providers/message_provider.dart';
import 'package:bat_talk/services/chat_visibility.dart';
import 'package:bat_talk/services/desktop_bridge.dart';
import 'package:bat_talk/services/desktop_notifier.dart';
import 'package:bat_talk/services/desktop_prefs.dart';
import 'package:bat_talk/services/group_service.dart';
import 'package:bat_talk/services/message_service.dart';
import 'package:bat_talk/services/signal_protocol_service.dart';
import 'package:bat_talk/services/websocket_service.dart';
import 'package:bat_talk/ui/desktop/desktop_nav.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';

const _channel = MethodChannel('secure_chat/push');
const _me = 1, _alice = 11, _group = 7;

class _Conversations extends ConversationsNotifier {
  _Conversations() : super(MessageService());

  @override
  Future<List<Conversation>> fetchConversations() async => [
        Conversation(
          id: 501,
          contactUserId: _alice,
          contactUsername: 'alice',
          contactDisplayName: '爱丽丝',
          lastMessage: '',
          lastMessageType: 1,
          lastActiveAt: 0,
          unreadCount: 0,
        ),
      ];
}

class _GroupService extends GroupService {
  @override
  Future<List<Group>> getUserGroups() async => [
        Group(
          id: _group,
          groupName: '周末爬山',
          ownerId: _alice,
          memberCount: 3,
          maxMembers: 100,
          isPrivate: false,
          createdAt: DateTime(2026),
        ),
      ];
}

WsMessage _message(
        {String type = WsMessageType.message,
        int from = _alice,
        int chatType = AppConfig.messageTypeText,
        Map<String, dynamic>? metadata}) =>
    WsMessage(
      type: type,
      fromUserId: from,
      ciphertext: 'CIPHERTEXT',
      messageKey: 'KEY',
      chatMessageType: chatType,
      timestamp: 1,
      metadata: metadata,
    );

WsMessage _groupMessage({Object groupId = _group, int chatType = 1}) =>
    _message(
        type: WsMessageType.groupMessage,
        chatType: chatType,
        metadata: {'group_id': groupId, 'from_display_name': '爱丽丝'});

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  Object? Function(MethodCall)? native;

  setUp(() {
    DesktopLayout.debugOverride = true;
    calls.clear();
    native = null;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return native?.call(call);
    });
  });
  tearDown(() {
    DesktopLayout.debugOverride = null;
    messenger.setMockMethodCallHandler(_channel, null);
  });

  Future<void> callAll() async {
    await DesktopBridge.showNotification(
        id: 'i', title: 't', body: 'b', payload: const {});
    await DesktopBridge.clearNotifications();
    await DesktopBridge.setBadge(1);
    await DesktopBridge.revealInFinder('/tmp/a');
    await DesktopBridge.cancelNotification('i');
    await DesktopBridge.requestAttention();
    await DesktopBridge.cancelAttention();
    await DesktopBridge.setCallActive(true);
    await DesktopBridge.confirmQuit();
    expect((await DesktopBridge.readClipboard()).isEmpty, isTrue);
    expect(await DesktopBridge.startUpdate(force: false), isFalse);
    await DesktopBridge.discardUpdate();
    await DesktopBridge.installUpdate();
    await DesktopBridge.cancelUpdate();
  }

  group('DesktopBridge', () {
    test('方法名和参数', () async {
      await DesktopBridge.showNotification(
          id: 'chat:1',
          title: 't',
          body: 'b',
          payload: const {'from_user_id': 1, 'conversation_id': null});
      await DesktopBridge.setBadge(3);
      await DesktopBridge.revealInFinder('/tmp/a');
      await DesktopBridge.clearNotifications();
      expect(calls.map((c) => c.method), [
        'showNotification',
        'setBadge',
        'revealInFinder',
        'clearNotifications'
      ]);
      expect(calls[0].arguments, {
        'id': 'chat:1',
        'title': 't',
        'body': 'b',
        'payload': {'from_user_id': 1}, // null 不能传给原生
      });
      expect(calls[1].arguments, 3);
      expect(calls[2].arguments, '/tmp/a');
    });

    test('通话相关的方法名和参数', () async {
      await DesktopBridge.cancelNotification('call-9');
      await DesktopBridge.requestAttention();
      await DesktopBridge.cancelAttention();
      await DesktopBridge.setCallActive(true);
      await DesktopBridge.setCallActive(false);
      await DesktopBridge.confirmQuit();
      expect(calls.map((c) => (c.method, c.arguments)), [
        ('cancelNotification', 'call-9'),
        ('requestAttention', null),
        ('cancelAttention', null),
        ('setCallActive', true),
        ('setCallActive', false),
        ('confirmQuit', null),
      ]);
    });

    test('原生的退出请求从 menuCommands 出来', () async {
      final next = DesktopBridge.menuCommands.first;
      DesktopBridge.dispatchMenuCommand('quit_requested');
      expect(await next, DesktopBridge.quitRequested);
    });

    test('手机上不碰通道', () async {
      DesktopLayout.debugOverride = false;
      await callAll();
      expect(calls, isEmpty);
    });

    test('原生报错时全部不抛异常', () async {
      native = (_) => throw PlatformException(code: 'X');
      await callAll();
      expect(calls, hasLength(14));
    });

    test('没有原生端时全部不抛异常', () async {
      messenger.setMockMethodCallHandler(_channel, null);
      await callAll();
    });

    test('读剪贴板：文件、图片、类型不对', () async {
      native = (_) => {
            'files': ['/a.pdf', 3, null]
          };
      expect((await DesktopBridge.readClipboard()).files, ['/a.pdf']);
      native = (_) => {
            'imagePng': Uint8List.fromList([1, 2])
          };
      final image = await DesktopBridge.readClipboard();
      expect(image.imagePng, [1, 2]);
      expect(image.files, isEmpty);
      native = (_) => {'files': 'x', 'imagePng': 'y'};
      expect((await DesktopBridge.readClipboard()).isEmpty, isTrue);
      native = (_) => 'x';
      expect((await DesktopBridge.readClipboard()).isEmpty, isTrue);
    });

    test('升级：原生回 true 才算开始了；进度认不出来的不理会', () async {
      native = (_) => true;
      expect(await DesktopBridge.startUpdate(force: true), isTrue);
      expect(calls.single.arguments, isTrue);
      await DesktopBridge.discardUpdate();
      await DesktopBridge.installUpdate();
      await DesktopBridge.cancelUpdate();
      expect(calls.map((c) => c.method),
          ['startUpdate', 'discardUpdate', 'installUpdate', 'cancelUpdate']);
      DesktopBridge.dispatchUpdatePhase({'phase': 'downloading', 'percent': 7});
      for (final bad in [null, 'x', {'phase': 'nope'}, {}]) {
        DesktopBridge.dispatchUpdatePhase(bad);
      }
      expect(DesktopBridge.updatePhase.value,
          (DesktopUpdatePhase.downloading, 7));
      DesktopBridge.dispatchUpdatePhase({'phase': 'idle'});
      expect(DesktopBridge.updatePhase.value, (DesktopUpdatePhase.idle, 0));
    });
  });

  group('DesktopNotifier', () {
    final notifier = DesktopNotifier.instance;
    final ws = WebSocketService();
    late Directory dir;
    late ProviderContainer container;

    List<Map> shown() => [
          for (final c in calls)
            if (c.method == 'showNotification') c.arguments as Map
        ];

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('desktop_notifier');
      Hive.init(dir.path);
      final user = await Hive.openBox(AppConfig.userBox);
      await user.put('user_id', _me);
      await Hive.openBox(AppConfig.settingsBox);
      await Hive.openBox(AppConfig.keysBox);
      await Hive.openBox(AppConfig.sessionsBox);
      await SignalProtocolService()
          .initialize(userId: _me, deviceId: AppConfig.defaultDeviceId);
      container = ProviderContainer(overrides: [
        conversationsProvider.overrideWith((ref) => _Conversations()),
        groupServiceProvider.overrideWithValue(_GroupService()),
        groupMuteProvider.overrideWith(
            (ref) => LocalGroupSetNotifier('group_mute_test', userId: _me)),
      ]);
      notifier.inForeground = () => true;
    });
    tearDown(() async {
      await notifier.stop();
      // 静音设置是后台读盘的，等它读完再关
      container.read(groupMuteProvider);
      await Hive.openBox('chat_local_state');
      await pumpEventQueue();
      DesktopNav.current.value = null;
      ws.activeContactId = null;
      ws.activeGroupId = null;
      container.dispose();
      await Hive.close();
      await dir.delete(recursive: true);
    });

    /// 首页打开着，三个列表都已加载
    Future<void> openLists() async {
      container.listen(conversationsProvider, (_, __) {});
      container.listen(groupListProvider, (_, __) {});
      container.listen(groupMuteProvider, (_, __) {});
      await pumpEventQueue();
    }

    test('私聊：标题是发送人，正文固定，不带消息内容', () async {
      await openLists();
      await notifier.handleMessage(container, _message());
      expect(shown().single, {
        'id': 'chat:$_alice',
        'title': '爱丽丝',
        'body': 'Sent you a new message',
        'payload': {
          'type': 'message',
          'from_user_id': _alice,
          'from_display_name': '爱丽丝',
          'conversation_id': 501,
        },
      });
      expect('${shown()}', isNot(contains('CIPHERTEXT')));
    });

    test('群聊：标题是群名；群号是字符串也认', () async {
      await openLists();
      await notifier.handleMessage(container, _groupMessage(groupId: '$_group'));
      expect(shown().single['id'], 'group:$_group');
      expect(shown().single['title'], '周末爬山');
      expect(shown().single['payload'], {
        'type': 'group_message',
        'from_user_id': _alice,
        'from_display_name': '爱丽丝',
        'group_id': _group,
      });
    });

    test('列表没打开：不为了名字去请求，用消息自带的名字或应用名', () async {
      await notifier.handleMessage(container, _message());
      await notifier.handleMessage(container, _groupMessage());
      expect(shown().map((n) => n['title']), [AppConfig.appName, '爱丽丝']);
      expect(container.exists(conversationsProvider), isFalse);
      expect(container.exists(groupListProvider), isFalse);
    });

    test('自己发的、self_sync、系统提示、别的类型、缺字段：都不弹', () async {
      for (final m in [
        _message(from: _me),
        _message(type: WsMessageType.selfSync),
        _message(type: WsMessageType.typing),
        _message(type: WsMessageType.friendRequest),
        _groupMessage(chatType: AppConfig.messageTypeSystem),
        _message(type: WsMessageType.groupMessage),
        WsMessage(type: WsMessageType.message, timestamp: 1),
      ]) {
        await notifier.handleMessage(container, m);
      }
      expect(shown(), isEmpty);
    });

    test('关掉新消息通知：私聊、群聊都不弹，打开后照常', () async {
      final box = Hive.box(AppConfig.settingsBox);
      addTearDown(() async {
        if (box.isOpen) await box.delete(DesktopPref.notifications.key);
      });
      await box.put(DesktopPref.notifications.key, false);
      await notifier.handleMessage(container, _message());
      await notifier.handleMessage(container, _groupMessage());
      expect(shown(), isEmpty);
      await box.put(DesktopPref.notifications.key, true);
      await notifier.handleMessage(container, _message());
      await notifier.handleMessage(container, _groupMessage());
      expect(shown(), hasLength(2));
    });

    test('静音的群不弹，取消静音后弹', () async {
      await openLists();
      await container.read(groupMuteProvider.notifier).toggle(_group);
      await notifier.handleMessage(container, _groupMessage());
      expect(shown(), isEmpty);
      await container.read(groupMuteProvider.notifier).toggle(_group);
      await notifier.handleMessage(container, _groupMessage());
      expect(shown(), hasLength(1));
    });

    test('正在看且窗口在前台才不弹', () async {
      Future<int> count(WsMessage m) async {
        calls.clear();
        await notifier.handleMessage(container, m);
        return shown().length;
      }

      for (final (open, close) in [
        (
          () => DesktopNav.current.value = const DetailTarget.chat(_alice),
          () => DesktopNav.current.value = null
        ),
        (() => ws.activeContactId = _alice, () => ws.activeContactId = null),
      ]) {
        open();
        expect(await count(_message()), 0);
        expect(await count(_message(from: 12)), 1, reason: '别的会话');
        // 群号与联系人号相同也不能混
        expect(await count(_groupMessage(groupId: _alice)), 1);
        notifier.inForeground = () => false;
        expect(await count(_message()), 1, reason: '窗口不在前台');
        notifier.inForeground = () => true;
        close();
        expect(await count(_message()), 1, reason: '已离开会话');
      }
      DesktopNav.current.value = const DetailTarget.group(_group);
      expect(await count(_groupMessage()), 0);
      DesktopNav.current.value = null;
      ws.activeGroupId = _group;
      expect(await count(_groupMessage()), 0);
    });

    test('开着的会话被通话画面盖住时照常弹，收起后不弹', () async {
      DesktopNav.current.value = const DetailTarget.chat(_alice);
      ChatVisibility.setCallExpanded(true);
      addTearDown(() => ChatVisibility.setCallExpanded(false));
      await notifier.handleMessage(container, _message());
      expect(shown(), hasLength(1));
      DesktopNav.current.value = const DetailTarget.group(_group);
      await notifier.handleMessage(container, _groupMessage());
      expect(shown(), hasLength(2));
      ChatVisibility.setCallExpanded(false);
      await notifier.handleMessage(container, _groupMessage());
      expect(shown(), hasLength(2));
    });

    test('前台判断默认取应用生命周期', () async {
      await notifier.stop(); // 还原成默认判断
      ws.activeContactId = _alice;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await notifier.handleMessage(container, _message());
      expect(shown(), isEmpty);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await notifier.handleMessage(container, _message());
      expect(shown(), hasLength(1));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });

    test('原生报错时不抛异常', () async {
      native = (_) => throw PlatformException(code: 'NOTIFICATION_DENIED');
      await notifier.handleMessage(container, _message());
      expect(shown(), hasLength(1));
    });

    test('本机数据读不了时不抛异常', () async {
      await Hive.box(AppConfig.settingsBox).close(); // 语言设置在这里面
      await notifier.handleMessage(container, _message());
      expect(shown(), isEmpty);
    });

    test('reset 清角标和已投递的通知', () async {
      await notifier.reset();
      expect(calls.map((c) => (c.method, c.arguments)),
          [('setBadge', 0), ('clearNotifications', null)]);
    });
  });
}
