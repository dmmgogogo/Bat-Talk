import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

class SonarNavItem {
  final IconData icon;
  final String label;

  /// 用头像代替图标（参照 Telegram：「设置」页签显示自己的头像）。
  final Widget? avatar;

  /// 角标数字，0 不显示。
  final int badge;
  const SonarNavItem(
      {required this.icon, required this.label, this.avatar, this.badge = 0});
}

/// 悬浮药丸底栏（声呐版式，参照 Telegram）：半透明 surface + 毛玻璃 + 细描边 + 淡阴影，
/// 列表内容可从底栏后透出（首页 Scaffold 为 extendBody）。
/// 底部只留安全区的一半，贴近 Home 指示条；无安全区的机型留 12。
/// 四标签等宽，图标在上、文字在下；选中项整格垫一块浅灰胶囊、图标和文字用主色。
class SonarBottomNav extends StatelessWidget {
  final int currentIndex;
  final ValueChanged<int> onTap;
  final List<SonarNavItem> items;

  const SonarBottomNav({
    super.key,
    required this.currentIndex,
    required this.onTap,
    required this.items,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final safeBottom = MediaQuery.viewPaddingOf(context).bottom;
    final bottomGap = safeBottom > 0 ? safeBottom / 2 : 12.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 8, 16, bottomGap),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(31),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(
                alpha: theme.brightness == Brightness.dark ? 0.45 : 0.10,
              ),
              blurRadius: 24,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(31),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
            child: Container(
              height: 62,
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: cs.surface.withValues(alpha: 0.82),
                borderRadius: BorderRadius.circular(31),
                border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.8)),
              ),
              child: Row(
                children: [
                  for (var i = 0; i < items.length; i++)
                    Expanded(
                      child: _NavCell(
                        item: items[i],
                        selected: i == currentIndex,
                        onTap: () => onTap(i),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavCell extends StatelessWidget {
  final SonarNavItem item;
  final bool selected;
  final VoidCallback onTap;

  const _NavCell({
    required this.item,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = selected ? cs.primary : cs.onSurface;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(27),
      child: Container(
        decoration: selected
            ? BoxDecoration(
                color: cs.onSurface.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(27),
              )
            : null,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Badge(
              isLabelVisible: item.badge > 0,
              label: Text(item.badge > 99 ? '99+' : '${item.badge}'),
              child: item.avatar ?? Icon(item.icon, size: 26, color: color),
            ),
            const SizedBox(height: 2),
            Text(
              item.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
