#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""局域网对讲机 APP 图标生成器（纯标准库，无第三方依赖）。

生成内容：
  - mipmap-*/(ic_launcher.png)            传统桌面图标（深蓝圆角底 + 青色对讲机）
  - mipmap-*/(ic_launcher_foreground.png) Android 8+ 自适应图标前景（透明底主体）
"""
import os
import struct
import zlib

ROOT = os.path.dirname(os.path.abspath(__file__))
RES = os.path.join(ROOT, "app", "src", "main", "res")

SS = 4                 # 超采样倍数（抗锯齿）
S = 512 * SS           # 逻辑渲染分辨率 2048


def rgb(h):
    h = h.lstrip('#')
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


C_BG = rgb('111C33')        # 深蓝黑背景
C_BG_EDGE = rgb('20465A')   # 背景描边
C_ANT = rgb('94A3B8')       # 天线
C_ANT_CAP = rgb('CBD5E1')   # 天线帽
C_BODY_T = rgb('00E5C8')    # 机身渐变上
C_BODY_B = rgb('009FB5')    # 机身渐变下
C_OUTLINE = rgb('083F4A')   # 机身描边
C_DARK = rgb('0A5F68')      # 机身细节
C_PTT = rgb('FF8A3D')       # 橙色 PTT 按键
C_SIGNAL = rgb('00E0C6')    # 信号波纹


def in_rr(x, y, x0, y0, x1, y1, r):
    if x < x0 or x > x1 or y < y0 or y > y1:
        return False
    cx = min(max(x, x0 + r), x1 - r)
    cy = min(max(y, y0 + r), y1 - r)
    dx, dy = x - cx, y - cy
    return dx * dx + dy * dy <= r * r


class Canvas:
    def __init__(self):
        self.w = self.h = S
        self.px = bytearray(S * S * 4)

    def set(self, x, y, c):
        if 0 <= x < S and 0 <= y < S:
            i = (y * S + x) * 4
            self.px[i], self.px[i + 1], self.px[i + 2], self.px[i + 3] = c[0], c[1], c[2], 255

    def rr(self, x0, y0, x1, y1, r, c, grad=None):
        x0, y0, x1, y1, r = int(x0), int(y0), int(x1), int(y1), max(1, int(r))
        for y in range(max(0, y0), min(S, y1 + 1)):
            col = c
            if grad:
                t = (y - y0) / max(1, y1 - y0)
                col = tuple(int(grad[0][i] + (grad[1][i] - grad[0][i]) * t) for i in range(3))
            row = y * S
            for x in range(max(0, x0), min(S, x1 + 1)):
                if in_rr(x, y, x0, y0, x1, y1, r):
                    i = (row + x) * 4
                    self.px[i], self.px[i + 1], self.px[i + 2], self.px[i + 3] = col[0], col[1], col[2], 255

    def circle(self, cx, cy, r, c):
        cx, cy, r = int(cx), int(cy), int(r)
        rr = r * r
        for y in range(max(0, cy - r), min(S, cy + r + 1)):
            for x in range(max(0, cx - r), min(S, cx + r + 1)):
                if (x - cx) ** 2 + (y - cy) ** 2 <= rr:
                    self.set(x, y, c)

    def line(self, x0, y0, x1, y1, w, c):
        r = w / 2.0
        dx, dy = x1 - x0, y1 - y0
        L2 = dx * dx + dy * dy
        for y in range(int(min(y0, y1) - r - 1), int(max(y0, y1) + r + 2)):
            for x in range(int(min(x0, x1) - r - 1), int(max(x0, x1) + r + 2)):
                t = 0.0 if L2 == 0 else max(0.0, min(1.0, ((x - x0) * dx + (y - y0) * dy) / L2))
                px, py = x0 + t * dx, y0 + t * dy
                if (x - px) ** 2 + (y - py) ** 2 <= r * r:
                    self.set(x, y, c)


def draw(cv, scale=1.0, with_bg=True):
    def p(v):
        return S * 0.5 + (v - 0.5) * S * scale

    def u(v):
        return max(1, int(v * S * scale))

    if with_bg:
        cv.rr(0, 0, S - 1, S - 1, u(0.22), C_BG)
        cv.rr(u(0.045), u(0.045), S - u(0.045), S - u(0.045), u(0.19), C_BG_EDGE)
        cv.rr(u(0.072), u(0.072), S - u(0.072), S - u(0.072), u(0.17), C_BG)
        # 信号波纹（两侧斜线近似弧线）
        cv.line(p(0.17), p(0.40), p(0.26), p(0.31), u(0.022), C_SIGNAL)
        cv.line(p(0.83), p(0.40), p(0.74), p(0.31), u(0.022), C_SIGNAL)
        cv.line(p(0.12), p(0.47), p(0.26), p(0.33), u(0.018), C_SIGNAL)
        cv.line(p(0.88), p(0.47), p(0.74), p(0.33), u(0.018), C_SIGNAL)

    # 天线
    cv.rr(p(0.455), p(0.13), p(0.545), p(0.35), u(0.018), C_ANT)
    cv.rr(p(0.44), p(0.105), p(0.56), p(0.16), u(0.018), C_ANT_CAP)
    # 机身：轮廓 + 渐变主体
    cv.rr(p(0.235), p(0.325), p(0.765), p(0.865), u(0.105), C_OUTLINE)
    cv.rr(p(0.25), p(0.34), p(0.75), p(0.85), u(0.095), C_BODY_T, (C_BODY_T, C_BODY_B))
    # 顶部状态条
    cv.rr(p(0.31), p(0.385), p(0.69), p(0.415), u(0.012), C_DARK)
    # 扬声器格栅
    for yy in (0.49, 0.56, 0.63):
        cv.rr(p(0.31), p(yy), p(0.45), p(yy + 0.028), u(0.013), C_DARK)
    # 橙色 PTT 按键
    cv.rr(p(0.565), p(0.44), p(0.70), p(0.57), u(0.028), C_PTT)
    # 麦克风孔
    for xx in (0.36, 0.50, 0.64):
        cv.circle(p(xx), p(0.755), u(0.018), C_DARK)


def downsample(cv, size):
    out = bytearray(size * size * 4)
    f = SS * SS
    src = cv.px
    for oy in range(size):
        sy = oy * SS
        for ox in range(size):
            sx = ox * SS
            r = g = b = a = 0
            for dy in range(SS):
                base = ((sy + dy) * S + sx) * 4
                for dx in range(SS):
                    i = base + dx * 4
                    al = src[i + 3]
                    if al:
                        r += src[i] * al
                        g += src[i + 1] * al
                        b += src[i + 2] * al
                        a += al
            o = (oy * size + ox) * 4
            if a:
                out[o] = r // a
                out[o + 1] = g // a
                out[o + 2] = b // a
            out[o + 3] = a // f
    return out


def write_png(path, size, pixels):
    raw = bytearray()
    stride = size * 4
    for y in range(size):
        raw.append(0)
        raw.extend(pixels[y * stride:(y + 1) * stride])

    def chunk(t, d):
        return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)

    png = b'\x89PNG\r\n\x1a\n'
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', size, size, 8, 6, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(bytes(raw), 9))
    png += chunk(b'IEND', b'')
    with open(path, 'wb') as fp:
        fp.write(png)


def main():
    print('rendering legacy icon...')
    legacy = Canvas()
    draw(legacy, 1.0, True)
    print('rendering adaptive foreground...')
    fg = Canvas()
    draw(fg, 0.68, False)

    legacy_sizes = {'mdpi': 48, 'hdpi': 72, 'xhdpi': 96, 'xxhdpi': 144, 'xxxhdpi': 192}
    fg_sizes = {'mdpi': 108, 'hdpi': 162, 'xhdpi': 216, 'xxhdpi': 324, 'xxxhdpi': 432}
    for d, sz in legacy_sizes.items():
        folder = os.path.join(RES, 'mipmap-' + d)
        os.makedirs(folder, exist_ok=True)
        write_png(os.path.join(folder, 'ic_launcher.png'), sz, downsample(legacy, sz))
        print('  launcher', d, sz)
    for d, sz in fg_sizes.items():
        folder = os.path.join(RES, 'mipmap-' + d)
        os.makedirs(folder, exist_ok=True)
        write_png(os.path.join(folder, 'ic_launcher_foreground.png'), sz, downsample(fg, sz))
        print('  foreground', d, sz)
    print('DONE')


if __name__ == '__main__':
    main()
