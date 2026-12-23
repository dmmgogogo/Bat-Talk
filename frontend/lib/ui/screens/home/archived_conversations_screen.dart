import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/chat_list_provider.dart';
import '../../desktop/desktop_nav.dart';
import '../../desktop/desktop_row.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/list_metrics.dart';
import '../../widgets/tg/tg_widgets.dart';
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
      body: AppSkin.background(
        child: Column(children: [
          TgHeader(
            title: text.t('conv_archived_title'),
            leading: TgButton(
              icon: Icons.arrow_back_ios_new_rounded,
              iconSize: 20,
              tooltip: MaterialLocalizations.of(context).backButtonTooltip,
              onPressed: () => Navigator.maybePop(context),
            ),
          ),
          Expanded(
            child: targets.isEmpty
                ? EmptyState(
                    icon: Icons.archive_rounded,
                    title: text.t('conv_archived_empty'),
                  )
                : ListView.builder(
                    padding: EdgeInsets.only(
                        bottom: MediaQuery.paddingOf(context).bottom + 16),
                    itemCount: targets.length,
                    itemBuilder: (context, index) {
                      final target = targets[index];
                      return desktopRow(
                        target: target,
                        child: ChatListRow(
                          target: target,
                          onTap: () => openListedChat(context, ref, target),
                          trailing: IconButton(
                            visualDensity: rowIconDensity,
                            icon: Icon(Icons.unarchive_outlined,
                                size: rowIconSize,
                                color: theme.colorScheme.primary),
                            tooltip: text.t('conv_unarchive'),
                            onPressed: () => _unarchive(target, text),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ]),
      ),
    );
  }
}
