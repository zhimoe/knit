#!/usr/bin/env python3
"""Generate Knit app icons (`resources/icon.png` and `resources/knit.ico`),
plus the macOS iconset source PNG used by `scripts/build-macos-app.sh`.

Pure Python 3 with zero third-party dependencies.

Design: a bright sunset-gradient squircle (tangerine -> coral -> hot pink ->
electric violet) with a bold white "K" monogram drawn as a git commit graph.
A central commit node forks two branches off the main stem, with hollow
commit nodes spaced along every line, laid over a subtle knitted chevron
relief. Drawn on a single 512-unit design grid and supersampled by
signed-distance coverage, so every size stays crisp.
"""

import argparse
import math
import os
import struct
import sys
import zlib

DESIGN = 512.0

# Diagonal gradient stops (top-left -> bottom-right). Deliberately bright.
GRAD_STOPS = (
    (0.00, (255, 146, 44)),   # tangerine
    (0.36, (255, 82, 79)),    # coral
    (0.68, (255, 40, 124)),   # hot pink
    (1.00, (137, 61, 255)),   # electric violet
)

# Emblem geometry (design units, 512 grid).
STROKE_R = 30.0
STROKES = (
    (168.0, 140.0, 168.0, 372.0),  # stem
    (168.0, 256.0, 344.0, 140.0),  # upper arm
    (168.0, 256.0, 344.0, 372.0),  # lower leg
)
NODES = (
    (168.0, 140.0),  # stem top
    (168.0, 256.0),  # fork commit where both branches leave the stem
    (168.0, 372.0),  # stem bottom
    (256.0, 198.0),  # upper branch commit
    (344.0, 140.0),  # upper branch tip
    (256.0, 314.0),  # lower branch commit
    (344.0, 372.0),  # lower branch tip
)
NODE_OUTER_R = 42.0
NODE_INNER_R = 16.5

# Knitted relief texture in the background.
KNIT_COL_W = 74.0
KNIT_SLOPE = 46.0
KNIT_PERIOD = 46.0
KNIT_HALF_W = 3.2
KNIT_ALPHA = 0.055

# Drop shadow under the mark.
SHADOW_DY = 8.0
SHADOW_STRENGTH = 0.28
SHADOW_COLOR = (86.0, 14.0, 92.0)

MARK_COLOR = (255.0, 253.0, 249.0)

# Precompute normalized stroke vectors: (x1, y1, x2, y2, ux, uy, length).
_STROKE_DATA = []
for _x1, _y1, _x2, _y2 in STROKES:
    _dx, _dy = _x2 - _x1, _y2 - _y1
    _len = math.hypot(_dx, _dy)
    _STROKE_DATA.append((_x1, _y1, _x2, _y2, _dx / _len, _dy / _len, _len))


def clamp01(v: float) -> float:
    return 0.0 if v < 0.0 else (1.0 if v > 1.0 else v)


def smoothstep(e0: float, e1: float, x: float) -> float:
    t = clamp01((x - e0) / (e1 - e0))
    return t * t * (3.0 - 2.0 * t)


def grad_color(t: float) -> tuple:
    t = clamp01(t)
    for i in range(len(GRAD_STOPS) - 1):
        t0, c0 = GRAD_STOPS[i]
        t1, c1 = GRAD_STOPS[i + 1]
        if t <= t1:
            f = (t - t0) / (t1 - t0) if t1 > t0 else 0.0
            return (
                c0[0] + (c1[0] - c0[0]) * f,
                c0[1] + (c1[1] - c0[1]) * f,
                c0[2] + (c1[2] - c0[2]) * f,
            )
    c = GRAD_STOPS[-1][1]
    return (float(c[0]), float(c[1]), float(c[2]))


def squircle_sdf(px: float, py: float, cx: float, cy: float, half: float, rad: float) -> float:
    qx = abs(px - cx) - (half - rad)
    qy = abs(py - cy) - (half - rad)
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - rad


def mark_shape_sdf(fx: float, fy: float) -> float:
    """Signed distance to the union of strands and node discs."""
    best = 1e9
    for (x1, y1, x2, y2, ux, uy, length) in _STROKE_DATA:
        dx = fx - x1
        dy = fy - y1
        t = dx * ux + dy * uy
        tc = 0.0 if t < 0.0 else (length if t > length else t)
        d = math.hypot(dx - ux * tc, dy - uy * tc) - STROKE_R
        if d < best:
            best = d
    for (nx, ny) in NODES:
        d = math.hypot(fx - nx, fy - ny) - NODE_OUTER_R
        if d < best:
            best = d
    return best


def render_rgba(size: int) -> bytearray:
    """Render the icon at `size` x `size` RGBA (straight alpha, row-major)."""
    scale = size / DESIGN
    w = h = size
    buf = bytearray(w * h * 4)
    cx = cy = 256.0
    half = 216.0
    rad = 98.0
    tile_lo = 40.0

    for py in range(h):
        fy = (py + 0.5) / scale
        row = py * w * 4
        for px in range(w):
            fx = (px + 0.5) / scale
            dt = squircle_sdf(fx, fy, cx, cy, half, rad)
            cov_tile = clamp01(0.5 - dt * scale)
            if cov_tile <= 0.0:
                continue

            # --- sunset gradient background ---
            t = ((fx - tile_lo) + (fy - tile_lo)) / 864.0
            r, g, b = grad_color(t)

            # soft glossy glow in the top-left
            gd = math.hypot(fx - 128.0, fy - 86.0)
            if gd < 330.0:
                k = 1.0 - gd / 330.0
                add = 0.19 * k * k
                r += (255.0 - r) * add
                g += (255.0 - g) * add
                b += (255.0 - b) * add

            # gentle deepen toward bottom-right
            bd = math.hypot(fx - 470.0, fy - 470.0)
            if bd < 330.0:
                k = 1.0 - bd / 330.0
                mix = 0.12 * k * k
                r *= 1.0 - mix
                g *= 1.0 - mix * 0.75
                b *= 1.0 - mix * 0.25

            # subtle knitted chevron relief
            col = fx / KNIT_COL_W
            tri = abs(col - math.floor(col) - 0.5) * 2.0
            val = (fy + tri * KNIT_SLOPE) / KNIT_PERIOD
            f = val - math.floor(val)
            dg = f * KNIT_PERIOD
            if dg > KNIT_PERIOD * 0.5:
                dg = KNIT_PERIOD - dg
            knit_cov = clamp01(0.5 - (dg - KNIT_HALF_W) * scale)
            if knit_cov > 0.0:
                a = knit_cov * KNIT_ALPHA
                r += (255.0 - r) * a
                g += (255.0 - g) * a
                b += (255.0 - b) * a

            # inner rim highlight along the tile edge
            if dt > -9.0:
                band = math.exp(-((dt + 2.2) / 2.4) ** 2)
                add = 0.24 * band
                r += (255.0 - r) * add
                g += (255.0 - g) * add
                b += (255.0 - b) * add

            # --- white K mark with hollow node rings ---
            best_d = 1e9
            for (x1, y1, x2, y2, ux, uy, length) in _STROKE_DATA:
                dx = fx - x1
                dy = fy - y1
                t = dx * ux + dy * uy
                tc = 0.0 if t < 0.0 else (length if t > length else t)
                d = math.hypot(dx - ux * tc, dy - uy * tc) - STROKE_R
                if d < best_d:
                    best_d = d
            stroke_cov = clamp01(0.5 - best_d * scale)

            ring_out_d = 1e9
            ring_in_d = 1e9
            for (nx, ny) in NODES:
                dd = math.hypot(fx - nx, fy - ny)
                if dd - NODE_OUTER_R < ring_out_d:
                    ring_out_d = dd - NODE_OUTER_R
                if dd - NODE_INNER_R < ring_in_d:
                    ring_in_d = dd - NODE_INNER_R
            ring_out_cov = clamp01(0.5 - ring_out_d * scale)
            ring_in_cov = clamp01(0.5 - ring_in_d * scale)

            mark = max(stroke_cov, ring_out_cov) * (1.0 - ring_in_cov)

            # soft drop shadow
            if mark < 1.0:
                sd = mark_shape_sdf(fx, fy - SHADOW_DY)
                sa = (1.0 - smoothstep(-4.0, 17.0, sd)) * SHADOW_STRENGTH
                if sa > 0.0:
                    r = r * (1.0 - sa) + SHADOW_COLOR[0] * sa
                    g = g * (1.0 - sa) + SHADOW_COLOR[1] * sa
                    b = b * (1.0 - sa) + SHADOW_COLOR[2] * sa

            if mark > 0.0:
                r = r * (1.0 - mark) + MARK_COLOR[0] * mark
                g = g * (1.0 - mark) + MARK_COLOR[1] * mark
                b = b * (1.0 - mark) + MARK_COLOR[2] * mark

            i = row + px * 4
            buf[i] = int(r + 0.5)
            buf[i + 1] = int(g + 0.5)
            buf[i + 2] = int(b + 0.5)
            buf[i + 3] = int(cov_tile * 255.0 + 0.5)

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
    parser = argparse.ArgumentParser(description="Generate Knit app icons")
    parser.add_argument("out_dir", nargs="?", help="output directory for icon.png + knit.ico")
    parser.add_argument("--png", help="write a single PNG at this path instead")
    parser.add_argument("--size", type=int, default=1024, help="pixel size for --png (default 1024)")
    args = parser.parse_args()

    if args.png:
        png_path = args.png
        os.makedirs(os.path.dirname(os.path.abspath(png_path)), exist_ok=True)
        base = render_rgba(args.size)
        with open(png_path, "wb") as f:
            f.write(encode_png(base, args.size))
        print(f"Generated {png_path} ({os.path.getsize(png_path)} bytes)")
        return

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out_dir = args.out_dir if args.out_dir else os.path.join(root, "resources")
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
