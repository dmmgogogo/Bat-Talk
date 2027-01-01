// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:ui';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/debug_log_buffer.dart';
import 'calls_tab.dart';
import 'conversations_tab.dart';
import 'home_pager.dart';
import '../friends/friends_screen.dart';
import '../profile/profile_screen.dart';
import '../auth/identity_mismatch_screen.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/message_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/user_provider.dart';
import '../../../services/chat_visibility.dart';
import '../../../services/desktop_bridge.dart';
import '../../../services/desktop_prefs.dart';
import '../../../services/websocket_service.dart';
import '../../../services/group_key_selfwrap_service.dart';
import '../../../services/identity_record_sync_service.dart';
import '../../../services/message_sound_service.dart';
import '../../../services/patch_update_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/support_service.dart';
import '../../../services/group_key_distributor.dart';
import '../../../services/sync/sync_coordinator.dart';
import '../../../services/update/update_coordinator.dart';
import '../../../models/conversation_model.dart';
import '../../../models/group_model.dart';
import '../../../models/friend_model.dart';
import '../../../utils/dialogs.dart';
import '../call/phone_call.dart';
import '../../../utils/json_utils.dart';
import '../../../utils/truncate_preview.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_shell.dart';
import '../../desktop/desktop_tab_bar.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/bat_icons.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/update_banner.dart';
import '../../route_stack.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/sonar/sonar_bottom_nav.dart';
import '../../widgets/tg/tg_confirm.dart';

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen>
    with WidgetsBindingObserver, TickerProviderStateMixin {
  late final HomePager _pager;
  DesktopTab _currentTab = DesktopTab.chats;
  StreamSubscription<WsMessage>? _wsSubscription;

  /// 只有 iPhone 有：补上付了款没记上的赞助。
  StreamSubscription<Object?>? _purchases;
  StreamSubscription<void>? _connectedSubscription;
  late final SyncCoordinator _sync = ref.read(syncCoordinatorProvider);
  late final _HomeSyncHost _syncHost = _HomeSyncHost(this);
  final _signalService = SignalProtocolService();
  final _patchUpdateService = PatchUpdateService();
  final _logger = createLogger();

  /// 补丁重启提示正在走流程，避免启动与前台恢复两条路径叠出两个弹窗。
  bool _patchPromptShowing = false;

  /// 总未读消息数
  int _totalUnread = 0;

  /// 顺序同 [DesktopTab]。
  final List<Widget> _pages = const [
    FriendsScreen(),
    CallsTab(),
    ConversationsTab(),
    ProfileScreen(),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _updates.addListener(_onUpdates);
    _sync.attachHost(_syncHost);
    // 不等 WebSocket，也要赶在会话列表加载之前：预览会首次记录联系人的公钥，
    // 要先拿到其他设备已有的记录
    if (_sync.canSync) _syncIdentityRecord();
    _listenWebSocket();
    _listenConnected();
    _loadInitialFriendRequestCount();
    // 冷启动被好友类推送拉起时，跳转意图早于本页挂载写入，build 里的 listen 收不到，这里补读一次。
    // 过期意图（可能是被登录页/设密码页顶掉后没人消费的残留）直接忽略，交给 FriendsScreen 清理。
    final initialIntent = ref.read(friendsTabIntentProvider);
    if (initialIntent != null && !initialIntent.isExpired) {
      _currentTab = DesktopTab.contacts;
      // 只有目标是「新的好友」才算红点已被推送消费，落在好友列表的 friend_accepted 不算
      if (initialIntent.tab == FriendsTab.requests) {
        _friendBadgeConsumedByPush = true;
      }
    }
    _pager = HomePager(
      vsync: this,
      initial: _currentTab.index,
      count: _pages.length,
      onSelected: (index) => _selectTab(DesktopTab.values[index], jump: false),
    );
    Future.microtask(() => ref.read(userProfileProvider.notifier).loadProfile());
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      _purchases = SupportService().resumePurchases(() {
        if (mounted) {
          unawaited(ref.read(userProfileProvider.notifier).refreshQuietly());
        }
      });
    }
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

  /// 新版本的红点和（电脑上的）提醒。
  final _updates = Listenable.merge([
    UpdateCoordinator.instance.status,
    UpdateCoordinator.instance.banner,
  ]);

  void _onUpdates() => setState(() {});

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _updates.removeListener(_onUpdates);
    _pager.dispose();
    _purchases?.cancel();
    _wsSubscription?.cancel();
    _connectedSubscription?.cancel();
    _sync.detachHost(_syncHost);
    super.dispose();
  }

  /// 每次 WS 连上（含首次）都按服务端快照对齐好友在线状态：上下线只推变化，
  /// 连上之前、断线期间发生的变化收不到。快照要在连上之后再拉，才不会漏掉中间那一段。
  void _listenConnected() {
    _connectedSubscription = WebSocketService().onConnected.listen((_) {
      if (!mounted) return;
      _syncFriendPresence();
      _syncAfterConnect();
    });
    // 本页挂载之前就连上了的，收不到上面的通知
    if (WebSocketService().isConnected) Future.microtask(_syncAfterConnect);
  }

  /// 启动和每次重连后：补拉断线期间的事件和消息，再跑群密钥自包和公钥记录同步。
  /// 身份只读和待授权时都不做。
  void _syncAfterConnect() {
    if (!mounted || !_sync.canSync) return;
    _syncIdentityRecord(); // 放在最前，理由同 initState
    unawaited(_sync.syncAll());
    unawaited(_runQuietly('群密钥自包', () => GroupKeySelfWrapService().run()));
  }

  void _syncIdentityRecord() => unawaited(
      _runQuietly('公钥记录同步', () => IdentityRecordSyncService().sync()));

  Future<void> _runQuietly(String what, Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      _logger.w('$what失败: $e');
    }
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
      // 先按快照对齐一次再去连，不能等 ensureAlive()：连接还好着时 onConnected 不会触发；
      // 本来没连时要先续期 token 再握手，握手没有超时，网络刚恢复时可能挂很久。
      // 连接可能已在后台被断成半开，ensureAlive 会当场确认，断了马上重连，响着的来电由服务器补投。
      // 真的新建了连接的话 onConnected 会再对齐一次（快照要在自己注册到 hub 之后算才准），多一次请求可以接受。
      _syncFriendPresence();
      final ws = WebSocketService();
      final wasConnected = ws.isConnected;
      // 只读进首页时没启动过网络服务，保持离线，只看本机历史
      if (!_signalService.identityMismatch) await ws.ensureAlive();
      if (!mounted) return;
      if (ws.isConnected && _sync.canSync) {
        // 新建的连接由 onConnected 触发同步
        if (wasConnected) await _sync.syncAll();
      } else {
        await ref.read(conversationsProvider.notifier).refresh();
        await ref.read(groupListProvider.notifier).refresh();
      }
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
    // 要让用户看到，用对话框，不用几秒就没了的轻提示
    await showTgDialog<void>(
      context,
      settings: const IndependentRoute(),
      builder: (dialogContext) => TgDialog(
        title: text.t('patch_ready_title'),
        content: Text(text.t('patch_ready_body')),
        actions: [
          TgDialogButton(text.t('patch_ready_ok'),
              onPressed: () => Navigator.pop(dialogContext)),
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
      // === 自己的另一台设备有动静：只拉数据，不响提示音、不计未读 ===
      if (wsMsg.type == WsMessageType.selfSync) {
        _sync.handleSelfSync(wsMsg);
        return;
      }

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
          _sync.onGroupPush(gid);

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
            sentAt: JsonUtils.dateFromSeconds(wsMsg.timestamp),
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
          } else if (!ref.read(groupMuteProvider).contains(gid)) {
            // 本机静音的群不响提示音（未读照记，列表里灰色显示，不计入底栏角标）
            MessageSoundService().playReceiveSound();
          }
          if (wsService.activeGroupId != gid || !ChatVisibility.isViewing) {
            ref
                .read(groupUnreadProvider.notifier)
                .increment(gid, messageId: mid);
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
        } else {
          _sync.requestGroupList();
          _syncGroupNotice(wsMsg);
        }
        // 别人加入：只更新列表上的人数。
        // 不自动分发群密钥：成员名单由服务器给，要用户确认（见 GroupKeyDistributor）
        return;
      }

      if (wsMsg.type == WsMessageType.groupMemberRemoved) {
        if (mounted) {
          _sync.requestGroupList();
          if (wsMsg.metadata?['removed_user_id'] != _signalService.currentUserId) {
            _syncGroupNotice(wsMsg);
          }
          _logger.i('收到群组成员变动通知，刷新群组列表');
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
        // 缓存按同步事件删：事件带准确的范围，离线期间的也不会漏
        _sync.requestEvents();
        return;
      }

      // === 会话消息被批量清除 → 刷新会话列表 ===
      if (wsMsg.type == WsMessageType.conversationCleared) {
        if (mounted) {
          ref.read(conversationsProvider.notifier).refresh();
        }
        // 这条通知没有删到哪一条，缓存和打开着的聊天页都按同步事件处理，
        // 不能整份清掉：删除之后新来的消息已经同步过，清了就回不来
        _sync.requestEvents();
        return;
      }

      // === 普通聊天消息 ===
      if (wsMsg.type == WsMessageType.message &&
          wsMsg.fromUserId != null &&
          wsMsg.ciphertext != null) {
        // 用户正在查看该联系人的聊天：音效由 ChatScreen 播、不计未读，
        // 但仍要更新会话列表的最后一条预览和排序，否则退出后列表显示的是旧消息。
        final isActiveChat = wsService.activeContactId == wsMsg.fromUserId;
        _sync.onPrivatePush(wsMsg.fromUserId!);
        final language = ref.read(appLanguageProvider);
        final text = AppText(language);

        // 根据消息类型生成预览
        final msgType = wsMsg.chatMessageType ?? AppConfig.messageTypeText;
        // 旧格式的非文本消息不解密；v3 一律先核对发送者、类型和是不是重放
        final isV3 = SignalProtocolService.isV3(wsMsg.ciphertext!);
        String? checked;
        String? failure;
        if (isV3 || msgType == AppConfig.messageTypeText) {
          try {
            final decrypted = await _signalService.decryptMessage(
              encryptedContent: wsMsg.ciphertext!,
              contactUserId: wsMsg.fromUserId!,
              senderUserId: wsMsg.fromUserId!,
              messageType: msgType,
              // 带上 id：同步可能先把这条拉回来了，没有 id 会被误判为重放
              messageId: pushedMessageId(wsMsg),
              messageKey: wsMsg.messageKey ?? '',
            );
            // 预览里放不下「未经确认」的标注，所以不显示内容
            if (decrypted.unconfirmedKey) throw const UnconfirmedKeyException();
            checked = decrypted.text;
          } on DuplicateMessageException {
            _logger.w('丢弃重放的消息: from=${wsMsg.fromUserId}');
            return;
          } on UnconfirmedKeyException {
            failure = 'msg_unconfirmed_key';
          } catch (e) {
            _logger.w('解密消息预览失败: $e');
            failure = 'preview_encrypted_message';
          }
          if (!mounted) return;
        }
        if (!isActiveChat) {
          // 未在该会话界面时：收到即播音效
          MessageSoundService().playReceiveSound();
        }

        String preview;
        if (failure != null) {
          preview = text.t(failure);
        } else if (msgType == AppConfig.messageTypeImage) {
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
          preview = truncatePreview(checked ?? '', 30);
        }

        // 更新会话列表未读数和最后消息
        ref.read(conversationsProvider.notifier).onNewMessage(
              fromUserId: wsMsg.fromUserId!,
              lastMessage: preview,
              timestamp: wsMsg.timestamp,
              countUnread: !isActiveChat || !ChatVisibility.isViewing,
            );

        // 更新总未读数
        _updateTotalUnread();
      }
    });
  }

  /// 成员变动的推送里没有系统通知那条消息，拉一次，群列表才显示得出来。
  void _syncGroupNotice(WsMessage message) {
    final groupId = int.tryParse('${message.metadata?['group_id']}');
    if (groupId != null) _sync.onGroupPush(groupId);
  }

  /// 从服务端拉取群密钥并保存到本地（本地已有时跳过）。
  /// 分发者还没有公钥记录时只在群列表标记，要用户进群后确认，这里不接受。
  Future<void> _tryFetchGroupKey(int groupId) async {
    try {
      final receipt = await GroupKeyDistributor(ref.read(groupServiceProvider))
          .receive(groupId);
      if (!mounted) return;
      final ready = receipt == GroupKeyReceipt.ready;
      if (ready) markGroupKeyNeedsTrust(ref, groupId, false);
      noteGroupKeyIssue(ref, groupId, ready ? null : 'group_key_waiting');
    } on GroupKeyNeedsTrustException {
      if (mounted) markGroupKeyNeedsTrust(ref, groupId, true);
    } catch (e) {
      if (mounted) {
        noteGroupKeyIssue(
            ref,
            groupId,
            switch (e) {
              GroupKeyUnwrapFailedException() => 'group_key_wrong_identity',
              GroupKeyDistributorChangedException() =>
                'group_key_distributor_changed',
              _ => 'group_key_unavailable',
            });
      }
      _logger.w('拉取群密钥失败: group=$groupId, err=$e');
    }
  }

  /// 角标里群聊的部分：不计本机静音的群
  static int _unmutedGroupUnread(Map<int, int> unread, Set<int> muted) {
    var total = 0;
    unread.forEach((gid, n) {
      if (!muted.contains(gid)) total += n;
    });
    return total;
  }

  /// 聊天标签和 Dock 的角标：私聊加群聊的未读，加上手动标记的，不含静音的群。
  int get _chatUnread =>
      _totalUnread + _groupTotalUnread + ref.read(unreadMarkCountProvider);

  /// 手机上是空操作。
  void _updateDockBadge() => unawaited(
      DesktopBridge.setBadge(DesktopPref.dockBadge.isOn ? _chatUnread : 0));

  /// 统计群组总未读数：群列表里的，加上之后推来的，与列表上显示的一致
  void _updateGroupUnread() {
    final unread = {...ref.read(groupUnreadProvider)};
    // 刷新途中和失败时列表还显示着上次的群，角标也照旧
    for (final g
        in ref.read(loadedGroupsProvider)?.values ?? const <Group>[]) {
      unread[g.id] = (unread[g.id] ?? 0) + (g.unreadCount ?? 0);
    }
    // 正开着的群当场就读了
    if (ChatVisibility.isViewing) {
      unread.remove(WebSocketService().activeGroupId);
    }
    final total = _unmutedGroupUnread(unread, ref.read(groupMuteProvider));
    if (total != _groupTotalUnread && mounted) {
      setState(() {
        _groupTotalUnread = total;
      });
      _updateDockBadge();
    }
  }

  /// 切换底栏标签：底栏点击和推送跳转共用，保证清红点等副作用一致。
  /// [clearFriendBadge] 为 false 时只切标签不清红点，用于 friend_accepted 这类
  /// 落在「好友列表」子标签的推送——用户压根没看到「新的好友」，待处理请求的红点不能清。
  /// [jump] 为 false 时页面正由滑动带过去，不用再跳。
  void _selectTab(DesktopTab tab,
      {bool clearFriendBadge = true, bool jump = true}) {
    if (jump) _pager.jumpTo(tab.index);
    ref.read(chatSelectionProvider(false).notifier).state = null;
    setState(() {
      _currentTab = tab;
      // 切换到联系人标签时清除好友请求未读数
      if (tab == DesktopTab.contacts && clearFriendBadge) {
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
        _updateDockBadge();
      }
    });
  }

  /// 身份已在其他设备上重置：首页只读，点提示条去说明页处理。
  Widget _buildIdentityMismatchBanner(ThemeData theme, AppText text) {
    final colors = theme.colorScheme;
    return SafeArea(
      bottom: false,
      minimum: const EdgeInsets.only(top: 8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Material(
          color: colors.errorContainer,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const IdentityMismatchScreen()),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(Icons.gpp_maybe_outlined,
                      size: 20, color: colors.onErrorContainer),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      text.t('identity_mismatch_banner'),
                      style: TextStyle(
                          fontSize: DesktopLayout.enabled ? TgMac.text : 14,
                          height: 1.4,
                          color: colors.onErrorContainer),
                    ),
                  ),
                  Icon(Icons.chevron_right, color: colors.onErrorContainer),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _badged(IconData icon, int count, {int max = 99}) => Badge(
        isLabelVisible: count > 0,
        label: Text(count > max ? '$max+' : '$count'),
        child: Icon(icon),
      );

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
          _updateDockBadge();
        }
      });
    });

    // 监听好友类推送的跳转意图：切到联系人标签（内部子标签由 FriendsScreen 消费）
    ref.listen(friendsTabIntentProvider, (prev, next) {
      if (next == null || !mounted || next.isExpired) return;
      // 目标是「新的好友」才清红点；已经停在好友标签时也要走一遍，否则红点清不掉
      final isRequests = next.tab == FriendsTab.requests;
      if (isRequests) _friendBadgeConsumedByPush = true;
      _selectTab(DesktopTab.contacts, clearFriendBadge: isRequests);
    });

    // 监听群组未读数变化
    ref.listen(groupUnreadProvider, (prev, next) => _updateGroupUnread());
    ref.listen(loadedGroupsProvider, (prev, next) => _updateGroupUnread());
    // 切换群静音后底栏角标立刻重算（静音的群不计入）
    ref.listen(groupMuteProvider, (prev, next) => _updateGroupUnread());

    // 未读变成 0：在这里或另一台设备上读过了，手动标记的也算读过。
    // 看未读数而不看同步事件：自己刚读完的事件会晚到，不能把之后又标上的清掉
    ref.listen(loadedConversationsProvider, (prev, next) {
      for (final c in next?.values ?? const <Conversation>[]) {
        if (c.unreadCount == 0 && (prev?[c.contactUserId]?.unreadCount ?? 0) > 0) {
          clearUnreadMark(ref, DetailTarget.chat(c.contactUserId));
        }
      }
    });
    ref.listen(groupUnreadCountsProvider, (prev, next) {
      next.forEach((id, count) {
        if (count == 0 && (prev?[id] ?? 0) > 0) {
          clearUnreadMark(ref, DetailTarget.group(id));
        }
      });
    });

    // 手动未读变了，角标跟着变
    ref.watch(unreadMarkCountProvider);
    ref.listen(unreadMarkCountProvider, (prev, next) => _updateDockBadge());
    if (DesktopLayout.enabled) {
      ref.listen(
          desktopPrefsProvider.select((prefs) => prefs[DesktopPref.dockBadge]),
          (prev, next) => _updateDockBadge());
    }

    // 手机上多选编辑聊天时，底栏让给那三个胶囊，也不能滑动切页
    final editing = !DesktopLayout.enabled &&
        ref.watch(chatSelectionProvider(false).select((s) => s != null));
    // 别的页上绝不能没有底栏，否则出不来
    final editingChats = editing && _currentTab == DesktopTab.chats;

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
    final meTabLabel = text.t('settings');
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

    final hasUpdate = UpdateCoordinator.instance.status.value?.latest != null;
    final update = _currentTab == DesktopTab.chats
        ? UpdateCoordinator.instance.banner.value
        : null;

    final home = Scaffold(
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
                child: HomePages(
                  index: _currentTab.index,
                  pager: _pager,
                  swipeable: !editingChats,
                  children: _pages,
                ),
              ),
            ),
          ],
        ),
      ),
      // 声呐底栏自己处理底部安全区（贴近 Home 指示条，参照 Telegram），不再套 SafeArea。
      bottomNavigationBar: editingChats
          ? null
          : DesktopLayout.enabled
          ? Column(mainAxisSize: MainAxisSize.min, children: [
              if (update != null) UpdateBanner(release: update),
              DesktopTabBar(
              currentIndex: _currentTab.index,
              onTap: (index) => _selectTab(DesktopTab.values[index]),
              items: [
                (
                  icon: Icons.account_circle,
                  label: text.t('tab_contacts'),
                  badge: _friendRequestUnread,
                  avatar: null
                ),
                (
                  icon: Icons.call,
                  label: text.t('calls_title'),
                  badge: 0,
                  avatar: null
                ),
                (
                  icon: BatIcons.chats,
                  label: text.t('tab_chats'),
                  badge: _chatUnread,
                  avatar: null
                ),
                (
                  icon: Icons.settings,
                  label: meTabLabel,
                  badge: hasUpdate ? 1 : 0,
                  avatar: switch (profileAsync.valueOrNull) {
                    null => null,
                    final me => SkinAvatar(
                        seed: me.username,
                        label: meMonogram,
                        size: TgMac.tabAvatar,
                        avatarUrl: me.avatarUrl),
                  }
                ),
              ],
            ),
            ])
          : sonar
          ? AnimatedBuilder(
              animation: _pager,
              builder: (context, _) => SonarBottomNav(
              currentIndex: _pager.following
                  ? _pager.page.round()
                  : _currentTab.index,
              position: _pager.following ? _pager.page : null,
              onTap: (index) => _selectTab(DesktopTab.values[index]),
              items: [
                // 图标参照 Telegram：圆形人像 / 电话 / 双气泡 / 自己的头像
                SonarNavItem(
                    icon: Icons.account_circle,
                    label: text.t('tab_contacts'),
                    badge: _friendRequestUnread),
                SonarNavItem(icon: Icons.call, label: text.t('calls_title')),
                SonarNavItem(
                    icon: BatIcons.chats,
                    label: text.t('tab_chats'),
                    badge: _chatUnread),
                SonarNavItem(
                  icon: Icons.settings,
                  label: meTabLabel,
                  dot: hasUpdate,
                  // 资料没加载出来时先用齿轮
                  avatar: switch (profileAsync.valueOrNull) {
                    null => null,
                    final me => SkinAvatar(
                        seed: me.username,
                        label: meMonogram,
                        size: Tg.navAvatar,
                        avatarUrl: me.avatarUrl),
                  },
                ),
              ],
            ))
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
                  selectedIndex: _currentTab.index,
                  onDestinationSelected: (index) =>
                      _selectTab(DesktopTab.values[index]),
                  destinations: [
                    NavigationDestination(
                      icon: _badged(Icons.people_outline, _friendRequestUnread,
                          max: 9),
                      selectedIcon:
                          _badged(Icons.people, _friendRequestUnread, max: 9),
                      label: text.t('tab_contacts'),
                    ),
                    NavigationDestination(
                      icon: const Icon(Icons.call_outlined),
                      selectedIcon: const Icon(Icons.call),
                      label: text.t('calls_title'),
                    ),
                    NavigationDestination(
                      icon: _badged(Icons.chat_bubble_outline, _chatUnread),
                      selectedIcon: _badged(Icons.chat_bubble, _chatUnread),
                      label: text.t('tab_chats'),
                    ),
                    NavigationDestination(
                      icon: Badge(isLabelVisible: hasUpdate, child: meIcon),
                      selectedIcon:
                          Badge(isLabelVisible: hasUpdate, child: meIcon),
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
    if (!DesktopLayout.enabled) {
      // 安卓在首页按返回会退出应用，通话就断了：有通话小窗时回到通话页
      return ValueListenableBuilder(
        valueListenable: PhoneCall.minimized,
        builder: (context, call, child) => PopScope(
          canPop: call == null,
          onPopInvokedWithResult: (didPop, _) {
            // 正在多选编辑时先退出编辑，由会话列表处理
            if (!didPop && !editing) call?.expand();
          },
          child: child!,
        ),
        child: home,
      );
    }
    return DesktopShell(
      master: home,
      currentTab: _currentTab,
      onSelectTab: _selectTab,
    );
  }
}

/// 同步算法需要的界面数据。
class _HomeSyncHost implements SyncHost {
  _HomeSyncHost(this._home);
  final _HomeScreenState _home;

  @override
  Map<int, int> get conversations => !_home.mounted
      ? const {}
      : {
          for (final c
              in _home.ref.read(conversationsProvider).valueOrNull ?? const [])
            c.id: c.contactUserId
        };

  @override
  int lastMessageIdOf(int conversationId) {
    if (!_home.mounted) return 0;
    for (final c in _home.ref.read(conversationsProvider).valueOrNull ??
        const <Conversation>[]) {
      if (c.id == conversationId) return c.lastMessageId;
    }
    return 0;
  }

  @override
  Iterable<int> get groupIds => !_home.mounted
      ? const []
      : [
          for (final g
              in _home.ref.read(groupListProvider).valueOrNull ?? const [])
            g.id
        ];

  @override
  Future<void> refreshConversations() async {
    if (!_home.mounted) return;
    await _home.ref.read(conversationsProvider.notifier).refreshQuietly();
  }

  @override
  Future<void> refreshGroups() async {
    if (!_home.mounted) return;
    await _home.ref.read(groupListProvider.notifier).refreshQuietly();
  }

  @override
  void onGroupRead(int groupId, {int? upToId, int? messageId}) {
    if (!_home.mounted) return;
    _home.ref
        .read(groupUnreadProvider.notifier)
        .markRead(groupId, upToId: upToId, messageId: messageId);
  }

  @override
  Future<void> syncIdentityRecord() => IdentityRecordSyncService().sync();

  @override
  Future<void> fetchGroupKey(int groupId) async {
    if (_home.mounted) await _home._tryFetchGroupKey(groupId);
  }
}
