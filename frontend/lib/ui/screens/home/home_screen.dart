import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/debug_log_buffer.dart';
import 'conversations_tab.dart';
import '../friends/friends_screen.dart';
import '../groups/groups_screen.dart';
import '../profile/profile_screen.dart';
import '../auth/identity_mismatch_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../../config/app_config.dart';
import '../../../providers/message_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/user_provider.dart';
import '../../../services/websocket_service.dart';
import '../../../services/message_cache_service.dart';
import '../../../services/message_sound_service.dart';
import '../../../services/patch_update_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/group_service.dart';
import '../../../models/group_model.dart';
import '../../../models/friend_model.dart';
import '../../../utils/dialogs.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/sonar_bottom_nav.dart';
import '../../widgets/sonar/skin_avatar.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen>
    with WidgetsBindingObserver {
  int _currentIndex = 0;
  StreamSubscription<WsMessage>? _wsSubscription;
  StreamSubscription<void>? _reconnectSubscription;
  StreamSubscription<void>? _connectedSubscription;
  final _signalService = SignalProtocolService();
  final _patchUpdateService = PatchUpdateService();
  final _logger = createLogger();

  /// 补丁重启提示正在走流程，避免启动与前台恢复两条路径叠出两个弹窗。
  bool _patchPromptShowing = false;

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
    WidgetsBinding.instance.addObserver(this);
    _listenWebSocket();
    _listenReconnected();
    _listenConnected();
    _loadInitialFriendRequestCount();
    // 冷启动被好友类推送拉起时，跳转意图早于本页挂载写入，build 里的 listen 收不到，这里补读一次。
    // 过期意图（可能是被登录页/设密码页顶掉后没人消费的残留）直接忽略，交给 FriendsScreen 清理。
    final initialIntent = ref.read(friendsTabIntentProvider);
    if (initialIntent != null && !initialIntent.isExpired) {
      _currentIndex = 1;
      // 只有目标是「新的好友」才算红点已被推送消费，落在好友列表的 friend_accepted 不算
      if (initialIntent.tab == FriendsTab.requests) {
        _friendBadgeConsumedByPush = true;
      }
    }
    Future.microtask(() => ref.read(userProfileProvider.notifier).loadProfile());
    // 不阻塞启动：等首帧画完再查补丁状态，查不到/出错都静默跳过。
    WidgetsBinding.instance.addPostFrameCallback(
        (_) => _maybePromptPatchRestart());
  }

  /// 启动时从 API 拉取未读好友请求数量，防止离线期间丢失 WebSocket 通知
  Future<void> _loadInitialFriendRequestCount() async {
    try {
      final requests =
          await ref.read(friendServiceProvider).getPendingRequests();
      // 只统计收到的 pending 请求（不是自己发起的）
      final receivedPending = requests
          .where((r) => !r.isInitiator && r.status == FriendStatus.pending)
          .length;
      // 已被推送带到「新的好友」时不再挂红点，否则用户看完了红点还残留。
      // 注意这里判的是「本次是否被推送消费过」而不是「当前在不在好友 tab」：
      // 本请求是 initState 发出的异步请求，返回时用户可能只是手动点了底栏好友（子标签默认是
      // 好友列表，看不到待处理请求），此时红点必须照挂。
      if (mounted && receivedPending > 0 && !_friendBadgeConsumedByPush) {
        setState(() {
          _friendRequestUnread = receivedPending;
        });
      }
    } catch (e) {
      _logger.w('加载好友请求数量失败: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _wsSubscription?.cancel();
    _reconnectSubscription?.cancel();
    _connectedSubscription?.cancel();
    super.dispose();
  }

  /// 断线重连成功后刷新会话/群组列表，补拉断线期间漏掉的会话变更。
  /// 复用 _syncAfterResume 的刷新逻辑，但不重复调用 connect()（连接已由服务恢复）。
  void _listenReconnected() {
    _reconnectSubscription = WebSocketService().onReconnected.listen((_) {
      if (!mounted) return;
      ref.read(conversationsProvider.notifier).refresh();
      ref.read(groupListProvider.notifier).refresh();
      _logger.i('WebSocket 重连成功，已刷新会话/群组列表');
    });
  }

  /// 每次 WS 连上（含首次）都按服务端快照对齐好友在线状态：上下线只推变化，
  /// 连上之前、断线期间发生的变化收不到。快照要在连上之后再拉，才不会漏掉中间那一段。
  void _listenConnected() {
    _connectedSubscription = WebSocketService().onConnected.listen((_) {
      if (!mounted) return;
      _syncFriendPresence();
    });
  }

  /// 好友列表 provider 在时才对齐；不在就不管，下次建出来自带一份新快照。
  /// 不能直接 ref.read 硬建：autoDispose 的 provider 没人 watch 会马上销毁，白拉一次列表。
  void _syncFriendPresence() {
    if (!ref.exists(friendListProvider)) return;
    ref.read(friendListProvider.notifier).syncPresence();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _syncAfterResume();
      // 用户切走这段时间引擎可能刚把补丁下完，回来再查一次。
      _maybePromptPatchRestart();
    }
  }

  Future<void> _syncAfterResume() async {
    if (_resumeSyncRunning) return;

    final now = DateTime.now();
    final last = _lastResumeSyncAt;
    if (last != null && now.difference(last) < const Duration(seconds: 2)) {
      return;
    }

    _resumeSyncRunning = true;
    _lastResumeSyncAt = now;
    try {
      // 先按快照对齐一次再去连，不能等 connect()：本来就连着时它什么都不做、onConnected 不会触发，
      // 而连接可能已在后台被断成半开，要等 pong 超时（约 65 秒）才重连，这期间收不到上下线事件；
      // 本来没连时它要先续期 token 再握手，握手没有超时，网络刚恢复时可能挂很久。
      // 真的新建了连接的话 onConnected 会再对齐一次（快照要在自己注册到 hub 之后算才准），多一次请求可以接受。
      _syncFriendPresence();
      // 只读进首页时没启动过网络服务，保持离线，只看本机历史
      if (!_signalService.identityMismatch) await WebSocketService().connect();
      await ref.read(conversationsProvider.notifier).refresh();
      await ref.read(groupListProvider.notifier).refresh();
      _logger.i('前台恢复后已完成会话/群组同步');
    } catch (e) {
      _logger.w('前台恢复同步失败: $e');
    } finally {
      _resumeSyncRunning = false;
    }
  }

  /// 补丁已下载完、但要重启 App 才生效时，提示用户手动彻底重开。
  ///
  /// 只读状态，不调 checkForUpdate()/update()——下载由 shorebird.yaml 的
  /// auto_update（默认 true）在启动时自动完成，重复请求只会拖慢启动。
  /// Shorebird 无法热替换正在运行的代码，也没有自我重启的 API，只能靠提示。
  Future<void> _maybePromptPatchRestart() async {
    if (_patchPromptShowing) return;
    final patchNumber = await _patchUpdateService.patchNumberToPrompt();
    if (patchNumber == null || !mounted || _patchPromptShowing) return;

    _patchPromptShowing = true;
    // 先记账再弹：同一个补丁号只提示一次，否则每次切回前台都要被打断一下。
    await _patchUpdateService.markPrompted(patchNumber);
    if (!mounted) {
      _patchPromptShowing = false;
      return;
    }

    final text = AppText(ref.read(appLanguageProvider));
    // 用可关闭的 AlertDialog 而不是带按钮的 SnackBar：带 action 的 SnackBar
    // persist 默认为 true，到期不会自动消失（见 conversations_tab.dart 同处注释）。
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => AlertDialog(
        title: Text(text.t('patch_ready_title')),
        content: Text(text.t('patch_ready_body')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(text.t('patch_ready_ok')),
          ),
        ],
      ),
    );
    _patchPromptShowing = false;
  }

  /// 好友请求未读数
  int _friendRequestUnread = 0;

  /// 本次启动是否已被「新的好友」推送消费过红点。
  /// 只由推送跳转路径置位，手动点底栏不算，避免吞掉启动时补拉到的待处理请求。
  bool _friendBadgeConsumedByPush = false;

  /// 群组未读总数
  int _groupTotalUnread = 0;
  DateTime? _lastResumeSyncAt;
  bool _resumeSyncRunning = false;

  /// 全局监听 WebSocket 消息，更新会话列表未读数
  void _listenWebSocket() {
    final wsService = WebSocketService();
    _wsSubscription = wsService.messageStream.listen((wsMsg) async {
      // === 好友请求通知（被添加的人 B 收到，播音效；发起人 A 不播）===
      if (wsMsg.type == WsMessageType.friendRequest) {
        final fromUsername = wsMsg.metadata?['from_username'] ?? '某人';
        _logger.i('收到好友请求: 来自 $fromUsername');

        MessageSoundService().playReceiveSound();
        // 刷新待处理好友请求列表
        if (mounted) {
          ref.invalidate(pendingRequestsProvider);
          setState(() {
            _friendRequestUnread++;
          });
        }
        return;
      }

      // === 好友请求已被接受通知（发起请求的人 A 收到，播音效）===
      if (wsMsg.type == WsMessageType.friendAccepted) {
        final fromUsername = wsMsg.metadata?['from_username'] ?? '某人';
        _logger.i('好友请求已被接受: $fromUsername');

        MessageSoundService().playReceiveSound();
        // 刷新好友列表和请求列表
        if (mounted) {
          ref.invalidate(friendListProvider);
          ref.invalidate(pendingRequestsProvider);
        }
        return;
      }

      // === 好友请求已被拒绝通知（发起请求的人 A 收到，播音效；点拒绝的 B 不播）===
      if (wsMsg.type == WsMessageType.friendRejected) {
        final fromUsername = wsMsg.metadata?['from_username'] ?? '某人';
        _logger.i('好友请求已被拒绝: $fromUsername');

        MessageSoundService().playReceiveSound();
        // 刷新请求列表，让 A 看到拒绝状态
        if (mounted) {
          ref.invalidate(pendingRequestsProvider);
          setState(() {
            _friendRequestUnread++;
          });
        }
        return;
      }

      // === 好友上线 / 下线（后端只推给对方那一侧关系为 accepted 的在线好友）===
      // 时间戳是服务端毫秒，不要照群消息那段乘 1000。
      if (wsMsg.type == WsMessageType.online ||
          wsMsg.type == WsMessageType.offline) {
        final uid = wsMsg.fromUserId;
        // provider 不在时丢弃：下次建出来自带新快照；ref.read 硬建会让每条事件都拉一次列表
        if (uid != null && mounted && ref.exists(friendListProvider)) {
          ref.read(friendListProvider.notifier).applyPresence(
                uid,
                online: wsMsg.type == WsMessageType.online,
                timestampMs: wsMsg.timestamp,
              );
        }
        return;
      }

      // === 群组消息通知 ===
      if (wsMsg.type == WsMessageType.groupMessage) {
        final groupId = wsMsg.metadata?['group_id'];
        final messageId = wsMsg.metadata?['message_id'];
        final fromUsername = wsMsg.metadata?['from_username'] ?? '';

        if (groupId != null) {
          final gid =
              groupId is int ? groupId : int.tryParse(groupId.toString()) ?? 0;
          final mid = messageId is int
              ? messageId
              : int.tryParse(messageId.toString()) ?? 0;

          // 如果群组不在已加载列表中（新入群），自动刷新群组列表
          final groupListState = ref.read(groupListProvider);
          final knownGroups = groupListState.valueOrNull ?? [];
          final groupKnown = knownGroups.any((g) => g.id == gid);
          if (!groupKnown && mounted) {
            ref.read(groupListProvider.notifier).refresh();
            _logger.i('收到未知群组 $gid 的消息，已刷新群组列表');
          }

          final newMessage = GroupMessage(
            id: mid,
            groupId: gid,
            fromUserId: wsMsg.fromUserId ?? 0,
            fromUsername: fromUsername,
            messageType: wsMsg.chatMessageType ?? 1,
            ciphertext: wsMsg.ciphertext ?? '',
            messageKey: wsMsg.messageKey ?? '',
            isRecalled: false,
            sentAt: DateTime.fromMillisecondsSinceEpoch(wsMsg.timestamp * 1000),
          );

          // 群列表按最近活跃排序；系统通知（入群/退群等）不算活跃，与服务端口径一致
          if (newMessage.messageType != AppConfig.messageTypeSystem) {
            ref
                .read(groupActivityProvider.notifier)
                .touch(gid, newMessage.sentAt);
          }

          if (wsService.activeGroupId == gid) {
            try {
              ref
                  .read(groupMessagesProvider(gid).notifier)
                  .addMessage(newMessage);
            } catch (_) {}
          } else {
            // 本机静音的群不响提示音（未读照记，列表里灰色显示，不计入底栏角标）
            if (!ref.read(groupMuteProvider).contains(gid)) {
              MessageSoundService().playReceiveSound();
            }
            ref.read(groupUnreadProvider.notifier).increment(gid);
            _updateGroupUnread();
          }
        }
        return;
      }

      // === 群密钥分发通知 → 拉取并保存密钥 ===
      if (wsMsg.type == WsMessageType.groupKeyDistributed) {
        final gid = wsMsg.metadata?['group_id'];
        if (gid != null) {
          final groupId = gid is int ? gid : int.tryParse(gid.toString()) ?? 0;
          if (groupId > 0) _tryFetchGroupKey(groupId);
        }
        return;
      }

      // === 群组成员变动（自己被邀请入群 / 有新成员加入 / 成员退出）===
      if (wsMsg.type == WsMessageType.groupMemberJoined) {
        final isSelfAdded = wsMsg.metadata?['is_self_added'] == true;
        if (isSelfAdded && mounted) {
          MessageSoundService().playReceiveSound();
          await ref.read(groupListProvider.notifier).refresh();
          final groupName =
              wsMsg.metadata?['group_name']?.toString() ?? '';
          if (mounted && groupName.isNotEmpty) {
            final language = ref.read(appLanguageProvider);
            final text = AppText(language);
            showSnackBar(context,
                text.t('group_invited_notify').replaceAll(
                    '{group_name}', groupName));
          }
          _logger.i('收到入群通知，已刷新群组列表: $groupName');
        } else if (!isSelfAdded) {
          // 别人加入 → 如果本地有该群密钥，为新成员分发
          final gid = wsMsg.metadata?['group_id'];
          if (gid != null) {
            final groupId = gid is int ? gid : int.tryParse(gid.toString()) ?? 0;
            if (groupId > 0) {
              final newUserIds = wsMsg.metadata?['new_user_ids'];
              if (newUserIds is List) {
                for (final uid in newUserIds) {
                  final id = uid is int ? uid : int.tryParse(uid.toString()) ?? 0;
                  if (id > 0) _tryDistributeKeyToMember(groupId, id);
                }
              }
              final singleUid = wsMsg.metadata?['new_user_id'];
              if (singleUid != null) {
                final id = singleUid is int ? singleUid : int.tryParse(singleUid.toString()) ?? 0;
                if (id > 0) _tryDistributeKeyToMember(groupId, id);
              }
            }
          }
        }
        return;
      }

      if (wsMsg.type == WsMessageType.groupMemberRemoved) {
        if (mounted) {
          ref.read(groupListProvider.notifier).refresh();
          _logger.i('收到群组成员变动通知，已刷新群组列表');
        }
        return;
      }

      if (wsMsg.type == WsMessageType.groupDissolved) {
        if (mounted) {
          ref.read(groupListProvider.notifier).refresh();
          final groupName =
              wsMsg.metadata?['group_name']?.toString() ?? '';
          if (groupName.isNotEmpty) {
            final language = ref.read(appLanguageProvider);
            final text = AppText(language);
            showSnackBar(
              context,
              text.t('group_dissolved_notice').replaceAll('{name}', groupName),
            );
          }
          _logger.i('收到群组解散通知，已刷新群组列表');
        }
        return;
      }

      // === 消息被删除 → 刷新会话列表 ===
      if (wsMsg.type == WsMessageType.messageDeleted) {
        if (mounted) {
          ref.read(conversationsProvider.notifier).refresh();
        }
        // 该会话的聊天页开着时由 ChatScreen 自己移除并写回缓存；没开着就在这里删缓存，
        // 否则下次进聊天会先读到缓存里那条已被删掉的消息。
        final convId = wsMsg.metadata?['conversation_id'];
        final cid = convId is int ? convId : int.tryParse('$convId');
        if (cid != null && cid > 0 && wsService.activeConversationId != cid) {
          final msgId = wsMsg.metadata?['message_id'];
          MessageCacheService().removeChatMessage(
            cid,
            messageId: msgId is int ? msgId : int.tryParse('$msgId'),
            messageKey: wsMsg.metadata?['message_key']?.toString(),
          );
        }
        return;
      }

      // === 会话消息被批量清除 → 刷新会话列表 ===
      if (wsMsg.type == WsMessageType.conversationCleared) {
        if (mounted) {
          ref.read(conversationsProvider.notifier).refresh();
        }
        // 该会话的聊天页开着时由 ChatScreen 自己重拉并覆盖缓存；没开着就在这里清掉，
        // 否则下次进聊天会先读到缓存里那些已经被删掉的消息。
        // 注意要比会话 ID：fromUserId 是「谁删的」，多端同步时就是自己，
        // 拿它和 activeContactId（联系人）比永远不相等。
        final convId = wsMsg.metadata?['conversation_id'];
        final id = convId is int ? convId : int.tryParse('$convId');
        if (id != null && id > 0 && wsService.activeConversationId != id) {
          MessageCacheService().clearChatMessages(id);
        }
        return;
      }

      // === 普通聊天消息 ===
      if (wsMsg.type == WsMessageType.message &&
          wsMsg.fromUserId != null &&
          wsMsg.ciphertext != null) {
        // 用户正在查看该联系人的聊天：音效由 ChatScreen 播、不计未读，
        // 但仍要更新会话列表的最后一条预览和排序，否则退出后列表显示的是旧消息。
        final isActiveChat = wsService.activeContactId == wsMsg.fromUserId;
        if (!isActiveChat) {
          // 未在该会话界面时：收到即播音效
          MessageSoundService().playReceiveSound();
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
        } else if (msgType == AppConfig.messageTypeCall) {
          // 通话记录：内容是加密 JSON（duration/reason），不可作为文本预览
          preview = text.t('preview_call');
        } else if (msgType == AppConfig.messageTypeSticker) {
          preview = text.t('preview_sticker');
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
              countUnread: !isActiveChat,
            );

        // 更新总未读数
        _updateTotalUnread();
      }
    });
  }

  /// 为新成员分发群密钥（本地有密钥时才执行）
  Future<void> _tryDistributeKeyToMember(int groupId, int userId) async {
    try {
      final groupKey = await _signalService.getGroupKey(groupId);
      if (groupKey == null) return;
      final keyVersion = await _signalService.getGroupKeyVersion(groupId);
      final encryptedKey = await _signalService.encryptGroupKeyForMember(
        groupKey: groupKey,
        memberUserId: userId,
      );
      await GroupService().distributeGroupKey(
        groupId: groupId,
        keyVersion: keyVersion,
        keys: [
          {'user_id': userId, 'encrypted_key': encryptedKey},
        ],
      );
      _logger.i('已为新成员分发群密钥: group=$groupId, user=$userId');
    } catch (e) {
      _logger.w('分发群密钥失败: group=$groupId, user=$userId, err=$e');
    }
  }

  /// 从服务端拉取群密钥并保存到本地（本地已有时跳过）
  Future<void> _tryFetchGroupKey(int groupId) async {
    try {
      final existing = await _signalService.getGroupKey(groupId);
      if (existing != null) return;
      final keyData = await GroupService().fetchGroupKey(groupId);
      if (keyData != null) {
        final encryptedKey = keyData['encrypted_key'] as String;
        final distributorUserId = (keyData['distributor_user_id'] as num).toInt();
        final keyVersion = (keyData['key_version'] as num).toInt();
        final decrypted = await _signalService.decryptGroupKey(
          encryptedGroupKey: encryptedKey,
          distributorUserId: distributorUserId,
        );
        await _signalService.saveGroupKey(groupId, decrypted, keyVersion);
        _logger.i('已从服务端拉取并保存群密钥: group=$groupId, v=$keyVersion');
      }
    } catch (e) {
      _logger.w('拉取群密钥失败: group=$groupId, err=$e');
    }
  }

  /// 底栏群组角标：不计本机静音的群
  static int _unmutedGroupUnread(Map<int, int> unread, Set<int> muted) {
    var total = 0;
    unread.forEach((gid, n) {
      if (!muted.contains(gid)) total += n;
    });
    return total;
  }

  /// 统计群组总未读数
  void _updateGroupUnread() {
    final total = _unmutedGroupUnread(
        ref.read(groupUnreadProvider), ref.read(groupMuteProvider));
    if (total != _groupTotalUnread && mounted) {
      setState(() {
        _groupTotalUnread = total;
      });
    }
  }

  /// 切换底栏标签：底栏点击和推送跳转共用，保证清红点等副作用一致。
  /// [clearFriendBadge] 为 false 时只切标签不清红点，用于 friend_accepted 这类
  /// 落在「好友列表」子标签的推送——用户压根没看到「新的好友」，待处理请求的红点不能清。
  void _selectTab(int index, {bool clearFriendBadge = true}) {
    setState(() {
      _currentIndex = index;
      // 切换到好友标签时清除好友请求未读数
      if (index == 1 && clearFriendBadge) {
        _friendRequestUnread = 0;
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

  /// 身份已在其他设备上重置：首页只读，点提示条去说明页处理。
  Widget _buildIdentityMismatchBanner(ThemeData theme, AppText text) {
    final colors = theme.colorScheme;
    return Material(
      color: colors.errorContainer,
      child: InkWell(
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const IdentityMismatchScreen()),
        ),
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                Icon(Icons.gpp_maybe_outlined,
                    size: 20, color: colors.onErrorContainer),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    text.t('identity_mismatch_banner'),
                    style: TextStyle(color: colors.onErrorContainer),
                  ),
                ),
                Icon(Icons.chevron_right, color: colors.onErrorContainer),
              ],
            ),
          ),
        ),
      ),
    );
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

    // 监听好友类推送的跳转意图：切到好友标签（内部子标签由 FriendsScreen 消费）
    ref.listen(friendsTabIntentProvider, (prev, next) {
      if (next == null || !mounted || next.isExpired) return;
      // 目标是「新的好友」才清红点；已经停在好友标签时也要走一遍，否则红点清不掉
      final isRequests = next.tab == FriendsTab.requests;
      if (isRequests) _friendBadgeConsumedByPush = true;
      _selectTab(1, clearFriendBadge: isRequests);
    });

    // 监听群组未读数变化
    ref.listen(groupUnreadProvider, (prev, next) => _updateGroupUnread());
    // 切换群静音后底栏角标立刻重算（静音的群不计入）
    ref.listen(groupMuteProvider, (prev, next) => _updateGroupUnread());

    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final profileAsync = ref.watch(userProfileProvider);
    final theme = Theme.of(context);
    final isLightTheme = theme.brightness == Brightness.light;
    final sonar = isSonarSkin(context);
    final navSurfaceColor = isLightTheme
        ? theme.colorScheme.surface.withValues(alpha: 0.9)
        : theme.colorScheme.surface.withValues(alpha: 0.64);
    final navBorderColor = isLightTheme
        ? theme.colorScheme.outline.withValues(alpha: 0.22)
        : Colors.white.withValues(alpha: 0.22);
    final navShadowColor = isLightTheme
        ? Colors.black.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.16);
    final navIndicatorColor = isLightTheme
        ? theme.colorScheme.primary.withValues(alpha: 0.14)
        : theme.colorScheme.primary.withValues(alpha: 0.2);
    final meTabLabel = text.t('tab_me');
    final meDisplayName = profileAsync.valueOrNull?.displayName ?? '';
    final meMonogram = meDisplayName.trim().isNotEmpty
        ? meDisplayName.trim()[0].toUpperCase()
        : meTabLabel[0].toUpperCase();
    final meAvatarUrl = profileAsync.valueOrNull?.avatarUrl;
    final meIcon = meAvatarUrl != null && meAvatarUrl.trim().isNotEmpty
        ? CircleAvatar(
            radius: 12,
            backgroundImage: NetworkImage(meAvatarUrl),
          )
        : Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(
                alpha: isLightTheme ? 0.16 : 0.22,
              ),
              shape: BoxShape.circle,
            ),
            child: Text(
              meMonogram,
              style: TextStyle(
                color: theme.colorScheme.onSurface,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
          );

    return Scaffold(
      extendBody: true,
      body: ValueListenableBuilder<bool>(
        valueListenable: _signalService.identityMismatchNotifier,
        builder: (context, mismatch, _) => Column(
          children: [
            if (mismatch) _buildIdentityMismatchBanner(theme, text),
            // 有无提示条时下面的结构不变，各标签页的状态才不会丢
            Expanded(
              child: MediaQuery.removePadding(
                context: context,
                removeTop: mismatch,
                child: IndexedStack(
                  index: _currentIndex,
                  children: _pages,
                ),
              ),
            ),
          ],
        ),
      ),
      // 声呐底栏自己处理底部安全区（贴近 Home 指示条，参照 Telegram），不再套 SafeArea。
      bottomNavigationBar: sonar
          ? SonarBottomNav(
              currentIndex: _currentIndex,
              onTap: _selectTab,
              items: [
                // 图标参照 Telegram：双气泡 / 圆形人像 / 多人；「我的」直接用自己的头像
                SonarNavItem(icon: Icons.forum, label: text.t('messages')),
                SonarNavItem(
                    icon: Icons.account_circle, label: text.t('tab_friends')),
                SonarNavItem(icon: Icons.groups, label: text.t('tab_groups')),
                SonarNavItem(
                  icon: Icons.account_circle,
                  label: text.t('tab_me'),
                  // 与个人页同一 seed（用户名），颜色一致
                  avatar: profileAsync.valueOrNull == null
                      ? null
                      : SkinAvatar(
                          seed: profileAsync.value!.username,
                          label: meMonogram,
                          size: 26,
                          fontSize: 12,
                          avatarUrl: meAvatarUrl,
                        ),
                ),
              ],
            )
          : SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(16, 0, 16, 28),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(32),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: navSurfaceColor,
                borderRadius: BorderRadius.circular(32),
                border: Border.all(
                  color: navBorderColor,
                  width: isLightTheme ? 1.3 : 1.1,
                ),
                boxShadow: [
                  BoxShadow(
                    color: navShadowColor,
                    blurRadius: isLightTheme ? 28 : 24,
                    offset: Offset(0, isLightTheme ? 12 : 10),
                  ),
                ],
              ),
              child: NavigationBarTheme(
                data: NavigationBarThemeData(
                  backgroundColor: Colors.transparent,
                  elevation: 0,
                  height: 74,
                  indicatorShape: const StadiumBorder(),
                  indicatorColor: navIndicatorColor,
                ),
                child: NavigationBar(
                  labelBehavior:
                      NavigationDestinationLabelBehavior.alwaysShow,
                  selectedIndex: _currentIndex,
                  onDestinationSelected: _selectTab,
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
                          _friendRequestUnread > 9
                              ? '9+'
                              : _friendRequestUnread.toString(),
                        ),
                        child: const Icon(Icons.people_outline),
                      ),
                      selectedIcon: Badge(
                        isLabelVisible: _friendRequestUnread > 0,
                        label: Text(
                          _friendRequestUnread > 9
                              ? '9+'
                              : _friendRequestUnread.toString(),
                        ),
                        child: const Icon(Icons.people),
                      ),
                      label: text.t('tab_friends'),
                    ),
                    NavigationDestination(
                      icon: Badge(
                        isLabelVisible: _groupTotalUnread > 0,
                        label: Text(
                          _groupTotalUnread > 99
                              ? '99+'
                              : _groupTotalUnread.toString(),
                        ),
                        child: const Icon(Icons.groups_outlined),
                      ),
                      selectedIcon: Badge(
                        isLabelVisible: _groupTotalUnread > 0,
                        label: Text(
                          _groupTotalUnread > 99
                              ? '99+'
                              : _groupTotalUnread.toString(),
                        ),
                        child: const Icon(Icons.groups),
                      ),
                      label: text.t('tab_groups'),
                    ),
                    NavigationDestination(
                      icon: meIcon,
                      selectedIcon: meIcon,
                      label: meTabLabel,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
