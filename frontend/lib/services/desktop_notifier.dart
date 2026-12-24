// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/app_config.dart';
import '../models/conversation_model.dart';
import '../models/friend_model.dart';
import '../models/group_model.dart';
import '../platform/desktop_caps.dart';
import '../providers/friend_provider.dart';
import '../providers/group_provider.dart';
import '../providers/message_provider.dart';
import '../ui/desktop/desktop_nav.dart';
import '../ui/desktop/window_hit.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../utils/debug_log_buffer.dart';
import 'chat_visibility.dart';
import 'desktop_bridge.dart';
import 'desktop_prefs.dart';
import 'signal_protocol_service.dart';
import 'websocket_service.dart';

/// 桌面的新消息通知（方案 2.2）：自己订阅 WebSocketService().messageStream，
/// 符合条件时调 DesktopBridge.showNotification，正文固定为 desktop_notify_body。
///
/// 应用启动时由 main.dart 启动一次，与是否登录无关：未登录时没有消息进来。
class DesktopNotifier {
  DesktopNotifier._();

  static final DesktopNotifier instance = DesktopNotifier._();

  StreamSubscription<WsMessage>? _subscription;

  /// 窗口是否在前台。窗口隐藏、最小化或切到别的应用时都不是 resumed。
  @visibleForTesting
  bool Function() inForeground = _isResumed;

  static bool _isResumed() =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// 开始监听。可以重复调用，只订阅一次；非桌面时什么都不做。
  /// [container] 用来读群静音、好友备注和群名。
  void start({required ProviderContainer container}) {
    if (!DesktopCaps.isDesktop || _subscription != null) return;
    answerWindowHits(); // 同样是启动时一次、与登录无关
    _subscription = WebSocketService()
        .messageStream
        .listen((message) => handleMessage(container, message));
  }

  /// 登出（主动和被动）时调用：角标置 0、清掉已投递的通知。监听不停。
  Future<void> reset() async {
    await DesktopBridge.setBadge(0);
    await DesktopBridge.clearNotifications();
  }

  @visibleForTesting
  Future<void> stop() async {
    await _subscription?.cancel();
    _subscription = null;
    inForeground = _isResumed;
  }

  @visibleForTesting
  Future<void> handleMessage(
      ProviderContainer container, WsMessage message) async {
    try {
      await _notify(container, message);
    } catch (e) {
      DebugLogBuffer.instance.add('[DesktopNotifier] 通知失败: $e');
    }
  }

  Future<void> _notify(ProviderContainer container, WsMessage message) async {
    // 只管新消息，来电由 DesktopCallNotifier 发，不受影响
    if (!DesktopPref.notifications.isOn) return;
    final isGroup = message.type == WsMessageType.groupMessage;
    if (!isGroup && message.type != WsMessageType.message) return;

    final from = message.fromUserId;
    final myId = SignalProtocolService().currentUserId;
    // myId 为空是已经登出，晚到的消息不再弹
    if (from == null || myId == null || from == myId) return;
    // 入群、退群等系统提示不是谁发来的消息
    if (message.chatMessageType == AppConfig.messageTypeSystem) return;

    final id = isGroup ? _asInt(message.metadata?['group_id']) : from;
    if (id == null || id <= 0) return;
    if (isGroup && container.read(groupMuteProvider).contains(id)) return;
    if (inForeground() &&
        !ChatVisibility.currentCovered &&
        _isOpen(id, isGroup)) {
      return;
    }

    final sender = _senderName(container, from, message.metadata);
    final String title;
    if (isGroup) {
      title = _groupName(container, id) ?? sender ?? AppConfig.appName;
    } else {
      title = sender ?? AppConfig.appName;
    }
    await DesktopBridge.showNotification(
      id: isGroup ? 'group:$id' : 'chat:$id',
      title: title,
      body: AppText(container.read(appLanguageProvider))
          .t('desktop_notify_body'),
      payload: {
        'type': isGroup ? 'group_message' : 'message',
        'from_user_id': from,
        if (sender != null) 'from_display_name': sender,
        if (isGroup)
          'group_id': id
        else
          'conversation_id': conversationIdOf(container, from),
      },
    );
  }

  /// 正在看这个会话。双栏看右栏；没有外壳时 current 恒为空，看聊天页自己登记的。
  static bool _isOpen(int id, bool isGroup) {
    final current = DesktopNav.current.value;
    if (current != null) {
      return current ==
          (isGroup ? DetailTarget.group(id) : DetailTarget.chat(id));
    }
    final ws = WebSocketService();
    return (isGroup ? ws.activeGroupId : ws.activeContactId) == id;
  }

  // 下面几个列表没人用时会销毁，用 exists 避免为了一个名字重新请求一次

  /// 和 [contactId] 的会话 id。会话列表没加载好或里面还没有时为 null。
  static int? conversationIdOf(ProviderContainer container, int contactId) =>
      _conversation(container, contactId)?.id;

  static Conversation? _conversation(ProviderContainer container, int contactId) {
    if (!container.exists(conversationsProvider)) return null;
    for (final c
        in container.read(conversationsProvider).valueOrNull ??
            const <Conversation>[]) {
      if (c.contactUserId == contactId) return c;
    }
    return null;
  }

  static String? _senderName(ProviderContainer container, int userId,
      Map<String, dynamic>? metadata) {
    String? friend;
    if (container.exists(friendListProvider)) {
      for (final f in container.read(friendListProvider).valueOrNull ??
          const <Friend>[]) {
        if (f.userId == userId) friend = f.displayName;
      }
    }
    return _firstText([
      friend,
      _conversation(container, userId)?.contactDisplayName,
      metadata?['from_display_name'],
      metadata?['from_username'],
    ]);
  }

  static String? _groupName(ProviderContainer container, int groupId) {
    if (!container.exists(groupListProvider)) return null;
    for (final g
        in container.read(groupListProvider).valueOrNull ?? const <Group>[]) {
      if (g.id == groupId) return _firstText([g.groupName]);
    }
    return null;
  }

  static String? _firstText(List<Object?> candidates) {
    for (final c in candidates) {
      final text = c?.toString().trim() ?? '';
      if (text.isNotEmpty) return text;
    }
    return null;
  }

  static int? _asInt(Object? value) =>
      value is int ? value : int.tryParse('$value');
}
