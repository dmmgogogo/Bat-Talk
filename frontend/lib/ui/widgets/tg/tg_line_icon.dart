// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

/// 顶栏圆钮里的细线条图标：线宽都是 2 点、圆头，不随图标大小变粗。
///
/// 字体图标放大后线条跟着变粗，几个按钮并排时粗细不一。[icon] 是它代替的那个图标，
/// 没有对应画法的照常用字体画。
class TgLineIcon extends Icon {
  const TgLineIcon(super.icon, {super.key, super.size, super.color});

  static const double stroke = 2;

  /// 电脑顶栏的图标小，线也细。
  static const double thinStroke = 1.5;

  @override
  Widget build(BuildContext context) {
    final glyph = switch (icon) {
      Icons.add_rounded => _plus,
      Icons.arrow_back_ios_new_rounded => _back,
      Icons.photo_camera_outlined => _camera,
      Icons.edit_square => _compose,
      _ => null,
    };
    if (glyph == null) return super.build(context);
    final theme = IconTheme.of(context);
    return SizedBox.square(
      dimension: size ?? theme.size ?? 24,
      child: CustomPaint(
          painter: _LinePainter(glyph, color ?? theme.color ?? Colors.black,
              glyph == _compose ? thinStroke : stroke)),
    );
  }

  /// 坐标以图标中心为原点，单位是点。
  static Path _plus() => Path()
    ..moveTo(-8.5, 0)
    ..lineTo(8.5, 0)
    ..moveTo(0, -8.5)
    ..lineTo(0, 8.5);

  /// 往左挪一点，视觉上才居中。
  static Path _back() => Path()
    ..moveTo(3, -8)
    ..lineTo(-5, 0)
    ..lineTo(3, 8);

  /// 写新消息，照 Mac 版 Telegram：右上角缺口的方框，一支笔从缺口伸进来。
  static Path _compose() => Path()
    ..moveTo(2.5, -7)
    ..lineTo(-6, -7)
    ..arcToPoint(const Offset(-8.5, -4.5),
        radius: const Radius.circular(2.5), clockwise: false)
    ..lineTo(-8.5, 6)
    ..arcToPoint(const Offset(-6, 8.5),
        radius: const Radius.circular(2.5), clockwise: false)
    ..lineTo(4.5, 8.5)
    ..arcToPoint(const Offset(7, 6),
        radius: const Radius.circular(2.5), clockwise: false)
    ..lineTo(7, -2.5)
    ..moveTo(-2, 2)
    ..lineTo(8.5, -8.5);

  static Path _camera() => Path()
    // 机身，上边中间凸起
    ..moveTo(-7.5, -5.5)
    ..lineTo(-5, -5.5)
    ..lineTo(-3.2, -8)
    ..lineTo(3.2, -8)
    ..lineTo(5, -5.5)
    ..lineTo(7.5, -5.5)
    ..arcToPoint(const Offset(10.5, -2.5), radius: const Radius.circular(3))
    ..lineTo(10.5, 5)
    ..arcToPoint(const Offset(7.5, 8), radius: const Radius.circular(3))
    ..lineTo(-7.5, 8)
    ..arcToPoint(const Offset(-10.5, 5), radius: const Radius.circular(3))
    ..lineTo(-10.5, -2.5)
    ..arcToPoint(const Offset(-7.5, -5.5), radius: const Radius.circular(3))
    ..close()
    ..addOval(Rect.fromCircle(center: const Offset(0, 1), radius: 3.9));
}

class _LinePainter extends CustomPainter {
  _LinePainter(this.glyph, this.color, this.stroke);

  final Path Function() glyph;
  final Color color;
  final double stroke;

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..translate(size.width / 2, size.height / 2)
      ..drawPath(
          glyph(),
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = stroke
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round)
      ..restore();
  }

  @override
  bool shouldRepaint(_LinePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.glyph != glyph ||
      oldDelegate.stroke != stroke;
}
