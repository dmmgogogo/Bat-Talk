import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/chat_list_provider.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import 'chat_list_row.dart';

/// 已归档的私聊和群聊。归档只是本机状态（和置顶一样），这里不做任何服务端调用。
class ArchivedConversationsScreen extends ConsumerStatefulWidget {
  const ArchivedConversationsScreen({super.key});

  @override
  ConsumerState<ArchivedConversationsScreen> createState() =>
      _ArchivedConversationsScreenState();
}

class _ArchivedConversationsScreenState
    extends ConsumerState<ArchivedConversationsScreen> {
  Future<void> _unarchive(DetailTarget target, AppText text) async {
    final flags = ref.read(chatFlagsProvider.notifier);
    var done = true;
    try {
      if (target.isGroup) {
        await flags.setGroupArchived(target.id, false);
      } else {
        final conversation = ref.read(loadedConversationsProvider)?[target.id];
        if (conversation == null) return;
        await flags.setConversationArchived(conversation.id, false);
      }
    } catch (e) {
      debugPrint('保存归档状态失败: $e');
      done = false;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content:
              Text(text.t(done ? 'conv_unarchived_toast' : 'operation_failed')),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText(ref.watch(appLanguageProvider));
    final targets = ref.watch(archivedChatsProvider).items;

    return Scaffold(
      appBar: AppBar(title: Text(text.t('conv_archived_title'))),
      body: AppSkin.background(
        child: targets.isEmpty
            ? Center(
                child: Text(
                  text.t('conv_archived_empty'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              )
            : ListView.separated(
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: targets.length,
                separatorBuilder: (_, __) => Divider(
                  height: 1,
                  indent: 90,
                  endIndent: 16,
                  color:
                      theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
                ),
                itemBuilder: (context, index) {
                  final target = targets[index];
                  return desktopRow(
                    target: target,
                    child: ChatListRow(
                      target: target,
                      onTap: () => openListedChat(context, ref, target),
                      trailing: IconButton(
                        icon: const Icon(Icons.unarchive_outlined),
                        tooltip: text.t('conv_unarchive'),
                        onPressed: () => _unarchive(target, text),
                      ),
                    ),
                  );
                },
              ),
      ),
    );
  }
}
