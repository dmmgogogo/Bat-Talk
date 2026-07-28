import 'package:flutter/material.dart';
import '../../../config/app_config.dart';
import '../../theme/app_skin.dart';
import 'sonar_support.dart';

/// 皮肤感知的头像：
/// - 声呐皮肤：默认正圆（可传 circle:false 改回圆角方形）；有 [avatarUrl] 时铺图，
///   否则按 seed 取色的深底浅字字母（或 [icon]）头像；可选头像外「回声环」。
/// - 其它皮肤：沿用原有 CircleAvatar（有图显图、无图显描边字母），视觉不变。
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

  // 声呐调色板：8 个分散色相（对齐原 8 色头像调色板的区分度），
  // 暗色取深底浅字、亮色取浅底深字，兼顾两种明暗。不同账号/群组按 seed 落到不同色相。
  static const List<double> _hues = [190, 330, 160, 45, 255, 210, 15, 280];

  double _hue() {
    if (seed.isEmpty) return _hues.first;
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return _hues[hash % _hues.length];
  }

  @override
  Widget build(BuildContext context) {
    final resolvedUrl =
        _hasAvatar ? AppConfig.resolveFileUrl(avatarUrl!.trim()) : null;

    if (!isSonarSkin(context)) {
      final bg = AppSkin.avatarColorFromSeed(seed);
      return CircleAvatar(
        radius: size / 2,
        backgroundColor: resolvedUrl != null ? null : bg,
        backgroundImage:
            resolvedUrl != null ? NetworkImage(resolvedUrl) : null,
        child: resolvedUrl != null
            ? null
            : (icon != null
                ? Icon(icon,
                    size: fontSize ?? size * 0.46,
                    color: AppSkin.avatarForegroundColor(bg))
                : Text(
                    label,
                    style: AppSkin.avatarMonogramStyle(
                        fontSize: fontSize ?? size * 0.38),
                  )),
      );
    }

    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final h = _hue();
    final bg = dark
        ? HSLColor.fromAHSL(1, h, 0.44, 0.22).toColor()
        : HSLColor.fromAHSL(1, h, 0.52, 0.88).toColor();
    final fg = dark
        ? HSLColor.fromAHSL(1, h, 0.78, 0.72).toColor()
        : HSLColor.fromAHSL(1, h, 0.55, 0.32).toColor();
    final radius = circle ? size / 2 : size * 0.29; // 42 → ~12

    // 无图时：群组等用图标，其余用首字母。两者都取 seed 派生的前景色。
    final Widget monogram = icon != null
        ? Icon(icon, size: fontSize ?? size * 0.46, color: fg)
        : Text(
            label,
            style: TextStyle(
              color: fg,
              fontSize: fontSize ?? size * 0.38,
              fontWeight: FontWeight.w500,
            ),
          );

    final avatar = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: bg,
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
