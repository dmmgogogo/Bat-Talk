// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show FileImage, ResizeImage;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart' show XFile;

import '../config/app_config.dart';
import '../services/attachment_sender.dart';
import '../services/contact_key_service.dart';
import '../services/e2ee/message_codec_v3.dart' show newMessageId;
import '../services/local_content_cleaner.dart';
import '../services/message_cache_service.dart';
import '../services/photo_capture.dart';
import '../services/photo_outbox_store.dart';
import '../services/signal_protocol_service.dart';
import '../services/unsent_messages.dart';
import '../services/websocket_service.dart';
import '../ui/contact_key_text.dart';
import '../ui/desktop/desktop_nav.dart' show DetailTarget;
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../ui/screens/chat/widgets/composer_sending.dart';
import '../utils/exceptions.dart';
import 'chat_list_provider.dart';
import 'group_provider.dart';
import 'message_provider.dart';

/// 照片要发给谁。
typedef PhotoRecipient = ({DetailTarget target, String? name, String? avatar});

/// 给一个会话的一次发送，正在发或者没发出去。发完就从列表里去掉。
@immutable
class PhotoSend {
  const PhotoSend({
    required this.id,
    required this.target,
    required this.name,
    required this.path,
    required this.caption,
    this.progress = 0,
    this.imageSent = false,
    this.error,
    this.failedAt,
    this.restored = false,
    this.canRetry = true,
    this.captionLost = false,
  });

  final int id;
  final DetailTarget target;

  /// 上次运行留下的没有名字，显示时再查。
  final String? name;
  final String path;
  final String caption;

  /// 上传进度，0 到 1。
  final double progress;

  /// 照片已经发出去了，只差说明文字。
  final bool imageSent;

  /// 没发出去的原因，上次运行留下的是空串。
  final String? error;

  /// 失败时这个会话最后一条消息的时间，比它新的消息要显示出来。
  final DateTime? failedAt;

  /// 上次运行没发完的。
  final bool restored;

  /// 照片还在、没有过期。
  final bool canRetry;

  /// 本来有说明文字，没有保存下来。
  final bool captionLost;

  bool get failed => error != null;
}

/// 占位缩略图的解码宽度。
const kPendingPhotoWidth = 330;

/// 后台发送拍好的照片，不依赖任何页面。应用被关掉时没发完的，下次启动由
/// [PhotoOutbox.restore] 找回来提示。
final photoOutboxProvider =
    StateNotifierProvider<PhotoOutbox, List<PhotoSend>>(
        (ref) => PhotoOutbox(ref.container));

/// 几个收件人共用的照片文件，都不用了才删。
class _SharedPhoto {
  _SharedPhoto(this.photo, this.users);
  final CapturedPhoto photo;
  int users;

  void release() {
    if (--users > 0) return;
    // 解码后的画面也不留在内存里
    final image = FileImage(File(photo.path));
    unawaited(image.evict());
    unawaited(ResizeImage(image, width: kPendingPhotoWidth).evict());
    unawaited(photo.delete());
  }
}

class _Job {
  _Job(this.id, this.recipient, this.photo, this.caption, this.userId)
      : at = DateTime.now(),
        imageMid = null,
        hadCaption = caption.isNotEmpty,
        restored = false;

  /// 上次运行没发完的，[usable] 是照片还能不能用。
  _Job.restored(this.id, UnsentPhoto saved, this.photo, this.userId,
      {required bool usable})
      : recipient = (
          target: saved.isGroup
              ? DetailTarget.group(saved.id)
              : DetailTarget.chat(saved.id),
          name: null,
          avatar: null
        ),
        caption = '',
        at = saved.at,
        imageMid = saved.mid,
        hadCaption = saved.hadCaption,
        restored = true,
        _photoLost = !usable,
        imageSent = saved.imageSent,
        error = '',
        failedAt = saved.at;

  final int id;
  final PhotoRecipient recipient;
  final _SharedPhoto photo;
  final String caption;
  final int userId;

  /// 开始发送的时间，过了 [PhotoOutboxStore.maxAge] 不能再重试。
  final DateTime at;
  final Uint8List? imageMid;
  final bool hadCaption;

  /// 上次运行留下、还没有重试过的。
  bool restored;
  bool _photoLost = false;
  DateTime? failedAt;

  /// 连接恢复后已经自动重试过。
  bool autoRetried = false;

  /// 这次开始时连上过几次服务器。
  int connects = 0;

  final String account = MessageCacheService.accountPrefix(
      SignalProtocolService().currentUserId ?? 0);
  final int epoch = LocalContentCleaner.epoch;
  final void Function() _accountGuard = sendingAccountGuard();

  bool running = false;
  bool dropped = false;
  double progress = 0;
  String? error;

  /// 上传好之后才有正文。重试时用同一条，服务端据此去重。
  OutgoingMessage? image;
  late final Uint8List mid = imageMid ?? newMessageId();

  /// 只差说明文字、而它没有保存下来的，也没有可重试的。
  bool get canRetry =>
      !_photoLost &&
      !(restored && imageSent) &&
      !PhotoOutboxStore.expired(at);
  bool imageSent = false;
  late final OutgoingMessage? text = caption.isEmpty
      ? null
      : OutgoingMessage(
          userId: userId,
          plaintext: caption,
          type: AppConfig.messageTypeText);

  /// 退出过登录：照片已经被清掉，重新登录同一个账号也不能接着发。
  bool get stale =>
      epoch != LocalContentCleaner.epoch ||
      SignalProtocolService().currentUserId != userId;

  void check() {
    _accountGuard();
    if (stale || dropped) throw const IdentityAccountChangedException();
  }

  PhotoSend get view => PhotoSend(
        id: id,
        target: recipient.target,
        name: recipient.name,
        path: photo.photo.path,
        caption: caption,
        progress: progress,
        imageSent: imageSent,
        error: error,
        failedAt: failedAt,
        restored: restored,
        canRetry: canRetry,
        captionLost: restored && hadCaption,
      );

  UnsentPhoto get saved => UnsentPhoto(
        id: recipient.target.id,
        isGroup: recipient.target.isGroup,
        file: photo.photo.path.split('/').last,
        at: at,
        mid: image?.mid ?? mid,
        imageSent: imageSent,
        hadCaption: hadCaption,
      );
}

class PhotoOutbox extends StateNotifier<List<PhotoSend>> {
  PhotoOutbox(this._container) : super(const []) {
    UnsentMessages.onClear.add(_dropAll);
    _connected = WebSocketService().onConnected.listen((_) {
      _connects++;
      _expire();
      for (final job in [..._jobs]) {
        if (job.error != null) _autoRetry(job);
      }
    });
  }

  late final StreamSubscription<void> _connected;
  int _connects = 0;

  @override
  void dispose() {
    UnsentMessages.onClear.remove(_dropAll);
    _connected.cancel();
    super.dispose();
  }

  /// 退出登录：照片和名单马上清掉。
  void _dropAll() {
    for (final job in [..._jobs]) {
      _drop(job);
    }
  }

  /// 断网时失败的，连上之后自动再试一次。上次运行留下的由用户决定。
  void _autoRetry(_Job job) {
    if (job.autoRetried || job.restored || !job.canRetry) return;
    job.autoRetried = true;
    _start(job);
  }

  /// 过期的照片删掉，只留提示。
  void _expire() {
    final lost = {
      for (final job in _jobs)
        if (job.error != null &&
            !job._photoLost &&
            PhotoOutboxStore.expired(job.at))
          job
    };
    if (lost.isEmpty) return;
    for (final job in lost) {
      job._photoLost = true;
      if (_jobs.every((j) => j.photo != job.photo || j._photoLost)) {
        unawaited(job.photo.photo.delete());
      }
    }
    _publish();
    _save(lost.first.account);
  }

  Future<void>? _restoring;

  /// 启动后进入聊天列表时调用：找回上次没发完的，提示用户。只做一次。
  Future<void> restore() async {
    if (_restoring != null) return _restoring;
    return _restoring = _restore();
  }

  Future<void> _restore() async {
    final userId = _signal.currentUserId;
    final epoch = LocalContentCleaner.epoch;
    final saved = await PhotoOutboxStore.load();
    if (saved.isEmpty) return;
    final paths = [for (final p in saved) await PhotoOutboxStore.usablePath(p)];
    if (!mounted ||
        userId == null ||
        _signal.currentUserId != userId ||
        epoch != LocalContentCleaner.epoch) {
      return;
    }
    final shared = <String, _SharedPhoto>{};
    final jobs = [
      for (final (i, photo) in saved.indexed)
        _Job.restored(
            ++_lastId,
            photo,
            (shared[photo.file] ??=
                _SharedPhoto(CapturedPhoto(paths[i] ?? photo.file), 0))
              ..users += 1,
            userId,
            usable: paths[i] != null)
    ];
    _jobs.insertAll(0, jobs);
    _publish();
    _save(jobs.first.account); // 不能重试的只提示这一次
  }

  void _save(String account) => unawaited(PhotoOutboxStore.save(
      account,
      () => [
            for (final job in _jobs)
              if (job.account == account &&
                  (job.error == null || job.canRetry))
                job.saved
          ]));

  final ProviderContainer _container;
  final _signal = SignalProtocolService();
  final _jobs = <_Job>[];
  int _lastId = 0;

  /// 发给 [recipients]，每个会话单独加密、用各自的附件密钥。照片文件归这里管。
  void send(CapturedPhoto photo, String caption,
      List<PhotoRecipient> recipients) {
    dropStale();
    final userId = _signal.currentUserId;
    if (userId == null || recipients.isEmpty) {
      unawaited(photo.delete());
      return;
    }
    final shared = _SharedPhoto(photo, recipients.length);
    final jobs = [
      for (final r in recipients)
        _Job(++_lastId, r, shared, caption.trim(), userId)
    ];
    _jobs.addAll(jobs);
    _save(jobs.first.account);
    for (final job in jobs) {
      _start(job);
    }
  }

  void retry(Iterable<int> ids) {
    _expire();
    for (final job in [..._jobs]) {
      if (!ids.contains(job.id) || job.error == null || !job.canRetry) {
        continue;
      }
      job.autoRetried = false;
      _start(job);
    }
  }

  /// 放弃没发出去的。
  void discard(Iterable<int> ids) {
    for (final job in [..._jobs]) {
      if (ids.contains(job.id) && job.error != null) _drop(job);
    }
  }

  /// 去掉退出登录之前留下的。
  void dropStale() {
    for (final job in [..._jobs]) {
      if (job.stale) _drop(job);
    }
  }

  void _publish() {
    if (mounted) state = [for (final job in _jobs) job.view];
  }

  void _drop(_Job job) {
    if (job.dropped) return;
    job.dropped = true;
    _jobs.remove(job);
    for (final m in [job.image, job.text]) {
      if (m != null) UnsentMessages.forget(m);
    }
    job.photo.release();
    _publish();
    _save(job.account);
  }

  void _start(_Job job) {
    if (job.running || job.dropped) return;
    job
      ..running = true
      ..restored = false
      ..connects = _connects
      ..error = null
      ..progress = job.image == null ? 0 : 1;
    _publish();
    unawaited(_run(job));
  }

  Future<void> _run(_Job job) async {
    try {
      if (job.image == null) {
        // 一次只传一张，免得抢带宽后全部超时
        final payload =
            await SendQueue.run('photos_${job.userId}', () => _upload(job));
        job.image = OutgoingMessage(
            userId: job.userId,
            plaintext: payload,
            type: AppConfig.messageTypeImage,
            mid: job.mid);
      }
      final target = job.recipient.target;
      // 和聊天页的文字同一条队列：照片和它的说明挨在一起，顺序不会乱
      await SendQueue.run(
          '${target.isGroup ? 'group' : 'private'}_${job.userId}_${target.id}',
          () async {
        if (!job.imageSent) {
          await _deliver(job, job.image!);
          job.imageSent = true;
          _publish();
          _save(job.account);
        }
        if (job.text case final text?) await _deliver(job, text);
      });
      job.running = false;
      _drop(job);
    } catch (e) {
      job.running = false;
      if (job.dropped) return;
      if (job.stale || e is IdentityAccountChangedException) {
        _drop(job);
        return;
      }
      debugPrint('发送照片失败: $e');
      job
        ..error = _reason(e)
        ..failedAt = _lastMessageAt(job.recipient.target);
      _publish();
      // 失败之前就已经重新连上了，不会再有通知
      if (_connects != job.connects) _autoRetry(job);
    }
  }

  DateTime? _lastMessageAt(DetailTarget target) {
    final row = chatRowProvider(target);
    return _container.exists(row) ? _container.read(row)?.time : null;
  }

  Future<String> _upload(_Job job) async {
    job.check();
    await _checkSendable(job.recipient.target);
    var shown = 0;
    return AttachmentSender(_container.read(messageServiceProvider)).upload(
      XFile(job.photo.photo.path),
      messageType: AppConfig.messageTypeImage,
      onSendProgress: (sent, total) {
        if (total <= 0) return;
        job.progress = sent / total;
        final percent = (job.progress * 100).floor();
        if (percent == shown) return;
        shown = percent;
        _publish();
      },
    );
  }

  /// 肯定发不出去的不用先上传。真正的拦截在加密入口。
  Future<void> _checkSendable(DetailTarget target) async {
    _signal.ensureIdentityWritable();
    final text = AppText(AppLanguageNotifier.currentLanguage());
    if (target.isGroup) {
      _signal.ensureNoGroupKeyConflict(target.id);
      if (await _signal.getGroupKey(target.id) == null) {
        throw AppException(text.t('photo_group_no_key'));
      }
      return;
    }
    switch (_signal.contactKeys.stateOf(target.id).status) {
      case ContactKeyStatus.changed:
        throw AppException(text.t('contact_key_changed_error'));
      case ContactKeyStatus.unreadable:
        throw AppException(text.t('contact_key_unreadable_error'));
      default:
    }
  }

  /// 发一条。没收到响应、但已经同步回来的算发成功了。
  Future<void> _deliver(_Job job, OutgoingMessage message) async {
    if (message.delivered) return;
    job.check();
    UnsentMessages.track(message);
    // 提示失败之后才同步到：接着发剩下的，或者去掉失败提示
    message.closeNotice = () {
      if (message.delivered && job.error != null) _start(job);
    };
    try {
      final target = job.recipient.target;
      if (target.isGroup) {
        await _postToGroup(job, message);
      } else {
        final (sent, result) =
            await AttachmentSender(_container.read(messageServiceProvider))
                .sendPrivate(
          contactId: target.id,
          plaintext: message.plaintext,
          messageType: message.type,
          checkAccount: job.check,
          mid: message.mid,
          clientMsgId: message.clientId,
        );
        _update(job, () => showSentPrivateMessage(_container, sent,
            contactUserId: target.id,
            conversationId: result['conversation_id']));
      }
    } catch (_) {
      if (!message.delivered) rethrow;
    }
    UnsentMessages.forget(message);
  }

  Future<void> _postToGroup(_Job job, OutgoingMessage message) async {
    final groupId = job.recipient.target.id;
    Future<void> post() async {
      job.check();
      final ciphertext = await _signal.encryptGroupMessage(
        plaintext: message.plaintext,
        groupId: groupId,
        messageType: message.type,
        mid: message.mid,
      );
      job.check();
      await _container.read(groupServiceProvider).sendGroupMessage(
            groupId: groupId,
            messageType: message.type,
            ciphertext: ciphertext,
            messageKey: message.clientId,
          );
    }

    try {
      await post();
    } on MessageRecalledException {
      // 原来那条发成功过、后来撤回了，用户又点了重试
      message.renew();
      await post();
    }
    _update(job, () {
      if (_container.exists(groupActivityProvider)) {
        _container
            .read(groupActivityProvider.notifier)
            .touch(groupId, DateTime.now());
      }
      final messages = groupMessagesProvider(groupId);
      if (_container.exists(messages)) {
        unawaited(_container.read(messages.notifier).syncNewMessages());
      }
    });
  }

  /// 服务器已经收下，更新界面出错不能算发送失败。
  /// 等响应期间可能换了账号，不能加进别人的列表。
  void _update(_Job job, void Function() action) {
    if (job.stale) return;
    try {
      action();
    } catch (e) {
      debugPrint('照片已发出，更新界面失败: $e');
    }
  }

  static String _reason(Object error) {
    final text = AppText(AppLanguageNotifier.currentLanguage());
    return switch (error) {
      IdentityReadOnlyException() => text.t('identity_read_only'),
      GroupKeyReusedException() => text.t('group_key_reused'),
      _ => sendErrorText(error, text),
    };
  }
}
