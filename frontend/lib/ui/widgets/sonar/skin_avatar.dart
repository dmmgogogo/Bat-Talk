import 'package:flutter/material.dart';
import '../../theme/app_skin.dart';
import 'sonar_support.dart';

/// 皮肤感知的字母头像：
/// - 声呐皮肤：12 圆角方形、深底浅字、无描边阴影；可选头像外「回声环」（呼应 logo 的装饰性光环）。
/// - 其它皮肤：沿用原有 CircleAvatar + 明亮调色板 + 描边字，视觉不变。
class SkinAvatar extends StatelessWidget {
  final String seed;
  final String label;
  final double size;
  final double? fontSize;

  /// 头像外一圈回声环，呼应 logo 的装饰性光环（非安全校验标记）。仅 sonar 生效。
  final bool echoRing;

  const SkinAvatar({
    super.key,
    required this.seed,
    required this.label,
    this.size = 42,
    this.fontSize,
    this.echoRing = false,
  });

  // 声呐调色板：一组色相，暗色取深底浅字，亮色取浅底深字，兼顾两种明暗。
  static const List<double> _hues = [190, 330, 160, 45, 255, 210];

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
    if (!isSonarSkin(context)) {
      return CircleAvatar(
        radius: size / 2,
        backgroundColor: AppSkin.avatarColorFromSeed(seed),
        child: Text(
          label,
          style: AppSkin.avatarMonogramStyle(fontSize: fontSize ?? size * 0.38),
        ),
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
    final radius = size * 0.29; // 42 → ~12

    final avatar = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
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
      child: Text(
        label,
        style: TextStyle(
          color: fg,
          fontSize: fontSize ?? size * 0.38,
          fontWeight: FontWeight.w500,
        ),
      ),
    );

    // 回声环用 spreadRadius 外扩，需留出外边距避免被裁切。
    return echoRing ? Padding(padding: const EdgeInsets.all(4.5), child: avatar) : avatar;
  }
}
