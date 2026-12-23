import 'package:flutter/material.dart';

import '../../services/chat_drafts.dart';
import '../../services/signal_protocol_service.dart';
import '../desktop/desktop_nav.dart';
import '../i18n/app_text.dart';

/// 会话行的第二行：有没发出的文字时显示「草稿: 内容」（参照 Telegram），否则显示 [preview]。
/// 桌面右栏正开着的会话不显示草稿，文字就在输入框里。
class DraftPreview extends StatelessWidget {
  const DraftPreview({
    super.key,
    required this.target,
    required this.preview,
    required this.text,
    this.style,
    this.maxLines = 1,
  });

  final DetailTarget target;
  final String preview;
  final AppText text;
  final TextStyle? style;
  final int maxLines;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([ChatDrafts.changes, DesktopNav.current]),
        builder: (context, _) {
          final draft = DesktopNav.current.value == target
              ? ''
              : ChatDrafts.textOf(SignalProtocolService().currentUserId,
                      isGroup: target.isGroup, id: target.id)
                  .trim();
          if (draft.isEmpty) {
            return Text(preview,
                maxLines: maxLines,
                overflow: TextOverflow.ellipsis,
                style: style);
          }
          return Text.rich(
            TextSpan(children: [
              TextSpan(
                  text: '${text.t('draft_label')}: ',
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
              TextSpan(text: draft.replaceAll(RegExp(r'\s+'), ' ')),
            ]),
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
            style: style,
          );
        },
      );
}
