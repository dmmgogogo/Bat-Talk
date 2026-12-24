// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive/hive.dart';

import '../config/app_config.dart';
import '../models/group_model.dart';
import '../services/local_store.dart';
import '../services/message_cache_service.dart';
import '../services/message_id_ledger.dart';
import '../services/signal_protocol_service.dart';
import '../services/sync/message_rules.dart';
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../ui/i18n/group_notice.dart';
import '../utils/truncate_preview.dart';
import 'group_provider.dart';
import 'message_provider.dart' show syncCoordinatorProvider;

/// 群列表里一个群的最后一条消息。只在内存里，不落盘。
@immutable
class GroupPreview {
  const GroupPreview({
    required this.sentAt,
    this.isMine = false,
    this.sender = '',
    this.messageType = AppConfig.messageTypeText,
    this.text,
    this.unencrypted = false,
    this.notice,
  });

  final DateTime sentAt;
  final bool isMine;
  final String sender;
  final int messageType;

  /// 文字消息截短后的正文；其他类型解开后是空串（附件的明文里有文件密钥，不留）。
  /// null 表示解不开。
  final String? text;
  final bool unencrypted;

  /// 系统通知的原文，非 null 时上面几项都不用。
  final String? notice;

  /// 发送者，单独一行显示。系统通知没有。
  String? senderName(AppLanguage language) => notice != null
      ? null
      : isMine
          ? AppText(language).t('preview_me')
          : sender;

  /// 消息内容。
  String body(AppLanguage language) {
    if (notice case final notice?) {
      return _oneLine(formatGroupNotice(notice, language));
    }
    final t = AppText(language).t;
    return unencrypted
        ? t('msg_unencrypted')
        : text == null
            ? t('preview_encrypted_message')
            : switch (messageType) {
                AppConfig.messageTypeImage => t('preview_image'),
                AppConfig.messageTypeVideo => t('preview_video'),
                AppConfig.messageTypeFile => t('preview_file'),
                AppConfig.messageTypeAudio => t('preview_audio'),
                AppConfig.messageTypeSticker => t('preview_sticker'),
                AppConfig.messageTypeCall => t('preview_call'),
                _ => text!,
              };
  }

  @override
  bool operator ==(Object other) =>
      other is GroupPreview &&
      other.sentAt == sentAt &&
      other.isMine == isMine &&
      other.sender == sender &&
      other.messageType == messageType &&
      other.text == text &&
      other.unencrypted == unencrypted &&
      other.notice == notice;

  @override
  int get hashCode => Object.hash(
      sentAt, isMine, sender, messageType, text, unencrypted, notice);
}

String _oneLine(String text) =>
    removeLoneSurrogates(text).replaceAll(RegExp(r'\s+'), ' ').trim();

/// 群 id → 最后一条消息；值为 null 表示没有可显示的消息，没有这个键表示还没读出来。
///
/// 数据来自本机的群消息缓存（存的是密文）：每次连上服务器、每条推送都会把各个群同步进
/// 缓存，没打开过的群也有。这里只读缓存、用本机已有的群密钥解，不领取密钥，不上报已读。
final groupPreviewProvider = StateNotifierProvider.autoDispose<
    GroupPreviewNotifier, Map<int, GroupPreview?>>((ref) {
  final sync = ref.watch(syncCoordinatorProvider);
  final notifier = GroupPreviewNotifier(onGroupAdded: sync.onGroupPush);
  ref.listen(groupListProvider, (_, next) {
    // 刷新途中是 loading，保留现有的预览
    if (next is AsyncData<List<Group>>) {
      notifier.setGroups([for (final g in next.value) g.id]);
    }
  }, fireImmediately: true);
  return notifier;
});

class GroupPreviewNotifier extends StateNotifier<Map<int, GroupPreview?>> {
  GroupPreviewNotifier({
    Future<GroupMessageContent> Function(GroupMessage message)? open,
    void Function(int groupId)? onGroupAdded,
  })  : _open = open ?? SignalProtocolService().openGroupMessage,
        _onGroupAdded = onGroupAdded,
        super(const {}) {
    _cacheChanges = MessageCacheService.groupChanges
        .where((e) => e.account == _account)
        .listen((e) => _reload(e.groupId));
    // 群密钥有好几处会写（领取、自包、从旧手机迁移），直接看密钥存储
    if (Hive.isBoxOpen(AppConfig.keysBox)) {
      final key = RegExp('^${RegExp.escape(_account ?? '')}group_keys?_(\\d+)\$');
      _keyChanges = Hive.box(AppConfig.keysBox).watch().listen((e) {
        final id = key.firstMatch('${e.key}')?.group(1);
        if (id != null) _reload(int.parse(id));
      });
    }
  }

  final Future<GroupMessageContent> Function(GroupMessage message) _open;
  final void Function(int groupId)? _onGroupAdded;

  /// 创建时的账号。退出或换账号之后不再读，也不接受途中的结果。
  final String? _account = MessageCacheService.currentAccount;
  final int _revision =
      MessageCacheService.revisionOf(MessageCacheService.currentAccount);
  late final int? _userId = int.tryParse(
      RegExp(r'_u(\d+)_$').firstMatch(_account ?? '')?.group(1) ?? '');

  late final StreamSubscription<Object?> _cacheChanges;
  StreamSubscription<Object?>? _keyChanges;

  /// 当前的群，列表还没加载出来时为 null。
  Set<int>? _groups;

  /// 每个群读过几次，只用最后一次的结果。
  final _loads = <int, int>{};

  @override
  void dispose() {
    _cacheChanges.cancel();
    _keyChanges?.cancel();
    super.dispose();
  }

  bool get _isCurrent =>
      mounted &&
      _account != null &&
      _account == MessageCacheService.currentAccount &&
      _revision == MessageCacheService.revisionOf(_account);

  void setGroups(Iterable<int> ids) {
    final before = _groups;
    final now = _groups = ids.toSet();
    if (state.keys.any((id) => !now.contains(id))) {
      state = {
        for (final e in state.entries)
          if (now.contains(e.key)) e.key: e.value
      };
    }
    for (final id in now) {
      if (before?.contains(id) ?? false) continue;
      _load(id);
      // 刚加入的群本机还没有消息；列表第一次加载出来时，各群由连接后的同步统一拉
      if (before != null) _onGroupAdded?.call(id);
    }
  }

  void _reload(int groupId) {
    if (_groups?.contains(groupId) ?? false) _load(groupId);
  }

  Future<void> _load(int groupId) async {
    final load = _loads[groupId] = (_loads[groupId] ?? 0) + 1;
    bool stale() =>
        !_isCurrent ||
        _loads[groupId] != load ||
        !(_groups?.contains(groupId) ?? false);
    if (stale()) return;
    GroupPreview? preview;
    try {
      final messages = await _visibleMessages(groupId);
      if (stale()) return;
      preview = await const MessageIdLedger()
          .batch(() => _firstReadable(messages, stale));
    } catch (e) {
      // 只记类型：异常里可能带着内容
      debugPrint('读取群预览失败: group=$groupId, ${e.runtimeType}');
    }
    if (stale()) return;
    if (state.containsKey(groupId) && state[groupId] == preview) return;
    state = {...state, groupId: preview};
  }

  /// 缓存里的消息，新的在前，不含「清除历史记录」之前的（锚点见 [GroupMessagesNotifier]）。
  Future<List<GroupMessage>> _visibleMessages(int groupId) async {
    final local = await LocalStore.openBox('chat_local_state');
    if (!_isCurrent) return const [];
    var messages = const <GroupMessage>[];
    await MessageCacheService(account: _account).loadGroup(groupId, (cached) {
      final v = local.get('group_cleared_before_${_userId}_$groupId');
      final cleared = v is int ? v : 0;
      messages = [
        for (final m in cached.map(GroupMessage.fromJson))
          if (!m.isRecalled && (m.id <= 0 || m.id > cleared)) m
      ]..sort(const GroupMessageRules().compare);
    });
    return messages;
  }

  Future<GroupPreview?> _firstReadable(
      List<GroupMessage> messages, bool Function() stale) async {
    for (final m in messages) {
      if (m.isSystemNotice) {
        return GroupPreview(sentAt: m.sentAt, notice: m.systemNotice);
      }
      // 推送来的系统通知没有内容，等同步下来的那条
      if (m.messageType == AppConfig.messageTypeSystem) continue;
      final content = await _open(m);
      if (stale()) return null;
      if (content.duplicate) continue; // 服务器重放的，聊天页也不显示
      final text = content.text;
      return GroupPreview(
        sentAt: m.sentAt,
        isMine: m.fromUserId == _userId,
        sender: _oneLine(m.senderName),
        messageType: m.messageType,
        unencrypted: content.unencrypted,
        text: text == null
            ? null
            : _hasOwnLabel(m.messageType)
                ? ''
                : truncatePreview(_oneLine(text), 30),
      );
    }
    return null;
  }

  static bool _hasOwnLabel(int type) => const {
        AppConfig.messageTypeImage,
        AppConfig.messageTypeVideo,
        AppConfig.messageTypeFile,
        AppConfig.messageTypeAudio,
        AppConfig.messageTypeSticker,
        AppConfig.messageTypeCall,
      }.contains(type);
}
