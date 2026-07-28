import 'package:flutter/material.dart';

class SonarNavItem {
  final IconData icon;
  final String label;
  const SonarNavItem({required this.icon, required this.label});
}

/// 悬浮药丸底栏（声呐皮肤）：不透明 surface + 1px 描边 + 单层阴影，无 BackdropFilter。
/// 四标签等宽，图标在上、文字在下；选中项只在图标底下垫一块药丸背景，不撑开也不挤走别人。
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
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
      child: Container(
        height: 62,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(31),
          border: Border.all(color: theme.dividerColor),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.45),
              blurRadius: 34,
              offset: const Offset(0, 14),
            ),
          ],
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
    final activeColor = selected ? cs.primary : cs.onSurfaceVariant;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 52,
            height: 28,
            alignment: Alignment.center,
            decoration: selected
                ? BoxDecoration(
                    color: cs.primary,
                    borderRadius: BorderRadius.circular(14),
                  )
                : null,
            child: Icon(
              item.icon,
              size: 21,
              color: selected ? cs.onPrimary : cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            item.label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: activeColor,
            ),
          ),
        ],
      ),
    );
  }
}
