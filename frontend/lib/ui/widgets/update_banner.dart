// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../../platform/desktop_caps.dart';
import '../../services/update/release_manifest.dart';
import '../../services/update/update_coordinator.dart';
import '../i18n/app_language_provider.dart';
import '../i18n/app_text.dart';
import '../theme/tg_mac_metrics.dart';
import '../theme/tg_metrics.dart';
import 'tg/tg_widgets.dart';

/// 有可选升级时的一条提醒（方案 4.6）。点它打开升级弹窗，点叉后这个版本不再显示。
/// 手机上是聊天列表的第一行，电脑上悬浮在标签条上方。要不要显示由调用方看
/// UpdateCoordinator.banner。
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.release, this.pinned = false});

  final ReleaseInfo release;

  /// 下面紧接着置顶区，底色跟它一样。
  final bool pinned;

  static const double _macHeight = 44;

  /// 占的总高度，电脑上含和标签条之间的空隙。
  static double get extent => DesktopLayout.enabled ? _macHeight + 8 : 56;

  @override
  Widget build(BuildContext context) {
    final mac = DesktopLayout.enabled;
    final cs = Theme.of(context).colorScheme;
    final colors = TgColors.of(context);
    final t = AppText(AppLanguageNotifier.currentLanguage());
    void open() => UpdateCoordinator.instance.openDialog(context);
    final row = Row(children: [
      SizedBox(width: mac ? 10 : Tg.side),
      Container(
        width: mac ? 26 : 32,
        height: mac ? 26 : 32,
        decoration: BoxDecoration(color: cs.primary, shape: BoxShape.circle),
        child: Icon(Icons.arrow_downward_rounded,
            size: mac ? 16 : 20, color: cs.onPrimary),
      ),
      SizedBox(width: mac ? 8 : 12),
      Expanded(
        child: Text(
          t.t('update_banner').replaceAll(
              '{version}', release.version.split('+').first),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontSize: mac ? 13 : 15,
              fontWeight: FontWeight.w500,
              color: cs.onSurface),
        ),
      ),
      const SizedBox(width: 8),
      Material(
        color: cs.primary,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: open,
          child: Padding(
            padding: EdgeInsets.symmetric(
                horizontal: mac ? 10 : 13, vertical: mac ? 4 : 5),
            child: Text(
              t.t('update_action'),
              style: TextStyle(
                  fontSize: mac ? 12 : 14,
                  height: 1.25,
                  fontWeight: FontWeight.w600,
                  color: cs.onPrimary),
            ),
          ),
        ),
      ),
      IconButton(
        onPressed: UpdateCoordinator.instance.closeBanner,
        tooltip: t.t('update_banner_close'),
        iconSize: mac ? 16 : 20,
        color: colors.secondary,
        constraints: BoxConstraints.tightFor(
            width: mac ? 34 : 44, height: mac ? 34 : 44),
        padding: EdgeInsets.zero,
        icon: const Icon(Icons.close_rounded),
      ),
      SizedBox(width: mac ? 2 : 4),
    ]);
    final content = MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.3, child: InkWell(onTap: open, child: row));
    if (!mac) {
      return SizedBox(
        height: extent,
        child: Material(
          color: pinned
              ? colors.pinned
              : Theme.of(context).scaffoldBackgroundColor,
          child: Stack(children: [
            Positioned.fill(child: content),
            const Positioned(left: 0, right: 0, bottom: 0, child: TgDivider(indent: Tg.side)),
          ]),
        ),
      );
    }
    final shape = RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: colors.glassBorder, width: Tg.hairline));
    return Padding(
      padding: const EdgeInsets.fromLTRB(TgMac.tabSide, 0, TgMac.tabSide, 8),
      child: SizedBox(
        height: _macHeight,
        child: Material(
          color: colors.glass,
          elevation: 3,
          shadowColor: Colors.black38,
          shape: shape,
          clipBehavior: Clip.antiAlias,
          child: content,
        ),
      ),
    );
  }
}
