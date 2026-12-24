// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:flutter/foundation.dart' as foundation;
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';

import '../../../../models/sticker.dart';
import '../../../../services/auth_service.dart';
import '../../../../services/local_store.dart';
import '../../../i18n/app_text.dart';

/// 单聊 / 群聊共用的表情面板（参照 Telegram）：底部「Emoji / 贴纸」两个标签，
/// Emoji 页插入输入框，贴纸页按组左右切换、点一下直接发送。
/// 两页的「最近使用」都只在用过之后才出现，排在第一个；没用过时不显示空的那一栏。
class ExpressionPanel extends StatefulWidget {
  final AppText text;
  final void Function(Category? category, Emoji emoji) onEmojiSelected;

  /// 返回是否真的发出去了；没发出去（发送中、缺密钥、失败）不记进最近使用。
  final Future<bool> Function(StickerRef sticker) onStickerSelected;

  const ExpressionPanel({
    super.key,
    required this.text,
    required this.onEmojiSelected,
    required this.onStickerSelected,
  });

  static const double contentHeight = 260;

  @override
  State<ExpressionPanel> createState() => _ExpressionPanelState();
}

class _ExpressionPanelState extends State<ExpressionPanel> {
  /// 和置顶/归档等本机状态同放 chat_local_state，键带用户 id，同一台设备换账号不串。
  static const String _boxName = 'chat_local_state';
  static const int _stickerTab = 1;

  int _tab = 0;

  /// 用户在面板上操作过（切标签 / 发贴纸）。box 还没打开、异步读回来时不能再覆盖这些操作。
  bool _touched = false;

  /// 最近使用的贴纸（存本机，点一下就更新）。
  List<String> _recent = const [];

  /// 打开面板时的最近使用，「最近使用」页显示它。面板开着时不跟着变，
  /// 免得贴纸在手指下面换位置、页码跳动；刚发的贴纸下次打开面板时排在最前面。
  List<StickerRef> _shownRecent = const [];
  bool get _showRecentPage => _shownRecent.isNotEmpty;

  /// 贴纸页的页码：有「最近使用」时它是第 0 页，之后依次是 [StickerCatalog.packs]。
  int _page = 0;
  final PageController _pageController = PageController();

  /// Emoji 页同理：没用过表情就不显示「最近」那一栏（null = 还在读取）。
  /// 读过一次就记在内存里，再打开面板不用等读取、不会先空白一下。
  static bool? _hasRecentEmojiCache;
  bool? _hasRecentEmoji = _hasRecentEmojiCache;
  final _emojiPickerKey = GlobalKey<EmojiPickerState>();

  String? get _keySuffix {
    final uid = AuthService().getCurrentUserId();
    return uid == null ? null : '$uid';
  }

  @override
  void initState() {
    super.initState();
    _restore();
    _loadRecentEmoji();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  /// box 已经打开（聊天页加载置顶时就会打开）就同步读，避免先闪一下默认标签再切过去。
  void _restore() {
    final suffix = _keySuffix;
    if (suffix == null) return;
    if (Hive.isBoxOpen(_boxName)) {
      _applyLocalState(Hive.box(_boxName), suffix);
    } else {
      _openBoxAndRestore(suffix);
    }
  }

  Future<void> _openBoxAndRestore(String suffix) async {
    try {
      final box = await LocalStore.openBox(_boxName);
      if (mounted && !_touched) setState(() => _applyLocalState(box, suffix));
    } catch (e) {
      debugPrint('读取表情面板本机状态失败: $e');
    }
  }

  void _applyLocalState(Box box, String suffix) {
    final tab = box.get('expression_panel_tab_$suffix');
    final recent = box.get('sticker_recent_$suffix');
    _tab = tab == _stickerTab ? _stickerTab : 0;
    _shownRecent = recent is List
        ? recent
            .whereType<String>()
            .map(StickerRef.fromKey)
            .whereType<StickerRef>()
            .toList()
        : const [];
    _recent = [for (final s in _shownRecent) s.key];
  }

  Future<void> _loadRecentEmoji() async {
    var hasRecent = false;
    try {
      hasRecent = (await EmojiPickerUtils().getRecentEmojis()).isNotEmpty;
    } catch (e) {
      debugPrint('读取最近使用的表情失败: $e');
    }
    _hasRecentEmojiCache = hasRecent;
    if (mounted && _hasRecentEmoji == null) {
      setState(() => _hasRecentEmoji = hasRecent);
    }
  }

  Future<void> _put(String key, Object value) async {
    final suffix = _keySuffix;
    if (suffix == null) return;
    try {
      final box = await LocalStore.openBox(_boxName);
      await box.put('${key}_$suffix', value);
    } catch (e) {
      debugPrint('保存表情面板本机状态失败: $e');
    }
  }

  void _selectTab(int tab) {
    if (tab == _tab) return;
    _touched = true;
    setState(() => _tab = tab);
    _put('expression_panel_tab', tab);
  }

  Future<void> _onStickerTap(StickerRef sticker) async {
    _touched = true;
    if (!await widget.onStickerSelected(sticker)) return;
    _recent = pushRecentSticker(_recent, sticker.key);
    _put('sticker_recent', _recent);
  }

  void _goToPage(int page) {
    setState(() => _page = page);
    _pageController.animateToPage(
      page,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ColoredBox(
      color: theme.colorScheme.surface,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: ExpressionPanel.contentHeight,
              child: IndexedStack(
                index: _tab,
                children: [
                  _buildEmojiPage(theme),
                  _buildStickerPage(theme),
                ],
              ),
            ),
            Divider(height: 0.5, thickness: 0.5, color: theme.dividerColor),
            _buildTabBar(theme),
          ],
        ),
      ),
    );
  }

  Widget _buildTabBar(ThemeData theme) {
    Widget tab(int index, String label) {
      final selected = _tab == index;
      return GestureDetector(
        onTap: () => _selectTab(index),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? theme.colorScheme.primary.withValues(alpha: 0.14)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            label,
            style: theme.textTheme.labelLarge?.copyWith(
              color: selected
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurfaceVariant,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      );
    }

    return SizedBox(
      height: 44,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          tab(0, widget.text.t('expression_tab_emoji')),
          const SizedBox(width: 12),
          tab(_stickerTab, widget.text.t('expression_tab_stickers')),
        ],
      ),
    );
  }

  Widget _buildEmojiPage(ThemeData theme) {
    final hasRecent = _hasRecentEmoji;
    if (hasRecent == null) return const SizedBox.shrink();
    final config = Config(
      height: ExpressionPanel.contentHeight,
      emojiViewConfig: EmojiViewConfig(
        columns: 8,
        emojiSizeMax: 28 *
            (foundation.defaultTargetPlatform == TargetPlatform.iOS
                ? 1.20
                : 1.0),
        backgroundColor: theme.colorScheme.surface,
      ),
      categoryViewConfig: CategoryViewConfig(
        // 没用过表情就不显示空的「最近」栏，直接从笑脸开始；用过就把「最近」放第一个
        initCategory: hasRecent ? Category.RECENT : Category.SMILEYS,
        recentTabBehavior:
            hasRecent ? RecentTabBehavior.RECENT : RecentTabBehavior.NONE,
        backgroundColor: theme.colorScheme.surface,
        indicatorColor: theme.colorScheme.primary,
        iconColorSelected: theme.colorScheme.primary,
        iconColor: theme.colorScheme.onSurfaceVariant,
      ),
      bottomActionBarConfig: const BottomActionBarConfig(enabled: false),
      searchViewConfig: SearchViewConfig(
        backgroundColor: theme.colorScheme.surface,
        buttonIconColor: theme.colorScheme.primary,
      ),
    );
    return EmojiPicker(
      key: _emojiPickerKey,
      config: config,
      onEmojiSelected: (category, emoji) {
        // 不显示「最近」栏时库不会记录用过的表情，自己记一笔，下次打开面板就有了
        if (!hasRecent) {
          _hasRecentEmojiCache = true;
          EmojiPickerUtils().addEmojiToRecentlyUsed(
              key: _emojiPickerKey, emoji: emoji, config: config);
        }
        widget.onEmojiSelected(category, emoji);
      },
    );
  }

  Widget _buildStickerPage(ThemeData theme) {
    const packs = StickerCatalog.packs;
    final firstPackPage = _showRecentPage ? 1 : 0;
    return Column(
      children: [
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            children: [
              if (_showRecentPage)
                _packButton(
                  theme,
                  page: 0,
                  tooltip: widget.text.t('sticker_recent'),
                  child: Icon(
                    Icons.access_time_rounded,
                    size: 24,
                    color: _page == 0
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              for (var i = 0; i < packs.length; i++)
                _packButton(
                  theme,
                  page: firstPackPage + i,
                  child:
                      StickerImage(sticker: packs[i].stickers.first, size: 30),
                ),
            ],
          ),
        ),
        Expanded(
          child: PageView(
            controller: _pageController,
            onPageChanged: (page) => setState(() => _page = page),
            children: [
              if (_showRecentPage) _stickerGrid(_shownRecent),
              for (final pack in packs) _stickerGrid(pack.stickers),
            ],
          ),
        ),
      ],
    );
  }

  Widget _packButton(ThemeData theme,
      {required int page, required Widget child, String? tooltip}) {
    final selected = _page == page;
    final button = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: Material(
        color: selected
            ? theme.colorScheme.primary.withValues(alpha: 0.14)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => _goToPage(page),
          child: SizedBox(width: 40, height: 40, child: Center(child: child)),
        ),
      ),
    );
    return tooltip == null ? button : Tooltip(message: tooltip, child: button);
  }

  Widget _stickerGrid(List<StickerRef> stickers) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 96,
        mainAxisSpacing: 4,
        crossAxisSpacing: 4,
      ),
      itemCount: stickers.length,
      itemBuilder: (context, i) {
        final sticker = stickers[i];
        return Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _onStickerTap(sticker),
            child: Padding(
              padding: const EdgeInsets.all(6),
              child: StickerImage(sticker: sticker, size: 80),
            ),
          ),
        );
      },
    );
  }
}

/// 贴纸图片：从本地资源按显示尺寸解码（不放大），资源缺失时显示占位图标。
class StickerImage extends StatelessWidget {
  final StickerRef sticker;
  final double size;

  const StickerImage({super.key, required this.sticker, required this.size});

  @override
  Widget build(BuildContext context) {
    final px = (size * MediaQuery.devicePixelRatioOf(context)).round();
    return Image.asset(
      sticker.assetPath,
      width: size,
      height: size,
      fit: BoxFit.contain,
      cacheWidth: px,
      filterQuality: FilterQuality.medium,
      errorBuilder: (context, error, stack) => SizedBox(
        width: size,
        height: size,
        child: Icon(
          Icons.image_not_supported_outlined,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
