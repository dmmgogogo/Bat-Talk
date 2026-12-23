import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/photo_outbox_provider.dart';
import '../desktop/desktop_nav.dart' show DetailTarget;
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../screens/chat/widgets/chat_bubble.dart';
import '../theme/tg_metrics.dart';

/// 列表顶部：照片正在发给谁、没发给谁，没发出去的可以重试或放弃。
/// 还没有会话的好友在列表里没有行，只有这里能看到。
class PhotoSendingStrip extends ConsumerWidget {
  const PhotoSendingStrip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sends = ref.watch(photoOutboxProvider);
    if (sends.isEmpty) return const SizedBox.shrink();
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final cs = Theme.of(context).colorScheme;
    final separator = language == AppLanguage.en ? ', ' : '、';
    String names(Iterable<PhotoSend> list) =>
        {for (final s in list) s.name}.join(separator);
    final active = [for (final s in sends) if (!s.failed) s];
    // 只差说明文字的分开说，免得以为照片也没到
    final failures = [
      for (final captionOnly in [false, true])
        [
          for (final s in sends)
            if (s.failed && s.imageSent == captionOnly) s
        ]
    ];
    return Column(mainAxisSize: MainAxisSize.min, children: [
      if (active.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(Tg.side, 8, Tg.side, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                text.t('photo_sending_to').replaceAll('{names}', names(active)),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 13, color: TgColors.of(context).secondary),
              ),
              const SizedBox(height: 6),
              LinearProgressIndicator(
                value: active.fold(0.0, (sum, s) => sum + s.progress) /
                    active.length,
                minHeight: 3,
                borderRadius: BorderRadius.circular(2),
              ),
            ],
          ),
        ),
      for (final (i, failed) in failures.indexed)
        if (failed.isNotEmpty)
          Material(
            color: cs.errorContainer,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(Tg.side, 8, 4, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    text
                        .t(i == 0 ? 'photo_failed_to' : 'photo_caption_failed_to')
                        .replaceAll('{names}', names(failed)),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: cs.onErrorContainer),
                  ),
                  Text(
                    {for (final s in failed) s.error!}.join('\n'),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontSize: 13, color: cs.onErrorContainer),
                  ),
                  _FailureActions(
                      sends: failed, text: text, color: cs.onErrorContainer),
                ],
              ),
            ),
          ),
    ]);
  }
}

class _FailureActions extends ConsumerWidget {
  const _FailureActions(
      {required this.sends, required this.text, required this.color});

  final List<PhotoSend> sends;
  final AppText text;
  final Color color;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ids = [for (final s in sends) s.id];
    final outbox = ref.read(photoOutboxProvider.notifier);
    final style = TextButton.styleFrom(foregroundColor: color);
    return Wrap(alignment: WrapAlignment.end, children: [
      TextButton(
          style: style,
          onPressed: () => outbox.discard(ids),
          child: Text(text.t('photo_discard'))),
      TextButton(
          style: style,
          onPressed: () => outbox.retry(ids),
          child: Text(text.t('retry'))),
    ]);
  }
}

/// 会话行的预览：有照片正在发或没发出去时代替最后一条消息。
class PhotoRowPreview extends ConsumerWidget {
  const PhotoRowPreview(
      {super.key,
      required this.target,
      required this.text,
      this.style,
      required this.child});

  final DetailTarget target;
  final AppText text;
  final TextStyle? style;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 只在这个会话的状态变了时重建。失败的优先
    final (failed, percent) = ref.watch(photoOutboxProvider.select((sends) {
      final mine = sends.where((s) => s.target == target);
      if (mine.isEmpty) return (false, null);
      final progress = mine.fold(0.0, (sum, s) => sum + s.progress);
      return (
        mine.any((s) => s.failed),
        (progress / mine.length * 100).floor(),
      );
    }));
    if (percent == null) return child;
    return Text(
      failed
          ? text.t('photo_row_failed')
          : text.t('photo_row_sending').replaceAll('{percent}', '$percent'),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      // 与 DraftPreview 相同，状态切换时文字不跳
      strutStyle: style == null
          ? null
          : StrutStyle.fromTextStyle(style!, forceStrutHeight: true),
      style: failed
          ? (style ?? const TextStyle())
              .copyWith(color: Theme.of(context).colorScheme.error)
          : style,
    );
  }
}

/// 聊天页输入框上面：正在发给这个会话的照片，发完就换成列表里的消息。
class PendingPhotos extends ConsumerWidget {
  const PendingPhotos({super.key, required this.target});

  final DetailTarget target;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sends = [
      for (final s in ref.watch(photoOutboxProvider))
        if (s.target == target) s
    ];
    if (sends.isEmpty) return const SizedBox.shrink();
    final text = AppText(ref.watch(appLanguageProvider));
    return ConstrainedBox(
      constraints:
          BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.4),
      child: Align(
        alignment: Alignment.bottomRight,
        heightFactor: 1,
        child: SingleChildScrollView(
          reverse: true,
          padding: const EdgeInsets.fromLTRB(Tg.side, 6, Tg.side, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [for (final s in sends) _bubble(context, s, text)],
          ),
        ),
      ),
    );
  }

  Widget _bubble(BuildContext context, PhotoSend send, AppText text) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('pending_photo_${send.id}'),
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!send.imageSent)
            ChatImageBubble(
              isMine: true,
              child: SizedBox(
                width: 96,
                height: 120,
                child: Stack(fit: StackFit.expand, children: [
                  Image.file(File(send.path),
                      fit: BoxFit.cover,
                      cacheWidth: 330,
                      errorBuilder: (_, __, ___) =>
                          const ColoredBox(color: Colors.black26)),
                  const ColoredBox(color: Colors.black26),
                  Center(
                    child: send.failed
                        ? const Icon(Icons.error_outline_rounded,
                            size: 36, color: Colors.white)
                        : SizedBox.square(
                            dimension: 36,
                            child: CircularProgressIndicator(
                              value: send.progress > 0 && send.progress < 1
                                  ? send.progress
                                  : null,
                              strokeWidth: 3,
                              color: Colors.white,
                            ),
                          ),
                  ),
                ]),
              ),
            ),
          if (send.caption.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: ChatTextBubble(
                  text: send.caption, isMine: true, time: const SizedBox()),
            ),
          if (send.failed)
            Container(
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
              decoration: BoxDecoration(
                  color: cs.errorContainer,
                  borderRadius: BorderRadius.circular(16)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text(send.error!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 13, color: cs.onErrorContainer)),
                  ),
                  _FailureActions(
                      sends: [send], text: text, color: cs.onErrorContainer),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
