import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../platform/desktop_caps.dart';
import '../../../providers/chat_list_provider.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/list_metrics.dart';
import '../../widgets/tg/tg_widgets.dart';
import 'chat_row_actions.dart';

/// 已归档的私聊和群聊。归档只是本机状态（和置顶一样），这里不做任何服务端调用。
class ArchivedConversationsScreen extends ConsumerStatefulWidget {
  const ArchivedConversationsScreen({super.key});

  @override
  ConsumerState<ArchivedConversationsScreen> createState() =>
      _ArchivedConversationsScreenState();
}

class _ArchivedConversationsScreenState
    extends ConsumerState<ArchivedConversationsScreen> with ChatRowActions {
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
                      return chatRow(
                        target,
                        // 电脑上归档页没有右键菜单
                        menu: !DesktopLayout.enabled,
                        trailing: IconButton(
                          visualDensity: rowIconDensity,
                          icon: Icon(Icons.unarchive_outlined,
                              size: rowIconSize,
                              color: theme.colorScheme.primary),
                          tooltip: text.t('conv_unarchive'),
                          onPressed: () => unarchive(target),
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
