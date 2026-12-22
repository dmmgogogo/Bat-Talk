import 'package:flutter/material.dart';

/// 列表里的未读数（参照 Telegram）：实底白字，一位数是正圆，多位数变胶囊，超过 99 显示 99+。
/// 免打扰的用灰色。没有未读时不占位，与左边内容的间距 [gap] 也算在里面。
class UnreadBadge extends StatelessWidget {
  const UnreadBadge({
    super.key,
    required this.count,
    this.muted = false,
    this.gap = 8,
  });

  final int count;
  final bool muted;
  final double gap;

  /// 不高于列表第二行的文字，有没有未读行高都一样。
  static const double size = 19;

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final color = !muted
        ? theme.colorScheme.primary
        : theme.brightness == Brightness.dark
            ? const Color(0xFF636366)
            : const Color(0xFF8E8E93);
    return Padding(
      padding: EdgeInsetsDirectional.only(start: gap),
      child: Container(
        height: size,
        constraints: const BoxConstraints(minWidth: size),
        // 一位数不留边距，保证是正圆
        padding: EdgeInsets.symmetric(horizontal: count > 9 ? 5 : 0),
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(size / 2),
        ),
        child: Center(
          widthFactor: 1,
          child: Text(
            count > 99 ? '99+' : '$count',
            maxLines: 1,
            textScaler: TextScaler.noScaling,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.5,
              height: 1.1,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
