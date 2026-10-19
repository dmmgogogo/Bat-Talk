import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:flutter/foundation.dart' as foundation;
import 'package:flutter/material.dart';
import 'package:hive/hive.dart';

import '../../../../models/sticker.dart';
import '../../../../services/auth_service.dart';
import '../../../i18n/app_text.dart';

/// 单聊 / 群聊共用的表情面板（参照 Telegram）：底部「Emoji / 贴纸」两个标签，
/// Emoji 页插入输入框，贴纸页按组左右切换、点一下直接发送，第一页是最近使用。
class ExpressionPanel extends StatefulWidget {
  final AppText text;
  final void Function(Category? category, Emoji emoji) onEmojiSelected;
  final void Function(StickerRef sticker) onStickerSelected;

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
  List<String> _recent = const [];

  /// 贴纸页的页码：0 = 最近使用，之后依次是 [StickerCatalog.packs]。
  int _page = 1;
  PageController _pageController = PageController(initialPage: 1);

  String? get _keySuffix {
    final uid = AuthService().getCurrentUserId();
    return uid == null ? null : '$uid';
  }

  @override
  void initState() {
    super.initState();
    _restore();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _restore() async {
    final suffix = _keySuffix;
    if (suffix == null) return;
    try {
      final box = await Hive.openBox(_boxName);
      final tab = box.get('expression_panel_tab_$suffix');
      final recent = box.get('sticker_recent_$suffix');
      if (!mounted) return;
      final recentKeys = recent is List
          ? recent
              .whereType<String>()
              .where((k) => StickerRef.fromKey(k) != null)
              .toList()
          : <String>[];
      final page = recentKeys.isEmpty ? 1 : 0;
      setState(() {
        _tab = tab == _stickerTab ? _stickerTab : 0;
        _recent = recentKeys;
        _page = page;
      });
      if (_pageController.hasClients) {
        _pageController.jumpToPage(page);
      } else {
        _pageController.dispose();
        _pageController = PageController(initialPage: page);
      }
    } catch (e) {
      debugPrint('读取表情面板本机状态失败: $e');
    }
  }

  Future<void> _put(String key, Object value) async {
    final suffix = _keySuffix;
    if (suffix == null) return;
    try {
      final box = await Hive.openBox(_boxName);
      await box.put('${key}_$suffix', value);
    } catch (e) {
      debugPrint('保存表情面板本机状态失败: $e');
    }
  }

  void _selectTab(int tab) {
    if (tab == _tab) return;
    setState(() => _tab = tab);
    _put('expression_panel_tab', tab);
  }

  void _onStickerTap(StickerRef sticker) {
    widget.onStickerSelected(sticker);
    setState(() => _recent = pushRecentSticker(_recent, sticker.key));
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
    return EmojiPicker(
      onEmojiSelected: widget.onEmojiSelected,
      config: Config(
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
      ),
    );
  }

  Widget _buildStickerPage(ThemeData theme) {
    const packs = StickerCatalog.packs;
    return Column(
      children: [
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            children: [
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
                  page: i + 1,
                  child: StickerImage(sticker: packs[i].stickers.first, size: 30),
                ),
            ],
          ),
        ),
        Expanded(
          child: PageView(
            controller: _pageController,
            onPageChanged: (page) => setState(() => _page = page),
            children: [
              _recent.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 32),
                        child: Text(
                          widget.text.t('sticker_recent_empty'),
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    )
                  : _stickerGrid(_recent
                      .map(StickerRef.fromKey)
                      .whereType<StickerRef>()
                      .toList()),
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
