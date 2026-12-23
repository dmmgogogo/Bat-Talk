import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/chat_list_provider.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../theme/tg_chat_metrics.dart';
import '../theme/tg_mac_metrics.dart';
import '../theme/tg_metrics.dart';

/// 左窄栏：顶部留给红绿灯，下面是聊天列表的三个筛选。
class DesktopRail extends ConsumerWidget {
  const DesktopRail(
      {super.key, required this.onSelected, this.onWallpaper = true});

  /// 后面是聊天背景还是灰底。
  final bool onWallpaper;

  /// 选了筛选之后调用，由外壳切到聊天标签。
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = AppText(ref.watch(appLanguageProvider));
    final dark = Theme.of(context).brightness == Brightness.dark;
    final current = ref.watch(chatFilterProvider);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: dark
            ? const Color(0x14FFFFFF)
            : onWallpaper
                ? const Color(0x66FFFFFF)
                : const Color(0x0F000000),
        borderRadius: BorderRadius.circular(TgMac.paneRadius),
        border: Border.all(
            color: TgColors.of(context).glassBorder, width: Tg.hairline),
      ),
      // 窗口矮、字号大时可以滚动
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(top: TgMac.railTop),
        child: Column(children: [
          for (final (filter, icon, label) in [
            (ChatFilter.all, Icons.forum_rounded, 'sonar_filter_all'),
            (
              ChatFilter.unread,
              Icons.chat_bubble_rounded,
              'sonar_filter_unread'
            ),
            (ChatFilter.groups, Icons.groups_rounded, 'sonar_filter_groups'),
          ])
            _RailItem(
              icon: icon,
              label: text.t(label),
              unread: ref.watch(filterUnreadProvider(filter)),
              selected: filter == current,
              onTap: () {
                ref.read(chatFilterProvider.notifier).state = filter;
                onSelected();
              },
            ),
        ]),
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.icon,
    required this.label,
    required this.unread,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final int unread;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color =
        selected ? TgChatColors.of(context).glassAccent : cs.onSurface;
    // 合成一项，读屏只念一次
    return MergeSemantics(
        child: Semantics(
      button: true,
      selected: selected,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            width: double.infinity,
            height: TgMac.railItem,
            child: Column(children: [
              const SizedBox(height: 5),
              Badge(
                isLabelVisible: unread > 0,
                backgroundColor: cs.primary,
                textColor: Colors.white,
                offset: const Offset(8, -3),
                label: Text(unread > 99 ? '99+' : '$unread',
                    textScaler: TextScaler.noScaling),
                child: Icon(icon, size: TgMac.railIcon, color: color),
              ),
              const SizedBox(height: 5),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textScaler: TextScaler.noScaling,
                  style: TextStyle(
                      fontSize: TgMac.railText,
                      height: 1.2,
                      letterSpacing: 0,
                      fontWeight: FontWeight.w500,
                      color: color),
                ),
              ),
            ]),
          ),
        ),
      ),
    ));
  }
}
