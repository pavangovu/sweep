"""Draw Sweep's app icon (no Pillow needed): a tilted photo card on an indigo-pink gradient.

Usage: python make_icon.py <Resources dir>
"""
import math
import struct
import sys
import zlib
from pathlib import Path


def png(path, size, pixels):
    raw = b"".join(b"\x00" + bytes(pixels[y * size * 3:(y + 1) * size * 3]) for y in range(size))

    def chunk(kind, data):
        c = struct.pack(">I", len(data)) + kind + data
        return c + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    Path(path).write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )


def in_round_rect(x, y, hw, hh, r):
    dx, dy = abs(x) - (hw - r), abs(y) - (hh - r)
    if dx <= 0 or dy <= 0:
        return abs(x) <= hw and abs(y) <= hh
    return dx * dx + dy * dy <= r * r


def draw(size):
    top, bottom = (88, 86, 214), (255, 55, 125)  # indigo -> pink
    angle = math.radians(-12)
    ca, sa = math.cos(angle), math.sin(angle)
    hw, hh, rr = 0.27, 0.34, 0.05          # card half-size / corner radius (unit square)
    inset = 0.035                          # white border of the "photo"
    ss = 3                                 # supersampling
    out = []
    for py in range(size):
        for px in range(size):
            acc = [0.0, 0.0, 0.0]
            for sy in range(ss):
                for sx in range(ss):
                    u = (px + (sx + 0.5) / ss) / size
                    v = (py + (sy + 0.5) / ss) / size
                    t = (u + v) / 2
                    col = [top[i] + (bottom[i] - top[i]) * t for i in range(3)]
                    # rotate into card space, card centered slightly right
                    x, y = u - 0.52, v - 0.5
                    cx, cy = x * ca - y * sa, x * sa + y * ca
                    # soft shadow
                    if in_round_rect(cx - 0.02, cy - 0.03, hw, hh, rr):
                        col = [c * 0.72 for c in col]
                    if in_round_rect(cx, cy, hw, hh, rr):
                        col = [255, 255, 255]
                        if in_round_rect(cx, cy + 0.02, hw - inset, hh - inset - 0.02, rr * 0.5):
                            # little landscape photo: sky, sun, hill
                            ny = (cy + hh) / (2 * hh)
                            col = [120 + 60 * ny, 190 + 30 * ny, 250]
                            if (cx - 0.1) ** 2 + (cy + 0.14) ** 2 < 0.055 ** 2:
                                col = [255, 214, 70]
                            if cy > 0.12 - 0.25 * math.cos(cx * 6) * 0.3:
                                col = [70, 175, 100]
                    for i in range(3):
                        acc[i] += col[i]
            out.extend(int(round(a / (ss * ss))) for a in acc)
    return out


def main():
    res = Path(sys.argv[1] if len(sys.argv) > 1 else "Resources")
    names = {
        "AppIcon60x60@2x.png": 120,
        "AppIcon60x60@3x.png": 180,
        "AppIcon76x76@2x.png": 152,
        "AppIcon83.5x83.5@2x.png": 167,
    }
    cache = {}
    for name, size in names.items():
        if size not in cache:
            cache[size] = draw(size)
        png(res / name, size, cache[size])
        print("wrote", name)


if __name__ == "__main__":
    main()
