// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 长按版本号出现的彩蛋：一声回响，然后归于寂静。
///
/// 只画图，不联网、不读写任何数据。点一下或按返回就离开。
class EchoScreen extends StatefulWidget {
  const EchoScreen({super.key});

  /// 作者署名，用 Base64 存着，显示时才解开。NOTICE 要求保留。
  static final String author = utf8.decode(base64.decode('QmF0IFRhbGsgYnkgaWFteG1t'));
  static final String handle = utf8.decode(base64.decode('WCBAaWFteG1tMjA='));
  static final String since = utf8.decode(base64.decode('c2luY2UgMjAyNi4wMi4wMw=='));

  static Route<void> route() => PageRouteBuilder<void>(
        settings: const RouteSettings(name: 'echo'),
        transitionDuration: const Duration(milliseconds: 500),
        pageBuilder: (_, __, ___) => const EchoScreen(),
        transitionsBuilder: (_, animation, __, child) =>
            FadeTransition(opacity: animation, child: child),
      );

  @override
  State<EchoScreen> createState() => _EchoScreenState();
}

class _EchoScreenState extends State<EchoScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _time = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 7000));
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    // 系统开了「减少动态效果」就直接给结尾
    if (MediaQuery.disableAnimationsOf(context)) {
      _time.value = 1;
    } else {
      _time.forward();
    }
  }

  @override
  void dispose() {
    _time.dispose();
    super.dispose();
  }

  double _span(double from, double to, [Curve curve = Curves.easeInOut]) =>
      Interval(from, to, curve: curve).transform(_time.value);

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label:
          '${EchoScreen.author}, ${EchoScreen.handle}, ${EchoScreen.since}',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(context).maybePop(),
        child: Material(
          color: Colors.black,
          child: AnimatedBuilder(
            animation: _time,
            builder: (context, _) => Stack(fit: StackFit.expand, children: [
              CustomPaint(
                painter: _EchoPainter(
                  drawn: _span(0, .24),
                  // 呼吸两次，再慢慢平息
                  loudness: (1 + .06 * math.sin(_time.value * math.pi * 10)) *
                      (1 - _span(.52, .8, Curves.easeInOutCubic)),
                ),
              ),
              Align(
                alignment: const Alignment(0, .42),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Opacity(
                    opacity: _span(.2, .34),
                    child: const Text('Echo to connect, vanish in silence',
                        style: TextStyle(
                            color: Color(0xFF9A9A9A),
                            fontSize: 14,
                            letterSpacing: .6)),
                  ),
                  const SizedBox(height: 28),
                  Opacity(
                    opacity: _span(.82, 1),
                    child: Column(children: [
                      Text(EchoScreen.author,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                              letterSpacing: 1.2)),
                      const SizedBox(height: 6),
                      Text(EchoScreen.handle,
                          style: const TextStyle(
                              color: Color(0xFFB8B8B8),
                              fontSize: 13,
                              letterSpacing: .6)),
                      const SizedBox(height: 6),
                      Text(EchoScreen.since,
                          style: const TextStyle(
                              color: Color(0xFF7A7A7A),
                              fontSize: 12,
                              letterSpacing: 1)),
                    ]),
                  ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

class _EchoPainter extends CustomPainter {
  const _EchoPainter({required this.drawn, required this.loudness});

  /// 线从左往右画出来的进度，0 到 1。
  final double drawn;

  /// 声波高度，0 是一条直线。
  final double loudness;

  @override
  void paint(Canvas canvas, Size size) {
    final width = math.min(size.width * .72, 520.0);
    final scale = width / (_bat[_bat.length - 2] - _bat[0]);
    final left = (size.width - width) / 2, middle = size.height * .42;
    final path = Path()..moveTo(0, middle);
    for (var i = 0; i < _bat.length; i += 2) {
      path.lineTo(left + (_bat[i] - _bat[0]) * scale,
          middle + (_bat[i + 1] - _bat[1]) * scale * loudness);
    }
    path.lineTo(size.width, middle);
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width * drawn, size.height));
    canvas.drawPath(
        path,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1.4, 7 * scale)
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_EchoPainter old) =>
      old.drawn != drawn || old.loudness != loudness;
}

/// 蝙蝠声波的折线，x、y 交替，第一个点是静默时的高度。
const List<double> _bat = [
  147, 488, 152.5, 470, 159, 485, 165.5, 456, 169.8, 483, 174, 451, 179, 483,
  184, 442, 187.5, 485, 191, 440, 194.2, 487, 197.5, 435, 201.8, 490,
  206, 431, 213.2, 498, 220.5, 426, 230.2, 505, 240, 419, 244.2, 503,
  248.5, 417, 254.2, 502, 260, 413, 263.8, 504, 267.5, 411, 271, 505,
  274.5, 410, 280.5, 507, 286.5, 407, 291.5, 512, 296.5, 406, 302.2, 518,
  308, 405, 312.8, 527, 317.5, 403, 322, 537, 326.5, 401, 333.5, 543,
  340.5, 373, 344.8, 539, 349, 400, 354.2, 533, 359.5, 407, 365.5, 529,
  371.5, 410, 377.8, 524, 384, 415, 390, 522, 396, 419, 403, 525, 410, 422,
  415.2, 528, 420.5, 425, 425.5, 534, 430.5, 427, 437.2, 543, 444, 430,
  450.5, 557, 457, 431, 464.5, 574, 472, 433, 477.8, 595, 483.5, 433,
  487.2, 613, 491, 389, 501.2, 650, 511.5, 396, 521.5, 651, 531.5, 389,
  535.5, 612, 539.5, 433, 545, 594, 550.5, 433, 558, 574, 565.5, 431,
  572, 557, 578.5, 430, 585, 544, 591.5, 427, 596.8, 534, 602, 425, 607, 529,
  612, 422, 619.2, 525, 626.5, 419, 632.5, 522, 638.5, 415, 644.5, 524,
  650.5, 410, 656.8, 529, 663, 407, 668.2, 533, 673.5, 400, 678, 539,
  682.5, 373, 689.2, 542, 696, 401, 700.8, 537, 705.5, 403, 710.2, 527,
  715, 405, 720.8, 518, 726.5, 406, 731.2, 512, 736, 407, 742.2, 507,
  748.5, 410, 751.8, 505, 755, 411, 759, 504, 763, 413, 768.5, 502, 774, 417,
  778, 502, 782, 419, 792.2, 504, 802.5, 426, 809.5, 498, 816.5, 431,
  821, 490, 825.5, 435, 828.5, 487, 831.5, 440, 835, 485, 838.5, 442,
  843.5, 483, 848.5, 451, 852.8, 483, 857, 456, 864, 485, 871, 470, 875, 488,
];
