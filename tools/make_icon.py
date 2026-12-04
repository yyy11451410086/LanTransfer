#!/usr/bin/env python3
"""生成 App 图标：一个圆角底板上「两台设备 + 双向箭头」的图案，输出 iconset + .icns。"""
import math
import os
import subprocess
import sys

from PIL import Image, ImageDraw

ACCENT = (56, 130, 250)
DARK = (30, 90, 200)
WHITE = (255, 255, 255)


def rounded_mask(size, radius, inset):
    m = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(m)
    d.rounded_rectangle([inset, inset, size - inset, size - inset], radius=radius, fill=255)
    return m


def make_icon(size):
    S = size * 4  # 超采样后缩小，边缘更平滑
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))

    # 背景：蓝色圆角方块 + 轻微渐变
    bg = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    bdraw = ImageDraw.Draw(bg)
    inset = int(S * 0.06)
    radius = int(S * 0.22)
    for y in range(S):
        t = y / S
        r = int(ACCENT[0] * (1 - t) + DARK[0] * t)
        g = int(ACCENT[1] * (1 - t) + DARK[1] * t)
        b = int(ACCENT[2] * (1 - t) + DARK[2] * t)
        bdraw.line([(0, y), (S, y)], fill=(r, g, b, 255))
    bg.putalpha(rounded_mask(S, radius, inset))
    img.alpha_composite(bg)

    d = ImageDraw.Draw(img)

    # 两台设备：上面一台笔记本，下面一台笔记本，中间双向箭头
    def laptop(cx, cy, w, h, lw):
        # 屏幕
        d.rounded_rectangle([cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2],
                            radius=int(h * 0.14), outline=WHITE, width=lw)
        # 底座
        bw = w * 1.28
        bh = max(2, int(h * 0.08))
        by = cy + h / 2 + int(h * 0.10)
        d.rounded_rectangle([cx - bw / 2, by, cx + bw / 2, by + bh],
                            radius=bh // 2, fill=WHITE)

    w = S * 0.40
    h = S * 0.24
    lw = max(2, int(S * 0.030))
    laptop(S * 0.5, S * 0.30, w, h, lw)
    laptop(S * 0.5, S * 0.70, w, h, lw)

    # 双向箭头（中间）
    ax0, ax1 = S * 0.30, S * 0.70
    ay = S * 0.5
    thick = max(2, int(S * 0.028))
    d.line([(ax0, ay), (ax1, ay)], fill=WHITE, width=thick)
    head = S * 0.055
    # 右箭头
    d.polygon([(ax1, ay), (ax1 - head, ay - head * 0.72), (ax1 - head, ay + head * 0.72)], fill=WHITE)
    # 左箭头
    d.polygon([(ax0, ay), (ax0 + head, ay - head * 0.72), (ax0 + head, ay + head * 0.72)], fill=WHITE)

    return img.resize((size, size), Image.LANCZOS)


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "build"
    iconset = os.path.join(out_dir, "AppIcon.iconset")
    os.makedirs(iconset, exist_ok=True)

    # macOS iconset 要求的尺寸
    specs = [(16, "icon_16x16"), (32, "icon_16x16@2x"),
             (32, "icon_32x32"), (64, "icon_32x32@2x"),
             (128, "icon_128x128"), (256, "icon_128x128@2x"),
             (256, "icon_256x256"), (512, "icon_256x256@2x"),
             (512, "icon_512x512"), (1024, "icon_512x512@2x")]
    for px, name in specs:
        make_icon(px).save(os.path.join(iconset, f"{name}.png"))

    icns = os.path.join(out_dir, "AppIcon.icns")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", icns], check=True)
    print(f"图标已生成：{icns}")


if __name__ == "__main__":
    main()
