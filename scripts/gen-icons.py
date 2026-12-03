#!/usr/bin/env python3
"""Generate Knit app icons (`resources/icon.png` and `resources/knit.ico`).

Pure Python 3 with zero third-party dependencies. Shares the exact squircle +
Git branch artwork used by `scripts/build-macos-app.sh` so Windows and macOS
builds present an identical brand icon.
"""

import math
import os
import struct
import sys
import zlib


def render_rgba(size: int) -> bytearray:
    w = h = size
    buf = bytearray(w * h * 4)
    scale = size / 512.0

    def blend(x: int, y: int, r: int, g: int, b: int, a: float) -> None:
        if x < 0 or x >= w or y < 0 or y >= h or a <= 0.0:
            return
        i = (y * w + x) * 4
        sa = 1.0 if a > 1.0 else a
        da = buf[i + 3] / 255.0
        oa = sa + da * (1.0 - sa)
        if oa <= 0.0:
            return
        inv = da * (1.0 - sa)
        buf[i] = int((r * sa + buf[i] * inv) / oa)
        buf[i + 1] = int((g * sa + buf[i + 1] * inv) / oa)
        buf[i + 2] = int((b * sa + buf[i + 2] * inv) / oa)
        buf[i + 3] = int(oa * 255.0)

    def squircle_sdf(px: float, py: float, cx: float, cy: float, half: float, rad: float) -> float:
        qx = abs(px - cx) - (half - rad)
        qy = abs(py - cy) - (half - rad)
        return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - rad

    def dist_seg(px: float, py: float, x1: float, y1: float, x2: float, y2: float) -> float:
        dx, dy = x2 - x1, y2 - y1
        l2 = dx * dx + dy * dy
        if l2 == 0.0:
            return math.hypot(px - x1, py - y1)
        t = max(0.0, min(1.0, ((px - x1) * dx + (py - y1) * dy) / l2))
        return math.hypot(px - (x1 + t * dx), py - (y1 + t * dy))

    # 1. Deep ink-slate squircle background with subtle top sheen
    pad = 44.0 * scale
    half = w / 2.0 - pad
    rad = 96.0 * scale
    for y in range(h):
        t = y / float(h)
        br = int(20 + 12 * (1.0 - t))
        bg = int(24 + 16 * (1.0 - t))
        bb = int(34 + 22 * (1.0 - t))
        for x in range(w):
            d = squircle_sdf(x + 0.5, y + 0.5, w / 2.0, h / 2.0, half, rad)
            if d <= 1.5:
                a = max(0.0, min(1.0, 0.5 - d))
                if abs(d + 2.0 * scale) < 2.2 * scale:
                    blend(x, y, 96, 140, 210, a * 0.35)
                blend(x, y, br, bg, bb, a)

    # 2. Stylized Git trunk & emerald branch S-curve
    curve_pts = []
    for i in range(41):
        t = i / 40.0
        u = 1.0 - t
        x = (u**3 * 176 + 3 * u**2 * t * 176 + 3 * u * t**2 * 332 + t**3 * 332) * scale
        y = (u**3 * 326 + 3 * u**2 * t * 246 + 3 * u * t**2 * 276 + t**3 * 196) * scale
        curve_pts.append((x, y))

    lo = int(100 * scale)
    hi = int(412 * scale)
    stroke_r = 16.5 * scale
    for y in range(lo, hi):
        for x in range(lo, hi):
            dt = dist_seg(x + 0.5, y + 0.5, 176 * scale, 148 * scale, 176 * scale, 364 * scale)
            if dt < stroke_r + 1.5:
                a = max(0.0, min(1.0, stroke_r - dt))
                blend(x, y, 78, 154, 248, a)

            dc = 1e9
            for i in range(len(curve_pts) - 1):
                x1, y1 = curve_pts[i]
                x2, y2 = curve_pts[i + 1]
                d = dist_seg(x + 0.5, y + 0.5, x1, y1, x2, y2)
                if d < dc:
                    dc = d
            if dc < stroke_r + 1.5:
                a = max(0.0, min(1.0, stroke_r - dc))
                blend(x, y, 56, 211, 159, a)

    # 3. Three commit nodes (hollow rings)
    nodes = [
        (176 * scale, 148 * scale, (96, 168, 255)),
        (176 * scale, 364 * scale, (96, 168, 255)),
        (332 * scale, 196 * scale, (68, 224, 172)),
    ]
    outer_r = 34.5 * scale
    inner_r = 16.5 * scale
    box_r = int(math.ceil(44 * scale))
    for nx, ny, col in nodes:
        y0 = max(0, int(ny - box_r))
        y1 = min(h, int(ny + box_r + 1))
        x0 = max(0, int(nx - box_r))
        x1 = min(w, int(nx + box_r + 1))
        for y in range(y0, y1):
            for x in range(x0, x1):
                d = math.hypot(x + 0.5 - nx, y + 0.5 - ny)
                if d < outer_r + 1.5:
                    a = max(0.0, min(1.0, outer_r - d))
                    blend(x, y, col[0], col[1], col[2], a)
                if d < inner_r + 1.5:
                    a = max(0.0, min(1.0, inner_r - d))
                    blend(x, y, 22, 27, 38, a)

    return buf


def downsample_rgba(src: bytearray, src_size: int, dst_size: int) -> bytearray:
    """Premultiplied-alpha area averaging for crisp small icon sizes."""
    if dst_size == src_size:
        return bytearray(src)
    dst = bytearray(dst_size * dst_size * 4)
    ratio = src_size / float(dst_size)
    for dy in range(dst_size):
        sy0 = dy * ratio
        sy1 = (dy + 1) * ratio
        iy0 = int(math.floor(sy0))
        iy1 = min(src_size, int(math.ceil(sy1)))
        for dx in range(dst_size):
            sx0 = dx * ratio
            sx1 = (dx + 1) * ratio
            ix0 = int(math.floor(sx0))
            ix1 = min(src_size, int(math.ceil(sx1)))
            r_sum = g_sum = b_sum = a_sum = w_sum = 0.0
            for sy in range(iy0, iy1):
                wy = min(sy + 1.0, sy1) - max(float(sy), sy0)
                if wy <= 0.0:
                    continue
                row_off = sy * src_size * 4
                for sx in range(ix0, ix1):
                    wx = min(sx + 1.0, sx1) - max(float(sx), sx0)
                    if wx <= 0.0:
                        continue
                    wt = wx * wy
                    i = row_off + sx * 4
                    sa = src[i + 3] / 255.0
                    r_sum += src[i] * sa * wt
                    g_sum += src[i + 1] * sa * wt
                    b_sum += src[i + 2] * sa * wt
                    a_sum += sa * wt
                    w_sum += wt
            di = (dy * dst_size + dx) * 4
            if w_sum > 0.0 and a_sum > 0.0:
                oa = a_sum / w_sum
                dst[di] = min(255, int(round(r_sum / a_sum)))
                dst[di + 1] = min(255, int(round(g_sum / a_sum)))
                dst[di + 2] = min(255, int(round(b_sum / a_sum)))
                dst[di + 3] = min(255, int(round(oa * 255.0)))
    return dst


def encode_png(rgba: bytearray, size: int) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    raw = bytearray()
    stride = size * 4
    for y in range(size):
        raw.append(0)
        raw.extend(rgba[y * stride : (y + 1) * stride])
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
        + chunk(b"IEND", b"")
    )


def encode_ico_dib(rgba: bytearray, size: int) -> bytes:
    """32-bit BGRA bottom-up DIB + 1-bit AND mask for maximum Win32 compatibility."""
    header = struct.pack(
        "<IiiHHIIiiII",
        40,           # biSize
        size,         # biWidth
        size * 2,     # biHeight (XOR + AND)
        1,            # biPlanes
        32,           # biBitCount
        0,            # biCompression (BI_RGB)
        size * size * 4,
        0,
        0,
        0,
        0,
    )
    xor_buf = bytearray(size * size * 4)
    out_i = 0
    for y in range(size - 1, -1, -1):
        row = y * size * 4
        for x in range(size):
            i = row + x * 4
            xor_buf[out_i] = rgba[i + 2]      # B
            xor_buf[out_i + 1] = rgba[i + 1]  # G
            xor_buf[out_i + 2] = rgba[i]      # R
            xor_buf[out_i + 3] = rgba[i + 3]  # A
            out_i += 4
    and_stride = ((size + 31) // 32) * 4
    and_buf = bytearray(and_stride * size)
    for y in range(size):
        src_y = size - 1 - y
        for x in range(size):
            if rgba[(src_y * size + x) * 4 + 3] < 128:
                and_buf[y * and_stride + (x >> 3)] |= 0x80 >> (x & 7)
    return header + bytes(xor_buf) + bytes(and_buf)


def write_ico(path: str, base_512: bytearray) -> None:
    # Classic DIB for <=48px (Explorer, taskbar, Inno Setup) + PNG for 64/128/256px
    frames = []
    for sz in (16, 32, 48, 64, 128, 256):
        scaled = downsample_rgba(base_512, 512, sz)
        payload = encode_ico_dib(scaled, sz) if sz <= 48 else encode_png(scaled, sz)
        frames.append((sz, payload))

    header = struct.pack("<HHH", 0, 1, len(frames))
    offset = 6 + 16 * len(frames)
    entries = bytearray()
    for sz, payload in frames:
        dim = 0 if sz >= 256 else sz
        entries.extend(struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(payload), offset))
        offset += len(payload)

    with open(path, "wb") as f:
        f.write(header)
        f.write(entries)
        for _, payload in frames:
            f.write(payload)


def main() -> None:
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, "resources")
    os.makedirs(out_dir, exist_ok=True)
    png_path = os.path.join(out_dir, "icon.png")
    ico_path = os.path.join(out_dir, "knit.ico")

    base_512 = render_rgba(512)
    with open(png_path, "wb") as f:
        f.write(encode_png(base_512, 512))
    write_ico(ico_path, base_512)
    print(f"Generated {png_path} ({os.path.getsize(png_path)} bytes) and {ico_path} ({os.path.getsize(ico_path)} bytes)")


if __name__ == "__main__":
    main()
