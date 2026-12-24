// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../config/app_config.dart';
import '../../../models/friend_model.dart';
import '../../../models/group_model.dart';
import '../../../models/message_model.dart';
import '../../../providers/auth_provider.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/contact_key_provider.dart';
import '../../../providers/friend_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../services/chat_local_state.dart';
import '../../../services/local_store.dart';
import '../../../services/message_cache_service.dart';
import '../../../services/message_id_ledger.dart';
import '../../../services/signal_protocol_service.dart';
import '../../../services/sync/message_rules.dart';
import '../../../utils/json_utils.dart';
import '../../../utils/last_seen.dart';
import '../../desktop/desktop_nav.dart' show DetailTarget;
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../i18n/group_notice.dart';
import '../../theme/app_skin.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/chat_wallpaper.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../chat/chat_screen.dart';
import '../chat/widgets/chat_bubble.dart';
import '../chat/widgets/chat_composer.dart';
import '../chat/widgets/chat_date_separator.dart';
import '../chat/widgets/chat_security.dart';
import '../chat/widgets/encrypted_image.dart';

/// 预览里的一条。群消息解开后也转成 [Message]，用同一套气泡画。
typedef _Item = ({
  Message message,
  bool mine,

  /// 群消息，私聊为空。
  GroupMessage? group,

  /// 不显示内容、只显示说明的群消息（已撤回、没有加密）。
  String? placeholder,
  bool oldKey,
});

/// 聊天的只读预览：只读本机的消息缓存，用本机已有的密钥解。
///
/// 不用聊天页的消息 provider（一建就会同步），不发请求、不上报已读、不清未读、不动草稿，
/// 不登记「正在查看」。里面的气泡都点不了，整张卡片点一下是进聊天。
class ChatPreviewCard extends ConsumerStatefulWidget {
  const ChatPreviewCard({super.key, required this.target, required this.onTap});

  final DetailTarget target;
  final VoidCallback onTap;

  @override
  ConsumerState<ChatPreviewCard> createState() => _ChatPreviewCardState();
}

class _ChatPreviewCardState extends ConsumerState<ChatPreviewCard> {
  static const double _capsuleTop = 10;
  static const double _capsule = 45;

  /// 先解开这么多条显示出来，再解剩下的。
  static const int _firstBatch = 30;

  /// 新的在前。还没读出来时为 null。
  List<_Item>? _items;
  final String? _account = MessageCacheService.currentAccount;
  StreamSubscription<Object?>? _changes;
  int _load = 0;

  DetailTarget get _target => widget.target;

  @override
  void initState() {
    super.initState();
    // 看着的时候来了新消息（首页的同步写进缓存），跟着更新
    if (_target.isGroup) {
      _changes = MessageCacheService.groupChanges
          .where((e) => e.account == _account && e.groupId == _target.id)
          .listen((_) => _read());
    } else {
      final id = _conversationId;
      _changes = MessageCacheService.chatChanges
          .where((e) =>
              e.account == _account &&
              (e.conversationId == null || e.conversationId == id))
          .listen((_) => _read());
    }
    _read();
  }

  @override
  void dispose() {
    _changes?.cancel();
    super.dispose();
  }

  int? get _conversationId =>
      ref.read(loadedConversationsProvider)?[_target.id]?.id;

  Future<void> _read() async {
    final load = ++_load;
    bool stale() =>
        !mounted ||
        load != _load ||
        _account == null ||
        _account != MessageCacheService.currentAccount;
    void show(List<_Item> items) {
      if (!stale()) setState(() => _items = items);
    }

    if (stale()) return;
    try {
      _target.isGroup
          ? await _readGroup(stale, show)
          : await _readChat(stale, show);
    } catch (e) {
      // 只记类型：异常里可能带着内容
      debugPrint('读取聊天预览失败: ${e.runtimeType}');
      if (_items == null) show(const []);
    }
  }

  Future<void> _readChat(
      bool Function() stale, void Function(List<_Item>) show) async {
    final conversationId = _conversationId;
    if (conversationId == null) return show(const []);
    final service = ref.read(messageServiceProvider);
    final local = ChatLocalState(account: _account);
    final hidden = (await local.open())
        .get(local.hiddenMessages('conv_$conversationId'));
    var messages = const <Message>[];
    await MessageCacheService(account: _account).loadChat(
        conversationId,
        (cached) => messages = const PrivateMessageRules()
            .merge(const [], cached.map(Message.fromJson)));
    if (hidden is List) {
      messages = [
        for (final m in messages)
          if (!hidden.contains(m.messageKey)) m
      ];
    }
    await _openAll(messages, stale, show, (m) async {
      var opened = m;
      if (m.decryptedContent == null) {
        final key = (m.id, m.messageKey, m.encryptedContent);
        // 和聊天页一样，只用本机的钥再试一次；已读等状态以缓存里的为准
        try {
          final known = _redecrypted[key] ??
              await service.redecryptLocally(m, _target.id);
          if (known.decryptedContent != null) _redecrypted[key] = known;
          opened = m.copyWith(
              decryptedContent: known.decryptedContent,
              unconfirmedKey: known.unconfirmedKey,
              mid: known.mid);
        } on DuplicateMessageException {
          return null;
        }
      }
      return (
        message: opened,
        mine: m.senderUserId != _target.id,
        group: null,
        placeholder: null,
        oldKey: false,
      );
    });
  }

  /// 逐条解开并显示。第一批先出来，其余的等弹出动画走完再解，免得掉帧。
  Future<void> _openAll<T>(
      List<T> messages,
      bool Function() stale,
      void Function(List<_Item>) show,
      Future<_Item?> Function(T message) open) async {
    final items = <_Item>[];
    Future<void> run(Iterable<T> part) =>
        const MessageIdLedger().batch(() async {
          for (final m in part) {
            if (stale()) return;
            if (await open(m) case final item?) items.add(item);
          }
        });
    await run(messages.take(_firstBatch));
    if (messages.length > _firstBatch) {
      // 已经显示着全部时，不能先缩短成一批
      if (_items == null) show(List.of(items));
      await _opened();
      await run(messages.skip(_firstBatch));
    }
    show(items);
  }

  /// 弹出动画走完（或已经在收回）。
  Future<void> _opened() async {
    if (!mounted) return;
    final animation = ModalRoute.of(context)?.animation;
    if (animation == null || animation.status != AnimationStatus.forward) return;
    final done = Completer<void>();
    void listen(AnimationStatus status) {
      if (status != AnimationStatus.forward && !done.isCompleted) {
        done.complete();
      }
    }

    animation.addStatusListener(listen);
    await done.future;
    animation.removeStatusListener(listen);
  }

  /// 这次预览里已经解开的，缓存变了只解新的。解不开的不记，密钥来了还能再试。
  final _redecrypted = <Object, Message>{};
  final _groupContents = <Object, GroupMessageContent>{};

  Future<void> _readGroup(
      bool Function() stale, void Function(List<_Item>) show) async {
    final me = ref.read(userIdProvider);
    final cleared = (await LocalStore.openBox(ChatLocalState.boxName))
        .get('group_cleared_before_${me}_${_target.id}');
    var messages = const <GroupMessage>[];
    await MessageCacheService(account: _account).loadGroup(
        _target.id,
        (cached) => messages = const GroupMessageRules()
            .merge(const [], cached.map(GroupMessage.fromJson)));
    if (cleared is int) {
      messages = [
        for (final m in messages)
          if (m.id <= 0 || m.id > cleared) m
      ];
    }
    final signal = SignalProtocolService();
    final noKey = await signal.currentGroupKey(_target.id) == null;
    if (stale()) return;
    if (noKey != _noGroupKey) setState(() => _noGroupKey = noKey);
    // 服务器重放的，同一个 mid 只留 ID 最小的一条
    void showVisible(List<_Item> items) => show(keepSmallestId(items,
        midOf: (i) => i.message.mid,
        senderOf: (i) => i.message.senderUserId,
        idOf: (i) => i.message.id));
    await _openAll(messages, stale, showVisible, (m) async {
      final key = (m.id, m.messageKey, m.ciphertext);
      final content = m.isSystemNotice
          ? null
          : _groupContents[key] ?? await signal.openGroupMessage(m);
      if (content?.duplicate ?? false) return null;
      if (content?.text != null) _groupContents[key] = content!;
      return (
        message: Message(
          id: m.id,
          messageKey: m.messageKey,
          senderUserId: m.fromUserId,
          senderDeviceId: '',
          encryptedContent: '',
          messageType: m.messageType,
          isPreKeyMessage: false,
          sentAt: m.sentAt.millisecondsSinceEpoch ~/ 1000,
          readAt: (m.readCount ?? 0) > 0 ? 1 : null,
          decryptedContent: content?.text,
          mid: content?.mid,
        ),
        mine: m.fromUserId == me,
        group: m,
        placeholder: m.isRecalled
            ? 'group_message_recalled'
            : content?.unencrypted ?? false
                ? 'msg_unencrypted'
                : null,
        oldKey: !m.isRecalled && (content?.oldKey ?? false),
      );
    });
  }

  /// 本机没有这个群的密钥。
  bool _noGroupKey = false;

  // ===== 界面 =====

  static bool _sameDay(_Item a, _Item b) => DateUtils.isSameDay(
      JsonUtils.dateFromSeconds(a.message.sentAt),
      JsonUtils.dateFromSeconds(b.message.sentAt));

  static bool _sameRun(_Item a, _Item? b) =>
      b != null &&
      a.group?.systemNotice == null &&
      b.group?.systemNotice == null &&
      a.message.senderUserId == b.message.senderUserId &&
      _sameDay(a, b);

  static String _time(int seconds) =>
      DateFormat('HH:mm').format(JsonUtils.dateFromSeconds(seconds));

  static Future<void> _noDownload(Object _) async {}

  @override
  Widget build(BuildContext context) {
    final row = ref.watch(chatRowProvider(_target));
    final text = AppText(ref.watch(appLanguageProvider));
    if (row == null) return const SizedBox.shrink();
    final risk = _risk(row, text);
    final top = _capsuleTop + _capsule + (risk == null ? 0 : 52);
    final background =
        Theme.of(context).extension<ChatBubbleMeta>()?.chatBackgroundColor ??
            Theme.of(context).scaffoldBackgroundColor;
    return LayoutBuilder(
      builder: (context, box) => MediaQuery(
        // 气泡按「屏幕」宽度算最大宽度，这里的屏幕就是卡片
        data: MediaQuery.of(context).copyWith(
          size: box.biggest,
          padding: EdgeInsets.zero,
          viewPadding: EdgeInsets.zero,
        ),
        child: Semantics(
          button: true,
          label: row.name,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: ColoredBox(
              color: background,
              child: ChatWallpaper(
                child: LocalImagesOnly(
                  child: HeroMode(
                    enabled: false,
                    child: Stack(children: [
                      Positioned.fill(child: _messages(text, top)),
                      Positioned(
                        left: 12,
                        right: 12,
                        top: _capsuleTop,
                        child: IgnorePointer(
                          child: Column(children: [
                            _title(row, text),
                            if (risk != null) _riskBanner(risk),
                          ]),
                        ),
                      ),
                    ]),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _messages(AppText text, double top) {
    final items = _items;
    if (items == null) return const SizedBox.shrink();
    if (items.isEmpty) {
      return Padding(
        padding: EdgeInsets.only(top: top),
        child: Center(child: ChatServicePill(text.t('no_messages'))),
      );
    }
    final language = ref.read(appLanguageProvider);
    return ListView.builder(
      reverse: true,
      primary: false,
      padding: EdgeInsets.only(top: top + 8, bottom: 2),
      itemCount: items.length,
      itemBuilder: (context, i) {
        final item = items[i];
        final older = i + 1 < items.length ? items[i + 1] : null;
        final newer = i > 0 ? items[i - 1] : null;
        final bubble = _bubble(context, item, text, (
          first: !_sameRun(item, older),
          last: !_sameRun(item, newer),
        ));
        return IgnorePointer(
          key: ValueKey('${item.message.messageKey}_${item.message.id}'),
          child: older != null && _sameDay(item, older)
              ? bubble
              : Column(children: [
                  ChatDateSeparator(
                      date: JsonUtils.dateFromSeconds(item.message.sentAt),
                      language: language,
                      text: text),
                  bubble,
                ]),
        );
      },
    );
  }

  Widget _bubble(
      BuildContext context, _Item item, AppText text, BubbleRun run) {
    final group = item.group;
    if (group == null) return _content(context, item, text, run, null);
    if (group.systemNotice case final notice?) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(
            24, TgChat.dateGap - TgChat.bubbleGap, 24, TgChat.dateGap),
        child: Center(
          child: ChatServicePill(
              formatGroupNotice(notice, ref.read(appLanguageProvider))),
        ),
      );
    }
    final seed = '${group.fromUserId}-${group.senderName}';
    final sender = item.mine || !run.first
        ? null
        : ChatBubbleSender(
            name: group.senderName,
            color: Color.lerp(
                AppSkin.avatarGradientFromSeed(seed)[1],
                Colors.black,
                Theme.of(context).brightness == Brightness.dark ? 0 : 0.15)!,
          );
    // 名字在文字气泡里面，其他类型的在上面，同聊天页
    final inline = item.placeholder == null &&
        !const {
          AppConfig.messageTypeImage,
          AppConfig.messageTypeFile,
          AppConfig.messageTypeAudio,
          AppConfig.messageTypeSticker,
        }.contains(group.messageType);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (sender != null && !inline)
          Padding(
            padding: EdgeInsets.fromLTRB(
                TgChat.bubbleSide + TgChat.bubblePaddingX, 0, 0, 2),
            child: Align(
                alignment: Alignment.centerLeft,
                child: IntrinsicWidth(child: sender)),
          ),
        _content(context, item, text, run, inline ? sender : null),
        if (item.oldKey)
          Padding(
            padding: EdgeInsets.fromLTRB(
                TgChat.bubbleSide, 0, TgChat.bubbleSide, TgChat.bubbleGap),
            child: Align(
              alignment:
                  item.mine ? Alignment.centerRight : Alignment.centerLeft,
              child: ChatServicePill.note(text.t('msg_old_group_key')),
            ),
          ),
      ],
    );
    if (item.mine) return content;
    return Stack(children: [
      Padding(
        padding: EdgeInsets.only(
            left: TgChat.groupBubbleLeft - TgChat.bubbleSide,
            right: TgChat.groupBubbleOpposite - TgChat.bubbleSide),
        child: content,
      ),
      if (run.last)
        Positioned(
          left: TgChat.groupAvatarLeft,
          bottom: TgChat.bubbleGap,
          // 成员头像地址要向服务器要，这里只用字母头像
          child: SkinAvatar(
            seed: seed,
            label: group.senderName.isNotEmpty
                ? group.senderName.characters.first.toUpperCase()
                : 'U',
            size: TgChat.groupAvatar,
          ),
        ),
    ]);
  }

  Widget _content(BuildContext context, _Item item, AppText text,
      BubbleRun run, Widget? sender) {
    if (item.placeholder case final key?) {
      return Padding(
        padding: EdgeInsets.fromLTRB(TgChat.bubbleSide, 0, TgChat.bubbleSide,
            run.last ? TgChat.bubbleGap : TgChat.bubbleJoinedGap),
        child: Align(
          alignment: item.mine ? Alignment.centerRight : Alignment.centerLeft,
          child: ChatTextBubble(
            text: text.t(key),
            isMine: item.mine,
            run: run,
            muted: true,
            time: ChatBubbleTime(
              time: _time(item.message.sentAt),
              color: chatBubbleColors(context, isMine: item.mine).meta,
              read: item.mine ? item.message.isRead : null,
            ),
          ),
        ),
      );
    }
    return ChatMessageBubble(
      message: item.message,
      isMine: item.mine,
      run: run,
      formatTime: _time,
      onDownloadFile: _noDownload,
      text: text,
      sender: sender,
    );
  }

  /// 密钥有风险时的说明，同聊天页的横幅。没有问题为 null。
  String? _risk(ChatRowData row, AppText text) {
    if (_target.isGroup) {
      return row.keyConflict
          ? text.t('group_key_reused')
          : row.keyNeedsTrust
              ? text.t('group_key_needs_trust')
              : _noGroupKey
                  ? text.t(ref.watch(groupKeyIssueProvider
                          .select((m) => m[_target.id])) ??
                      'group_key_unavailable')
                  : null;
    }
    final state = ref.watch(contactKeyStateProvider(_target.id));
    return !state.blocked
        ? null
        : text
            .t(state.unreadable
                ? 'contact_key_unreadable_banner'
                : 'contact_key_changed_banner')
            .replaceAll('{name}', row.name);
  }

  Widget _riskBanner(String message) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: TgChat.barGap),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      constraints: const BoxConstraints(minHeight: 46),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(children: [
        Icon(Icons.gpp_maybe_outlined, size: 20, color: cs.onErrorContainer),
        const SizedBox(width: 10),
        Expanded(
          child: Text(message,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textScaler: MediaQuery.textScalerOf(context)
                  .clamp(maxScaleFactor: 1.3),
              style: TextStyle(
                  fontSize: 13, height: 1.25, color: cs.onErrorContainer)),
        ),
      ]),
    );
  }

  Widget _title(ChatRowData row, AppText text) {
    final colors = TgChatColors.of(context);
    var subtitleColor = colors.glassSecondary;
    final String subtitle;
    final Widget security;
    if (_target.isGroup) {
      final group = ref
          .watch(loadedGroupsProvider.select((m) => m?[_target.id]));
      subtitle = text
          .t('groups_people_count')
          .replaceAll('{count}', '${group?.memberCount ?? 0}');
      final risk = _risk(row, text);
      security = ChatSecurityIcon(
          risk == null ? ChatSecurity.locked : ChatSecurity.warning,
          label: risk ?? text.t('sonar_chat_e2ee'));
    } else {
      // 好友列表没有加载过就不显示在线状态，不能为了它去请求
      Friend? friend;
      if (ref.exists(friendListProvider)) {
        for (final f
            in ref.watch(friendListProvider).valueOrNull ?? const <Friend>[]) {
          if (f.userId == _target.id) friend = f;
        }
      }
      subtitle = friend == null
          ? ''
          : formatLastSeen(friend.lastSeenAt, text, online: friend.isOnline);
      if (friend != null &&
          isOnlineNow(friend.lastSeenAt, online: friend.isOnline)) {
        subtitleColor = colors.glassAccent;
      }
      security = ChatSecurityIcon.contact(
          ref.watch(contactKeyStateProvider(_target.id)).status, text);
    }
    return GlassSurface(
      radius: _capsule / 2,
      child: Container(
        height: _capsule,
        padding: const EdgeInsets.symmetric(horizontal: TgChat.titlePadding),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(
                child: Text(row.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: TextScaler.noScaling,
                    style: TextStyle(
                        fontSize: Tg.titleSize,
                        height: 1.2,
                        fontWeight: FontWeight.w600,
                        color: Theme.of(context).colorScheme.onSurface)),
              ),
              const SizedBox(width: 4),
              security,
              if (row.muted) ...[
                const SizedBox(width: 3),
                Icon(Icons.volume_off, size: 14, color: colors.glassSecondary),
              ],
            ]),
            if (subtitle.isNotEmpty)
              Text(subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                      fontSize: TgChat.titleSubtitleSize,
                      height: 1.2,
                      color: subtitleColor)),
          ],
        ),
      ),
    );
  }
}
