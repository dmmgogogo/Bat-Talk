import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'conversations_tab.dart';
import '../friends/friends_screen.dart';
import '../groups/groups_screen.dart';
import '../profile/profile_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../../config/app_config.dart';
import '../../../providers/message_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../services/websocket_service.dart';
import '../../../services/signal_protocol_service.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> {
  int _currentIndex = 0;
  StreamSubscription<WsMessage>? _wsSubscription;
  final _signalService = SignalProtocolService();
  final _logger = Logger();

  /// 总未读消息数
  int _totalUnread = 0;

  final List<Widget> _pages = const [
    ConversationsTab(),
    FriendsScreen(),
    GroupsScreen(),
    ProfileScreen(),
  ];

  @override
  void initState() {
    super.initState();
    _listenWebSocket();
  }

  @override
  void dispose() {
    _wsSubscription?.cancel();
    super.dispose();
  }

  /// 好友请求未读数
  int _friendRequestUnread = 0;

  /// 全局监听 WebSocket 消息，更新会话列表未读数
  void _listenWebSocket() {
    final wsService = WebSocketService();
    _wsSubscription = wsService.messageStream.listen((wsMsg) async {
      // === 好友请求通知 ===
      if (wsMsg.type == WsMessageType.friendRequest) {
        final fromUsername = wsMsg.metadata?['from_username'] ?? '某人';
        _logger.i('收到好友请求: 来自 $fromUsername');

        // 刷新待处理好友请求列表
        if (mounted) {
          ref.invalidate(pendingRequestsProvider);
          setState(() {
            _friendRequestUnread++;
          });
        }
        return;
      }

      // === 好友请求已被接受通知 ===
      if (wsMsg.type == WsMessageType.friendAccepted) {
        final fromUsername = wsMsg.metadata?['from_username'] ?? '某人';
        _logger.i('好友请求已被接受: $fromUsername');

        // 刷新好友列表和请求列表
        if (mounted) {
          ref.invalidate(friendListProvider);
          ref.invalidate(pendingRequestsProvider);
        }
        return;
      }

      // === 好友请求已被拒绝通知 ===
      if (wsMsg.type == WsMessageType.friendRejected) {
        final fromUsername = wsMsg.metadata?['from_username'] ?? '某人';
        _logger.i('好友请求已被拒绝: $fromUsername');

        // 刷新请求列表，让 A 看到拒绝状态
        if (mounted) {
          ref.invalidate(pendingRequestsProvider);
          setState(() {
            _friendRequestUnread++;
          });
        }
        return;
      }

      // === 普通聊天消息 ===
      if (wsMsg.type == WsMessageType.message &&
          wsMsg.fromUserId != null &&
          wsMsg.ciphertext != null) {
        // 如果用户正在查看该联系人的聊天，不增加未读数
        if (wsService.activeContactId == wsMsg.fromUserId) {
          return;
        }

        final language = ref.read(appLanguageProvider);
        final text = AppText(language);

        // 根据消息类型生成预览
        final msgType = wsMsg.chatMessageType ?? AppConfig.messageTypeText;
        String preview;
        if (msgType == AppConfig.messageTypeImage) {
          preview = text.t('preview_image');
        } else if (msgType == AppConfig.messageTypeFile) {
          preview = text.t('preview_file');
        } else if (msgType == AppConfig.messageTypeVideo) {
          preview = text.t('preview_video');
        } else if (msgType == AppConfig.messageTypeAudio) {
          preview = text.t('preview_audio');
        } else {
          // 文本消息，尝试解密获取预览
          preview = text.t('preview_new_message');
          try {
            final decrypted = await _signalService.decryptMessage(
              encryptedContent: wsMsg.ciphertext!,
              contactUserId: wsMsg.fromUserId!,
            );
            preview = decrypted.length > 30
                ? '${decrypted.substring(0, 30)}...'
                : decrypted;
          } catch (e) {
            _logger.w('解密消息预览失败: $e');
            preview = text.t('preview_encrypted_message');
          }
        }

        // 更新会话列表未读数和最后消息
        ref.read(conversationsProvider.notifier).onNewMessage(
              fromUserId: wsMsg.fromUserId!,
              lastMessage: preview,
              timestamp: wsMsg.timestamp,
            );

        // 更新总未读数
        _updateTotalUnread();
      }
    });
  }

  /// 统计总未读数
  void _updateTotalUnread() {
    final conversationsAsync = ref.read(conversationsProvider);
    conversationsAsync.whenData((conversations) {
      int total = 0;
      for (final c in conversations) {
        total += c.unreadCount;
      }
      if (total != _totalUnread) {
        setState(() {
          _totalUnread = total;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // 监听会话列表变化，更新底栏未读徽章
    ref.listen(conversationsProvider, (prev, next) {
      next.whenData((conversations) {
        int total = 0;
        for (final c in conversations) {
          total += c.unreadCount;
        }
        if (total != _totalUnread) {
          setState(() {
            _totalUnread = total;
          });
        }
      });
    });

    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);

    return Scaffold(
      body: IndexedStack(
        index: _currentIndex,
        children: _pages,
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (index) {
          setState(() {
            _currentIndex = index;
            // 切换到好友标签时清除好友请求未读数
            if (index == 1) {
              _friendRequestUnread = 0;
            }
          });
        },
        destinations: [
          NavigationDestination(
            icon: Badge(
              isLabelVisible: _totalUnread > 0,
              label: Text(
                _totalUnread > 99 ? '99+' : _totalUnread.toString(),
              ),
              child: const Icon(Icons.chat_bubble_outline),
            ),
            selectedIcon: Badge(
              isLabelVisible: _totalUnread > 0,
              label: Text(
                _totalUnread > 99 ? '99+' : _totalUnread.toString(),
              ),
              child: const Icon(Icons.chat_bubble),
            ),
            label: text.t('messages'),
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: _friendRequestUnread > 0,
              label: Text(
                _friendRequestUnread > 9 ? '9+' : _friendRequestUnread.toString(),
              ),
              child: const Icon(Icons.people_outline),
            ),
            selectedIcon: Badge(
              isLabelVisible: _friendRequestUnread > 0,
              label: Text(
                _friendRequestUnread > 9 ? '9+' : _friendRequestUnread.toString(),
              ),
              child: const Icon(Icons.people),
            ),
            label: text.t('tab_friends'),
          ),
          NavigationDestination(
            icon: const Icon(Icons.groups_outlined),
            selectedIcon: const Icon(Icons.groups),
            label: text.t('tab_groups'),
          ),
          NavigationDestination(
            icon: const Icon(Icons.person_outline),
            selectedIcon: const Icon(Icons.person),
            label: text.t('tab_me'),
          ),
        ],
      ),
    );
  }
}
