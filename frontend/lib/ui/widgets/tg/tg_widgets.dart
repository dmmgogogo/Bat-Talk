// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../desktop/desktop_row.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../sonar/skin_avatar.dart';
import 'tg_line_icon.dart';

/// 照 Telegram iOS 版做的顶栏、筛选条、列表行等，尺寸和颜色都在 tg_metrics.dart。

List<BoxShadow> _shadow(BuildContext context) => [
      BoxShadow(
        color: Colors.black.withValues(
            alpha: Theme.of(context).brightness == Brightness.dark ? 0.3 : 0.05),
        blurRadius: 12,
        offset: const Offset(0, 3),
      ),
    ];

/// 圆形按钮。[filled] 是蓝底白图标；[onPressed] 为空时灰底。[label] 不为空时是文字胶囊。
/// 电脑中栏顶栏里的图标按钮没有底，只有蓝色图标；给了 [size] 的（右栏返回键）和对话框里的
/// 仍是圆形。
class TgButton extends StatelessWidget {
  const TgButton({
    super.key,
    this.icon,
    this.label,
    this.tooltip,
    required this.onPressed,
    this.filled = false,
    this.loading = false,
    this.iconSize = 24,
    this.size,
    this.color,
  }) : assert(icon != null || label != null);

  final IconData? icon;
  final String? label;
  final String? tooltip;
  final VoidCallback? onPressed;
  final bool filled;
  final bool loading;
  final double iconSize;

  /// 直径，默认 [Tg.buttonSize]。
  final double? size;

  /// 能点时文字、图标的颜色，默认跟皮肤。
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final flat = DesktopLayout.enabled &&
        this.size == null &&
        this.label == null &&
        !TgSheetScope.of(context);
    if (flat) return _flat(context);
    final size = this.size ?? Tg.buttonSize;
    final enabled = onPressed != null;
    final label = this.label;
    final foreground = filled
        ? Colors.white
        : enabled
            ? color ?? cs.onSurface
            : colors.placeholder;
    final Widget content = loading
        ? SizedBox.square(
            dimension: size * 0.45,
            child: CircularProgressIndicator(
                strokeWidth: 2, color: foreground))
        : label != null
            ? Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tg.pillPadding),
                child: Text(label,
                    maxLines: 1,
                    style: TextStyle(
                        fontSize: DesktopLayout.enabled ? 14 : Tg.titleSize,
                        height: 1.2, letterSpacing: 0,
                        fontWeight: FontWeight.w500,
                        color: foreground)),
              )
            : DesktopLayout.enabled
                ? Icon(icon,
                    size: iconSize * size / Tg.button, color: foreground)
                : TgLineIcon(icon, size: iconSize, color: foreground);
    final button = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size / 2),
        boxShadow: _shadow(context),
      ),
      child: Material(
        color: !filled
            ? colors.glass
            : enabled || loading
                ? cs.primary
                : colors.disabled,
        shape: StadiumBorder(
            side: BorderSide(color: colors.glassBorder, width: Tg.hairline)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: loading ? null : onPressed,
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: size),
            child: SizedBox(
              height: size,
              child: Center(widthFactor: 1, child: content),
            ),
          ),
        ),
      ),
    );
    final tooltip = this.tooltip;
    return Semantics(
      button: true,
      enabled: enabled,
      child: tooltip == null ? button : Tooltip(message: tooltip, child: button),
    );
  }

  Widget _flat(BuildContext context) => SizedBox.square(
        dimension: TgMac.header,
        child: IconButton(
          tooltip: tooltip,
          onPressed: loading ? null : onPressed,
          padding: EdgeInsets.zero,
          style: IconButton.styleFrom(
            minimumSize: const Size.square(TgMac.header),
            fixedSize: const Size.square(TgMac.header),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: icon == Icons.edit_square
              ? TgLineIcon(icon,
                  size: iconSize * 0.9,
                  color: Theme.of(context).colorScheme.primary)
              : Icon(icon,
                  size: iconSize * 0.9,
                  color: Theme.of(context).colorScheme.primary),
        ),
      );
}

/// 居中标题的顶栏，左右各一个按钮。[inSheet] 是弹出卡片里的，否则让开状态栏。
class TgHeader extends StatelessWidget {
  const TgHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.trailing,
    this.middle,
    this.sheetTop = Tg.sheetHeaderTop,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final Widget? trailing;

  /// 代替标题显示，例如通话页的「全部 / 未接」。
  final Widget? middle;

  /// 在弹出的卡片里时，按钮离卡片顶边的距离。
  final double sheetTop;

  @override
  Widget build(BuildContext context) {
    final desktop = DesktopLayout.enabled;
    final safeTop = MediaQuery.paddingOf(context).top;
    final inSheet = TgSheetScope.of(context);
    // 电脑上中栏的顶栏，对话框里的仍按对话框的尺寸
    final pane = desktop && !inSheet;
    final top = inSheet && !desktop ? sheetTop : safeTop + Tg.headerTop;
    final subtitle = this.subtitle;
    return Padding(
      padding: EdgeInsets.fromLTRB(pane ? TgMac.headerSide : Tg.side, top,
          pane ? TgMac.headerSide : Tg.side, Tg.headerBottom),
      child: SizedBox(
        height: pane ? TgMac.header : Tg.buttonSize,
        child: NavigationToolbar(
          middleSpacing: 8,
          leading: leading == null ? null : Center(widthFactor: 1, child: leading),
          middle: middle ?? Semantics(
            header: true,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: MediaQuery.textScalerOf(context)
                        .clamp(maxScaleFactor: 1.3),
                    style: TextStyle(
                        fontSize: pane
                            ? TgMac.titleSize
                            : desktop
                                ? 15
                                : Tg.titleSize,
                        height: 1.2, letterSpacing: 0,
                        fontWeight: FontWeight.w600,
                        color: Theme.of(context).colorScheme.onSurface)),
                if (subtitle != null)
                  Text(subtitle,
                      maxLines: 1,
                      textScaler: TextScaler.noScaling,
                      style: TextStyle(
                          fontSize: desktop ? 11 : Tg.headerSubtitleSize,
                          height: 1.2, letterSpacing: 0,
                          color: TgColors.of(context).secondary)),
              ],
            ),
          ),
          trailing:
              trailing == null ? null : Center(widthFactor: 1, child: trailing),
        ),
      ),
    );
  }
}

/// 标记里面的页面是在弹出的卡片里，顶栏不用让开状态栏。
class TgSheetScope extends InheritedWidget {
  const TgSheetScope({super.key, required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TgSheetScope>() != null;

  @override
  bool updateShouldNotify(TgSheetScope oldWidget) => false;
}

/// 一整条胶囊，选中块在里面滑动。放不下时可以横向滚动。
class TgSegments extends StatefulWidget {
  const TgSegments({
    super.key,
    required this.labels,
    required this.selected,
    required this.onSelected,
    this.compact = false,
  });

  final List<String> labels;
  final int selected;
  final ValueChanged<int> onSelected;

  /// 宽度只包住内容，和按钮一样高，放在顶栏中间。
  final bool compact;

  @override
  State<TgSegments> createState() => _TgSegmentsState();
}

class _TgSegmentsState extends State<TgSegments> {
  TextStyle get _style => TextStyle(
      fontSize: Tg.segmentText, height: 1.2, letterSpacing: 0, fontWeight: FontWeight.w500);

  double _width(BuildContext context, String label) {
    final painter = TextPainter(
      text: TextSpan(
          text: label, style: DefaultTextStyle.of(context).style.merge(_style)),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.3),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width.ceilToDouble() + Tg.segmentPadding * 2;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final height = !widget.compact
        ? Tg.segmentSize
        : DesktopLayout.enabled
            ? 28.0
            : Tg.buttonSize;
    final widths = [for (final l in widget.labels) _width(context, l)];
    final starts = <double>[];
    var total = 0.0;
    for (final w in widths) {
      starts.add(total);
      total += w;
    }
    return Container(
      height: height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(height / 2),
        boxShadow: _shadow(context),
      ),
      child: Material(
        color: colors.glass,
        shape: StadiumBorder(
            side: BorderSide(color: colors.glassBorder, width: Tg.hairline)),
        clipBehavior: Clip.antiAlias,
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          widthFactor: widget.compact ? 1 : null,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(Tg.segmentInset),
            child: SizedBox(
              width: total,
              child: Stack(children: [
                AnimatedPositionedDirectional(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  start: starts[widget.selected],
                  width: widths[widget.selected],
                  top: 0,
                  bottom: 0,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                        color: colors.selected, shape: const StadiumBorder()),
                  ),
                ),
                Row(children: [
                  for (final (i, label) in widget.labels.indexed)
                    Semantics(
                      button: true,
                      selected: i == widget.selected,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => widget.onSelected(i),
                        child: SizedBox(
                          width: widths[i],
                          child: Center(
                            child: Text(label,
                                maxLines: 1,
                                softWrap: false,
                                textScaler: MediaQuery.textScalerOf(context)
                                    .clamp(maxScaleFactor: 1.3),
                                style: _style.copyWith(color: cs.onSurface)),
                          ),
                        ),
                      ),
                    ),
                ]),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// 列表分隔线，画在行的底边上，不占高度。
class TgDivider extends StatelessWidget {
  const TgDivider({super.key, required this.indent, this.endIndent});

  final double indent;

  /// 默认手机 [Tg.side]，电脑画到卡片边。
  final double? endIndent;

  @override
  Widget build(BuildContext context) => Divider(
        height: Tg.hairline,
        thickness: Tg.hairline,
        indent: indent,
        endIndent: endIndent ?? (DesktopLayout.enabled ? 0 : Tg.side),
        color: TgColors.of(context).separator,
      );
}

/// 把分隔线叠在 [child] 底边上。
class TgDivided extends StatelessWidget {
  const TgDivided(
      {super.key,
      required this.show,
      required this.indent,
      this.endIndent,
      required this.child});

  final bool show;
  final double indent;
  final double? endIndent;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(children: [
        child,
        if (show)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: TgDivider(indent: indent, endIndent: endIndent),
          ),
      ]);
}

/// 选人用的圆圈，勾上是主色。只负责显示，点按由整行处理。
class TgCheck extends StatelessWidget {
  const TgCheck({super.key, required this.value, this.enabled = true});

  final bool value;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = value
        ? (enabled ? cs.primary : TgColors.of(context).disabled)
        : Colors.transparent;
    return Opacity(
      opacity: enabled || value ? 1 : 0.4,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        width: Tg.check,
        height: Tg.check,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: value
              ? null
              : Border.all(color: TgColors.of(context).separator, width: 1.5),
        ),
        child: value
            ? const Icon(Icons.check_rounded, size: 16, color: Colors.white)
            : null,
      ),
    );
  }
}

/// 开关：绿底、胶囊形滑块。点按、左右拨、空格和回车都能切换，[onChanged] 为空时不可用。
class TgSwitch extends StatefulWidget {
  const TgSwitch({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  State<TgSwitch> createState() => _TgSwitchState();
}

class _TgSwitchState extends State<TgSwitch> {
  bool _focused = false;

  /// 这次拨动的距离。
  double _drag = 0;

  void _toggle() => widget.onChanged?.call(!widget.value);

  void _endDrag(DragEndDetails details) {
    final target = _drag > 0;
    if (_drag.abs() >= 8 && target != widget.value) _toggle();
  }

  @override
  Widget build(BuildContext context) {
    final colors = TgColors.of(context);
    final value = widget.value, enabled = widget.onChanged != null;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 200);
    return Semantics(
      toggled: value,
      enabled: enabled,
      onTap: enabled ? _toggle : null,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor:
            enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onShowFocusHighlight: (focused) => setState(() => _focused = focused),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) => _toggle()),
        },
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? _toggle : null,
          onHorizontalDragStart: enabled ? (_) => _drag = 0 : null,
          onHorizontalDragUpdate:
              enabled ? (details) => _drag += details.delta.dx : null,
          onHorizontalDragEnd: enabled ? _endDrag : null,
          child: Opacity(
            opacity: enabled ? 1 : 0.5,
            child: AnimatedContainer(
              duration: duration,
              curve: Curves.easeOut,
              width: Tg.switchSize.width,
              height: Tg.switchSize.height,
              padding: const EdgeInsets.all(Tg.switchInset),
              alignment: value ? Alignment.centerRight : Alignment.centerLeft,
              decoration: BoxDecoration(
                color: value ? colors.switchOn : colors.switchOff,
                borderRadius: BorderRadius.circular(Tg.switchSize.height / 2),
              ),
              foregroundDecoration: _focused
                  ? BoxDecoration(
                      border: Border.all(
                          color: Theme.of(context).colorScheme.primary,
                          width: 2),
                      borderRadius:
                          BorderRadius.circular(Tg.switchSize.height / 2),
                    )
                  : null,
              child: Container(
                width: Tg.switchKnob.width,
                height: Tg.switchKnob.height,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(Tg.switchKnob.height / 2),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一个人：头像、名字、一行说明。[checked] 不为空时行首有勾选圆圈。
class TgPersonRow extends StatelessWidget {
  const TgPersonRow({
    super.key,
    required this.name,
    required this.seed,
    this.avatarUrl,
    required this.subtitle,
    this.subtitleColor,
    this.nameColor,
    this.checked,
    this.enabled = true,
    this.divider = true,
    this.trailing,
    this.onTap,
    this.onLongPress,
  });

  final String name;
  final String seed;
  final String? avatarUrl;
  final String subtitle;
  final Color? subtitleColor;
  final Color? nameColor;
  final bool? checked;
  final bool enabled;
  final bool divider;
  final Widget? trailing;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  static double height(BuildContext context) =>
      Tg.scaled(context, Tg.personRowHeight);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final checked = this.checked;
    final onSelected = desktopRowForeground(context);
    return Semantics(
      checked: checked,
      enabled: enabled,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: TgDivided(
          show: divider,
          indent: checked == null ? Tg.personTextStart : Tg.checkedTextStart,
          child: SizedBox(
            height: height(context),
            child: Row(children: [
              if (checked == null)
                SizedBox(width: Tg.personLeft)
              else ...[
                const SizedBox(width: Tg.checkSide),
                TgCheck(value: checked, enabled: enabled),
                const SizedBox(
                    width: Tg.checkedAvatar - Tg.checkSide - Tg.check),
              ],
              Opacity(
                opacity: enabled ? 1 : 0.5,
                child: SkinAvatar(
                  seed: seed,
                  label: name.isEmpty
                      ? '?'
                      : name.characters.first.toUpperCase(),
                  size: Tg.personAvatarSize,
                  avatarUrl: avatarUrl,
                ),
              ),
              const SizedBox(width: Tg.avatarGap),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: Tg.personName,
                            height: 1.2, letterSpacing: 0,
                            fontWeight: FontWeight.w500,
                            color: onSelected ??
                                (enabled
                                    ? nameColor ?? cs.onSurface
                                    : TgColors.of(context).secondary))),
                    const SizedBox(height: 1),
                    Text(subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: Tg.personSubtitle,
                            height: 1.2, letterSpacing: 0,
                            color: onSelected ??
                                subtitleColor ??
                                TgColors.of(context).secondary)),
                  ],
                ),
              ),
              if (trailing case final trailing?) trailing,
              SizedBox(width: Tg.listSide),
            ]),
          ),
        ),
      ),
    );
  }
}

/// 「新建群组」这类蓝色操作行。
class TgActionRow extends StatelessWidget {
  const TgActionRow(
      {super.key,
      required this.icon,
      required this.label,
      required this.onTap,
      this.trailing});

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    final desktop = DesktopLayout.enabled;
    final iconSize = desktop ? 22.0 : 28.0;
    final iconCenter = desktop
        ? Tg.personLeft + Tg.personAvatarSize / 2
        : Tg.actionIconCenter;
    return InkWell(
      onTap: onTap,
      child: TgDivided(
        show: true,
        indent: Tg.personTextStart,
        child: SizedBox(
          height: Tg.scaled(
              context, DesktopLayout.enabled ? TgMac.row : Tg.actionRow),
          child: Row(children: [
            SizedBox(width: iconCenter - iconSize / 2),
            Icon(icon, size: iconSize, color: color),
            SizedBox(width: Tg.personTextStart - iconCenter - iconSize / 2),
            Expanded(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: Tg.personName, height: 1.2, letterSpacing: 0, color: color)),
            ),
            if (trailing case final trailing?) trailing,
            const SizedBox(width: Tg.side),
          ]),
        ),
      ),
    );
  }
}

/// 灰底页面上的白色分组卡片，行之间有分隔线。
class TgCard extends StatelessWidget {
  const TgCard({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Material(
        color: TgColors.of(context).card,
        borderRadius: BorderRadius.circular(Tg.cardRadius),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (i, child) in children.indexed) ...[
              if (i > 0)
                TgDivider(
                    indent: Tg.cardPadding, endIndent: Tg.cardPadding),
              child,
            ],
          ],
        ),
      );
}

/// 卡片里的一行输入框，只有占位文字。[error] 显示在这一行下面。
class TgFieldRow extends StatelessWidget {
  const TgFieldRow({
    super.key,
    required this.controller,
    required this.hint,
    this.focusNode,
    this.nextFocus,
    this.onSubmitted,
    this.onChanged,
    this.error,
    this.enabled = true,
    this.autofocus = false,
    this.maxLines = 1,
    this.maxLength,
  });

  final TextEditingController controller;
  final String hint;
  final FocusNode? focusNode;

  /// 回车后去哪一行；为空时回车触发 [onSubmitted]。
  final FocusNode? nextFocus;
  final VoidCallback? onSubmitted;
  final ValueChanged<String>? onChanged;
  final String? error;
  final bool enabled;
  final bool autofocus;
  final int maxLines;
  final int? maxLength;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final next = nextFocus;
    final style =
        TextStyle(fontSize: Tg.personName, height: 1.25, letterSpacing: 0, color: cs.onSurface);
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: Tg.cardRow),
      // 出错的文字在输入框的内边距外面，下面要另外留空
      child: Center(
        heightFactor: 1,
        child: Padding(
          padding: EdgeInsets.only(bottom: error == null ? 0 : 12),
          child: TextField(
            controller: controller,
            focusNode: focusNode,
            enabled: enabled,
            autofocus: autofocus,
            autocorrect: false,
            minLines: 1,
            maxLines: maxLines,
            maxLength: maxLength,
            keyboardType: TextInputType.text,
            textInputAction:
                next == null ? TextInputAction.done : TextInputAction.next,
            onEditingComplete: next?.requestFocus,
            onSubmitted: next == null ? (_) => onSubmitted?.call() : null,
            onChanged: onChanged,
            style: style,
            decoration: InputDecoration(
              hintText: hint,
              hintStyle: style.copyWith(color: TgColors.of(context).placeholder),
              errorText: error,
              errorStyle: TextStyle(fontSize: 13, color: cs.error),
              errorMaxLines: 4,
              counterText: '',
              filled: false,
              isDense: true,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              disabledBorder: InputBorder.none,
              errorBorder: InputBorder.none,
              focusedErrorBorder: InputBorder.none,
              contentPadding: EdgeInsets.symmetric(
                  horizontal: Tg.cardPadding, vertical: 13),
            ),
          ),
        ),
      ),
    );
  }
}
