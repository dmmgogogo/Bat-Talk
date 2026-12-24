// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'package:flutter/material.dart';

/// 身份波形：把一段稳定的身份种子（用户名 / 联系人标识等）确定性地渲染成折线，
/// 作为账号的视觉标记（装饰性，非安全校验；App 目前没有安全码核对流程）。
/// 用于会话头、我的页、通话页、来电弹窗。同一种子 → 同一波形。
class SafetyWaveform extends StatelessWidget {
  final String seed;
  final Color color;
  final double height;
  final double strokeWidth;
  final int samples;

  const SafetyWaveform({
    super.key,
    required this.seed,
    required this.color,
    this.height = 22,
    this.strokeWidth = 1.4,
    this.samples = 48,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _WaveformPainter(
          seed: seed,
          color: color,
          strokeWidth: strokeWidth,
          samples: samples,
        ),
      ),
    );
  }
}

class _WaveformPainter extends CustomPainter {
  final String seed;
  final Color color;
  final double strokeWidth;
  final int samples;

  _WaveformPainter({
    required this.seed,
    required this.color,
    required this.strokeWidth,
    required this.samples,
  });

  // 由种子派生的确定性折线幅值序列（0..1）。用简单 LCG，避免依赖时间/随机。
  List<double> _amplitudes() {
    var state = 0;
    for (final unit in seed.codeUnits) {
      state = (state * 31 + unit) & 0x7fffffff;
    }
    if (state == 0) state = 0x9E3779B1 & 0x7fffffff;
    final out = <double>[];
    for (var i = 0; i < samples; i++) {
      state = (state * 1103515245 + 12345) & 0x7fffffff;
      out.add((state >> 8 & 0xffff) / 0xffff);
    }
    return out;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final amps = _amplitudes();
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;

    final mid = size.height / 2;
    final amp = size.height * 0.44;
    final dx = amps.length > 1 ? size.width / (amps.length - 1) : size.width;
    final path = Path();
    for (var i = 0; i < amps.length; i++) {
      final x = dx * i;
      final y = mid + (amps[i] - 0.5) * 2 * amp;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter old) =>
      old.seed != seed ||
      old.color != color ||
      old.strokeWidth != strokeWidth ||
      old.samples != samples;
}
