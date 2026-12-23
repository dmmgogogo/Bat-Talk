import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../utils/exceptions.dart';
import '../../../config/app_config.dart';
import '../../../platform/desktop_caps.dart';
import '../../../models/conversation_model.dart';
import '../../../models/group_model.dart';
import '../../../models/message_model.dart';
import '../../../providers/chat_list_provider.dart';
import '../../../providers/group_provider.dart';
import '../../../providers/message_provider.dart';
import '../../../services/message_service.dart';
import '../../../services/update/update_coordinator.dart';
import '../../../utils/truncate_preview.dart';
import '../camera/photo_flow.dart';
import '../friends/new_chat_screen.dart';
import '../groups/create_group_screen.dart';
import 'archived_conversations_screen.dart';
import 'chat_list_row.dart';
import 'chat_row_actions.dart';
import 'chat_search_delegate.dart';
import '../../desktop/desktop_nav.dart';
import '../../i18n/app_language_provider.dart';
import '../../i18n/app_text.dart';
import '../../theme/app_skin.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/photo_sending.dart';
import '../../widgets/unread_badge.dart';
import '../../widgets/update_banner.dart';
import '../../widgets/sonar/sonar_search_field.dart';
import '../../widgets/tg/tg_sheet.dart';
import '../../widgets/tg/tg_widgets.dart';

/// 聊天列表：私聊和群聊混排，见 chat_list_provider.dart。
class ConversationsTab extends ConsumerStatefulWidget {
  const ConversationsTab({super.key});

  @override
  ConsumerState<ConversationsTab> createState() => _ConversationsTabState();
}

class _ConversationsTabState extends ConsumerState<ConversationsTab>
    with ChatRowActions {
  AppText get _text => AppText(ref.read(appLanguageProvider));

  @override
  void initState() {
    super.initState();
    DesktopCommands.search.addListener(_openSearch);
    UpdateCoordinator.instance.banner.addListener(_onBanner);
    Future.microtask(
        () => ref.read(conversationsProvider.notifier).loadConversations());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(resumePhotoFlow(context, ref));
    });
  }

  void _onBanner() => setState(() {});

  @override
  void dispose() {
    UpdateCoordinator.instance.banner.removeListener(_onBanner);
    DesktopCommands.search.removeListener(_openSearch);
    _scroll.dispose();
    _headerState.dispose();
    super.dispose();
  }

  Future<void> _refresh() => Future.wait([
        ref.read(conversationsProvider.notifier).refresh(),
        ref.read(groupListProvider.notifier).refresh(),
      ]);

  void _newChat() => showNewChat(context);

  void _openArchived() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const ArchivedConversationsScreen()),
    );
  }

  Future<void> _openSearch() async {
    final result = await showSearch<ChatSearchHit?>(
      context: context,
      delegate: ChatSearchDelegate(onSearch: _search, text: _text),
    );
    if (result == null || !mounted) return;
    openListedChat(context, ref, result.target);
  }

  /// 好友和群按名字找，私聊再按消息内容找，都含已归档的。名字命中的排在前面。
  Future<List<ChatSearchHit>> _search(String keyword) async {
    final conversations =
        ref.read(loadedConversationsProvider)?.values.toList() ?? const [];
    final groups = ref.read(loadedGroupsProvider)?.values ?? const <Group>[];
    final messageService = ref.read(messageServiceProvider);
    final found = await Future.wait([
      for (final c in conversations)
        _searchSingleConversation(
          messageService: messageService,
          conversation: c,
          keyword: keyword,
        ),
    ]);
    final messages = found.expand((hits) => hits).toList()
      ..sort((a, b) => b.$2.compareTo(a.$2));
    return [
      for (final c in conversations)
        if (c.contactDisplayName.toLowerCase().contains(keyword))
          ChatSearchHit(DetailTarget.chat(c.contactUserId)),
      for (final g in groups)
        if (g.groupName.toLowerCase().contains(keyword))
          ChatSearchHit(DetailTarget.group(g.id)),
      for (final (hit, _) in messages) hit,
    ];
  }

  /// 命中的消息和它的时间。
  Future<List<(ChatSearchHit, int)>> _searchSingleConversation({
    required MessageService messageService,
    required Conversation conversation,
    required String keyword,
  }) async {
    try {
      final messages = await messageService.getMessages(
        conversationId: conversation.id,
        contactUserId: conversation.contactUserId,
        limit: 200,
      );

      final hits = <(ChatSearchHit, int)>[];
      for (final message in messages) {
        final content = _getSearchableContent(message);
        if (content.isEmpty) continue;

        final lowered = content.toLowerCase();
        if (!lowered.contains(keyword)) continue;

        hits.add((
          ChatSearchHit(
            DetailTarget.chat(conversation.contactUserId),
            snippet: _buildSnippet(content, lowered, keyword),
          ),
          message.sentAt,
        ));
      }
      return hits;
    } catch (_) {
      return const [];
    }
  }

  String _getSearchableContent(Message message) {
    // 搜索结果里放不下「未经确认」的标注，所以不搜也不显示内容
    if (message.unconfirmedKey) return '';
    switch (message.messageType) {
      case AppConfig.messageTypeText:
        return message.decryptedContent?.trim() ?? '';
      default:
        return '';
    }
  }

  String _buildSnippet(String content, String lowered, String keyword) {
    final index = lowered.indexOf(keyword);
    if (index < 0) return content.replaceAll('\n', ' ');

    const around = 20;
    final start = math.max(0, index - around);
    final end = math.min(content.length, index + keyword.length + around);
    // 按码元截取可能切开 emoji，半个 emoji 会让 Text 渲染报错
    var snippet = removeLoneSurrogates(content.substring(start, end))
        .replaceAll('\n', ' ');
    if (start > 0) snippet = '...$snippet';
    if (end < content.length) snippet = '$snippet...';
    return snippet;
  }

  // ===== 列表 =====

  Widget _row(DetailTarget target, AppText text, {required bool pinnedEnd}) =>
      chatRow(target, fullDivider: pinnedEnd);

  /// 「已归档」入口，有归档会话时挂在列表顶部，样式同会话行，第二行是归档了哪些会话。
  /// 未读数一并显示，否则归档会话的未读只反映在底栏徽章上、用户点不进去。
  /// 编辑时不能选也不能点。
  Widget _archivedEntryRow(AppText text,
          {required bool pinned, required bool editing}) =>
      Consumer(
        builder: (context, ref, _) {
          final colors = TgColors.of(context);
          if (DesktopLayout.enabled) return _archivedStrip(text, ref);
          final names = [
            for (final t in ref.watch(archivedChatsProvider).items.take(8))
              ref.watch(chatRowProvider(t).select((r) => r?.name ?? ''))
          ].where((name) => name.isNotEmpty);
          return Opacity(opacity: editing ? 0.4 : 1, child: ChatRowFrame(
            pinned: pinned,
            fullDivider: true,
            editing: editing,
            onTap: editing ? null : _openArchived,
            avatar: Container(
              width: Tg.chatAvatarSize,
              height: Tg.chatAvatarSize,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color.lerp(colors.mark, Colors.white, 0.45)!,
                    colors.mark
                  ],
                ),
              ),
              child: Icon(Icons.archive_rounded,
                  size: Tg.chatAvatarSize * 0.5, color: Colors.white),
            ),
            name: text.t('conv_archived_title'),
            preview: Text(names.join(', '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: ChatRowFrame.previewStyle(context)),
            corner: UnreadBadge(
                count: ref.watch(archivedUnreadProvider), muted: true),
          ));
        },
      );

  /// 电脑上的归档条：居中的图标和文字，外面一圈细框。
  Widget _archivedStrip(AppText text, WidgetRef ref) {
    final colors = TgColors.of(context);
    final radius = BorderRadius.circular(10);
    return Container(
      height: TgMac.archive,
      padding: const EdgeInsets.fromLTRB(
          TgMac.archiveInset, TgMac.archiveInset, TgMac.archiveInset, 0),
      child: Material(
        type: MaterialType.transparency,
        shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: colors.glassBorder)),
        child: InkWell(
          borderRadius: radius,
          onTap: _openArchived,
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(Icons.archive_outlined, size: 18, color: colors.secondary),
            const SizedBox(width: 6),
            Flexible(
              child: Text(text.t('conv_archived_title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: MediaQuery.textScalerOf(context)
                      .clamp(maxScaleFactor: 1.3),
                  style: TextStyle(
                      fontSize: TgMac.personName, color: colors.secondary)),
            ),
            Icon(Icons.chevron_right_rounded,
                size: 16, color: colors.secondary),
            UnreadBadge(
                count: ref.watch(archivedUnreadProvider), muted: true, gap: 4),
          ]),
        ),
      ),
    );
  }

  void _createGroup() =>
      showTgSheet<void>(context, (_) => const CreateGroupScreen());

  Widget _filterBar(AppText text) => Consumer(
        builder: (context, ref, _) {
          final unread =
              ref.watch(filterUnreadProvider(ChatFilter.unread));
          return TgSegments(
            labels: [
              text.t('sonar_filter_all'),
              '${text.t('sonar_filter_unread')}${unread > 0 ? ' $unread' : ''}',
              text.t('sonar_filter_groups'),
            ],
            selected: ref.watch(chatFilterProvider).index,
            onSelected: (i) => ref.read(chatFilterProvider.notifier).state =
                ChatFilter.values[i],
          );
        },
      );

  /// 顶栏和筛选条，底色与下面的第一行一致：露着置顶区时是浅灰。
  Widget _header(AppText text,
      {required bool pinned,
      required bool blur,
      required bool editing,
      required bool canEdit}) {
    final desktop = DesktopLayout.enabled;
    final color = pinned
        ? TgColors.of(context).pinned
        : Theme.of(context).scaffoldBackgroundColor;
    return ClipRect(
      child: BackdropFilter(
        enabled: blur,
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          decoration: BoxDecoration(
            color: color.withValues(alpha: blur ? 0.85 : 1),
          ),
          foregroundDecoration: BoxDecoration(
            border: blur
                ? Border(
                    bottom: BorderSide(
                        color: TgColors.of(context).glassBorder,
                        width: Tg.hairline))
                : null,
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        TgHeader(
          title: text.t('tab_chats'),
          leading: desktop
              ? null
              : editButton(editing: editing, enabled: canEdit),
          trailing: editing ? null : Row(mainAxisSize: MainAxisSize.min, children: [
            if (DesktopCaps.camera) ...[
              TgButton(
                icon: Icons.photo_camera_outlined,
                tooltip: text.t('take_photo'),
                onPressed: () => startPhotoFlow(context, ref),
              ),
              const SizedBox(width: Tg.headerButtonGap),
            ],
            TgButton(
              icon: desktop ? Icons.edit_square : Icons.add_rounded,
              iconSize: 22,
              filled: true,
              tooltip: text.t('new_chat'),
              onPressed: _newChat,
            ),
          ]),
        ),
        if (desktop)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                TgMac.side, 0, TgMac.side, TgMac.headerPadding),
            child: _searchField(text),
          ),
        // 手机上没有筛选，标题下面直接是列表
        if (desktop && !DesktopNav.hasRail(context)) Padding(
          padding:
              EdgeInsets.fromLTRB(
                  Tg.listSide, 0, Tg.listSide, Tg.segmentBottom),
          child: _filterBar(text),
        ),
          ]),
        ),
      ),
    );
  }

  Widget _searchField(AppText text) =>
      SonarSearchField(
          hintText: DesktopLayout.enabled
              ? '${text.t('search')} (⌘K)'
              : text.t('search'),
          onTap: _openSearch);

  /// 私聊或群聊没有加载出来：另一边照常显示，点这里只重试失败的。
  Widget _failureStrip(AppText text,
      {required bool conversations, required bool groups}) {
    final cs = Theme.of(context).colorScheme;
    final key = conversations && groups
        ? 'chats_all_failed'
        : conversations
            ? 'chats_private_failed'
            : 'chats_groups_failed';
    return Material(
      color: cs.errorContainer,
      child: InkWell(
        onTap: () {
          if (conversations) ref.read(conversationsProvider.notifier).refresh();
          if (groups) ref.read(groupListProvider.notifier).refresh();
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(children: [
            Icon(Icons.error_outline, size: 18, color: cs.onErrorContainer),
            const SizedBox(width: 10),
            Expanded(
              child: Text(text.t(key),
                  style: TextStyle(fontSize: 13, color: cs.onErrorContainer)),
            ),
            Icon(Icons.refresh, size: 18, color: cs.onErrorContainer),
          ]),
        ),
      ),
    );
  }

  Widget _errorView(AppText text, Object error) => Padding(
        padding: EdgeInsets.fromLTRB(24, 0, 24, Tg.listBottom),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.error_outline,
                size: 48, color: Theme.of(context).colorScheme.error),
            const SizedBox(height: 16),
            Text('${text.t('load_failed')}: ${errorText(error)}',
                textAlign: TextAlign.center),
            const SizedBox(height: 16),
            ElevatedButton(onPressed: _refresh, child: Text(text.t('retry'))),
          ],
        ),
      );

  Widget _emptyView(AppText text, ChatFilter filter) => switch (filter) {
        ChatFilter.all => EmptyState(
            icon: Icons.chat_bubble_rounded,
            title: text.t('empty_conversations'),
            subtitle: text.t('chats_empty_hint'),
            actionLabel: text.t('new_chat'),
            onAction: _newChat,
            topOffset: 96,
          ),
        ChatFilter.unread => EmptyState(
            icon: Icons.mark_chat_read_rounded,
            title: text.t('chats_no_unread'),
            topOffset: 96,
          ),
        ChatFilter.groups => EmptyState(
            icon: Icons.groups_rounded,
            title: text.t('groups_empty'),
            subtitle: text.t('groups_empty_hint'),
            actionLabel: text.t('groups_create'),
            onAction: _createGroup,
            topOffset: 96,
          ),
      };

  /// 搜索框占的高度。手机上它是列表的第一项，一开始收在顶栏后面，往下拉就露出来。
  static const double _searchExtent = Tg.field + Tg.searchBottom;
  final _scroll = ScrollController();
  bool _searchHidden = false;

  /// 列表第一次出来时把搜索框收到顶栏后面，会话再少也一样（见 [_searchFiller]）。
  void _hideSearchOnce() {
    if (_searchHidden || DesktopLayout.enabled) return;
    _searchHidden = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final position = _scroll.position;
      if (position.pixels == 0 && position.maxScrollExtent >= _searchExtent) {
        _scroll.jumpTo(_searchExtent);
      }
    });
  }

  /// 会话不满一屏时补在末尾的空白，刚好够把搜索框推到顶栏后面。
  Widget _searchFiller() => SliverLayoutBuilder(
        builder: (context, constraints) => SliverToBoxAdapter(
          child: SizedBox(
              height: math.max(
                  0,
                  constraints.viewportMainAxisExtent +
                      _searchExtent -
                      constraints.precedingScrollExtent)),
        ),
      );

  /// 顶栏的样子：（置顶区还露着, 下面有内容滚过去了）。
  final _headerState = ValueNotifier((true, false));

  void _onScroll(double pixels, double pinnedEnd) => _headerState.value = (
        (pixels < pinnedEnd),
        (pixels > (DesktopLayout.enabled || _wasEditing ? 0 : _searchExtent) + 1),
      );

  /// 搜索框露出一半时松手：收回去或者完全露出来。
  void _snapSearch(ScrollMetrics m) {
    if (DesktopLayout.enabled ||
        _wasEditing ||
        m.maxScrollExtent < _searchExtent) {
      return;
    }
    if (m.pixels <= 0 || m.pixels >= _searchExtent) return;
    final to = m.pixels < _searchExtent / 2 ? 0.0 : _searchExtent;
    Future.microtask(() {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.animateTo(to,
          duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
    });
  }

  /// 新版本提醒占的高度，没有提醒时为 0。
  static double get _bannerExtent =>
      UpdateCoordinator.instance.banner.value == null
          ? 0
          : UpdateBanner.extent;

  /// 编辑时没有搜索框和新版本提醒。去掉和放回时把位置也挪一下，列表看起来不动。
  bool _wasEditing = false;
  void _keepPosition(bool editing) {
    if (editing == _wasEditing) return;
    _wasEditing = editing;
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    position.correctBy(editing
        ? -math.min(position.pixels, _searchExtent + _bannerExtent)
        // 停在最上面时只收起搜索框，提醒照常露出来
        : _searchExtent + (position.pixels > 0 ? _bannerExtent : 0));
  }

  /// 私聊和群聊各自加载，一边失败或还没好时先显示另一边。
  Widget _content(AppText text) {
    final conversationsError = ref.watch(
        conversationsProvider.select((s) => s.hasError ? s.error : null));
    final groupsError =
        ref.watch(groupListProvider.select((s) => s.hasError ? s.error : null));
    final conversationsLoaded =
        ref.watch(loadedConversationsProvider.select((m) => m != null));
    final groupsLoaded =
        ref.watch(loadedGroupsProvider.select((m) => m != null));
    // 筛选只有电脑上有
    final filter = DesktopLayout.enabled
        ? ref.watch(chatFilterProvider)
        : ChatFilter.all;
    final targets = ref.watch(visibleChatsProvider(filter)).items;
    final hasArchived =
        ref.watch(archivedChatsProvider.select((t) => t.items.isNotEmpty));
    final editing = !DesktopLayout.enabled &&
        ref.watch(chatSelectionProvider(false).select((s) => s != null));
    _keepPosition(editing);
    if (DesktopLayout.enabled) {
      DesktopNav.visibleOrder[DesktopTab.chats] = targets;
    }

    final error = conversationsError ?? groupsError;
    final waiting = (!conversationsLoaded && conversationsError == null) ||
        (!groupsLoaded && groupsError == null);
    final nothingLoaded = !conversationsLoaded && !groupsLoaded;
    // 没有会话时显示的内容
    final Widget? placeholder;
    if (targets.isNotEmpty) {
      placeholder = null;
      if (!waiting) _hideSearchOnce();
    } else if (waiting) {
      placeholder = const Center(child: CircularProgressIndicator());
    } else if (error != null && !(conversationsLoaded && groupsLoaded)) {
      // 有一边没加载出来，不能说「暂无会话」
      placeholder = _errorView(text, error);
    } else {
      placeholder = _emptyView(text, filter);
    }

    final pinnedCount = ref.watch(pinnedCountProvider(filter));
    final pinned = pinnedCount > 0 && !DesktopLayout.enabled;
    final rowHeight = ChatListRow.height(context);
    final archivedRows = hasArchived ? 1 : 0;
    // 滚过置顶区之后顶栏换回白底
    final searchExtent =
        DesktopLayout.enabled || editing ? 0.0 : _searchExtent;
    final update =
        editing ? null : UpdateCoordinator.instance.banner.value;
    final mobileBanner =
        update == null || DesktopLayout.enabled ? 0.0 : UpdateBanner.extent;
    final pinnedEnd = searchExtent +
        mobileBanner +
        (pinnedCount + archivedRows) * rowHeight;

    // 换了筛选、置顶变了，位置没动也要重新算
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _onScroll(_scroll.position.pixels, pinnedEnd);
      }
    });
    final headerHeight = _headerHeight(context);
    return Stack(children: [
      Positioned.fill(
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.depth != 0) return false;
            if (n is ScrollUpdateNotification) {
              _onScroll(n.metrics.pixels, pinnedEnd);
            } else if (n is ScrollEndNotification) {
              _snapSearch(n.metrics);
            }
            return false;
          },
          child: RefreshIndicator(
            edgeOffset: headerHeight,
            // 编辑时不能下拉
            notificationPredicate: (n) => !editing && n.depth == 0,
            onRefresh: _refresh,
            child: CustomScrollView(
              controller: _scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverToBoxAdapter(child: SizedBox(height: headerHeight)),
                if (!DesktopLayout.enabled && !editing)
                  SliverToBoxAdapter(
                    child: Container(
                      height: _searchExtent,
                      color: pinned ? TgColors.of(context).pinned : null,
                      padding: const EdgeInsets.fromLTRB(
                          Tg.side, 0, Tg.side, Tg.searchBottom),
                      child: _searchField(text),
                    ),
                  ),
                if (update != null && !DesktopLayout.enabled)
                  SliverToBoxAdapter(
                      child: UpdateBanner(release: update, pinned: pinned)),
                const SliverToBoxAdapter(child: PhotoSendingStrip()),
                if (error != null && !nothingLoaded)
                  SliverToBoxAdapter(
                    child: _failureStrip(text,
                        conversations: conversationsError != null,
                        groups: groupsError != null),
                  ),
                if (hasArchived)
                  SliverToBoxAdapter(
                      child: _archivedEntryRow(text,
                          pinned: pinned, editing: editing)),
                if (placeholder != null)
                  SliverFillRemaining(hasScrollBody: false, child: placeholder)
                else
                  SliverList.builder(
                    itemCount: targets.length,
                    itemBuilder: (_, i) => _row(targets[i], text,
                        pinnedEnd: pinned && i == pinnedCount - 1),
                  ),
                if (placeholder == null)
                  SliverToBoxAdapter(
                      // 电脑上的提醒悬浮在列表上面，末尾多留一点
                      child: SizedBox(
                          height: Tg.listBottom +
                              (update != null && DesktopLayout.enabled
                                  ? UpdateBanner.extent
                                  : 0))),
                if (placeholder == null && !DesktopLayout.enabled && !editing)
                  _searchFiller(),
              ],
            ),
          ),
        ),
      ),
      Positioned(
        left: 0,
        right: 0,
        top: 0,
        height: headerHeight,
        child: ValueListenableBuilder(
          valueListenable: _headerState,
          builder: (_, state, __) =>
              _header(text,
                  pinned: pinned && state.$1,
                  blur: state.$2,
                  editing: editing,
                  canEdit: targets.isNotEmpty),
        ),
      ),
      if (editing)
        Positioned(left: 0, right: 0, bottom: 0, child: selectionBar(targets)),
      if (waiting && targets.isNotEmpty)
        Positioned(
          left: 0,
          right: 0,
          top: headerHeight,
          child: const LinearProgressIndicator(minHeight: 2),
        ),
    ]);
  }

  static double _headerHeight(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top + Tg.headerTop;
    final segments = Tg.segmentSize + Tg.segmentBottom;
    return DesktopLayout.enabled
        ? top +
            TgMac.header +
            Tg.headerBottom +
            TgMac.search +
            TgMac.headerPadding +
            (DesktopNav.hasRail(context) ? 0 : segments)
        : top + Tg.buttonSize + Tg.headerBottom;
  }

  @override
  Widget build(BuildContext context) {
    final page = Scaffold(
      body: AppSkin.background(
        child: _content(AppText(ref.watch(appLanguageProvider))),
      ),
    );
    if (DesktopLayout.enabled) return page;
    return PopScope(
      // 安卓返回键先退出编辑
      canPop: ref.watch(chatSelectionProvider(false).select((s) => s == null)),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setSelection(null);
      },
      child: page,
    );
  }
}
