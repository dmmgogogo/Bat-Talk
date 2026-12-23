import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import '../../../utils/exceptions.dart';
import '../../../config/app_config.dart';
import '../../../models/group_model.dart';
import '../../../models/sticker.dart';
import '../../../platform/desktop_caps.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart'
    show messageServiceProvider, syncCoordinatorProvider;
import '../../../services/chat_drafts.dart';
import '../../../services/auth_service.dart';
import '../../../services/e2ee/e2ee_exceptions.dart';
import '../../../services/group_key_distributor.dart';
import '../../../services/group_service.dart';
import '../../../services/message_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/sync/sync_coordinator.dart';
import '../../../services/unsent_messages.dart';
import '../../../services/websocket_service.dart';
import '../../../services/message_sound_service.dart';
import '../../../utils/attachment_name.dart';
import '../../../utils/attachment_payload.dart';
import '../../../utils/json_utils.dart';
import '../../../utils/message_clipboard.dart';
import '../../contact_key_text.dart';
import '../../../utils/dialogs.dart';
import '../../../services/report_service.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/chat_drop_region.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../i18n/group_notice.dart';
import '../../route_stack.dart';
import '../../theme/app_skin.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../widgets/centered_scroll.dart';
import '../chat/chat_screen.dart' show openChatImage, revealAttachment;
import '../../../services/audio_service.dart';
import '../../../services/attachment_service.dart';
import '../../../services/message_id_ledger.dart';
import '../../../services/attachment_sender.dart';
import '../chat/widgets/encrypted_image.dart';
import '../chat/widgets/chat_bubble.dart';
import '../chat/widgets/chat_composer.dart';
import '../chat/widgets/chat_header.dart';
import '../chat/widgets/chat_security.dart';
import '../chat/widgets/composer_sending.dart';
import '../chat/widgets/expression_panel.dart';
import '../chat/widgets/chat_date_separator.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../chat/widgets/voice_recorder_button.dart';
import '../chat/widgets/voice_message_bubble.dart';
import '../../widgets/chat_wallpaper.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/photo_sending.dart';
import '../security/contact_security_screen.dart';
import 'group_info_screen.dart';
import 'invite_friends_screen.dart';
import 'pending_members_screen.dart';

/// 本机没有群密钥的原因。
enum _GroupKeyIssue {
  /// 网络等原因，可以重试
  unavailable,

  /// 服务器上还没有给我的包裹，等群主或管理员确认
  waiting,

  /// 服务器有给我的群密钥包裹，但本机身份钥解不开（多半是换过手机没迁移）
  wrongIdentity,

  /// 分发者的公钥有未确认的变更，核对后可以重试
  distributorChanged,

  /// 没有验证过、也没有主动联系过分发者，要用户决定是否信任
  distributorUntrusted,

  /// 密钥与本机另一个群的相同，两个群都停止发送，等用户处理
  reused,
}

class GroupChatScreen extends ConsumerStatefulWidget {
  final int groupId;

  const GroupChatScreen({
    super.key,
    required this.groupId,
  });

  @override
  ConsumerState<GroupChatScreen> createState() => _GroupChatScreenState();
}

class _GroupChatScreenState extends ConsumerState<GroupChatScreen>
    with WidgetsBindingObserver {
  final TextEditingController _messageController = TextEditingController();
  late final ComposerDraft _draft;
  final ScrollController _scrollController = ScrollController();
  final SignalProtocolService _cryptoService = SignalProtocolService();
  final ImagePicker _imagePicker = ImagePicker();
  final FocusNode _focusNode = FocusNode();
  StreamSubscription<WsMessage>? _wsSubscription;

  // dispose 里不能再用 ref，先取出来
  late final GroupService _groupService;
  late final MessageService _messageService;
  late final AttachmentSender _attachments = AttachmentSender(_messageService);
  late final SyncCoordinator _sync;
  late final GroupListNotifier _groupList;
  late final ProviderContainer _container;

  /// 排队和正在发送的文字、贴纸条数
  int _pendingSends = 0;
  bool get _isSending => _pendingSends > 0;
  bool _isUploading = false;
  double _uploadProgress = 0.0;
  bool _showEmojiPicker = false;
  bool _isDownloading = false;
  bool _isDissolving = false;

  /// 本机有没有群密钥，资料页的「待确认成员」跟着它显示。
  final _hasGroupKey = ValueNotifier(false);
  bool _isRecording = false;
  bool _isLoadingGroupKeys = true;
  _GroupKeyIssue? _groupKeyIssue;
  int? _changedDistributorId;
  GroupKeyOffer? _groupKeyOffer;
  StreamSubscription<int>? _contactKeySubscription;
  StreamSubscription<void>? _keyConflictSubscription;

  /// 在等群密钥、而且本机可以分发给他们的成员（见待确认成员页）
  Set<int> _waitingMembers = const {};
  int _waitingQuery = 0;
  Timer? _waitingCheck;
  StreamSubscription<int>? _distributedSubscription;
  StreamSubscription<void>? _connectedSubscription;
  Uint8List? _groupKey;

  /// 已解开的消息，见 [_openMissing]；群密钥变化后清空重解
  final Map<Object, GroupMessageContent> _opened = {};
  int _openGeneration = 0;
  bool _isOpening = false;

  /// 「正在查看」标记现在属于哪一页。换页时新页 initState 先于旧页 dispose。
  static _GroupChatScreenState? _activeOwner;

  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _container = ProviderScope.containerOf(context, listen: false);
    _groupService = ref.read(groupServiceProvider);
    _messageService = ref.read(messageServiceProvider);
    _sync = ref.read(syncCoordinatorProvider);
    // 保持监听：autoDispose 的 provider 没人监听会重建，取到的就作废了
    ref.listenManual(groupListProvider, (_, __) {});
    _groupList = ref.read(groupListProvider.notifier);
    _draft = ComposerDraft(
        _messageController,
        ChatDrafts.of(_cryptoService.currentUserId,
            isGroup: true, id: widget.groupId));
    if (DesktopLayout.enabled) _focusNode.requestFocus();
    DesktopCommands.focusComposer.addListener(_focusComposer);
    _activeOwner = this;
    _reads = ReadReporter(_reportRead, context);
    WebSocketService().activeGroupId = widget.groupId;
    WebSocketService().activeContactId = null;
    const MethodChannel('secure_chat/push')
        .invokeMethod('setActiveGroup', widget.groupId);
    const MethodChannel('secure_chat/push')
        .invokeMethod('setActiveConversation', null);
    Future.microtask(() {
      ref.read(groupUnreadProvider.notifier).clear(widget.groupId);
      ref.read(groupListProvider.notifier).clearUnreadCount(widget.groupId);
    });
    // 只读时不上报，免得清掉另一台设备的未读
    if (!_cryptoService.identityReadOnly) {
      GroupService().markAllGroupMessagesRead(widget.groupId);
    }
    _loadGroupKey().then((_) => _checkWaitingMembers());
    // 本机分发成功（邀请好友、待确认成员页）
    _distributedSubscription =
        GroupKeyDistributor.distributed.listen((groupId) {
      if (groupId == widget.groupId) _recheckWaitingMembers();
    });
    // 用户核对了分发者的新公钥后，重新领取群密钥
    _contactKeySubscription =
        _cryptoService.contactKeys.changes.listen((contactId) {
      if (mounted && contactId == _changedDistributorId) _loadGroupKey();
    });
    // 另一个群收到了和这个群相同的密钥，或用户在那边处理过了
    _keyConflictSubscription =
        _cryptoService.groupKeyConflictChanges.listen((_) {
      if (mounted) _loadGroupKey();
    });
    _listenGroupMessages();
    Future.microtask(() {
      if (mounted) clearUnreadMark(ref, DetailTarget.group(widget.groupId));
    });
    // 正在看的当场就读了，否则退出后、以及在另一台设备上仍算未读
    ref.listenManual(groupMessagesProvider(widget.groupId), (_, next) {
      if (next.isLoading) return;
      final myId = _cryptoService.currentUserId;
      _reads.onList(next.valueOrNull == null
          ? null
          : [
              for (final m in next.requireValue)
                if (m.fromUserId != myId && !m.isSystemNotice)
                  if (serverMessageId(m.id) case final id?) id
            ]);
    });
    // 断网时打开的，连上后重新加载
    _connectedSubscription = WebSocketService().onConnected.listen((_) {
      if (!mounted) return;
      ref.invalidate(groupMembersProvider(widget.groupId));
      ref.invalidate(groupDetailProvider(widget.groupId));
      if (_groupKey == null) {
        _loadGroupKey().then((_) => _checkWaitingMembers());
      }
      _reads.schedule();
    });
    // 断线重连后的消息补拉由首页的 SyncCoordinator.syncAll 统一做，打开着的群排在最前
    // 桌面没有软键盘，焦点和表情面板同时在
    _focusNode.addListener(() {
      if (_focusNode.hasFocus && _showEmojiPicker && !DesktopLayout.enabled) {
        setState(() => _showEmojiPicker = false);
      }
    });
  }

  /// 加载群组密钥（先查本地缓存，再尝试从服务器获取）
  Future<void> _loadGroupKey() async {
    if (mounted) setState(() => _isLoadingGroupKeys = true);
    _GroupKeyIssue? issue;
    int? changedDistributorId;
    GroupKeyOffer? offer;
    try {
      final receipt = await GroupKeyDistributor(ref.read(groupServiceProvider))
          .receive(widget.groupId);
      if (receipt == GroupKeyReceipt.waiting) issue = _GroupKeyIssue.waiting;
      _groupKey = await _cryptoService.getGroupKey(widget.groupId);
    } on GroupKeyUnwrapFailedException {
      issue = _GroupKeyIssue.wrongIdentity;
    } on GroupKeyDistributorChangedException catch (e) {
      issue = _GroupKeyIssue.distributorChanged;
      changedDistributorId = e.distributorUserId;
    } on GroupKeyNeedsTrustException catch (e) {
      issue = _GroupKeyIssue.distributorUntrusted;
      offer = e.offer;
    } on GroupKeyReusedException {
      issue = _GroupKeyIssue.reused;
      _groupKey = null;
    } catch (e) {
      debugPrint('加载群密钥失败: $e');
      issue = _GroupKeyIssue.unavailable;
    } finally {
      // 无论成功失败都结束加载状态，避免永久 loading
      if (mounted) _hasGroupKey.value = _groupKey != null;
      _changedDistributorId = changedDistributorId;
      _groupKeyOffer = offer;
      _openGeneration++;
      _opened.clear();
      if (mounted) {
        markGroupKeyNeedsTrust(ref, widget.groupId, offer != null);
        setState(() {
          _isLoadingGroupKeys = false;
          _groupKeyIssue = issue;
        });
        final shown = _shownKeyIssue;
        noteGroupKeyIssue(
            ref, widget.groupId, shown == null ? null : _keyIssueKey(shown));
      }
    }
  }

  /// 查有没有在等群密钥、且我可以分发的成员，只用来显示提示。
  /// 不自动分发：名单由服务器给，可能混进假成员，要用户在待确认成员页勾选。
  Future<void> _checkWaitingMembers() async {
    if (!mounted || _groupKey == null) return;
    // 分发之前发出的查询可能后返回，只用最新一次的结果
    final query = ++_waitingQuery;
    try {
      final service = ref.read(groupServiceProvider);
      final group = await ref.read(groupDetailProvider(widget.groupId).future);
      final waiting = await GroupKeyDistributor(service)
          .membersWaiting(widget.groupId, ownerId: group.ownerId);
      final grant = GroupKeyGrant.of(myRole: group.myRole, hasKey: true);
      final keys = _cryptoService.contactKeys;
      if (!mounted || query != _waitingQuery) return;
      setState(() => _waitingMembers = {
            for (final id in waiting)
              if (grant.allows(keys.stateOf(id).status)) id,
          });
    } catch (e) {
      debugPrint('查询待确认成员失败: $e');
    }
  }

  /// 名单可能变了：重新查一次，短时间内的多次合并。
  void _recheckWaitingMembers() =>
      _waitingCheck ??= Timer(const Duration(milliseconds: 300), () {
        _waitingCheck = null;
        _checkWaitingMembers();
      });

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _recheckWaitingMembers();
    _reads.onResumed();
  }

  Future<void> _openPendingMembers() async {
    await Navigator.of(context).push(MaterialPageRoute(
      settings: OwnedRoute.of(context),
      builder: (_) => PendingMembersScreen(groupId: widget.groupId),
    ));
    if (mounted) _recheckWaitingMembers();
  }

  late final ReadReporter _reads;

  /// 不能同步（只读、已登出）时不上报。
  Future<void> _reportRead() async {
    _reads.cancel();
    // 桌面窗口不在前台、被盖住时来的已经计了未读
    if (mounted) {
      ref.read(groupUnreadProvider.notifier).clear(widget.groupId);
      _groupList.clearUnreadCount(widget.groupId);
    }
    if (_sync.canSync) {
      await _groupService.markAllGroupMessagesRead(widget.groupId);
    }
  }

  /// 离开时先发出待上报的已读，再刷新群列表，未读数才会归零。
  Future<void> _refreshListOnLeave() async {
    final unreported = _reads.cancel();
    // 页面还在拆除，这时改 provider 会报错
    await Future<void>.value();
    try {
      if (unreported) await _reportRead();
      if (_groupList.mounted) await _groupList.refreshQuietly();
    } catch (e) {
      debugPrint('离开群聊后刷新群列表失败: $e');
    }
  }

  void _listenGroupMessages() {
    _wsSubscription = WebSocketService().messageStream.listen((wsMsg) {
      // 收到群密钥分发通知，或自己的另一台设备传了自包 → 重新加载密钥
      if (wsMsg.type == WsMessageType.groupKeyDistributed ||
          (wsMsg.type == WsMessageType.selfSync &&
              wsMsg.metadata?['kind'] == 'group_key')) {
        final gid = wsMsg.metadata?['group_id'];
        if (gid != null) {
          final groupId = gid is int ? gid : int.tryParse(gid.toString()) ?? 0;
          if (groupId == widget.groupId) {
            _loadGroupKey().then((_) => _checkWaitingMembers());
          }
        }
        return;
      }

      // 新成员加入 → 刷新成员列表和待确认成员提示，不自动分发群密钥
      if (wsMsg.type == WsMessageType.groupMemberJoined) {
        final gid = wsMsg.metadata?['group_id'];
        if (gid != null) {
          final groupId = gid is int ? gid : int.tryParse(gid.toString()) ?? 0;
          if (groupId == widget.groupId) {
            ref.invalidate(groupMembersProvider(widget.groupId));
            ref.invalidate(groupDetailProvider(widget.groupId));

            // 构建系统通知：区分自行加入和被邀请加入
            final joinReason =
                wsMsg.metadata?['join_reason']?.toString() ?? 'self';
            final inviterUsername =
                wsMsg.metadata?['inviter_username']?.toString() ?? '';
            final newUsername =
                wsMsg.metadata?['new_username']?.toString() ?? '';
            final newUsernamesRaw = wsMsg.metadata?['new_usernames'];
            final newUserIdsRaw = wsMsg.metadata?['new_user_ids'];
            final singleUidRaw = wsMsg.metadata?['new_user_id'];

            var names = <String>[];
            if (newUsername.isNotEmpty) {
              names = [newUsername];
            } else if (newUsernamesRaw is Map &&
                newUsernamesRaw.isNotEmpty &&
                newUserIdsRaw is List) {
              // 按 new_user_ids 顺序取名字，保证顺序稳定
              names = [
                for (final uid in newUserIdsRaw)
                  newUsernamesRaw[uid.toString()]?.toString() ??
                      newUsernamesRaw[uid]?.toString() ??
                      uid.toString()
              ];
            }
            // 兜底：用户名查询失败时用 ID 显示，避免通知丢失
            if (names.isEmpty) {
              if (singleUidRaw != null) {
                names = [singleUidRaw.toString()];
              } else if (newUserIdsRaw is List) {
                names = [for (final v in newUserIdsRaw) v.toString()];
              }
            }

            if (names.isNotEmpty) {
              final separator =
                  ref.read(appLanguageProvider) == AppLanguage.zh ? '、' : ', ';
              _insertSystemNotice(
                  joinReason == 'invited' && inviterUsername.isNotEmpty
                      ? {
                          'action': 'invited',
                          'names': names,
                          'inviter': inviterUsername,
                        }
                      : {'action': 'joined', 'name': names.join(separator)},
                  wsMsg.timestamp);
            }

            _recheckWaitingMembers();
          }
        }
        return;
      }

      if (wsMsg.type == WsMessageType.groupMemberRemoved) {
        final gid = wsMsg.metadata?['group_id'];
        if (gid != null) {
          final groupId = gid is int ? gid : int.tryParse(gid.toString()) ?? 0;
          if (groupId == widget.groupId) {
            // 服务器也会通知被移除的本人
            final me = _cryptoService.currentUserId;
            if (me != null &&
                wsMsg.metadata?['reason'] == 'kicked' &&
                '${wsMsg.metadata?['removed_user_id']}' == '$me') {
              if (!mounted) return;
              showSnackBar(context, _text.t('group_kicked_notice'));
              _closePage();
              return;
            }
            ref.invalidate(groupMembersProvider(widget.groupId));
            ref.invalidate(groupDetailProvider(widget.groupId));
            _recheckWaitingMembers();

            // 构建系统通知
            final removedUsername =
                wsMsg.metadata?['removed_username']?.toString() ?? '';
            final reason = wsMsg.metadata?['reason']?.toString() ?? 'left';
            final operatorUsername =
                wsMsg.metadata?['operator_username']?.toString() ?? '';
            final removedUid = wsMsg.metadata?['removed_user_id'];
            final name = removedUsername.isNotEmpty
                ? removedUsername
                : (removedUid != null ? removedUid.toString() : '?');
            _insertSystemNotice(
                reason == 'kicked'
                    ? {
                        'action': 'kicked',
                        'name': name,
                        if (operatorUsername.isNotEmpty)
                          'operator': operatorUsername,
                      }
                    : {'action': 'left', 'name': name},
                wsMsg.timestamp);
          }
        }
        return;
      }

      // 群组被解散 → 退出聊天界面（群主自己解散时由 _confirmDissolveGroup 处理导航）
      if (wsMsg.type == WsMessageType.groupDissolved) {
        if (_isDissolving) return;
        final gid = wsMsg.metadata?['group_id'];
        if (gid != null) {
          final groupId = gid is int ? gid : int.tryParse(gid.toString()) ?? 0;
          if (groupId == widget.groupId && mounted) {
            final groupName = wsMsg.metadata?['group_name']?.toString() ?? '';
            showSnackBar(
              context,
              _text.t('group_dissolved_notice').replaceAll('{name}', groupName),
            );
            _closePage();
          }
        }
        return;
      }

      if (wsMsg.type == WsMessageType.groupMessage) {
        final groupId = wsMsg.metadata?['group_id'];
        if (groupId != null) {
          final gid =
              groupId is int ? groupId : int.tryParse(groupId.toString()) ?? 0;
          if (gid == widget.groupId) {
            final messageId = wsMsg.metadata?['message_id'];
            final fromUsername = wsMsg.metadata?['from_username'] ?? '';
            final fromDisplayName = wsMsg.metadata?['from_display_name'] ?? '';
            final mid = messageId is int
                ? messageId
                : int.tryParse(messageId.toString()) ?? 0;

            final newMessage = GroupMessage(
              id: mid,
              groupId: gid,
              fromUserId: wsMsg.fromUserId ?? 0,
              fromUsername: fromUsername,
              fromDisplayName:
                  fromDisplayName is String && fromDisplayName.isNotEmpty
                      ? fromDisplayName
                      : null,
              messageType: wsMsg.chatMessageType ?? 1,
              ciphertext: wsMsg.ciphertext ?? '',
              messageKey: wsMsg.messageKey ?? '',
              isRecalled: false,
              sentAt:
                  JsonUtils.dateFromSeconds(wsMsg.timestamp),
            );

            ref
                .read(groupMessagesProvider(widget.groupId).notifier)
                .addMessage(newMessage);
            // 能发消息说明已经有群密钥了（可能是别的管理员给的）
            if (_waitingMembers.contains(newMessage.fromUserId)) {
              _recheckWaitingMembers();
            }
            MessageSoundService().playReceiveSound();
          }
        }
      }
    });
  }

  /// 向消息列表插入一条系统通知（如成员加入/离开）
  /// [data] 与服务器持久化的通知格式相同，服务器那条到了才认得出是同一件事
  void _insertSystemNotice(Map<String, Object> data, int timestamp) {
    final notice = GroupMessage(
      id: -DateTime.now().millisecondsSinceEpoch,
      groupId: widget.groupId,
      fromUserId: 0,
      fromUsername: '',
      messageType: 0,
      ciphertext: '',
      messageKey: 'system_${DateTime.now().millisecondsSinceEpoch}',
      isRecalled: false,
      sentAt: JsonUtils.dateFromSeconds(timestamp),
      systemNotice: jsonEncode(data),
    );
    ref.read(groupMessagesProvider(widget.groupId).notifier).addMessage(notice);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _waitingCheck?.cancel();
    _distributedSubscription?.cancel();
    _connectedSubscription?.cancel();
    unawaited(_refreshListOnLeave());
    _reads.dispose();
    DesktopCommands.focusComposer.removeListener(_focusComposer);
    // 已经换成别的聊天页时不清，那是新页的
    if (identical(_activeOwner, this)) {
      _activeOwner = null;
      WebSocketService().activeGroupId = null;
      const MethodChannel('secure_chat/push')
          .invokeMethod('setActiveGroup', null);
    }
    _wsSubscription?.cancel();
    _contactKeySubscription?.cancel();
    _keyConflictSubscription?.cancel();
    _hasGroupKey.dispose();
    _draft.dispose();
    _messageController.dispose();
    _scrollController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 关掉本页，连同盖在上面的资料页、成员页；来电框、通话页、另一个聊天页不动。
  void _closePage() => closeChatPage(context);

  void _popToThisPage() {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    Navigator.of(context).popUntil((r) => r == route);
  }

  /// 再次点了已经打开的群：收起盖在上面的下级页，焦点给输入框。
  void _focusComposer() {
    _popToThisPage();
    _focusNode.requestFocus();
  }

  // ============= 发送逻辑 =============

  /// 点了发送就取走文字，可以接着输入下一条；连续点的按顺序排队发。
  void _sendMessage() {
    if (_messageController.text.trim().isEmpty) return;
    if (_groupKey == null) {
      // 密钥未就绪：文字留在输入框，给出明确提示并后台重试加载，而不是静默失败
      _reportMissingKey();
      return;
    }
    final userId = _cryptoService.currentUserId;
    if (userId == null) return;
    final message =
        _draft.take(userId: userId, type: AppConfig.messageTypeText);
    _focusNode.requestFocus();
    unawaited(_send(message, ScaffoldMessenger.of(context), _text));
  }

  /// 发送贴纸：明文是 `[贴纸] 组id/贴纸id`（见 [StickerCodec]），和文字一样用群密钥加密。
  /// 返回是否发出去了。
  Future<bool> _sendSticker(StickerRef sticker) async {
    if (_groupKey == null) {
      _reportMissingKey();
      return false;
    }
    final userId = _cryptoService.currentUserId;
    if (userId == null) return false;
    final message = _draft.takeSticker(StickerCodec.encode(sticker),
        userId: userId, type: AppConfig.messageTypeSticker);
    return _send(message, ScaffoldMessenger.of(context), _text);
  }

  /// 排队发送一条文字或贴纸，返回是否发出去了。离开页面后排着的照样发完。
  /// 从失败提示里重发时页面可能已经关了，不能用 ref 和 context。
  Future<bool> _send(OutgoingMessage message, ScaffoldMessengerState messenger,
      AppText text) async {
    final myId = message.userId;
    if (_cryptoService.currentUserId != myId) return false;
    final plaintext = message.plaintext;
    final messageType = message.type;
    final checkAccount = sendingAccountGuard();

    final conversation = 'group_${myId}_${widget.groupId}';
    UnsentMessages.track(message);

    if (mounted) setState(() => _pendingSends++);
    try {
      Future<void> deliver() async {
        checkAccount();
        final encoded = await _cryptoService.encryptGroupMessage(
          plaintext: plaintext,
          groupId: widget.groupId,
          messageType: messageType,
          mid: message.mid,
        );
        checkAccount();
        await _post(messageType, encoded, message.clientId);
      }

      await SendQueue.run(conversation, () async {
        try {
          await deliver();
        } on MessageRecalledException {
          // 原来那条发成功过、后来撤回了：用户又点了发送，当成新消息
          message.renew();
          await deliver();
        }
      });
      UnsentMessages.forget(message);
      if (mounted) {
        _scrollToBottom();
      } else {
        _syncReopened();
      }
      return true;
    } catch (e) {
      debugPrint('发送群消息失败: $e');
      if (_cryptoService.currentUserId != myId) return false;
      // 没收到响应，但已经同步回来了
      if (message.delivered) return true;
      final isText = messageType == AppConfig.messageTypeText;
      final restored = isText && mounted && _draft.putBack(message);
      if (!isText && mounted) _draft.stickerFailed(message);
      showSendFailure(messenger, text, sendErrorText(e, text), message,
          onResend: isText && !restored
              ? () => unawaited(_send(message, messenger, text))
              : null);
      return false;
    } finally {
      if (mounted) setState(() => _pendingSends--);
    }
  }

  /// 发出已加密的消息。页面已经关了就不经过它的消息列表。
  Future<void> _post(int messageType, String ciphertext, String key) async {
    if (mounted) {
      await ref
          .read(groupMessagesProvider(widget.groupId).notifier)
          .sendMessage(
            messageType: messageType,
            ciphertext: ciphertext,
            messageKey: key,
          );
      return;
    }
    await _groupService.sendGroupMessage(
      groupId: widget.groupId,
      messageType: messageType,
      ciphertext: ciphertext,
      messageKey: key,
    );
    _container
        .read(groupActivityProvider.notifier)
        .touch(widget.groupId, DateTime.now());
  }

  /// 离开后又打开了这个群：新页面的列表里还没有刚发的这一条。
  void _syncReopened() {
    final messages = groupMessagesProvider(widget.groupId);
    if (_container.exists(messages)) {
      unawaited(_container.read(messages.notifier).syncNewMessages());
    }
  }

  /// 没有可用的群密钥时提示，并在后台重试领取；密钥与另一个群相同时重试没有用。
  void _reportMissingKey() {
    if (!mounted) return;
    final reused = _groupKeyIssue == _GroupKeyIssue.reused;
    showSnackBar(context,
        _text.t(reused ? 'group_key_reused' : 'group_key_unavailable'));
    if (!reused) unawaited(_loadGroupKey());
  }

  /// 加密 payload 字符串（AES-256-GCM），无密钥时抛异常
  Future<String> _encryptPayload(String plaintext, int messageType) async {
    if (_groupKey == null) throw Exception('群密钥未就绪');
    return await _cryptoService.encryptGroupMessage(
      plaintext: plaintext,
      groupId: widget.groupId,
      messageType: messageType,
    );
  }

  /// 发送图片消息，返回是否发出去了。排在后面的文件轮到时页面可能已经关了。
  Future<bool> _sendImageMessage(XFile imageFile) async {
    if (_blockedFromSending()) return false;
    final checkAccount = sendingAccountGuard();
    if (mounted) {
      setState(() {
        _isUploading = true;
        _uploadProgress = 0.0;
      });
    }
    try {
      final payload = await _attachments.upload(
        imageFile,
        messageType: AppConfig.messageTypeImage,
        onSendProgress: (sent, total) {
          if (mounted && total > 0)
            setState(() => _uploadProgress = sent / total);
        },
      );
      checkAccount();
      final encoded = await _encryptPayload(
          payload, AppConfig.messageTypeImage);
      checkAccount();
      await _post(AppConfig.messageTypeImage, encoded, newClientMsgId());
      if (mounted) {
        _scrollToBottom();
      } else {
        _syncReopened();
      }
      return true;
    } catch (e) {
      if (mounted) showSnackBar(context, '${_text.t('send_image_failed')}: ${errorText(e)}');
      return false;
    } finally {
      if (mounted)
        setState(() {
          _isUploading = false;
          _uploadProgress = 0.0;
        });
    }
  }

  /// 把本机文件逐个发出去，图片按图片消息，其余按文件消息。拖放和粘贴共用。
  /// 全部发完才返回；中途离开页面，剩下的照样发。
  Future<void> sendLocalFiles(List<String> paths) async {
    final myId = _cryptoService.currentUserId;
    if (myId == null || _blockedFromSending()) return;
    if (_groupKey == null) {
      _reportMissingKey();
      return;
    }
    final checkAccount = sendingAccountGuard();
    final messenger = mounted ? ScaffoldMessenger.of(context) : null;
    final text = mounted ? _text : null;
    try {
      await SendQueue.run('group_files_${myId}_${widget.groupId}', () async {
        for (final path in paths) {
          checkAccount();
          final file = XFile(path);
          final isImage = isImageFileName(file.name);
          final sent = isImage
              ? await _sendImageMessage(file)
              : await _sendFileMessage(file);
          // 页面还在时，发送的方法自己提示
          if (!sent && !mounted && text != null && messenger!.mounted) {
            messenger.showSnackBar(SnackBar(
                content: Text(
                    '${text.t(isImage ? 'send_image_failed' : 'send_file_failed')}: ${displayFileName(file.name, fallback: text.t('unknown_file'))}')));
          }
        }
      });
    } on IdentityAccountChangedException {
      debugPrint('账号已变，剩下的文件不再发送');
    }
  }

  /// 发送文件消息，返回是否发出去了
  Future<bool> _sendFileMessage(XFile file) async {
    if (_blockedFromSending()) return false;
    final checkAccount = sendingAccountGuard();
    if (mounted) {
      setState(() {
        _isUploading = true;
        _uploadProgress = 0.0;
      });
    }
    try {
      final payload = await _attachments.upload(
        file,
        messageType: AppConfig.messageTypeFile,
        onSendProgress: (sent, total) {
          if (mounted && total > 0)
            setState(() => _uploadProgress = sent / total);
        },
      );
      checkAccount();
      final encoded = await _encryptPayload(
          payload, AppConfig.messageTypeFile);
      checkAccount();
      await _post(AppConfig.messageTypeFile, encoded, newClientMsgId());
      if (mounted) {
        _scrollToBottom();
      } else {
        _syncReopened();
      }
      return true;
    } catch (e) {
      if (mounted) showSnackBar(context, '${_text.t('send_file_failed')}: ${errorText(e)}');
      return false;
    } finally {
      if (mounted)
        setState(() {
          _isUploading = false;
          _uploadProgress = 0.0;
        });
    }
  }

  /// 发送语音消息
  Future<void> _sendVoiceMessage(VoiceRecordResult result) async {
    if (_blockedFromSending()) return;
    setState(() {
      _isUploading = true;
      _uploadProgress = 0.0;
    });
    void onProgress(int sent, int total) {
      if (mounted && total > 0) setState(() => _uploadProgress = sent / total);
    }

    try {
      final Map<String, dynamic> uploadResult;
      final filename = 'voice_${DateTime.now().millisecondsSinceEpoch}';

      if (kIsWeb) {
        final blobResponse = await Dio().get<List<int>>(
          result.path,
          options: Options(responseType: ResponseType.bytes),
        );
        uploadResult = await _messageService.uploadEncryptedBytes(
          bytes: blobResponse.data!,
          filename: '$filename.wav',
          onSendProgress: onProgress,
        );
      } else {
        uploadResult = await _messageService.uploadEncryptedFile(
          XFile(result.path, name: '$filename.m4a'),
          isVoice: true,
          onSendProgress: onProgress,
        );
      }

      final payload = jsonEncode({
        'url': uploadResult['url'],
        'name': uploadResult['name'],
        'size': uploadResult['size'],
        'duration': result.duration,
        'file_key': uploadResult['file_key'],
        'file_iv': uploadResult['file_iv'],
      });
      final encoded = await _encryptPayload(
          payload, AppConfig.messageTypeAudio);
      final messageKey = newClientMsgId();

      await ref
          .read(groupMessagesProvider(widget.groupId).notifier)
          .sendMessage(
            messageType: AppConfig.messageTypeAudio,
            ciphertext: encoded,
            messageKey: messageKey,
          );
      _scrollToBottom();
    } catch (e) {
      if (mounted) showSnackBar(context, '${_text.t('send_failed')}: ${errorText(e)}');
    } finally {
      if (mounted)
        setState(() {
          _isUploading = false;
          _uploadProgress = 0.0;
        });
    }
  }

  // ============= 附件选择 =============

  /// 身份钥只读、或群密钥与另一个群相同时，提示并返回 true。
  /// 附件要在选择和上传之前就拦下。
  bool _blockedFromSending() {
    if (_groupKeyIssue == _GroupKeyIssue.reused) {
      _reportMissingKey();
      return true;
    }
    if (!_cryptoService.identityReadOnly) return false;
    if (mounted) showSnackBar(context, _text.t('identity_read_only'));
    return true;
  }

  void _showAttachmentMenu() {
    if (_blockedFromSending()) return;
    _dismissInputUi();
    showModalBottomSheet(
      context: context,
      constraints:
          DesktopLayout.enabled ? const BoxConstraints(maxWidth: 420) : null,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 20),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              if (DesktopCaps.camera)
                _AttachmentOption(
                  icon: Icons.camera_alt,
                  label: _text.t('take_photo'),
                  color: Colors.blue,
                  onTap: () {
                    Navigator.pop(context);
                    _pickImageFromCamera();
                  },
                ),
              _AttachmentOption(
                icon: Icons.photo_library,
                label: _text.t('pick_from_gallery'),
                color: Colors.green,
                onTap: () {
                  Navigator.pop(context);
                  _pickImageFromGallery();
                },
              ),
              _AttachmentOption(
                icon: Icons.insert_drive_file,
                label: _text.t('attach_file'),
                color: Colors.orange,
                onTap: () {
                  Navigator.pop(context);
                  _pickFile();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickImageFromCamera() async {
    final image = await _imagePicker.pickImage(
      source: ImageSource.camera,
      maxWidth: 1920,
      maxHeight: 1920,
      imageQuality: 85,
    );
    if (image != null) _sendImageMessage(image);
  }

  Future<void> _pickImageFromGallery() async {
    final image = await _imagePicker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 1920,
      maxHeight: 1920,
      imageQuality: 85,
    );
    if (image != null) _sendImageMessage(image);
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
      withData: kIsWeb, // Web 需要 bytes，移动端用 path
    );
    if (result != null && result.files.isNotEmpty) {
      final file = result.files.first;
      if (!kIsWeb && file.path != null) {
        // iOS/Android: 直接用文件路径
        _sendFileMessage(XFile(file.path!, name: file.name));
      } else if (file.bytes != null) {
        // Web: 用 bytes
        final xFile = XFile.fromData(
          file.bytes!,
          name: file.name,
          length: file.size,
        );
        _sendFileMessage(xFile);
      }
    }
  }

  // ============= 表情 =============

  void _toggleEmojiPicker() {
    if (DesktopLayout.enabled) {
      setState(() => _showEmojiPicker = !_showEmojiPicker);
      _focusNode.requestFocus();
      return;
    }
    if (_showEmojiPicker) {
      setState(() => _showEmojiPicker = false);
      _focusNode.requestFocus();
    } else {
      _focusNode.unfocus();
      setState(() => _showEmojiPicker = true);
    }
  }

  void _onEmojiSelected(Category? category, Emoji emoji) {
    final text = _messageController.text;
    final selection = _messageController.selection;
    final newText = text.replaceRange(
      selection.start < 0 ? text.length : selection.start,
      selection.end < 0 ? text.length : selection.end,
      emoji.emoji,
    );
    _messageController.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(
        offset: (selection.start < 0 ? text.length : selection.start) +
            emoji.emoji.length,
      ),
    );
  }

  /// 桌面没有软键盘要收，点消息区之后焦点仍在输入框，可以接着打字。
  void _dismissInputUi() {
    if (DesktopLayout.enabled) {
      _focusNode.requestFocus();
    } else {
      hideKeyboard(_focusNode);
    }
    if (_showEmojiPicker) {
      setState(() => _showEmojiPicker = false);
    }
  }

  // ============= 工具方法 =============

  void _scrollToBottom() {
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      );
    }
  }

  /// 解密结果的键：影响解密和核对的字段都在内。
  static Object _openKey(GroupMessage m) =>
      (m.id, m.messageKey, m.fromUserId, m.messageType, m.ciphertext);

  /// 在后台解开还没有结果的消息，解完一批刷新一次。
  Future<void> _openMissing(List<GroupMessage> messages) async {
    if (_isLoadingGroupKeys || _isOpening) return;
    final todo = [
      for (final m in messages)
        if (!m.isSystemNotice && !_opened.containsKey(_openKey(m))) m,
    ];
    if (todo.isEmpty) return;
    _isOpening = true;
    final generation = _openGeneration;
    final results = <Object, GroupMessageContent>{};
    await const MessageIdLedger().batch(() async {
      for (final m in todo) {
        results[_openKey(m)] = await _cryptoService.openGroupMessage(m);
      }
    });
    _isOpening = false;
    if (!mounted) return;
    setState(() {
      // 期间群密钥变了就作废，重新构建时会再解一遍
      if (generation == _openGeneration) _opened.addAll(results);
    });
  }

  /// 要显示的消息：去掉服务器重放的，同一个 mid 只留 ID 最小的一条。
  List<GroupMessage> _visibleMessages(List<GroupMessage> messages) {
    _openMissing(messages);
    return keepSmallestId(
      [
        for (final m in messages)
          if (_opened[_openKey(m)]?.duplicate != true) m,
      ],
      midOf: (m) => _opened[_openKey(m)]?.mid,
      senderOf: (m) => m.fromUserId,
      idOf: (m) => m.id,
    );
  }

  /// 解密结果；群密钥还在加载或还没解完时为 null（显示加载占位）。
  GroupMessageContent? _contentOf(GroupMessage message) =>
      _isLoadingGroupKeys ? null : _opened[_openKey(message)];

  /// 气泡下方的标注。
  List<String> _notesOf(GroupMessage message) {
    final content = _contentOf(message);
    if (content == null || message.isRecalled) return const [];
    final isAttachment = const {
      AppConfig.messageTypeImage,
      AppConfig.messageTypeFile,
      AppConfig.messageTypeAudio,
    }.contains(message.messageType);
    return [
      if (content.oldKey) 'msg_old_group_key',
      if (isAttachment &&
          AttachmentPayload.parse(content.text)?.isEncrypted == false)
        'attachment_unencrypted',
    ];
  }

  /// 不显示内容、只显示一句说明的气泡。
  Widget _buildPlaceholderBubble(
          String text, GroupMessage message, bool isMe, BubbleRun run) =>
      ChatTextBubble(
        text: text,
        isMine: isMe,
        run: run,
        muted: true,
        time: _buildTime(message, isMe, count: true),
      );

  String _formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  IconData _getFileIcon(String fileName) {
    final ext = fileName.split('.').last.toLowerCase();
    switch (ext) {
      case 'pdf':
        return Icons.picture_as_pdf;
      case 'doc':
      case 'docx':
        return Icons.description;
      case 'xls':
      case 'xlsx':
        return Icons.table_chart;
      case 'ppt':
      case 'pptx':
        return Icons.slideshow;
      case 'zip':
      case 'rar':
      case '7z':
        return Icons.folder_zip;
      case 'mp3':
      case 'wav':
      case 'aac':
        return Icons.audio_file;
      case 'mp4':
      case 'mov':
      case 'avi':
        return Icons.video_file;
      case 'txt':
        return Icons.text_snippet;
      default:
        return Icons.insert_drive_file;
    }
  }

  /// 下载并打开/分享文件（支持加密文件解密）
  Future<void> _downloadAndOpenFile(AttachmentPayload payload) async {
    if (_isDownloading) return;
    setState(() => _isDownloading = true);
    try {
      final opened = await const AttachmentService().openAttachment(payload);
      if (!opened && mounted) {
        final name =
            displayFileName(payload.name, fallback: _text.t('unknown_file'));
        final key =
            DesktopLayout.enabled ? 'desktop_file_saved' : 'file_downloaded';
        showSnackBar(context, '${_text.t(key)}: $name');
      }
    } catch (e) {
      if (mounted) showSnackBar(context, '${_text.t('download_failed')}: ${errorText(e)}');
    } finally {
      if (mounted) setState(() => _isDownloading = false);
    }
  }

  Future<void> _revealAttachment(AttachmentPayload payload) async {
    if (_isDownloading) return;
    setState(() => _isDownloading = true);
    try {
      await revealAttachment(payload);
    } catch (e) {
      if (mounted) {
        showSnackBar(context, '${_text.t('download_failed')}: ${errorText(e)}');
      }
    } finally {
      if (mounted) setState(() => _isDownloading = false);
    }
  }

  // ============= UI 构建 =============

  @override
  Widget build(BuildContext context) {
    final groupAsync = ref.watch(groupDetailProvider(widget.groupId));
    final messagesAsync = ref.watch(groupMessagesProvider(widget.groupId));
    final membersAsync = ref.watch(groupMembersProvider(widget.groupId));
    final memberAvatarMap = <int, String?>{};
    final roles = <int, GroupRole>{};
    // 出错时 .value 会抛异常
    for (final m in membersAsync.valueOrNull ?? const <GroupMember>[]) {
      roles[m.userId] = m.role;
      memberAvatarMap[m.userId] = (m.avatar != null && m.avatar!.isNotEmpty)
          ? AppConfig.resolveFileUrl(m.avatar!)
          : null;
    }
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);

    // 参照 Telegram（iOS 26）：不铺整条顶栏，圆形返回键、群名胶囊、群头像都以玻璃底浮在消息上；
    // 点群名或群头像进群资料页。消息可以滚到顶栏下面，所以列表顶部要留出顶栏高度。
    final headerRowHeight = DesktopLayout.enabled
        ? ChatComposerStyle.headerRow
        : ChatHeader.height;
    const noticeRowHeight = 32.0;
    // 只提示群主和管理员；其他成员从群菜单的「待确认成员」进
    final showWaiting = _waitingMembers.isNotEmpty && _canEditGroup(ref);
    final topInset = MediaQuery.paddingOf(context).top +
        headerRowHeight +
        (showWaiting ? noticeRowHeight : 0);
    final backButton = ComposerCircleButton(
      icon: Icons.arrow_back_ios_new_rounded,
      iconColor: theme.colorScheme.onSurface,
      size: ChatComposerStyle.headerSize,
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: () => Navigator.pop(context),
    );
    final header = DesktopLayout.enabled
        ? _buildDesktopHeader(
            theme,
            text,
            groupAsync,
            DesktopNav.showBackButton(context) ? backButton : null,
          )
        : Padding(
            padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top),
            child: ChatHeader(
              target: DetailTarget.group(widget.groupId),
              title: groupAsync.when(
                skipError: true,
                data: (group) => group.groupName,
                loading: () => text.t('loading'),
                error: (_, __) => text.t('tab_groups'),
              ),
              security: _securityIcon(text),
              subtitle: groupAsync.valueOrNull == null
                  ? null
                  : text.t('groups_people_count').replaceAll(
                      '{count}', '${groupAsync.value!.memberCount}'),
              avatar: switch (groupAsync.valueOrNull) {
                null => SkinAvatar(
                    seed: 'group-${widget.groupId}-',
                    label: '#',
                    size: TgChat.headerAvatar,
                    fontSize: 17,
                  ),
                // 与群组列表同一 seed，颜色一致
                final group => SkinAvatar(
                    seed: 'group-${group.id}-${group.groupName}',
                    label: group.groupName.isNotEmpty
                        ? group.groupName[0].toUpperCase()
                        : '#',
                    size: TgChat.headerAvatar,
                    fontSize: 17,
                    avatarUrl: group.avatar,
                  ),
              },
              onInfo: _openGroupInfo,
            ),
          );

    return Scaffold(
      // 电脑上透出整窗的背景
      backgroundColor: ChatWallpaper.isWindowWide(context)
          ? Colors.transparent
          : theme.extension<ChatBubbleMeta>()?.chatBackgroundColor,
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        // 没有 AppBar 后由这里决定状态栏文字颜色，避免浅色背景上出现白字。
        value: theme.brightness == Brightness.dark
            ? SystemUiOverlayStyle.light
            : SystemUiOverlayStyle.dark,
        child: ChatDropRegion(
          recipient: _recipientName,
          onFiles: sendLocalFiles,
          child: ChatWallpaper(
            child: Column(
              children: [
                Expanded(
                  child: Stack(
                    children: [
                      // 消息列表（点击此区域关闭键盘，不影响输入栏按钮）
                      Positioned.fill(
                        child: GestureDetector(
                          onTap: _dismissInputUi,
                          behavior: HitTestBehavior.opaque,
                          child: messagesAsync.when(
                            data: (allMessages) {
                              final messages = _visibleMessages(allMessages);
                              if (messages.isEmpty) {
                                return Padding(
                                  padding: EdgeInsets.only(top: topInset),
                                  child: EmptyState(
                                    icon: Icons.forum_rounded,
                                    title: text.t('no_messages'),
                                    subtitle: text.t('start_chatting'),
                                    footer: _buildE2eeNotice(text),
                                  ),
                                );
                              }

                              return ListView.builder(
                                controller: _scrollController,
                                // 触控板滚动也算拖动，桌面滚动时焦点要留在输入框
                                keyboardDismissBehavior: DesktopLayout.enabled
                                    ? ScrollViewKeyboardDismissBehavior.manual
                                    : ScrollViewKeyboardDismissBehavior.onDrag,
                                reverse: true,
                                padding:
                                    EdgeInsets.only(top: topInset + 8),
                                itemCount: messages.length + 1,
                                itemBuilder: (context, index) {
                                  // 群聊没有往前翻页，说明放在本机最早一条上面；首次同步最多 200 条，
                                  // 更早的不在本机，这里不一定是群的最早处
                                  if (index == messages.length) {
                                    return Padding(
                                      padding: const EdgeInsets.only(
                                          bottom: TgChat.bubbleGap),
                                      child: _buildE2eeNotice(text),
                                    );
                                  }
                                  final message = messages[index];
                                  // reverse 列表：index + 1 是更早的一条，index - 1 是更新的一条
                                  final older = index + 1 < messages.length
                                      ? messages[index + 1]
                                      : null;
                                  final newer =
                                      index > 0 ? messages[index - 1] : null;
                                  final bubble = _buildMessageBubble(
                                    message,
                                    memberAvatarMap,
                                    roles[message.fromUserId],
                                    (
                                      first: !_isSameRun(message, older),
                                      last: !_isSameRun(message, newer),
                                    ),
                                  );
                                  // 跨天时在这条上方插日期条
                                  if (older != null &&
                                      DateUtils.isSameDay(
                                          message.sentAt, older.sentAt)) {
                                    return bubble;
                                  }
                                  return Column(
                                    children: [
                                      ChatDateSeparator(
                                        date: message.sentAt,
                                        language: language,
                                        text: text,
                                      ),
                                      bubble,
                                    ],
                                  );
                                },
                              );
                            },
                            loading: () => Center(
                                child: CircularProgressIndicator(
                                    color: theme.colorScheme.onSurface)),
                            error: (error, stack) => Center(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  const Icon(Icons.error_outline, size: 48),
                                  const SizedBox(height: 16),
                                  Text('${text.t('load_failed')}: ${errorText(error)}'),
                                  const SizedBox(height: 16),
                                  ElevatedButton(
                                    onPressed: () => ref
                                        .read(
                                            groupMessagesProvider(widget.groupId)
                                                .notifier)
                                        .refresh(),
                                    child: Text(text.t('retry')),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: Column(
                          children: [
                            header,
                            if (showWaiting)
                              _buildNotice(
                                theme,
                                height: noticeRowHeight,
                                icon: Icons.person_add_alt,
                                label: text.t('group_pending_banner').replaceAll(
                                    '{count}', '${_waitingMembers.length}'),
                                onTap: _openPendingMembers,
                                highlight: true,
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                PendingPhotos(target: DetailTarget.group(widget.groupId)),

                // 输入框
                _buildInputArea(theme, text),

                // 表情 / 贴纸面板
                if (_showEmojiPicker)
                  ChatComposerStyle.panel(
                    context,
                    ExpressionPanel(
                      text: text,
                      onEmojiSelected: _onEmojiSelected,
                      onStickerSelected: _sendSticker,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 桌面顶栏：点头像和群名看群信息，右侧按钮出群菜单。
  Widget _buildDesktopHeader(ThemeData theme, AppText text,
      AsyncValue<Group> groupAsync, Widget? backButton) {
    final group = groupAsync.valueOrNull;
    final name =
        group?.groupName ?? text.t(groupAsync.hasError ? 'tab_groups' : 'loading');
    final header = ChatDesktopHeader(
      backButton: backButton,
      // 与群组列表同一 seed，颜色一致
      avatar: SkinAvatar(
        // 没加载出来时按空名字取色，各处一致
        seed: 'group-${widget.groupId}-${group?.groupName ?? ''}',
        label: group != null && name.isNotEmpty ? name[0].toUpperCase() : '#',
        size: TgMac.headerAvatar,
        fontSize: 14,
        avatarUrl: group?.avatar,
      ),
      title: name,
      security: _securityIcon(text),
      subtitle: group == null
          ? ''
          : text
              .t('groups_people_count')
              .replaceAll('{count}', '${group.memberCount}'),
      onTap: _openGroupInfo,
      actions: [
        ChatHeaderAction(
          icon: Icons.more_horiz_rounded,
          tooltip: MaterialLocalizations.of(context).showMenuTooltip,
          onPressed: (anchor) => _showGroupMenu(context, anchor: anchor),
        ),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top),
      child: header,
    );
  }

  /// 群名下面的一行小提示，高度固定，消息列表据此留白。
  Widget _buildNotice(
    ThemeData theme, {
    required double height,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool highlight = false,
  }) {
    final colors = TgChatColors.forTheme(theme);
    final color = highlight ? colors.glassAccent : colors.glassSecondary;
    return Container(
      height: height,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
      alignment: Alignment.center,
      child: ChatComposerStyle.clickable(GestureDetector(
        onTap: onTap,
        child: GlassSurface(
          radius: 14,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 13, color: color),
                  const SizedBox(width: 5),
                  Text(label, style: TextStyle(fontSize: 11.5, color: color)),
                ],
              ),
            ),
          ),
        ),
      )),
    );
  }

  void _showGroupSecurityDialog() {
    final text = _text;
    showDialog(
      context: context,
      routeSettings: OwnedRoute.of(context),
      builder: (dialogContext) => AlertDialog(
        title: Text(text.t('group_security_title')),
        contentPadding: dialogContentPadding,
        content: SingleChildScrollView(
          padding: dialogScrollPadding,
          child: Text([
            text.t('group_security_roster_body'),
            text.t('group_security_upgrade_body'),
          ].join('\n\n')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(text.t('close')),
          ),
        ],
      ),
    );
  }

  /// 要提示的群密钥问题，名字旁的图标和输入栏上方的说明共用。
  /// 重新领取期间沿用上一次的，有了结果才变。
  _GroupKeyIssue? get _shownKeyIssue {
    if (_groupKey != null) return null;
    // 群主的密钥只存在本机，服务器上不会有给他的包裹，不能让他「等群主确认」
    return _groupKeyIssue == _GroupKeyIssue.waiting && _isGroupOwner(ref)
        ? _GroupKeyIssue.unavailable
        : _groupKeyIssue;
  }

  static String _keyIssueKey(_GroupKeyIssue issue) => switch (issue) {
        _GroupKeyIssue.unavailable => 'group_key_unavailable',
        _GroupKeyIssue.waiting => 'group_key_waiting',
        _GroupKeyIssue.wrongIdentity => 'group_key_wrong_identity',
        _GroupKeyIssue.distributorChanged => 'group_key_distributor_changed',
        _GroupKeyIssue.distributorUntrusted => 'group_key_untrusted',
        _GroupKeyIssue.reused => 'group_key_reused_banner',
      };

  String _keyIssueText(_GroupKeyIssue issue, AppText text) => text
      .t(_keyIssueKey(issue))
      .replaceAll(
          '{name}', _memberName(_groupKeyOffer?.distributorUserId ?? 0));

  /// 群没有「验证」，平时是小锁；等群主确认不算风险，其他密钥问题显示警告。
  ChatSecurityIcon _securityIcon(AppText text) {
    final issue = _shownKeyIssue;
    return ChatSecurityIcon(
      issue == null || issue == _GroupKeyIssue.waiting
          ? ChatSecurity.locked
          : ChatSecurity.warning,
      label: issue == null
          ? text.t(_groupKey == null && _isLoadingGroupKeys
              ? 'group_key_loading'
              : 'sonar_chat_e2ee')
          : _keyIssueText(issue, text),
    );
  }

  Widget _buildE2eeNotice(AppText text) =>
      ChatE2eeNotice(text.t('group_e2ee_notice'), onTap: _openGroupInfo);

  /// 没有群密钥时的说明。点击：核对分发者，或重试领取。
  Widget _buildGroupKeyIssue(
      ThemeData theme, AppText text, _GroupKeyIssue shown) {
    final colors = TgChatColors.forTheme(theme);
    final color = shown == _GroupKeyIssue.waiting
        ? colors.glassSecondary
        : colors.glassError;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: GlassSurface(
        radius: 16,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: switch (shown) {
              _ when _isLoadingGroupKeys => null,
              // 解不开别人发给我的包裹时重试无用，不给点
              _GroupKeyIssue.wrongIdentity => null,
              _GroupKeyIssue.distributorChanged => _openDistributorSecurity,
              _GroupKeyIssue.distributorUntrusted => _askTrustDistributor,
              _GroupKeyIssue.reused => _resolveKeyConflict,
              _ => _loadGroupKey,
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                      shown == _GroupKeyIssue.waiting
                          ? Icons.hourglass_empty
                          : Icons.lock_outline,
                      size: 16,
                      color: color),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      _keyIssueText(shown, text),
                      style: TextStyle(color: color, fontSize: 13),
                    ),
                  ),
                  if (shown == _GroupKeyIssue.wrongIdentity && !_isGroupOwner(ref))
                    TextButton(
                      onPressed: _isRerequestingKey || _isLoadingGroupKeys
                          ? null
                          : _rerequestGroupKey,
                      child: Text(text.t('group_key_rerequest')),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool _isRerequestingKey = false;

  /// 重新申请群密钥。成功后服务器上没有给我的包裹了，重新领取会显示等待确认。
  Future<void> _rerequestGroupKey() async {
    setState(() => _isRerequestingKey = true);
    try {
      await GroupKeyDistributor(ref.read(groupServiceProvider))
          .rerequest(widget.groupId);
      if (mounted) await _loadGroupKey();
    } catch (e) {
      debugPrint('重新申请群密钥失败: $e');
      if (mounted) {
        showSnackBar(
            context,
            switch (e) {
              IdentityReadOnlyException() => e.toString(),
              GroupKeyRerequestException(
                code: GroupKeyRerequestException.codeTooFrequent
              ) =>
                _text.t('md_pair_too_frequent'),
              _ => _text.t('group_key_rerequest_failed'),
            });
      }
    } finally {
      if (mounted) setState(() => _isRerequestingKey = false);
    }
  }

  void _openDistributorSecurity() {
    final id = _changedDistributorId;
    if (id == null) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) =>
          ContactSecurityScreen(contactId: id, contactName: _memberName(id)),
    ));
  }

  /// 成员的显示名，不在名单里时用编号。
  String _memberName(int userId) {
    for (final m in ref.read(groupMembersProvider(widget.groupId)).valueOrNull ??
        const <GroupMember>[]) {
      if (m.userId == userId) return m.displayName;
    }
    return '$userId';
  }

  /// 群名，不在群列表里（例如已经退出）时用编号。
  /// 发送确认框里写的群名
  String get _recipientName =>
      ref.read(groupDetailProvider(widget.groupId)).valueOrNull?.groupName ??
      _groupName(widget.groupId);

  String _groupName(int groupId) {
    for (final g
        in ref.read(groupListProvider).valueOrNull ?? const <Group>[]) {
      if (g.id == groupId) return g.groupName;
    }
    return '$groupId';
  }

  /// 两个群的密钥相同：说明情况，用户同意后丢弃后来那个群的密钥并重新领取，
  /// 先有密钥的群恢复发送。后来的群已经退出、领取失败时，先有的群照样恢复。
  Future<void> _resolveKeyConflict() async {
    final conflict = _cryptoService.groupKeyConflictOf(widget.groupId);
    if (conflict == null) return _loadGroupKey();
    final text = _text;
    final confirmed = await showConfirmDialog(
      context,
      text.t('group_key_reused_title'),
      text
          .t('group_key_reused_body')
          .replaceAll('{later}', _groupName(conflict.later))
          .replaceAll('{earlier}', conflict.earlier.map(_groupName).join(' / ')),
      confirmText: text.t('group_key_reused_discard'),
      cancelText: text.t('cancel'),
    );
    if (confirmed != true || !mounted) return;
    final distributor = GroupKeyDistributor(ref.read(groupServiceProvider));
    await _cryptoService.discardLaterGroupKey(conflict.later);
    if (conflict.later != widget.groupId) {
      try {
        await distributor.receive(conflict.later);
      } on GroupKeyNeedsTrustException {
        if (mounted) markGroupKeyNeedsTrust(ref, conflict.later, true);
      } catch (e) {
        debugPrint('重新领取群密钥失败: group=${conflict.later}, err=$e');
      }
    }
    if (mounted) await _loadGroupKey();
  }

  /// 没有验证过、也没有主动联系过的人给了群密钥：问用户是否信任。同意时只用弹窗打开那一刻的 [offer]，
  /// 期间服务器换人、换钥都不影响；不同意就保持没有密钥，提示仍在，可以再点。
  Future<void> _askTrustDistributor() async {
    final offer = _groupKeyOffer;
    if (offer == null) return;
    final text = _text;
    final confirmed = await showConfirmDialog(
      context,
      text.t('group_key_trust_title'),
      text
          .t('group_key_trust_body')
          .replaceAll('{name}', _memberName(offer.distributorUserId))
          .replaceAll('{id}', '${offer.distributorUserId}'),
      confirmText: text.t('group_key_trust'),
      cancelText: text.t('group_key_trust_later'),
    );
    if (confirmed != true || !mounted) return;
    try {
      await GroupKeyDistributor(ref.read(groupServiceProvider))
          .acceptOffer(offer);
    } on IdentityKeyMismatchException {
      if (mounted) showSnackBar(context, text.t('group_key_trust_stale'));
    } catch (e) {
      if (mounted) showSnackBar(context, sendErrorText(e, text));
    }
    if (mounted) await _loadGroupKey();
  }

  void _endRecording() {
    setState(() => _isRecording = false);
    if (DesktopLayout.enabled) _focusNode.requestFocus();
  }

  /// 输入区域（与私聊同款）
  Widget _buildInputArea(ThemeData theme, AppText text) {
    if (_isRecording) {
      return VoiceRecordingPanel(
        onSend: (result) {
          _endRecording();
          _sendVoiceMessage(result);
        },
        onCancel: _endRecording,
      );
    }

    // 不铺整条底栏：按钮和输入框各自浮在聊天背景上（参照 Telegram）。
    return Padding(
      padding: ChatComposerStyle.padding,
      child: SafeArea(
        top: false,
        // 表情面板打开时，底部安全区由面板自己留
        bottom: !_showEmojiPicker,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_shownKeyIssue case final issue?)
              _buildGroupKeyIssue(theme, text, issue),
            if (_isUploading)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: LinearProgressIndicator(
                  value: _uploadProgress > 0 ? _uploadProgress : null,
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                // 附件（最左侧）
                ComposerCircleButton(
                  icon: Icons.attach_file_rounded,
                  angle: math.pi / 4,
                  onPressed: _isUploading ? null : _showAttachmentMenu,
                ),
                SizedBox(width: TgChat.inputGap),
                Expanded(
                  child: ChatComposerStyle.inputPill(
                    theme: theme,
                    controller: _messageController,
                    focusNode: _focusNode,
                    hintText: text.t('input_message_hint'),
                    showEmojiPicker: _showEmojiPicker,
                    onToggleEmoji: _toggleEmojiPicker,
                    onSubmitted: _sendMessage,
                    recipient: _recipientName,
                    onFiles: sendLocalFiles,
                  ),
                ),
                SizedBox(width: TgChat.inputGap),
                // 语音（最右侧），有文字时换成发送
                _buildSendOrVoiceButton(),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 输入框有文字时是发送按钮，没有时是语音按钮
  Widget _buildSendOrVoiceButton() {
    return ListenableBuilder(
      listenable: _messageController,
      builder: (context, _) {
        final hasText = _messageController.text.trim().isNotEmpty;
        if (hasText || _isSending || !DesktopCaps.voiceRecord) {
          return ComposerSendButton(
            isSending: _isSending && !hasText,
            onPressed: _sendMessage,
          );
        }
        return VoiceRecorderButton(
          onTap: () {
            if (_blockedFromSending()) return;
            setState(() => _isRecording = true);
          },
        );
      },
    );
  }

  // ============= 消息气泡 =============

  /// 头像底色与气泡内昵称颜色共用的取色种子（与好友列表 `userId-用户名` 同口径）。
  String _senderSeed(GroupMessage message) =>
      '${message.fromUserId}-${message.senderName}';

  /// 同一发送者、同一天的相邻消息归为一组（参照 Telegram）：
  /// 组内只在第一条显示昵称、最后一条显示头像。
  bool _isSameRun(GroupMessage a, GroupMessage? b) {
    if (b == null || a.isSystemNotice || b.isSystemNotice) return false;
    return a.fromUserId == b.fromUserId &&
        DateUtils.isSameDay(a.sentAt, b.sentAt);
  }

  Widget _buildMessageBubble(
    GroupMessage message,
    Map<int, String?> memberAvatarMap,
    GroupRole? role,
    BubbleRun run,
  ) {
    final theme = Theme.of(context);
    final text = _text;

    // 系统通知：居中显示一行提示文字
    if (message.isSystemNotice) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(
            24, TgChat.dateGap - TgChat.bubbleGap, 24, TgChat.dateGap),
        child: Center(
          child: ChatServicePill(formatGroupNotice(
              message.systemNotice!, ref.read(appLanguageProvider))),
        ),
      );
    }

    final isMe = message.fromUserId == AuthService().getCurrentUserId();
    final senderName = message.senderName;
    final isInlineText = !message.isRecalled &&
        _contentOf(message)?.unencrypted != true &&
        message.messageType != AppConfig.messageTypeImage &&
        message.messageType != AppConfig.messageTypeFile &&
        message.messageType != AppConfig.messageTypeAudio &&
        message.messageType != AppConfig.messageTypeSticker;
    final sender = isMe || !run.first
        ? null
        : ChatBubbleSender(
            name: senderName,
            // 取头像渐变的深色端再压暗一档，白底气泡上更易读
            color: Color.lerp(
                AppSkin.avatarGradientFromSeed(_senderSeed(message))[1],
                Colors.black,
                theme.brightness == Brightness.dark ? 0 : 0.15)!,
            tag: role == GroupRole.owner || role == GroupRole.admin
                ? RoleTag(
                    label: role!.displayName,
                    owner: role == GroupRole.owner,
                    height: 17,
                  )
                : null,
          );
    // 只显示别人的头像，在一串的最后一条旁边，其余留同宽空白对齐
    final avatarGap = TgChat.groupBubbleLeft -
        TgChat.groupAvatarLeft -
        TgChat.groupAvatar;

    return Padding(
      padding: EdgeInsets.fromLTRB(
          isMe ? TgChat.bubbleSide : TgChat.groupAvatarLeft,
          0,
          TgChat.bubbleSide,
          run.last ? TgChat.bubbleGap : TgChat.bubbleJoinedGap),
      child: Row(
        mainAxisAlignment:
            isMe ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!isMe) ...[
            if (run.last)
              SkinAvatar(
                seed: _senderSeed(message),
                label:
                    senderName.isNotEmpty ? senderName[0].toUpperCase() : 'U',
                size: TgChat.groupAvatar,
                avatarUrl: memberAvatarMap[message.fromUserId],
              )
            else
              const SizedBox(width: TgChat.groupAvatar),
            SizedBox(width: avatarGap),
          ],
          Flexible(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                  maxWidth: ChatComposerStyle.bubbleMaxWidth(context,
                      besideAvatar: !isMe)),
              child: Column(
                crossAxisAlignment:
                    isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                children: [
                  // 文字消息的名字在气泡里，其他类型的在气泡上面
                  if (sender != null && !isInlineText)
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                          TgChat.bubblePaddingX, 0, 0, 2),
                      child: IntrinsicWidth(child: sender),
                    ),
                  if (isInlineText)
                    _buildTextBubble(message, isMe, run, sender: sender)
                  else
                    _withDesktopMenu(message, isMe,
                        _buildBubbleContent(message, isMe, run, theme)),
                  for (final note in _notesOf(message))
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: ChatServicePill.note(text.t(note)),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 时间和勾（单勾 = 已发送，双勾 = 有人已读）。[count] 为 true 时前面写有几人已读。
  Widget _buildTime(GroupMessage message, bool isMe,
      {bool overlay = false, bool count = false}) {
    final read = message.readCount ?? 0;
    return ChatBubbleTime(
      time: DateFormat('HH:mm').format(message.sentAt),
      color: overlay
          ? Colors.white
          : chatBubbleColors(context, isMine: isMe).meta,
      read: isMe ? read > 0 : null,
      note: count && read > 0
          ? _text.t('group_read_count').replaceAll('{count}', '$read')
          : null,
    );
  }

  /// 消息菜单，长按和右键共用。[copyText] 只能传文字消息：附件的明文带着解密密钥。
  /// [anchor] 是桌面上点击的位置（全局坐标）。
  Future<void> _showMessageMenu(GroupMessage message, bool isMe,
      {String copyText = '',
      AttachmentPayload? attachment,
      Offset? anchor}) async {
    final canCopy = copyText.trim().isNotEmpty;
    if (!canCopy && attachment == null && isMe) return;
    _dismissInputUi();
    final action = await showAdaptiveSheet<String>(
      context: context,
      anchor: anchor,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (canCopy)
              ListTile(
                leading: const Icon(Icons.copy),
                title: Text(_text.t('copy')),
                onTap: () => Navigator.pop(ctx, 'copy'),
              ),
            if (attachment != null)
              ListTile(
                leading: const Icon(Icons.folder_open),
                title: Text(_text.t('desktop_reveal_in_finder')),
                onTap: () => Navigator.pop(ctx, 'reveal'),
              ),
            if (!isMe)
              ListTile(
                leading: const Icon(Icons.flag, color: Colors.red),
                title: Text(_text.t('report_message'),
                    style: const TextStyle(color: Colors.red)),
                onTap: () => Navigator.pop(ctx, 'report'),
              ),
          ],
        ),
      ),
    );
    if (action == 'copy') {
      await MessageClipboard.copy(copyText);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_text.t('copied_to_clipboard')),
          duration: const Duration(seconds: 1),
        ),
      );
    } else if (!mounted) {
      return;
    } else if (action == 'reveal') {
      await _revealAttachment(attachment!);
    } else if (action == 'report') {
      await _showReportDialog(
        reportedUserId: message.fromUserId,
        messageId: message.id,
      );
    }
  }

  /// 图片、文件、语音、贴纸：手机没有长按菜单，桌面加右键菜单。
  Widget _withDesktopMenu(GroupMessage message, bool isMe, Widget child) {
    if (!DesktopLayout.enabled || message.isRecalled) return child;
    final parsed = message.messageType == AppConfig.messageTypeFile ||
            message.messageType == AppConfig.messageTypeImage
        ? AttachmentPayload.parse(_contentOf(message)?.text)
        : null;
    final attachment = parsed != null && parsed.isTrusted ? parsed : null;
    void openMenu(Offset anchor) => _showMessageMenu(message, isMe,
        attachment: attachment, anchor: anchor);
    return GestureDetector(
      onLongPressStart: (details) => openMenu(details.globalPosition),
      onSecondaryTapUp: (details) => openMenu(details.globalPosition),
      child: child,
    );
  }

  /// 构建气泡内容（根据消息类型分发）
  Widget _buildBubbleContent(
      GroupMessage message, bool isMe, BubbleRun run, ThemeData theme) {
    if (message.isRecalled) {
      return _buildPlaceholderBubble(
          _text.t('group_message_recalled'), message, isMe, run);
    }

    // 不是加密格式：任何人（包括服务器）都能写，内容一概不显示
    if (_contentOf(message)?.unencrypted == true) {
      return _buildPlaceholderBubble(
          _text.t('msg_unencrypted'), message, isMe, run);
    }

    switch (message.messageType) {
      case AppConfig.messageTypeImage:
        return _buildImageBubble(message, isMe, run, theme);
      case AppConfig.messageTypeFile:
        return _buildFileBubble(message, isMe, run, theme);
      case AppConfig.messageTypeAudio:
        return _buildVoiceBubble(message, isMe, run);
      case AppConfig.messageTypeSticker:
        return _buildStickerBubble(message, isMe, run);
      default:
        return _buildTextBubble(message, isMe, run);
    }
  }

  /// 贴纸：不带气泡的大图，时间在右下角的半透明胶囊里（和图片一样）。
  /// 本机没有群密钥解不开时显示「[加密消息]」（和文字消息一致）；
  /// 解开了但不认识（比如新版本才有的组）时显示「[贴纸]」占位。
  Widget _buildStickerBubble(GroupMessage message, bool isMe, BubbleRun run) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(isMe, run);
    final sticker = StickerCodec.decode(content.text);
    if (sticker == null) {
      return _buildPlaceholderBubble(
          _text.t(content.text == null
              ? 'preview_encrypted_message'
              : 'preview_sticker'),
          message,
          isMe,
          run);
    }
    return Stack(children: [
      StickerImage(sticker: sticker, size: 140),
      ChatBubbleTimeOverlay(
          child: _buildTime(message, isMe, overlay: true, count: true)),
    ]);
  }

  /// 语音消息气泡
  Widget _buildVoiceBubble(GroupMessage message, bool isMe, BubbleRun run) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(isMe, run);
    final payload = AttachmentPayload.parse(content.text);
    if (payload == null) return _buildTextBubble(message, isMe, run);
    if (!payload.isTrusted) {
      return _buildPlaceholderBubble(
          _text.t('attachment_untrusted'), message, isMe, run);
    }
    final colors = chatBubbleColors(context, isMine: isMe);
    return ChatComposerStyle.clickable(VoiceMessageBubble(
      audioUrl: payload.url,
      duration: payload.duration,
      isMine: isMe,
      fileKey: payload.fileKey,
      fileIv: payload.fileIv,
      fileName: payload.name,
      decoration: chatBubbleDecoration(context, isMine: isMe, run: run),
      foregroundColor: colors.text,
      secondaryColor: colors.meta,
      // 最短的语音气泡放不下「N 人已读」和时间，缩小而不溢出
      footer: FittedBox(
          fit: BoxFit.scaleDown,
          child: _buildTime(message, isMe, count: true)),
    ));
  }

  /// 文本消息气泡。[sender] 是气泡内顶部按人着色的昵称（参照 Telegram）。
  Widget _buildTextBubble(GroupMessage message, bool isMe, BubbleRun run,
      {Widget? sender}) {
    final opened = _contentOf(message);
    // null = 密钥正在加载或还没解完，显示进度占位
    if (opened == null) return _buildLoadingBubble(isMe, run);
    // 本机没有能解开它的群密钥（换设备后的历史消息就是这样）、或核对不上时显示占位
    final content = opened.text ?? _text.t('preview_encrypted_message');
    final desktop = DesktopLayout.enabled;
    void openMenu([Offset? anchor]) =>
        _showMessageMenu(message, isMe, copyText: content, anchor: anchor);
    return GestureDetector(
      onLongPress: desktop ? null : openMenu,
      onLongPressStart:
          desktop ? (details) => openMenu(details.globalPosition) : null,
      onSecondaryTapUp:
          desktop ? (details) => openMenu(details.globalPosition) : null,
      child: ChatTextBubble(
        text: content,
        isMine: isMe,
        run: run,
        sender: sender,
        time: _buildTime(message, isMe),
      ),
    );
  }

  /// 图片消息气泡
  Widget _buildImageBubble(
      GroupMessage message, bool isMe, BubbleRun run, ThemeData theme) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(isMe, run);
    final payload = AttachmentPayload.parse(content.text);
    if (payload == null) return _buildTextBubble(message, isMe, run);
    if (!payload.isTrusted) {
      return _buildPlaceholderBubble(
          _text.t('attachment_untrusted'), message, isMe, run);
    }

    return ChatComposerStyle.clickable(GestureDetector(
      onTap: () => openChatImage(context,
          payload: payload, heroTag: 'grp_img_${message.id}'),
      child: ChatImageBubble(
        isMine: isMe,
        run: run,
        child: Stack(children: [
          ConstrainedBox(
            constraints: ChatComposerStyle.imageConstraints,
            child: Hero(
              tag: 'grp_img_${message.id}',
              child: EncryptedImage(
                imageUrl: payload.url,
                fileKey: payload.fileKey,
                fileIv: payload.fileIv,
                fit: BoxFit.cover,
                placeholder: (context, url) => Container(
                  width: 180,
                  height: 120,
                  color: theme.colorScheme.surfaceContainerHighest,
                  child: const Center(
                      child: CircularProgressIndicator(strokeWidth: 2)),
                ),
                errorWidget: (context, url, error) => Container(
                  width: 180,
                  height: 120,
                  color: theme.colorScheme.surfaceContainerHighest,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.broken_image,
                          color: theme.colorScheme.onSurfaceVariant),
                      const SizedBox(height: 4),
                      Text(_text.t('image_load_failed'),
                          style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ),
            ),
          ),
          ChatBubbleTimeOverlay(
              child: _buildTime(message, isMe, overlay: true, count: true)),
        ]),
      ),
    ));
  }

  /// 文件消息气泡
  Widget _buildFileBubble(
      GroupMessage message, bool isMe, BubbleRun run, ThemeData theme) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(isMe, run);
    final payload = AttachmentPayload.parse(content.text);
    if (payload == null) return _buildTextBubble(message, isMe, run);
    if (!payload.isTrusted) {
      return _buildPlaceholderBubble(
          _text.t('attachment_untrusted'), message, isMe, run);
    }
    final name =
        displayFileName(payload.name, fallback: _text.t('unknown_file'));
    // 和文字气泡、私聊的文件气泡同一套颜色
    final colors = chatBubbleColors(context, isMine: isMe);
    final foreground = colors.text, secondary = colors.meta;
    final tint = foreground;

    return ChatComposerStyle.clickable(GestureDetector(
      onTap: () {
        if (!_isDownloading) _downloadAndOpenFile(payload);
      },
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
        constraints: const BoxConstraints(maxWidth: 260),
        decoration: chatBubbleDecoration(context, isMine: isMe, run: run),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: tint.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(
                _getFileIcon(name),
                color: tint,
                size: 24,
              ),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    style: TextStyle(
                      color: foreground,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                    // 不截尾：名字已限长，截掉的会是真实后缀
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _formatFileSize(payload.size),
                    style: TextStyle(
                      color: secondary,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            _isDownloading
                ? SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: tint.withValues(alpha: 0.75),
                    ),
                  )
                : Icon(
                    Icons.download_rounded,
                    color: tint.withValues(alpha: 0.75),
                    size: 20,
                  ),
          ],
        ),
            const SizedBox(height: 3),
            _buildTime(message, isMe, count: true),
          ],
        ),
      ),
    ));
  }

  /// 密钥加载中的占位气泡
  Widget _buildLoadingBubble(bool isMe, BubbleRun run) {
    final color = chatBubbleColors(context, isMine: isMe).meta;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: chatBubbleDecoration(context, isMine: isMe, run: run),
      child: SizedBox(
        width: 60,
        height: 16,
        child: LinearProgressIndicator(
          borderRadius: BorderRadius.circular(4),
          color: color.withValues(alpha: 0.4),
          backgroundColor: color.withValues(alpha: 0.1),
        ),
      ),
    );
  }

  // ============= 举报 =============

  Future<void> _showReportDialog({
    required int reportedUserId,
    int? messageId,
  }) async {
    final theme = Theme.of(context);
    String? selectedReason;
    final descriptionController = TextEditingController();

    final result = await showDialog<bool>(
      context: context,
      routeSettings: OwnedRoute.of(context),
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(_text.t('report_user')),
          contentPadding: dialogContentPadding,
          content: SingleChildScrollView(
            padding: dialogScrollPadding,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_text.t('report_reason_label'),
                    style: theme.textTheme.bodyMedium),
                const SizedBox(height: 8),
                ...['spam', 'harassment', 'inappropriate', 'other'].map(
                  (reason) => RadioListTile<String>(
                    value: reason,
                    groupValue: selectedReason,
                    title: Text(_text.t('report_reason_$reason')),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    onChanged: (value) {
                      setDialogState(() => selectedReason = value);
                    },
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: descriptionController,
                  maxLines: 3,
                  maxLength: 500,
                  decoration: InputDecoration(
                    labelText: _text.t('report_description'),
                    hintText: _text.t('report_description_hint'),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(_text.t('cancel')),
            ),
            TextButton(
              onPressed: selectedReason == null
                  ? null
                  : () => Navigator.pop(dialogContext, true),
              child: Text(_text.t('report_submit')),
            ),
          ],
        ),
      ),
    );

    if (result == true && selectedReason != null && mounted) {
      try {
        await ReportService().submitReport(
          reportedUserId: reportedUserId,
          messageId: messageId,
          reason: selectedReason!,
          description: descriptionController.text,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(_text.t('report_submitted'))),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('${_text.t('report_failed')}: ${errorText(e)}')),
          );
        }
      }
    }
  }

  // ============= 群组管理菜单 =============

  bool _canEditGroup(WidgetRef ref) {
    final group = ref.read(groupDetailProvider(widget.groupId)).valueOrNull;
    if (group == null) return false;
    return group.myRole == GroupRole.owner || group.myRole == GroupRole.admin;
  }

  bool _isGroupOwner(WidgetRef ref) {
    final group = ref.read(groupDetailProvider(widget.groupId)).valueOrNull;
    if (group == null) return false;
    return group.myRole == GroupRole.owner;
  }

  /// 清除历史记录：只清自己这边，其他成员不受影响（参照 Telegram）
  Future<void> _confirmClearHistory(BuildContext screenContext) async {
    final confirmed = await showDialog<bool>(
      context: screenContext,
      routeSettings: OwnedRoute.of(screenContext),
      builder: (dlgContext) => AlertDialog(
        title: Text(_text.t('group_clear_history')),
        content: Text(_text.t('group_clear_history_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgContext, false),
            child: Text(_text.t('cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(dlgContext, true),
            child: Text(_text.t('group_clear_history_action')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    // 要等服务端返回最新一条消息（最多 8 秒），期间挡住界面，避免用户以为没点上又点一次或中途离开
    final closeLoading =
        showLoadingDialog(screenContext, message: _text.t('group_clear_history'));
    try {
      await ref
          .read(groupMessagesProvider(widget.groupId).notifier)
          .clearHistory();
      closeLoading();
      if (!mounted) return;
      showSnackBar(screenContext, _text.t('group_history_cleared'));
    } catch (e) {
      debugPrint('清除群聊历史失败: $e');
      closeLoading();
      if (!mounted) return;
      showSnackBar(screenContext, _text.t('operation_failed'));
    }
  }

  Future<void> _confirmDissolveGroup(BuildContext screenContext) async {
    final confirmed = await showDialog<bool>(
      context: screenContext,
      routeSettings: OwnedRoute.of(screenContext),
      builder: (dlgContext) => AlertDialog(
        title: Text(_text.t('group_dissolve')),
        content: Text(_text.t('group_dissolve_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgContext, false),
            child: Text(_text.t('cancel')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(dlgContext, true),
            child: Text(_text.t('group_dissolve')),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    _isDissolving = true;
    final closeLoading =
        showLoadingDialog(screenContext, message: _text.t('group_dissolving'));
    try {
      await _groupService.dissolveGroup(widget.groupId);
      closeLoading();
      _container.invalidate(groupListProvider);
      if (mounted) {
        showSnackBar(screenContext, _text.t('group_dissolved_success'));
        _closePage();
      }
    } catch (e) {
      _isDissolving = false;
      closeLoading();
      if (mounted) {
        showErrorDialog(
            screenContext, _text.t('group_dissolve_failed'), e.toString());
      }
    }
  }

  Future<void> _pickAndSetGroupAvatar(BuildContext screenContext) async {
    final picker = ImagePicker();
    final picked = await picker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 800,
      imageQuality: 85,
    );
    if (picked == null || !mounted) return;

    final closeLoading =
        showLoadingDialog(screenContext, message: _text.t('uploading_avatar'));
    try {
      final avatarUrl =
          await _groupService.uploadGroupAvatar(widget.groupId, picked);
      await _groupService
          .updateGroup(groupId: widget.groupId, avatar: avatarUrl);
      closeLoading();
      if (mounted) {
        ref.invalidate(groupDetailProvider(widget.groupId));
        ref.read(groupListProvider.notifier).refresh();
        showSnackBar(screenContext, _text.t('group_avatar_updated'));
      }
    } catch (e) {
      closeLoading();
      if (mounted) {
        showErrorDialog(
            screenContext, _text.t('group_avatar_upload_failed'), e.toString());
      }
    }
  }

  /// 群资料页。清除历史、退群、解散要先回到群聊页再确认，关掉的才是本页。
  void _openGroupInfo() {
    _dismissInputUi();
    VoidCallback here(VoidCallback action) => () {
          if (mounted) action();
        };
    VoidCallback back(VoidCallback action) => () {
          if (!mounted) return;
          _popToThisPage();
          action();
        };
    final route = MaterialPageRoute<void>(
      settings: OwnedRoute.of(context),
      builder: (_) => GroupInfoScreen(
        groupId: widget.groupId,
        canReviewPending: _hasGroupKey,
        onInvite: here(_openInvite),
        onPending: here(_openPendingMembers),
        onSecurity: here(_showGroupSecurityDialog),
        onEdit: here(() => _showEditGroupDialog(context)),
        onAvatar: here(() => _pickAndSetGroupAvatar(context)),
        onClearHistory: back(() => _confirmClearHistory(context)),
        onLeave: back(() => _confirmLeaveGroup(context)),
        onDissolve: back(() => _confirmDissolveGroup(context)),
        onKick: (page, member) {
          if (mounted) _confirmKickMember(context, page, member);
        },
      ),
    );
    Navigator.of(context).push(route);
  }

  void _openInvite() => Navigator.push(
        context,
        MaterialPageRoute<void>(
      settings: OwnedRoute.of(context),
      builder: (_) => InviteFriendsScreen(groupId: widget.groupId),
        ),
      );

  void _showEditGroupDialog(BuildContext screenContext) {
    final group = ref.read(groupDetailProvider(widget.groupId)).valueOrNull;
    if (group == null) return;
    final nameController = TextEditingController(text: group.groupName);
    final descController = TextEditingController(text: group.description ?? '');

    showDialog(
      context: screenContext,
      routeSettings: OwnedRoute.of(screenContext),
      builder: (ctx) => AlertDialog(
        title: Text(_text.t('group_edit_info')),
        contentPadding: dialogContentPadding,
        content: SingleChildScrollView(
          padding: dialogScrollPadding,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: InputDecoration(
                  labelText: _text.t('group_name_hint'),
                  border: const OutlineInputBorder(),
                ),
                textCapitalization: TextCapitalization.none,
                autofocus: true,
              ),
              const SizedBox(height: 16),
              TextField(
                controller: descController,
                decoration: InputDecoration(
                  labelText: _text.t('group_description_hint'),
                  border: const OutlineInputBorder(),
                ),
                maxLines: 3,
                textCapitalization: TextCapitalization.none,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(_text.t('cancel')),
          ),
          FilledButton(
            onPressed: () async {
              final name = nameController.text.trim();
              final desc = descController.text.trim();
              if (name.isEmpty) {
                showSnackBar(ctx, _text.t('group_name_hint'));
                return;
              }
              Navigator.pop(ctx);
              final closeLoading =
                  showLoadingDialog(screenContext, message: _text.t('saving'));
              try {
                await _groupService.updateGroup(
                  groupId: widget.groupId,
                  groupName: name,
                  description: desc.isEmpty ? null : desc,
                );
                closeLoading();
                if (mounted) {
                  ref.invalidate(groupDetailProvider(widget.groupId));
                  ref.read(groupListProvider.notifier).refresh();
                  showSnackBar(screenContext, _text.t('group_info_updated'));
                }
              } catch (e) {
                closeLoading();
                if (mounted) {
                  showErrorDialog(screenContext,
                      _text.t('group_info_update_failed'), e.toString());
                }
              }
            },
            child: Text(_text.t('save')),
          ),
        ],
      ),
    );
  }

  /// 桌面顶栏右侧「…」的菜单，[anchor] 是按钮的位置（全局坐标）。
  void _showGroupMenu(BuildContext screenContext, {Offset? anchor}) {
    _dismissInputUi();
    showAdaptiveSheet(
      context: screenContext,
      anchor: anchor,
      builder: (sheetContext) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            leading: const Icon(Icons.info),
            title: Text(_text.t('group_info')),
            onTap: () {
              Navigator.pop(sheetContext);
              _openGroupInfo();
            },
          ),
          ListTile(
            leading: const Icon(Icons.person_add),
            title: Text(_text.t('group_invite')),
            onTap: () {
              Navigator.pop(sheetContext);
              _openInvite();
            },
          ),
          if (_groupKey != null)
            ListTile(
              leading: const Icon(Icons.how_to_reg_outlined),
              title: Text(_text.t('group_pending_title')),
              onTap: () {
                Navigator.pop(sheetContext);
                _openPendingMembers();
              },
            ),
          ListTile(
            leading: const Icon(Icons.shield_outlined),
            title: Text(_text.t('group_security_title')),
            onTap: () {
              Navigator.pop(sheetContext);
              _showGroupSecurityDialog();
            },
          ),
          ListTile(
            leading: const Icon(Icons.cleaning_services_outlined),
            title: Text(_text.t('group_clear_history')),
            onTap: () {
              Navigator.pop(sheetContext);
              _confirmClearHistory(screenContext);
            },
          ),
          const Divider(),
          if (_isGroupOwner(ref))
            ListTile(
              leading: const Icon(Icons.delete_forever, color: Colors.red),
              title: Text(_text.t('group_dissolve'),
                  style: const TextStyle(color: Colors.red)),
              onTap: () async {
                Navigator.pop(sheetContext);
                _confirmDissolveGroup(screenContext);
              },
            )
          else
            ListTile(
              leading: const Icon(Icons.exit_to_app, color: Colors.red),
              title: Text(_text.t('group_leave'),
                  style: const TextStyle(color: Colors.red)),
              onTap: () {
                Navigator.pop(sheetContext);
                _confirmLeaveGroup(screenContext);
              },
            ),
        ],
      ),
    );
  }

  Future<void> _confirmLeaveGroup(BuildContext screenContext) async {
    final confirmed = await showDialog<bool>(
      context: screenContext,
      routeSettings: OwnedRoute.of(screenContext),
      builder: (dlgContext) => AlertDialog(
        title: Text(_text.t('group_leave')),
        content: Text(_text.t('group_leave_confirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgContext, false),
            child: Text(_text.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dlgContext, true),
            child: Text(_text.t('group_leave')),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      final closeLoading =
          showLoadingDialog(screenContext, message: _text.t('group_leaving'));
      try {
        await ref
            .read(groupListProvider.notifier)
            .leaveGroup(widget.groupId);
        closeLoading();
        if (mounted) {
          showSnackBar(screenContext, _text.t('group_left_success'));
          _closePage();
        }
      } catch (e) {
        closeLoading();
        if (mounted) {
          showErrorDialog(screenContext,
              _text.t('group_leave_failed'), e.toString());
        }
      }
    }
  }

  Future<void> _confirmKickMember(
    BuildContext screenContext,
    BuildContext sheetContext,
    GroupMember member,
  ) async {
    final confirmed = await showDialog<bool>(
      context: sheetContext,
      routeSettings: OwnedRoute.of(sheetContext),
      builder: (dialogContext) => AlertDialog(
        title: Text(_text.t('kick_member')),
        content: Text(
          _text
              .t('kick_member_confirm')
              .replaceAll('{name}', member.displayName),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(_text.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: Text(_text.t('confirm')),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      await _groupService.removeMember(
        groupId: widget.groupId,
        userId: member.userId,
      );
      // 等待时可能已经离开资料页或群聊页，不能用页面的 ref
      _container.invalidate(groupMembersProvider(widget.groupId));
      _container.invalidate(groupDetailProvider(widget.groupId));
      _sync.requestGroupList();
      if (screenContext.mounted) {
        showSnackBar(
          screenContext,
          _text
              .t('kick_member_success')
              .replaceAll('{name}', member.displayName),
        );
      }
    } catch (e) {
      if (screenContext.mounted) {
        showSnackBar(screenContext, _text.t('kick_member_failed'));
      }
    }
  }
}

// ============= 附件选项组件 =============

class _AttachmentOption extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _AttachmentOption({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ChatComposerStyle.clickable(GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(icon, color: color, size: 28),
          ),
          const SizedBox(height: 8),
          Text(label, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    ));
  }
}
