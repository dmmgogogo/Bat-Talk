import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/json_utils.dart';
import '../../../utils/exceptions.dart';
import '../../../models/conversation_model.dart';
import '../../../providers/message_provider.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../i18n/list_time.dart';
import '../../theme/app_skin.dart';
import '../../widgets/unread_badge.dart';
import '../../widgets/draft_preview.dart';
import '../../widgets/sonar/skin_avatar.dart';
import '../chat/chat_screen.dart';

/// 已归档会话列表。
///
/// 归档只是本机状态（和置顶一样存在 Hive 里），这里不做任何服务端调用：
/// 列表数据仍然来自 [conversationsProvider]，只按归档 ID 过滤。
class ArchivedConversationsScreen extends ConsumerStatefulWidget {
  const ArchivedConversationsScreen({
    super.key,
    required this.archivedIds,
    required this.onUnarchive,
  });

  /// 进入本页时的归档会话 ID（父页负责持久化）。
  final Set<int> archivedIds;

  /// 取消归档回调，由父页更新状态并落盘。
  final Future<void> Function(Conversation conversation) onUnarchive;

  @override
  ConsumerState<ArchivedConversationsScreen> createState() =>
      _ArchivedConversationsScreenState();
}

class _ArchivedConversationsScreenState
    extends ConsumerState<ArchivedConversationsScreen> {
  late final Set<int> _ids = {...widget.archivedIds};

  Future<void> _unarchive(Conversation conversation, AppText text) async {
    setState(() => _ids.remove(conversation.id));
    await widget.onUnarchive(conversation);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text.t('conv_unarchived_toast')),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  void _openChat(Conversation conversation) {
    openChatRoute(
      context,
      target: DetailTarget.chat(conversation.contactUserId),
      builder: (_) => ChatScreen(
        conversationId: conversation.id,
        contactId: conversation.contactUserId,
        contactName: conversation.contactDisplayName,
        contactAvatar: conversation.contactAvatar,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final language = ref.watch(appLanguageProvider);
    final text = AppText(language);
    final conversationsAsync = ref.watch(conversationsProvider);

    return Scaffold(
      appBar: AppBar(title: Text(text.t('conv_archived_title'))),
      body: AppSkin.background(
        child: conversationsAsync.when(
          data: (all) {
            final archived =
                all.where((c) => _ids.contains(c.id)).toList(growable: false);
            if (archived.isEmpty) {
              return Center(
                child: Text(
                  text.t('conv_archived_empty'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              );
            }
            return ListView.separated(
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: archived.length,
              separatorBuilder: (_, __) => Divider(
                height: 1,
                indent: 90,
                endIndent: 16,
                color:
                    theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
              ),
              itemBuilder: (context, index) {
                final conversation = archived[index];
                final name = conversation.contactDisplayName;
                final row = ListTile(
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  leading: SkinAvatar(
                    seed:
                        '${conversation.contactUserId}-${conversation.contactUsername}',
                    label: name.isNotEmpty ? name[0].toUpperCase() : 'U',
                    size: 46,
                    avatarUrl: conversation.contactAvatar,
                  ),
                  title: Row(
                    children: [
                      Expanded(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        formatListTime(
                            JsonUtils.dateFromSeconds(conversation.lastActiveAt),
                            language),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  subtitle: Row(
                    children: [
                      Expanded(
                        child: DraftPreview(
                          target: DetailTarget.chat(conversation.contactUserId),
                          preview: conversation.lastMessage,
                          text: text,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      UnreadBadge(count: conversation.unreadCount),
                    ],
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.unarchive_outlined),
                    tooltip: text.t('conv_unarchive'),
                    onPressed: () => _unarchive(conversation, text),
                  ),
                  onTap: () => _openChat(conversation),
                );
                return desktopRow(
                  target: DetailTarget.chat(conversation.contactUserId),
                  child: row,
                );
              },
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(
            child: Text('${text.t('load_failed')}: ${errorText(error)}'),
          ),
        ),
      ),
    );
  }
}
