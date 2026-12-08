#!/usr/bin/env python3
"""
extract_assets.py — CannonBall (OutRun Rev B) Asset Extraction & Packaging Pipeline
for SuperFX 3 (FX3) Mode $30 4 MB Cartridge.

Supports two modes:
  1. Real Rev B ROM mode (--rom-dir <outrun>): extracts authentic OutRun Rev B
     palettes, 1B/texel FX3 sprite sheets, dilated 2x1-mosaic Ferrari masks,
     pre-baked BG2 skyboxes & Road 0 trapezoid, BG3 Road 1 trapezoid, 4bpp OAM
     Ferrari/smoke CHR, BRR-encoded SegaPCM SFX, and YM2151+SegaPCM MSU-1 audio.
  2. Clean-room CI fallback (--fallback-synthetic, auto-selected when --rom-dir
     is missing or incomplete): generates deterministic placeholder banks, BRR
     SFX, and short looped MSU-1 PCM tracks that satisfy all VRAM/ROM budgets
     and link cleanly under `make SFX_OPT_FLAGS="--Werror"`.

Clean-room invariant: ALL outputs are written strictly into --out-dir (gitignored gen/).
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import wave
import zlib
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

# Ensure sibling tool modules (gen_golden_vectors) are importable
TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import gen_golden_vectors  # noqa: E402

# =============================================================================
# Hardware & Locked ABI Constants (must stay 100% synced with include/cb_abi.i)
# =============================================================================
CB_STAGE_COUNT = 15
CB_FERRARI_POSE_COUNT = 12

CB_BG2_SKY_TILE_MAX = 128       # VRAM $8000..$8FFF (4 KB)
CB_BG2_ROAD0_TILE_BASE = 128    # VRAM $9000..$AFFF (8 KB, <= 256 tiles)
CB_BG2_ROAD0_TILE_MAX = 256
CB_BG2_ROAD0_LIGHT_Y = 64       # Rows 8..35 (224 rows)
CB_BG2_ROAD0_DARK_Y = 288       # Rows 36..63 (224 rows)
CB_BG2_ROAD0_ROWS = 224
CB_BG2_ROAD0_CENTER_X = 256

CB_BG3_ROAD1_TILE_BASE = 0x160  # VRAM $7600..$7FFF (2.5 KB, <= 160 tiles)
CB_BG3_ROAD1_TILE_MAX = 160
CB_BG3_ROAD1_LIGHT_Y = 24       # Rows 3..16 (112 rows)
CB_BG3_ROAD1_DARK_Y = 136       # Rows 17..30 (112 rows)
CB_BG3_ROAD1_ROWS = 112
CB_BG3_ROAD1_BLANK_Y = 248      # Row 31 (8 rows transparent prio-0)
CB_BG3_ROAD1_CENTER_X = 256
CB_HUD_BLANK_TILE = 0x2100      # Priority 1, Pal 0/HUD blank glyph $100

CB_OAM_ATTR_PRIO2 = 0x20
CB_OAM_FERRARI_MAX_BYTES = 1536 # 48 4bpp tiles max per pose (<= 1.5 KB)
CB_OAM_SMOKE_MAX_BYTES = 4096   # 128 4bpp tiles ($80..$FF -> VRAM $D000)

FX_SPR_FIRST_BANK = 0x48
FX_SPR_LAST_BANK = 0x6E         # 39 banks x 64 KB = 2,496 KB
FX_MASK_BANK = 0x6F             # 64 KB descriptor directory + Ferrari masks

# OutRun Rev B ROM manifest matching ref/cannonball/src/main/roms.cpp
REVB_ROM_SPECS = {
    "rom0": (0x40000, 2, [
        ("epr-10380b.133", 0x00000, 0x10000, 0x1f6cadad),
        ("epr-10382b.118", 0x00001, 0x10000, 0xc4c3fa1a),
        ("epr-10381b.132", 0x20000, 0x10000, 0xbe8c412b),
        ("epr-10383b.117", 0x20001, 0x10000, 0x10a2014a),
    ]),
    "rom1": (0x40000, 2, [
        ("epr-10327a.76",  0x00000, 0x10000, 0xe28a5baf),
        ("epr-10329a.58",  0x00001, 0x10000, 0xda131c81),
        ("epr-10328a.75",  0x20000, 0x10000, 0xd5ec5e5d),
        ("epr-10330a.57",  0x20001, 0x10000, 0xba9ec82a),
    ]),
    "tiles": (0x30000, 1, [
        ("opr-10268.99",   0x00000, 0x08000, 0x95344b04),
        ("opr-10232.102",  0x08000, 0x08000, 0x776ba1eb),
        ("opr-10267.100",  0x10000, 0x08000, 0xa85bb823),
        ("opr-10231.103",  0x18000, 0x08000, 0x8908bcbf),
        ("opr-10266.101",  0x20000, 0x08000, 0x9f6f1a74),
        ("opr-10230.104",  0x28000, 0x08000, 0x686f5e50),
    ]),
    "road": (0x10000, 1, [
        ("opr-10185.11",   0x00000, 0x08000, 0x22794426),
        ("opr-10186.47",   0x08000, 0x08000, 0x22794426),
    ]),
    "sprites": (0x100000, 4, [
        ("mpr-10371.9",    0x00000, 0x20000, 0x7cc86208),
        ("mpr-10373.10",   0x00001, 0x20000, 0xb0d26ac9),
        ("mpr-10375.11",   0x00002, 0x20000, 0x59b60bd7),
        ("mpr-10377.12",   0x00003, 0x20000, 0x17a1b04a),
        ("mpr-10372.13",   0x80000, 0x20000, 0xb557078c),
        ("mpr-10374.14",   0x80001, 0x20000, 0x8051e517),
        ("mpr-10376.15",   0x80002, 0x20000, 0xf3b8f318),
        ("mpr-10378.16",   0x80003, 0x20000, 0xa1062984),
    ]),
    "z80": (0x10000, 1, [
        ("epr-10187.88",   0x00000, 0x08000, 0xa10abaa9),
    ]),
    "pcm": (0x60000, 1, [
        ("opr-10193.66",   0x00000, 0x08000, 0xbcd10dde),
        ("opr-10192.67",   0x10000, 0x08000, 0x770f1270),
        ("opr-10191.68",   0x20000, 0x08000, 0x20a284ab),
        ("opr-10190.69",   0x30000, 0x08000, 0x7cab70e2),
        ("opr-10189.70",   0x40000, 0x08000, 0x01366b54),
        ("opr-10188.71",   0x50000, 0x08000, 0xbad30ad9),
    ]),
}

STAGE_MAPPING_USA = [
    0x3C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,  # Stage 1
    0x1E, 0x3B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,  # Stage 2
    0x20, 0x2F, 0x2A, 0x00, 0x00, 0x00, 0x00, 0x00,  # Stage 3
    0x2D, 0x35, 0x33, 0x21, 0x00, 0x00, 0x00, 0x00,  # Stage 4
    0x32, 0x23, 0x38, 0x22, 0x26, 0x00, 0x00, 0x00,  # Stage 5
]
STAGE_ORDER = [0, 0x8, 0x9, 0x10, 0x11, 0x12, 0x18, 0x19, 0x1A, 0x1B, 0x20, 0x21, 0x22, 0x23, 0x24]

PCM_SFX_NAMES = [
    "CRASH1", "GURGLE", "SLIP", "CRASH2", "CRASH3", "SKID", "REBOUND", "HORN", "TYRES",
    "SAFETY", "LOSKID", "CHEERS", "VOICE1_CHK", "VOICE2_CONGRATS", "VOICE3_GETREADY",
    "VOICE4", "WAVE", "CRASH4",
]
PCM_LOOPED_INDICES = {2, 9, 11}  # SLIP, SAFETY, CHEERS


# =============================================================================
# Color & SNES Encoding Utilities
# =============================================================================
def rgb5_to_bgr555(r: int, g: int, b: int) -> int:
    return ((b & 31) << 10) | ((g & 31) << 5) | (r & 31)


def bgr555_to_rgb5(c: int) -> Tuple[int, int, int]:
    return (c & 31, (c >> 5) & 31, (c >> 10) & 31)


def rgb5_to_rgb8(r: int, g: int, b: int) -> Tuple[int, int, int]:
    return ((r << 3) | (r >> 2), (g << 3) | (g >> 2), (b << 3) | (b >> 2))


def s16_to_rgb5(c: int) -> Tuple[int, int, int]:
    """Converts OutRun System 16B 15-bit color word to 5-bit (r, g, b)."""
    r = ((c & 0x000F) << 1) | ((c >> 12) & 1)
    g = (((c >> 4) & 0x000F) << 1) | ((c >> 13) & 1)
    b = (((c >> 8) & 0x000F) << 1) | ((c >> 14) & 1)
    return (r, g, b)


def s16_to_bgr555(c: int, opaque: bool = True) -> int:
    r, g, b = s16_to_rgb5(c)
    val = rgb5_to_bgr555(r, g, b)
    if opaque and val == 0:
        return 0x0001  # Opaque black floor matching sfx-studio SnesColor.OPAQUE_BLACK
    return val


def color_dist2(a: Tuple[int, int, int], b: Tuple[int, int, int]) -> int:
    dr = a[0] - b[0]
    dg = a[1] - b[1]
    db = a[2] - b[2]
    # Perceptual RGB weighting (2, 4, 1)
    return 2 * dr * dr + 4 * dg * dg + db * db


def nearest_pal_index(rgb5: Tuple[int, int, int], pal_rgb5: Sequence[Tuple[int, int, int]]) -> int:
    """Finds nearest opaque palette slot (1..len-1)."""
    best_i = 1
    best_d = 1 << 30
    for i in range(1, len(pal_rgb5)):
        d = color_dist2(rgb5, pal_rgb5[i])
        if d < best_d:
            best_d = d
            best_i = i
            if d == 0:
                break
    return best_i


def median_cut_python(colors_rgb5: List[Tuple[int, int, int]], max_colors: int = 15) -> List[int]:
    """Exact Python mirror of sfx-studio MedianCutQuantizer.kt (fallback when JAR unavailable)."""
    if not colors_rgb5:
        return [0x0000] + [0x0001] * max_colors
    unique = list(dict.fromkeys(colors_rgb5))
    if len(unique) <= max_colors:
        out = [0x0000]
        for r, g, b in unique:
            v = rgb5_to_bgr555(r, g, b)
            out.append(0x0001 if v == 0 else v)
        while len(out) < max_colors + 1:
            out.append(0x0001)
        return out

    def box_range(box: List[Tuple[int, int, int]]) -> Tuple[int, int]:
        rs = [c[0] for c in box]
        gs = [c[1] for c in box]
        bs = [c[2] for c in box]
        rr, rg, rb = max(rs) - min(rs), max(gs) - min(gs), max(bs) - min(bs)
        if rr >= rg and rr >= rb:
            return rr, 0
        if rg >= rr and rg >= rb:
            return rg, 1
        return rb, 2

    boxes: List[List[Tuple[int, int, int]]] = [list(colors_rgb5)]
    while len(boxes) < max_colors:
        best_idx = -1
        best_rng = -1
        best_axis = 0
        for idx, b in enumerate(boxes):
            if len(b) <= 1:
                continue
            rng, ax = box_range(b)
            if rng > best_rng:
                best_rng = rng
                best_idx = idx
                best_axis = ax
        if best_idx < 0:
            break
        box = boxes.pop(best_idx)
        box.sort(key=lambda c: c[best_axis])
        mid = len(box) // 2
        boxes.append(box[:mid])
        if box[mid:]:
            boxes.append(box[mid:])

    out = [0x0000]
    for box in boxes:
        if not box:
            out.append(0x0001)
            continue
        ar = sum(c[0] for c in box) // len(box)
        ag = sum(c[1] for c in box) // len(box)
        ab = sum(c[2] for c in box) // len(box)
        v = rgb5_to_bgr555(ar, ag, ab)
        out.append(0x0001 if v == 0 else v)
    while len(out) < max_colors + 1:
        out.append(0x0001)
    return out[: max_colors + 1]


def write_rgba_png(path: Path, w: int, h: int, rgba: bytes) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = w * 4
    for y in range(h):
        raw.append(0)
        raw.extend(rgba[y * stride : (y + 1) * stride])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 1))
        + chunk(b"IEND", b"")
    )
    path.write_bytes(png)


def quantize_stage_palette_sfx_studio(
    stage_idx: int,
    colors_rgb5: List[Tuple[int, int, int]],
    sfx_studio_jar: Optional[Path],
    tmp_root: Path,
) -> List[int]:
    """Quantizes up to 15 BGR555 colors using sfx-studio CLI MedianCutQuantizer (with pure-Python fallback)."""
    if not colors_rgb5:
        return [0x0000] + [0x0001] * 15

    # Subsample deterministically into a 32x24 swatch PNG (768 weighted pixels) for sfx-studio CLI
    sw_w, sw_h = 32, 24
    total_px = sw_w * sw_h
    n = len(colors_rgb5)
    if n >= total_px:
        sampled = [colors_rgb5[(i * n) // total_px] for i in range(total_px)]
    else:
        sampled = [colors_rgb5[i % n] for i in range(total_px)]

    if sfx_studio_jar and sfx_studio_jar.is_file():
        stage_dir = tmp_root / f"stage_{stage_idx:02d}"
        stage_dir.mkdir(parents=True, exist_ok=True)
        png_path = stage_dir / f"swatch_{stage_idx:02d}.png"
        rgba = bytearray(total_px * 4)
        for i, (r5, g5, b5) in enumerate(sampled):
            r8, g8, b8 = rgb5_to_rgb8(r5, g5, b5)
            rgba[i * 4 + 0] = r8
            rgba[i * 4 + 1] = g8
            rgba[i * 4 + 2] = b8
            rgba[i * 4 + 3] = 255
        write_rgba_png(png_path, sw_w, sw_h, bytes(rgba))
        proc = subprocess.run(
            [
                "java", "-jar", str(sfx_studio_jar),
                "sprite", "pack", str(png_path),
                "--output-dir", str(stage_dir),
                "--name", f"st{stage_idx:02d}",
                "--frame-width", str(sw_w),
                "--frame-height", str(sw_h),
            ],
            capture_output=True,
            text=True,
        )
        pal_file = stage_dir / f"st{stage_idx:02d}.pal"
        if proc.returncode == 0 and pal_file.is_file() and pal_file.stat().st_size == 32:
            words = list(struct.unpack("<16H", pal_file.read_bytes()))
            words[0] = 0x0000
            for k in range(1, 16):
                if words[k] == 0:
                    words[k] = 0x0001
            return words

    return median_cut_python(sampled, 15)


def encode_snes_2bpp_tile(tile: Sequence[Sequence[int]]) -> bytes:
    """Encodes an 8x8 pixel tile (values 0..3) into 16-byte SNES 2bpp planar format."""
    out = bytearray(16)
    for y in range(8):
        bp0 = bp1 = 0
        row = tile[y]
        for x in range(8):
            p = row[x] & 3
            bit = 7 - x
            bp0 |= (p & 1) << bit
            bp1 |= ((p >> 1) & 1) << bit
        out[y * 2 + 0] = bp0
        out[y * 2 + 1] = bp1
    return bytes(out)


def encode_snes_4bpp_tile(tile: Sequence[Sequence[int]]) -> bytes:
    """Encodes an 8x8 pixel tile (values 0..15) into 32-byte SNES 4bpp planar format."""
    out = bytearray(32)
    for y in range(8):
        bp0 = bp1 = bp2 = bp3 = 0
        row = tile[y]
        for x in range(8):
            p = row[x] & 15
            bit = 7 - x
            bp0 |= (p & 1) << bit
            bp1 |= ((p >> 1) & 1) << bit
            bp2 |= ((p >> 2) & 1) << bit
            bp3 |= ((p >> 3) & 1) << bit
        out[y * 2 + 0] = bp0
        out[y * 2 + 1] = bp1
        out[16 + y * 2 + 0] = bp2
        out[16 + y * 2 + 1] = bp3
    return bytes(out)


def pack_sc64x64_map(grid_64x64: Sequence[Sequence[int]]) -> bytes:
    """Packs a 64x64 tilemap word grid into SNES 4-quadrant 8,192 B layout (TL, TR, BL, BR)."""
    out = bytearray()
    for qy in (0, 32):
        for qx in (0, 32):
            for ty in range(32):
                row = grid_64x64[qy + ty]
                for tx in range(32):
                    out.extend(struct.pack("<H", row[qx + tx] & 0xFFFF))
    assert len(out) == 8192
    return bytes(out)


def pack_sc64x32_map(grid_32x64: Sequence[Sequence[int]]) -> bytes:
    """Packs a 32-row x 64-col tilemap word grid into SNES 2-page 4,096 B layout (L, R)."""
    out = bytearray()
    for qx in (0, 32):
        for ty in range(32):
            row = grid_32x64[ty]
            for tx in range(32):
                out.extend(struct.pack("<H", row[qx + tx] & 0xFFFF))
    assert len(out) == 4096
    return bytes(out)


# =============================================================================
# Rev B ROM Loader (CRC32-resilient matching ref/cannonball/src/main/roms.cpp)
# =============================================================================
class OutRunRoms:
    def __init__(self, rom_dir: Path) -> None:
        self.rom_dir = rom_dir
        self.rom0 = b""
        self.rom1 = b""
        self.tiles = b""
        self.road = b""
        self.sprites = b""
        self.z80 = b""
        self.pcm = b""
        self.spr_words: List[int] = []
        self.valid = False

    def load(self) -> bool:
        if not self.rom_dir.is_dir():
            return False
        crc_map: Dict[int, Path] = {}
        for p in self.rom_dir.iterdir():
            if not p.is_file():
                continue
            sz = p.stat().st_size
            if 0 < sz <= 0x40000:
                crc = zlib.crc32(p.read_bytes()) & 0xFFFFFFFF
                crc_map[crc] = p

        loaded: Dict[str, bytes] = {}
        for region, (total_size, interleave, specs) in REVB_ROM_SPECS.items():
            buf = bytearray(total_size)
            if region == "pcm":
                buf[:] = b"\x80" * total_size
            for fname, offset, length, expected_crc in specs:
                fpath = self.rom_dir / fname
                if not fpath.is_file():
                    fpath = crc_map.get(expected_crc)
                if fpath is None or not fpath.is_file():
                    return False
                raw = fpath.read_bytes()
                if len(raw) < length:
                    return False
                if interleave == 1:
                    buf[offset : offset + length] = raw[:length]
                else:
                    buf[offset : offset + length * interleave : interleave] = raw[:length]
            loaded[region] = bytes(buf)

        self.rom0 = loaded["rom0"]
        self.rom1 = loaded["rom1"]
        self.tiles = loaded["tiles"]
        self.road = loaded["road"]
        self.sprites = loaded["sprites"]
        self.z80 = loaded["z80"]
        self.pcm = loaded["pcm"]

        # Convert interleaved sprite ROM bytes into 32-bit words matching hwsprites::init()
        nwords = len(self.sprites) // 4
        # Each 4-byte group (d3, d2, d1, d0) -> (d0<<24)|(d1<<16)|(d2<<8)|d3 == little-endian u32!
        self.spr_words = list(struct.unpack(f"<{nwords}I", self.sprites))
        self.valid = True
        return True

    def r8(self, buf: bytes, addr: int) -> int:
        return buf[addr]

    def r16be(self, buf: bytes, addr: int) -> int:
        return struct.unpack_from(">H", buf, addr)[0]

    def r16sbe(self, buf: bytes, addr: int) -> int:
        return struct.unpack_from(">h", buf, addr)[0]

    def r32be(self, buf: bytes, addr: int) -> int:
        return struct.unpack_from(">I", buf, addr)[0]

    def decode_sprite(self, hdr_addr: int) -> Tuple[int, int, List[List[int]]]:
        """Decodes a System 16 sprite frame header from rom0 into a (w, h, 2D nibble grid)."""
        w = self.rom0[hdr_addr + 1]
        h = self.rom0[hdr_addr + 3]
        pitch = self.rom0[hdr_addr + 5]
        bank = self.rom0[hdr_addr + 7] & 3
        off = self.r16be(self.rom0, hdr_addr + 8)
        if w == 0 or h == 0 or pitch == 0:
            return 8, 8, [[0] * 8 for _ in range(8)]
        base = bank * 0x10000
        rows: List[List[int]] = []
        for y in range(h):
            row: List[int] = []
            row_off = (off + y * pitch) & 0xFFFF
            for k in range(pitch):
                word = self.spr_words[base + ((row_off + k) & 0xFFFF)]
                for sh in (28, 24, 20, 16, 12, 8, 4, 0):
                    p = (word >> sh) & 0xF
                    row.append(0 if (p == 0 or p == 15) else p)
                if (word & 0x000000F0) == 0x000000F0:
                    break
            if len(row) < w:
                row.extend([0] * (w - len(row)))
            rows.append(row[:w])
        return w, h, rows

    def get_sprite_palette_rgb5(self, pal_idx: int) -> List[Tuple[int, int, int]]:
        """Reads 16-entry System 16 sprite palette from rom0 @ 0x14ED8."""
        pal_idx &= 0xFF
        base = 0x14ED8 + pal_idx * 32
        out = [(0, 0, 0)]
        for i in range(1, 16):
            c = self.r16be(self.rom0, base + i * 2)
            out.append(s16_to_rgb5(c))
        return out


# =============================================================================
# Pre-Baked Road 0 (BG2, <= 256 4bpp) & Road 1 (BG3, <= 160 2bpp) Generators
# =============================================================================
def decode_road_rom_rows(road_raw: bytes) -> List[List[int]]:
    """Decodes opr-10185.11 (512x256 2bpp) into 256 rows of values {0,1,2,3,7}."""
    rows: List[List[int]] = []
    for y in range(256):
        src = y * 0x40
        row = [0] * 512
        for x in range(512):
            b0 = (road_raw[src + (x >> 3)] >> (~x & 7)) & 1
            b1 = (road_raw[src + (x >> 3) + 0x4000] >> (~x & 7)) & 1
            v = b0 | (b1 << 1)
            if 248 <= x < 256 and v == 3:
                v = 7
            row[x] = v
        rows.append(row)
    return rows


def scale_road_row_x(row: Sequence[int], x_scale: float = 0.80) -> List[int]:
    """
    Centers opr-10185.11 (symmetric around x=251.5) onto SNES tilemap center x=255.5
    (between pixels 255 and 256, i.e. exact X=256 center) and scales horizontally by
    x_scale (320->256 aspect correction) preserving exact left/right H-flip symmetry.
    """
    out = [3] * 512
    for x in range(256):
        dx = 255.5 - x  # distance from SNES center (0.5, 1.5, ..., 255.5)
        sx_l = int(round(251.5 - dx / x_scale))
        sx_r = int(round(251.5 + dx / x_scale))
        v_l = row[sx_l] if 0 <= sx_l < 512 else 3
        v_r = row[sx_r] if 0 <= sx_r < 512 else 3
        # Preserve exact symmetry around 255.5 so SNES H-flip halves tile count losslessly
        out[x] = v_l
        out[511 - x] = v_r if v_r == v_l else v_l
    return out


def generate_synthetic_road_rows(num_rows: int) -> List[List[int]]:
    """Deterministic clean-room OutRun-proportioned 3-lane road trapezoid (centered at X=256)."""
    rows: List[List[int]] = []
    for y in range(num_rows):
        t = y / max(1, num_rows - 1)
        # Half road width grows linearly from 4 px at horizon to 192 px near bottom
        half_w = 4.0 + t * 188.0
        curb_outer = max(1.5, 2.0 + t * 14.0)
        lane_w = max(1.0, 1.0 + t * 4.5)
        lane_inner_pos = half_w * 0.34
        lane_edge_pos = half_w * 0.88
        row = [3] * 512
        x0 = max(0, int(round(255.5 - half_w - curb_outer)))
        x1 = min(511, int(round(255.5 + half_w + curb_outer)))
        for x in range(x0, x1 + 1):
            dx = abs(x - 255.5)
            if dx > half_w + curb_outer:
                row[x] = 3  # Transparent exterior
            elif dx > half_w:
                row[x] = 2  # Outer curb stripe (alternates light/dark)
            elif (
                abs(dx - lane_inner_pos) <= lane_w * 0.5
                or abs(dx - lane_edge_pos) <= lane_w * 0.5
            ) and half_w >= 14.0:
                row[x] = 1  # Dashed inner lane dividers (visible on dark stripe rows)
            else:
                row[x] = 0  # Asphalt
        rows.append(row)
    return rows


def deduplicate_tiles_with_flips(
    rows_px: Sequence[Sequence[int]],
    tile_max: int,
    bpp: int,
    palette_light: int,
    palette_dark: int,
    tile_base_idx: int,
) -> Tuple[List[Tuple[Tuple[int, ...], ...]], List[List[int]], List[List[int]]]:
    """
    Converts a (H x 512) indexed image into unique 8x8 tiles (tile 0 guaranteed solid 0)
    with H/V flip deduplication + greedy merge if needed to stay strictly <= tile_max.
    Returns (unique_tiles, light_map_rows, dark_map_rows) where each map row has 64 tilemap words.
    """
    h_tiles = len(rows_px) // 8
    blank_tile = tuple(tuple(0 for _ in range(8)) for _ in range(8))
    tiles: List[Tuple[Tuple[int, ...], ...]] = [blank_tile]
    tile_lookup: Dict[Tuple[Tuple[int, ...], ...], Tuple[int, int]] = {blank_tile: (0, 0)}

    def register_tile(t: Tuple[Tuple[int, ...], ...]) -> Tuple[int, int]:
        if t in tile_lookup:
            return tile_lookup[t]
        idx = len(tiles)
        tiles.append(t)
        hflip = tuple(r[::-1] for r in t)
        vflip = t[::-1]
        hvflip = hflip[::-1]
        # Register all flip variants pointing to canonical tile index + SNES flip flags
        tile_lookup[hvflip] = (idx, 0xC000)
        tile_lookup[vflip] = (idx, 0x8000)
        tile_lookup[hflip] = (idx, 0x4000)
        tile_lookup[t] = (idx, 0x0000)
        return (idx, 0x0000)

    raw_refs: List[List[Tuple[int, int]]] = []
    for ty in range(h_tiles):
        map_row: List[Tuple[int, int]] = []
        for tx in range(64):
            t = tuple(
                tuple(rows_px[ty * 8 + dy][tx * 8 + dx] for dx in range(8))
                for dy in range(8)
            )
            map_row.append(register_tile(t))
        raw_refs.append(map_row)

    # Safety merge if tile count ever exceeded tile_max (keep tile 0 untouched)
    if len(tiles) > tile_max:
        # Compute Hamming distance between tiles and merge closest pairs until <= tile_max
        remap = list(range(len(tiles)))
        active = list(range(1, len(tiles)))
        flat = [[p for r in t for p in r] for t in tiles]
        while len(active) + 1 > tile_max:
            best_pair = (active[0], active[1])
            best_d = 1 << 30
            # Scan adjacent tiles (sorted by pixel density) for O(N) fast merge
            active.sort(key=lambda idx: (sum(1 for p in flat[idx] if p), sum(flat[idx])))
            for i in range(len(active) - 1):
                a, b = active[i], active[i + 1]
                d = sum(1 for x, y in zip(flat[a], flat[b]) if x != y)
                if d < best_d:
                    best_d = d
                    best_pair = (a, b)
                    if d <= 1:
                        break
            keep, drop = best_pair
            active.remove(drop)
            for k in range(len(remap)):
                if remap[k] == drop:
                    remap[k] = keep
        # Compact tiles
        used = [0] + sorted(active)
        compact_idx = {old: new for new, old in enumerate(used)}
        tiles = [tiles[old] for old in used]
        raw_refs = [
            [(compact_idx[remap[idx]], fl) for (idx, fl) in row]
            for row in raw_refs
        ]

    assert len(tiles) <= tile_max, f"Road tile budget exceeded: {len(tiles)} > {tile_max}"

    pal_lt_bits = (palette_light & 7) << 10
    pal_dk_bits = (palette_dark & 7) << 10
    light_rows: List[List[int]] = []
    dark_rows: List[List[int]] = []
    for row in raw_refs:
        light_rows.append([((tile_base_idx + idx) & 0x3FF) | pal_lt_bits | fl for idx, fl in row])
        dark_rows.append([((tile_base_idx + idx) & 0x3FF) | pal_dk_bits | fl for idx, fl in row])

    return tiles, light_rows, dark_rows


def build_road_assets(roms: Optional[OutRunRoms]) -> Dict[str, object]:
    """Builds shared BG2 Road 0 (4bpp, <=256 tiles) & BG3 Road 1 (2bpp, <=160 tiles)."""
    if roms is not None:
        raw_256 = decode_road_rom_rows(roms.road)
        scaled_256 = [scale_road_row_x(r, 0.80) for r in raw_256]
        r224 = [scaled_256[(y * 256) // CB_BG2_ROAD0_ROWS] for y in range(CB_BG2_ROAD0_ROWS)]
        r112 = [scaled_256[(y * 256) // CB_BG3_ROAD1_ROWS] for y in range(CB_BG3_ROAD1_ROWS)]
    else:
        r224 = generate_synthetic_road_rows(CB_BG2_ROAD0_ROWS)
        r112 = generate_synthetic_road_rows(CB_BG3_ROAD1_ROWS)

    # BG2 4bpp pixel index mapping: 3->0 (transp), 0->1 (asphalt), 1->2 (inner stripe), 7->3 (center), 2->4 (outer curb)
    bg2_cmap = {3: 0, 0: 1, 1: 2, 7: 3, 2: 4}
    bg2_rows = [[bg2_cmap.get(v, 0) for v in row] for row in r224]
    bg2_tiles, bg2_lt_rows, bg2_dk_rows = deduplicate_tiles_with_flips(
        bg2_rows, CB_BG2_ROAD0_TILE_MAX, 4, palette_light=2, palette_dark=3, tile_base_idx=CB_BG2_ROAD0_TILE_BASE
    )

    # Assemble BG2 SC_SIZE_64X64 map: rows 0..7 blank (skybox), 8..35 light (28 rows), 36..63 dark (28 rows)
    bg2_grid: List[List[int]] = [[0] * 64 for _ in range(8)]
    bg2_grid.extend(bg2_lt_rows)
    bg2_grid.extend(bg2_dk_rows)
    assert len(bg2_grid) == 64

    bg2_tiles_bin = b"".join(encode_snes_4bpp_tile(t) for t in bg2_tiles)
    bg2_map_bin = pack_sc64x64_map(bg2_grid)

    # BG3 2bpp pixel index mapping: 3->0 (transp), 0/7->1 (asphalt), 1->2 (dashed lane stripes), 2->3 (outer curb)
    bg3_cmap = {3: 0, 0: 1, 7: 1, 1: 2, 2: 3}
    bg3_rows = [[bg3_cmap.get(v, 0) for v in row] for row in r112]
    bg3_tiles, bg3_lt_rows, bg3_dk_rows = deduplicate_tiles_with_flips(
        bg3_rows, CB_BG3_ROAD1_TILE_MAX, 2, palette_light=4, palette_dark=5, tile_base_idx=CB_BG3_ROAD1_TILE_BASE
    )

    # Assemble BG3 SC_SIZE_64X32 map:
    #   rows  0.. 2 (Y=0..23):   CB_HUD_BLANK_TILE ($2100, prio 1, free for top HUD)
    #   rows  3..16 (Y=24..135): Light Road 1 (Pal 4, prio 0)
    #   rows 17..30 (Y=136..247): Dark Road 1 (Pal 5, prio 0)
    #   row  31     (Y=248..255): Blank transparent Road 1 tile ($1160, prio 0)
    bg3_grid: List[List[int]] = [[CB_HUD_BLANK_TILE] * 64 for _ in range(3)]
    bg3_grid.extend(bg3_lt_rows)
    bg3_grid.extend(bg3_dk_rows)
    bg3_grid.append([(CB_BG3_ROAD1_TILE_BASE | (4 << 10))] * 64)
    assert len(bg3_grid) == 32

    bg3_tiles_bin = b"".join(encode_snes_2bpp_tile(t) for t in bg3_tiles)
    bg3_map_bin = pack_sc64x32_map(bg3_grid)

    return {
        "bg2_road0_tiles": bg2_tiles_bin,
        "bg2_road0_tile_count": len(bg2_tiles),
        "bg2_road0_map": bg2_map_bin,
        "bg3_road1_tiles": bg3_tiles_bin,
        "bg3_road1_tile_count": len(bg3_tiles),
        "bg3_road1_map": bg3_map_bin,
    }


# =============================================================================
# Stage Skyboxes (512x64, BG2 tiles 0..127, Pal 4..7) & Stage Palettes
# =============================================================================
def build_s16_tilemap_pal_for_stage(roms: OutRunRoms, stage_order_val: int) -> List[int]:
    """Reproduces OTiles::setup_palette_hud + setup_palette_tilemap + init_tilemap_palette."""
    pal = [0] * 4096
    for i in range(64):
        pal[i] = roms.r16be(roms.rom0, 0x16ED8 + i * 2)
    for i in range(120):
        off = roms.rom0[0x16FD8 + i] << 4
        base = 0x17050 + off
        for c in range(8):
            pal[(8 + i) * 8 + c] = roms.r16be(roms.rom0, base + c * 2)

    def copy_blocks(blocks: int, src: int, dst_pal_addr: int) -> None:
        dst_idx = (dst_pal_addr - 0x120000) // 2
        for b in range(blocks + 1):
            for w in range(8):
                pal[dst_idx + b * 8 + w] = roms.r16be(roms.rom0, src + w * 2)

    TILEMAP_PALS = 0xDF9C
    level = STAGE_MAPPING_USA[stage_order_val]
    patches = {
        0x1E: [(2, TILEMAP_PALS + 0xC0, 0x120780), (0, TILEMAP_PALS + 0x100, 0x1205F0)],
        0x3B: [(0, TILEMAP_PALS + 0x60, 0x1205F0), (1, TILEMAP_PALS + 0x20, 0x1205A0)],
        0x25: [(0, TILEMAP_PALS + 0x60, 0x1205F0), (1, TILEMAP_PALS + 0x20, 0x1205A0)],
        0x2F: [(3, TILEMAP_PALS + 0xE0, 0x120600)],
        0x35: [(3, TILEMAP_PALS, 0x1203C0), (7, TILEMAP_PALS + 0x10, 0x1200C0)],
        0x21: [(3, TILEMAP_PALS + 0x120, 0x120600), (1, TILEMAP_PALS + 0x130, 0x1206C0)],
        0x32: [(1, TILEMAP_PALS + 0xF0, 0x1202A0), (2, TILEMAP_PALS + 0x40, 0x120780)],
        0x23: [(1, TILEMAP_PALS + 0x80, 0x1202A0)],
        0x38: [(1, TILEMAP_PALS + 0x110, 0x1206C0), (1, TILEMAP_PALS + 0x30, 0x120780)],
        0x22: [(3, TILEMAP_PALS + 0x50, 0x120600), (7, TILEMAP_PALS + 0x90, 0x1200C0)],
        0x26: [(1, TILEMAP_PALS + 0xD0, 0x1202A0), (1, TILEMAP_PALS + 0xB0, 0x120720), (0, TILEMAP_PALS + 0xB0, 0x1207B0)],
    }
    for blocks, src, dst in patches.get(level, []):
        copy_blocks(blocks, src, dst)
    return pal


def unpack_s16_rle_layer(roms: OutRunRoms, src_addr: int, height_tiles: int, num_pages: int) -> List[List[List[int]]]:
    pages = [[[0] * 64 for _ in range(32)] for _ in range(num_pages)]
    a = src_addr
    for pg in range(num_pages):
        row_y = 31
        for _ in range(height_tiles):
            x = 0
            while x < 64:
                data = roms.r16be(roms.rom0, a)
                a += 2
                if data == 0:
                    val = roms.r16be(roms.rom0, a)
                    a += 2
                    cnt = roms.r16be(roms.rom0, a)
                    a += 2
                    for _ in range(cnt + 1):
                        if x < 64 and 0 <= row_y < 32:
                            pages[pg][row_y][x] = val
                        x += 1
                        if x >= 64:
                            break
                else:
                    if 0 <= row_y < 32:
                        pages[pg][row_y][x] = data
                    x += 1
            row_y -= 1
    return pages


def quantize_skybox_to_bg2(
    rgb5_grid_64x512: List[List[Optional[Tuple[int, int, int]]]],
) -> Tuple[List[List[int]], bytes, bytes, int]:
    """
    Quantizes a 64x512 RGB555 skybox image (None = transparent) into:
      - 4 SNES 4bpp palettes (BG2 Pal 4..7, 16 words each)
      - <= 128 unique 4bpp tiles (tile 0 guaranteed solid transparent)
      - 1,024 B map (512 B Page 0 rows 0..7 + 512 B Page 1 rows 0..7)
    """
    # Partition 64x8 tiles into 4 vertical/hue clusters for BG2 Pal 4..7
    # Cluster by tile average luminance/hue (simple 4-bucket k-means on 8x8 tile avg RGB)
    tile_rgb_list: List[List[Optional[Tuple[int, int, int]]]] = []
    tile_colors_by_row_band: List[List[Tuple[int, int, int]]] = [[], [], [], []]

    for ty in range(8):
        band = ty // 2  # 4 bands of 2 tile rows each -> naturally groups clouds/peaks/coast/horizon
        for tx in range(64):
            pxs: List[Optional[Tuple[int, int, int]]] = []
            for dy in range(8):
                row = rgb5_grid_64x512[ty * 8 + dy]
                for dx in range(8):
                    c = row[tx * 8 + dx]
                    pxs.append(c)
                    if c is not None:
                        tile_colors_by_row_band[band].append(c)
            tile_rgb_list.append(pxs)

    all_opaque = [c for band_c in tile_colors_by_row_band for c in band_c]
    subpals_bgr: List[List[int]] = []
    subpals_rgb5: List[List[Tuple[int, int, int]]] = []
    for b in range(4):
        src_c = tile_colors_by_row_band[b] if tile_colors_by_row_band[b] else all_opaque
        pal_w = median_cut_python(src_c, 15)
        subpals_bgr.append(pal_w)
        subpals_rgb5.append([bgr555_to_rgb5(w) for w in pal_w])

    # Assign each 8x8 tile to the best-fitting subpalette among Pal 4..7
    blank_tile = tuple(tuple(0 for _ in range(8)) for _ in range(8))
    tiles: List[Tuple[Tuple[int, ...], ...]] = [blank_tile]
    tile_rgb_reps: List[List[Tuple[int, int, int]]] = [[(0, 0, 0)] * 64]
    tile_lookup: Dict[Tuple[Tuple[int, ...], ...], Tuple[int, int]] = {blank_tile: (0, 0)}

    grid_words = [[0] * 64 for _ in range(8)]

    for ty in range(8):
        for tx in range(64):
            pxs = tile_rgb_list[ty * 64 + tx]
            if all(p is None for p in pxs):
                grid_words[ty][tx] = (4 << 10) | 0  # Pal 4, transparent tile 0
                continue
            best_p = 0
            best_err = 1 << 30
            best_indices: List[int] = []
            for p_idx in range(4):
                pal_r = subpals_rgb5[p_idx]
                err = 0
                idxs = [0] * 64
                for k, c in enumerate(pxs):
                    if c is None:
                        idxs[k] = 0
                    else:
                        ci = nearest_pal_index(c, pal_r)
                        idxs[k] = ci
                        err += color_dist2(c, pal_r[ci])
                if err < best_err:
                    best_err = err
                    best_p = p_idx
                    best_indices = idxs
                    if err == 0:
                        break
            t = tuple(tuple(best_indices[dy * 8 : dy * 8 + 8]) for dy in range(8))
            if t in tile_lookup:
                tidx, fl = tile_lookup[t]
            else:
                tidx = len(tiles)
                tiles.append(t)
                pal_r = subpals_rgb5[best_p]
                tile_rgb_reps.append([(0, 0, 0) if i == 0 else pal_r[i] for i in best_indices])
                hflip = tuple(r[::-1] for r in t)
                vflip = t[::-1]
                hvflip = hflip[::-1]
                tile_lookup[hvflip] = (tidx, 0xC000)
                tile_lookup[vflip] = (tidx, 0x8000)
                tile_lookup[hflip] = (tidx, 0x4000)
                tile_lookup[t] = (tidx, 0x0000)
                fl = 0x0000
            grid_words[ty][tx] = ((4 + best_p) << 10) | fl | tidx

    # Greedy RGB tile-pair merge if unique tile count > 128 (VRAM $8000..$8FFF cap)
    if len(tiles) > CB_BG2_SKY_TILE_MAX:
        # Compute per-tile feature vector (4x4 downsampled RGB averages) for fast merge
        def tile_sig(rep: List[Tuple[int, int, int]]) -> Tuple[int, ...]:
            sig = []
            for by in range(0, 8, 2):
                for bx in range(0, 8, 2):
                    pts = [rep[(by + dy) * 8 + (bx + dx)] for dy in range(2) for dx in range(2)]
                    sig.append(sum(p[0] for p in pts) // 4)
                    sig.append(sum(p[1] for p in pts) // 4)
                    sig.append(sum(p[2] for p in pts) // 4)
            return tuple(sig)

        sigs = [tile_sig(r) for r in tile_rgb_reps]
        remap = list(range(len(tiles)))
        active = list(range(1, len(tiles)))
        while len(active) + 1 > CB_BG2_SKY_TILE_MAX:
            # Sort by total brightness + top/bottom delta to find near-duplicates quickly
            active.sort(key=lambda i: (sum(sigs[i][:24]), sum(sigs[i][24:])))
            best_d = 1 << 30
            best_pair = (active[0], active[1])
            window = min(8, len(active) - 1)
            for i in range(len(active)):
                a = active[i]
                sa = sigs[a]
                for j in range(i + 1, min(len(active), i + 1 + window)):
                    b = active[j]
                    sb = sigs[b]
                    d = sum((x - y) * (x - y) for x, y in zip(sa, sb))
                    if d < best_d:
                        best_d = d
                        best_pair = (a, b)
                        if d == 0:
                            break
                if best_d == 0:
                    break
            keep, drop = best_pair
            active.remove(drop)
            for k in range(len(remap)):
                if remap[k] == drop:
                    remap[k] = keep

        used = [0] + sorted(active)
        compact = {old: new for new, old in enumerate(used)}
        tiles = [tiles[old] for old in used]
        for ty in range(8):
            for tx in range(64):
                w = grid_words[ty][tx]
                old_idx = w & 0x3FF
                new_idx = compact[remap[old_idx]]
                grid_words[ty][tx] = (w & 0xFC00) | new_idx

    assert len(tiles) <= CB_BG2_SKY_TILE_MAX
    tiles_bin = b"".join(encode_snes_4bpp_tile(t) for t in tiles)

    # Map layout: [0..511] = Page 0 (cols 0..31, rows 0..7), [512..1023] = Page 1 (cols 32..63, rows 0..7)
    map_bin = bytearray()
    for qx in (0, 32):
        for ty in range(8):
            for tx in range(32):
                map_bin.extend(struct.pack("<H", grid_words[ty][qx + tx]))
    assert len(map_bin) == 1024
    return subpals_bgr, tiles_bin, bytes(map_bin), len(tiles)


def build_synthetic_skybox(stage_idx: int, sky_top: Tuple[int, int, int], sky_hor: Tuple[int, int, int]) -> List[List[Optional[Tuple[int, int, int]]]]:
    """Generates a distinct 64x512 procedural horizon/mountain/cloud skybox per stage."""
    grid: List[List[Optional[Tuple[int, int, int]]]] = [[None] * 512 for _ in range(64)]
    # Distant silhouette theme varies deterministically per stage
    mtn_color = (
        max(2, (sky_hor[0] * 2) // 5 + (stage_idx % 3) * 3),
        max(2, (sky_hor[1] * 2) // 5 + ((stage_idx // 3) % 3) * 3),
        max(3, (sky_hor[2] * 3) // 5 + 4),
    )
    mtn_hi = (min(31, mtn_color[0] + 6), min(31, mtn_color[1] + 6), min(31, mtn_color[2] + 5))
    cloud_col = (min(31, sky_top[0] + 10), min(31, sky_top[1] + 10), min(31, sky_top[2] + 8))
    cloud_sh = (min(31, sky_top[0] + 5), min(31, sky_top[1] + 5), min(31, sky_top[2] + 5))

    for x in range(512):
        # Smooth repeating mountain / coastline ridge (period 256 px)
        ang = (x / 256.0) * 2.0 * math.pi
        ridge = int(
            42
            - 14 * math.sin(ang + stage_idx * 0.7)
            - 7 * math.cos(2.0 * ang + stage_idx * 1.3)
            - 3 * math.sin(4.0 * ang)
        )
        ridge = max(22, min(58, ridge))
        # Cloud puffs in upper band (rows 6..24)
        cloud_y = int(14 + 4 * math.sin(ang * 2.0 + stage_idx))
        cloud_h = int(4 + 3 * math.cos(ang * 3.0 + stage_idx * 0.5))
        for y in range(64):
            if y >= ridge:
                grid[y][x] = mtn_hi if (y - ridge) < 3 else mtn_color
            elif cloud_h > 4 and abs(y - cloud_y) < (cloud_h - 3):
                grid[y][x] = cloud_col if y <= cloud_y else cloud_sh
    return grid


def extract_all_stages(
    roms: Optional[OutRunRoms],
    sfx_studio_jar: Optional[Path],
    tmp_root: Path,
) -> Dict[str, object]:
    """Extracts 15 stage palettes (BG1, BG2, BG3 Road 1, CH3 Backdrop) & 15 skyboxes."""
    stage_bg1_pals: List[List[int]] = []
    stage_bg2_pals: List[List[int]] = []  # 15 x 96 words (Pal 2..7)
    stage_bg3_pals: List[List[int]] = []  # 15 x 8 words (Pal 4 & 5)
    stage_backdrops: List[List[int]] = [] # 15 x 8 words
    stage_sky_tiles: List[bytes] = []
    stage_sky_maps: List[bytes] = []
    stage_sky_counts: List[int] = []

    # Track sprite (type -> (stage_id, pal_src)) mapping discovered from stage scenery tables
    sprite_type_usage: Dict[int, Tuple[int, int]] = {}
    stage_swatch_colors: List[List[Tuple[int, int, int]]] = [[] for _ in range(CB_STAGE_COUNT)]

    if roms is not None:
        # Pre-collect traffic palette colors (shared across all stages)
        shared_pal_indices = [2, 12, 13, 15, 17, 19, 21, 23, 28, 30, 33, 40]
        shared_colors: List[Tuple[int, int, int]] = []
        for pidx in shared_pal_indices:
            p = roms.get_sprite_palette_rgb5(pidx)
            shared_colors.extend(p[1:15])

        # First pass: collect stage road/ground/sky palettes + skyboxes + scenery sprite colors
        for s, so in enumerate(STAGE_ORDER):
            st_off = STAGE_MAPPING_USA[so] << 2
            st_adr = roms.r32be(roms.rom0, 0xE528 + st_off)

            pal_sky_idx = roms.r16be(roms.rom0, roms.r32be(roms.rom0, st_adr + 0))
            sky_adr = roms.r32be(roms.rom0, 0x17590 + pal_sky_idx * 4)
            sky_cols = [roms.r16be(roms.rom0, sky_adr + i * 2) for i in range(64)]

            pal_gnd_idx = roms.r16be(roms.rom0, roms.r32be(roms.rom0, st_adr + 20))
            gnd_adr = roms.r32be(roms.rom0, 0x17350 + pal_gnd_idx * 4)
            gnd_cols = [roms.r16be(roms.rom0, gnd_adr + i * 2) for i in range(16)]

            r_ctr = roms.r32be(roms.rom0, roms.r32be(roms.rom0, st_adr + 4))
            r_str = roms.r32be(roms.rom0, roms.r32be(roms.rom0, st_adr + 8))
            r_side = roms.r32be(roms.rom0, roms.r32be(roms.rom0, st_adr + 12))
            r_road = roms.r32be(roms.rom0, roms.r32be(roms.rom0, st_adr + 16))

            road_lt = s16_to_bgr555(r_road >> 16)
            road_dk = s16_to_bgr555(r_road & 0xFFFF)
            stripe_lt = s16_to_bgr555(r_str >> 16)
            stripe_dk = s16_to_bgr555(r_str & 0xFFFF)
            side_lt = s16_to_bgr555(r_side >> 16)
            side_dk = s16_to_bgr555(r_side & 0xFFFF)
            center_lt = s16_to_bgr555(r_ctr >> 16)
            center_dk = s16_to_bgr555(r_ctr & 0xFFFF)

            # CH3 backdrop colors (8 words matching CannonballSceneDesc +3C..+44)
            stage_backdrops.append([
                s16_to_bgr555(sky_cols[47], opaque=False),  # +00 sky_col_top
                s16_to_bgr555(sky_cols[20], opaque=False),  # +02 sky_col_mid
                s16_to_bgr555(sky_cols[0], opaque=False),   # +04 sky_col_horizon
                s16_to_bgr555(gnd_cols[0], opaque=False),   # +06 gnd_col_light
                s16_to_bgr555(gnd_cols[8], opaque=False),   # +08 gnd_col_dark
                s16_to_bgr555(sky_cols[31], opaque=False),  # +0A sky_upper_mid
                s16_to_bgr555(sky_cols[10], opaque=False),  # +0C sky_lower_mid
                0x0000,                                     # +0E reserved
            ])

            # BG3 Road 1 palettes (Pal 4 light, Pal 5 dark — RGB-matched to BG2 Pal 2/3: asphalt, lane stripes, outer curb)
            stage_bg3_pals.append([
                0x0000, road_lt, stripe_lt, side_lt,
                0x0000, road_dk, stripe_dk, side_dk,
            ])

            # Decode authentic OutRun stage skybox across all 3 pages (192x8 tiles = 1536x64)
            # and choose the most seamless horizontally-wrapping 64-tile (512x64) scenic window.
            s16_tpal = build_s16_tilemap_pal_for_stage(roms, so)
            idx = roms.rom0[0x17E84 + so]
            taddr = 0x17EAC + idx * 12
            fg_h, bg_h = roms.rom0[taddr], roms.rom0[taddr + 1]
            fg_a, bg_a = roms.r32be(roms.rom0, taddr + 2), roms.r32be(roms.rom0, taddr + 6)
            fg_pages = unpack_s16_rle_layer(roms, fg_a, fg_h, 4)
            bg_pages = unpack_s16_rle_layer(roms, bg_a, bg_h, 3)

            pano_w = 192 * 8
            pano: List[List[Optional[Tuple[int, int, int]]]] = [[None] * pano_w for _ in range(64)]
            for pg in range(3):
                for layer_page in (bg_pages[pg], fg_pages[pg]):
                    for ty in range(8):
                        src_row = 24 + ty
                        for tx in range(64):
                            word = layer_page[src_row][tx]
                            code = word & 0x1FFF
                            if code == 0:
                                continue
                            colour = (word >> 6) & 0x7F
                            pal_base = colour << 3
                            t_off = code * 8
                            gx = (pg * 64 + tx) * 8
                            for dy in range(8):
                                p0 = roms.tiles[t_off + dy]
                                p1 = roms.tiles[t_off + dy + 0x10000]
                                p2 = roms.tiles[t_off + dy + 0x20000]
                                dst_row = pano[ty * 8 + dy]
                                for dx in range(8):
                                    bit = 7 - dx
                                    pix = ((p0 >> bit) & 1) | (((p1 >> bit) & 1) << 1) | (((p2 >> bit) & 1) << 2)
                                    if pix != 0:
                                        s16_c = s16_tpal[(pal_base + pix) & 0xFFF]
                                        dst_row[gx + dx] = s16_to_rgb5(s16_c)

            # Pick 64-tile (512 px) window minimizing wrap seam across x=0/x=511 while keeping skyline detail
            best_st_tx = 0
            best_score = 1 << 60
            for st_tx in range(192 - 64 + 1):
                lx = st_tx * 8
                rx = (st_tx + 64) * 8 - 1
                seam_err = 0
                for y in range(64):
                    a, b = pano[y][lx], pano[y][rx]
                    if (a is None) != (b is None):
                        seam_err += 4000 if y < 48 else 400
                    elif a is not None and b is not None:
                        seam_err += color_dist2(a, b) * (4 if y < 48 else 1)
                scenic = sum(1 for y in range(0, 48, 2) for x in range(lx, rx + 1, 4) if pano[y][x] is not None)
                # Strongly penalize empty-sky crops when scenic clouds/mountains exist, and strongly penalize wrap seams
                score = seam_err - min(scenic, 1200) * 6
                if score < best_score:
                    best_score = score
                    best_st_tx = st_tx

            sx0 = best_st_tx * 8
            sky_grid: List[List[Optional[Tuple[int, int, int]]]] = [
                pano[y][sx0 : sx0 + 512] for y in range(64)
            ]
            # Smoothly clear any stray <=8 px edge cloud overhang in upper sky (y < 48) if opposite wrap edge is open sky
            for y in range(48):
                row = sky_grid[y]
                if row[0] is None and row[511] is not None:
                    for x in range(504, 512):
                        row[x] = None
                elif row[511] is None and row[0] is not None:
                    for x in range(0, 8):
                        row[x] = None

            sky_subpals, sky_tbin, sky_mbin, sky_tcnt = quantize_skybox_to_bg2(sky_grid)
            stage_sky_tiles.append(sky_tbin)
            stage_sky_maps.append(sky_mbin)
            stage_sky_counts.append(sky_tcnt)

            # BG2 Pal 2..7 (96 words): Pal 2=Road 0 light, Pal 3=Road 0 dark, Pal 4..7=Skybox
            pal2 = [0x0000, road_lt, stripe_lt, center_lt, side_lt] + [sky_subpals[0][k] for k in range(5, 16)]
            pal3 = [0x0000, road_dk, stripe_dk, center_dk, side_dk] + [sky_subpals[1][k] for k in range(5, 16)]
            bg2_96 = pal2 + pal3 + sky_subpals[0] + sky_subpals[1] + sky_subpals[2] + sky_subpals[3]
            assert len(bg2_96) == 96
            stage_bg2_pals.append(bg2_96)

            # Gather scenery sprite colors for this stage's BG1 unified 15-color palette
            scenery_adr = roms.r32be(roms.rom0, st_adr + 32)
            p = scenery_adr
            stage_pals_seen = set()
            for _ in range(500):
                pos = roms.r16be(roms.rom0, p)
                if pos >= 0xFFFF or pos > 0x1000:
                    break
                pat_idx = roms.rom0[p + 3]
                p += 4
                pat_adr = roms.r32be(roms.rom0, 0x1A43C + pat_idx * 4)
                reload_off = roms.r16be(roms.rom0, pat_adr + 2)
                base = pat_adr + 4
                for off in range(0, reload_off + 8, 8):
                    st = roms.rom0[base + off + 5]
                    sp = roms.rom0[base + off + 7]
                    stage_pals_seen.add(sp)
                    if st not in sprite_type_usage:
                        sprite_type_usage[st] = (s, sp)

            colors: List[Tuple[int, int, int]] = []
            # Weight stage scenery palettes 2x so local foliage/buildings dominate, plus shared traffic colors
            for sp in sorted(stage_pals_seen):
                spal = roms.get_sprite_palette_rgb5(sp)
                non_zero = [c for c in spal[1:15] if c != (0, 0, 0)]
                colors.extend(non_zero)
                colors.extend(non_zero)
            colors.extend(shared_colors)
            stage_swatch_colors[s] = colors

        # Quantize all 15 BG1 stage palettes in parallel via sfx-studio MedianCutQuantizer
        with ThreadPoolExecutor(max_workers=4) as pool:
            futures = [
                pool.submit(quantize_stage_palette_sfx_studio, s, stage_swatch_colors[s], sfx_studio_jar, tmp_root)
                for s in range(CB_STAGE_COUNT)
            ]
            stage_bg1_pals = [f.result() for f in futures]
    else:
        # Clean-room synthetic mode: 15 distinct OutRun-inspired stage color themes
        synth_themes = [
            # (sky_top, sky_hor, gnd_lt, gnd_dk, road_lt, road_dk, curb_lt, curb_dk, accent_a, accent_b)
            ((2, 16, 31), (10, 24, 31), (26, 23, 17), (22, 19, 13), (18, 18, 19), (15, 15, 16), (30, 30, 30), (28, 6, 6), (4, 22, 6), (26, 16, 6)),   # 0 Beach
            ((26, 18, 10), (31, 24, 14), (20, 14, 8), (15, 10, 5), (20, 19, 17), (17, 16, 14), (30, 28, 22), (24, 10, 4), (16, 10, 4), (28, 20, 8)), # 1 Gateway
            ((4, 22, 28), (14, 28, 28), (16, 22, 10), (11, 17, 7), (18, 18, 18), (15, 15, 15), (30, 30, 30), (26, 8, 6), (4, 20, 8), (24, 22, 12)),   # 2 Devil's Canyon
            ((12, 16, 30), (26, 26, 31), (14, 20, 10), (10, 15, 7), (18, 18, 19), (15, 15, 16), (31, 31, 31), (24, 6, 6), (6, 18, 8), (22, 20, 16)),  # 3 Desert
            ((0, 11, 30), (6, 20, 31), (12, 20, 12), (8, 15, 8), (20, 20, 20), (17, 17, 17), (31, 31, 31), (26, 6, 6), (4, 24, 10), (24, 24, 26)),    # 4 Alps
            ((16, 18, 31), (28, 28, 31), (26, 24, 20), (22, 20, 16), (24, 22, 20), (21, 19, 17), (31, 31, 31), (26, 10, 6), (18, 14, 8), (28, 24, 14)), # 5 Cloudy Mtn
            ((6, 14, 30), (16, 22, 31), (24, 18, 12), (19, 14, 9), (20, 20, 18), (17, 17, 15), (31, 29, 26), (26, 8, 6), (10, 18, 6), (26, 14, 8)),   # 6 Wilderness
            ((24, 16, 8), (31, 22, 12), (12, 8, 4), (7, 4, 2), (17, 17, 17), (14, 14, 14), (29, 27, 22), (26, 6, 6), (18, 12, 6), (28, 22, 10)),      # 7 Old Capital
            ((14, 6, 28), (30, 18, 12), (10, 5, 5), (6, 3, 3), (14, 12, 13), (11, 9, 10), (29, 22, 16), (26, 6, 8), (22, 10, 8), (28, 20, 10)),       # 8 Sunset
            ((16, 16, 24), (26, 24, 20), (16, 12, 8), (12, 8, 5), (24, 21, 18), (20, 17, 14), (30, 28, 24), (24, 8, 6), (16, 14, 8), (26, 20, 12)),   # 9 Stone Hill
            ((22, 20, 14), (30, 24, 16), (22, 20, 16), (18, 16, 12), (19, 18, 16), (16, 15, 13), (30, 30, 28), (26, 8, 6), (8, 18, 8), (26, 18, 8)),  # 10 Autobahn
            ((12, 6, 26), (28, 16, 18), (12, 16, 10), (8, 12, 7), (16, 16, 20), (13, 13, 17), (28, 28, 30), (26, 6, 10), (14, 18, 10), (26, 14, 18)), # 11 Lakeside
            ((2, 3, 10), (18, 18, 22), (18, 16, 16), (12, 11, 12), (18, 18, 19), (14, 14, 15), (30, 30, 30), (26, 6, 6), (12, 12, 16), (28, 24, 12)), # 12 Night/Fog
            ((8, 12, 30), (18, 20, 31), (18, 13, 8), (14, 9, 6), (17, 15, 15), (14, 12, 12), (30, 30, 28), (26, 8, 6), (6, 18, 8), (24, 18, 10)),     # 13 Vineyard
            ((3, 20, 31), (14, 26, 31), (16, 20, 8), (11, 15, 5), (19, 19, 19), (16, 16, 16), (31, 31, 31), (28, 6, 6), (4, 24, 8), (28, 22, 6)),     # 14 Goal
        ]
        for s, th in enumerate(synth_themes):
            sky_top, sky_hor, gnd_lt, gnd_dk, road_lt, road_dk, curb_lt, curb_dk, acc_a, acc_b = th
            sky_mid = tuple((a + b) // 2 for a, b in zip(sky_top, sky_hor))
            sky_um = tuple((a * 3 + b) // 4 for a, b in zip(sky_top, sky_hor))
            sky_lm = tuple((a + b * 3) // 4 for a, b in zip(sky_top, sky_hor))

            stage_backdrops.append([
                rgb5_to_bgr555(*sky_top),
                rgb5_to_bgr555(*sky_mid),
                rgb5_to_bgr555(*sky_hor),
                rgb5_to_bgr555(*gnd_lt),
                rgb5_to_bgr555(*gnd_dk),
                rgb5_to_bgr555(*sky_um),
                rgb5_to_bgr555(*sky_lm),
                0x0000,
            ])

            c_rlt = rgb5_to_bgr555(*road_lt)
            c_rdk = rgb5_to_bgr555(*road_dk)
            c_clt = rgb5_to_bgr555(*curb_lt)
            c_cdk = rgb5_to_bgr555(*curb_dk)
            # Authentic OutRun alternating scheme: lane dashes (slot 2) appear on dark rows; outer curbs (slot 4 / BG3 slot 3) alternate
            c_dash_lt = c_rlt
            c_dash_dk = rgb5_to_bgr555(30, 30, 29)

            stage_bg3_pals.append([
                0x0000, c_rlt, c_dash_lt, c_clt,
                0x0000, c_rdk, c_dash_dk, c_cdk,
            ])

            sky_grid = build_synthetic_skybox(s, sky_top, sky_hor)
            sky_subpals, sky_tbin, sky_mbin, sky_tcnt = quantize_skybox_to_bg2(sky_grid)
            stage_sky_tiles.append(sky_tbin)
            stage_sky_maps.append(sky_mbin)
            stage_sky_counts.append(sky_tcnt)

            pal2 = [0x0000, c_rlt, c_dash_lt, c_rlt, c_clt] + [sky_subpals[0][k] for k in range(5, 16)]
            pal3 = [0x0000, c_rdk, c_dash_dk, c_rdk, c_cdk] + [sky_subpals[1][k] for k in range(5, 16)]
            stage_bg2_pals.append(pal2 + pal3 + sky_subpals[0] + sky_subpals[1] + sky_subpals[2] + sky_subpals[3])

            # Unified 15-color BG1 world-sprite palette
            bg1_colors = [
                (2, 2, 3), (8, 8, 10), (18, 18, 20), (30, 30, 30),
                (28, 4, 4), (30, 16, 4), (30, 28, 6), (6, 22, 6),
                (4, 14, 4), (4, 14, 28), (14, 10, 6), (22, 16, 10),
                acc_a, acc_b, (28, 24, 20),
            ]
            stage_bg1_pals.append([0x0000] + [rgb5_to_bgr555(*c) for c in bg1_colors])

    return {
        "bg1_pals": stage_bg1_pals,
        "bg2_pals": stage_bg2_pals,
        "bg3_pals": stage_bg3_pals,
        "backdrops": stage_backdrops,
        "sky_tiles": stage_sky_tiles,
        "sky_maps": stage_sky_maps,
        "sky_counts": stage_sky_counts,
        "sprite_type_usage": sprite_type_usage,
    }


# =============================================================================
# Ferrari & Smoke 4bpp OAM CHR, Metasprites & Dilated 2x1-Mosaic 1-bit Masks
# =============================================================================
def resize_indexed(grid: List[List[int]], dst_w: int, dst_h: int) -> List[List[int]]:
    src_h = len(grid)
    src_w = len(grid[0]) if src_h else 0
    out: List[List[int]] = []
    for y in range(dst_h):
        sy = min(src_h - 1, (y * src_h) // max(1, dst_h))
        srow = grid[sy]
        out.append([srow[min(src_w - 1, (x * src_w) // max(1, dst_w))] for x in range(dst_w)])
    return out


def make_synthetic_ferrari_pose(pose_idx: int) -> List[List[int]]:
    """Generates a clean 70x36 Testarossa rear silhouette for synthetic CI builds."""
    w, h = 70, 36
    grid = [[0] * w for _ in range(h)]
    steer_shift = [-3, 0, 3, -5, -2, 2, -7, -4, 4, -8, 6, 8][pose_idx % 12]
    slope_dy = [1, 0, -1][pose_idx % 3]

    for y in range(h):
        for x in range(w):
            # Cabin / windshield (y=4..14)
            cx = 35 + (steer_shift * (h - y)) // 36
            if 5 + slope_dy <= y < 14 + slope_dy:
                hw = 14 + (y - (5 + slope_dy))
                if abs(x - cx) <= hw:
                    grid[y][x] = 9 if abs(x - cx) < hw - 3 else 3
            # Wide rear deck & side strakes (y=14..27)
            if 14 + slope_dy <= y < 27:
                hw = 27 + min(5, (y - 14) // 2)
                if abs(x - cx) <= hw:
                    # Red body (colors 2..6), rear grille/taillights (11, 12), license plate (7)
                    if 19 <= y <= 23 and abs(x - cx) <= 6:
                        grid[y][x] = 7  # White plate
                    elif 18 <= y <= 22 and 16 <= abs(x - cx) <= 24:
                        grid[y][x] = 12 if (x & 2) else 11  # Taillight / brake lamp
                    elif y < 17:
                        grid[y][x] = 5  # Bright highlight red
                    elif y < 23:
                        grid[y][x] = 3  # Mid red
                    else:
                        grid[y][x] = 2  # Deep shadow red
            # Rear tires (y=26..34)
            if 25 <= y < 35:
                if (cx - 28 <= x <= cx - 15) or (cx + 15 <= x <= cx + 28):
                    grid[y][x] = 14 if ((y + x) & 2) else 15
    return grid


def pack_ferrari_pose_oam(
    grid: List[List[int]],
    pal_index: int = 0,
) -> Tuple[bytes, bytes, List[List[int]]]:
    """
    Packs a Ferrari pose (<= 80x40 px) into:
      - 4bpp CHR <= 1,536 B (Strip 0: tiles $00..$1F for up to 8 16x16 blocks;
        Row 2: tiles $20..$2F for up to 16 8x8 tiles).
      - Metasprite template: 4 B header (.byte count, 0; .word large_mask) +
        count * 4 B (.byte dx, dy, tile, attr with CB_OAM_ATTR_PRIO2=$20).
      - Cropped/packed grid for exact 1-bit GSU mask generation.
    """
    h = len(grid)
    w = len(grid[0]) if h else 0
    # Clamp/scale into max 80x40 while preserving aspect ratio
    if w > 80 or h > 40:
        scale = min(80.0 / w, 40.0 / h)
        grid = resize_indexed(grid, max(8, int(round(w * scale))), max(8, int(round(h * scale))))
        h, w = len(grid), len(grid[0])

    # Pad to multiple of 8
    pw = ((w + 7) // 8) * 8
    ph = ((h + 7) // 8) * 8
    padded = [[0] * pw for _ in range(ph)]
    ox = (pw - w) // 2
    oy = (ph - h) // 2
    for y in range(h):
        padded[oy + y][ox : ox + w] = grid[y]

    # Greedy cover: first place up to 8 non-empty 16x16 blocks (covering top 32 px),
    # then cover all remaining non-empty 8x8 cells with up to 16 8x8 tiles.
    covered = [[False] * (pw // 8) for _ in range(ph // 8)]
    large_blocks: List[Tuple[int, int]] = []  # (bx_px, by_px)

    # Candidate 16x16 blocks scored by number of non-empty 8x8 sub-tiles
    cands: List[Tuple[int, int, int]] = []
    for by in range(0, ph - 8, 16):
        for bx in range(0, pw - 8, 16):
            ty, tx = by // 8, bx // 8
            nz = 0
            for dty in range(2):
                for dtx in range(2):
                    if any(padded[(ty + dty) * 8 + y][(tx + dtx) * 8 + x] != 0 for y in range(8) for x in range(8)):
                        nz += 1
            if nz >= 2:
                cands.append((nz, by, bx))
    cands.sort(key=lambda item: (-item[0], item[1], item[2]))

    for _, by, bx in cands[:8]:
        ty, tx = by // 8, bx // 8
        large_blocks.append((bx, by))
        for dty in range(2):
            for dtx in range(2):
                covered[ty + dty][tx + dtx] = True

    small_tiles: List[Tuple[int, int]] = []
    for ty in range(ph // 8):
        for tx in range(pw // 8):
            if covered[ty][tx]:
                continue
            if any(padded[ty * 8 + y][tx * 8 + x] != 0 for y in range(8) for x in range(8)):
                if len(small_tiles) < 16:
                    small_tiles.append((tx * 8, ty * 8))
                    covered[ty][tx] = True

    # Build 48-tile (1,536 B) CHR buffer matching SNES 16-tile-wide OBJ sheet stride
    blank_chr = bytes(32)
    chr_tiles = [blank_chr] * 48

    def extract_8x8(px: int, py: int) -> bytes:
        t = [
            [padded[py + y][px + x] if (0 <= py + y < ph and 0 <= px + x < pw) else 0 for x in range(8)]
            for y in range(8)
        ]
        return encode_snes_4bpp_tile(t)

    pieces: List[Tuple[int, int, int, int]] = []  # (dx, dy, tile_idx, attr)
    large_mask = 0
    attr = CB_OAM_ATTR_PRIO2 | ((pal_index & 7) << 1)
    cx = pw // 2
    cy = ph // 2

    for i, (bx, by) in enumerate(large_blocks):
        base_tile = i * 2  # $00, $02, $04, ..., $0E
        chr_tiles[base_tile + 0] = extract_8x8(bx, by)
        chr_tiles[base_tile + 1] = extract_8x8(bx + 8, by)
        chr_tiles[base_tile + 16] = extract_8x8(bx, by + 8)
        chr_tiles[base_tile + 17] = extract_8x8(bx + 8, by + 8)
        large_mask |= 1 << i
        pieces.append((bx - cx, by - cy, base_tile, attr))

    for j, (sx, sy) in enumerate(small_tiles):
        tile_idx = 0x20 + j
        chr_tiles[tile_idx] = extract_8x8(sx, sy)
        pieces.append((sx - cx, sy - cy, tile_idx, attr))

    # Trim trailing unused row if no small tiles needed (still 32 tiles = 1024 B or 48 tiles = 1536 B)
    used_tile_count = 48 if small_tiles else 32
    chr_bytes = b"".join(chr_tiles[:used_tile_count])
    assert len(chr_bytes) <= CB_OAM_FERRARI_MAX_BYTES

    meta = bytearray()
    meta.extend(struct.pack("<BBH", len(pieces), 0, large_mask))
    for dx, dy, tid, a in pieces:
        meta.extend(struct.pack("<bbBB", max(-128, min(127, dx)), max(-128, min(127, dy)), tid & 0xFF, a & 0xFF))

    return chr_bytes, bytes(meta), padded


def build_dilated_ferrari_gsu_mask(padded_grid: List[List[int]]) -> Tuple[bytes, int, int, int, int]:
    """
    Converts a Ferrari pose pixel silhouette into a dilated 2x1-mosaic 1-bit cutout mask
    in 256x96 interleaved GSU plot space!
      - Screen (sx, sy) -> logical lx = sx // 2, GSU y = sy // 2, GSU x = 2*lx + (sy & 1).
      - Dilated horizontally by +-1 logical pixel (+-2 GSU pixels) for 2x1 mosaic safety.
    Returns (mask_bytes, width_bytes, height_gsu, anchor_lx, anchor_gy).
    """
    sh = len(padded_grid)
    sw = len(padded_grid[0]) if sh else 0
    # Logical width with +1 logical pixel padding on both left & right for dilation
    log_w = (sw + 1) // 2 + 2
    gsu_w = log_w * 2
    gsu_h = (sh + 1) // 2
    w_bytes = (gsu_w + 7) // 8

    # Build logical even/odd occupancy and dilate horizontally by +-1 logical px
    occ_even = [[False] * log_w for _ in range(gsu_h)]
    occ_odd = [[False] * log_w for _ in range(gsu_h)]
    for sy in range(sh):
        gy = sy // 2
        is_odd = (sy & 1) == 1
        target = occ_odd[gy] if is_odd else occ_even[gy]
        row = padded_grid[sy]
        for sx in range(sw):
            if row[sx] != 0:
                lx = (sx // 2) + 1  # +1 for left dilation border
                for dl in (-1, 0, 1):
                    nlx = lx + dl
                    if 0 <= nlx < log_w:
                        target[nlx] = True

    mask = bytearray(w_bytes * gsu_h)
    for gy in range(gsu_h):
        row_off = gy * w_bytes
        for lx in range(log_w):
            if occ_even[gy][lx]:
                gx = lx * 2
                mask[row_off + (gx >> 3)] |= 0x80 >> (gx & 7)
            if occ_odd[gy][lx]:
                gx = lx * 2 + 1
                mask[row_off + (gx >> 3)] |= 0x80 >> (gx & 7)

    anchor_lx = -(log_w // 2)
    anchor_gy = -(gsu_h // 2)
    return bytes(mask), w_bytes, gsu_h, anchor_lx, anchor_gy


def build_oam_assets(roms: Optional[OutRunRoms]) -> Dict[str, object]:
    """Builds cb_oam_pals (256 B), cb_oam_smoke_chr (<=4 KB), Ferrari 4bpp frames, metasprites, and GSU masks."""
    # 1. OAM Palettes (8 x 16 BGR555 words -> CGRAM 128..255)
    # Pal 7: Bottom HUD gauges (tachometer / speedometer / gear) — shared across Rev B & synthetic
    hud_pal7 = [
        0x0000, rgb5_to_bgr555(2, 2, 3), rgb5_to_bgr555(10, 10, 12), rgb5_to_bgr555(20, 20, 22),
        rgb5_to_bgr555(31, 31, 31), rgb5_to_bgr555(31, 4, 4), rgb5_to_bgr555(31, 16, 2), rgb5_to_bgr555(31, 28, 4),
        rgb5_to_bgr555(4, 28, 8), rgb5_to_bgr555(4, 22, 30), rgb5_to_bgr555(18, 4, 4), rgb5_to_bgr555(24, 24, 12),
        rgb5_to_bgr555(6, 7, 11), rgb5_to_bgr555(15, 16, 18), rgb5_to_bgr555(14, 14, 16), rgb5_to_bgr555(31, 31, 18),
    ]
    if roms is not None:
        oam_pal_sources = [2, 4, 10, 9, 65, 182, 40]  # Ferrari norm, brake, man, girl, smoke, water spray, lights
        oam_pals_words: List[int] = []
        for pidx in oam_pal_sources:
            rgb5s = roms.get_sprite_palette_rgb5(pidx)
            oam_pals_words.append(0x0000)
            for c in rgb5s[1:16]:
                v = rgb5_to_bgr555(*c)
                oam_pals_words.append(0x0001 if v == 0 else v)
        oam_pals_words.extend(hud_pal7)
    else:
        base_ferrari = [
            0x0000, rgb5_to_bgr555(2, 1, 1), rgb5_to_bgr555(14, 2, 2), rgb5_to_bgr555(22, 3, 3),
            rgb5_to_bgr555(28, 6, 5), rgb5_to_bgr555(31, 13, 10), rgb5_to_bgr555(31, 22, 20), rgb5_to_bgr555(31, 31, 31),
            rgb5_to_bgr555(16, 18, 22), rgb5_to_bgr555(22, 25, 29), rgb5_to_bgr555(18, 12, 6), rgb5_to_bgr555(28, 16, 2),
            rgb5_to_bgr555(18, 2, 2), rgb5_to_bgr555(3, 3, 4), rgb5_to_bgr555(12, 12, 14), rgb5_to_bgr555(7, 7, 8),
        ]
        brake_ferrari = list(base_ferrari)
        brake_ferrari[12] = rgb5_to_bgr555(31, 6, 4)  # Bright glowing brake lights
        smoke_pal = [0x0000] + [rgb5_to_bgr555(min(31, 14 + i), min(31, 14 + i), min(31, 15 + i)) for i in range(1, 16)]
        spray_pal = [0x0000] + [rgb5_to_bgr555(min(31, 10 + i), min(31, 18 + i), 31) for i in range(1, 16)]
        oam_pals_words = (
            base_ferrari + brake_ferrari + base_ferrari + base_ferrari
            + smoke_pal + spray_pal + hud_pal7 + hud_pal7
        )
    assert len(oam_pals_words) == 128
    oam_pals_bin = struct.pack("<128H", *oam_pals_words)

    # 2. Ferrari 12 poses (CHR + metasprites + dilated 2x1-mosaic GSU cutout masks)
    ferrari_chr_list: List[bytes] = []
    ferrari_meta_blob = bytearray()
    ferrari_meta_offsets: List[int] = []
    ferrari_masks: List[Tuple[bytes, int, int, int, int]] = []

    if roms is not None:
        pose_hdrs: List[int] = []
        # 9 main steering x slope poses (SPRITE_FERRARI_FRAMES = 0x9ECC)
        for i in range(9):
            pose_hdrs.append(roms.r32be(roms.rom0, 0x9ECC + i * 8))
        # 3 skid/drift poses (SPRITE_SKID_FRAMES = 0x9F1C: indices 2, 4, 5)
        for idx in (2, 4, 5):
            pose_hdrs.append(roms.r32be(roms.rom0, 0x9F1C + idx * 8))

        for hdr in pose_hdrs:
            w, h, raw_grid = roms.decode_sprite(hdr)
            # Aspect-correct 320x224 -> 256x192 (0.80x H, 0.857x V) into <= 80x40
            tw = min(80, max(16, int(round(w * 0.80))))
            th = min(40, max(16, int(round(h * 0.857))))
            scaled = resize_indexed(raw_grid, tw, th)
            chr_b, meta_b, padded = pack_ferrari_pose_oam(scaled, pal_index=0)
            ferrari_chr_list.append(chr_b)
            ferrari_meta_offsets.append(len(ferrari_meta_blob))
            ferrari_meta_blob.extend(meta_b)
            ferrari_masks.append(build_dilated_ferrari_gsu_mask(padded))
    else:
        for pose_idx in range(CB_FERRARI_POSE_COUNT):
            grid = make_synthetic_ferrari_pose(pose_idx)
            chr_b, meta_b, padded = pack_ferrari_pose_oam(grid, pal_index=0)
            ferrari_chr_list.append(chr_b)
            ferrari_meta_offsets.append(len(ferrari_meta_blob))
            ferrari_meta_blob.extend(meta_b)
            ferrari_masks.append(build_dilated_ferrari_gsu_mask(padded))

    # 3. Static OAM Smoke, Spray & Bottom HUD Gauge CHR (tiles $80..$C1 -> VRAM $D000, <= 4,096 B)
    # Exact SNES 16-tile-wide OBJ sheet stride for 16x16 smoke/spray frames ($80, $82, ..., $8E):
    #   frame f (0..7) -> TL = $80+2*f, TR = $81+2*f, BL = $90+2*f, BR = $91+2*f
    # Bottom HUD tachometer pips at tiles $C0 (offset 64, Pal 6 dim) and $C1 (offset 65, Pal 7 lit).
    smoke_tiles: List[bytes] = [bytes(32)] * 66
    if roms is not None:
        smoke_tbl = roms.r32be(roms.rom0, 0xACC6)
        spray_tbl = roms.r32be(roms.rom0, 0xAD06)
        pal65_raw = [roms.r16be(roms.rom0, 0x14ED8 + 65 * 32 + i * 2) for i in range(16)]
        pal182_raw = [roms.r16be(roms.rom0, 0x14ED8 + 182 * 32 + i * 2) for i in range(16)]

        def clean_smoke_grid(grid: List[List[int]], pal_raw: List[int]) -> List[List[int]]:
            # Drop OutRun hardware shadow pixels (0xA) and any unpopulated ($0000) palette entries
            # so tire smoke renders as clean white/light-grey puffs with zero black blotches.
            return [
                [0 if (p == 0 or p == 10 or pal_raw[p] == 0) else p for p in row]
                for row in grid
            ]

        frames_16x16: List[List[List[int]]] = []
        for tbl, pal_raw in ((smoke_tbl, pal65_raw), (spray_tbl, pal182_raw)):
            for f in range(4):
                fhdr = roms.r32be(roms.rom0, tbl + f * 8)
                _, _, g = roms.decode_sprite(fhdr)
                g_clean = clean_smoke_grid(g, pal_raw)
                frames_16x16.append(resize_indexed(g_clean, 16, 16))
    else:
        frames_16x16 = []
        for f in range(8):
            rad = 4.0 + (f % 4) * 1.4
            g16 = [[0] * 16 for _ in range(16)]
            for y in range(16):
                for x in range(16):
                    d = math.hypot(x - 7.5, y - 7.5)
                    if d <= rad:
                        g16[y][x] = 15 if d < rad * 0.45 else (10 if d < rad * 0.75 else 5)
            frames_16x16.append(g16)

    for f, g16 in enumerate(frames_16x16[:8]):
        base = f * 2  # $80, $82, ..., $8E
        smoke_tiles[base + 0] = encode_snes_4bpp_tile([[g16[y][x] for x in range(0, 8)] for y in range(0, 8)])
        smoke_tiles[base + 1] = encode_snes_4bpp_tile([[g16[y][x] for x in range(8, 16)] for y in range(0, 8)])
        smoke_tiles[16 + base + 0] = encode_snes_4bpp_tile([[g16[y][x] for x in range(0, 8)] for y in range(8, 16)])
        smoke_tiles[16 + base + 1] = encode_snes_4bpp_tile([[g16[y][x] for x in range(8, 16)] for y in range(8, 16)])

    # Fill spare strip ($A0..$BF, indices 32..63) with clean vertical gauge bar graphics
    for k in range(32):
        level = min(8, (k % 9))
        t = [[(8 if (7 - y) < level else 0) if 1 <= x <= 6 else 0 for x in range(8)] for y in range(8)]
        smoke_tiles[32 + k] = encode_snes_4bpp_tile(t)

    # Tile $C0 (index 64, Pal 6): dim/empty bottom HUD tachometer segment (slot 12 dark slate outline, slot 13 dim gray fill)
    hud_dim_tile = [
        [0,  0,  0,  0,  0,  0,  0,  0],
        [0, 12, 12, 12, 12, 12, 12,  0],
        [0, 12, 13, 13, 13, 13, 12,  0],
        [0, 12, 13, 13, 13, 13, 12,  0],
        [0, 12, 13, 13, 13, 13, 12,  0],
        [0, 12, 13, 13, 13, 13, 12,  0],
        [0, 12, 12, 12, 12, 12, 12,  0],
        [0,  0,  0,  0,  0,  0,  0,  0],
    ]
    # Tile $C1 (index 65, Pal 7): lit bottom HUD tachometer pip (slot 1 dark border, slot 7 yellow highlight, slot 8 bright green body)
    hud_lit_tile = [
        [0,  0,  0,  0,  0,  0,  0,  0],
        [0,  1,  1,  1,  1,  1,  1,  0],
        [0,  1,  7,  7,  7,  7,  1,  0],
        [0,  1,  8,  8,  8,  8,  1,  0],
        [0,  1,  8,  8,  8,  8,  1,  0],
        [0,  1,  8,  8,  8,  8,  1,  0],
        [0,  1,  1,  1,  1,  1,  1,  0],
        [0,  0,  0,  0,  0,  0,  0,  0],
    ]
    smoke_tiles[64] = encode_snes_4bpp_tile(hud_dim_tile)  # OBJ tile $C0 (VRAM $D800)
    smoke_tiles[65] = encode_snes_4bpp_tile(hud_lit_tile)  # OBJ tile $C1 (VRAM $D820)

    smoke_chr_bin = b"".join(smoke_tiles)
    assert len(smoke_chr_bin) <= CB_OAM_SMOKE_MAX_BYTES

    return {
        "oam_pals": oam_pals_bin,
        "oam_smoke_chr": smoke_chr_bin,
        "ferrari_chr_list": ferrari_chr_list,
        "ferrari_meta_blob": bytes(ferrari_meta_blob),
        "ferrari_meta_offsets": ferrari_meta_offsets,
        "ferrari_masks": ferrari_masks,
    }


# =============================================================================
# FX3 Unpacked 1B/Texel Sprite Banks ($48..$6E) & Descriptor Table ($6F)
# =============================================================================
def pack_fx3_sprites(
    roms: Optional[OutRunRoms],
    stage_bg1_pals: List[List[int]],
    sprite_type_usage: Dict[int, Tuple[int, int]],
) -> Tuple[Dict[int, bytes], bytes, int]:
    """
    Packs unpacked 1B/texel sprites ($00=transp, $01..$0F=stage BG1 palette index)
    strictly within 64 KB FX3 banks $48..$6E (never straddling a bank boundary),
    and returns (bank_blobs, cb_sprite_desc_table_bytes, desc_count).
    """
    stage_bg1_rgb5 = [[bgr555_to_rgb5(w) for w in pal] for pal in stage_bg1_pals]

    banks: Dict[int, bytearray] = {FX_SPR_FIRST_BANK: bytearray()}
    cur_bank = FX_SPR_FIRST_BANK

    def alloc_blob(blob: bytes) -> Tuple[int, int]:
        nonlocal cur_bank
        assert len(blob) <= 0x10000, f"Single sprite exceeds 64 KB: {len(blob)}"
        if len(banks[cur_bank]) + len(blob) > 0x10000:
            cur_bank += 1
            assert cur_bank <= FX_SPR_LAST_BANK, "FX3 sprite bank budget ($48..$6E) exceeded!"
            banks[cur_bank] = bytearray()
        off = len(banks[cur_bank])
        banks[cur_bank].extend(blob)
        return cur_bank, off

    desc_entries = bytearray()
    desc_count = 0
    dedup_cache: Dict[Tuple[int, int, int, int, int, int], Tuple[int, int]] = {}

    def emit_desc(bank: int, addr: int, w: int, h: int, ax: int, ay: int, flags: int, meta: int) -> None:
        nonlocal desc_count
        # Exact 16-byte CbSpriteDesc from include/cb_abi.i
        desc_entries.extend(struct.pack("<HHHHhhHH", bank, addr, w, h, ax, ay, flags, meta))
        desc_count += 1

    if roms is not None:
        # 1. All 150 SPRITE_TYPE_TABLE entries (0x11ED2)
        for st_idx in range(150):
            hdr = roms.r32be(roms.rom0, 0x11ED2 + st_idx * 4)
            w, h, grid = roms.decode_sprite(hdr)
            stage_id, pal_src = sprite_type_usage.get(st_idx, (0, 2))
            src_bank = roms.rom0[hdr + 7] & 3
            src_off = roms.r16be(roms.rom0, hdr + 8)
            cache_key = (src_bank, src_off, w, h, stage_id, pal_src)

            if cache_key in dedup_cache:
                rbank, raddr = dedup_cache[cache_key]
            else:
                src_pal_rgb = roms.get_sprite_palette_rgb5(pal_src)
                dst_pal_rgb = stage_bg1_rgb5[stage_id]
                lut = [0] + [nearest_pal_index(src_pal_rgb[i], dst_pal_rgb) for i in range(1, 16)]
                # Unpacked 1B/texel linear row-major buffer
                blob = bytes(lut[p] for row in grid for p in row)
                rbank, raddr = alloc_blob(blob)
                dedup_cache[cache_key] = (rbank, raddr)

            emit_desc(rbank, raddr, w, h, -(w // 2), -h, 0x0080, (stage_id << 8) | st_idx)

        # 2. All 6 traffic vehicles x 8 frames from TRAFFIC_DATA (0x5424)
        traffic_default_pals = [13, 15, 17, 19, 21, 23]
        for veh in range(6):
            pal_src = traffic_default_pals[veh]
            src_pal_rgb = roms.get_sprite_palette_rgb5(pal_src)
            dst_pal_rgb = stage_bg1_rgb5[0]
            lut = [0] + [nearest_pal_index(src_pal_rgb[i], dst_pal_rgb) for i in range(1, 16)]
            for fr in range(8):
                hdr = roms.r32be(roms.rom0, 0x5424 + veh * 0x20 + fr * 4)
                w, h, grid = roms.decode_sprite(hdr)
                src_bank = roms.rom0[hdr + 7] & 3
                src_off = roms.r16be(roms.rom0, hdr + 8)
                cache_key = (src_bank, src_off, w, h, 0, pal_src)
                if cache_key in dedup_cache:
                    rbank, raddr = dedup_cache[cache_key]
                else:
                    blob = bytes(lut[p] for row in grid for p in row)
                    rbank, raddr = alloc_blob(blob)
                    dedup_cache[cache_key] = (rbank, raddr)
                emit_desc(rbank, raddr, w, h, -(w // 2), -h, 0x0082, 0x8000 | (veh << 4) | fr)
    else:
        # Synthetic clean-room world sprites (32 distinct procedural roadside/traffic objects)
        synth_specs = [
            ("palm", 32, 64), ("billboard", 48, 32), ("pillar", 16, 48), ("rock", 32, 24),
            ("bush", 24, 20), ("traffic_porsche", 40, 28), ("traffic_beetle", 36, 26), ("arch", 64, 48),
        ]
        for i in range(32):
            kind, w, h = synth_specs[i % len(synth_specs)]
            col_a = 1 + (i % 14)
            col_b = 1 + ((i + 5) % 14)
            buf = bytearray(w * h)
            for y in range(h):
                for x in range(w):
                    if kind == "palm":
                        trunk = abs(x - w // 2) <= 3 and y >= 18
                        frond = y < 24 and abs(x - w // 2) < (24 - abs(y - 12))
                        buf[y * w + x] = col_b if frond else (col_a if trunk else 0)
                    elif kind in ("billboard", "arch"):
                        border = (x < 3 or x >= w - 3 or y < 3 or y >= h - 3)
                        buf[y * w + x] = col_b if border else col_a
                    else:
                        dx = (x - w / 2.0) / (w / 2.0)
                        dy = (y - h / 2.0) / (h / 2.0)
                        if dx * dx + dy * dy <= 0.92:
                            buf[y * w + x] = col_b if dy < -0.1 else col_a
            rbank, raddr = alloc_blob(bytes(buf))
            emit_desc(rbank, raddr, w, h, -(w // 2), -h, 0x0080, i)

    return {b: bytes(data) for b, data in banks.items()}, bytes(desc_entries), desc_count


# =============================================================================
# SPC700 BRR SFX Extraction & Encoding (SNES_F8..SNES_FF)
# =============================================================================
def write_mono_wav_u8(path: Path, u8_samples: bytes, sample_rate: int = 16000) -> None:
    """Writes unsigned 8-bit SegaPCM data as signed 16-bit mono WAV for brr_encoder."""
    pcm16 = struct.pack(f"<{len(u8_samples)}h", *(((b - 128) << 8) for b in u8_samples))
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm16)


def make_synthetic_sfx_wav(path: Path, sfx_idx: int, sample_rate: int = 16000) -> None:
    """Synthesizes a short clean mono WAV waveform for clean-room CI BRR encoding."""
    n_samples = 1024 if sfx_idx in PCM_LOOPED_INDICES else 1536
    samples: List[int] = []
    base_freq = 160.0 + (sfx_idx % 9) * 55.0
    for i in range(n_samples):
        t = i / sample_rate
        env = 1.0 if sfx_idx in PCM_LOOPED_INDICES else max(0.0, 1.0 - (i / n_samples))
        if sfx_idx in (0, 3, 4, 17):  # Crash / noise burst
            val = math.sin(2.0 * math.pi * (base_freq * (1.0 - 0.5 * i / n_samples)) * t)
            noise = (((i * 1103515245 + 12345) >> 16) & 0x7FFF) / 16384.0 - 1.0
            s = 0.5 * val + 0.5 * noise
        else:
            s = math.sin(2.0 * math.pi * base_freq * t) + 0.3 * math.sin(4.0 * math.pi * base_freq * t)
        samples.append(max(-32767, min(32767, int(s * env * 20000.0))))
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(struct.pack(f"<{len(samples)}h", *samples))


def encode_brr_sfx(
    roms: Optional[OutRunRoms],
    brr_encoder: Optional[Path],
    tmp_root: Path,
) -> Tuple[List[Tuple[str, bytes, int]], bool]:
    """
    Extracts/synthesizes 18 SegaPCM SFX + 1 looped engine wave and encodes via brr_encoder.
    Returns list of (name, brr_bytes, loop_offset_or_0xFFFF).
    """
    sfx_dir = tmp_root / "sfx"
    sfx_dir.mkdir(parents=True, exist_ok=True)
    results: List[Tuple[str, bytes, int]] = []
    used_encoder = False

    def encode_one(name: str, wav_path: Path, looped: bool) -> Tuple[bytes, int]:
        nonlocal used_encoder
        brr_path = sfx_dir / f"{name}.brr"
        if brr_encoder and brr_encoder.is_file():
            cmd = [str(brr_encoder), "-g"]
            if looped:
                cmd.append("-l")
            cmd.extend([str(wav_path), str(brr_path)])
            proc = subprocess.run(cmd, capture_output=True, text=True)
            if proc.returncode == 0 and brr_path.is_file() and brr_path.stat().st_size >= 9:
                used_encoder = True
                data = brr_path.read_bytes()
                return data, (0 if looped else 0xFFFF)
        # Minimal valid 2-block (18 B) BRR silence fallback if brr_encoder unavailable
        end_hdr = 0x03 if looped else 0x01
        return bytes([0x00] * 9 + [end_hdr] + [0x00] * 8), (0 if looped else 0xFFFF)

    if roms is not None:
        for idx, name in enumerate(PCM_SFX_NAMES):
            a = 0xDDD + idx * 4
            start = struct.unpack_from("<H", roms.z80, a)[0]
            end_hi = roms.z80[a + 2]
            flags = roms.z80[a + 3]
            bank_off = (flags & 0x70) << 12
            end_addr = (end_hi + 1) << 8
            raw = roms.pcm[bank_off + start : bank_off + end_addr]
            if len(raw) < 32:
                raw = b"\x80" * 256
            wav_p = sfx_dir / f"{name}.wav"
            write_mono_wav_u8(wav_p, raw, sample_rate=16000)
            brr_b, loop_off = encode_one(name, wav_p, idx in PCM_LOOPED_INDICES)
            results.append((name, brr_b, loop_off))
        # Looped Ferrari engine tone slice from opr-10189.70 (bank 4 = 0x40000)
        eng_wav = sfx_dir / "ENGINE_LOOP.wav"
        write_mono_wav_u8(eng_wav, roms.pcm[0x40000 : 0x41000], sample_rate=16000)
        brr_b, loop_off = encode_one("ENGINE_LOOP", eng_wav, True)
        results.append(("ENGINE_LOOP", brr_b, loop_off))
    else:
        for idx, name in enumerate(PCM_SFX_NAMES + ["ENGINE_LOOP"]):
            wav_p = sfx_dir / f"{name}.wav"
            make_synthetic_sfx_wav(wav_p, idx)
            looped = (idx in PCM_LOOPED_INDICES) or (name == "ENGINE_LOOP")
            brr_b, loop_off = encode_one(name, wav_p, looped)
            results.append((name, brr_b, loop_off))

    return results, used_encoder


# =============================================================================
# MSU-1 Audio Generation (Real YM2151+SegaPCM C++ Synth vs Synthetic CI PCM)
# =============================================================================
def generate_synthetic_msu1(out_dir: Path, prefix: str) -> None:
    """Generates clean-room valid MSU-1 manifest + 4 short looped 44.1 kHz stereo tracks."""
    msu_path = out_dir / f"{prefix}.msu"
    msu_path.write_bytes(b"S-MSU1CBORFX3SYN")

    # 4 distinct 2-second 44.1 kHz S16LE stereo tracks (loop=0, seamless integer periods)
    sample_rate = 44100
    n_frames = sample_rate * 2
    track_chords = [
        (1, [261.63, 329.63, 392.00, 523.25]),  # Track 1: C major synth arpeggio
        (2, [293.66, 369.99, 440.00, 587.33]),  # Track 2: D major
        (3, [329.63, 415.30, 493.88, 659.25]),  # Track 3: E major
        (4, [220.00, 261.63, 329.63, 440.00]),  # Track 4: A minor
    ]
    for tid, freqs in track_chords:
        pcm_path = out_dir / f"{prefix}-{tid}.pcm"
        # Header: "MSU1" + uint32 little-endian loop sample (0)
        buf = bytearray(b"MSU1" + struct.pack("<I", 0))
        step_len = n_frames // 8
        samples = [0] * (n_frames * 2)
        for i in range(n_frames):
            note = freqs[(i // step_len) % len(freqs)]
            # Quantize frequency to integer cycles over 2s for clickless loop
            q_freq = round(note * 2.0) / 2.0
            t = i / sample_rate
            l_val = int(9000.0 * math.sin(2.0 * math.pi * q_freq * t) + 3000.0 * math.sin(4.0 * math.pi * q_freq * t))
            r_val = int(9000.0 * math.sin(2.0 * math.pi * q_freq * t + 0.35) + 3000.0 * math.sin(2.0 * math.pi * (q_freq * 0.5) * t))
            samples[i * 2] = max(-32767, min(32767, l_val))
            samples[i * 2 + 1] = max(-32767, min(32767, r_val))
        buf.extend(struct.pack(f"<{len(samples)}h", *samples))
        pcm_path.write_bytes(bytes(buf))


def ensure_msu1_audio(
    roms: Optional[OutRunRoms],
    rom_dir: Path,
    cannonball_ref: Path,
    out_dir: Path,
    prefix: str,
    max_seconds: float,
    force_regen: bool,
) -> None:
    mode_tag = f"real:{max_seconds}" if roms is not None else "synthetic"
    stamp_path = out_dir / ".msu_stamp"
    expected_files = [out_dir / f"{prefix}.msu"] + [out_dir / f"{prefix}-{i}.pcm" for i in range(1, 5)]

    if (
        not force_regen
        and stamp_path.is_file()
        and stamp_path.read_text().strip() == mode_tag
        and all(p.is_file() and p.stat().st_size > 8 for p in expected_files)
    ):
        print(f"[extract_assets] MSU-1 tracks up-to-date ({mode_tag}); skipping re-synthesis.")
        return

    if roms is None:
        print("[extract_assets] Generating synthetic clean-room MSU-1 audio tracks...")
        generate_synthetic_msu1(out_dir, prefix)
        stamp_path.write_text(mode_tag + "\n")
        return

    # Compile headless tools/synth_msu1.cpp -> gen/synth_msu1 if needed
    synth_bin = out_dir / "synth_msu1"
    synth_src = TOOLS_DIR / "synth_msu1.cpp"
    cb_main = cannonball_ref / "src" / "main"
    need_compile = (not synth_bin.is_file()) or (synth_src.stat().st_mtime > synth_bin.stat().st_mtime)
    if need_compile:
        cxx = shutil.which("clang++") or shutil.which("g++") or "c++"
        cmd = [
            cxx, "-O2", "-std=c++17",
            "-Wno-deprecated-declarations", "-Wno-macro-redefined", "-Wno-unused-value",
            "-I", str(TOOLS_DIR / "shim"),
            "-I", str(cb_main),
            str(synth_src),
            str(cb_main / "hwaudio" / "soundchip.cpp"),
            str(cb_main / "hwaudio" / "ym2151.cpp"),
            str(cb_main / "hwaudio" / "segapcm.cpp"),
            str(cb_main / "engine" / "audio" / "osound.cpp"),
            "-o", str(synth_bin),
        ]
        print("[extract_assets] Compiling headless YM2151 + SegaPCM MSU-1 synthesizer...")
        subprocess.run(cmd, check=True)

    run_cmd = [
        str(synth_bin),
        "--rom-dir", str(rom_dir),
        "--out-dir", str(out_dir),
        "--prefix", prefix,
    ]
    if max_seconds > 0.0:
        run_cmd.extend(["--max-seconds", str(max_seconds)])
    subprocess.run(run_cmd, check=True)
    stamp_path.write_text(mode_tag + "\n")


# =============================================================================
# Assembly Export Manifest Generation (gen/cb_assets.i & gen/cb_assets_rom.s)
# =============================================================================
def write_bin(out_dir: Path, rel_name: str, data: bytes) -> str:
    p = out_dir / "bin" / rel_name
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(data)
    return f"gen/bin/{rel_name}"


def emit_assembly_manifests(
    out_dir: Path,
    synthetic: bool,
    stages: Dict[str, object],
    roads: Dict[str, object],
    oam: Dict[str, object],
    fx_banks: Dict[int, bytes],
    spr_desc_bin: bytes,
    spr_desc_count: int,
    sfx_brrs: List[Tuple[str, bytes, int]],
) -> None:
    """Writes binary banks into gen/bin/ and emits gen/cb_assets.i + gen/cb_assets_rom.s."""
    # Pack Stage Palettes & Backdrops into binary files
    bg1_pals_bin = b"".join(struct.pack("<16H", *p) for p in stages["bg1_pals"])
    bg2_pals_bin = b"".join(struct.pack("<96H", *p) for p in stages["bg2_pals"])
    bg3_pals_bin = b"".join(struct.pack("<8H", *p) for p in stages["bg3_pals"])
    backdrop_bin = b"".join(struct.pack("<8H", *b) for b in stages["backdrops"])

    p_bg1_pals = write_bin(out_dir, "stage_bg1_pals.bin", bg1_pals_bin)
    p_bg2_pals = write_bin(out_dir, "stage_bg2_pals.bin", bg2_pals_bin)
    p_bg3_pals = write_bin(out_dir, "stage_bg3_road1_pals.bin", bg3_pals_bin)
    p_backdrop = write_bin(out_dir, "stage_backdrop_cols.bin", backdrop_bin)

    p_bg2_r0_tiles = write_bin(out_dir, "bg2_road0_tiles.bin", roads["bg2_road0_tiles"])
    p_bg2_r0_map = write_bin(out_dir, "bg2_road0_map.bin", roads["bg2_road0_map"])
    p_bg3_r1_tiles = write_bin(out_dir, "bg3_road1_tiles.bin", roads["bg3_road1_tiles"])
    p_bg3_r1_map = write_bin(out_dir, "bg3_road1_map.bin", roads["bg3_road1_map"])

    # Skyboxes distributed across SNES_F1..SNES_F2 (each stage <= 5 KB -> max 12 stages per 64 KB bank)
    sky_tile_paths: List[str] = []
    sky_map_paths: List[str] = []
    sky_banks: List[str] = []
    cur_sky_bank = 0xF1
    cur_sky_used = 0
    for s in range(CB_STAGE_COUNT):
        tb = stages["sky_tiles"][s]
        mb = stages["sky_maps"][s]
        need = len(tb) + len(mb)
        if cur_sky_used + need > 0x10000:
            cur_sky_bank += 1
            cur_sky_used = 0
        assert cur_sky_bank <= 0xF4, "Skybox assets exceeded SNES_F1..SNES_F4!"
        sky_tile_paths.append(write_bin(out_dir, f"sky_{s:02d}_tiles.bin", tb))
        sky_map_paths.append(write_bin(out_dir, f"sky_{s:02d}_map.bin", mb))
        sky_banks.append(f"SNES_{cur_sky_bank:02X}")
        cur_sky_used += need

    # OAM palettes, smoke CHR, Ferrari frames & metasprites -> SNES_F5..SNES_F7
    p_oam_pals = write_bin(out_dir, "oam_pals.bin", oam["oam_pals"])
    p_oam_smoke = write_bin(out_dir, "oam_smoke_chr.bin", oam["oam_smoke_chr"])
    p_ferrari_meta = write_bin(out_dir, "oam_ferrari_metasprites.bin", oam["ferrari_meta_blob"])
    ferrari_chr_paths: List[str] = []
    for i, chrb in enumerate(oam["ferrari_chr_list"]):
        ferrari_chr_paths.append(write_bin(out_dir, f"oam_ferrari_{i:02d}.chr", chrb))

    # FX3 unpacked sprite banks $48..$6E
    fx_bank_paths: List[Tuple[int, str]] = []
    for bank in sorted(fx_banks.keys()):
        fx_bank_paths.append((bank, write_bin(out_dir, f"fx_spr_{bank:02x}.bin", fx_banks[bank])))

    # FX3 descriptor directory + dilated Ferrari 1-bit masks in Bank $6F
    p_spr_desc = write_bin(out_dir, "fx_sprite_desc_table.bin", spr_desc_bin)
    mask_paths: List[str] = []
    for i, (mbytes, _, _, _, _) in enumerate(oam["ferrari_masks"]):
        mask_paths.append(write_bin(out_dir, f"fx_ferrari_mask_{i:02d}.msk", mbytes))

    # BRR SFX packed cleanly into SNES_F8..SNES_FF (no single BRR crosses 64 KB boundary)
    sfx_bank_assign: List[Tuple[str, str, int, int, str]] = []  # (name, path, size, loop_off, seg)
    cur_sfx_bank = 0xF8
    cur_sfx_used = len(sfx_brrs) * 8 + 64  # Reserve space for cb_sfx_brr_table at start of SNES_F8
    for idx, (sname, sbytes, loop_off) in enumerate(sfx_brrs):
        if cur_sfx_used + len(sbytes) > 0x10000:
            cur_sfx_bank += 1
            cur_sfx_used = 0
        assert cur_sfx_bank <= 0xFF, "BRR SFX exceeded SNES_F8..SNES_FF!"
        spath = write_bin(out_dir, f"sfx_{idx:02d}_{sname.lower()}.brr", sbytes)
        sfx_bank_assign.append((sname, spath, len(sbytes), loop_off, f"SNES_{cur_sfx_bank:02X}"))
        cur_sfx_used += len(sbytes)

    # -------------------------------------------------------------------------
    # Emit gen/cb_assets.i (shared ca65 header with constants & .import decls)
    # -------------------------------------------------------------------------
    inc_lines = [
        "; ==============================================================================",
        "; gen/cb_assets.i — Auto-Generated CannonBall Asset Constants & Symbol Imports",
        "; Generated by tools/extract_assets.py — DO NOT COMMIT (gitignored gen/)",
        "; ==============================================================================",
        "",
        ".ifndef ::__CB_ASSETS_DEFINED__",
        "::__CB_ASSETS_DEFINED__ = 1",
        "",
        f"CB_ASSETS_SYNTHETIC         = {1 if synthetic else 0}",
        f"CB_STAGE_COUNT              = {CB_STAGE_COUNT}",
        "CB_STAGE_BG1_PAL_STRIDE     = 32",
        "CB_STAGE_BG2_PAL_STRIDE     = 192",
        "CB_STAGE_BG3_PAL_STRIDE     = 16",
        "CB_STAGE_BACKDROP_STRIDE    = 16",
        "CB_ASSET_PTR_STRIDE         = 8",
        "",
        f"CB_BG2_ROAD0_TILE_BASE      = {CB_BG2_ROAD0_TILE_BASE}",
        f"CB_BG2_ROAD0_TILE_COUNT     = {roads['bg2_road0_tile_count']}",
        f"CB_BG2_ROAD0_LIGHT_Y        = {CB_BG2_ROAD0_LIGHT_Y}",
        f"CB_BG2_ROAD0_DARK_Y         = {CB_BG2_ROAD0_DARK_Y}",
        f"CB_BG2_ROAD0_ROWS           = {CB_BG2_ROAD0_ROWS}",
        f"CB_BG2_ROAD0_CENTER_X       = {CB_BG2_ROAD0_CENTER_X}",
        "",
        f"CB_BG3_ROAD1_TILE_COUNT     = {roads['bg3_road1_tile_count']}",
        f"CB_BG3_ROAD1_LIGHT_Y        = {CB_BG3_ROAD1_LIGHT_Y}",
        f"CB_BG3_ROAD1_DARK_Y         = {CB_BG3_ROAD1_DARK_Y}",
        f"CB_BG3_ROAD1_ROWS           = {CB_BG3_ROAD1_ROWS}",
        f"CB_BG3_ROAD1_BLANK_Y        = {CB_BG3_ROAD1_BLANK_Y}",
        f"CB_BG3_ROAD1_CENTER_X       = {CB_BG3_ROAD1_CENTER_X}",
        "",
        f"CB_FERRARI_POSE_COUNT       = {CB_FERRARI_POSE_COUNT}",
        f"CB_SPRITE_DESC_COUNT        = {spr_desc_count}",
        f"CB_SFX_COUNT                = {len(sfx_bank_assign)}",
        "",
        "; Bank $6F Table Binary Layouts (CB_ROM_BANK_MASK_DIR):",
        ";   cb_sprite_desc_table  : 16 B CbSpriteDesc entries (cb_abi.i)",
        ";     - Real Rev B (SYNTHETIC=0, 198): 0..149 SPRITE_TYPE_TABLE, 150..197 traffic (6 veh x 8 frames)",
        ";     - Synthetic  (SYNTHETIC=1,  32): cycles [palm, billboard, pillar, rock, bush, porsche, beetle, arch]",
        ";   cb_ferrari_mask_table : 8 B entries (12 poses, dilated 2x1 interleaved GSU 1-bit MSB-first masks)",
        ";     +0: mask_addr (u16 in $6F), +2: width_bytes (u16), +4: height_gsu (u16),",
        ";     +6: lo=anchor_lx (int8 logical X), hi=anchor_gy (int8 GSU Y)",
        "",
        ".ifndef CB_ASSETS_ROM_UNIT",
        "        .import cb_stage_bg1_pals",
        "        .import cb_stage_bg2_pals",
        "        .import cb_stage_bg3_road1_pals",
        "        .import cb_stage_backdrop_cols",
        "        .import cb_stage_sky_tiles_tbl",
        "        .import cb_stage_sky_map_tbl",
        "        .import cb_bg2_road0_tiles, cb_bg2_road0_tiles_end",
        "        .import cb_bg2_road0_map, cb_bg2_road0_map_end",
        "        .import cb_bg3_road1_tiles, cb_bg3_road1_tiles_end",
        "        .import cb_bg3_road1_map, cb_bg3_road1_map_end",
        "        .import cb_oam_pals",
        "        .import cb_oam_smoke_chr, cb_oam_smoke_chr_end",
        "        .import cb_oam_ferrari_frames",
        "        .import cb_oam_ferrari_metasprites",
        "        .import cb_sprite_desc_table",
        "        .import cb_ferrari_mask_table",
        "        .import cb_sfx_brr_table",
        ".endif",
        "",
        ".endif ; __CB_ASSETS_DEFINED__",
        "",
    ]
    (out_dir / "cb_assets.i").write_text("\n".join(inc_lines))

    # -------------------------------------------------------------------------
    # Emit gen/cb_assets_rom.s (links binary banks into exact Map.cfg segments)
    # -------------------------------------------------------------------------
    s_lines = [
        "; ==============================================================================",
        "; gen/cb_assets_rom.s — Auto-Generated CannonBall 4 MB ROM Asset Manifest",
        "; Generated by tools/extract_assets.py — DO NOT COMMIT (gitignored gen/)",
        "; ==============================================================================",
        "",
        "CB_ASSETS_ROM_UNIT = 1",
        '.include "cb_assets.i"',
        "",
        "; Exported symbols locked in Swarm 1 ABI (#4/#6)",
        ".export cb_stage_bg1_pals",
        ".export cb_stage_bg2_pals",
        ".export cb_stage_bg3_road1_pals",
        ".export cb_stage_backdrop_cols",
        ".export cb_stage_sky_tiles_tbl",
        ".export cb_stage_sky_map_tbl",
        ".export cb_bg2_road0_tiles, cb_bg2_road0_tiles_end",
        ".export cb_bg2_road0_map, cb_bg2_road0_map_end",
        ".export cb_bg3_road1_tiles, cb_bg3_road1_tiles_end",
        ".export cb_bg3_road1_map, cb_bg3_road1_map_end",
        ".export cb_oam_pals",
        ".export cb_oam_smoke_chr, cb_oam_smoke_chr_end",
        ".export cb_oam_ferrari_frames",
        ".export cb_oam_ferrari_metasprites",
        ".export cb_sprite_desc_table",
        ".export cb_ferrari_mask_table",
        ".export cb_sfx_brr_table",
        "",
        "; ------------------------------------------------------------------------------",
        "; SNES_F0: Stage Palettes, Backdrops, Skybox Ptr Tables, Shared Road 0 & Road 1",
        "; ------------------------------------------------------------------------------",
        '.segment "SNES_F0"',
        "",
        "cb_stage_bg1_pals:",
        f'        .incbin "{p_bg1_pals}"',
        "cb_stage_bg2_pals:",
        f'        .incbin "{p_bg2_pals}"',
        "cb_stage_bg3_road1_pals:",
        f'        .incbin "{p_bg3_pals}"',
        "cb_stage_backdrop_cols:",
        f'        .incbin "{p_backdrop}"',
        "",
        "cb_stage_sky_tiles_tbl:",
    ]
    for s in range(CB_STAGE_COUNT):
        tb_len = len(stages["sky_tiles"][s])
        t_cnt = stages["sky_counts"][s]
        s_lines.append(
            f"        .word .loword(_cb_sky_{s:02d}_tiles), ^_cb_sky_{s:02d}_tiles, {tb_len}, {t_cnt}"
        )
    s_lines.append("")
    s_lines.append("cb_stage_sky_map_tbl:")
    for s in range(CB_STAGE_COUNT):
        s_lines.append(
            f"        .word .loword(_cb_sky_{s:02d}_map), ^_cb_sky_{s:02d}_map, 512, 1024"
        )
    s_lines.extend([
        "",
        "cb_bg2_road0_tiles:",
        f'        .incbin "{p_bg2_r0_tiles}"',
        "cb_bg2_road0_tiles_end:",
        "",
        "cb_bg2_road0_map:",
        f'        .incbin "{p_bg2_r0_map}"',
        "cb_bg2_road0_map_end:",
        "",
        "cb_bg3_road1_tiles:",
        f'        .incbin "{p_bg3_r1_tiles}"',
        "cb_bg3_road1_tiles_end:",
        "",
        "cb_bg3_road1_map:",
        f'        .incbin "{p_bg3_r1_map}"',
        "cb_bg3_road1_map_end:",
        "",
        "; ------------------------------------------------------------------------------",
        "; SNES_F1..SNES_F4: Per-Stage 64-px BG2 Skybox Tiles (<=128) & Maps (1024 B)",
        "; ------------------------------------------------------------------------------",
    ])
    for s in range(CB_STAGE_COUNT):
        s_lines.extend([
            f'.segment "{sky_banks[s]}"',
            f"_cb_sky_{s:02d}_tiles:",
            f'        .incbin "{sky_tile_paths[s]}"',
            f"_cb_sky_{s:02d}_map:",
            f'        .incbin "{sky_map_paths[s]}"',
        ])

    s_lines.extend([
        "",
        "; ------------------------------------------------------------------------------",
        "; SNES_F5: OAM Palettes, Static Smoke CHR ($D000), Ferrari Frames & Metasprites",
        "; ------------------------------------------------------------------------------",
        '.segment "SNES_F5"',
        "",
        "cb_oam_pals:",
        f'        .incbin "{p_oam_pals}"',
        "",
        "cb_oam_smoke_chr:",
        f'        .incbin "{p_oam_smoke}"',
        "cb_oam_smoke_chr_end:",
        "",
        "cb_oam_ferrari_frames:",
    ])
    for i, chrb in enumerate(oam["ferrari_chr_list"]):
        moff = oam["ferrari_meta_offsets"][i]
        s_lines.append(
            f"        .word .loword(_cb_ferrari_chr_{i:02d}), ^_cb_ferrari_chr_{i:02d}, {len(chrb)}, {moff}"
        )
    s_lines.extend([
        "",
        "cb_oam_ferrari_metasprites:",
        f'        .incbin "{p_ferrari_meta}"',
        "",
    ])
    for i, path in enumerate(ferrari_chr_paths):
        s_lines.append(f"_cb_ferrari_chr_{i:02d}:")
        s_lines.append(f'        .incbin "{path}"')

    s_lines.extend([
        "",
        "; ------------------------------------------------------------------------------",
        "; FX_SPR_48..FX_SPR_6E: Linear Unpacked 1B/Texel FX3 World & Traffic Sprites",
        "; ------------------------------------------------------------------------------",
    ])
    for bank, path in fx_bank_paths:
        s_lines.extend([
            f'.segment "FX_SPR_{bank:02X}"',
            f"_cb_fx_spr_bank_{bank:02x}:",
            f'        .incbin "{path}"',
        ])

    s_lines.extend([
        "",
        "; ------------------------------------------------------------------------------",
        "; FX_MASK_6F: CbSpriteDesc Directory & Dilated 2x1-Mosaic Ferrari 1-Bit Masks",
        "; ------------------------------------------------------------------------------",
        '.segment "FX_MASK_6F"',
        "",
        "cb_sprite_desc_table:",
        f'        .incbin "{p_spr_desc}"',
        "",
        "cb_ferrari_mask_table:",
    ])
    for i, (_, wb, hg, ax, ay) in enumerate(oam["ferrari_masks"]):
        anchor_xy = (ax & 0xFF) | ((ay & 0xFF) << 8)
        s_lines.append(
            f"        .word .loword(_cb_ferrari_msk_{i:02d}), {wb}, {hg}, ${anchor_xy:04X}"
        )
    s_lines.append("")
    for i, path in enumerate(mask_paths):
        s_lines.append(f"_cb_ferrari_msk_{i:02d}:")
        s_lines.append(f'        .incbin "{path}"')

    s_lines.extend([
        "",
        "; ------------------------------------------------------------------------------",
        "; SNES_F8..SNES_FF: SPC700 BRR SFX Table & Encoded Sample Blobs",
        "; ------------------------------------------------------------------------------",
        '.segment "SNES_F8"',
        "",
        "cb_sfx_brr_table:",
    ])
    for idx, (sname, _, sz, loop_off, _) in enumerate(sfx_bank_assign):
        s_lines.append(
            f"        .word .loword(_cb_sfx_brr_{idx:02d}), ^_cb_sfx_brr_{idx:02d}, {sz}, ${loop_off:04X} ; {sname}"
        )
    s_lines.append("")
    for idx, (sname, path, _, _, seg) in enumerate(sfx_bank_assign):
        s_lines.extend([
            f'.segment "{seg}"',
            f"_cb_sfx_brr_{idx:02d}: ; {sname}",
            f'        .incbin "{path}"',
        ])
    s_lines.append("")

    (out_dir / "cb_assets_rom.s").write_text("\n".join(s_lines))


# =============================================================================
# CLI Main Entrypoint
# =============================================================================
def discover_umbrella_root() -> Path:
    # wt-rom-extract/X-GSU/cannonball-sfx/tools -> 4 parents up is umbrella root
    return TOOLS_DIR.parents[3]


def find_first_existing(candidates: Sequence[Path]) -> Optional[Path]:
    for c in candidates:
        if c.is_file():
            return c
    return None


def main(argv: Optional[Sequence[str]] = None) -> int:
    umbrella = discover_umbrella_root()
    project_dir = TOOLS_DIR.parent

    parser = argparse.ArgumentParser(description="Extract and pack CannonBall OutRun Rev B assets for FX3.")
    parser.add_argument("--rom-dir", type=Path, default=umbrella / "outrun")
    parser.add_argument("--out-dir", type=Path, default=project_dir / "gen")
    parser.add_argument("--cannonball-ref", type=Path, default=umbrella / "ref" / "cannonball")
    parser.add_argument(
        "--sfx-studio-jar",
        type=Path,
        default=umbrella / "sfx-studio" / "sfx-studio-cli" / "target" / "sfx-studio-cli-1.0.0-SNAPSHOT-all.jar",
    )
    parser.add_argument("--brr-encoder", type=Path, default=None)
    parser.add_argument("--fallback-synthetic", action="store_true", help="Force deterministic clean-room synthetic mode.")
    parser.add_argument("--msu-prefix", default="CannonBall")
    parser.add_argument("--msu-max-seconds", type=float, default=0.0)
    parser.add_argument("--force-msu", action="store_true")
    args = parser.parse_args(argv)

    out_dir: Path = args.out_dir.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    brr_enc = args.brr_encoder or find_first_existing([
        project_dir.parents[1] / "libSFX" / "tools" / "brrtools" / "bin" / "brr_encoder",
        umbrella / "snes-sfx-demo" / "libSFX" / "tools" / "brrtools" / "bin" / "brr_encoder",
    ])
    sfx_jar = args.sfx_studio_jar if args.sfx_studio_jar and args.sfx_studio_jar.is_file() else None

    roms_obj: Optional[OutRunRoms] = None
    if not args.fallback_synthetic:
        candidate = OutRunRoms(args.rom_dir)
        if candidate.load():
            roms_obj = candidate
            print(f"[extract_assets] Loaded verified 31-file OutRun Rev B ROM set from {args.rom_dir}")
        else:
            print(f"[extract_assets] OutRun Rev B ROMs not found/incomplete in {args.rom_dir}; switching to --fallback-synthetic mode.")
    else:
        print("[extract_assets] Running in explicit --fallback-synthetic clean-room CI mode.")

    synthetic = roms_obj is None

    with tempfile.TemporaryDirectory(prefix="cb_extract_") as td:
        tmp_root = Path(td)

        # 1. Pre-baked BG2 Road 0 & BG3 Road 1 trapezoids
        roads = build_road_assets(roms_obj)

        # 2. 15 Stage Palettes (sfx-studio MedianCutQuantizer for BG1) & 15 Skyboxes
        stages = extract_all_stages(roms_obj, sfx_jar, tmp_root)

        # 3. OAM Ferrari (12 poses), Smoke CHR, Palettes & Dilated 2x1-Mosaic GSU Masks
        oam = build_oam_assets(roms_obj)

        # 4. FX3 Unpacked 1B/Texel Sprite Banks ($48..$6E) & Descriptor Dir ($6F)
        fx_banks, spr_desc_bin, spr_desc_count = pack_fx3_sprites(
            roms_obj, stages["bg1_pals"], stages["sprite_type_usage"]
        )

        # 5. SPC700 BRR SFX (SNES_F8..SNES_FF)
        sfx_brrs, used_brr_enc = encode_brr_sfx(roms_obj, brr_enc, tmp_root)

    # 6. MSU-1 Audio (gen/CannonBall.msu + gen/CannonBall-1..4.pcm)
    ensure_msu1_audio(
        roms_obj, args.rom_dir, args.cannonball_ref, out_dir,
        args.msu_prefix, args.msu_max_seconds, args.force_msu
    )

    # 7. Golden JSON Math Vectors (gen/golden_vectors/)
    gv_dir = out_dir / "golden_vectors"
    gv_summary = gen_golden_vectors.export_golden_vectors(
        gv_dir,
        rom0=roms_obj.rom0 if roms_obj else None,
        rom1=roms_obj.rom1 if roms_obj else None,
        synthetic=synthetic,
    )

    # 8. Emit Assembly Export Manifests (gen/cb_assets.i & gen/cb_assets_rom.s)
    emit_assembly_manifests(
        out_dir, synthetic, stages, roads, oam, fx_banks, spr_desc_bin, spr_desc_count, sfx_brrs
    )

    # 9. Emit JSON build report for automated verification
    fx_total_bytes = sum(len(v) for v in fx_banks.values())
    max_sky_tiles = max(stages["sky_counts"])
    max_ferrari_chr = max(len(c) for c in oam["ferrari_chr_list"])
    total_brr_bytes = sum(len(b) for _, b, _ in sfx_brrs)
    report = {
        "mode": "synthetic" if synthetic else "revb_rom",
        "sfx_studio_quantizer": str(sfx_jar) if (sfx_jar and not synthetic) else "python_fallback",
        "brr_encoder": str(brr_enc) if used_brr_enc else "fallback",
        "budgets": {
            "bg2_sky_tiles_max": max_sky_tiles,
            "bg2_sky_tiles_cap": CB_BG2_SKY_TILE_MAX,
            "bg2_road0_tiles": roads["bg2_road0_tile_count"],
            "bg2_road0_tiles_cap": CB_BG2_ROAD0_TILE_MAX,
            "bg2_total_tiles_worst": max_sky_tiles + roads["bg2_road0_tile_count"],
            "bg2_total_tiles_cap": CB_BG2_SKY_TILE_MAX + CB_BG2_ROAD0_TILE_MAX,
            "bg3_road1_tiles": roads["bg3_road1_tile_count"],
            "bg3_road1_tiles_cap": CB_BG3_ROAD1_TILE_MAX,
            "oam_ferrari_chr_max_bytes": max_ferrari_chr,
            "oam_ferrari_chr_cap_bytes": CB_OAM_FERRARI_MAX_BYTES,
            "oam_smoke_chr_bytes": len(oam["oam_smoke_chr"]),
            "fx_sprite_banks_used": len(fx_banks),
            "fx_sprite_total_bytes": fx_total_bytes,
            "fx_sprite_desc_count": spr_desc_count,
            "sfx_brr_count": len(sfx_brrs),
            "sfx_brr_total_bytes": total_brr_bytes,
        },
        "golden_vectors": gv_summary,
    }
    (out_dir / "asset_report.json").write_text(json.dumps(report, indent=2) + "\n")

    print(
        f"[extract_assets] OK ({report['mode']}): "
        f"BG2 sky<={max_sky_tiles}/{CB_BG2_SKY_TILE_MAX} + Road0={roads['bg2_road0_tile_count']}/{CB_BG2_ROAD0_TILE_MAX} "
        f"(total={max_sky_tiles + roads['bg2_road0_tile_count']}/384), "
        f"BG3 Road1={roads['bg3_road1_tile_count']}/{CB_BG3_ROAD1_TILE_MAX}, "
        f"FX sprites={spr_desc_count} ({fx_total_bytes // 1024} KB in {len(fx_banks)} banks), "
        f"Ferrari CHR<={max_ferrari_chr} B, BRR SFX={len(sfx_brrs)} ({total_brr_bytes // 1024} KB)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
