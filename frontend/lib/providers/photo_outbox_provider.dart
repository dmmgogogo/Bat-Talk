import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart' show XFile;

import '../config/app_config.dart';
import '../services/attachment_sender.dart';
import '../services/contact_key_service.dart';
import '../services/local_content_cleaner.dart';
import '../services/photo_capture.dart';
import '../services/signal_protocol_service.dart';
import '../services/unsent_messages.dart';
import '../ui/contact_key_text.dart';
import '../ui/desktop/desktop_nav.dart' show DetailTarget;
import '../ui/i18n/app_language_provider.dart';
import '../ui/i18n/app_text.dart';
import '../ui/screens/chat/widgets/composer_sending.dart';
import '../utils/exceptions.dart';
import 'group_provider.dart';
import 'message_provider.dart';

/// 照片要发给谁。
typedef PhotoRecipient = ({DetailTarget target, String name, String? avatar});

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
  });

  final int id;
  final DetailTarget target;
  final String name;
  final String path;
  final String caption;

  /// 上传进度，0 到 1。
  final double progress;

  /// 照片已经发出去了，只差说明文字。
  final bool imageSent;

  /// 没发出去的原因。
  final String? error;

  bool get failed => error != null;
}

/// 后台发送拍好的照片，不依赖任何页面。只在内存里，应用被关掉就不再发。
final photoOutboxProvider =
    StateNotifierProvider<PhotoOutbox, List<PhotoSend>>(
        (ref) => PhotoOutbox(ref.container));

/// 几个收件人共用的照片文件，都不用了才删。
class _SharedPhoto {
  _SharedPhoto(this.photo, this.users);
  final CapturedPhoto photo;
  int users;

  void release() {
    if (--users == 0) unawaited(photo.delete());
  }
}

class _Job {
  _Job(this.id, this.recipient, this.photo, this.caption, this.userId);

  final int id;
  final PhotoRecipient recipient;
  final _SharedPhoto photo;
  final String caption;
  final int userId;
  final int epoch = LocalContentCleaner.epoch;
  final void Function() _accountGuard = sendingAccountGuard();

  bool running = false;
  bool dropped = false;
  double progress = 0;
  String? error;

  /// 上传好之后才有。重试时用同一条，服务端据此去重。
  OutgoingMessage? image;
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
      );
}

class PhotoOutbox extends StateNotifier<List<PhotoSend>> {
  PhotoOutbox(this._container) : super(const []);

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
    for (final job in jobs) {
      _start(job);
    }
  }

  void retry(Iterable<int> ids) {
    for (final job in [..._jobs]) {
      if (ids.contains(job.id) && job.error != null) _start(job);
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
  }

  void _start(_Job job) {
    if (job.running || job.dropped) return;
    job
      ..running = true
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
            type: AppConfig.messageTypeImage);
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
      job.error = _reason(e);
      _publish();
    }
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
        _update(() => showSentPrivateMessage(_container, sent,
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
    _update(() {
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
  void _update(void Function() action) {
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
