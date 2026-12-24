// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../services/chat_drafts.dart';
import '../../services/signal_protocol_service.dart';
import '../desktop/desktop_nav.dart';
import '../desktop/desktop_row.dart';
import '../i18n/app_text.dart';

/// 会话行名字下面的两行：有没发出的文字时是「草稿: 内容」（参照 Telegram），否则是
/// [sender] 和 [preview]。
/// 桌面右栏正开着的会话不显示草稿，文字就在输入框里。
class DraftPreview extends StatelessWidget {
  const DraftPreview({
    super.key,
    required this.target,
    required this.preview,
    required this.text,
    this.style,
    this.sender,
  });

  final DetailTarget target;
  final String preview;
  final AppText text;
  final TextStyle? style;

  /// 群里最后一条是谁发的，单独占第一行。有草稿时不显示。
  final String? sender;

  /// 中英文混排、带 emoji 时后备字体会把行撑高，行高固定才不会超出会话行。
  StrutStyle? get _strut => style == null
      ? null
      : StrutStyle.fromTextStyle(style!, forceStrutHeight: true);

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
            final sender = this.sender;
            final content = Text(preview,
                maxLines: sender == null ? 2 : 1,
                overflow: TextOverflow.ellipsis,
                strutStyle: _strut,
                style: style);
            if (sender == null) return content;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(sender,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    strutStyle: _strut,
                    style: style?.copyWith(
                        color: desktopRowForeground(context) ??
                            Theme.of(context).colorScheme.onSurface)),
                content,
              ],
            );
          }
          return Text.rich(
            TextSpan(children: [
              TextSpan(
                  text: '${text.t('draft_label')}: ',
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
              TextSpan(text: draft.replaceAll(RegExp(r'\s+'), ' ')),
            ]),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            strutStyle: _strut,
            style: style,
          );
        },
      );
}
