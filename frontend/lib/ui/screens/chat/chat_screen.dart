import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileSystemException;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:dio/dio.dart';
import '../../../utils/exceptions.dart';
import '../../../utils/debug_log_buffer.dart';
import '../../../utils/attachment_name.dart';
import '../../../utils/attachment_payload.dart';
import '../../../utils/json_utils.dart';
import '../../../utils/truncate_preview.dart';
import '../../../utils/last_seen.dart';
import '../../../utils/message_clipboard.dart';
import '../../../config/app_config.dart';
import '../../../models/message_model.dart';
import '../../../platform/desktop_caps.dart';
import '../../../models/sticker.dart';
import '../../../providers/message_provider.dart';
import '../../../providers/auth_provider.dart';
import '../../../services/chat_drafts.dart';
import '../../../services/attachment_service.dart';
import '../../../services/chat_local_state.dart';
import '../../../services/chat_visibility.dart';
import '../../../services/desktop_bridge.dart';
import '../../../services/local_content_cleaner.dart';
import '../../../services/message_id_ledger.dart';
import '../../../services/message_service.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/sync/sync_coordinator.dart';
import '../../../services/unsent_messages.dart';
import '../../../services/websocket_service.dart';
import '../../../services/audio_service.dart';
import '../../../services/message_sound_service.dart';
import '../../../services/report_service.dart';
import '../../../models/friend_model.dart';
import '../../../providers/friend_provider.dart';
import '../../desktop/adaptive_sheet.dart';
import '../../desktop/chat_drop_region.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import 'image_viewer_screen.dart';
import 'widgets/chat_composer.dart';
import 'widgets/composer_sending.dart';
import 'widgets/chat_date_separator.dart';
import 'widgets/encrypted_image.dart';
import 'widgets/expression_panel.dart';
import 'widgets/voice_recorder_button.dart';
import 'widgets/voice_message_bubble.dart';
import '../call/start_call.dart';
import '../../../utils/dialogs.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/sonar/encryption_hairline.dart';
import '../../../providers/contact_avatar_seed.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../services/contact_key_service.dart';
import '../../contact_key_text.dart';
import '../security/contact_security_screen.dart';

/// 非文字消息在置顶栏显示的占位文案 key；文字消息返回 null。
/// 只有返回 null 的消息才能长按「复制」、在置顶栏显示原文：
/// 图片 / 文件 / 语音的明文是 JSON，带着附件的解密密钥 file_key / file_iv。
String? nonTextPreviewKey(int messageType) => switch (messageType) {
      AppConfig.messageTypeImage => 'preview_image',
      AppConfig.messageTypeVideo => 'preview_video',
      AppConfig.messageTypeFile => 'preview_file',
      AppConfig.messageTypeAudio => 'preview_audio',
      AppConfig.messageTypeCall => 'preview_call',
      AppConfig.messageTypeSticker => 'preview_sticker',
      _ => null,
    };

/// 打开图片查看页。桌面盖住整个窗口（根导航），淡入淡出，按 Esc 关闭。
void openChatImage(BuildContext context,
    {required AttachmentPayload payload, required String heroTag}) {
  final viewer = ImageViewerScreen(
    imageUrl: payload.url,
    heroTag: heroTag,
    fileKey: payload.fileKey,
    fileIv: payload.fileIv,
  );
  if (!DesktopLayout.enabled) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => viewer));
    return;
  }
  Navigator.of(context, rootNavigator: true).push(PageRouteBuilder<void>(
    transitionDuration: const Duration(milliseconds: 150),
    reverseTransitionDuration: const Duration(milliseconds: 150),
    pageBuilder: (context, _, __) => CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false):
            () {
          // 正在淡出时再按不能多关一层
          if (ModalRoute.of(context)?.isCurrent ?? false) {
            Navigator.pop(context);
          }
        },
      },
      child: Focus(autofocus: true, child: viewer),
    ),
    transitionsBuilder: (_, animation, __, child) =>
        FadeTransition(opacity: animation, child: child),
  ));
}

/// 本次运行里为「在访达中显示」保存过的附件：地址 → 本机路径
final _revealedAttachments = <String, String>{};

/// 桌面右键菜单的「在访达中显示」：附件存到「下载/Bat Talk」并在访达里选中，
/// 已经存过而且文件还在就不再存一份。
Future<void> revealAttachment(AttachmentPayload payload) async {
  final saved = _revealedAttachments[payload.url];
  if (saved != null && await File(saved).exists()) {
    return DesktopBridge.revealInFinder(saved);
  }
  final epoch = LocalContentCleaner.epoch;
  final bytes = await const AttachmentService().download(payload.url,
      fileKey: payload.fileKey, fileIv: payload.fileIv);
  // ignore: invalid_use_of_visible_for_testing_member
  final downloads = await AttachmentService.downloadsDirectory();
  if (epoch != LocalContentCleaner.epoch) return; // 途中已退出登录
  if (downloads == null) {
    throw const FileSystemException('Downloads folder not found');
  }
  // ignore: invalid_use_of_visible_for_testing_member
  final path = await AttachmentService.saveToDownloads(
      downloads, payload.name, bytes);
  _revealedAttachments[payload.url] = path;
  await DesktopBridge.revealInFinder(path);
}

class ChatScreen extends ConsumerStatefulWidget {
  final int? conversationId; // 可选，如果有则使用
  final int contactId; // 联系人 ID（必需）
  final String contactName; // 联系人名称（必需）
  final String? contactAvatar;

  /// 打开时焦点直接给输入框（换页前正在输入）
  final bool focusComposer;

  const ChatScreen({
    super.key,
    this.conversationId,
    required this.contactId,
    required this.contactName,
    this.contactAvatar,
    this.focusComposer = false,
  });

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen>
    with WidgetsBindingObserver {
  final TextEditingController _messageController = TextEditingController();
  late final ComposerDraft _draft;
  final ScrollController _scrollController = ScrollController();

  // 离开页面后还要用（发送中的消息），那时不能再用 ref，先取出来
  late final MessageService _messageService;
  late final ProviderContainer _container;
  final SignalProtocolService _signalService = SignalProtocolService();
  final WebSocketService _wsService = WebSocketService();
  final _logger = createLogger();
  final ImagePicker _imagePicker = ImagePicker();

  /// 排队和正在发送的文字、贴纸条数
  int _pendingSends = 0;
  bool get _isSending => _pendingSends > 0;

  /// 正在发送的几批本机文件，发完之前不换页
  int _pendingFiles = 0;

  /// 从没有会话的页面发出首条消息后得到的会话 id，见 [_openNewConversation]
  int? _newConversationId;
  bool _isUploading = false;
  double _uploadProgress = 0.0;
  bool _isDownloading = false;
  bool _showEmojiPicker = false;
  bool _isRecording = false;
  final FocusNode _focusNode = FocusNode();
  StreamSubscription<WsMessage>? _wsSubscription;
  StreamSubscription<int>? _pinSubscription;
  StreamSubscription<void>? _connectedSubscription;
  late final ReadReporter _reads;

  /// 「正在查看」标记现在属于哪一页。换页时新页 initState 先于旧页 dispose，
  /// 发出第一条消息后换成的新页还是同一个联系人，只比 id 分不出来。
  static _ChatScreenState? _activeOwner;
  DateTime? _lastResumeSyncAt;
  bool _resumeSyncRunning = false;
  Message? _pinnedMessage;
  Set<String> _hiddenMessageKeys = {};

  AppText get _text => AppText(ref.read(appLanguageProvider));

  /// Provider key：会话 ID + 联系人 ID
  ChatKey get _chatKey => ChatKey(widget.conversationId!, widget.contactId);

  @override
  void initState() {
    super.initState();
    _messageService = ref.read(messageServiceProvider);
    _container = ProviderScope.containerOf(context, listen: false);
    if (widget.focusComposer || DesktopLayout.enabled) {
      _focusNode.requestFocus();
    }
    DesktopCommands.focusComposer.addListener(_focusComposer);
    _draft = ComposerDraft(
        _messageController,
        ChatDrafts.of(_signalService.currentUserId,
            isGroup: false, id: widget.contactId));
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScroll);
    _listenWebSocket();
    // 断线重连后的补拉由首页的 SyncCoordinator.syncAll 统一做，打开着的会话排在最前。
    // 置顶的消息被删除或清空时，同步已删掉存着的那份，这里收起横幅
    _pinSubscription =
        ref.read(syncCoordinatorProvider).pinRemoved.listen((id) {
      if (mounted && id == widget.conversationId) {
        setState(() => _pinnedMessage = null);
      }
    });
    _local = ChatLocalState();
    _loadLocalMessageState().catchError(
        (Object e) => _logger.w('读取置顶和隐藏记录失败: $e'));

    // 标记当前正在查看的联系人
    _activeOwner = this;
    _reads = ReadReporter(_markCurrentConversationRead);
    _wsService.activeContactId = widget.contactId;
    _wsService.activeConversationId = widget.conversationId;
    WebSocketService().activeGroupId = null;
    const MethodChannel('secure_chat/push')
        .invokeMethod('setActiveConversation', widget.contactId);
    const MethodChannel('secure_chat/push')
        .invokeMethod('setActiveGroup', null);

    // 进入聊天时，清除该会话的未读数并上报已读
    if (DesktopLayout.enabled && !ChatVisibility.inForeground) {
      _reads.schedule(); // 窗口不在前台时自动换的页，回来才算看到
    } else {
      Future.microtask(_markCurrentConversationRead);
    }

    // 断线后补拉到的消息也要标为已读
    if (widget.conversationId != null) {
      ref.listenManual(messagesProvider(_chatKey), (_, next) {
        if (next.isLoading) return;
        _reads.onList(next.valueOrNull == null
            ? null
            : [
                for (final m in next.requireValue)
                  if (m.senderUserId == widget.contactId)
                    if (serverMessageId(m.id) case final id?) id
              ]);
      });
      // 断网时打开的，进入时那次没报上去
      _connectedSubscription =
          _wsService.onConnected.listen((_) => _reads.schedule());
    } else if (DesktopLayout.enabled) {
      // 从通知打开时列表里可能还没有这个会话，消息已经到了，不会再有推送来触发
      _connectedSubscription =
          _wsService.onConnected.listen((_) => _openConversationFromServer());
      Future.microtask(_openConversationFromServer);
    }

    // 监听焦点变化：键盘弹出时关闭表情面板。桌面没有软键盘，两者同时在
    _focusNode.addListener(() {
      if (_focusNode.hasFocus && _showEmojiPicker && !DesktopLayout.enabled) {
        setState(() => _showEmojiPicker = false);
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    DesktopCommands.focusComposer.removeListener(_focusComposer);
    // 离开聊天时，清除当前查看的联系人标记。已经换成别的聊天页时不清，那是新页的
    if (identical(_activeOwner, this)) {
      _activeOwner = null;
      _wsService.activeContactId = null;
      _wsService.activeConversationId = null;
      const MethodChannel('secure_chat/push')
          .invokeMethod('setActiveConversation', null);
    }
    _wsSubscription?.cancel();
    _pinSubscription?.cancel();
    _connectedSubscription?.cancel();
    final unreported = _reads.cancel();
    _reads.dispose();
    if (unreported) {
      // 页面还在拆除，这时改 provider 会报错
      final myId = _signalService.currentUserId;
      Future.microtask(() {
        if (_signalService.currentUserId != myId) return;
        try {
          final cleared = _container.exists(conversationsProvider) &&
              _container
                  .read(conversationsProvider.notifier)
                  .clearUnread(widget.contactId);
          final conversationId = widget.conversationId;
          if (cleared ||
              conversationId == null ||
              _signalService.identityReadOnly) {
            return;
          }
          unawaited(_messageService.markConversationRead(conversationId));
        } catch (e) {
          _logger.w('离开聊天页时上报已读失败: $e');
        }
      });
    }
    _draft.dispose();
    _messageController.dispose();
    _scrollController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _reads.onResumed();
      _syncMessagesAfterResume();
    }
  }

  Future<void> _syncMessagesAfterResume() async {
    if (widget.conversationId == null || _resumeSyncRunning) return;

    final now = DateTime.now();
    final last = _lastResumeSyncAt;
    if (last != null && now.difference(last) < const Duration(seconds: 2)) {
      return;
    }

    _resumeSyncRunning = true;
    _lastResumeSyncAt = now;
    try {
      // 只读时保持离线，与首页一致
      if (!_signalService.identityMismatch) await _wsService.connect();
      await ref.read(messagesProvider(_chatKey).notifier).loadMessages();
      await ref.read(conversationsProvider.notifier).refresh();
      _markCurrentConversationRead();
      _logger.i('聊天页前台恢复后已同步消息');
    } catch (e) {
      _logger.w('聊天页前台恢复同步失败: $e');
    } finally {
      _resumeSyncRunning = false;
    }
  }

  /// 监听 WebSocket 新消息
  void _listenWebSocket() {
    _wsSubscription = _wsService.messageStream.listen((wsMsg) async {
      // 对方已屏蔽你：发送被拦截，提醒发送方
      if (wsMsg.type == WsMessageType.messageBlocked &&
          wsMsg.toUserId == widget.contactId &&
          mounted) {
        final text = AppText(ref.read(appLanguageProvider));
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(text.t('message_blocked_by_recipient'))),
          );
        }
        return;
      }
      // 消息被删除（对方删除 或 自己其他设备删除）
      if (wsMsg.type == WsMessageType.messageDeleted && mounted) {
        final isFromContact = wsMsg.fromUserId == widget.contactId;
        final isFromSelf = wsMsg.fromUserId != null &&
            wsMsg.fromUserId == ref.read(userIdProvider);
        if ((isFromContact || isFromSelf) && widget.conversationId != null) {
          final msgId = wsMsg.metadata?['message_id'];
          final msgKey = wsMsg.metadata?['message_key']?.toString();
          final id = msgId is int ? msgId : int.tryParse(msgId.toString()) ?? 0;
          ref
              .read(messagesProvider(_chatKey).notifier)
              .removeMessage(id, messageKey: msgKey);
          // 若删除的是当前置顶消息，清除置顶
          if (_pinnedMessage != null &&
              (_pinnedMessage!.id == id ||
                  (msgKey != null && _pinnedMessage!.messageKey == msgKey))) {
            setState(() => _pinnedMessage = null);
            _savePinnedMessage(null);
          }
        }
        return;
      }

      // 我在另一台设备上给对方发了第一条消息：本页还没有会话 id，查到后换成带 id 的聊天页
      if (wsMsg.type == WsMessageType.selfSync &&
          wsMsg.metadata?['kind'] == 'private' &&
          widget.conversationId == null &&
          mounted) {
        _openConversationFromServer();
        return;
      }

      // 对方已读回执 → 我发出的消息显示双勾
      if (wsMsg.type == WsMessageType.read &&
          wsMsg.fromUserId == widget.contactId &&
          widget.conversationId != null &&
          mounted) {
        int? asInt(Object? v) => v is int ? v : int.tryParse('$v');
        final maxReadId = asInt(wsMsg.metadata?['max_read_id']);
        if (maxReadId != null) {
          ref.read(messagesProvider(_chatKey).notifier).markMineRead(
                maxReadId: maxReadId,
                readAt: asInt(wsMsg.metadata?['read_at']) ?? wsMsg.timestamp,
              );
        }
        return;
      }

      // 只处理来自当前联系人的消息
      if (wsMsg.type == WsMessageType.message &&
          wsMsg.fromUserId == widget.contactId &&
          wsMsg.ciphertext != null) {
        // 从好友页打开、本机还没有会话 id 时（新好友首次聊天，或对话被双方删除后）收到对方消息：
        // 服务端此时已有这个会话，查出 id 换成带 id 的聊天页，这条消息由新页面从服务端加载
        if (widget.conversationId == null) {
          _openConversationFromServer();
          return;
        }
        // 解密消息
        try {
          final message = await _messageService.open(
            Message(
              id: pushedMessageId(wsMsg) ??
                  DateTime.now().millisecondsSinceEpoch,
              messageKey: wsMsg.messageKey ?? '',
              senderUserId: wsMsg.fromUserId!,
              senderDeviceId: AppConfig.defaultDeviceId,
              encryptedContent: wsMsg.ciphertext!,
              messageType: wsMsg.chatMessageType ?? AppConfig.messageTypeText,
              isPreKeyMessage: wsMsg.isPreKey ?? false,
              sentAt: wsMsg.timestamp,
            ),
            widget.contactId,
          );
          if (message.decryptedContent == null) {
            throw const UnconfirmedKeyException();
          }

          if (widget.conversationId != null && mounted) {
            ref.read(messagesProvider(_chatKey).notifier).addMessage(message);
            _scrollToBottom();
            MessageSoundService().playReceiveSound();
            // 正停在会话里且 App 在前台：当场标记已读（对方随即看到双勾），
            // 否则退出后会话列表还会把它算成未读。后台时等回到前台再由 resume 同步标记。
            final lifecycle = WidgetsBinding.instance.lifecycleState;
            if (lifecycle == null || lifecycle == AppLifecycleState.resumed) {
              _markCurrentConversationRead();
            }
          }
        } on DuplicateMessageException {
          _logger.w('丢弃重放的消息: contact=${widget.contactId}');
          // 也可能是同步先拉到并登记过、列表还没更新：列表里没有就补拉一次
          if (!mounted || widget.conversationId == null) return;
          final notifier = ref.read(messagesProvider(_chatKey).notifier);
          if (!notifier.contains(
              messageKey: wsMsg.messageKey ?? '',
              messageId: pushedMessageId(wsMsg))) {
            unawaited(notifier.loadMessages());
          }
        } catch (e) {
          // 解密失败，刷新消息列表
          if (widget.conversationId != null && mounted) {
            ref.read(messagesProvider(_chatKey).notifier).loadMessages();
          }
        }
      }
    });
  }

  void _onScroll() {
    if (widget.conversationId != null &&
        _scrollController.position.pixels >=
            _scrollController.position.maxScrollExtent - 200) {
      // 加载更多历史消息
      ref.read(messagesProvider(_chatKey).notifier).loadMore();
    }
  }

  // ============= 发送消息 =============

  /// 联系人公钥有未确认的变更时提示并返回 true：不必先上传附件再失败。
  /// 真正的拦截在加密入口，这里只看本机记录。
  bool _blockedByContactKey() {
    if (_blockedByReadOnly()) return true;
    final status = _signalService.contactKeys.stateOf(widget.contactId).status;
    final key = switch (status) {
      ContactKeyStatus.changed => 'contact_key_changed_error',
      ContactKeyStatus.unreadable => 'contact_key_unreadable_error',
      _ => null,
    };
    if (key == null) return false;
    if (mounted) showSnackBar(context, _text.t(key));
    return true;
  }

  /// 身份钥只读时提示并返回 true。附件要在选择和上传之前就拦下。
  bool _blockedByReadOnly() {
    if (!_signalService.identityReadOnly) return false;
    if (mounted) showSnackBar(context, _text.t('identity_read_only'));
    return true;
  }

  void _openContactSecurity() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ContactSecurityScreen(
        contactId: widget.contactId,
        contactName: widget.contactName,
      ),
    ));
  }

  /// 点了「使用未确认的密钥加密」的消息：先说明，再由用户决定去核对还是查看。
  Future<void> _askViewUnconfirmed(Message message) async {
    final text = _text;
    final view = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(text.t('msg_unconfirmed_key')),
        content: Text(text
            .t('msg_unconfirmed_body')
            .replaceAll('{name}', widget.contactName)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(text.t('msg_unconfirmed_view')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(text.t('safety_title')),
          ),
        ],
      ),
    );
    if (view == null || !mounted) return;
    if (!view) {
      _openContactSecurity();
      return;
    }
    try {
      await ref.read(messagesProvider(_chatKey).notifier).viewUnconfirmed(message);
    } catch (e) {
      _logger.w('查看未确认密钥的消息失败: $e');
      if (mounted) showSnackBar(context, text.t('msg_unconfirmed_view_failed'));
    }
  }

  /// 点了发送就取走文字，可以接着输入下一条；连续点的按顺序排队发。
  void _sendMessage() {
    if (_messageController.text.trim().isEmpty || _blockedByContactKey()) {
      return;
    }
    final userId = _signalService.currentUserId;
    if (userId == null) return;
    final message =
        _draft.take(userId: userId, type: AppConfig.messageTypeText);
    _focusNode.requestFocus();
    unawaited(_send(message, ScaffoldMessenger.of(context), _text));
  }

  /// 发送贴纸：明文是 `[贴纸] 组id/贴纸id`（见 [StickerCodec]），和文字一样端到端加密。
  /// 返回是否发出去了。
  Future<bool> _sendSticker(StickerRef sticker) async {
    if (_blockedByContactKey()) return false;
    final userId = _signalService.currentUserId;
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
    if (_signalService.currentUserId != myId) return false;
    final plaintext = message.plaintext;
    final messageType = message.type;
    final checkAccount = sendingAccountGuard();

    final conversation = 'private_${myId}_${widget.contactId}';
    UnsentMessages.track(message);

    if (mounted) setState(() => _pendingSends++);
    try {
      final (encryptedContent, result) =
          await SendQueue.run(conversation, () async {
        checkAccount();
        final encryptedContent = await _signalService.encryptMessage(
          plaintext: plaintext,
          recipientUserId: widget.contactId,
          messageType: messageType,
          mid: message.mid,
        );
        checkAccount();
        final result = await _messageService.sendMessage(
          recipientUserId: widget.contactId,
          encryptedContent: encryptedContent,
          messageType: messageType,
          clientMsgId: message.clientId,
        );
        return (encryptedContent, result);
      });
      UnsentMessages.forget(message);
      // 服务端已经收下：后面出错也不能算发送失败，否则用户重发就重复了
      try {
        _handleSentMessage(
            Message(
              id: result['message_id'],
              messageKey: result['message_key'],
              senderUserId: myId,
              senderDeviceId: AppConfig.defaultDeviceId,
              encryptedContent: encryptedContent,
              messageType: messageType,
              isPreKeyMessage: false,
              sentAt: result['sent_at'],
              decryptedContent: plaintext,
            ),
            result);
        if (mounted) _scrollToBottom();
      } catch (e) {
        _logger.w('消息已发出，更新界面失败: $e');
      }
      return true;
    } catch (e) {
      _logger.w('发送失败: $e');
      if (_signalService.currentUserId != myId) return false;
      if (message.delivered) {
        // 没收到响应，但已经同步回来了：消息在列表里，只差会话预览
        if (_container.exists(conversationsProvider)) {
          unawaited(_container
              .read(conversationsProvider.notifier)
              .refreshQuietly()
              .catchError((Object e) => _logger.w('刷新会话列表失败: $e')));
        }
        if (mounted && widget.conversationId == null) {
          unawaited(_openConversationFromServer());
        }
        return true;
      }
      final isText = messageType == AppConfig.messageTypeText;
      final restored = isText && mounted && _draft.putBack(message);
      if (!isText && mounted) _draft.stickerFailed(message);
      showSendFailure(messenger, text, sendErrorText(e, text), message,
          onResend: isText && !restored
              ? () => unawaited(_send(message, messenger, text))
              : null);
      return false;
    } finally {
      if (mounted) {
        setState(() => _pendingSends--);
        _openNewConversation();
      }
    }
  }

  /// 发送图片消息，返回是否发出去了。排在后面的文件轮到时页面可能已经关了，不能直接用 ref。
  Future<bool> _sendImageMessage(XFile imageFile) async {
    if (_blockedByContactKey()) return false;
    final checkAccount = sendingAccountGuard();
    if (mounted) {
      setState(() {
        _isUploading = true;
        _uploadProgress = 0.0;
      });
    }
    try {
      // 1. 加密并上传文件
      final uploadResult = await _messageService.uploadEncryptedFile(
        imageFile,
        onSendProgress: (sent, total) {
          if (mounted && total > 0)
            setState(() => _uploadProgress = sent / total);
        },
      );

      // 2. 构建 JSON payload（包含 file_key / file_iv 用于接收方解密）
      final payload = jsonEncode({
        'url': uploadResult['url'],
        'name': uploadResult['name'],
        'size': uploadResult['size'],
        'file_key': uploadResult['file_key'],
        'file_iv': uploadResult['file_iv'],
      });

      // 3. 加密
      checkAccount();
      final encryptedContent = await _signalService.encryptMessage(
        plaintext: payload,
        recipientUserId: widget.contactId,
        messageType: AppConfig.messageTypeImage,
      );

      // 4. 发送消息
      checkAccount();
      final result = await _messageService.sendMessage(
        recipientUserId: widget.contactId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeImage,
      );

      // 5. 本地添加消息
      final message = Message(
        id: result['message_id'],
        messageKey: result['message_key'],
        senderUserId: _signalService.currentUserId!,
        senderDeviceId: AppConfig.defaultDeviceId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeImage,
        isPreKeyMessage: false,
        sentAt: result['sent_at'],
        decryptedContent: payload,
      );

      _handleSentMessage(message, result);
      if (mounted) _scrollToBottom();
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content:
                  Text('${_text.t('send_image_failed')}: ${sendErrorText(e, _text)}')),
        );
      }
      return false;
    } finally {
      if (mounted) {
        setState(() {
          _isUploading = false;
          _uploadProgress = 0.0;
        });
      }
    }
  }

  /// 把本机文件逐个发出去，图片按图片消息，其余按文件消息。拖放和粘贴共用。
  /// 全部发完才返回；中途离开页面，剩下的照样发。
  Future<void> sendLocalFiles(List<String> paths) async {
    final myId = _signalService.currentUserId;
    if (myId == null || _blockedByContactKey()) return;
    final checkAccount = sendingAccountGuard();
    final messenger = mounted ? ScaffoldMessenger.of(context) : null;
    final text = mounted ? _text : null;
    _pendingFiles++;
    try {
      await SendQueue.run('files_${myId}_${widget.contactId}', () async {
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
      _logger.w('账号已变，剩下的文件不再发送');
    } finally {
      _pendingFiles--;
      _openNewConversation();
    }
  }

  /// 发送文件消息，返回是否发出去了
  Future<bool> _sendFileMessage(XFile file) async {
    if (_blockedByContactKey()) return false;
    final checkAccount = sendingAccountGuard();
    if (mounted) {
      setState(() {
        _isUploading = true;
        _uploadProgress = 0.0;
      });
    }
    try {
      // 1. 加密并上传文件
      final uploadResult = await _messageService.uploadEncryptedFile(
        file,
        onSendProgress: (sent, total) {
          if (mounted && total > 0)
            setState(() => _uploadProgress = sent / total);
        },
      );

      // 2. 构建 JSON payload（包含 file_key / file_iv 用于接收方解密）
      final payload = jsonEncode({
        'url': uploadResult['url'],
        'name': uploadResult['name'],
        'size': uploadResult['size'],
        'file_key': uploadResult['file_key'],
        'file_iv': uploadResult['file_iv'],
      });

      // 3. 加密
      checkAccount();
      final encryptedContent = await _signalService.encryptMessage(
        plaintext: payload,
        recipientUserId: widget.contactId,
        messageType: AppConfig.messageTypeFile,
      );

      // 4. 发送消息
      checkAccount();
      final result = await _messageService.sendMessage(
        recipientUserId: widget.contactId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeFile,
      );

      // 5. 本地添加消息
      final message = Message(
        id: result['message_id'],
        messageKey: result['message_key'],
        senderUserId: _signalService.currentUserId!,
        senderDeviceId: AppConfig.defaultDeviceId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeFile,
        isPreKeyMessage: false,
        sentAt: result['sent_at'],
        decryptedContent: payload,
      );

      _handleSentMessage(message, result);
      if (mounted) _scrollToBottom();
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text('${_text.t('send_file_failed')}: ${sendErrorText(e, _text)}')),
        );
      }
      return false;
    } finally {
      if (mounted) {
        setState(() {
          _isUploading = false;
          _uploadProgress = 0.0;
        });
      }
    }
  }

  /// 发送语音消息
  Future<void> _sendVoiceMessage(VoiceRecordResult record) async {
    if (_blockedByContactKey()) return;
    final checkAccount = sendingAccountGuard();
    setState(() {
      _isUploading = true;
      _uploadProgress = 0.0;
    });
    void onProgress(int sent, int total) {
      if (mounted && total > 0) setState(() => _uploadProgress = sent / total);
    }

    try {
      // 1. 加密并上传语音文件
      final Map<String, dynamic> uploadResult;
      final filename = 'voice_${DateTime.now().millisecondsSinceEpoch}';

      if (kIsWeb) {
        final blobResponse = await Dio().get<List<int>>(
          record.path,
          options: Options(responseType: ResponseType.bytes),
        );
        uploadResult = await _messageService.uploadEncryptedBytes(
          bytes: blobResponse.data!,
          filename: '$filename.wav',
          onSendProgress: onProgress,
        );
      } else {
        uploadResult = await _messageService.uploadEncryptedFile(
          XFile(record.path, name: '$filename.m4a'),
          isVoice: true,
          onSendProgress: onProgress,
        );
      }

      // 2. 构建 JSON payload（包含 URL、时长、file_key/file_iv 用于接收方解密）
      final payload = jsonEncode({
        'url': uploadResult['url'],
        'name': uploadResult['name'],
        'size': uploadResult['size'],
        'duration': record.duration,
        'file_key': uploadResult['file_key'],
        'file_iv': uploadResult['file_iv'],
      });

      // 3. 加密
      checkAccount();
      final encryptedContent = await _signalService.encryptMessage(
        plaintext: payload,
        recipientUserId: widget.contactId,
        messageType: AppConfig.messageTypeAudio,
      );

      // 4. 发送消息
      checkAccount();
      final result = await _messageService.sendMessage(
        recipientUserId: widget.contactId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeAudio,
      );

      // 5. 本地添加消息
      final message = Message(
        id: result['message_id'],
        messageKey: result['message_key'],
        senderUserId: _signalService.currentUserId!,
        senderDeviceId: AppConfig.defaultDeviceId,
        encryptedContent: encryptedContent,
        messageType: AppConfig.messageTypeAudio,
        isPreKeyMessage: false,
        sentAt: result['sent_at'],
        decryptedContent: payload,
      );

      _handleSentMessage(message, result);
      _scrollToBottom();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content:
                  Text('${_text.t('send_voice_failed')}: ${sendErrorText(e, _text)}')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isUploading = false;
          _uploadProgress = 0.0;
        });
      }
    }
  }

  /// 处理发送成功后的消息（共用逻辑）。这时页面可能已经关了，不能用 ref。
  void _handleSentMessage(Message message, Map<String, dynamic> result) {
    if (_signalService.currentUserId != message.senderUserId) return;
    if (_container.exists(conversationsProvider)) {
      _container
          .read(conversationsProvider.notifier)
          .onMessageSent(message, contactUserId: widget.contactId);
    }
    final int? conversationId =
        widget.conversationId ?? result['conversation_id'];
    if (conversationId == null) return;
    final messages =
        messagesProvider(ChatKey(conversationId, widget.contactId));
    if (_container.exists(messages)) {
      final notifier = _container.read(messages.notifier);
      notifier.addMessage(message);
      unawaited(notifier.confirmSent(message));
    }
    if (widget.conversationId == null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_text.t('message_send_success')),
          duration: const Duration(seconds: 1),
        ),
      );
      _newConversationId = conversationId;
      _openNewConversation();
    }
  }

  /// 本页打开时还没有会话，现在有了：换成带 id 的聊天页，没发出去的文字在草稿里，新页接着用。
  /// 还有排着的消息就等它们发完，失败的要能放回输入框。
  void _openNewConversation() {
    final conversationId = _newConversationId;
    if (conversationId == null ||
        _pendingSends > 0 ||
        _pendingFiles > 0 ||
        !mounted) {
      return;
    }
    // pushReplacement 替换的是最顶层路由：先关掉本页上方的菜单/对话框，换掉的才是本页。
    // 用户已经返回（退场动画还没放完）就不用换了
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    // 手机的通话页盖在本页上面：popUntil 会把它关掉，通话却还在进行，用户就没有界面可以
    // 挂断了。等通话页自己关了再换。
    // 桌面的弹窗在根导航上，popUntil 关不到：等它关了再换，否则确认了也没有效果
    if ((!DesktopLayout.enabled && _reads.covered) ||
        (DesktopLayout.enabled &&
            !(ModalRoute.of(navigator.context)?.isCurrent ?? true))) {
      Timer(const Duration(milliseconds: 300), _openNewConversation);
      return;
    }
    _newConversationId = null;
    navigator.popUntil((r) => r == route);
    final page = ChatScreen(
      conversationId: conversationId,
      contactId: widget.contactId,
      contactName: widget.contactName,
      contactAvatar: widget.contactAvatar,
      focusComposer: _messageController.text.isNotEmpty,
    );
    navigator.pushReplacement(
      // 桌面直接换，不要转场
      DesktopLayout.enabled
          ? PageRouteBuilder(
              pageBuilder: (_, __, ___) => page,
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
            )
          : MaterialPageRoute(builder: (_) => page),
    );
  }

  /// 清掉当前会话的未读并上报已读。会话不在列表里时（刚从好友页进来、列表正在重新加载，
  /// 或对话被删除后对方又发来消息）直接按会话 id 上报，上报完刷新列表，
  /// 否则正在看的消息会显示成未读，对方也看不到双勾。
  void _markCurrentConversationRead() {
    if (!mounted) return;
    if (_reads.covered) {
      _reads.schedule(); // 通话画面盖着，露出来再报
      return;
    }
    _reads.cancel();
    final cleared =
        ref.read(conversationsProvider.notifier).clearUnread(widget.contactId);
    if (cleared || widget.conversationId == null) return;
    // 只读时不上报，免得清掉另一台设备的未读
    if (_signalService.identityReadOnly) return;
    _messageService.markConversationRead(widget.conversationId!).then((_) {
      if (mounted) ref.read(conversationsProvider.notifier).refresh();
    });
  }

  bool _openingConversation = false;

  /// 查询途中又来了消息：正在查的那次可能看不到它的会话，查完再查一次
  bool _openConversationAgain = false;

  /// 本页还没有会话 id 时，从服务端会话列表按联系人找出会话，换成带 id 的聊天页。
  /// 刚收到对方消息时这个会话一定在最近更新的第一页里。
  Future<void> _openConversationFromServer() async {
    if (_openingConversation) {
      _openConversationAgain = true;
      return;
    }
    _openingConversation = true;
    try {
      final conversations = await _messageService.getConversations();
      if (!mounted) return;
      int? conversationId;
      for (final c in conversations) {
        if (c.contactUserId == widget.contactId) {
          conversationId = c.id;
          break;
        }
      }
      if (conversationId == null) return;
      _openConversationAgain = false;
      ref.invalidate(conversationsProvider);
      _newConversationId = conversationId;
      _openNewConversation();
    } catch (e) {
      debugPrint('查找会话失败: $e');
    } finally {
      _openingConversation = false;
      if (_openConversationAgain && mounted) {
        _openConversationAgain = false;
        unawaited(_openConversationFromServer());
      }
    }
  }

  // ============= 附件选择 =============

  /// 输入栏回形针弹出的附件菜单：拍照 / 相册 / 文件。
  void _showMoreMenu() {
    _dismissInputUi();
    final text = _text;

    // 上传中不能再选附件（与原附件按钮上传时禁用一致）
    VoidCallback attach(BuildContext sheet, VoidCallback pick) => () {
          Navigator.pop(sheet);
          if (_isUploading || _blockedByReadOnly()) return;
          pick();
        };

    List<Widget> options(BuildContext sheet) => [
          if (DesktopCaps.camera)
            _AttachmentOption(
              icon: Icons.camera_alt,
              label: text.t('take_photo'),
              color: Colors.blue,
              onTap: attach(sheet, _pickImageFromCamera),
            ),
          _AttachmentOption(
            icon: Icons.photo_library,
            label: text.t('pick_from_gallery'),
            color: Colors.green,
            onTap: attach(sheet, _pickImageFromGallery),
          ),
          _AttachmentOption(
            icon: Icons.insert_drive_file,
            label: text.t('attach_file'),
            color: Colors.orange,
            onTap: attach(sheet, _pickFile),
          ),
        ];

    showModalBottomSheet(
      context: context,
      constraints:
          DesktopLayout.enabled ? const BoxConstraints(maxWidth: 420) : null,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheet) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 20, 12, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [for (final w in options(sheet)) Expanded(child: w)],
            ),
          ),
        );
      },
    );
  }

  /// 联系人菜单：手机点头像，桌面点顶栏右侧的「…」。
  void _showContactMenu({Offset? anchor}) {
    _dismissInputUi();
    final text = _text;
    final friends = ref.read(friendListProvider).valueOrNull ?? [];
    final isBlocked = friends.any((f) =>
        f.userId == widget.contactId && f.status == FriendStatus.blocked);
    showAdaptiveSheet(
      context: context,
      anchor: anchor,
      builder: (sheet) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            leading: const Icon(Icons.shield_outlined),
            title: Text(text.t('safety_title')),
            onTap: () {
              Navigator.pop(sheet);
              _openContactSecurity();
            },
          ),
          if (DesktopCaps.calls)
            ...callMenuTiles(sheet, text,
                onCall: (video) => _startCall(video: video)),
          const Divider(),
          ListTile(
            leading: Icon(isBlocked ? Icons.block_outlined : Icons.block),
            title:
                Text(text.t(isBlocked ? 'friends_unblock' : 'block_user')),
            onTap: () {
              Navigator.pop(sheet);
              if (isBlocked) {
                _handleUnblockUser(text);
              } else {
                _handleBlockUser(text);
              }
            },
          ),
          ListTile(
            leading: const Icon(Icons.flag, color: Colors.red),
            title: Text(text.t('report_user'),
                style: const TextStyle(color: Colors.red)),
            onTap: () {
              Navigator.pop(sheet);
              _showReportDialog(
                context: context,
                reportedUserId: widget.contactId,
                text: text,
                theme: Theme.of(context),
              );
            },
          ),
        ],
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
    if (image != null) {
      _sendImageMessage(image);
    }
  }

  Future<void> _pickImageFromGallery() async {
    final image = await _imagePicker.pickImage(
      source: ImageSource.gallery,
      maxWidth: 1920,
      maxHeight: 1920,
      imageQuality: 85,
    );
    if (image != null) {
      _sendImageMessage(image);
    }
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

  // ============= 表情选择器 =============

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

  /// 再次点了已经打开的会话：收起盖在上面的下级页，焦点给输入框。
  void _focusComposer() {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    Navigator.of(context).popUntil((r) => r == route);
    _focusNode.requestFocus();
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

  String _formatTime(int timestamp) {
    final date = JsonUtils.dateFromSeconds(timestamp);
    return DateFormat('HH:mm').format(date);
  }

  /// 下载并打开/分享文件
  ///
  /// 支持加密文件：如果提供了 [fileKey] 和 [fileIv]，
  /// 会先下载密文再解密后保存。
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

  // ============= 举报 & 屏蔽 =============

  Future<void> _handleBlockUser(AppText text) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(text.t('block_user')),
        content: Text(
          text.t('block_user_confirm').replaceAll('{name}', widget.contactName),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(text.t('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: Text(text.t('block_user')),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      try {
        await ref
            .read(friendListProvider.notifier)
            .blockFriend(widget.contactId);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(text.t('user_blocked'))),
          );
          Navigator.pop(context); // 返回上一页
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('${text.t('block_failed')}: ${errorText(e)}')),
          );
        }
      }
    }
  }

  // ==================== 长按消息菜单 ====================

  late final ChatLocalState _local;
  String get _chatLocalKey => widget.conversationId != null
      ? 'conv_${widget.conversationId}'
      : 'contact_${widget.contactId}';
  String get _pinnedKey => _local.pinnedMessage(_chatLocalKey);
  String get _hiddenKey => _local.hiddenMessages(_chatLocalKey);

  Future<void> _loadLocalMessageState() async {
    final box = await _local.open();
    final pinnedJson = box.get(_pinnedKey);
    final hiddenList = box.get(_hiddenKey);
    if (mounted) {
      setState(() {
        if (pinnedJson is Map) {
          _pinnedMessage = Message(
            id: pinnedJson['id'] ?? 0,
            messageKey: pinnedJson['message_key'] ?? '',
            senderUserId: pinnedJson['sender_user_id'] ?? 0,
            senderDeviceId: '',
            encryptedContent: '',
            messageType: pinnedJson['message_type'] ?? 1,
            isPreKeyMessage: false,
            sentAt: pinnedJson['sent_at'] ?? 0,
            decryptedContent: pinnedJson['text'],
          );
        }
        if (hiddenList is List) {
          _hiddenMessageKeys = hiddenList.cast<String>().toSet();
        }
      });
    }
  }

  Future<void> _savePinnedMessage(Message? msg) async {
    await _local.savePinnedMessage(
        _chatLocalKey,
        msg == null
            ? null
            : {
                'id': msg.id,
                'message_key': msg.messageKey,
                'sender_user_id': msg.senderUserId,
                'message_type': msg.messageType,
                'sent_at': msg.sentAt,
                // 来源未确认的内容不落盘
                'text': msg.unconfirmedKey ? null : msg.decryptedContent,
              });
  }

  Future<void> _saveHiddenKeys() async {
    final box = await _local.open();
    await box.put(_hiddenKey, _hiddenMessageKeys.toList());
  }

  /// 长按和右键共用。[anchor] 是桌面上点击的位置（全局坐标）。
  void _showMessageActionMenu(
      BuildContext ctx, Message message, bool isMine, Offset? anchor) {
    _dismissInputUi();
    final text = _text;
    final hasText = nonTextPreviewKey(message.messageType) == null &&
        message.decryptedContent != null &&
        message.decryptedContent!.trim().isNotEmpty;
    final attachment = DesktopLayout.enabled &&
            (message.messageType == AppConfig.messageTypeFile ||
                message.messageType == AppConfig.messageTypeImage)
        ? AttachmentPayload.parse(message.decryptedContent)
        : null;
    showAdaptiveSheet(
      context: ctx,
      anchor: anchor,
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasText)
              ListTile(
                leading: const Icon(Icons.copy),
                title: Text(text.t('copy')),
                onTap: () async {
                  Navigator.pop(sheetCtx);
                  await MessageClipboard.copy(message.decryptedContent!);
                  if (ctx.mounted) {
                    ScaffoldMessenger.of(ctx).showSnackBar(
                      SnackBar(
                        content: Text(text.t('copied_to_clipboard')),
                        duration: const Duration(seconds: 1),
                      ),
                    );
                  }
                },
              ),
            if (attachment != null && attachment.isTrusted)
              ListTile(
                leading: const Icon(Icons.folder_open),
                title: Text(text.t('desktop_reveal_in_finder')),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _revealAttachment(attachment);
                },
              ),
            ListTile(
              leading: const Icon(Icons.push_pin),
              title: Text(
                _pinnedMessage?.id == message.id
                    ? text.t('msg_unpin')
                    : text.t('msg_pin'),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                _togglePinMessage(message);
              },
            ),
            if (!isMine)
              ListTile(
                leading: const Icon(Icons.flag, color: Colors.red),
                title: Text(text.t('report_message'),
                    style: const TextStyle(color: Colors.red)),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _showReportDialog(
                    context: ctx,
                    reportedUserId: message.senderUserId,
                    text: text,
                    theme: Theme.of(ctx),
                    messageId: message.id,
                  );
                },
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.red),
              title: Text(text.t('msg_delete'),
                  style: const TextStyle(color: Colors.red)),
              onTap: () {
                Navigator.pop(sheetCtx);
                _showDeleteDialog(ctx, message, isMine);
              },
            ),
          ],
        ),
      ),
    );
  }

  void _togglePinMessage(Message message) {
    setState(() {
      if (_pinnedMessage?.id == message.id) {
        _pinnedMessage = null;
      } else {
        _pinnedMessage = message;
      }
    });
    _savePinnedMessage(_pinnedMessage);
  }

  /// 删除单条消息（参照 Telegram）：默认只为我删除；勾选「为我和对方删除」后，
  /// 自己发的、对方发的都能从双方的聊天里删掉。还没发到服务器的消息（id 无效）只能本机删。
  void _showDeleteDialog(BuildContext ctx, Message message, bool isMine) {
    final text = _text;
    final canDeleteForBoth = message.id > 0;
    var alsoForOther = false;
    showDialog(
      context: ctx,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          title: Text(text.t('msg_delete')),
          content: canDeleteForBoth
              ? CheckboxListTile(
                  value: alsoForOther,
                  onChanged: (v) =>
                      setDialogState(() => alsoForOther = v ?? false),
                  title: Text(text
                      .t('conv_delete_also_for')
                      .replaceAll('{name}', widget.contactName)),
                  controlAffinity: ListTileControlAffinity.leading,
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                )
              : null,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: Text(text.t('cancel')),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(dialogCtx);
                if (alsoForOther) {
                  _deleteMessageForEveryone(ctx, message);
                } else {
                  _hideMessageLocally(message);
                }
              },
              child: Text(text.t('conv_delete'),
                  style: const TextStyle(color: Colors.red)),
            ),
          ],
        ),
      ),
    );
  }

  void _hideMessageLocally(Message message) {
    setState(() {
      _hiddenMessageKeys.add(message.messageKey);
      if (_pinnedMessage?.id == message.id ||
          _pinnedMessage?.messageKey == message.messageKey) {
        _pinnedMessage = null;
        _savePinnedMessage(null);
      }
    });
    _saveHiddenKeys();
    if (widget.conversationId != null) {
      ref
          .read(messagesProvider(_chatKey).notifier)
          .removeMessage(message.id, messageKey: message.messageKey);
    }
  }

  Future<void> _deleteMessageForEveryone(
      BuildContext ctx, Message message) async {
    try {
      await _messageService.deleteMessageForEveryone(message.id);
      if (mounted && widget.conversationId != null) {
        ref.read(messagesProvider(_chatKey).notifier).removeMessage(message.id);
        // 正在进行的同步可能还带着这一条，按事件再删一次
        ref.read(syncCoordinatorProvider).requestEvents();
        if (_pinnedMessage?.id == message.id) {
          setState(() => _pinnedMessage = null);
          _savePinnedMessage(null);
        }
        showSnackBar(ctx, _text.t('msg_deleted'));
      }
    } catch (e) {
      if (mounted) {
        showSnackBar(ctx, _text.t('msg_delete_failed'));
      }
    }
  }

  Widget _buildPinnedBar(ThemeData theme) {
    final pinned = _pinnedMessage!;
    final previewKey = nonTextPreviewKey(pinned.messageType);
    final preview = previewKey != null
        ? _text.t(previewKey)
        : pinned.unconfirmedKey
            ? _text.t('msg_unconfirmed_key')
            : pinned.decryptedContent ?? _text.t('preview_encrypted_message');
    return GlassSurface(
      radius: 16,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.push_pin, size: 16, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                truncatePreview(preview, 50),
                style: theme.textTheme.bodySmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            ChatComposerStyle.clickable(
              GestureDetector(
                onTap: () {
                  setState(() => _pinnedMessage = null);
                  _savePinnedMessage(null);
                },
                child: Icon(Icons.close,
                    size: 16, color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== 举报消息 ====================

  Future<void> _showReportDialog({
    required BuildContext context,
    required int reportedUserId,
    required AppText text,
    required ThemeData theme,
    int? messageId,
  }) async {
    String? selectedReason;
    final descriptionController = TextEditingController();

    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(text.t('report_user')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text.t('report_reason_label'),
                    style: theme.textTheme.bodyMedium),
                const SizedBox(height: 8),
                ...['spam', 'harassment', 'inappropriate', 'other'].map(
                  (reason) => RadioListTile<String>(
                    value: reason,
                    groupValue: selectedReason,
                    title: Text(text.t('report_reason_$reason')),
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
                    labelText: text.t('report_description'),
                    hintText: text.t('report_description_hint'),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(text.t('cancel')),
            ),
            TextButton(
              onPressed: selectedReason == null
                  ? null
                  : () => Navigator.pop(dialogContext, true),
              child: Text(text.t('report_submit')),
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
            SnackBar(content: Text(text.t('report_submitted'))),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('${text.t('report_failed')}: ${errorText(e)}')),
          );
        }
      }
    }
  }

  // ============= UI 构建 =============

  void _endRecording() {
    setState(() => _isRecording = false);
    if (DesktopLayout.enabled) _focusNode.requestFocus();
  }

  Widget _buildInputArea(ThemeData theme, AppText text) {
    // 录音模式：显示录音控制面板替换整个输入栏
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
            // 上传进度指示器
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
                  onPressed: _showMoreMenu,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ChatComposerStyle.inputPill(
                    theme: theme,
                    controller: _messageController,
                    focusNode: _focusNode,
                    hintText: text.t('input_message_hint'),
                    showEmojiPicker: _showEmojiPicker,
                    onToggleEmoji: _toggleEmojiPicker,
                    onSubmitted: _sendMessage,
                    recipient: widget.contactName,
                    onFiles: sendLocalFiles,
                  ),
                ),
                const SizedBox(width: 8),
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
            if (_blockedByReadOnly()) return;
            setState(() => _isRecording = true);
          },
        );
      },
    );
  }

  /// 桌面右栏很宽时，消息、顶栏、输入栏收在中间一列。手机为 0。
  EdgeInsets get _sideInset => EdgeInsets.symmetric(
      horizontal: ChatComposerStyle.sideInset(context));

  /// 悬浮顶栏一行的高度（不含状态栏）：44 的玻璃控件 + 上下留白。
  static const double _headerRowHeight = 52;

  /// 顶部悬浮层（顶栏 + 置顶条 + 加密提示条）的总高度，消息列表据此留出顶部空白。
  /// 顶部浮层渲染后的实际高度（随置顶条、皮肤、系统字号变化），由 [_measureTopOverlay] 回填。
  final _topOverlayKey = GlobalKey();
  double? _measuredTopOverlay;

  void _measureTopOverlay() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final h = _topOverlayKey.currentContext?.size?.height;
      if (h != null && (h - (_measuredTopOverlay ?? -1)).abs() > 0.5) {
        setState(() => _measuredTopOverlay = h);
      }
    });
  }

  double _topOverlayHeight(BuildContext context) {
    if (_measuredTopOverlay != null) return _measuredTopOverlay!;
    // 首帧尚未测量：按各部分的大致高度估算，下一帧换成实测值。
    var h = MediaQuery.paddingOf(context).top + _headerRowHeight;
    if (_pinnedMessage != null) h += 46;
    if (_showSecurityBar) h += 40; // 加密提示胶囊
    return h;
  }

  /// 桌面把加密和验证状态并进顶栏胶囊，只在公钥有问题时才单独显示阻断横幅。
  bool get _showSecurityBar =>
      !DesktopLayout.enabled ||
      ref.watch(contactKeyStateProvider(widget.contactId)).blocked;

  /// 参照 Telegram（iOS 26）：不铺整条顶栏，左侧圆形返回键、中间名字胶囊、右侧头像，
  /// 都以玻璃底浮在聊天内容上；消息可以滚到它们下面。
  Widget _buildTopOverlay(ThemeData theme, AppText text) {
    return Padding(
      padding: EdgeInsets.only(top: MediaQuery.paddingOf(context).top) +
          _sideInset,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: _headerRowHeight,
            child: _buildAppBar(theme, text),
          ),
          if (_pinnedMessage != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 2, 10, 0),
              child: _buildPinnedBar(theme),
            ),
          // 加密状态行做成 Telegram 置顶条那样的玻璃胶囊（两套皮肤都显示）。
          if (_showSecurityBar)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
              child: _buildSecurityBar(theme, text),
            ),
        ],
      ),
    );
  }

  /// 加密状态和验证状态，点击进安全码页。公钥有未确认的变更时换成阻断横幅。
  Widget _buildSecurityBar(ThemeData theme, AppText text) {
    final colors = theme.colorScheme;
    final state = ref.watch(contactKeyStateProvider(widget.contactId));
    if (state.blocked) {
      final desktop = DesktopLayout.enabled;
      final banner = Material(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: _openContactSecurity,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              mainAxisSize: desktop ? MainAxisSize.min : MainAxisSize.max,
              children: [
                Icon(Icons.gpp_maybe_outlined,
                    size: 20, color: colors.onErrorContainer),
                const SizedBox(width: 10),
                Flexible(
                  fit: desktop ? FlexFit.loose : FlexFit.tight,
                  child: Text(
                    text
                        .t(state.unreadable
                            ? 'contact_key_unreadable_banner'
                            : 'contact_key_changed_banner')
                        .replaceAll('{name}', widget.contactName),
                    style: TextStyle(
                        fontSize: 13, color: colors.onErrorContainer),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      // 桌面右栏很宽，横幅按内容收住并居中
      return desktop
          ? Center(
              child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 480),
                  child: banner),
            )
          : banner;
    }
    final verified = state.status == ContactKeyStatus.verified;
    return ChatComposerStyle.clickable(GestureDetector(
      onTap: _openContactSecurity,
      behavior: HitTestBehavior.opaque,
      child: GlassSurface(
        radius: 16,
        child: EncryptionHairline(
          text: text
              .t('sonar_chat_e2ee')
              .replaceAll('{name}', widget.contactName),
          divider: false,
          padding: const EdgeInsets.fromLTRB(14, 9, 14, 9),
          trailing: Text(
            contactKeyStatusText(state.status, text),
            style: TextStyle(
              fontSize: 11.5,
              color: verified ? colors.primary : colors.onSurfaceVariant,
            ),
          ),
        ),
      ),
    ));
  }

  Future<void> _startCall({required bool video}) async {
    final called = await startCall(
      context,
      _text,
      contactId: widget.contactId,
      contactName: widget.contactName,
      contactAvatar: widget.contactAvatar,
      video: video,
    );
    if (!called || !mounted) return;
    if (widget.conversationId != null) {
      ref.read(messagesProvider(_chatKey).notifier).loadMessages();
    } else {
      // 通话记录是这个会话的第一条消息
      unawaited(_openConversationFromServer());
    }
  }

  Widget _buildAppBar(ThemeData theme, AppText text) {
    // 参照 Telegram：名字 + 在线状态放在居中的玻璃胶囊里，头像放右侧；
    // 安全码、通话、拉黑、举报都在联系人菜单里（_showContactMenu）。
    // 只订阅当前联系人的在线状态：好友列表会随任何一个好友的上下线事件更新，
    // 整个 watch 的话每条事件都会让整个聊天页（含消息列表）重建
    final (isOnline, lastSeenAt) = ref.watch(
        friendListProvider.select<(bool?, DateTime?)>((friends) {
      for (final f in friends.valueOrNull ?? const <Friend>[]) {
        if (f.userId == widget.contactId) return (f.isOnline, f.lastSeenAt);
      }
      return (null, null);
    }));
    final online = isOnlineNow(lastSeenAt, online: isOnline);
    // 两套皮肤都用 SkinAvatar：有图铺图，无图按 seed 取色的字母头像。
    final avatar = SkinAvatar(
      seed: contactAvatarSeedOf(context, widget.contactId),
      label: widget.contactName[0].toUpperCase(),
      size: ChatComposerStyle.buttonSize,
      fontSize: 17,
      avatarUrl: widget.contactAvatar,
    );
    final backButton = ComposerCircleButton(
      icon: Icons.arrow_back_ios_new_rounded,
      iconColor: theme.colorScheme.onSurface,
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: () => Navigator.pop(context),
    );
    final presence = formatLastSeen(lastSeenAt, text, online: isOnline);
    if (DesktopLayout.enabled) {
      final colors = theme.colorScheme;
      final keyState = ref.watch(contactKeyStateProvider(widget.contactId));
      return ChatDesktopHeader(
        backButton:
            DesktopNav.showBackButton(context) ? backButton : null,
        avatar: avatar,
        title: widget.contactName,
        subtitle: presence,
        subtitleColor: online ? colors.primary : null,
        detail: keyState.blocked
            ? null
            : text
                .t('sonar_chat_e2ee')
                .replaceAll('{name}', widget.contactName),
        status: contactKeyStatusText(keyState.status, text),
        statusColor: keyState.blocked
            ? colors.error
            : keyState.status == ContactKeyStatus.verified
                ? colors.primary
                : theme.brightness == Brightness.dark
                    ? const Color(0xFFFFB74D)
                    : const Color(0xFF9A5B00),
        onTap: _openContactSecurity,
        actions: [
          Builder(
            builder: (button) => ComposerCircleButton(
              icon: Icons.more_horiz_rounded,
              iconColor: colors.onSurface,
              tooltip: MaterialLocalizations.of(context).showMenuTooltip,
              onPressed: () {
                final box = button.findRenderObject()! as RenderBox;
                _showContactMenu(
                    anchor: box.localToGlobal(
                        box.size.bottomRight(const Offset(0, 6))));
              },
            ),
          ),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Row(
        children: [
          backButton,
          const SizedBox(width: 10),
          Expanded(
            child: Center(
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
                          widget.contactName,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.onSurface,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          presence,
                          style: TextStyle(
                            fontSize: 12,
                            color: online
                                ? theme.colorScheme.primary
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          GestureDetector(
            onTap: _showContactMenu,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: ChatComposerStyle.shadow(theme),
              ),
              child: avatar,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _handleUnblockUser(AppText text) async {
    try {
      await ref
          .read(friendListProvider.notifier)
          .unblockFriend(widget.contactId);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(text.t('friends_unblock_success'))),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${text.t('friends_action_failed')}: ${errorText(e)}')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final chatBackground =
        theme.extension<ChatBubbleMeta>()?.chatBackgroundColor;

    // 如果没有传入 conversationId，允许直接发送消息（会自动创建会话）
    if (widget.conversationId == null) {
      return Scaffold(
        backgroundColor: chatBackground,
        body: _buildChatBody(
          theme,
          text,
          GestureDetector(
            onTap: _dismissInputUi,
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: EdgeInsets.only(top: _topOverlayHeight(context)),
              child: EmptyState(
                icon: Icons.chat_bubble_rounded,
                title: text.t('chat_start_new_conversation'),
                subtitle: text.t('chat_send_first_message'),
              ),
            ),
          ),
        ),
      );
    }

    final messagesAsync = ref.watch(messagesProvider(_chatKey));
    final topOverlayHeight = _topOverlayHeight(context);

    return Scaffold(
      backgroundColor: chatBackground,
      body: _buildChatBody(
        theme,
        text,
        // 消息列表（点击此区域关闭键盘，不影响输入栏按钮）
        GestureDetector(
          onTap: _dismissInputUi,
          behavior: HitTestBehavior.opaque,
          child: messagesAsync.when(
            data: (allMessages) {
              final messages = _hiddenMessageKeys.isEmpty
                  ? allMessages
                  : allMessages
                      .where((m) => !_hiddenMessageKeys.contains(m.messageKey))
                      .toList();
              if (messages.isEmpty) {
                return Padding(
                  padding: EdgeInsets.only(top: topOverlayHeight),
                  child: EmptyState(
                    icon: Icons.chat_bubble_rounded,
                    title: text.t('no_messages'),
                    subtitle: text.t('start_chatting'),
                  ),
                );
              }

              return ListView.builder(
                controller: _scrollController,
                // 触控板滚动也算拖动，桌面滚动消息时焦点要留在输入框
                keyboardDismissBehavior: DesktopLayout.enabled
                    ? ScrollViewKeyboardDismissBehavior.manual
                    : ScrollViewKeyboardDismissBehavior.onDrag,
                reverse: true,
                // 顶部留出悬浮顶栏的高度，最早的消息滚到底时不会被顶栏挡住。
                padding:
                    EdgeInsets.fromLTRB(16, topOverlayHeight + 8, 16, 16) +
                        _sideInset,
                itemCount: messages.length,
                itemBuilder: (context, index) {
                  final message = messages[index];
                  // 以「发送者是否为当前用户」判断左右（与 AuthService.getCurrentUserId 统一 int 类型，避免 iOS/H5 差异）
                  // currentUserId 未就绪时回退为「发送者 != 联系人」
                  final currentUserId = ref.watch(userIdProvider);
                  final isMine = currentUserId != null
                      ? message.senderUserId == currentUserId
                      : message.senderUserId != widget.contactId;

                  // reverse 列表：index + 1 是更早的一条；跨天时在这条上方插日期条
                  final sentDate = JsonUtils.dateFromSeconds(message.sentAt);
                  final olderDate = index + 1 < messages.length
                      ? JsonUtils.dateFromSeconds(messages[index + 1].sentAt)
                      : null;
                  final bubble = _MessageBubble(
                    key: ValueKey('${message.messageKey}_${message.id}'),
                    message: message,
                    isMine: isMine,
                    formatTime: _formatTime,
                    onDownloadFile: _downloadAndOpenFile,
                    isDownloading: _isDownloading,
                    text: text,
                    onReport: isMine
                        ? null
                        : () => _showReportDialog(
                              context: context,
                              reportedUserId: message.senderUserId,
                              text: text,
                              theme: theme,
                              messageId: message.id,
                            ),
                    onMenu: (msg, mine, anchor) =>
                        _showMessageActionMenu(context, msg, mine, anchor),
                    onViewUnconfirmed: _askViewUnconfirmed,
                    onCallBack: DesktopCaps.calls
                        ? (video) {
                            _dismissInputUi();
                            _startCall(video: video);
                          }
                        : null,
                  );
                  if (olderDate != null &&
                      DateUtils.isSameDay(sentDate, olderDate)) {
                    return bubble;
                  }
                  return Column(
                    children: [
                      ChatDateSeparator(
                        date: sentDate,
                        language: language,
                        text: text,
                      ),
                      bubble,
                    ],
                  );
                },
              );
            },
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (error, stack) => Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.error_outline,
                      size: 64, color: theme.colorScheme.error),
                  const SizedBox(height: 16),
                  Text('${text.t('load_failed')}: ${errorText(error)}'),
                  const SizedBox(height: 16),
                  ElevatedButton(
                    onPressed: () => ref
                        .read(messagesProvider(_chatKey).notifier)
                        .loadMessages(),
                    child: Text(text.t('retry')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 会话页主体：消息区铺满（可滚到悬浮顶栏下面），顶栏浮在上层，下面接输入栏和表情面板。
  Widget _buildChatBody(ThemeData theme, AppText text, Widget content) {
    _measureTopOverlay();
    return AnnotatedRegion<SystemUiOverlayStyle>(
      // 没有 AppBar 后由这里决定状态栏文字颜色，避免浅色背景上出现白字。
      value: theme.brightness == Brightness.dark
          ? SystemUiOverlayStyle.light
          : SystemUiOverlayStyle.dark,
      child: ChatDropRegion(
        recipient: widget.contactName,
        onFiles: sendLocalFiles,
        child: AppSkin.background(
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(child: content),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: KeyedSubtree(
                        key: _topOverlayKey,
                        child: _buildTopOverlay(theme, text),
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
    );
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
          Text(
            label,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    ));
  }
}

// ============= 消息气泡组件 =============

class _MessageBubble extends StatefulWidget {
  final Message message;
  final bool isMine;
  final String Function(int) formatTime;
  final Future<void> Function(AttachmentPayload payload) onDownloadFile;
  final bool isDownloading;
  final AppText text;
  final VoidCallback? onReport;

  /// 长按或右键，[anchor] 是桌面上点击的位置
  final void Function(Message message, bool isMine, Offset? anchor)? onMenu;
  final void Function(Message message)? onViewUnconfirmed;

  /// 点通话记录回拨，为空的不能点
  final void Function(bool video)? onCallBack;

  const _MessageBubble({
    super.key,
    required this.message,
    required this.isMine,
    required this.formatTime,
    required this.onDownloadFile,
    this.isDownloading = false,
    required this.text,
    this.onReport,
    this.onMenu,
    this.onViewUnconfirmed,
    this.onCallBack,
  });

  @override
  State<_MessageBubble> createState() => _MessageBubbleState();
}

class _MessageBubbleState extends State<_MessageBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl;
  late final Animation<double> _opacity;
  late final Animation<Offset> _slide;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      duration: const Duration(milliseconds: 200),
      vsync: this,
    );
    _opacity = CurvedAnimation(parent: _animCtrl, curve: Curves.easeOut);
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.15),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _animCtrl, curve: Curves.easeOutCubic));

    final ageMs =
        DateTime.now().millisecondsSinceEpoch - widget.message.sentAt * 1000;
    if (ageMs < 3000) {
      _animCtrl.forward();
    } else {
      _animCtrl.value = 1.0;
    }
  }

  @override
  void dispose() {
    _animCtrl.dispose();
    super.dispose();
  }

  void _openMenu([Offset? anchor]) =>
      widget.onMenu?.call(widget.message, widget.isMine, anchor);

  AttachmentPayload? get _attachment =>
      AttachmentPayload.parse(widget.message.decryptedContent);

  /// 气泡下方的标注。
  Widget _buildNote(String key, Color color) => Padding(
        padding: const EdgeInsets.fromLTRB(6, 3, 6, 0),
        child: Text(
          widget.text.t(key),
          style: TextStyle(fontSize: 11, color: color),
        ),
      );

  bool get _isUnencryptedAttachment =>
      const {
        AppConfig.messageTypeImage,
        AppConfig.messageTypeFile,
        AppConfig.messageTypeAudio,
      }.contains(widget.message.messageType) &&
      _attachment?.isEncrypted == false;

  /// 格式化文件大小
  String _formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  BorderRadius _bubbleBorderRadius([ChatBubbleMeta? meta]) {
    final r = meta?.bubbleRadius ?? 18.0;
    final t = meta?.tailRadius ?? 6.0;
    return BorderRadius.only(
      topLeft: Radius.circular(r),
      topRight: Radius.circular(r),
      bottomLeft: Radius.circular(widget.isMine ? r : t),
      bottomRight: Radius.circular(widget.isMine ? t : r),
    );
  }

  _BubbleTheme _bubbleTheme(ThemeData theme) {
    final meta = theme.extension<ChatBubbleMeta>();
    if (meta != null) {
      if (widget.isMine) {
        return _BubbleTheme(
          decoration: BoxDecoration(
            color: meta.sentBgColor,
            border: meta.sentBorderColor != null
                ? Border.all(
                    color: meta.sentBorderColor!,
                    width: 0.8,
                  )
                : null,
            borderRadius: _bubbleBorderRadius(meta),
            boxShadow: meta.sentShadow,
          ),
          textColor: meta.sentTextColor,
          secondaryTextColor: meta.sentMetaColor,
          metaColor: meta.sentMetaColor,
          // 已读勾与时间同色，靠单勾/双勾区分（参照 Telegram）
          statusActiveColor: meta.sentMetaColor,
          iconTint: meta.sentTextColor,
        );
      }
      return _BubbleTheme(
        decoration: BoxDecoration(
          color: meta.receivedBgColor,
          border: meta.receivedBorderColor != null
              ? Border.all(
                  color: meta.receivedBorderColor!,
                  width: 0.8,
                )
              : null,
          borderRadius: _bubbleBorderRadius(meta),
          boxShadow: meta.receivedShadow,
        ),
        textColor: meta.receivedTextColor,
        secondaryTextColor: meta.receivedMetaColor,
        metaColor: meta.receivedMetaColor,
        statusActiveColor: meta.receivedTextColor.withValues(alpha: 0.9),
        iconTint: meta.receivedTextColor,
      );
    }

    if (widget.isMine) {
      return _BubbleTheme(
        decoration: BoxDecoration(
          color: const Color(0xFF9FE870),
          border: Border.all(color: const Color(0xFF86CF5A)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.10),
              blurRadius: 10,
              offset: const Offset(0, 4),
            ),
          ],
          borderRadius: _bubbleBorderRadius(),
        ),
        textColor: Colors.black,
        secondaryTextColor: Colors.black.withValues(alpha: 0.62),
        metaColor: Colors.black.withValues(alpha: 0.62),
        statusActiveColor: Colors.black.withValues(alpha: 0.82),
        iconTint: Colors.black,
      );
    }

    return _BubbleTheme(
      decoration: BoxDecoration(
        color: const Color(0xFFF7F7F7),
        border: Border.all(color: const Color(0xFFD9D9D9)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
        borderRadius: _bubbleBorderRadius(),
      ),
      textColor: Colors.black,
      secondaryTextColor: Colors.black.withValues(alpha: 0.62),
      metaColor: Colors.black.withValues(alpha: 0.62),
      statusActiveColor: Colors.black.withValues(alpha: 0.82),
      iconTint: Colors.black,
    );
  }

  @override
  Widget build(BuildContext context) {
    final desktop = DesktopLayout.enabled;
    return FadeTransition(
      opacity: _opacity,
      child: SlideTransition(
        position: _slide,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            mainAxisAlignment:
                widget.isMine ? MainAxisAlignment.end : MainAxisAlignment.start,
            children: [
              Flexible(
                child: GestureDetector(
                  onLongPress: desktop ? null : _openMenu,
                  onLongPressStart: desktop
                      ? (details) => _openMenu(details.globalPosition)
                      : null,
                  onSecondaryTapUp: desktop
                      ? (details) => _openMenu(details.globalPosition)
                      : null,
                  child: Column(
                    crossAxisAlignment: widget.isMine
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.start,
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(
                            maxWidth:
                                ChatComposerStyle.bubbleMaxWidth(context)),
                        child: _buildContent(context, Theme.of(context)),
                      ),
                      if (widget.message.unconfirmedKey &&
                          widget.message.decryptedContent != null)
                        _buildNote('msg_unconfirmed_label',
                            Theme.of(context).colorScheme.error),
                      if (_isUnencryptedAttachment)
                        _buildNote('attachment_unencrypted',
                            Theme.of(context).colorScheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMeta(ThemeData theme, _BubbleTheme bubbleTheme,
      {bool overlay = false}) {
    final textStyle = theme.textTheme.bodySmall?.copyWith(
      color: overlay ? Colors.white : bubbleTheme.metaColor,
      fontSize: 10,
      fontWeight: FontWeight.w500,
    );

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(widget.formatTime(widget.message.sentAt), style: textStyle),
        if (widget.isMine) ...[
          const SizedBox(width: 4),
          // 参照 Telegram：单勾 = 已发送，双勾 = 对方已读
          Icon(
            widget.message.isRead ? Icons.done_all : Icons.done,
            size: 13,
            color: overlay
                ? Colors.white
                : widget.message.isRead
                    ? bubbleTheme.statusActiveColor
                    : bubbleTheme.metaColor,
          ),
        ],
      ],
    );
  }

  Widget _buildContent(BuildContext context, ThemeData theme) {
    if (widget.message.unconfirmedKey &&
        widget.message.decryptedContent == null) {
      return ChatComposerStyle.clickable(GestureDetector(
        onTap: () => widget.onViewUnconfirmed?.call(widget.message),
        child: _buildTextContent(context, theme,
            placeholder: widget.text.t('msg_unconfirmed_key')),
      ));
    }
    switch (widget.message.messageType) {
      case AppConfig.messageTypeImage:
        return _buildImageContent(context, theme);
      case AppConfig.messageTypeFile:
        return _buildFileContent(context, theme);
      case AppConfig.messageTypeAudio:
        return _buildVoiceContent(context, theme);
      case AppConfig.messageTypeCall:
        return _buildCallContent(context, theme);
      case AppConfig.messageTypeSticker:
        return _buildStickerContent(context, theme);
      default:
        return _buildTextContent(context, theme);
    }
  }

  Widget _buildCallContent(BuildContext context, ThemeData theme) {
    final bubbleTheme = _bubbleTheme(theme);
    final callData = tryDecodeJsonObject(widget.message.decryptedContent);

    final connected = callData?['connected'] == true;
    final duration = nonNegativeInt(callData?['duration'],
        max: maxDurationSeconds);
    final reason = callData?['reason'];
    // 没有这一项的都是语音，包括旧版本发的
    final video = callData?['media'] == 'video';

    String statusText;
    IconData icon;
    Color iconColor;

    if (connected) {
      statusText = _formatCallDuration(duration);
      icon = video ? Icons.videocam : Icons.call;
      iconColor = Colors.green;
    } else if (reason == 'rejected') {
      statusText = widget.text.t('call_record_rejected');
      icon = video ? Icons.missed_video_call : Icons.call_missed;
      iconColor = Colors.orange;
    } else if (reason == 'timeout' ||
        reason == 'offline' ||
        // 对方提前挂断或没拨通，对我来说都是未接，与通话页一致
        (!widget.isMine &&
            callData?['connected'] == false &&
            reason != 'busy')) {
      statusText = widget.text.t(
          widget.isMine ? 'call_record_no_answer' : 'call_record_missed');
      icon = video ? Icons.missed_video_call : Icons.call_missed;
      iconColor = Colors.orange;
    } else if (reason == 'busy') {
      // 记录由主叫发出：我收到的，忙线的是我自己
      statusText = widget.text.t(
          widget.isMine ? 'call_record_busy' : 'call_record_busy_self');
      icon = video ? Icons.videocam_off : Icons.phone_disabled;
      iconColor = Colors.orange;
    } else {
      statusText = widget.text.t('call_record_cancelled');
      icon = video ? Icons.videocam_off : Icons.call_end;
      iconColor = Colors.red;
    }

    final bubble = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: bubbleTheme.decoration,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Padding(
            padding: EdgeInsets.only(
              right: widget.isMine ? 58 : 46,
              bottom: 2,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 20, color: iconColor),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '${widget.text.t(video ? 'call_video' : 'call_voice')}'
                    ' · $statusText',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: bubbleTheme.textColor,
                      height: 1.1,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            right: 2,
            bottom: -1,
            child: _buildMeta(theme, bubbleTheme),
          ),
        ],
      ),
    );
    final callBack = widget.onCallBack;
    if (callBack == null) return bubble;
    return ChatComposerStyle.clickable(GestureDetector(
      onTap: () => callBack(video),
      child: bubble,
    ));
  }

  String _formatCallDuration(int seconds) {
    if (seconds < 60) {
      return '$seconds秒';
    }

    final minutes = seconds ~/ 60;
    final remainingSeconds = seconds % 60;
    if (remainingSeconds == 0) {
      return '$minutes分';
    }

    return '$minutes分$remainingSeconds秒';
  }

  /// 贴纸消息显示的大小（参照 Telegram，不带气泡）。
  static const double _stickerSize = 140;

  /// 贴纸：不带气泡的大图，时间和已读勾放在右下角的半透明胶囊里（参照 Telegram）。
  /// 解析不了、或本机没有这张贴纸（比如新版本才有的组）时，显示「[贴纸]」文字气泡。
  Widget _buildStickerContent(BuildContext context, ThemeData theme) {
    if (widget.message.decryptedContent == null) {
      return _buildTextContent(context, theme);
    }
    final sticker = StickerCodec.decode(widget.message.decryptedContent);
    if (sticker == null) {
      return _buildTextContent(context, theme,
          placeholder: widget.text.t('preview_sticker'));
    }
    return SizedBox(
      width: _stickerSize,
      height: _stickerSize,
      child: Stack(
        children: [
          StickerImage(sticker: sticker, size: _stickerSize),
          _buildImageMetaOverlay(theme, _bubbleTheme(theme)),
        ],
      ),
    );
  }

  /// 文本消息气泡。[placeholder] 非空时显示它，而不是消息内容。
  Widget _buildTextContent(BuildContext context, ThemeData theme,
      {String? placeholder}) {
    final content = placeholder ??
        widget.message.decryptedContent ??
        widget.text.t('preview_encrypted_message');
    final bubbleTheme = _bubbleTheme(theme);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: bubbleTheme.decoration,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Padding(
            padding: EdgeInsets.only(
              right: widget.isMine ? 56 : 44,
              bottom: 2,
            ),
            child: Text(
              content,
              style: TextStyle(
                color: bubbleTheme.textColor,
                fontSize: 16,
                height: 1.15,
              ),
            ),
          ),
          Positioned(
            right: 2,
            bottom: -1,
            child: _buildMeta(theme, bubbleTheme),
          ),
        ],
      ),
    );
  }

  Widget _buildImageMetaOverlay(ThemeData theme, _BubbleTheme bubbleTheme) {
    return Positioned(
      right: 8,
      bottom: 8,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(12),
        ),
        child: _buildMeta(theme, bubbleTheme, overlay: true),
      ),
    );
  }

  /// 附件地址不在本服务上：不加载，也不能点开。
  Widget _buildUntrusted(BuildContext context, ThemeData theme) =>
      _buildTextContent(context, theme,
          placeholder: widget.text.t('attachment_untrusted'));

  /// 语音消息气泡
  Widget _buildVoiceContent(BuildContext context, ThemeData theme) {
    final payload = _attachment;
    if (payload == null) {
      return _buildTextContent(context, theme); // fallback
    }
    if (!payload.isTrusted) return _buildUntrusted(context, theme);

    return ChatComposerStyle.clickable(VoiceMessageBubble(
      audioUrl: payload.url,
      duration: payload.duration,
      isMine: widget.isMine,
      fileKey: payload.fileKey,
      fileIv: payload.fileIv,
      fileName: payload.name,
      decoration: _bubbleTheme(theme).decoration,
      foregroundColor: _bubbleTheme(theme).iconTint,
      secondaryColor: _bubbleTheme(theme).secondaryTextColor,
      footer: _buildMeta(theme, _bubbleTheme(theme)),
    ));
  }

  /// 图片消息气泡
  Widget _buildImageContent(BuildContext context, ThemeData theme) {
    final payload = _attachment;
    if (payload == null) {
      return _buildTextContent(context, theme); // fallback
    }
    if (!payload.isTrusted) return _buildUntrusted(context, theme);

    return ChatComposerStyle.clickable(GestureDetector(
      onTap: () => openChatImage(context,
          payload: payload, heroTag: 'img_${widget.message.id}'),
      child: Container(
        constraints: DesktopLayout.enabled
            ? const BoxConstraints(maxWidth: 320, maxHeight: 360)
            : const BoxConstraints(maxWidth: 220, maxHeight: 300),
        decoration: BoxDecoration(
          borderRadius: _bubbleBorderRadius(
              Theme.of(context).extension<ChatBubbleMeta>()),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            Hero(
              tag: 'img_${widget.message.id}',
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
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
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
                      Text(widget.text.t('image_load_failed'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          )),
                    ],
                  ),
                ),
              ),
            ),
            _buildImageMetaOverlay(theme, _bubbleTheme(theme)),
          ],
        ),
      ),
    ));
  }

  /// 文件消息气泡
  Widget _buildFileContent(BuildContext context, ThemeData theme) {
    final payload = _attachment;
    if (payload == null) {
      return _buildTextContent(context, theme); // fallback
    }
    if (!payload.isTrusted) return _buildUntrusted(context, theme);
    final bubbleTheme = _bubbleTheme(theme);
    final name = displayFileName(payload.name,
        fallback: widget.text.t('unknown_file'));

    return ChatComposerStyle.clickable(GestureDetector(
      onTap: () {
        if (!widget.isDownloading) widget.onDownloadFile(payload);
      },
      child: Container(
        padding: const EdgeInsets.all(12),
        constraints: const BoxConstraints(maxWidth: 260),
        decoration: bubbleTheme.decoration,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: bubbleTheme.iconTint.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    _getFileIcon(name),
                    color: bubbleTheme.iconTint,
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
                          color: bubbleTheme.textColor,
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                        ),
                        // 不截尾：名字已限长，截掉的会是真实后缀
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _formatFileSize(payload.size),
                        style: TextStyle(
                          color: bubbleTheme.secondaryTextColor,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                widget.isDownloading
                    ? SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: bubbleTheme.iconTint.withValues(alpha: 0.75),
                        ),
                      )
                    : Icon(
                        Icons.download_rounded,
                        color: bubbleTheme.iconTint.withValues(alpha: 0.75),
                        size: 20,
                      ),
              ],
            ),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.bottomRight,
              child: _buildMeta(theme, bubbleTheme),
            ),
          ],
        ),
      ),
    ));
  }

  /// 根据文件扩展名获取图标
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
}

class _BubbleTheme {
  final BoxDecoration decoration;
  final Color textColor;
  final Color secondaryTextColor;
  final Color metaColor;
  final Color statusActiveColor;
  final Color iconTint;

  const _BubbleTheme({
    required this.decoration,
    required this.textColor,
    required this.secondaryTextColor,
    required this.metaColor,
    required this.statusActiveColor,
    required this.iconTint,
  });
}
