// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 通话中的音量波形：跟着真实音量起伏，没人说话时是一排小点。
class CallVoiceWave extends StatefulWidget {
  /// 当前音量 0～1，取不到返回 null（按静音画）。
  final Future<double?> Function() readLevel;
  final Color color;
  final double height;

  const CallVoiceWave({
    super.key,
    required this.readLevel,
    required this.color,
    this.height = 46,
  });

  @override
  State<CallVoiceWave> createState() => _CallVoiceWaveState();
}

class _CallVoiceWaveState extends State<CallVoiceWave>
    with SingleTickerProviderStateMixin {
  static const _barCount = 40;
  static const _interval = Duration(milliseconds: 200);

  /// 比显示的多一条：最左边那条正在移出去。
  final List<double> _levels = List.filled(_barCount + 1, 0, growable: true);

  /// 两次取值之间把波形平移一格，到头就停；只重绘画布，不重建。
  late final AnimationController _shift =
      AnimationController(vsync: this, duration: _interval, value: 1);
  late final Timer _timer;
  bool _reading = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(_interval, (_) => _sample());
  }

  Future<void> _sample() async {
    if (_reading) return; // 上一次还没读完，不叠加
    _reading = true;
    try {
      final level = (await widget.readLevel() ?? 0).clamp(0.0, 1.0);
      if (!mounted) return;
      // 一直安静时画面不变，不用重绘
      if (level == 0 && _levels.every((v) => v == 0)) return;
      setState(() {
        _levels
          ..removeAt(0)
          ..add(level);
      });
      _shift.forward(from: 0);
    } finally {
      _reading = false;
    }
  }

  @override
  void dispose() {
    _timer.cancel();
    _shift.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size(double.infinity, widget.height),
          painter: CallVoiceWavePainter(List.of(_levels), widget.color, _shift),
        ),
      ),
    );
  }
}

@visibleForTesting
class CallVoiceWavePainter extends CustomPainter {
  final List<double> levels;
  final Color color;

  /// 0 到 1：最新一条移进来多少。
  final Animation<double> shift;

  CallVoiceWavePainter(this.levels, this.color, this.shift)
      : super(repaint: shift);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    final step = size.width / (levels.length - 1);
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = step * 0.45;
    final maxBar = size.height - paint.strokeWidth;
    for (var i = 0; i < levels.length; i++) {
      final x = step * (i + 0.5 - shift.value);
      final half = barHeight(levels[i], maxBar) / 2;
      canvas.drawLine(Offset(x, size.height / 2 - half),
          Offset(x, size.height / 2 + half), paint);
    }
  }

  /// 正常说话的音量多在 0.01～0.3，按平方根放大，小声也看得出起伏。
  static double barHeight(double level, double maxBar) {
    if (level <= 0.003) return 0.5;
    return 0.5 + (maxBar - 0.5) * math.sqrt(level * 1.6).clamp(0.0, 1.0);
  }

  @override
  bool shouldRepaint(CallVoiceWavePainter old) =>
      old.levels != levels || old.color != color;
}
