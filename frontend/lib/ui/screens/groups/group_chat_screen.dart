import 'dart:async';
import 'dart:convert';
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
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart'
    show messageServiceProvider, syncCoordinatorProvider;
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
import '../../desktop/desktop_side_padding.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../chat/chat_screen.dart' show openChatImage, revealAttachment;
import '../../../services/audio_service.dart';
import '../../../services/attachment_service.dart';
import '../../../services/message_id_ledger.dart';
import '../chat/widgets/encrypted_image.dart';
import '../chat/widgets/chat_composer.dart';
import '../chat/widgets/composer_sending.dart';
import '../chat/widgets/expression_panel.dart';
import '../chat/widgets/chat_date_separator.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../chat/widgets/voice_recorder_button.dart';
import '../chat/widgets/voice_message_bubble.dart';
import '../../widgets/empty_state.dart';
import '../security/contact_security_screen.dart';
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
  late final _draft = ComposerDraft(_messageController);
  final ScrollController _scrollController = ScrollController();
  final SignalProtocolService _cryptoService = SignalProtocolService();
  final ImagePicker _imagePicker = ImagePicker();
  final FocusNode _focusNode = FocusNode();
  StreamSubscription<WsMessage>? _wsSubscription;

  // dispose 里不能再用 ref，先取出来
  late final GroupService _groupService;
  late final MessageService _messageService;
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
    if (DesktopLayout.enabled) _focusNode.requestFocus();
    DesktopCommands.focusComposer.addListener(_focusComposer);
    _activeOwner = this;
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
      builder: (_) => PendingMembersScreen(groupId: widget.groupId),
    ));
    if (mounted) _recheckWaitingMembers();
  }

  late final _reads = ReadReporter(_reportRead);

  /// 不能同步（只读、已登出）时不上报。
  Future<void> _reportRead() async {
    _reads.cancel();
    // 桌面窗口不在前台时来的已经计了未读
    if (mounted && DesktopLayout.enabled) {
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

  /// 解析系统通知文本：支持 JSON 结构化格式（后端持久化）和纯文本（WS 实时）
  String _formatSystemNotice(String raw) {
    if (!raw.startsWith('{')) return raw;
    try {
      final Map<String, dynamic> data = jsonDecode(raw);
      final action = data['action']?.toString() ?? '';
      switch (action) {
        case 'joined':
          final name = data['name']?.toString() ?? '?';
          return _text.t('group_notice_joined').replaceAll('{name}', name);
        case 'invited':
          final names = data['names'];
          final lang = ref.read(appLanguageProvider);
          final separator = lang == AppLanguage.zh ? '、' : ', ';
          final nameStr = names is List
              ? names.map((e) => e.toString()).join(separator)
              : names?.toString() ?? '?';
          final inviter = data['inviter']?.toString() ?? '?';
          return _text
              .t('group_notice_invited')
              .replaceAll('{name}', nameStr)
              .replaceAll('{inviter}', inviter);
        case 'left':
          final name = data['name']?.toString() ?? '?';
          return _text.t('group_notice_left').replaceAll('{name}', name);
        case 'kicked':
          final name = data['name']?.toString() ?? '?';
          final op = data['operator']?.toString() ?? _text.t('group_admin');
          return _text
              .t('group_notice_kicked')
              .replaceAll('{name}', name)
              .replaceAll('{operator}', op);
        default:
          return raw;
      }
    } catch (_) {
      return raw;
    }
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
    _draft.dispose();
    _messageController.dispose();
    _scrollController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 关掉本页。桌面上先收起盖在上面的成员页等，否则关掉的是它们。
  void _closePage() {
    if (DesktopLayout.enabled) _popToThisPage();
    Navigator.pop(context);
  }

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
      final uploadResult = await _messageService.uploadEncryptedFile(
        imageFile,
        onSendProgress: (sent, total) {
          if (mounted && total > 0)
            setState(() => _uploadProgress = sent / total);
        },
      );
      final payload = jsonEncode({
        'url': uploadResult['url'],
        'name': uploadResult['name'],
        'size': uploadResult['size'],
        'file_key': uploadResult['file_key'],
        'file_iv': uploadResult['file_iv'],
      });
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
      final uploadResult = await _messageService.uploadEncryptedFile(
        file,
        onSendProgress: (sent, total) {
          if (mounted && total > 0)
            setState(() => _uploadProgress = sent / total);
        },
      );
      final payload = jsonEncode({
        'url': uploadResult['url'],
        'name': uploadResult['name'],
        'size': uploadResult['size'],
        'file_key': uploadResult['file_key'],
        'file_iv': uploadResult['file_iv'],
      });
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
  Widget _buildPlaceholderBubble(String text, ThemeData theme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Text(text,
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
    );
  }

  String _formatTime(DateTime dateTime, AppLanguage language, AppText text) {
    final now = DateTime.now();
    final diff = now.difference(dateTime);
    final timeStr = DateFormat('HH:mm').format(dateTime);
    final locale = switch (language) {
      AppLanguage.zh => 'zh_CN',
      AppLanguage.ja => 'ja_JP',
      AppLanguage.en => 'en_US',
    };

    if (diff.inDays == 0) {
      return timeStr;
    } else if (diff.inDays == 1) {
      return '${text.t('yesterday')} $timeStr';
    } else if (diff.inDays < 7) {
      final weekday = DateFormat('EEEE', locale).format(dateTime);
      return '$weekday $timeStr';
    } else {
      return DateFormat('MM-dd HH:mm').format(dateTime);
    }
  }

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
    // 出错时 .value 会抛异常
    for (final m in membersAsync.valueOrNull ?? const <GroupMember>[]) {
      memberAvatarMap[m.userId] = (m.avatar != null && m.avatar!.isNotEmpty)
          ? AppConfig.resolveFileUrl(m.avatar!)
          : null;
    }
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);

    // 参照 Telegram（iOS 26）：不铺整条顶栏，圆形返回键、群名胶囊、群头像都以玻璃底浮在消息上；
    // 点群名看群信息，点群头像出群菜单。消息可以滚到顶栏下面，所以列表顶部要留出顶栏高度。
    const headerRowHeight = 52.0;
    const noticeRowHeight = 32.0;
    // 只提示群主和管理员；其他成员从群菜单的「待确认成员」进
    final showWaiting = _waitingMembers.isNotEmpty && _canEditGroup(ref);
    final topInset = MediaQuery.paddingOf(context).top +
        headerRowHeight +
        (showWaiting ? noticeRowHeight : 0);
    final backButton = ComposerCircleButton(
      icon: Icons.arrow_back_ios_new_rounded,
      iconColor: theme.colorScheme.onSurface,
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
            padding:
                EdgeInsets.fromLTRB(10, MediaQuery.paddingOf(context).top + 4, 10, 4),
            child: Row(
              children: [
                backButton,
                const SizedBox(width: 10),
                Expanded(
                  child: Center(
                    child: GestureDetector(
                      onTap: groupAsync.hasValue
                          ? () => _showGroupInfoDialog(context)
                          : null,
                      child: GlassSurface(
                        radius: ChatComposerStyle.buttonSize / 2,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 150,
                            minHeight: ChatComposerStyle.buttonSize,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 22),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  groupAsync.when(
                                    skipError: true,
                                    data: (group) => group.groupName,
                                    loading: () => text.t('loading'),
                                    error: (_, __) => text.t('tab_groups'),
                                  ),
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    color: theme.colorScheme.onSurface,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (groupAsync.valueOrNull != null)
                                  Text(
                                    text.t('groups_people_count').replaceAll(
                                        '{count}',
                                        groupAsync.value!.memberCount.toString()),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                GestureDetector(
                  onTap: () => _showGroupMenu(context),
                  behavior: HitTestBehavior.opaque,
                  child: Builder(builder: (context) {
                    final group = groupAsync.valueOrNull;
                    if (group == null) {
                      return const SizedBox(width: ChatComposerStyle.buttonSize);
                    }
                    // 与群组列表同一 seed，颜色一致
                    return DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        boxShadow: ChatComposerStyle.shadow(theme),
                      ),
                      child: SkinAvatar(
                        seed: 'group-${group.id}-${group.groupName}',
                        label: group.groupName.isNotEmpty
                            ? group.groupName[0].toUpperCase()
                            : '#',
                        size: ChatComposerStyle.buttonSize,
                        fontSize: 17,
                        avatarUrl: group.avatar,
                      ),
                    );
                  }),
                ),
              ],
            ),
          );

    return Scaffold(
      backgroundColor: theme.extension<ChatBubbleMeta>()?.chatBackgroundColor,
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        // 没有 AppBar 后由这里决定状态栏文字颜色，避免浅色背景上出现白字。
        value: theme.brightness == Brightness.dark
            ? SystemUiOverlayStyle.light
            : SystemUiOverlayStyle.dark,
        child: ChatDropRegion(
          recipient: _recipientName,
          onFiles: sendLocalFiles,
          child: AppSkin.background(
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
                                    EdgeInsets.fromLTRB(16, topInset + 8, 16, 16) +
                                        _sideInset,
                                itemCount: messages.length,
                                itemBuilder: (context, index) {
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
                                    isRunStart: !_isSameRun(message, older),
                                    isRunEnd: !_isSameRun(message, newer),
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
                            loading: () =>
                                const Center(child: CircularProgressIndicator()),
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
                            Padding(padding: _sideInset, child: header),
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
    return ChatDesktopHeader(
      backButton: backButton,
      // 与群组列表同一 seed，颜色一致
      avatar: SkinAvatar(
        seed: 'group-${widget.groupId}-$name',
        label: group != null && name.isNotEmpty ? name[0].toUpperCase() : '#',
        size: ChatComposerStyle.buttonSize,
        fontSize: 17,
        avatarUrl: group?.avatar,
      ),
      title: name,
      subtitle: group == null
          ? ''
          : text
              .t('groups_people_count')
              .replaceAll('{count}', '${group.memberCount}'),
      onTap: group == null ? null : () => _showGroupInfoDialog(context),
      actions: [
        Builder(
          builder: (button) => ComposerCircleButton(
            icon: Icons.more_horiz_rounded,
            iconColor: theme.colorScheme.onSurface,
            tooltip: MaterialLocalizations.of(context).showMenuTooltip,
            onPressed: () {
              final box = button.findRenderObject()! as RenderBox;
              _showGroupMenu(context,
                  anchor: box.localToGlobal(
                      box.size.bottomRight(const Offset(0, 6))));
            },
          ),
        ),
      ],
    );
  }

  /// 桌面右栏很宽时，消息、顶栏、输入栏收在中间一列。手机为 0。
  EdgeInsets get _sideInset => EdgeInsets.symmetric(
      horizontal: ChatComposerStyle.sideInset(context));

  /// 能不经邀请自行加入：公开群可以凭群号，有邀请码的群可以凭码。
  bool _isSelfJoinable(Group? group) =>
      group != null &&
      (!group.isPrivate || (group.inviteCode?.isNotEmpty ?? false));

  /// 群名下面的一行小提示，高度固定，消息列表据此留白。
  Widget _buildNotice(
    ThemeData theme, {
    required double height,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool highlight = false,
  }) {
    final color = highlight
        ? theme.colorScheme.primary
        : theme.colorScheme.onSurfaceVariant;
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
    final group = ref.read(groupDetailProvider(widget.groupId)).valueOrNull;
    final text = _text;
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(text.t('group_security_title')),
        content: SingleChildScrollView(
          child: Text([
            if (_isSelfJoinable(group)) text.t('group_security_roster_body'),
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

  /// 没有群密钥时的说明。点击：核对分发者，或重试领取。
  Widget _buildGroupKeyIssue(
      ThemeData theme, AppText text, _GroupKeyIssue issue) {
    // 群主的密钥只存在本机，服务器上不会有给他的包裹，不能让他「等群主确认」
    final shown = issue == _GroupKeyIssue.waiting && _isGroupOwner(ref)
        ? _GroupKeyIssue.unavailable
        : issue;
    final color = shown == _GroupKeyIssue.waiting
        ? theme.colorScheme.onSurfaceVariant
        : theme.colorScheme.error;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        onTap: switch (shown) {
          // 解不开别人发给我的包裹时重试无用，不给点
          _GroupKeyIssue.wrongIdentity => null,
          _GroupKeyIssue.distributorChanged => _openDistributorSecurity,
          _GroupKeyIssue.distributorUntrusted => _askTrustDistributor,
          _GroupKeyIssue.reused => _resolveKeyConflict,
          _ => _loadGroupKey,
        },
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
                text.t(switch (shown) {
                  _GroupKeyIssue.unavailable => 'group_key_unavailable',
                  _GroupKeyIssue.waiting => 'group_key_waiting',
                  _GroupKeyIssue.wrongIdentity => 'group_key_wrong_identity',
                  _GroupKeyIssue.distributorChanged =>
                    'group_key_distributor_changed',
                  _GroupKeyIssue.distributorUntrusted => 'group_key_untrusted',
                  _GroupKeyIssue.reused => 'group_key_reused_banner',
                }).replaceAll('{name}',
                    _memberName(_groupKeyOffer?.distributorUserId ?? 0)),
                style: TextStyle(color: color, fontSize: 13),
              ),
            ),
            if (shown == _GroupKeyIssue.wrongIdentity && !_isGroupOwner(ref))
              TextButton(
                onPressed: _isRerequestingKey ? null : _rerequestGroupKey,
                child: Text(text.t('group_key_rerequest')),
              ),
          ],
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
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 8) + _sideInset,
      child: SafeArea(
        top: false,
        // 表情面板打开时，底部安全区由面板自己留
        bottom: !_showEmojiPicker,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_groupKeyIssue != null &&
                _groupKey == null &&
                !_isLoadingGroupKeys)
              _buildGroupKeyIssue(theme, text, _groupKeyIssue!),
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
                // 语音录制按钮（最左侧）
                if (DesktopCaps.voiceRecord) ...[
                  VoiceRecorderButton(
                    onTap: () {
                      if (_blockedFromSending()) return;
                      setState(() => _isRecording = true);
                    },
                  ),
                  const SizedBox(width: 8),
                ],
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
                    showEmojiButton: false,
                  ),
                ),
                const SizedBox(width: 8),
                // 表情 / 键盘切换
                ComposerCircleButton(
                  icon: _showEmojiPicker
                      ? Icons.keyboard
                      : Icons.emoji_emotions_outlined,
                  onPressed: _toggleEmojiPicker,
                ),
                const SizedBox(width: 8),
                // 发送按钮 / 「+」附件菜单
                _buildSendOrMoreButton(theme),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 根据输入框内容切换发送按钮 / 「+」附件菜单按钮
  Widget _buildSendOrMoreButton(ThemeData theme) {
    return ListenableBuilder(
      listenable: _messageController,
      builder: (context, _) {
        final hasText = _messageController.text.trim().isNotEmpty;

        if (hasText || _isSending) {
          return ComposerSendButton(
            isSending: _isSending && !hasText,
            onPressed: _sendMessage,
          );
        }

        // 无文字时显示「+」：拍照、相册、文件
        return ComposerCircleButton(
          icon: Icons.add_rounded,
          onPressed: _isUploading ? null : _showAttachmentMenu,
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
    Map<int, String?> memberAvatarMap, {
    required bool isRunStart,
    required bool isRunEnd,
  }) {
    final theme = Theme.of(context);
    final text = _text;
    final language = ref.read(appLanguageProvider);

    // 系统通知：居中显示一行提示文字
    if (message.isSystemNotice) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest
                  .withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              _formatSystemNotice(message.systemNotice!),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    final currentUserId = AuthService().getCurrentUserId();
    final isMe = message.fromUserId == currentUserId;
    final senderName = message.senderName;
    final avatarLetter =
        senderName.isNotEmpty ? senderName[0].toUpperCase() : 'U';
    final senderAvatarUrl = memberAvatarMap[message.fromUserId];
    final isInlineText = !message.isRecalled &&
        _contentOf(message)?.unencrypted != true &&
        message.messageType != AppConfig.messageTypeImage &&
        message.messageType != AppConfig.messageTypeFile &&
        message.messageType != AppConfig.messageTypeAudio &&
        message.messageType != AppConfig.messageTypeSticker;

    return Padding(
      padding: EdgeInsets.only(bottom: isRunEnd ? 12 : 4),
      child: Row(
        mainAxisAlignment:
            isMe ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          // 只显示别人的头像；自己的不显示。组内非最后一条留同宽空白保持对齐。
          if (!isMe) ...[
            if (isRunEnd)
              SkinAvatar(
                seed: _senderSeed(message),
                label: avatarLetter,
                size: 32,
                avatarUrl: senderAvatarUrl,
              )
            else
              const SizedBox(width: 32),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Column(
              crossAxisAlignment:
                  isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
              children: [
                if (!isMe && isRunStart && !isInlineText)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      senderName,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                // 文字消息参照 Telegram：昵称在气泡内顶部、时间和勾在气泡内右下角
                if (isInlineText)
                  ConstrainedBox(
                    constraints: DesktopLayout.enabled
                        ? BoxConstraints(
                            maxWidth: ChatComposerStyle.bubbleMaxWidth(context))
                        : const BoxConstraints(),
                    child: _buildTextBubble(
                      message,
                      isMe,
                      theme,
                      senderName: (!isMe && isRunStart) ? senderName : null,
                      meta: _buildInlineMeta(message, isMe, theme),
                    ),
                  )
                else
                  _withDesktopMenu(
                      message, isMe, _buildBubbleContent(message, isMe, theme)),
                for (final note in _notesOf(message))
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 3, 6, 0),
                    child: Text(
                      text.t(note),
                      style: TextStyle(
                          fontSize: 11,
                          color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ),
                if (!isInlineText) ...[
                  const SizedBox(height: 4),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _formatTime(message.sentAt, language, text),
                        style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            fontSize: 11),
                      ),
                      if (isMe) ...[
                        const SizedBox(width: 4),
                        Icon(
                          (message.readCount != null && message.readCount! > 0)
                              ? Icons.done_all
                              : Icons.done,
                          size: 14,
                          color: (message.readCount != null &&
                                  message.readCount! > 0)
                              ? theme.colorScheme.secondary
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                      ],
                      if (message.readCount != null &&
                          message.readCount! > 0) ...[
                        const SizedBox(width: 4),
                        Text(
                            text
                                .t('group_read_count')
                                .replaceAll('{count}', '${message.readCount}'),
                            style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.secondary,
                                fontSize: 11)),
                      ],
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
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
                leading: const Icon(Icons.flag, color: Colors.orange),
                title: Text(_text.t('report_message')),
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
  Widget _buildBubbleContent(GroupMessage message, bool isMe, ThemeData theme) {
    if (message.isRecalled) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color:
              theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Text(_text.t('group_message_recalled'),
            style: theme.textTheme.bodyMedium?.copyWith(
                fontStyle: FontStyle.italic,
                color: theme.colorScheme.onSurfaceVariant)),
      );
    }

    // 不是加密格式：任何人（包括服务器）都能写，内容一概不显示
    if (_contentOf(message)?.unencrypted == true) {
      return _buildPlaceholderBubble(_text.t('msg_unencrypted'), theme);
    }

    switch (message.messageType) {
      case AppConfig.messageTypeImage:
        return _buildImageBubble(message, isMe, theme);
      case AppConfig.messageTypeFile:
        return _buildFileBubble(message, isMe, theme);
      case AppConfig.messageTypeAudio:
        return _buildVoiceBubble(message, isMe, theme);
      case AppConfig.messageTypeSticker:
        return _buildStickerBubble(message, theme);
      default:
        return _buildTextBubble(message, isMe, theme);
    }
  }

  /// 贴纸：不带气泡的大图（昵称在上、时间在下，和图片一样）。
  /// 本机没有群密钥解不开时显示「[加密消息]」（和文字消息一致）；
  /// 解开了但不认识（比如新版本才有的组）时显示「[贴纸]」占位。
  Widget _buildStickerBubble(GroupMessage message, ThemeData theme) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(theme);
    final sticker = StickerCodec.decode(content.text);
    if (sticker == null) {
      return _buildPlaceholderBubble(
          _text.t(content.text == null
              ? 'preview_encrypted_message'
              : 'preview_sticker'),
          theme);
    }
    return StickerImage(sticker: sticker, size: 140);
  }

  /// 语音消息气泡
  Widget _buildVoiceBubble(GroupMessage message, bool isMe, ThemeData theme) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(theme);
    final payload = AttachmentPayload.parse(content.text);
    if (payload == null) return _buildTextBubble(message, isMe, theme);
    if (!payload.isTrusted) {
      return _buildPlaceholderBubble(_text.t('attachment_untrusted'), theme);
    }

    return ChatComposerStyle.clickable(VoiceMessageBubble(
      audioUrl: payload.url,
      duration: payload.duration,
      isMine: isMe,
      fileKey: payload.fileKey,
      fileIv: payload.fileIv,
      fileName: payload.name,
    ));
  }

  /// 文本消息气泡。传了 [meta] 时时间/勾放进气泡右下角，
  /// [senderName] 非空时在气泡内顶部显示按人着色的昵称（参照 Telegram）。
  Widget _buildTextBubble(
    GroupMessage message,
    bool isMe,
    ThemeData theme, {
    String? senderName,
    Widget? meta,
  }) {
    final opened = _contentOf(message);
    // null = 密钥正在加载或还没解完，显示进度占位
    if (opened == null) {
      return _buildLoadingBubble(theme);
    }
    // 本机没有能解开它的群密钥（换设备后的历史消息就是这样）、或核对不上时显示占位
    final content = opened.text ?? _text.t('preview_encrypted_message');
    final bubbleMeta = theme.extension<ChatBubbleMeta>();
    final textStyle = TextStyle(
      color: bubbleMeta != null
          ? (isMe ? bubbleMeta.sentTextColor : bubbleMeta.receivedTextColor)
          : (isMe
              ? theme.colorScheme.onSecondary
              : theme.colorScheme.onSurface),
      fontSize: 16,
    );
    final desktop = DesktopLayout.enabled;
    void openMenu([Offset? anchor]) =>
        _showMessageMenu(message, isMe, copyText: content, anchor: anchor);
    return GestureDetector(
      onLongPress: desktop ? null : openMenu,
      onLongPressStart:
          desktop ? (details) => openMenu(details.globalPosition) : null,
      onSecondaryTapUp:
          desktop ? (details) => openMenu(details.globalPosition) : null,
      child: Container(
        padding: meta != null
            ? const EdgeInsets.symmetric(horizontal: 14, vertical: 8)
            : const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: bubbleMeta != null
            ? _metaBubbleDecoration(bubbleMeta, isMe)
            : BoxDecoration(
                gradient: isMe
                    ? LinearGradient(colors: [
                        theme.colorScheme.secondary,
                        theme.colorScheme.primary,
                      ])
                    : null,
                color: isMe
                    ? null
                    : theme.colorScheme.surfaceContainerHighest
                        .withValues(alpha: 0.9),
                border: Border.all(
                  color: isMe
                      ? theme.colorScheme.secondary.withValues(alpha: 0.12)
                      : theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
                ),
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(18),
                  topRight: const Radius.circular(18),
                  bottomLeft: isMe
                      ? const Radius.circular(18)
                      : const Radius.circular(4),
                  bottomRight: isMe
                      ? const Radius.circular(4)
                      : const Radius.circular(18),
                ),
              ),
        child: meta == null
            ? Text(content, style: textStyle)
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (senderName != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        senderName,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          // 取头像渐变的深色端再压暗一档，白底气泡上更易读
                          color: Color.lerp(
                              AppSkin.avatarGradientFromSeed(
                                  _senderSeed(message))[1],
                              Colors.black,
                              0.15),
                        ),
                      ),
                    ),
                  // 正文右侧预留时间宽度，时间叠在右下角（与单聊气泡同一做法）
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Padding(
                        padding:
                            EdgeInsets.only(right: isMe ? 56 : 40, bottom: 2),
                        child: Text(content, style: textStyle),
                      ),
                      Positioned(right: -2, bottom: -1, child: meta),
                    ],
                  ),
                ],
              ),
      ),
    );
  }

  /// 气泡内右下角的时间 + 已读勾（单勾 = 已发送，双勾 = 有人已读）。
  Widget _buildInlineMeta(GroupMessage message, bool isMe, ThemeData theme) {
    final bubbleMeta = theme.extension<ChatBubbleMeta>();
    final color =
        (isMe ? bubbleMeta?.sentMetaColor : bubbleMeta?.receivedMetaColor) ??
            theme.colorScheme.onSurfaceVariant;
    final read = (message.readCount ?? 0) > 0;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          DateFormat('HH:mm').format(message.sentAt),
          style: TextStyle(
              fontSize: 10, fontWeight: FontWeight.w500, color: color),
        ),
        if (isMe) ...[
          const SizedBox(width: 4),
          Icon(read ? Icons.done_all : Icons.done, size: 13, color: color),
        ],
      ],
    );
  }

  /// 文字气泡跟单聊用同一份皮肤气泡配置（颜色、描边、投影、圆角），
  /// 避免群聊和单聊同一皮肤下气泡长得不一样。
  BoxDecoration _metaBubbleDecoration(ChatBubbleMeta meta, bool isMe) {
    final borderColor = isMe ? meta.sentBorderColor : meta.receivedBorderColor;
    final r = Radius.circular(meta.bubbleRadius);
    final t = Radius.circular(meta.tailRadius);
    return BoxDecoration(
      color: isMe ? meta.sentBgColor : meta.receivedBgColor,
      border: borderColor != null
          ? Border.all(color: borderColor, width: 0.8)
          : null,
      borderRadius: BorderRadius.only(
        topLeft: r,
        topRight: r,
        bottomLeft: isMe ? r : t,
        bottomRight: isMe ? t : r,
      ),
      boxShadow: isMe ? meta.sentShadow : meta.receivedShadow,
    );
  }

  /// 图片消息气泡
  Widget _buildImageBubble(GroupMessage message, bool isMe, ThemeData theme) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(theme);
    final payload = AttachmentPayload.parse(content.text);
    if (payload == null) return _buildTextBubble(message, isMe, theme);
    if (!payload.isTrusted) {
      return _buildPlaceholderBubble(_text.t('attachment_untrusted'), theme);
    }

    return ChatComposerStyle.clickable(GestureDetector(
      onTap: () => openChatImage(context,
          payload: payload, heroTag: 'grp_img_${message.id}'),
      child: Container(
        constraints: DesktopLayout.enabled
            ? const BoxConstraints(maxWidth: 320, maxHeight: 360)
            : const BoxConstraints(maxWidth: 220, maxHeight: 300),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft:
                isMe ? const Radius.circular(18) : const Radius.circular(4),
            bottomRight:
                isMe ? const Radius.circular(4) : const Radius.circular(18),
          ),
        ),
        clipBehavior: Clip.antiAlias,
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
    ));
  }

  /// 文件消息气泡
  Widget _buildFileBubble(GroupMessage message, bool isMe, ThemeData theme) {
    final content = _contentOf(message);
    if (content == null) return _buildLoadingBubble(theme);
    final payload = AttachmentPayload.parse(content.text);
    if (payload == null) return _buildTextBubble(message, isMe, theme);
    if (!payload.isTrusted) {
      return _buildPlaceholderBubble(_text.t('attachment_untrusted'), theme);
    }
    final name =
        displayFileName(payload.name, fallback: _text.t('unknown_file'));

    return ChatComposerStyle.clickable(GestureDetector(
      onTap: () {
        if (!_isDownloading) _downloadAndOpenFile(payload);
      },
      child: Container(
        padding: const EdgeInsets.all(12),
        constraints: const BoxConstraints(maxWidth: 260),
        decoration: BoxDecoration(
          gradient: isMe
              ? LinearGradient(colors: [
                  theme.colorScheme.secondary,
                  theme.colorScheme.primary,
                ])
              : null,
          color: isMe
              ? null
              : theme.colorScheme.surfaceContainerHighest
                  .withValues(alpha: 0.9),
          border: Border.all(
            color: isMe
                ? theme.colorScheme.secondary.withValues(alpha: 0.12)
                : theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(18),
            topRight: const Radius.circular(18),
            bottomLeft:
                isMe ? const Radius.circular(18) : const Radius.circular(4),
            bottomRight:
                isMe ? const Radius.circular(4) : const Radius.circular(18),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: (isMe
                        ? theme.colorScheme.onPrimary
                        : theme.colorScheme.primary)
                    .withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(
                _getFileIcon(name),
                color: isMe
                    ? theme.colorScheme.onSecondary
                    : theme.colorScheme.primary,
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
                      color: isMe
                          ? theme.colorScheme.onSecondary
                          : theme.colorScheme.onSurface,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                    // 不截尾：名字已限长，截掉的会是真实后缀
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _formatFileSize(payload.size),
                    style: TextStyle(
                      color: (isMe
                              ? theme.colorScheme.onSecondary
                              : theme.colorScheme.onSurfaceVariant)
                          .withValues(alpha: 0.7),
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
                      color: isMe
                          ? theme.colorScheme.onSecondary.withValues(alpha: 0.7)
                          : theme.colorScheme.primary,
                    ),
                  )
                : Icon(
                    Icons.download_rounded,
                    color: isMe
                        ? theme.colorScheme.onSecondary.withValues(alpha: 0.7)
                        : theme.colorScheme.primary,
                    size: 20,
                  ),
          ],
        ),
      ),
    ));
  }

  /// 密钥加载中的占位气泡
  Widget _buildLoadingBubble(ThemeData theme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(18),
      ),
      child: SizedBox(
        width: 60,
        height: 16,
        child: LinearProgressIndicator(
          borderRadius: BorderRadius.circular(4),
          color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
          backgroundColor:
              theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.1),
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
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(_text.t('report_user')),
          content: SingleChildScrollView(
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
        Navigator.pop(screenContext); // back to group list
        showSnackBar(screenContext, _text.t('group_dissolved_success'));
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

  /// 群信息、成员弹层：桌面右栏很宽时限宽居中。手机用默认的。
  BoxConstraints? get _sheetConstraints => DesktopLayout.enabled
      ? const BoxConstraints(maxWidth: kDesktopContentWidth)
      : null;

  void _showGroupInfoDialog(BuildContext screenContext) {
    final group = ref.read(groupDetailProvider(widget.groupId)).valueOrNull;
    if (group == null) return;
    final canEdit = _canEditGroup(ref);
    final theme = Theme.of(screenContext);
    final avatarUrl = (group.avatar != null && group.avatar!.isNotEmpty)
        ? AppConfig.resolveFileUrl(group.avatar!)
        : null;

    showModalBottomSheet(
      context: screenContext,
      isScrollControlled: true,
      constraints: _sheetConstraints,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.55,
        minChildSize: 0.3,
        maxChildSize: 0.85,
        expand: false,
        builder: (_, scrollController) => SingleChildScrollView(
          controller: scrollController,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
          child: Column(
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: theme.colorScheme.onSurfaceVariant.withAlpha(80),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 20),
              CircleAvatar(
                radius: 48,
                backgroundColor: theme.colorScheme.primaryContainer,
                backgroundImage:
                    avatarUrl != null ? NetworkImage(avatarUrl) : null,
                child: avatarUrl == null
                    ? Icon(Icons.group,
                        size: 48, color: theme.colorScheme.onPrimaryContainer)
                    : null,
              ),
              const SizedBox(height: 16),
              Text(group.groupName, style: theme.textTheme.headlineSmall),
              const SizedBox(height: 4),
              Text(
                _text
                    .t('groups_people_count')
                    .replaceAll('{count}', group.memberCount.toString()),
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
              if (group.description != null &&
                  group.description!.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(group.description!,
                    style: theme.textTheme.bodyMedium,
                    textAlign: TextAlign.center),
              ],
              if (group.inviteCode != null && group.inviteCode!.isNotEmpty) ...[
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.link,
                        size: 16, color: theme.colorScheme.primary),
                    const SizedBox(width: 4),
                    SelectableText(group.inviteCode!,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: theme.colorScheme.primary)),
                  ],
                ),
              ],
              const SizedBox(height: 24),
              if (canEdit) ...[
                FilledButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _showEditGroupDialog(screenContext);
                  },
                  icon: const Icon(Icons.edit, size: 18),
                  label: Text(_text.t('group_edit_info')),
                  style: FilledButton.styleFrom(
                      minimumSize: const Size(double.infinity, 48)),
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _pickAndSetGroupAvatar(screenContext);
                  },
                  icon: const Icon(Icons.image, size: 18),
                  label: Text(_text.t('group_set_avatar')),
                  style: OutlinedButton.styleFrom(
                      minimumSize: const Size(double.infinity, 48)),
                ),
              ],
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  void _showEditGroupDialog(BuildContext screenContext) {
    final group = ref.read(groupDetailProvider(widget.groupId)).valueOrNull;
    if (group == null) return;
    final nameController = TextEditingController(text: group.groupName);
    final descController = TextEditingController(text: group.description ?? '');

    showDialog(
      context: screenContext,
      builder: (ctx) => AlertDialog(
        title: Text(_text.t('group_edit_info')),
        content: SingleChildScrollView(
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

  /// [anchor] 是桌面上菜单按钮的位置（全局坐标）。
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
              _showGroupInfoDialog(screenContext);
            },
          ),
          ListTile(
            leading: const Icon(Icons.people),
            title: Text(_text.t('group_members')),
            onTap: () {
              Navigator.pop(sheetContext);
              _showGroupMembers();
            },
          ),
          ListTile(
            leading: const Icon(Icons.person_add),
            title: Text(_text.t('group_invite')),
            onTap: () {
              Navigator.pop(sheetContext);
              Navigator.push(
                screenContext,
                MaterialPageRoute(
                  builder: (context) =>
                      InviteFriendsScreen(groupId: widget.groupId),
                ),
              );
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
            leading: const Icon(Icons.share),
            title: Text(_text.t('group_share_invite_code')),
            onTap: () {
              Navigator.pop(sheetContext);
              _showInviteDialog();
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
              onTap: () async {
                Navigator.pop(sheetContext);
                final confirmed = await showDialog<bool>(
                  context: screenContext,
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
                      Navigator.pop(screenContext);
                      showSnackBar(
                          screenContext, _text.t('group_left_success'));
                    }
                  } catch (e) {
                    closeLoading();
                    if (mounted) {
                      showErrorDialog(screenContext,
                          _text.t('group_leave_failed'), e.toString());
                    }
                  }
                }
              },
            ),
        ],
      ),
    );
  }

  void _showInviteDialog() {
    final groupAsync = ref.read(groupDetailProvider(widget.groupId));
    groupAsync.whenData((group) {
      final inviteCode = group.inviteCode ?? _text.t('group_no_invite_code');
      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(_text.t('group_invite')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                  _text
                      .t('group_name_label')
                      .replaceAll('{name}', group.groupName),
                  style: Theme.of(context).textTheme.bodyLarge),
              const SizedBox(height: 16),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                      color: Theme.of(context).colorScheme.outlineVariant),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(inviteCode,
                        style: Theme.of(context)
                            .textTheme
                            .headlineSmall
                            ?.copyWith(
                                fontWeight: FontWeight.bold, letterSpacing: 2)),
                    const SizedBox(width: 12),
                    IconButton(
                      icon: const Icon(Icons.copy),
                      tooltip: _text.t('group_copy_invite_code'),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: inviteCode));
                        showSnackBar(
                            context, _text.t('group_invite_code_copied'));
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(_text.t('group_invite_tip'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                  textAlign: TextAlign.center),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(_text.t('close')),
            ),
          ],
        ),
      );
    });
  }

  void _showGroupMembers() {
    final screenContext = context;
    final isAdmin = _canEditGroup(ref);
    final currentUserId = AuthService().getCurrentUserId();

    showModalBottomSheet(
      context: screenContext,
      isScrollControlled: true,
      constraints: _sheetConstraints,
      builder: (sheetContext) => Consumer(
        builder: (consumerContext, ref, _) {
          final membersAsync = ref.watch(groupMembersProvider(widget.groupId));
          return DraggableScrollableSheet(
            initialChildSize: 0.7,
            minChildSize: 0.5,
            maxChildSize: 0.9,
            expand: false,
            builder: (dragContext, scrollController) {
              return membersAsync.when(
                data: (members) => Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                              _text.t('group_members_count').replaceAll(
                                  '{count}', members.length.toString()),
                              style:
                                  Theme.of(dragContext).textTheme.titleLarge),
                          IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () => Navigator.pop(sheetContext),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        controller: scrollController,
                        itemCount: members.length,
                        itemBuilder: (listContext, index) {
                          final member = members[index];
                          final avatarUrl = (member.avatar != null &&
                                  member.avatar!.isNotEmpty)
                              ? AppConfig.resolveFileUrl(member.avatar!)
                              : null;
                          final canKick = isAdmin &&
                              member.userId != currentUserId &&
                              member.role != GroupRole.owner;
                          return ListTile(
                            leading: CircleAvatar(
                              backgroundImage: avatarUrl != null
                                  ? NetworkImage(avatarUrl)
                                  : null,
                              child: (member.avatar == null ||
                                      member.avatar!.isEmpty)
                                  ? Text(
                                      member.displayName[0].toUpperCase(),
                                      style: AppSkin.avatarMonogramStyle(),
                                    )
                                  : null,
                            ),
                            title: Text(member.displayName),
                            subtitle: Text(member.role.displayName),
                            trailing: canKick
                                ? IconButton(
                                    icon: const Icon(
                                        Icons.remove_circle_outline,
                                        color: Colors.redAccent),
                                    tooltip: _text.t('kick_member'),
                                    onPressed: () => _confirmKickMember(
                                      screenContext,
                                      sheetContext,
                                      member,
                                      ref,
                                    ),
                                  )
                                : member.isMuted
                                    ? const Icon(Icons.mic_off, size: 16)
                                    : null,
                          );
                        },
                      ),
                    ),
                  ],
                ),
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (error, _) =>
                    Center(child: Text('${_text.t('load_failed')}: ${errorText(error)}')),
              );
            },
          );
        },
      ),
    );
  }

  Future<void> _confirmKickMember(
    BuildContext screenContext,
    BuildContext sheetContext,
    GroupMember member,
    WidgetRef ref,
  ) async {
    final confirmed = await showDialog<bool>(
      context: sheetContext,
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
      await GroupService().removeMember(
        groupId: widget.groupId,
        userId: member.userId,
      );
      ref.invalidate(groupMembersProvider(widget.groupId));
      ref.invalidate(groupDetailProvider(widget.groupId));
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
