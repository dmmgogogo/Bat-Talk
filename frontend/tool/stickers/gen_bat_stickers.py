#!/usr/bin/env python3
"""生成「蝙蝠」贴纸组。

每张贴纸 = 同一个蝙蝠角色 + 不同的姿势 / 表情 / 道具，外围一圈白边 + 淡投影（贴纸感）。
先拼出 512x512 的 SVG，再用 rsvg-convert 转 PNG、cwebp 转 WebP，输出到
frontend/assets/stickers/bat/<id>.webp。

依赖：rsvg-convert、cwebp（brew install librsvg webp）。
用法：
  python3 tool/stickers/gen_bat_stickers.py            # 生成全部贴纸
  python3 tool/stickers/gen_bat_stickers.py --sheet x.png  # 另外输出一张总览图，方便目测
"""

import argparse
import math
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT_DIR = os.path.normpath(os.path.join(HERE, '..', '..', 'assets', 'stickers', 'bat'))

# ---------- 配色 ----------
BODY_TOP = '#5A4BB0'
BODY_BOTTOM = '#2F2668'
WING = '#4B3E96'
WING_DARK = '#2A2158'
EAR_INNER = '#F49AB8'
INK = '#1B1533'
CHEEK = '#FF7FA8'
WHITE = '#FFFFFF'
BLUE = '#3FA7FF'
TEAR = '#6EC6FF'
GOLD = '#FFC93C'
RED = '#FF4D5E'
GREEN = '#34C759'

BORDER = 26  # 白边总宽（两侧各一半）


# ---------- 极简 SVG 树：同一组形状既能画彩色，也能画成白边 / 投影的剪影 ----------
class El:
    def __init__(self, tag, attrs=None, children=None, outer=False):
        self.tag = tag
        self.attrs = attrs or {}
        self.children = children or []
        self.outer = outer  # 是否属于外轮廓（参与白边和投影）

    def has_outer(self):
        return self.outer or any(c.has_outer() for c in self.children)

    def render(self, mode='color', sil_color=WHITE):
        if mode == 'sil' and not self.has_outer():
            return ''
        attrs = dict(self.attrs)
        if mode == 'sil' and self.tag != 'g':
            for k in ('fill', 'stroke', 'opacity', 'fill-opacity', 'stroke-opacity'):
                attrs.pop(k, None)
            width = float(self.attrs.get('stroke-width', 0)) if self.attrs.get('stroke') else 0
            if self.attrs.get('fill') == 'none':
                attrs['fill'] = 'none'
            else:
                attrs['fill'] = sil_color
            attrs['stroke'] = sil_color
            attrs['stroke-width'] = f'{width + BORDER:g}'
            attrs['stroke-linejoin'] = 'round'
            attrs['stroke-linecap'] = 'round'
        a = ' '.join(f'{k}="{v}"' for k, v in attrs.items())
        if self.tag == 'g':
            inner = ''.join(c.render(mode, sil_color) for c in self.children)
            return f'<g {a}>{inner}</g>'
        return f'<{self.tag} {a}/>'


def path(d, outer=False, **kw):
    attrs = {'d': d}
    attrs.update({k.replace('_', '-'): v for k, v in kw.items()})
    return El('path', attrs, outer=outer)


def circle(cx, cy, r, outer=False, **kw):
    attrs = {'cx': cx, 'cy': cy, 'r': r}
    attrs.update({k.replace('_', '-'): v for k, v in kw.items()})
    return El('circle', attrs, outer=outer)


def ellipse(cx, cy, rx, ry, outer=False, **kw):
    attrs = {'cx': cx, 'cy': cy, 'rx': rx, 'ry': ry}
    attrs.update({k.replace('_', '-'): v for k, v in kw.items()})
    return El('ellipse', attrs, outer=outer)


def g(children, transform=None, outer=False, **kw):
    attrs = {}
    if transform:
        attrs['transform'] = transform
    attrs.update({k.replace('_', '-'): v for k, v in kw.items()})
    return El('g', attrs, children, outer=outer)


def stroke(d, color=INK, width=6, outer=False, **kw):
    return path(d, outer=outer, fill='none', stroke=color, stroke_width=width,
                stroke_linecap='round', stroke_linejoin='round', **kw)


MIRROR = 'translate(512,0) scale(-1,1)'


def mirrored(make):
    """左右对称的部件：make() 画左边，再镜像一份到右边。"""
    return [make(), g([make()], MIRROR)]


# ---------- 角色部件 ----------
SHOULDER = (172, 276)


def wing_left():
    membrane = path(
        'M 172 236 C 142 212 112 194 84 194 C 56 194 34 214 18 252 '
        'Q 46 256 54 294 Q 76 276 98 302 Q 120 288 140 320 Q 156 306 176 316 Z',
        outer=True, fill=WING)
    bones = [
        stroke('M 86 200 L 56 288', WING_DARK, 5, opacity='.55'),
        stroke('M 86 200 L 98 296', WING_DARK, 5, opacity='.55'),
        stroke('M 86 200 Q 120 214 140 314', WING_DARK, 5, opacity='.55'),
    ]
    thumb = path('M 80 198 Q 72 180 88 172 Q 86 186 92 196 Z', outer=True, fill=WING_DARK)
    return g([membrane, *bones, thumb])


def wings(left_angle=0, right_angle=0):
    """两侧翅膀；角度为正 = 抬起。"""
    sx, sy = SHOULDER
    left = g([wing_left()], f'rotate({left_angle} {sx} {sy})')
    right = g([g([wing_left()], f'rotate({right_angle} {sx} {sy})')], MIRROR)
    return [left, right]


def ears():
    def one():
        return g([
            path('M 178 226 Q 160 166 158 116 Q 198 140 232 192 Z', outer=True, fill=BODY_TOP),
            path('M 184 212 Q 174 172 172 142 Q 196 160 218 194 Z', fill=EAR_INNER),
        ])
    return mirrored(one)


def body():
    return [
        ellipse(256, 284, 114, 106, outer=True, fill='url(#body)'),
        ellipse(236, 214, 52, 22, fill=WHITE, opacity='.10'),
        ellipse(256, 354, 54, 28, fill=WHITE, opacity='.07'),
    ]


def feet():
    return [
        ellipse(228, 388, 16, 9, outer=True, fill=WING_DARK),
        ellipse(284, 388, 16, 9, outer=True, fill=WING_DARK),
    ]


def cheeks(opacity='.55', rx=18, ry=11):
    return [
        ellipse(184, 306, rx, ry, fill=CHEEK, opacity=opacity),
        ellipse(328, 306, rx, ry, fill=CHEEK, opacity=opacity),
    ]


# ---------- 眼睛 ----------
EYE_L = (214, 264)
EYE_R = (298, 264)


def eye_open(c, look=(0, 0), rx=27, ry=31, pupil=16):
    x, y = c
    lx, ly = look
    px, py = x + 3 + lx, y + 5 + ly
    return [
        ellipse(x, y, rx, ry, fill=WHITE),
        circle(px, py, pupil, fill=INK),
        circle(px - pupil * 0.35, py - pupil * 0.5, max(3, pupil * 0.4), fill=WHITE),
        circle(px + pupil * 0.4, py + pupil * 0.4, max(1.5, pupil * 0.18), fill=WHITE),
    ]


def eyes_open(look=(0, 0), **kw):
    return eye_open(EYE_L, look, **kw) + eye_open(EYE_R, look, **kw)


def eye_happy(c):
    x, y = c
    return [stroke(f'M {x-20} {y+8} Q {x} {y-18} {x+20} {y+8}', INK, 7)]


def eyes_happy():
    return eye_happy(EYE_L) + eye_happy(EYE_R)


def eyes_sleep():
    out = []
    for x, y in (EYE_L, EYE_R):
        out.append(stroke(f'M {x-19} {y} Q {x} {y+16} {x+19} {y}', INK, 7))
    return out


def eyes_squeeze():
    """> < 用力闭眼（大哭 / 狂笑）。"""
    (lx, ly), (rx, ry) = EYE_L, EYE_R
    return [
        stroke(f'M {lx-16} {ly-14} L {lx+16} {ly} L {lx-16} {ly+14}', INK, 7),
        stroke(f'M {rx+16} {ry-14} L {rx-16} {ry} L {rx+16} {ry+14}', INK, 7),
    ]


def eyes_half(look=(0, 0)):
    out = []
    for x, y in (EYE_L, EYE_R):
        out += [
            path(f'M {x-27} {y} A 27 24 0 0 0 {x+27} {y} Z', fill=WHITE),
            circle(x + 2 + look[0], y + 10, 11, fill=INK),
            stroke(f'M {x-30} {y} L {x+30} {y}', INK, 7),
        ]
    return out


# ---------- 嘴 ----------
def fangs(y=318):
    return [
        path(f'M 246 {y} L 251 {y+11} L 256 {y+1} Z', fill=WHITE),
        path(f'M 258 {y+1} L 263 {y+11} L 268 {y} Z', fill=WHITE),
    ]


def mouth_smile():
    return [stroke('M 238 312 Q 256 330 274 312', INK, 6)] + fangs(318)


def mouth_open_smile():
    return [
        path('M 236 308 Q 256 312 276 308 Q 272 340 256 342 Q 240 340 236 308 Z', fill='#5A1E3A'),
        ellipse(256, 334, 10, 6, fill='#FF8FA3'),
        path('M 242 309 L 247 320 L 252 310 Z', fill=WHITE),
        path('M 260 310 L 265 320 L 270 309 Z', fill=WHITE),
    ]


def mouth_laugh():
    return [
        path('M 220 304 Q 256 312 292 304 Q 288 362 256 364 Q 224 362 220 304 Z', fill='#5A1E3A'),
        ellipse(256, 350, 20, 11, fill='#FF8FA3'),
        path('M 230 307 L 236 322 L 242 308 Z', fill=WHITE),
        path('M 270 308 L 276 322 L 282 307 Z', fill=WHITE),
    ]


def mouth_frown(open_=False):
    if open_:
        return [
            path('M 232 334 Q 256 304 280 334 Q 256 326 232 334 Z', fill='#5A1E3A'),
            path('M 244 322 L 248 332 L 252 320 Z', fill=WHITE),
            path('M 260 320 L 264 332 L 268 322 Z', fill=WHITE),
        ]
    return [stroke('M 238 328 Q 256 312 274 328', INK, 6)] + fangs(318)


def mouth_o(rx=12, ry=15, cx=256, cy=320):
    return [ellipse(cx, cy, rx, ry, fill='#5A1E3A')]


def mouth_flat():
    return [stroke('M 240 320 L 272 320', INK, 6)]


def mouth_wavy():
    return [stroke('M 236 318 Q 246 310 256 318 Q 266 326 276 318', INK, 6)]


# ---------- 眉毛 ----------
def brows_angry():
    return [
        stroke('M 182 222 L 236 242', INK, 9),
        stroke('M 330 222 L 276 242', INK, 9),
    ]


def brows_worried():
    return [
        stroke('M 190 236 L 232 224', INK, 7),
        stroke('M 322 236 L 280 224', INK, 7),
    ]


def brows_determined():
    return [
        stroke('M 194 228 L 232 236', INK, 7),
        stroke('M 318 228 L 280 236', INK, 7),
    ]


def shy_blush():
    out = cheeks('.95', 26, 15)
    for cx in (184, 328):
        out.append(stroke(f'M {cx - 12} 312 l 6 -10 M {cx - 1} 312 l 6 -10 M {cx + 10} 312 l 6 -10',
                          '#E0507A', 3.5, opacity='.8'))
    return out


def brow_raised_left():
    return [stroke('M 188 222 Q 212 202 238 216', INK, 7)]


# ---------- 道具 ----------
def heart(cx, cy, s, color=RED, outer=True):
    d = (f'M {cx} {cy + 0.9 * s:.1f} '
         f'C {cx - 1.5 * s:.1f} {cy - 0.1 * s:.1f} {cx - 0.85 * s:.1f} {cy - 1.15 * s:.1f} {cx} {cy - 0.42 * s:.1f} '
         f'C {cx + 0.85 * s:.1f} {cy - 1.15 * s:.1f} {cx + 1.5 * s:.1f} {cy - 0.1 * s:.1f} {cx} {cy + 0.9 * s:.1f} Z')
    return [path(d, outer=outer, fill=color),
            ellipse(cx - 0.55 * s, cy - 0.45 * s, 0.18 * s, 0.12 * s, fill=WHITE, opacity='.55',
                    transform=f'rotate(-35 {cx - 0.55 * s:.1f} {cy - 0.45 * s:.1f})')]


def sparkle(cx, cy, s, color=GOLD):
    d = (f'M {cx} {cy - s} Q {cx} {cy} {cx + s} {cy} Q {cx} {cy} {cx} {cy + s} '
         f'Q {cx} {cy} {cx - s} {cy} Q {cx} {cy} {cx} {cy - s} Z')
    return [path(d, outer=True, fill=color)]


def drop(cx, cy, s, color=TEAR, outer=True):
    d = (f'M {cx} {cy - s} C {cx + 0.75 * s:.1f} {cy - 0.1 * s:.1f} {cx + 0.75 * s:.1f} {cy + 0.8 * s:.1f} {cx} {cy + 0.8 * s:.1f} '
         f'C {cx - 0.75 * s:.1f} {cy + 0.8 * s:.1f} {cx - 0.75 * s:.1f} {cy - 0.1 * s:.1f} {cx} {cy - s} Z')
    return [path(d, outer=outer, fill=color),
            ellipse(cx - 0.25 * s, cy + 0.25 * s, 0.14 * s, 0.22 * s, fill=WHITE, opacity='.6')]


def question_mark(x=388, y=96):
    return [
        stroke(f'M {x - 30} {y + 36} C {x - 30} {y - 4} {x + 34} {y - 4} {x + 34} {y + 36} '
               f'C {x + 34} {y + 64} {x} {y + 64} {x} {y + 96}', BLUE, 20, outer=True),
        circle(x, y + 128, 12, outer=True, fill=BLUE),
    ]


def check_badge(cx=392, cy=150, r=44):
    return [
        circle(cx, cy, r, outer=True, fill=GREEN),
        stroke(f'M {cx - 21} {cy + 1} L {cx - 5} {cy + 18} L {cx + 22} {cy - 16}', WHITE, 12),
    ]


def anger_mark(cx=392, cy=140):
    out = []
    for sx, sy in ((-1, -1), (1, -1), (1, 1), (-1, 1)):
        out.append(stroke(
            f'M {cx + sx * 9} {cy + sy * 32} Q {cx + sx * 9} {cy + sy * 9} {cx + sx * 32} {cy + sy * 9}',
            RED, 13, outer=True))
    return out


def zzz(x=360, y=170):
    out = []
    for i, s in enumerate((26, 34, 44)):
        ox, oy = x + i * 34, y - i * 40
        out.append(stroke(f'M {ox} {oy} h {s} l {-s} {s} h {s}', '#8FA2FF', 9, outer=True))
    return out


def moon(cx=104, cy=118, r=40):
    d = (f'M {cx} {cy - r} A {r} {r} 0 1 0 {cx + 0.9 * r:.1f} {cy + 0.45 * r:.1f} '
         f'A {r * 0.82:.1f} {r * 0.82:.1f} 0 1 1 {cx} {cy - r} Z')
    return [path(d, outer=True, fill=GOLD)]


def sonar(cx=318, cy=210, radii=(56, 92, 128), a0=-75, a1=-15):
    out = []
    for i, r in enumerate(radii):
        x0, y0 = cx + r * math.cos(math.radians(a0)), cy + r * math.sin(math.radians(a0))
        x1, y1 = cx + r * math.cos(math.radians(a1)), cy + r * math.sin(math.radians(a1))
        out.append(stroke(f'M {x0:.1f} {y0:.1f} A {r} {r} 0 0 1 {x1:.1f} {y1:.1f}', BLUE, 14,
                          outer=True, opacity=f'{1 - i * 0.22:.2f}'))
    return out


def motion_lines(x=438, y=150):
    return [
        stroke(f'M {x} {y} Q {x + 22} {y + 24} {x + 16} {y + 54}', INK, 7, outer=True),
        stroke(f'M {x + 26} {y - 16} Q {x + 52} {y + 16} {x + 46} {y + 50}', INK, 7, outer=True),
    ]


def thumbs_up(x=388, y=128):
    """竖大拇指的小拳头（金色），x/y 为拳头左上角。"""
    return [
        path(f'M {x + 6} {y + 8} Q {x + 4} {y - 34} {x + 22} {y - 46} Q {x + 34} {y - 50} {x + 34} {y - 34} '
             f'L {x + 30} {y + 4} Z', outer=True, fill=GOLD),
        El('rect', {'x': x, 'y': y, 'width': 62, 'height': 58, 'rx': 16, 'fill': GOLD}, outer=True),
        stroke(f'M {x + 26} {y + 16} h 30 M {x + 26} {y + 31} h 30 M {x + 26} {y + 46} h 28', '#D99A1E', 5),
        El('rect', {'x': x - 18, 'y': y + 2, 'width': 22, 'height': 56, 'rx': 6, 'fill': BLUE}, outer=True),
    ]


def mini_wing(transform):
    """胸前的小翅膀（抱东西 / 合十 / 捂脸）。"""
    return g([
        path('M 0 0 C -8 -28 8 -52 38 -58 Q 38 -40 54 -32 Q 46 -16 58 -2 Q 36 -2 26 14 Z',
             outer=True, fill='#6B5CC8', stroke=WING_DARK, stroke_width=4),
        stroke('M 8 2 L 36 -50', WING_DARK, 4, opacity='.55'),
        stroke('M 8 2 L 50 -30', WING_DARK, 4, opacity='.55'),
    ], transform)


def branch():
    return [
        stroke('M 40 94 Q 256 74 472 98', '#8B5A3C', 22, outer=True),
        ellipse(96, 80, 22, 11, outer=True, fill='#58B368', transform='rotate(-25 96 80)'),
        ellipse(420, 82, 22, 11, outer=True, fill='#58B368', transform='rotate(20 420 82)'),
    ]


def head_tint(gradient):
    """从头顶往下渐隐的一层颜色，裁剪在身体轮廓里。"""
    return El('rect', {'x': 130, 'y': 170, 'width': 252, 'height': 150,
                       'fill': f'url(#{gradient})', 'clip-path': 'url(#bodyclip)'})


def red_flush():
    return [head_tint('flush')]


def blue_shade():
    return [
        head_tint('shade'),
        stroke('M 232 196 L 232 218 M 256 192 L 256 218 M 280 196 L 280 218', '#22307A', 6, opacity='.7'),
    ]


# ---------- 组装 ----------
def character(wing_l=0, wing_r=0, face=(), front=(), behind=(), transform=None):
    parts = [*wings(wing_l, wing_r), *ears(), *feet(), *body(), *face, *front]
    char = g(parts, transform)
    return [*behind, char]


def sticker_svg(elements):
    defs = (f'<defs><linearGradient id="body" x1="0" y1="0" x2="0" y2="1">'
            f'<stop offset="0" stop-color="{BODY_TOP}"/><stop offset="1" stop-color="{BODY_BOTTOM}"/>'
            f'</linearGradient>'
            f'<linearGradient id="flush" x1="0" y1="0" x2="0" y2="1">'
            f'<stop offset="0" stop-color="{RED}" stop-opacity=".75"/><stop offset="1" stop-color="{RED}" stop-opacity="0"/>'
            f'</linearGradient>'
            f'<linearGradient id="shade" x1="0" y1="0" x2="0" y2="1">'
            f'<stop offset="0" stop-color="#4F7BFF" stop-opacity=".8"/><stop offset="1" stop-color="#4F7BFF" stop-opacity="0"/>'
            f'</linearGradient>'
            f'<clipPath id="bodyclip"><ellipse cx="256" cy="284" rx="114" ry="106"/></clipPath></defs>')
    root = g(elements)
    shadow = root.render('sil', '#000000')
    outline = root.render('sil', WHITE)
    color = root.render('color')
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">{defs}'
            f'<g transform="translate(0 9)" opacity=".16">{shadow}</g>{outline}{color}</svg>')


def stickers():
    face_default = cheeks() + eyes_open() + mouth_smile()
    return {
        'hi': character(0, 62, cheeks() + eyes_open() + mouth_open_smile(),
                        behind=motion_lines()),
        'ok': character(0, 0, cheeks() + eye_open(EYE_L) + eye_happy(EYE_R) + mouth_smile(),
                        behind=check_badge()),
        'like': character(0, 48, cheeks() + eye_open(EYE_L) + eye_happy(EYE_R) + mouth_open_smile(),
                          front=thumbs_up(382, 158)),
        'love': character(-18, -18, cheeks('.8') + eyes_happy() + mouth_smile(),
                          front=heart(256, 364, 54) + [mini_wing('translate(170 404) rotate(4) scale(.9)'),
                                                       g([mini_wing('translate(170 404) rotate(4) scale(.9)')], MIRROR)],
                          behind=heart(408, 140, 26) + heart(110, 160, 18)),
        'laugh': character(34, 34, cheeks('.7') + eyes_squeeze() + mouth_laugh()
                           + drop(176, 254, 14, outer=False) + drop(336, 254, 14, outer=False)),
        'cry': character(-30, -30, brows_worried() + eyes_squeeze() + mouth_frown(open_=True)
                         + [path('M 194 278 Q 186 330 178 388 L 204 388 Q 208 332 212 280 Z', fill=TEAR, opacity='.9'),
                            path('M 318 278 Q 326 330 334 388 L 308 388 Q 304 332 300 280 Z', fill=TEAR, opacity='.9')]),
        'angry': character(16, 16, red_flush() + eyes_open(pupil=12) + brows_angry() + mouth_frown(),
                           behind=anger_mark()),
        'shock': character(44, 44, blue_shade() + eyes_open(rx=32, ry=36, pupil=8) + mouth_o(14, 20, cy=326),
                           behind=drop(396, 220, 26)),
        'what': character(0, 0, cheeks() + eyes_open(look=(6, -8)) + brow_raised_left() + mouth_o(9, 9, 266, 322),
                          behind=question_mark()),
        'shy': character(-14, -14, shy_blush() + eyes_open(look=(0, 9), pupil=15) + mouth_wavy(),
                         behind=heart(404, 150, 22) + heart(112, 170, 16)),
        'night': character(-26, -26, cheeks('.4') + eyes_sleep() + [stroke('M 248 316 Q 256 322 264 316', INK, 5)],
                           behind=zzz() + moon()),
        'hang': [*branch(), *character(-8, -8, cheeks() + eyes_happy() + mouth_smile(),
                                       transform='rotate(180 256 256) translate(0 20)')],
        'ping': character(0, 0, cheeks() + eyes_open(look=(7, -4)) + mouth_o(9, 10, 262, 322),
                          behind=sonar()),
        'thanks': character(-24, -24, cheeks('.7') + eyes_happy() + mouth_smile(),
                            front=[mini_wing('translate(204 394) rotate(-4)'),
                                   g([mini_wing('translate(204 394) rotate(-4)')], MIRROR)],
                            behind=sparkle(404, 150, 30) + sparkle(112, 168, 22) + sparkle(430, 236, 16),
                            transform='rotate(-6 256 400)'),
        'cheer': character(58, 58, cheeks('.7') + brows_determined() + eyes_open(pupil=14) + mouth_laugh(),
                           behind=sparkle(256, 60, 30) + sparkle(84, 110, 22) + sparkle(430, 110, 22)),
        'speechless': character(-12, -12, eyes_half() + mouth_flat(),
                                front=drop(354, 236, 20, outer=False),
                                behind=[circle(398 + i * 28, 150, 9, outer=True, fill=INK) for i in range(3)]),
    }


def build(sheet=None):
    os.makedirs(OUT_DIR, exist_ok=True)
    items = stickers()
    with tempfile.TemporaryDirectory() as tmp:
        for name, elements in items.items():
            svg = os.path.join(tmp, f'{name}.svg')
            png = os.path.join(tmp, f'{name}.png')
            with open(svg, 'w') as f:
                f.write(sticker_svg(elements))
            subprocess.run(['rsvg-convert', '-w', '512', '-h', '512', '-o', png, svg], check=True)
            subprocess.run(['cwebp', '-quiet', '-q', '92', '-alpha_q', '100', '-m', '6', png,
                            '-o', os.path.join(OUT_DIR, f'{name}.webp')], check=True)
        if sheet:
            cols = 4
            rows = math.ceil(len(items) / cols)
            cells = []
            for i, (name, elements) in enumerate(items.items()):
                x, y = (i % cols) * 256, (i // cols) * 256
                inner = sticker_svg(elements)
                inner = inner.replace('width="512" height="512"', f'x="{x}" y="{y}" width="256" height="256"')
                cells.append(inner)
            sheet_svg = os.path.join(tmp, 'sheet.svg')
            with open(sheet_svg, 'w') as f:
                f.write(f'<svg xmlns="http://www.w3.org/2000/svg" width="{cols * 256}" height="{rows * 256}">'
                        f'<rect width="100%" height="100%" fill="#DCE6EE"/>{"".join(cells)}</svg>')
            subprocess.run(['rsvg-convert', '-o', sheet, sheet_svg], check=True)
    print(f'生成 {len(items)} 张贴纸 → {OUT_DIR}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--sheet', help='另外输出一张总览 PNG')
    args = parser.parse_args()
    build(args.sheet)
    sys.exit(0)
