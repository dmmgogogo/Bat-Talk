// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/chat_list_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../platform/desktop_caps.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../i18n/list_time.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/draft_preview.dart';
import '../../widgets/list_metrics.dart';
import '../../widgets/photo_sending.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/tg/tg_widgets.dart';
import '../../widgets/unread_badge.dart';
import '../chat/chat_screen.dart';
import '../groups/group_chat_screen.dart';

/// 聊天列表的一行，私聊和群聊、主列表和归档页共用。
///
/// 只监听自己这个会话的数据，别的会话更新时不重建。照 Telegram 排三行：
/// 群聊是名字、发送者、内容；私聊的内容占两行。右下角是未读数，没有未读时是图钉。
class ChatListRow extends ConsumerWidget {
  const ChatListRow({
    super.key,
    required this.target,
    required this.onTap,
    this.onLongPress,
    this.trailing,
    this.divider = true,
    this.fullDivider = false,
    this.checked,
  });

  final DetailTarget target;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  /// 行尾的图标按钮，尺寸用 [rowIconSize]、[rowIconDensity]。
  final Widget? trailing;
  final bool divider;

  /// 分隔线从屏幕左边画到右边，置顶区的最后一行用。
  final bool fullDivider;

  /// 多选编辑时有没有勾上，没有在编辑时为 null。
  final bool? checked;

  /// 名字的起点，分隔线从这里开始。
  static double get textStart => Tg.listSide + Tg.chatAvatarSize + Tg.avatarGap;

  static double height(BuildContext context) =>
      Tg.scaled(context, Tg.chatRowHeight);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final row = ref.watch(chatRowProvider(target));
    if (row == null) return const SizedBox.shrink();
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final onSelected = desktopRowForeground(context);

    Widget mark(IconData icon, {Color? color, String? tooltip}) {
      final child = Icon(icon, 
          size: 14, color: onSelected ?? color ?? colors.mark);
      return Padding(
        padding: const EdgeInsetsDirectional.only(start: 5),
        child: tooltip == null ? child : Tooltip(message: tooltip, child: child),
      );
    }

    return ChatRowFrame(
      pinned: row.pinned,
      divider: divider,
      fullDivider: fullDivider,
      editing: checked != null,
      checked: checked,
      onTap: onTap,
      onLongPress: onLongPress,
      avatar: ChatAvatar(row: row),
      name: row.name,
      marks: [
        if (row.isPrivate) mark(Icons.lock),
        if (row.keyNeedsTrust)
          mark(Icons.key_off,
              color: cs.error, tooltip: text.t('group_key_needs_trust')),
        if (row.keyConflict)
          mark(Icons.gpp_maybe_outlined,
              color: cs.error, tooltip: text.t('group_key_reused')),
        if (row.muted) mark(Icons.volume_off),
      ],
      time: switch (row.time) {
        final time? => formatListTime(time, language),
        null => null,
      },
      preview: PhotoRowPreview(
        target: target,
        lastAt: row.time,
        text: text,
        style: ChatRowFrame.previewStyle(context),
        child: DraftPreview(
          target: target,
          preview: row.preview,
          text: text,
          sender: row.sender,
          style: ChatRowFrame.previewStyle(context),
        ),
      ),
      corner: row.unread > 0
          ? UnreadBadge(count: row.unread, muted: row.muted)
          : row.markedUnread
              ? UnreadBadge.mark(
                  muted: row.muted, label: text.t('sonar_filter_unread'))
          : row.pinned
              ? Padding(
                  padding: const EdgeInsetsDirectional.only(
                      start: 8, end: Tg.pinInset),
                  child: Transform.rotate(
                    angle: 0.7,
                    child: Icon(Icons.push_pin,
                        size: DesktopLayout.enabled ? 14 : Tg.pin,
                        color: onSelected ?? colors.mark,
                        semanticLabel: text.t('conv_pin')),
                  ),
                )
              : null,
      trailing: trailing,
    );
  }
}

/// 聊天列表一行的版式，会话行和「已归档」入口共用。
class ChatRowFrame extends StatelessWidget {
  const ChatRowFrame({
    super.key,
    this.pinned = false,
    this.divider = true,
    this.fullDivider = false,
    this.editing = false,
    this.checked,
    required this.onTap,
    this.onLongPress,
    required this.avatar,
    required this.name,
    this.marks = const [],
    this.time,
    required this.preview,
    this.corner,
    this.trailing,
  });

  final bool pinned;
  final bool divider;
  final bool fullDivider;

  /// 多选编辑中：内容右移，左边滑出圆圈。[checked] 为 null 的不能选，没有圆圈。
  final bool editing;
  final bool? checked;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget avatar;
  final String name;
  final List<Widget> marks;
  final String? time;

  /// 名字下面的内容，占两行。
  final Widget preview;

  /// 右下角的圆标或图钉。
  final Widget? corner;
  final Widget? trailing;

  static TextStyle previewStyle(BuildContext context) => TextStyle(
      fontSize: Tg.chatPreview,
      height: Tg.chatLineHeight / Tg.chatPreview, letterSpacing: 0,
      color: desktopRowForeground(context) ?? TgColors.of(context).secondary);

  /// 编辑时内容右移多少，圆圈的直径和离左边的距离（照 Telegram）。
  static const double _editShift = 40;
  static const double _check = 26;
  static const double _checkLeft = 11.5;

  @override
  Widget build(BuildContext context) => DesktopLayout.enabled
      ? _build(context, 0)
      : TweenAnimationBuilder<double>(
          tween: Tween(end: editing ? 1 : 0),
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          builder: (context, t, _) => _build(context, t),
        );

  /// [edit] 是进入编辑的进度，0～1。
  Widget _build(BuildContext context, double edit) {
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final shift = _editShift * edit;
    final line = Tg.scaled(context, Tg.chatLineHeight);
    final onSelected = desktopRowForeground(context);
    return Ink(
      // 电脑上置顶的和其他行同色
      color: checked ?? false
          ? cs.primary.withValues(alpha: dark ? 0.24 : 0.12)
          : pinned && !DesktopLayout.enabled
              ? colors.pinned
              : null,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: TgDivided(
          show: divider,
          indent: fullDivider ? 0 : ChatListRow.textStart + shift,
          endIndent: fullDivider ? 0 : null,
          child: SizedBox(
            height: ChatListRow.height(context),
            child: Row(children: [
              SizedBox(
                width: Tg.listSide + shift,
                child: checked == null || edit == 0
                    ? null
                    // 靠右对齐，宽度变大时从屏幕左边滑出来
                    : OverflowBox(
                        alignment: Alignment.centerRight,
                        minWidth: Tg.side + _editShift,
                        maxWidth: Tg.side + _editShift,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Padding(
                            padding: const EdgeInsets.only(left: _checkLeft),
                            child: SizedBox.square(
                              dimension: _check,
                              child: FittedBox(child: TgCheck(value: checked!)),
                            ),
                          ),
                        ),
                      ),
              ),
              avatar,
              const SizedBox(width: Tg.avatarGap),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      height: line,
                      child: Row(children: [
                        Expanded(
                          child: Row(children: [
                            Flexible(
                              child: Text(name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: Tg.chatName,
                                      height: 1.2, letterSpacing: 0,
                                      fontWeight: FontWeight.w600,
                                      color: onSelected ?? cs.onSurface)),
                            ),
                            ...marks,
                          ]),
                        ),
                        if (time case final time?) ...[
                          const SizedBox(width: 8),
                          Text(time,
                              style: TextStyle(
                                  fontSize: Tg.chatTime,
                                  height: 1.2, letterSpacing: 0,
                                  color: onSelected ?? colors.secondary)),
                        ],
                      ]),
                    ),
                    SizedBox(
                      height: line * 2,
                      child: Row(children: [
                        Expanded(
                          child: Align(
                            alignment: AlignmentDirectional.topStart,
                            child: preview,
                          ),
                        ),
                        if (corner case final corner?) corner,
                      ]),
                    ),
                  ],
                ),
              ),
              if (trailing case final trailing?) trailing,
              SizedBox(
                  width: trailing == null
                      ? Tg.listSide
                      : math.max(0, Tg.listSide - rowIconInset)),
            ]),
          ),
        ),
      ),
    );
  }
}

/// 会话头像，列表和搜索结果共用，两处同色。
class ChatAvatar extends StatelessWidget {
  const ChatAvatar({super.key, required this.row});

  final ChatRowData row;

  @override
  Widget build(BuildContext context) {
    final label = row.name.isNotEmpty
        ? row.name.characters.first.toUpperCase()
        : '#';
    return SkinAvatar(
        seed: row.avatarSeed,
        label: label,
        size: Tg.chatAvatarSize,
        avatarUrl: row.avatarUrl);
  }
}

/// 打开列表里的一个会话。列表、归档页、搜索结果和桌面的切换快捷键都走这里。
void openListedChat(BuildContext context, WidgetRef ref, DetailTarget target) {
  if (target.isGroup) {
    ref.read(groupUnreadProvider.notifier).clear(target.id);
    openChatRoute<void>(context,
        target: target, builder: (_) => GroupChatScreen(groupId: target.id));
    return;
  }
  final c = ref.read(loadedConversationsProvider)?[target.id];
  if (c == null) return;
  openChatRoute<void>(
    context,
    target: target,
    builder: (_) => ChatScreen(
      conversationId: c.id,
      contactId: c.contactUserId,
      contactName: c.contactDisplayName,
      contactAvatar: c.contactAvatar,
    ),
  );
}
