// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';
import '../../../config/app_config.dart';
import '../../theme/app_skin.dart';

/// 头像（经典蓝 / 极简商务共用）：默认正圆（可传 circle:false 改回圆角方形）；
/// 有 [avatarUrl] 时铺图，否则按 seed 取 Telegram 式渐变底 + 白色首字母（或 [icon]）头像；
/// 可选头像外「回声环」。
class SkinAvatar extends StatelessWidget {
  final String seed;
  final String label;
  final double size;
  final double? fontSize;

  /// 用户/群组头像地址。为空或加载失败时回落到字母（或 [icon]）头像。
  final String? avatarUrl;

  /// 无图时用图标代替字母（群组用 hub 图标）。底色仍按 [seed] 取色，保证不同群颜色不同。
  final IconData? icon;

  /// 头像外一圈回声环，呼应 logo 的装饰性光环（非安全校验标记）。仅 sonar 生效。
  final bool echoRing;

  /// 头像形状：默认正圆（与其它皮肤一致）；传 false 才是圆角方形。
  final bool circle;

  const SkinAvatar({
    super.key,
    required this.seed,
    required this.label,
    this.size = 42,
    this.fontSize,
    this.avatarUrl,
    this.icon,
    this.echoRing = false,
    this.circle = true,
  });

  bool get _hasAvatar => avatarUrl != null && avatarUrl!.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final resolvedUrl =
        _hasAvatar ? AppConfig.resolveFileUrl(avatarUrl!.trim()) : null;

    final theme = Theme.of(context);
    // 参照 Telegram：按 seed 取一组上浅下深的渐变底，白色粗体首字母。
    final gradient = AppSkin.avatarGradientFromSeed(seed);
    const fg = Colors.white;
    final radius = circle ? size / 2 : size * 0.29; // 42 → ~12

    // 无图时：传了图标用图标，否则用首字母。
    final Widget monogram = icon != null
        ? Icon(icon, size: fontSize ?? size * 0.46, color: fg)
        : Text(
            label,
            style: TextStyle(
              color: fg,
              fontSize: fontSize ?? size * 0.40,
              fontWeight: FontWeight.w600,
            ),
          );

    final avatar = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: gradient,
        ),
        borderRadius: BorderRadius.circular(radius),
        boxShadow: echoRing
            ? [
                // 先垫一圈背景色的间隙，再套一圈半透明主色，形成「回声环」。
                BoxShadow(
                  color: theme.scaffoldBackgroundColor,
                  spreadRadius: 3,
                ),
                BoxShadow(
                  color: theme.colorScheme.primary.withValues(alpha: 0.26),
                  spreadRadius: 4.5,
                ),
              ]
            : null,
      ),
      // 有头像则铺满圆角方形，加载失败/无图回落字母头像。
      child: resolvedUrl != null
          ? Image.network(
              resolvedUrl,
              width: size,
              height: size,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => Center(child: monogram),
            )
          : monogram,
    );

    // 回声环用 spreadRadius 外扩，需留出外边距避免被裁切。
    return echoRing ? Padding(padding: const EdgeInsets.all(4.5), child: avatar) : avatar;
  }
}
