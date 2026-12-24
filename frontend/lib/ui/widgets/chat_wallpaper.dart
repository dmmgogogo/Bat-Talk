// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../desktop/desktop_nav.dart';
import '../theme/app_skin.dart';

/// 聊天背景的一套配色：几个色点柔和混合成渐变，上面铺一层淡线条。
enum ChatWallpaperPalette {
  /// 经典蓝：左上黄绿，右侧草绿，左下青绿。
  light(
    [
      (0.05, 0.05, Color(0xFFD8DE9C)),
      (0.95, 0.25, Color(0xFF93C592)),
      (0.10, 0.95, Color(0xFF7DB99D)),
      (0.90, 0.90, Color(0xFFC6DBA0)),
    ],
    Color(0x3D2F6B45),
    0.3,
  ),

  /// 夜间：近黑，只带一点冷暖变化。
  night(
    [
      (0.05, 0.05, Color(0xFF10161A)),
      (0.95, 0.25, Color(0xFF0B0C0E)),
      (0.10, 0.95, Color(0xFF0D1311)),
      (0.90, 0.90, Color(0xFF14131B)),
    ],
    Color(0x17FFFFFF),
    0.45,
  );

  const ChatWallpaperPalette(this._points, this.line, this.windowOpacity);

  /// 色点的位置（0～1）和颜色。
  final List<(double, double, Color)> _points;

  /// 线条图案的颜色。
  final Color line;

  /// 电脑宽窗口里图案有多浓，1 是原样。铺得大，和手机一样浓会抢眼。
  final double windowOpacity;

  /// 没有单独聊天底色的皮肤不画背景，返回 null。
  static ChatWallpaperPalette? of(ThemeData theme) =>
      theme.extension<ChatBubbleMeta>()?.chatBackgroundColor == null
          ? null
          : theme.brightness == Brightness.dark
              ? night
              : light;

  /// 渐变在某处的颜色，[x]、[y] 是 0～1 的相对位置。离哪个色点近就偏向哪个。
  Color colorAt(double x, double y) {
    var r = 0.0, g = 0.0, b = 0.0, sum = 0.0;
    for (final (px, py, color) in _points) {
      final dx = x - px, dy = y - py;
      final weight = math.exp(-(dx * dx + dy * dy) / 0.22);
      r += color.r * weight;
      g += color.g * weight;
      b += color.b * weight;
      sum += weight;
    }
    return Color.from(alpha: 1, red: r / sum, green: g / sum, blue: b / sum);
  }

  static final _meshes = <ChatWallpaperPalette, ui.Vertices>{};

  /// 铺满单位正方形的渐变网格，画的时候拉伸到实际大小，和窗口大小无关。
  ui.Vertices get _mesh => _meshes[this] ??= () {
        const n = 32;
        return ui.Vertices(
          VertexMode.triangles,
          [
            for (var j = 0; j <= n; j++)
              for (var i = 0; i <= n; i++) Offset(i / n, j / n),
          ],
          colors: [
            for (var j = 0; j <= n; j++)
              for (var i = 0; i <= n; i++) colorAt(i / n, j / n),
          ],
          indices: [
            for (var j = 0; j < n; j++)
              for (var i = 0; i < n; i++)
                for (final (di, dj) in const [
                  (0, 0), (1, 0), (0, 1), (1, 0), (1, 1), (0, 1), //
                ])
                  (j + dj) * (n + 1) + i + di,
          ],
        );
      }();
}

/// 聊天背景：渐变加淡线条图案，固定不动，[child] 叠在上面。
///
/// 图案只栅格化一小块，重复平铺，滚动时不重画，改窗口大小也不用重新生成。
class ChatWallpaper extends StatefulWidget {
  const ChatWallpaper({
    super.key,
    this.theme,
    this.patternScale = 1,
    this.patternOpacity = 1,
    required this.child,
  });

  /// 按哪套皮肤画，默认当前皮肤。
  final ThemeData? theme;

  /// 图案缩放，小预览里用小一点的。
  final double patternScale;

  /// 图案的浓淡，0 时只画渐变。
  final double patternOpacity;
  final Widget child;

  /// 电脑外壳在整个窗口后面铺了一份背景，里面的聊天页自己不用再画，底色要留透明。
  static bool isWindowWide(BuildContext context) =>
      context.getInheritedWidgetOfExactType<DesktopPaneScope>() != null;

  @override
  State<ChatWallpaper> createState() => _ChatWallpaperState();
}

class _ChatWallpaperState extends State<ChatWallpaper> {
  PatternTile? _tile;

  void _useTile(PatternTile? next) {
    // 先借新的再还旧的，两者相同时不会白白重画
    _tile?.release();
    _tile = next;
  }

  @override
  void dispose() {
    _useTile(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = ChatWallpaperPalette.of(widget.theme ?? Theme.of(context));
    if (palette == null ||
        (widget.theme == null && ChatWallpaper.isWindowWide(context))) {
      _useTile(null);
      return widget.child;
    }
    final ratio = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
    _useTile(PatternTile.acquire(palette, ratio));
    final view = View.of(context);
    return Stack(
      fit: StackFit.passthrough,
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            // 键盘弹出时页面变矮，加回键盘的高度，背景就不会跟着压扁
            child: LayoutBuilder(
              // 重绘边界放在里面：外层重建会让 LayoutBuilder 重排，背景本身不用重画
              builder: (context, constraints) => RepaintBoundary(
                child: CustomPaint(
                  painter: ChatWallpaperPainter(
                    palette: palette,
                    tile: _tile!,
                    patternScale: widget.patternScale,
                    patternOpacity: widget.patternOpacity,
                    fullHeight: constraints.maxHeight +
                        view.viewInsets.bottom / view.devicePixelRatio,
                  ),
                ),
              ),
            ),
          ),
        ),
        widget.child,
      ],
    );
  }
}

@visibleForTesting
class ChatWallpaperPainter extends CustomPainter {
  const ChatWallpaperPainter({
    required this.palette,
    required this.tile,
    required this.patternScale,
    required this.patternOpacity,
    required this.fullHeight,
  });

  final ChatWallpaperPalette palette;
  final PatternTile tile;
  final double patternScale;
  final double patternOpacity;

  /// 没有键盘时的高度，渐变按它铺开，超出的部分裁掉。
  final double fullHeight;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas
      ..save()
      ..clipRect(Offset.zero & size)
      ..save()
      ..scale(size.width, math.max(size.height, fullHeight))
      ..drawVertices(palette._mesh, BlendMode.dst, Paint())
      ..restore();
    if (patternOpacity == 0) return canvas.restore();
    final image = tile.image;
    final source =
        Offset.zero & Size(image.width.toDouble(), image.height.toDouble());
    final step = source.size * (patternScale / tile.ratio);
    // 关掉边缘抗锯齿，相邻两块之间才没有接缝
    final paint = Paint()
      ..isAntiAlias = false
      ..color = Color.fromRGBO(0, 0, 0, patternOpacity)
      ..filterQuality =
          patternScale == 1 ? FilterQuality.low : FilterQuality.medium;
    for (var y = 0.0; y < size.height; y += step.height) {
      for (var x = 0.0; x < size.width; x += step.width) {
        canvas.drawImageRect(image, source, Offset(x, y) & step, paint);
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(ChatWallpaperPainter old) =>
      palette != old.palette ||
      tile != old.tile ||
      patternScale != old.patternScale ||
      patternOpacity != old.patternOpacity ||
      fullHeight != old.fullHeight;
}

/// 栅格化好的一块图案。同一皮肤、同一像素密度共用一份，没人用了就释放。
@visibleForTesting
class PatternTile {
  PatternTile._(this._palette, this.ratio) : image = _render(_palette, ratio);

  final ChatWallpaperPalette _palette;

  /// 每点多少像素。
  final double ratio;
  final ui.Image image;
  int _users = 0;

  static final _live = <(ChatWallpaperPalette, double), PatternTile>{};
  static int get liveCount => _live.length;

  static PatternTile acquire(ChatWallpaperPalette palette, double ratio) {
    final tile = _live[(palette, ratio)] ??= PatternTile._(palette, ratio);
    tile._users++;
    return tile;
  }

  void release() {
    if (--_users > 0) return;
    _live.remove((_palette, ratio));
    image.dispose();
  }

  static const _columns = 7, _rows = 10, _cell = 59.0;
  static const _size = Size(_columns * _cell, _rows * _cell);

  static ui.Image _render(ChatWallpaperPalette palette, double ratio) {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(ratio);
    final paint = Paint()
      ..color = palette.line
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.15
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // 越过边的在对面补画，平铺后才接得上
    void draw(Path path) {
      final bounds = path.getBounds().inflate(1);
      for (final dx in [-_size.width, 0.0, _size.width]) {
        for (final dy in [-_size.height, 0.0, _size.height]) {
          final offset = Offset(dx, dy);
          if (bounds.shift(offset).overlaps(Offset.zero & _size)) {
            canvas.drawPath(path.shift(offset), paint);
          }
        }
      }
    }

    final doodles = [for (final d in chatDoodles.values) doodlePath(d)];
    final fillers = [for (final d in _fillers) doodlePath(d)];
    // 固定种子，每次画出来都一样
    final random = math.Random(11);
    double jitter(double range) => (random.nextDouble() * 2 - 1) * range;
    for (var row = 0; row < _rows; row++) {
      for (var column = 0; column < _columns; column++) {
        final i = row * _columns + column;
        // 隔行错开半格
        final center = Offset((column + (row.isEven ? 0.25 : 0.75)) * _cell,
            (row + 0.5) * _cell);
        draw(_place(
          doodles[i % doodles.length],
          center + Offset(jitter(4), jitter(7)),
          size: 43 + jitter(7),
          angle: jitter(0.5),
        ));
        // 三个图形之间的空隙里放小点缀
        draw(_place(
          fillers[i % fillers.length],
          center + Offset(_cell / 2 + jitter(3), _cell * 0.5 + jitter(3)),
          size: 7 + jitter(2),
          angle: jitter(0.8),
        ));
      }
    }
    final picture = recorder.endRecording();
    final image = picture.toImageSync(
        (_size.width * ratio).round(), (_size.height * ratio).round());
    picture.dispose();
    return image;
  }

  /// 先缩放路径再描边，大小不同的图形线条一样粗。
  static Path _place(Path path, Offset center,
          {required double size, required double angle}) =>
      path.transform((Matrix4.translationValues(center.dx, center.dy, 0)
            ..rotateZ(angle)
            ..multiply(Matrix4.diagonal3Values(size / 100, size / 100, 1))
            ..multiply(Matrix4.translationValues(-50, -50, 0)))
          .storage);
}

/// 把 100×100 画布上的线条描述转成路径。
/// M、L、Q、C、Z 和 SVG 的大写命令一样，O 是圆（圆心、半径）。
@visibleForTesting
Path doodlePath(String data) {
  final path = Path();
  for (final match in RegExp(r'([MLQCZO])([^MLQCZO]*)').allMatches(data)) {
    final n = [
      for (final s in match[2]!.trim().split(' '))
        if (s.isNotEmpty) double.parse(s),
    ];
    switch (match[1]) {
      case 'M':
        path.moveTo(n[0], n[1]);
      case 'L':
        path.lineTo(n[0], n[1]);
      case 'Q':
        path.quadraticBezierTo(n[0], n[1], n[2], n[3]);
      case 'C':
        path.cubicTo(n[0], n[1], n[2], n[3], n[4], n[5]);
      case 'O':
        path.addOval(Rect.fromCircle(center: Offset(n[0], n[1]), radius: n[2]));
      case 'Z':
        path.close();
    }
  }
  return path;
}

const _fillers = [
  'O50 50 28',
  'M50 0 Q56 44 100 50 Q56 56 50 100 Q44 56 0 50 Q44 44 50 0 Z',
  'M50 14 L50 86 M14 50 L86 50',
  'M0 60 Q17 20 34 50 Q50 80 67 50 Q84 20 100 45',
  'M50 82 C8 52 14 18 36 20 Q48 22 50 36 Q52 22 64 20 C86 18 92 52 50 82 Z',
];

/// 本应用自己画的图案：蝙蝠、夜晚、加密和聊天相关的小物件。
@visibleForTesting
const chatDoodles = {
  '蝙蝠': 'M50 38 L45 27 L41 39 Q28 24 5 29 Q15 41 13 58 Q23 50 31 59 Q38 56 43 67 '
      'Q47 69 50 77 Q53 69 57 67 Q62 56 69 59 Q77 50 87 58 Q85 41 95 29 '
      'Q72 24 59 39 L55 27 Z O45 48 1.5 O55 48 1.5 M46 56 Q50 60 54 56',
  '锁': 'M24 46 L76 46 Q84 46 84 54 L84 82 Q84 90 76 90 L24 90 Q16 90 16 82 L16 54 '
      'Q16 46 24 46 Z M30 46 L30 32 C30 4 70 4 70 32 L70 46 O50 64 5 M50 69 L50 78',
  '月亮': 'M62 14 C34 10 12 32 16 58 C20 84 50 96 74 80 C50 78 36 60 40 42 '
      'C42 29 50 19 62 14 Z O28 54 4 O40 76 3 M76 26 L76 38 M70 32 L82 32',
  '信封': 'M14 24 L86 24 Q92 24 92 30 L92 72 Q92 78 86 78 L14 78 Q8 78 8 72 L8 30 '
      'Q8 24 14 24 Z M10 27 L45 54 Q50 58 55 54 L90 27 M10 75 L34 52 M90 75 L66 52',
  '耳机': 'M14 58 L14 52 C14 4 86 4 86 52 L86 58 '
      'M14 56 Q8 56 8 62 L8 78 Q8 86 16 86 L22 86 Q26 86 26 82 L26 60 Q26 56 22 56 Z '
      'M86 56 Q92 56 92 62 L92 78 Q92 86 84 86 L78 86 Q74 86 74 82 L74 60 Q74 56 78 56 Z',
  '钥匙': 'O28 50 20 O22 50 6 M48 46 L92 46 L92 64 L84 64 L84 56 L74 56 L74 62 L66 62 '
      'L66 55 L48 55',
  '气泡': 'M50 16 C78 16 92 30 92 48 C92 66 76 78 50 78 C44 78 38 77 33 76 Q26 86 12 88 '
      'Q20 80 18 70 C11 64 8 56 8 48 C8 30 22 16 50 16 Z O32 48 4 O50 48 4 O68 48 4',
  '星星': 'M50 10 Q54 10 56 16 L63 35 L83 36 Q92 37 86 44 L70 57 L76 78 Q77 87 69 83 '
      'L50 71 L31 83 Q23 87 24 78 L30 57 L14 44 Q8 37 17 36 L37 35 L44 16 Q46 10 50 10 Z',
  '灯笼': 'M34 28 L66 28 L72 78 L28 78 Z M36 28 Q50 12 64 28 M24 78 L76 78 L76 88 L24 88 Z '
      'O50 12 6 M50 68 C36 60 46 52 49 40 C56 50 64 60 50 68 Z',
  '话筒': 'M50 8 Q66 8 66 24 L66 46 Q66 62 50 62 Q34 62 34 46 L34 24 Q34 8 50 8 Z '
      'M22 44 Q22 74 50 74 Q78 74 78 44 M50 74 L50 92 M34 92 L66 92 '
      'M34 26 L46 26 M34 36 L46 36 M34 46 L46 46',
  '倒挂的蝙蝠': 'M10 10 Q50 4 90 12 M43 9 L43 22 M57 9 L57 22 '
      'M50 20 C28 22 26 52 36 68 C32 74 32 82 35 90 L43 82 Q50 86 57 82 L65 90 '
      'C68 82 68 74 64 68 C74 52 72 22 50 20 Z M50 22 Q46 48 36 68 M50 22 Q54 48 64 68 '
      'M41 73 Q44 77 47 73 M53 73 Q56 77 59 73',
  '盾牌': 'M50 8 Q66 20 88 22 C88 56 78 80 50 92 C22 80 12 56 12 22 Q34 20 50 8 Z '
      'M32 50 L45 63 L69 37',
  '云': 'M28 72 C4 72 4 44 26 45 C26 20 60 16 65 38 C92 34 96 72 72 72 Z '
      'M34 82 L30 92 M52 82 L48 92 M70 82 L66 92',
  '樱桃': 'O30 72 17 O71 66 17 M32 56 Q40 28 62 12 Q66 30 69 49 M62 12 Q80 4 92 20 '
      'Q76 30 62 12 M20 70 Q21 63 27 61',
  '雨伞': 'M50 14 C22 14 6 34 6 54 Q17 44 28 54 Q39 44 50 54 Q61 44 72 54 Q83 44 94 54 '
      'C94 34 78 14 50 14 Z M50 14 L50 6 M50 52 L50 82 Q50 92 41 92 Q33 92 33 84 '
      'M50 14 Q30 28 28 54 M50 14 Q70 28 72 54',
  '指纹': 'M18 68 C12 30 32 10 52 10 C76 10 86 32 82 64 M31 82 C22 50 30 27 52 27 '
      'C70 27 72 50 67 84 M48 90 C40 66 42 44 52 44 C60 44 58 66 55 92',
  '星球': 'O50 50 25 M27 59 C2 74 4 88 34 77 C64 66 97 40 95 28 C93 19 80 23 71 34 '
      'O42 42 4 O56 58 3',
  '音符': 'O26 78 11 O72 68 11 M37 78 L37 24 L83 14 L83 68 M37 38 L83 28',
  '手机': 'M32 6 L68 6 Q76 6 76 14 L76 86 Q76 94 68 94 L32 94 Q24 94 24 86 L24 14 '
      'Q24 6 32 6 Z M43 14 L57 14 M42 86 L58 86 '
      'M50 64 C28 50 32 34 42 36 Q49 38 50 44 Q51 38 58 36 C68 34 72 50 50 64 Z',
  '热茶': 'M16 38 L72 38 L67 80 Q66 88 58 88 L30 88 Q22 88 21 80 Z '
      'M71 48 C93 44 92 72 68 71 M34 28 Q28 22 34 16 Q40 10 34 4 '
      'M54 28 Q48 22 54 16 Q60 10 54 4',
  '铃铛': 'M50 14 C30 14 26 32 26 48 Q26 64 14 74 L86 74 Q74 64 74 48 C74 32 70 14 50 14 Z '
      'M40 74 Q42 87 50 87 Q58 87 60 74 M50 14 L50 6 M8 40 Q8 26 16 18 M92 40 Q92 26 84 18',
  '树叶': 'M16 88 Q40 60 78 18 M80 14 C38 12 14 36 30 72 C66 78 88 54 80 14 Z '
      'M42 58 L40 40 M54 45 L53 28 M46 54 L64 55',
  '礼物': 'M14 40 L86 40 L86 54 L14 54 Z M20 54 L20 90 L80 90 L80 54 M50 40 L50 90 '
      'M50 40 C18 38 24 8 40 16 C48 20 50 32 50 40 C50 32 52 20 60 16 C76 8 82 38 50 40',
  '望远镜': 'M10 56 L62 28 L72 48 L20 74 Z M62 24 L78 16 L90 42 L75 50 Z '
      'M44 62 L34 92 M50 59 L64 92',
  '山洞': 'M6 86 Q10 50 26 40 Q34 14 52 16 Q72 12 78 38 Q92 52 94 86 Z '
      'M30 86 Q28 50 50 48 Q72 50 70 86 M42 50 L45 60 L49 49 M56 49 L59 58 L62 53',
};
