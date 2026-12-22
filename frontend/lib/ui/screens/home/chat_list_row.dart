import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/desktop_caps.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/group_provider.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../i18n/list_time.dart';
import '../../theme/app_skin.dart';
import '../../widgets/draft_preview.dart';
import '../../widgets/list_metrics.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../../widgets/sonar/sonar_support.dart';
import '../../widgets/unread_badge.dart';
import '../chat/chat_screen.dart';
import '../groups/group_chat_screen.dart';

/// 聊天列表的一行，私聊和群聊、主列表和归档页共用。
///
/// 只监听自己这个会话的数据，别的会话更新时不重建。群聊在名字前有一个群图标
/// （参照 Telegram），第二行保持「发送者: 内容」。
class ChatListRow extends ConsumerWidget {
  const ChatListRow({
    super.key,
    required this.target,
    required this.onTap,
    this.onLongPress,
    this.trailing,
  });

  final DetailTarget target;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  /// 行尾的图标按钮，尺寸用 [rowIconSize]、[rowIconDensity]。
  final Widget? trailing;

  static double get avatarSize => DesktopLayout.enabled ? 46 : 54;

  /// 名字的起点，分隔线从这里开始。
  static double textStart(BuildContext context) =>
      listSide(context) + avatarSize + 12;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final row = ref.watch(chatRowProvider(target));
    if (row == null) return const SizedBox.shrink();
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final sonar = isSonarSkin(context);
    final desktop = DesktopLayout.enabled;
    final side = listSide(context);

    final nameStyle = sonar
        ? TextStyle(
            fontSize: 15.5,
            fontWeight: FontWeight.w500,
            letterSpacing: -0.1,
            color: cs.onSurface,
          )
        : theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700);
    final previewStyle = sonar
        ? TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant)
        : theme.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant);
    final timeStyle = sonar
        ? sonarMono(context, fontSize: 11, color: cs.onSurfaceVariant)
        : theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);

    Widget mark(IconData icon, {Color? color, String? tooltip}) {
      final child = Icon(icon, size: 14, color: color ?? cs.onSurfaceVariant);
      return Padding(
        padding: const EdgeInsetsDirectional.only(start: 4),
        child: tooltip == null ? child : Tooltip(message: tooltip, child: child),
      );
    }

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        color: row.pinned ? cs.primaryContainer.withValues(alpha: 0.15) : null,
        padding: EdgeInsets.fromLTRB(side, desktop ? 8 : 12,
            trailing == null ? side : side - rowIconInset, desktop ? 8 : 12),
        child: Row(
          children: [
            ChatAvatar(row: row),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (target.isGroup)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(end: 4),
                          child: Icon(Icons.group,
                              size: 16,
                              color: cs.onSurfaceVariant,
                              semanticLabel: text.t('sonar_filter_groups')),
                        ),
                      Expanded(
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(row.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: nameStyle),
                            ),
                            if (row.isPrivate) mark(Icons.lock),
                            if (row.keyNeedsTrust)
                              mark(Icons.key_off,
                                  color: cs.error,
                                  tooltip: text.t('group_key_needs_trust')),
                            if (row.keyConflict)
                              mark(Icons.gpp_maybe_outlined,
                                  color: cs.error,
                                  tooltip: text.t('group_key_reused')),
                            if (row.muted) mark(Icons.volume_off),
                            if (row.pinned)
                              mark(Icons.push_pin, color: cs.primary),
                          ],
                        ),
                      ),
                      if (row.time case final time?) ...[
                        const SizedBox(width: 8),
                        Text(formatListTime(time, language),
                            style: timeStyle),
                      ],
                    ],
                  ),
                  SizedBox(height: desktop ? 3 : (sonar ? 7 : 4)),
                  Row(
                    children: [
                      Expanded(
                        child: DraftPreview(
                          target: target,
                          preview: row.preview,
                          text: text,
                          style: previewStyle,
                        ),
                      ),
                      UnreadBadge(count: row.unread, muted: row.muted),
                    ],
                  ),
                ],
              ),
            ),
            if (trailing case final trailing?) trailing,
          ],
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
    final size = ChatListRow.avatarSize;
    // 声呐皮肤用渐变头像，色板和 CircleAvatar 的不同
    if (isSonarSkin(context)) {
      return SkinAvatar(
          seed: row.avatarSeed,
          label: label,
          size: size,
          avatarUrl: row.avatarUrl);
    }
    final url = row.avatarUrl;
    return CircleAvatar(
      radius: size / 2,
      backgroundColor:
          url == null ? AppSkin.avatarColorFromSeed(row.avatarSeed) : null,
      backgroundImage: url == null ? null : NetworkImage(url),
      child: url == null
          ? Text(label, style: AppSkin.avatarMonogramStyle())
          : null,
    );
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
