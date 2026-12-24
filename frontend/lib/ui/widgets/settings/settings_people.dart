// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../platform/desktop_caps.dart';
import '../../theme/tg_chat_metrics.dart';
import '../../theme/tg_mac_metrics.dart';
import '../../theme/tg_metrics.dart';
import '../sonar/skin_avatar.dart';
import 'settings_form.dart';
import 'settings_list.dart';

/// 成员、选人页面用的组件，和 settings_list.dart 的卡片样式一致。

/// 人多时按需构建的一组行：第一行和最后一行带圆角，拼起来是一张卡片。
/// 放在 ListView.builder 里，两侧留白用 [settingsSide]。
class SettingsListItem extends StatelessWidget {
  SettingsListItem({
    super.key,
    required this.index,
    required this.count,
    required this.child,
    this.separatorIndent = Tg.personText,
  });

  final int index;
  final int count;
  final Widget child;
  final double separatorIndent;

  @override
  Widget build(BuildContext context) {
    final radius = Radius.circular(Tg.cardRadius);
    return Material(
      color: SettingsColors.card(context),
      borderRadius: BorderRadius.vertical(
        top: index == 0 ? radius : Radius.zero,
        bottom: index == count - 1 ? radius : Radius.zero,
      ),
      // 点按的底色也要裁成圆角
      clipBehavior: Clip.antiAlias,
      child: Stack(children: [
        child,
        if (index > 0)
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: Divider(
              height: Tg.hairline,
              thickness: Tg.hairline,
              indent: separatorIndent,
              color: SettingsColors.separator(context),
            ),
          ),
      ]),
    );
  }
}

/// [width] 宽的栏里，卡片两侧的留白。和 [SettingsListView] 一致。
double settingsSide(double width) =>
    math.max(16, (width - kSettingsContentWidth) / 2);

/// 一个人：头像、名字、一行说明。[check] 是行首的勾选圆圈。
class SettingsPersonRow extends StatelessWidget {
  const SettingsPersonRow({
    super.key,
    this.check,
    required this.seed,
    required this.name,
    this.avatarUrl,
    required this.subtitle,
    this.warning = false,
    this.trailing,
    this.onTap,
    this.enabled = true,
  });

  static double get avatarSize => Tg.personAvatarSize;

  /// 有勾选圆圈时分隔线的起点，对齐名字。
  static double get checkedIndent => 8 + 40 + 4 + avatarSize + Tg.avatarGap;

  final Widget? check;
  final String seed;
  final String name;
  final String? avatarUrl;
  final String subtitle;

  /// 说明用红色。
  final bool warning;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final avatar = SkinAvatar(
      seed: seed,
      label: name.isEmpty ? '?' : name.characters.first.toUpperCase(),
      size: avatarSize,
      avatarUrl: avatarUrl,
    );
    final check = this.check;
    return ListTile(
      contentPadding: EdgeInsets.fromLTRB(
          check == null ? Tg.personSide : 8, 0, trailing == null ? 16 : 6, 0),
      horizontalTitleGap: Tg.avatarGap,
      // 名字 21.25 加说明 16.25，凑成一行的高度
      minVerticalPadding: (Tg.personRowHeight - 37.5) / 2,
      minTileHeight: Tg.personRowHeight,
      onTap: onTap,
      leading: Opacity(
        opacity: enabled ? 1 : 0.5,
        child: check == null
            ? avatar
            : Row(mainAxisSize: MainAxisSize.min, children: [
                // 圆圈 24，可点范围 40
                SizedBox.square(dimension: 40, child: check),
                const SizedBox(width: 4),
                avatar,
              ]),
      ),
      title: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: TgChat.settingsTitle,
          height: 1.25,
          fontWeight: FontWeight.w500,
          color: enabled ? cs.onSurface : cs.onSurfaceVariant,
        ),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(
            fontSize: Tg.personSubtitle,
            height: 1.25,
            color: warning ? cs.error : TgColors.of(context).secondary),
      ),
      trailing: trailing,
    );
  }
}

/// 选人用的勾选圆圈。
class SettingsCheckCircle extends StatelessWidget {
  const SettingsCheckCircle(
      {super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool?>? onChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Transform.scale(
      scale: 1.2,
      child: Checkbox(
        value: value,
        onChanged: onChanged,
        shape: const CircleBorder(),
        side: BorderSide(
            color: cs.onSurfaceVariant
                .withValues(alpha: onChanged == null ? 0.25 : 0.5),
            width: 1.3),
        activeColor: cs.primary,
        checkColor: cs.onPrimary,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }
}

/// 选人页顶部：已选的人（点一下取消）加搜索框，合在一张卡片里。
class SettingsPeopleSearch extends StatelessWidget {
  const SettingsPeopleSearch({
    super.key,
    required this.controller,
    required this.hint,
    required this.onChanged,
    required this.selected,
    required this.onRemove,
  });

  final TextEditingController controller;
  final String hint;
  final ValueChanged<String> onChanged;
  final List<({int id, String name, String seed, String? avatarUrl})> selected;

  /// 为空时不能取消。
  final ValueChanged<int>? onRemove;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SettingsCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: selected.isEmpty
                ? const SizedBox(width: double.infinity)
                : ConstrainedBox(
                    // 最多露出两行多一点，其余滚动
                    constraints: const BoxConstraints(maxHeight: 96),
                    child: SingleChildScrollView(
                      reverse: true,
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: Wrap(spacing: 8, runSpacing: 8, children: [
                          for (final p in selected) _chip(context, p),
                        ]),
                      ),
                    ),
                  ),
          ),
          TextField(
            controller: controller,
            onChanged: onChanged,
            autocorrect: false,
            textInputAction: TextInputAction.search,
            style: TextStyle(
                fontSize: DesktopLayout.enabled ? TgMac.text : 16, color: cs.onSurface),
            decoration: InputDecoration(
              hintText: hint,
              hintStyle: TextStyle(
                  fontSize: DesktopLayout.enabled ? TgMac.text : 16,
                  color: cs.onSurfaceVariant),
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              contentPadding: const EdgeInsets.symmetric(vertical: 13),
              prefixIcon:
                  Icon(Icons.search, size: 21, color: cs.onSurfaceVariant),
              suffixIcon: controller.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: MaterialLocalizations.of(context)
                          .deleteButtonTooltip,
                      icon: Icon(Icons.cancel,
                          size: 18, color: cs.onSurfaceVariant),
                      onPressed: () {
                        controller.clear();
                        onChanged('');
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(BuildContext context,
      ({int id, String name, String seed, String? avatarUrl}) person) {
    final cs = Theme.of(context).colorScheme;
    final remove = onRemove;
    return Material(
      key: ValueKey('selected_${person.id}'),
      color: cs.primary.withValues(alpha: 0.12),
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: remove == null ? null : () => remove(person.id),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(3, 3, 9, 3),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            SkinAvatar(
              seed: person.seed,
              label: person.name.isEmpty
                  ? '?'
                  : person.name.characters.first.toUpperCase(),
              size: 28,
              avatarUrl: person.avatarUrl,
            ),
            const SizedBox(width: 7),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 110),
              child: Text(person.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, color: cs.primary)),
            ),
            const SizedBox(width: 5),
            Icon(Icons.close_rounded, size: 15, color: cs.primary),
          ]),
        ),
      ),
    );
  }
}

/// 选人页的骨架：顶部内容、中间列表、底部按钮，都限宽居中。
class SettingsPickerLayout extends StatelessWidget {
  const SettingsPickerLayout({
    super.key,
    required this.top,
    required this.itemCount,
    required this.itemBuilder,
    this.empty,
    required this.button,
  });

  final Widget top;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  /// [itemCount] 为 0 时显示。
  final Widget? empty;
  final Widget button;

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, constraints) {
        final side = settingsSide(constraints.maxWidth);
        return SafeArea(
          top: false,
          child: Column(children: [
            Padding(padding: EdgeInsets.fromLTRB(side, 8, side, 12), child: top),
            Expanded(
              child: itemCount == 0 && empty != null
                  ? SingleChildScrollView(child: empty)
                  : ListView.builder(
                      padding: EdgeInsets.fromLTRB(side, 0, side, 16),
                      itemCount: itemCount,
                      itemBuilder: (context, i) => SettingsListItem(
                        index: i,
                        count: itemCount,
                        separatorIndent: SettingsPersonRow.checkedIndent,
                        child: itemBuilder(context, i),
                      ),
                    ),
            ),
            Padding(
                padding: EdgeInsets.fromLTRB(side, 8, side, 16), child: button),
          ]),
        );
      });
}
