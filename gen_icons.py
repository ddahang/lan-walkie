#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从用户提供的透明 PNG 生成 Android 图标。

关键：Android 自适应图标有安全区（画布中心约 66% 直径），
foreground 必须把图案缩到安全区内居中，否则圆形遮罩会裁掉图案边缘。
"""
import os
from PIL import Image

ROOT = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(ROOT, "对讲机图标.png")
RES = os.path.join(ROOT, "android", "app", "src", "main", "res")

DENSITIES = [("mdpi", 48), ("hdpi", 72), ("xhdpi", 96), ("xxhdpi", 144), ("xxxhdpi", 192)]
FG_DENSITIES = [("mdpi", 108), ("hdpi", 162), ("xhdpi", 216), ("xxhdpi", 324), ("xxxhdpi", 432)]
ICO_PATH = os.path.join(ROOT, "walkie.ico")
ICO_SIZES = [16, 32, 48, 64, 128, 256]


def make_scaled(src, size, ratio):
    """整图等比缩放到画布 ratio 比例，居中放在透明画布上。"""
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    target = int(size * ratio)
    w, h = src.size
    scale = min(target / w, target / h)
    nw, nh = max(1, int(w * scale)), max(1, int(h * scale))
    resized = src.resize((nw, nh), Image.LANCZOS)
    canvas.paste(resized, ((size - nw) // 2, (size - nh) // 2))
    return canvas


def main():
    src = Image.open(SRC).convert("RGBA")
    print("source:", SRC, src.size)
    for d, size in DENSITIES:
        folder = os.path.join(RES, "mipmap-" + d)
        os.makedirs(folder, exist_ok=True)
        # 桌面图标：缩到 78%（方形画布留边，避免被 launcher 圆角裁到）
        make_scaled(src, size, 0.78).save(os.path.join(folder, "ic_launcher.png"))
        print("  launcher", d, size)
    for d, size in FG_DENSITIES:
        folder = os.path.join(RES, "mipmap-" + d)
        os.makedirs(folder, exist_ok=True)
        # 自适应前景：缩到 60%（落在圆形遮罩安全区内，保证图案完整不被裁）
        make_scaled(src, size, 0.60).save(os.path.join(folder, "ic_launcher_foreground.png"))
        print("  foreground", d, size)
    # PC ICO：透明底整图等比铺满（Windows 无安全区裁切，保持图案完整）
    base = src.resize((256, 256), Image.LANCZOS)
    base.save(ICO_PATH, format="ICO", sizes=[(s, s) for s in ICO_SIZES])
    print("  ico", ICO_PATH, ICO_SIZES)
    print("DONE")


if __name__ == "__main__":
    main()
