"""Makes a small animated PNG from the files of frames.mjs: encode.py <folder> <output.png>

It must be an animated PNG or GIF. Finder shows only the first frame of an animated WebP or HEICS.

Each frame after the first holds only the pixels that change. Where only light lies on the paper, the
colours change slowly, so blocks of pixels share one colour. The pixels of the drawing stay sharp.
"""
import struct
import sys
import zlib
from pathlib import Path

import numpy as np
from PIL import Image

SECONDS = 8
BLOCK = 4
# A block changes only when a colour value is more than this far from the shown one, so slow parts cost nothing.
PATIENCE = 2

folder, output = map(Path, sys.argv[1:])


def load(path):
    return np.asarray(Image.open(path).convert("RGB"), dtype=np.int16)


def in_blocks(pixels):
    """Splits the rows and the columns into blocks: axes 1 and 3 are the pixels of one block."""
    return pixels.reshape(height // BLOCK, BLOCK, width // BLOCK, BLOCK, *pixels.shape[2:])


def to_pixels(blocks):
    return blocks.repeat(BLOCK, 0).repeat(BLOCK, 1)


paths = sorted((folder / "frames").glob("*.png"))
delay = round(SECONDS / len(paths) * 1000)

# A block that touches the drawing keeps all its pixels.
drawing = np.abs(load(folder / "still.png") - load(folder / "bare.png")).max(axis=2) > 0
height, width = drawing.shape
sharp = to_pixels(in_blocks(drawing).any(axis=(1, 3)))


def simplify(frame):
    mean = np.rint(in_blocks(frame).mean(axis=(1, 3))).astype(np.int16)
    return np.where(sharp[..., None], frame, to_pixels(mean))


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def compress(pixels):
    """Uses for each row the filter with the smallest sum, as the PNG specification suggests."""
    rows, columns, channels = pixels.shape
    raw = pixels.astype(np.uint8).reshape(rows, columns * channels)
    left = np.pad(raw, ((0, 0), (channels, 0)))[:, :-channels]
    up = np.pad(raw, ((1, 0), (0, 0)))[:-1]
    corner = np.pad(left, ((1, 0), (0, 0)))[:-1]
    a, b, c = left.astype(np.int16), up.astype(np.int16), corner.astype(np.int16)
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    paeth = np.where((pa <= pb) & (pa <= pc), a, np.where(pb <= pc, b, c)).astype(np.uint8)
    options = np.stack([raw, raw - left, raw - up, raw - ((a + b) // 2).astype(np.uint8), raw - paeth])
    cost = np.minimum(options, 256 - options.astype(np.int16)).sum(axis=2)
    best = cost.argmin(axis=0)
    lines = options[best, np.arange(rows)]
    return zlib.compress(np.concatenate([best[:, None].astype(np.uint8), lines], axis=1).tobytes(), 9)


out = [
    b"\x89PNG\r\n\x1a\n",
    chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)),
    chunk(b"sRGB", b"\0"),
    # 5669 pixels per metre is 144 dpi, so that Finder shows 1320 pixels as 660 points.
    chunk(b"pHYs", struct.pack(">IIB", 5669, 5669, 1)),
    chunk(b"acTL", struct.pack(">II", len(paths), 0)),
]
sequence = 0
shown = None
for path in paths:
    frame = simplify(load(path))
    if shown is None:
        x = y = 0
        pixels = np.dstack([frame, np.full((height, width), 255)])
    else:
        distance = in_blocks(np.abs(frame - shown).max(axis=2)).max(axis=(1, 3))
        changed = to_pixels(distance > PATIENCE) & (frame != shown).any(axis=2)
        frame = np.where(changed[..., None], frame, shown)
        rows, columns = np.flatnonzero(changed.any(axis=1)), np.flatnonzero(changed.any(axis=0))
        y, x = rows[0], columns[0]
        area = np.s_[y : rows[-1] + 1, x : columns[-1] + 1]
        pixels = np.dstack([frame, np.full((height, width), 255)])[area] * changed[area][..., None]
    first = shown is None
    shown = frame
    # Blend mode 1 puts the changed pixels over the frame before.
    control = (sequence, pixels.shape[1], pixels.shape[0], x, y, delay, 1000, 0, 0 if first else 1)
    out.append(chunk(b"fcTL", struct.pack(">IIIIIHHBB", *control)))
    sequence += 1
    if first:
        out.append(chunk(b"IDAT", compress(pixels)))
    else:
        out.append(chunk(b"fdAT", struct.pack(">I", sequence) + compress(pixels)))
        sequence += 1
out.append(chunk(b"IEND", b""))
output.write_bytes(b"".join(out))
print(f"{output}: {len(paths)} frames of {delay} ms, {output.stat().st_size / 1e6:.1f} MB")
