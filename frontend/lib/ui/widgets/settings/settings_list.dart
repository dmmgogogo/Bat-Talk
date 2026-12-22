import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';

/// 设置类页面的共用组件（参照 Telegram）：灰底上的圆角白卡片、彩色小图标的行。
///
/// ```dart
/// SettingsPage(title: '外观', children: [
///   SettingsGroup(header: '主题', footer: '说明', children: [
///     SettingsRow(icon: Icons.brush, iconColor: SettingsIconColors.cyan,
///         title: '外观', value: '经典蓝', onTap: ...),
///     SettingsSwitchRow(title: '声音', value: on, onChanged: ...),
///     SettingsChoiceRow(title: 'English', selected: true, onTap: ...),
///     SettingsInfoRow(label: '用户名', value: '@alice'),
///     SettingsDangerRow(title: '下线其他设备', onTap: ...),
///   ]),
/// ])
/// ```
/// 弹窗在 settings_dialogs.dart。

/// 右栏或整页里内容的最大宽度。
const double kSettingsContentWidth = 620;

/// 行首图标的底色，两套皮肤共用。
abstract final class SettingsIconColors {
  static const red = Color(0xFFFF2D55);
  static const orange = Color(0xFFFF9500);
  static const green = Color(0xFF34C759);
  static const cyan = Color(0xFF32ADE6);
  static const blue = Color(0xFF1E88F0);
  static const purple = Color(0xFFAF52DE);
  static const grey = Color(0xFF8E8E93);
  static const danger = Color(0xFFFF3B30);
}

/// 页面底色和卡片颜色。
abstract final class SettingsColors {
  /// 经典蓝的页面和卡片都是白色，要另外垫一层浅灰；其他皮肤本来就分得开。
  static Color background(BuildContext context) {
    final theme = Theme.of(context);
    return theme.scaffoldBackgroundColor == theme.colorScheme.surface
        ? const Color(0xFFF0F0F5)
        : theme.scaffoldBackgroundColor;
  }

  static Color card(BuildContext context) =>
      Theme.of(context).colorScheme.surface;

  static Color separator(BuildContext context) =>
      Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.10);
}

/// 电脑双栏的左栏用平铺样式：没有卡片和分隔线，选中行是整条主色。
/// 不套它就是卡片样式。
class SettingsSidebar extends InheritedWidget {
  const SettingsSidebar({super.key, required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SettingsSidebar>() != null;

  @override
  bool updateShouldNotify(SettingsSidebar oldWidget) => false;
}

/// 设置子页面的骨架：居中标题、返回键、限宽居中的滚动列表。
/// [onRefresh] 不为空时支持下拉刷新。
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.title,
    required this.children,
    this.actions,
    this.onRefresh,
  });

  final String title;
  final List<Widget> children;
  final List<Widget>? actions;
  final RefreshCallback? onRefresh;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: SettingsColors.background(context),
        appBar: SettingsAppBar(title: title, actions: actions),
        body: SettingsListView(onRefresh: onRefresh, children: children),
      );
}

/// 居中标题加圆形返回键。内容不是列表的页面可以单独用它。
class SettingsAppBar extends StatelessWidget implements PreferredSizeWidget {
  const SettingsAppBar(
      {super.key, required this.title, this.actions, this.background});

  final String title;

  /// 不给就用设置页的灰底。
  final Color? background;
  final List<Widget>? actions;

  @override
  Size get preferredSize => const Size.fromHeight(56);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final background = this.background ?? SettingsColors.background(context);
    return AppBar(
      toolbarHeight: 56,
      centerTitle: true,
      automaticallyImplyLeading: false,
      backgroundColor: background,
      surfaceTintColor: Colors.transparent,
      leadingWidth: 60,
      leading: (ModalRoute.of(context)?.impliesAppBarDismissal ?? false)
          ? Center(
              child: IconButton(
                onPressed: () => Navigator.maybePop(context),
                tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                style: IconButton.styleFrom(
                  backgroundColor: SettingsColors.card(context),
                  foregroundColor: cs.onSurface,
                  fixedSize: const Size.square(40),
                ),
                icon: const Icon(Icons.chevron_left_rounded, size: 28),
              ),
            )
          : null,
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
            fontSize: 17, fontWeight: FontWeight.w600, color: cs.onSurface),
      ),
      actions: actions,
    );
  }
}

/// 分组列表。两侧留白加在 padding 上，滚动条在栏边，鼠标在留白处也能滚动。
class SettingsListView extends StatelessWidget {
  const SettingsListView({
    super.key,
    required this.children,
    this.onRefresh,
    this.top = 8,
  });

  final List<Widget> children;
  final RefreshCallback? onRefresh;
  final double top;

  @override
  Widget build(BuildContext context) {
    final safe = MediaQuery.paddingOf(context);
    final gutter = SettingsSidebar.of(context) ? 8.0 : 16.0;
    return LayoutBuilder(builder: (context, constraints) {
      final side = math.max(
          gutter, (constraints.maxWidth - kSettingsContentWidth) / 2);
      final list = ListView(
        physics: onRefresh == null
            ? null
            : const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(side, top, side, safe.bottom + 28),
        children: children,
      );
      final refresh = onRefresh;
      return refresh == null
          ? list
          : RefreshIndicator(onRefresh: refresh, child: list);
    });
  }
}

/// 行实现它来告诉分组：分隔线从哪里开始（对齐文字）。没实现的按没有图标算。
abstract interface class SettingsSeparated {
  double get separatorIndent;
}

/// 一组行。[header] 是上方小标题，[footer] 是下方说明，都可以不给。
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({
    super.key,
    this.header,
    this.headerTrailing,
    this.footer,
    required this.children,
  });

  final String? header;

  /// 小标题右侧的操作，例如「重命名」。
  final Widget? headerTrailing;
  final String? footer;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final flat = SettingsSidebar.of(context);
    final note = TextStyle(
      fontSize: 13,
      height: 1.35,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    final header = this.header, footer = this.footer;
    return Padding(
      padding: EdgeInsets.only(bottom: flat ? 18 : 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (header != null || headerTrailing != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 7),
              child: Row(children: [
                Expanded(child: Text(header ?? '', style: note)),
                if (headerTrailing != null) headerTrailing!,
              ]),
            ),
          if (flat)
            ...children
          else
            Material(
              color: SettingsColors.card(context),
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, child) in children.indexed) ...[
                    if (i > 0)
                      Divider(
                        height: 0.5,
                        thickness: 0.5,
                        indent: child is SettingsSeparated
                            ? (child as SettingsSeparated).separatorIndent
                            : 16,
                        color: SettingsColors.separator(context),
                      ),
                    child,
                  ],
                ],
              ),
            ),
          if (footer != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 7, 16, 0),
              child: Text(footer, style: note),
            ),
        ],
      ),
    );
  }
}

/// 行的共用外壳：高度、内边距、点击和选中底色。
class _RowShell extends StatelessWidget {
  const _RowShell({
    required this.child,
    this.onTap,
    this.selected = false,
  });

  final Widget child;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final flat = SettingsSidebar.of(context);
    final radius = BorderRadius.circular(flat ? 12 : 0);
    return Material(
      color: selected
          ? Theme.of(context).colorScheme.primary
          : Colors.transparent,
      borderRadius: radius,
      child: InkWell(
        onTap: onTap,
        borderRadius: radius,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: flat ? 44 : 52),
          child: Padding(
            padding:
                EdgeInsets.symmetric(horizontal: flat ? 12 : 16, vertical: 8),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// 行首的圆角彩色小图标。[inverted] 用在选中行：白底、图标用主色。
class SettingsIcon extends StatelessWidget {
  const SettingsIcon(this.icon,
      {super.key, required this.color, this.inverted = false});

  static const double size = 30;

  final IconData icon;
  final Color color;
  final bool inverted;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: inverted ? Colors.white : color,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(icon,
            size: 19,
            color: inverted
                ? Theme.of(context).colorScheme.primary
                : Colors.white),
      );
}

/// 图标 + 标题 + 右侧当前值 + 箭头。[onTap] 为空时没有箭头，只是展示。
/// [trailing] 放在值和箭头之间（红点、徽章）；[selected] 只在电脑左栏用。
class SettingsRow extends StatelessWidget implements SettingsSeparated {
  const SettingsRow({
    super.key,
    this.icon,
    this.iconColor = SettingsIconColors.grey,
    required this.title,
    this.subtitle,
    this.value,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.titleColor,
  });

  final IconData? icon;
  final Color iconColor;
  final String title;
  final String? subtitle;
  final String? value;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;
  final Color? titleColor;

  @override
  double get separatorIndent => icon == null ? 16 : 16 + SettingsIcon.size + 14;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final muted = selected
        ? cs.onPrimary.withValues(alpha: 0.85)
        : cs.onSurfaceVariant;
    final titleSize = DesktopLayout.enabled ? 15.0 : 16.0;
    final value = this.value, subtitle = this.subtitle;
    return Semantics(
      selected: selected ? true : null,
      child: _RowShell(
        onTap: onTap,
        selected: selected,
        child: LayoutBuilder(
          builder: (context, constraints) => Row(children: [
            if (icon != null) ...[
              SettingsIcon(icon!, color: iconColor, inverted: selected),
              const SizedBox(width: 14),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: titleSize,
                      height: 1.25,
                      color: selected
                          ? cs.onPrimary
                          : titleColor ?? cs.onSurface,
                    ),
                  ),
                  if (subtitle != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(subtitle,
                          style: TextStyle(fontSize: 13, color: muted)),
                    ),
                ],
              ),
            ),
            if (value != null && value.isNotEmpty) ...[
              const SizedBox(width: 10),
              // 值最多占半行，其余留给标题
              ConstrainedBox(
                constraints:
                    BoxConstraints(maxWidth: constraints.maxWidth * 0.5),
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: titleSize - 1, color: muted),
                ),
              ),
            ],
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
            if (onTap != null) ...[
              const SizedBox(width: 4),
              // 选中行不画箭头，位置留着，右侧的值不会左右跳
              selected
                  ? const SizedBox(width: 20)
                  : Icon(Icons.chevron_right_rounded,
                      size: 20, color: muted.withValues(alpha: 0.6)),
            ],
          ]),
        ),
      ),
    );
  }
}

/// 开关行，点整行都能切换。[onChanged] 为空时不可用。
class SettingsSwitchRow extends StatelessWidget implements SettingsSeparated {
  const SettingsSwitchRow({
    super.key,
    this.icon,
    this.iconColor = SettingsIconColors.grey,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final IconData? icon;
  final Color iconColor;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  double get separatorIndent => icon == null ? 16 : 16 + SettingsIcon.size + 14;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final onChanged = this.onChanged, subtitle = this.subtitle;
    return MergeSemantics(
      child: _RowShell(
        onTap: onChanged == null ? null : () => onChanged(!value),
        child: Row(children: [
          if (icon != null) ...[
            SettingsIcon(icon!, color: iconColor),
            const SizedBox(width: 14),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        fontSize: DesktopLayout.enabled ? 15 : 16,
                        color: cs.onSurface)),
                if (subtitle != null)
                  Text(subtitle,
                      style:
                          TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          // 键盘焦点停在整行上，开关自己不再占一站
          ExcludeFocus(
              child: Switch.adaptive(value: value, onChanged: onChanged)),
        ]),
      ),
    );
  }
}

/// 单选行：选中的右侧打勾。
class SettingsChoiceRow extends StatelessWidget {
  const SettingsChoiceRow({
    super.key,
    required this.title,
    this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final subtitle = this.subtitle;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
      child: _RowShell(
        onTap: onTap,
        child: Row(children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        fontSize: DesktopLayout.enabled ? 15 : 16,
                        color: cs.onSurface)),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(subtitle,
                        style: TextStyle(
                            fontSize: 13, color: cs.onSurfaceVariant)),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Opacity(
            opacity: selected ? 1 : 0,
            child: Icon(Icons.check_rounded, size: 24, color: cs.primary),
          ),
        ]),
      ),
    );
  }
}

/// 上面小字名称、下面完整内容，用在内容较长、不能截断的资料上。
class SettingsInfoRow extends StatelessWidget {
  const SettingsInfoRow({
    super.key,
    required this.label,
    required this.value,
    this.onTap,
  });

  final String label;
  final String value;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _RowShell(
      onTap: onTap,
      child: Row(children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label,
                  style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
              const SizedBox(height: 2),
              Text(value,
                  style: TextStyle(
                      fontSize: DesktopLayout.enabled ? 15 : 16,
                      color: cs.onSurface)),
            ],
          ),
        ),
        if (onTap != null)
          Icon(Icons.chevron_right_rounded,
              size: 20, color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
      ]),
    );
  }
}

/// 危险操作：红色文字，没有箭头。
class SettingsDangerRow extends StatelessWidget implements SettingsSeparated {
  const SettingsDangerRow({
    super.key,
    this.icon,
    required this.title,
    required this.onTap,
  });

  final IconData? icon;
  final String title;

  /// 为空时置灰，不能点。
  final VoidCallback? onTap;

  @override
  double get separatorIndent => icon == null ? 16 : 16 + SettingsIcon.size + 14;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _RowShell(
      onTap: onTap,
      child: Row(children: [
        if (icon != null) ...[
          SettingsIcon(icon!, color: SettingsIconColors.danger),
          const SizedBox(width: 14),
        ],
        Expanded(
          child: Text(title,
              style: TextStyle(
                  fontSize: DesktopLayout.enabled ? 15 : 16,
                  color: onTap == null ? cs.onSurfaceVariant : cs.error)),
        ),
      ]),
    );
  }
}
