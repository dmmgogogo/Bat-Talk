// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

import '../desktop/desktop_row.dart';
import '../theme/tg_metrics.dart';

/// 列表里的未读数（参照 Telegram）：实底白字，一位数是正圆，多位数变胶囊，超过 99 显示 99+。
/// 免打扰的用灰色，[alert] 用和底栏角标一样的红色（等着处理的好友申请）。没有未读时不占位，与左边内容的间距 [gap] 也算在里面。
class UnreadBadge extends StatelessWidget {
  const UnreadBadge({
    super.key,
    required this.count,
    this.muted = false,
    this.alert = false,
    this.gap = 8,
  }) : _label = null;

  /// 手动标记为未读：同样大小的圆点，没有数字，[label] 给读屏念。
  const UnreadBadge.mark({
    super.key,
    this.muted = false,
    this.gap = 8,
    required String label,
  })  : count = 0,
        alert = false,
        _label = label;

  final int count;
  final String? _label;
  final bool muted;
  final bool alert;
  final double gap;

  static const double size = Tg.badge;

  @override
  Widget build(BuildContext context) {
    if (count <= 0 && _label == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final onSelected = desktopRowForeground(context);
    final color = onSelected ??
        (alert
            ? const Color(0xFFFF3B30)
            : !muted
                ? theme.colorScheme.primary
                : TgColors.of(context).mark);
    return Padding(
      padding: EdgeInsetsDirectional.only(start: gap),
      child: Container(
        height: size,
        constraints: const BoxConstraints(minWidth: size),
        // 一位数不留边距，保证是正圆
        padding: EdgeInsets.symmetric(horizontal: count > 9 ? 6 : 0),
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(size / 2),
        ),
        child: Center(
          widthFactor: 1,
          child: Text(
            _label != null ? '' : count > 99 ? '99+' : '$count',
            semanticsLabel: _label,
            maxLines: 1,
            textScaler: TextScaler.noScaling,
            style: TextStyle(
              color: onSelected == null
                  ? Colors.white
                  : theme.colorScheme.primary,
              fontSize: Tg.badgeTextSize,
              height: 1.1,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}
