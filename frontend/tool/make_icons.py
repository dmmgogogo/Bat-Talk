"""生成底栏用的圆润聊天气泡图标字体 assets/fonts/BatIcons.ttf。

图形是自己画的：24×24 网格，y 向下。需要 fontTools 和 shapely：
    python tool/make_icons.py
"""
import math
import os

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from shapely.geometry import Point, Polygon
from shapely.affinity import scale, translate

EM = 1200


def ellipse(cx, cy, rx, ry):
    return translate(scale(Point(0, 0).buffer(1, 48), rx, ry), cx, cy)


def curve(a, c, b, n=16):
    return [((1 - t) ** 2 * a[0] + 2 * t * (1 - t) * c[0] + t * t * b[0],
             (1 - t) ** 2 * a[1] + 2 * t * (1 - t) * c[1] + t * t * b[1])
            for t in (i / n for i in range(n + 1))]


def bubble(cx, cy, rx, ry, side):
    """圆气泡加一条短尾巴，side 为 -1 时尾巴在左下，1 时在右下。"""
    def at(deg, k=1.0):
        t = math.radians(deg)
        return cx + side * rx * k * math.cos(t), cy + ry * k * math.sin(t)

    # 两条边都顺着椭圆的切线出去，接缝处不起棱
    outer, inner, tip = at(36), at(76), at(54, 1.36)
    tail = Polygon([(cx, cy)] + curve(outer, at(46, 1.06), tip)
                   + curve(tip, at(64, 1.14), inner))
    shape = ellipse(cx, cy, rx, ry).union(tail.buffer(0))
    r = rx * 0.07
    shape = shape.buffer(2 * r, 32).buffer(-2 * r, 32)  # 填平接缝
    return shape.buffer(-r, 32).buffer(r, 32)  # 磨圆尾巴尖


def pair():
    front = bubble(8.9, 9.0, 7.7, 6.8, -1)
    back = bubble(15.6, 13.6, 7.2, 6.4, 1)
    rest = back.difference(front.buffer(1.15, 48))
    if rest.geom_type != 'Polygon':
        rest = max(rest.geoms, key=lambda g: g.area)
    return [front, rest.buffer(-0.3, 32).buffer(0.3, 32)]


def glyph(shapes):
    pen = TTGlyphPen(None)
    k = EM / 24
    for s in shapes:
        pts = list(s.simplify(0.008).exterior.coords)[:-1]
        area = sum(a[0] * b[1] - b[0] * a[1] for a, b in zip(pts, pts[1:] + pts[:1]))
        if area < 0:
            pts.reverse()  # 翻转 y 之后外轮廓为顺时针
        pts = [(round(x * k), round(EM - y * k)) for x, y in pts]
        pen.moveTo(pts[0])
        for p in pts[1:]:
            pen.lineTo(p)
        pen.closePath()
    return pen.glyph()


names = {0xE000: ('chats', pair()), 0xE001: ('chat', [bubble(12, 11.2, 9.6, 8.5, -1)])}
fb = FontBuilder(EM, isTTF=True)
order = ['.notdef'] + [n for n, _ in names.values()]
fb.setupGlyphOrder(order)
fb.setupCharacterMap({c: n for c, (n, _) in names.items()})
glyphs = {'.notdef': TTGlyphPen(None).glyph()}
glyphs.update({n: glyph(s) for n, s in names.values()})
fb.setupGlyf(glyphs)
fb.setupHorizontalMetrics({n: (EM, getattr(fb.font['glyf'][n], 'xMin', 0)) for n in order})
fb.setupHorizontalHeader(ascent=EM, descent=0)
fb.setupNameTable({'familyName': 'BatIcons', 'styleName': 'Regular'})
fb.setupOS2(sTypoAscender=EM, sTypoDescender=0, usWinAscent=EM, usWinDescent=0)
fb.setupPost()
fb.font['head'].created = fb.font['head'].modified = 0
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'assets', 'fonts', 'BatIcons.ttf')
fb.save(out)
print(os.path.getsize(out))
