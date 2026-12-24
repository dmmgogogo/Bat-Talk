// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../platform/desktop_caps.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import 'settings_list.dart';

/// 表单、说明页用的组件，和 settings_list.dart 的卡片、行配套：
/// 输入行、主次按钮、错误提示、页首图标加标题、限宽居中的面板。

/// 说明类页面内容的最大宽度，按钮和二维码太宽不好看。
const double kSettingsPanelWidth = 460;

/// 卡片里的一行输入框，放在 [SettingsGroup] 里。[error] 显示在这一行下面。
class SettingsFieldRow extends StatelessWidget {
  const SettingsFieldRow({
    super.key,
    required this.controller,
    required this.label,
    this.focusNode,
    this.nextFocus,
    this.onSubmitted,
    this.onChanged,
    this.error,
    this.obscure = false,
    this.onToggleObscure,
    this.toggleTooltip,
    this.enabled = true,
    this.autofocus = false,
    this.prefixIcon,
    this.maxLines = 1,
    this.maxLength,
    this.autofillHints,
  });

  final TextEditingController controller;
  final String label;
  final FocusNode? focusNode;

  /// 回车后去哪一行；为空时回车触发 [onSubmitted]。
  final FocusNode? nextFocus;
  final VoidCallback? onSubmitted;
  final ValueChanged<String>? onChanged;
  final String? error;
  final bool obscure;

  /// 不为空时行尾显示「显示 / 隐藏」按钮。
  final VoidCallback? onToggleObscure;
  final String? toggleTooltip;
  final bool enabled;
  final bool autofocus;
  final IconData? prefixIcon;
  final int maxLines;
  final int? maxLength;
  final Iterable<String>? autofillHints;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final next = nextFocus;
    final size = TgChat.settingsTitle;
    final mac = DesktopLayout.enabled;
    final field = TextField(
      controller: controller,
      focusNode: focusNode,
      enabled: enabled,
      autofocus: autofocus,
      obscureText: obscure,
      enableSuggestions: onToggleObscure == null && !obscure,
      autocorrect: false,
      autofillHints: autofillHints,
      minLines: 1,
      maxLines: maxLines,
      maxLength: maxLength,
      keyboardType: TextInputType.text,
      textInputAction: next == null ? TextInputAction.done : TextInputAction.next,
      onEditingComplete: next?.requestFocus,
      onSubmitted: next == null ? (_) => onSubmitted?.call() : null,
      onChanged: onChanged,
      style: TextStyle(fontSize: size, color: cs.onSurface),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: TextStyle(fontSize: size, color: cs.onSurfaceVariant),
        errorText: error,
        errorStyle: TextStyle(fontSize: mac ? 12 : 13, color: cs.error),
        errorMaxLines: 4,
        counterText: '',
        filled: false,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        disabledBorder: InputBorder.none,
        errorBorder: InputBorder.none,
        focusedErrorBorder: InputBorder.none,
        contentPadding: const EdgeInsets.fromLTRB(16, 9, 16, 9),
        prefixIcon: prefixIcon == null
            ? null
            : Icon(prefixIcon, size: mac ? 17 : 20, color: cs.onSurfaceVariant),
        suffixIcon: onToggleObscure == null
            ? null
            : IconButton(
                onPressed: onToggleObscure,
                tooltip: toggleTooltip,
                icon: Icon(
                  obscure
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: mac ? 17 : 22,
                  color: cs.onSurfaceVariant,
                ),
              ),
      ),
    );
    // 错误文字下面留白，不贴着卡片边
    return Padding(
      padding: EdgeInsets.only(bottom: error == null ? 0 : 12),
      child: field,
    );
  }
}

/// 居中的 6 位数字输入框，单独占一张卡片。
class SettingsCodeField extends StatelessWidget {
  const SettingsCodeField({
    super.key,
    required this.controller,
    required this.length,
    required this.onSubmitted,
    this.enabled = true,
    this.error,
    this.label,
  });

  final TextEditingController controller;
  final int length;
  final VoidCallback onSubmitted;
  final bool enabled;
  final String? error;

  /// 给读屏用，画面上由标题说明。
  final String? label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsCard(
          padding:
              EdgeInsets.symmetric(horizontal: 16, vertical: mac ? 4 : 14),
          child: Semantics(
            label: label,
            child: TextField(
              controller: controller,
              enabled: enabled,
              autofocus: true,
              keyboardType: TextInputType.number,
              textAlign: TextAlign.center,
              maxLength: length,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              style: TextStyle(
                fontSize: mac ? 22 : 30,
                fontWeight: FontWeight.w600,
                letterSpacing: mac ? 8 : 10,
                color: cs.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              decoration: InputDecoration(
                counterText: '',
                hintText: '0' * length,
                hintStyle: TextStyle(
                    color: cs.onSurfaceVariant.withValues(alpha: 0.25)),
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
              ),
              onSubmitted: (_) => onSubmitted(),
            ),
          ),
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(error!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: mac ? 12 : 13, color: cs.error)),
          ),
      ],
    );
  }
}

/// 整宽主按钮。[loading] 时转圈且不能点；[destructive] 用红色。
class SettingsPrimaryButton extends StatelessWidget {
  const SettingsPrimaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.loading = false,
    this.destructive = false,
    this.pill = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool loading;
  final bool destructive;

  /// 两头全圆，弹出的卡片里用。
  final bool pill;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final background = destructive ? cs.error : cs.primary;
    final foreground = destructive ? cs.onError : cs.onPrimary;
    final mac = DesktopLayout.enabled;
    return ElevatedButton(
      onPressed: loading ? null : onPressed,
      style: ElevatedButton.styleFrom(
        elevation: 0,
        // 电脑上默认会把按钮再压矮 8
        visualDensity: mac ? VisualDensity.standard : null,
        minimumSize: Size.fromHeight(mac ? TgMac.formRow : 50),
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: mac ? 7 : 12),
        backgroundColor: background,
        foregroundColor: foreground,
        // 转圈时保持原来的颜色，只是不能点
        disabledBackgroundColor:
            loading ? background : cs.onSurface.withValues(alpha: 0.12),
        disabledForegroundColor:
            loading ? foreground : cs.onSurface.withValues(alpha: 0.4),
        shape: pill
            ? const StadiumBorder()
            : RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(mac ? 10 : 14)),
      ),
      child: loading
          ? SizedBox.square(
              dimension: mac ? 16 : 20,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: foreground),
            )
          // 样式写在 Text 上：放进 ButtonStyle 会整个换掉主题的字体
          : Text(label,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: mac ? TgMac.text : 16,
                  fontWeight: FontWeight.w600)),
    );
  }
}

/// 整宽次要按钮：卡片底色、主色文字。
class SettingsSecondaryButton extends StatelessWidget {
  const SettingsSecondaryButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        // 电脑上默认会把按钮再压矮 8
        visualDensity: mac ? VisualDensity.standard : null,
        minimumSize: Size.fromHeight(mac ? TgMac.formRow : 50),
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: mac ? 7 : 12),
        backgroundColor: SettingsColors.card(context),
        foregroundColor: cs.primary,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(mac ? 10 : 14)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icon != null) ...[
            Icon(icon, size: mac ? 16 : 20),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Text(label,
                textAlign: TextAlign.center,
                style: TextStyle(
                    fontSize: mac ? TgMac.text : 16, fontWeight: FontWeight.w500)),
          ),
        ],
      ),
    );
  }
}

/// 出错提示：红底、图标加文字。
class SettingsErrorNotice extends StatelessWidget {
  const SettingsErrorNotice(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: mac
            ? const EdgeInsets.fromLTRB(12, 9, 12, 9)
            : const EdgeInsets.fromLTRB(12, 12, 14, 12),
        decoration: BoxDecoration(
          color: cs.errorContainer,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_rounded, size: mac ? 17 : 20, color: cs.error),
            const SizedBox(width: 10),
            Expanded(
              child: Text(message,
                  style: TextStyle(
                      fontSize: mac ? TgMac.text : 14,
                      height: 1.4,
                      color: cs.onErrorContainer)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 圆角卡片，内容不是行的时候用。
class SettingsCard extends StatelessWidget {
  const SettingsCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
  });

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Material(
        color: SettingsColors.card(context),
        borderRadius: BorderRadius.circular(Tg.cardRadius),
        clipBehavior: Clip.antiAlias,
        child: Padding(padding: padding, child: child),
      );
}

/// 卡片里的一段正文，长说明用它，左对齐。
class SettingsTextCard extends StatelessWidget {
  const SettingsTextCard(this.text, {super.key, this.warning});

  final String text;

  /// 正文后面标红的一段。
  final String? warning;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final style = TextStyle(
        fontSize: DesktopLayout.enabled ? TgMac.text : 15,
        height: 1.5,
        color: cs.onSurface);
    return SettingsCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(text, style: style),
          if (warning != null) ...[
            const SizedBox(height: 12),
            Text(warning!, style: style.copyWith(color: cs.error)),
          ],
        ],
      ),
    );
  }
}

/// 页首：圆形大图标，下面标题和说明，都居中。
class SettingsHero extends StatelessWidget {
  const SettingsHero({
    super.key,
    required this.icon,
    required this.color,
    this.title,
    this.subtitle,
    this.subtitleColor,
  });

  final IconData icon;
  final Color color;
  final String? title;
  final String? subtitle;
  final Color? subtitleColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    return Padding(
      padding: EdgeInsets.fromLTRB(8, 4, 8, mac ? 16 : 20),
      child: Column(children: [
        Container(
          width: mac ? 56 : 76,
          height: mac ? 56 : 76,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          child: Icon(icon, size: mac ? 30 : 40, color: Colors.white),
        ),
        if (title != null) ...[
          SizedBox(height: mac ? 12 : 16),
          Text(title!,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: mac ? TgMac.dialogTitle : 20,
                  height: 1.3,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface)),
        ],
        if (subtitle != null) ...[
          SizedBox(height: title == null ? (mac ? 12 : 16) : (mac ? 5 : 8)),
          Text(subtitle!,
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: mac ? TgMac.text : 15,
                  height: 1.45,
                  color: subtitleColor ?? cs.onSurfaceVariant)),
        ],
      ]),
    );
  }
}

/// 带小图标的说明，放在按钮下面，每条一行。
class SettingsNotes extends StatelessWidget {
  const SettingsNotes(this.notes, {super.key});

  final List<(IconData, String)> notes;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    final mac = DesktopLayout.enabled;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 0),
      child: Column(children: [
        for (final (i, (icon, text)) in notes.indexed)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: mac ? 15 : 17, color: color),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(text,
                      style:
                          TextStyle(
                              fontSize: mac ? 12 : 13,
                              height: 1.35,
                              color: color)),
                ),
              ],
            ),
          ),
      ]),
    );
  }
}

/// 限宽、水平居中的面板，从顶部排起，太高时可以滚动。
/// 内容一次全部建出来，不像列表那样滚到才建。
class SettingsPanel extends StatelessWidget {
  const SettingsPanel({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Center(
            child: Container(
              constraints: const BoxConstraints(maxWidth: kSettingsPanelWidth),
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ),
        ),
      );
}

/// 登录闸门这类页面的顶栏：返回键由 [onBack] 决定，不看路由能不能返回。
/// [showBack] 为 false 就没有返回键（不允许离开的页面）。
class SettingsGateAppBar extends StatelessWidget
    implements PreferredSizeWidget {
  const SettingsGateAppBar({
    super.key,
    required this.title,
    this.showBack = false,
    this.onBack,
    this.actionLabel,
    this.onAction,
  });

  final String title;
  final bool showBack;
  final VoidCallback? onBack;

  /// 右侧的文字按钮（退出登录）。
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Size get preferredSize => const Size.fromHeight(56);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mac = DesktopLayout.enabled;
    return AppBar(
      toolbarHeight: 56,
      centerTitle: true,
      automaticallyImplyLeading: false,
      backgroundColor: SettingsColors.background(context),
      surfaceTintColor: Colors.transparent,
      leadingWidth: 60,
      leading: showBack
          ? Center(
              child: IconButton(
                onPressed: onBack,
                tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                style: IconButton.styleFrom(
                  backgroundColor: SettingsColors.card(context),
                  foregroundColor: cs.onSurface,
                  fixedSize: Size.square(mac ? TgMac.control : 40),
                ),
                icon: Icon(Icons.chevron_left_rounded, size: mac ? 22 : 28),
              ),
            )
          : null,
      title: Text(title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontSize: mac ? TgMac.titleSize : 17,
              fontWeight: FontWeight.w600,
              color: cs.onSurface)),
      actions: [
        if (actionLabel != null)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: TextButton(
              onPressed: onAction,
              child: Text(actionLabel!, 
                  style: TextStyle(fontSize: mac ? TgMac.text : 15)),
            ),
          ),
      ],
    );
  }
}
