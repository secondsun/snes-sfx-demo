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
from collections import Counter, defaultdict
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
from typing import Dict, List, Optional, Sequence, Set, Tuple

# Ensure sibling tool modules (gen_golden_vectors) are importable
TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import gen_golden_vectors  # noqa: E402

# =============================================================================
# Hardware & Locked ABI Constants (must stay 100% synced with include/cb_abi.i)
# =============================================================================
CB_STAGE_COUNT = 15
CB_STAGE_SCENE_COUNT = 4        # 4 track scenes per stage (8 base + 7 scene accents)
STAGE0_SCENE1_START_POS = 240   # Matches cb_olevelobjs.s `cmp #240` Scene 0 -> Scene 1 switch
CB_FERRARI_POSE_COUNT = 12

# Authoritative OutRun Rev B ROM table addresses
SPRITE_DEF_PROPS1_ADDR = 0x2B70   # 68 Start-Line entries x 16 B
SPRITE_DEF_PROPS1_COUNT = 68
SPRITE_DEF_PROPS2_ADDR = 0x2FB2   # 64 Goal/Hi-Score entries x 16 B
SPRITE_DEF_PROPS2_COUNT = 64
SPRITE_TYPE_TABLE_ADDR = 0x11ED2  # 150 sprite frame header pointers
SPRITE_TYPE_COUNT = 150
SPRITE_MASTER_TABLE_ADDR = 0x1A43C
ROAD_SEG_TABLE_ADDR = 0xE528
ROAD_SEG_TABLE_END_ADDR = 0xE514
ROAD_SEG_TABLE_SPLIT_ADDR = 0x1DFA4
ROAD_DATA_LOOKUP_ADDR = 0x1224
ROAD_HEIGHT_LOOKUP_ADDR = 0x220A
ROAD_DATA_SPLIT_ADDR = 0x3A33E
ROAD_DATA_BONUS_ADDR = 0x3ACA0

CB_ROAD_END_SEG = 0x79C         # 1948 playable segments per stage (OutRun Rev B)
CB_STAGE_SPLINE_LEN = 2020      # 1948 playable + 72 lookahead segments (8,080 B/stage)
CB_SPLIT_SPLINE_LEN = 512       # Curved Y-fork split spline (2,048 B)
CB_BONUS_SPLINE_LEN = 512       # Bonus finish spline (2,048 B)
TRAFFIC_PROPS_ADDR = 0x4CFA       # 21 entries x 8 B (vehicles 0..5)
TRAFFIC_PROPS_COUNT = 21
TRAFFIC_DATA_ADDR = 0x5424        # 6 vehicles x 8 frames x 4 B
SPRITE_PASS_FRAMES_ADDR = 0xA6EC  # Male + female passenger hair frames
PASS1_OFFSET_ADDR = 0xA6FC        # Male passenger XY offsets per Ferrari pose
PASS2_OFFSET_ADDR = 0xA75C        # Female passenger XY offsets per Ferrari pose

# Locked Stage 0 (Coconut Beach) 8 Pinned Base + 7 Scene-0 Start-Line Accents
STAGE0_PINNED_BASE_RGB5: List[Tuple[int, int, int]] = [
    (1, 1, 1),     # 1: opaque black / outline
    (30, 30, 30),  # 2: bright white (START sign, tower, clouds)
    (22, 23, 24),  # 3: cool light grey / silver
    (0, 13, 8),    # 4: deep palm green
    (2, 22, 2),    # 5: bright palm green
    (24, 19, 15),  # 6: warm sand / light trunk / hut roof
    (18, 13, 10),  # 7: mid trunk brown / warm shadow
    (9, 11, 15),   # 8: dark slate / navy shadow
]
STAGE0_SCENE0_ACCENTS_RGB5: List[Tuple[int, int, int]] = [
    (30, 0, 0),    # 9: signal red (START letters, tower lights)
    (22, 0, 12),   # 10: deep red / magenta crowd & hut trim
    (30, 28, 0),   # 11: signal yellow / gold (lights, flagman)
    (25, 13, 2),   # 12: warm orange / amber accent
    (0, 9, 23),    # 13: royal blue (tower pillars, outfits)
    (0, 22, 26),   # 14: bright cyan / teal (START trim, crowd)
    (30, 25, 21),  # 15: warm skin / cream (flagman, crowds)
]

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
CB_OAM_FERRARI_MAX_BYTES = 2048 # 64 4bpp tiles max per pose ($00..$3F -> VRAM $C000..$C7FF, incl. passengers)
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


_LAB_CACHE: Dict[Tuple[int, int, int], Tuple[float, float, float]] = {}


def rgb5_to_lab(rgb5: Tuple[int, int, int]) -> Tuple[float, float, float]:
    """Converts 5-bit RGB tuple to CIE76 Lab (D65) with memoization."""
    cached = _LAB_CACHE.get(rgb5)
    if cached is not None:
        return cached
    r8, g8, b8 = rgb5_to_rgb8(*rgb5)

    def _lin(c: int) -> float:
        v = c / 255.0
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4

    r, g, b = _lin(r8), _lin(g8), _lin(b8)
    x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047
    y = (0.2126729 * r + 0.7151522 * g + 0.0721750 * b) / 1.00000
    z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883

    def _f(t: float) -> float:
        return t ** (1.0 / 3.0) if t > 0.008856 else (7.787 * t + 16.0 / 116.0)

    fx, fy, fz = _f(x), _f(y), _f(z)
    lab = (116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))
    _LAB_CACHE[rgb5] = lab
    return lab


def lab_dist2(a: Tuple[float, float, float], b: Tuple[float, float, float]) -> float:
    dl = a[0] - b[0]
    da = a[1] - b[1]
    db = a[2] - b[2]
    return dl * dl + da * da + db * db


def nearest_lab_pal_index(rgb5: Tuple[int, int, int], pal_labs: Sequence[Tuple[float, float, float]]) -> int:
    """Finds nearest opaque palette slot (1..len-1) in CIE76 Lab space."""
    lab = rgb5_to_lab(rgb5)
    best_i = 1
    best_d = 1e18
    for i in range(1, len(pal_labs)):
        d = lab_dist2(lab, pal_labs[i])
        if d < best_d:
            best_d = d
            best_i = i
            if d == 0.0:
                break
    return best_i


def quantize_weighted_rgb5_lab(
    weighted_colors: Dict[Tuple[int, int, int], int],
    k: int,
    pinned_first: Optional[List[Tuple[int, int, int]]] = None,
) -> List[Tuple[int, int, int]]:
    """
    Quantizes weighted RGB555 colors into exactly `k` opaque RGB555 centroids
    using median-cut initialization followed by weighted CIE76 Lab k-means refinement.
    """
    out: List[Tuple[int, int, int]] = list(pinned_first) if pinned_first else []
    need = k - len(out)
    if need <= 0:
        return out[:k]

    items = [(c, w) for c, w in weighted_colors.items() if w > 0 and c != (0, 0, 0)]
    if not items:
        while len(out) < k:
            out.append((1, 1, 1))
        return out[:k]

    if len(items) <= need:
        items.sort(key=lambda x: -x[1])
        out.extend(c for c, _ in items)
        while len(out) < k:
            out.append(out[-1] if out else (1, 1, 1))
        return out[:k]

    # Weighted median-cut initialization
    boxes: List[List[Tuple[Tuple[int, int, int], int]]] = [list(items)]
    while len(boxes) < need:
        best_idx = -1
        best_score = -1.0
        best_axis = 0
        for idx, b in enumerate(boxes):
            if len(b) <= 1:
                continue
            rs = [c[0][0] for c in b]
            gs = [c[0][1] for c in b]
            bs = [c[0][2] for c in b]
            rr, rg, rb = max(rs) - min(rs), max(gs) - min(gs), max(bs) - min(bs)
            tw = sum(w for _, w in b)
            rng, ax = (rr, 0) if (rr >= rg and rr >= rb) else ((rg, 1) if (rg >= rr and rg >= rb) else (rb, 2))
            sc = rng * math.sqrt(tw)
            if sc > best_score:
                best_score = sc
                best_idx = idx
                best_axis = ax
        if best_idx < 0:
            break
        box = boxes.pop(best_idx)
        box.sort(key=lambda it: it[0][best_axis])
        half_w = sum(w for _, w in box) * 0.5
        acc = 0
        mid = 1
        for i, (_, w) in enumerate(box):
            acc += w
            if acc >= half_w and i + 1 < len(box):
                mid = i + 1
                break
        boxes.append(box[:mid])
        boxes.append(box[mid:])

    centroids: List[Tuple[int, int, int]] = []
    for box in boxes:
        tw = sum(w for _, w in box)
        ar = max(0, min(31, int(round(sum(c[0] * w for c, w in box) / tw))))
        ag = max(0, min(31, int(round(sum(c[1] * w for c, w in box) / tw))))
        ab = max(0, min(31, int(round(sum(c[2] * w for c, w in box) / tw))))
        if (ar, ag, ab) == (0, 0, 0):
            ar = 1
        centroids.append((ar, ag, ab))

    # 5 iterations of weighted CIE Lab k-means refinement
    item_labs = [(c, w, rgb5_to_lab(c)) for c, w in items]
    for _ in range(5):
        c_labs = [rgb5_to_lab(c) for c in centroids]
        sums = [[0.0, 0.0, 0.0, 0.0] for _ in range(len(centroids))]
        for c, w, lab in item_labs:
            bi = 0
            bd = 1e18
            for ci, clab in enumerate(c_labs):
                d = lab_dist2(lab, clab)
                if d < bd:
                    bd = d
                    bi = ci
            sums[bi][0] += c[0] * w
            sums[bi][1] += c[1] * w
            sums[bi][2] += c[2] * w
            sums[bi][3] += w
        new_c: List[Tuple[int, int, int]] = []
        for ci, s in enumerate(sums):
            if s[3] > 0:
                ar = max(0, min(31, int(round(s[0] / s[3]))))
                ag = max(0, min(31, int(round(s[1] / s[3]))))
                ab = max(0, min(31, int(round(s[2] / s[3]))))
                if (ar, ag, ab) == (0, 0, 0):
                    ar = 1
                new_c.append((ar, ag, ab))
            else:
                new_c.append(centroids[ci])
        if new_c == centroids:
            break
        centroids = new_c

    out.extend(centroids)
    while len(out) < k:
        out.append((1, 1, 1))
    return out[:k]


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

    def decode_sprite(self, hdr_addr: int, strip_shadow: bool = False) -> Tuple[int, int, List[List[int]]]:
        """
        Decodes a System 16 sprite frame header from rom0 into a (w, h, 2D nibble grid).
        When strip_shadow=True (hardware shadow enabled, shadow & 4 != 0), nibble 0xA (10)
        is stripped to 0 (transparent) instead of baking opaque shadow blotches.
        When strip_shadow=False (shadow == 3, e.g. Start Towers 13/119 & Ferrari),
        nibble 0xA is preserved as opaque paint.
        """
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
                    if p == 0 or p == 15 or (strip_shadow and p == 10):
                        row.append(0)
                    else:
                        row.append(p)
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
        # Half road width grows linearly from 4 px at horizon to 112 px near bottom (curbs always visible on 256 px screen)
        half_w = 4.0 + t * 110.0
        curb_outer = max(2.0, 2.0 + t * 10.0)
        lane_w = max(1.0, 1.0 + t * 4.0)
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
        # Sample full rows 0..255 of opr-10185.11 (matching arcade data0=$1FF -> y_rom=255,
        # 0.80x SNES half_w=200 px, asphalt=182.4 px) so Road 0 & Road 1 merge seamlessly
        # into a 6-lane highway at Stage 1 road_width=$00D4 (212 -> half-sep 169.6 px < 182.4 px)!
        r224 = [scaled_256[(y * 255) // (CB_BG2_ROAD0_ROWS - 1)] for y in range(CB_BG2_ROAD0_ROWS)]
        r112 = [scaled_256[(y * 255) // (CB_BG3_ROAD1_ROWS - 1)] for y in range(CB_BG3_ROAD1_ROWS)]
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

    # BG3 2bpp pixel index mapping: 3->0 (transp), 0->1 (asphalt), 1/7->2 (dashed lane & center stripes), 2->3 (outer curb)
    bg3_cmap = {3: 0, 0: 1, 7: 2, 1: 2, 2: 3}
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
# Authentic 15-Stage Rev B Track Splines, Split/Bonus Paths, Curves, W/H & Hills
# =============================================================================
def _pack_spline_from_rom1(roms: OutRunRoms, base_addr: int, count: int) -> bytes:
    """Extracts `count` big-endian (dx, dy) int16 pairs from rom1 as little-endian bytes."""
    buf = bytearray(count * 4)
    rom1 = roms.rom1
    rom_len = len(rom1)
    for i in range(count):
        off = base_addr + i * 4
        if off + 4 <= rom_len:
            dx, dy = struct.unpack_from(">hh", rom1, off)
        else:
            dx, dy = 0, 0x1000
        struct.pack_into("<hh", buf, i * 4, dx, dy)
    return bytes(buf)


def _extract_curve_table_rom0(roms: OutRunRoms, base_addr: int) -> bytes:
    """Extracts rom0 6-byte (pos, curve, type) curve table as little-endian bytes (-1 term)."""
    out = bytearray()
    off = base_addr
    for _ in range(256):
        pos = roms.r16sbe(roms.rom0, off)
        if pos < 0:
            break
        curve = roms.r16sbe(roms.rom0, off + 2)
        rtype = roms.r16sbe(roms.rom0, off + 4)
        out.extend(struct.pack("<hhh", pos, curve, rtype))
        off += 6
    out.extend(struct.pack("<hhh", -1, 0, 0))
    return bytes(out)


def _extract_wh_table_rom0(
    roms: OutRunRoms,
    base_addr: int,
    hm_remap: Dict[int, int],
) -> bytes:
    """Extracts rom0 8-byte (pos, is_width, val, change) table ($7FFF term), remapping height IDs."""
    out = bytearray()
    off = base_addr
    for _ in range(256):
        pos = roms.r16sbe(roms.rom0, off)
        if pos == 0x7FFF or pos < 0:
            break
        is_w = roms.r16sbe(roms.rom0, off + 2)
        val = roms.r16sbe(roms.rom0, off + 4)
        chg = roms.r16sbe(roms.rom0, off + 6)
        if is_w == 0:
            raw_idx = val & 0xFFFF
            if raw_idx not in hm_remap:
                hm_remap[raw_idx] = len(hm_remap)
            val = hm_remap[raw_idx]
        out.extend(struct.pack("<hhhh", pos, is_w, val, chg))
        off += 8
    out.extend(struct.pack("<hhhh", 0x7FFF, 0, 0, 0))
    return bytes(out)


def _extract_heightmap_block_rom1(roms: OutRunRoms, raw_idx: int) -> bytes:
    """Extracts a rom1 ROAD_HEIGHT_LOOKUP entry into normalized little-endian format."""
    h_adr = roms.r32be(roms.rom1, ROAD_HEIGHT_LOOKUP_ADDR + raw_idx * 4)
    ctrl2 = roms.rom1[h_adr]
    step = max(1, roms.rom1[h_adr + 1])
    out = bytearray([ctrl2, step])
    if ctrl2 == 0:
        down_m = max(1, roms.rom1[h_adr + 2])
        up_m = max(1, roms.rom1[h_adr + 3])
        out.extend([down_m, up_m])
        o = h_adr + 4
        for _ in range(200):
            v = roms.r16sbe(roms.rom1, o)
            out.extend(struct.pack("<h", v))
            o += 2
            if v == -1:
                break
    elif ctrl2 in (1, 2, 3):
        delay = roms.r16sbe(roms.rom1, h_adr + 2)
        out.extend(struct.pack("<h", delay))
        o = h_adr + 4
        for _ in range(200):
            v = roms.r16sbe(roms.rom1, o)
            out.extend(struct.pack("<h", v))
            o += 2
            if v == -1:
                break
    elif ctrl2 == 4:
        target_horz = roms.r16sbe(roms.rom1, h_adr + 2)
        out.extend(struct.pack("<h", target_horz))
    else:
        # Unknown fallback -> flat block
        out = bytearray([0, 3, 3, 3])
        for _ in range(7):
            out.extend(struct.pack("<h", 0))
        out.extend(struct.pack("<h", -1))
    return bytes(out)


def _build_synthetic_spline(count: int, curve_events: Sequence[Tuple[int, int, int]]) -> bytes:
    """Generates a deterministic step_len=4096 (dx, dy) spline matching curve_events."""
    buf = bytearray(count * 4)
    theta = 0.0
    ev_idx = 0
    cur_curve = 0
    cur_type = 1
    for i in range(count):
        while ev_idx < len(curve_events) and curve_events[ev_idx][0] <= i:
            _, cur_curve, cur_type = curve_events[ev_idx]
            ev_idx += 1
        # In ORoad: d(theta) > 0 makes dx/dy turn LEFT or RIGHT; verify d0 = cxt*cyd - cyt*cxd
        # Heading (sin(th), cos(th)): increasing th -> turning RIGHT -> rx > 0!
        if cur_type == 2 and cur_curve > 0:
            theta += 0.9 / cur_curve
        elif cur_type == 3 and cur_curve > 0:
            theta -= 0.9 / cur_curve
        dx = int(round(4096.0 * math.sin(theta)))
        dy = int(round(4096.0 * math.cos(theta)))
        struct.pack_into("<hh", buf, i * 4, dx, dy)
    return bytes(buf)


def build_track_assets(roms: Optional[OutRunRoms]) -> Dict[str, object]:
    """
    Extracts all 15 stages' authentic OutRun Rev B rom1/rom0 splines (~0x79C + lookahead),
    ROAD_DATA_SPLIT, ROAD_DATA_BONUS, per-stage curve & width/height tables, and all used
    HEIGHTMAP_DATA blocks (or clean-room synthetic equivalents when roms is None).
    """
    stage_splines: List[bytes] = []
    stage_curves: List[bytes] = []
    stage_whs: List[bytes] = []
    hm_blocks: List[bytes] = []

    if roms is not None:
        hm_remap: Dict[int, int] = {0: 0}  # Compact index 0 always = flat block 0
        for s in range(CB_STAGE_COUNT):
            st_off = STAGE_MAPPING_USA[STAGE_ORDER[s]] << 2
            path_adr = roms.r32be(roms.rom1, ROAD_DATA_LOOKUP_ADDR + st_off)
            seg_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_ADDR + st_off)
            curve_adr = roms.r32be(roms.rom0, seg_adr + 24)
            wh_adr = roms.r32be(roms.rom0, seg_adr + 28)

            stage_splines.append(_pack_spline_from_rom1(roms, path_adr, CB_STAGE_SPLINE_LEN))
            stage_curves.append(_extract_curve_table_rom0(roms, curve_adr))
            stage_whs.append(_extract_wh_table_rom0(roms, wh_adr, hm_remap))

        split_spline = _pack_spline_from_rom1(roms, ROAD_DATA_SPLIT_ADDR, CB_SPLIT_SPLINE_LEN)
        split_curve_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_SPLIT_ADDR + 0)
        split_wh_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_SPLIT_ADDR + 4)
        split_curve = _extract_curve_table_rom0(roms, split_curve_adr)
        split_wh = _extract_wh_table_rom0(roms, split_wh_adr, hm_remap)

        bonus_spline = _pack_spline_from_rom1(roms, ROAD_DATA_BONUS_ADDR, CB_BONUS_SPLINE_LEN)
        bonus0_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_END_ADDR + 0)
        bonus_curve_adr = roms.r32be(roms.rom0, bonus0_adr + 0)
        bonus_wh_adr = roms.r32be(roms.rom0, bonus0_adr + 4)
        bonus_curve = _extract_curve_table_rom0(roms, bonus_curve_adr)
        bonus_wh = _extract_wh_table_rom0(roms, bonus_wh_adr, hm_remap)

        # Build compact heightmap block list ordered by compact index 0..N-1
        rev_map = [0] * len(hm_remap)
        for raw_idx, compact_idx in hm_remap.items():
            rev_map[compact_idx] = raw_idx
        for raw_idx in rev_map:
            hm_blocks.append(_extract_heightmap_block_rom1(roms, raw_idx))
    else:
        # Clean-room synthetic mode with authentic-length 1948-seg courses & curved split
        for s in range(CB_STAGE_COUNT):
            sign_a = 3 if (s % 2 == 0) else 2
            sign_b = 2 if (s % 2 == 0) else 3
            evs = [
                (0, 0, 1),
                (160, 110, sign_a),
                (280, 0, 1),
                (360, 100, sign_b),
                (470, 0, 1),
                (620, 80, sign_a),
                (760, 0, 1),
                (980, 70, sign_b),
                (1160, 0, 1),
                (1420, 90, sign_a),
                (1600, 0, 1),
            ]
            stage_splines.append(_build_synthetic_spline(CB_STAGE_SPLINE_LEN, evs))
            cb = bytearray()
            for p, c, t in evs:
                cb.extend(struct.pack("<hhh", p, c, t))
            cb.extend(struct.pack("<hhh", -1, 0, 0))
            stage_curves.append(bytes(cb))

            wh = bytearray()
            if s == 0:
                wh.extend(struct.pack("<hhhh", 50, 1, 300, 30))
                wh.extend(struct.pack("<hhhh", 240, 0, 1, 0))
                wh.extend(struct.pack("<hhhh", 500, 1, 212, 30))
                wh.extend(struct.pack("<hhhh", 1040, 0, 2, 0))
                wh.extend(struct.pack("<hhhh", 1500, 1, 0, 10))
            else:
                wh.extend(struct.pack("<hhhh", 120, 1, 0, 20))
                wh.extend(struct.pack("<hhhh", 360, 0, 1, 0))
                wh.extend(struct.pack("<hhhh", 1000, 0, 2, 0))
            wh.extend(struct.pack("<hhhh", 0x7FFF, 0, 0, 0))
            stage_whs.append(bytes(wh))

        split_evs = [(0, 0, 1), (63, 61, 3), (160, 0, 1), (265, 61, 2), (362, 0, 1)]
        split_spline = _build_synthetic_spline(CB_SPLIT_SPLINE_LEN, split_evs)
        scb = bytearray()
        for p, c, t in split_evs:
            scb.extend(struct.pack("<hhh", p, c, t))
        scb.extend(struct.pack("<hhh", -1, 0, 0))
        split_curve = bytes(scb)
        split_wh = struct.pack("<hhhh", 0, 0, 0, 0) + struct.pack("<hhhh", 0x7FFF, 0, 0, 0)

        bonus_evs = [(0, 0, 1), (182, 80, 3), (312, 0, 1)]
        bonus_spline = _build_synthetic_spline(CB_BONUS_SPLINE_LEN, bonus_evs)
        bcb = bytearray()
        for p, c, t in bonus_evs:
            bcb.extend(struct.pack("<hhh", p, c, t))
        bcb.extend(struct.pack("<hhh", -1, 0, 0))
        bonus_curve = bytes(bcb)
        bonus_wh = struct.pack("<hhhh", 0, 0, 0, 0) + struct.pack("<hhhh", 0x7FFF, 0, 0, 0)

        # 3 clean synthetic heightmap blocks: 0=flat, 1=crest, 2=dip+crest
        hm0 = bytes([0, 3, 3, 3]) + struct.pack("<8h", 0, 0, 0, 0, 0, 0, 0, -1)
        hm1 = bytes([0, 3, 3, 3]) + struct.pack(
            "<16h", 0, 0, 0, 0, 0, 0, 256, 256, -256, -256, -256, 256, 0, 0, 0, -1
        )
        hm2 = bytes([0, 3, 3, 3]) + struct.pack(
            "<16h", 0, 0, 0, 0, 0, 0, -256, -128, 384, 128, -128, 0, 0, 0, 0, -1
        )
        hm_blocks = [hm0, hm1, hm2]

    return {
        "stage_splines": stage_splines,
        "stage_curves": stage_curves,
        "stage_whs": stage_whs,
        "split_spline": split_spline,
        "split_curve": split_curve,
        "split_wh": split_wh,
        "bonus_spline": bonus_spline,
        "bonus_curve": bonus_curve,
        "bonus_wh": bonus_wh,
        "heightmap_blocks": hm_blocks,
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

    Preserves fine ocean wave & coastline detail by:
      1. Using a single exact lossless 15-color palette whenever <= 15 unique colors
         exist (true for 14/15 OutRun stages!), eliminating cross-palette corruption.
      2. Keying tile deduplication by (pal_idx, tile_pattern) and never merging across
         different subpalettes without preserving palette consistency.
      3. Performing exact 64-pixel orientation-aware (0/H/V/HV) perceptual tile merging
         weighted by screen frequency and 4x horizon/ocean protection (ty >= 6).
    """
    tile_rgb_list: List[List[Optional[Tuple[int, int, int]]]] = []
    tile_colors_by_row_band: List[List[Tuple[int, int, int]]] = [[], [], [], []]
    unique_cols_counter: Counter = Counter()

    for ty in range(8):
        band = ty // 2
        for tx in range(64):
            pxs: List[Optional[Tuple[int, int, int]]] = []
            for dy in range(8):
                row = rgb5_grid_64x512[ty * 8 + dy]
                for dx in range(8):
                    c = row[tx * 8 + dx]
                    pxs.append(c)
                    if c is not None:
                        tile_colors_by_row_band[band].append(c)
                        unique_cols_counter[c] += 1
            tile_rgb_list.append(pxs)

    unique_cols = [c for c, _ in unique_cols_counter.most_common()]
    all_opaque = [c for band_c in tile_colors_by_row_band for c in band_c]

    subpals_bgr: List[List[int]] = []
    subpals_rgb5: List[List[Tuple[int, int, int]]] = []
    single_palette_mode = len(unique_cols) <= 15

    if single_palette_mode:
        # Exact lossless 15-color palette shared across BG2 Pal 4..7 (zero palette mismatch!)
        pal_w = [0x0000]
        for r, g, b in unique_cols:
            v = rgb5_to_bgr555(r, g, b)
            pal_w.append(0x0001 if v == 0 else v)
        while len(pal_w) < 16:
            pal_w.append(0x0001)
        pal_r = [bgr555_to_rgb5(w) for w in pal_w]
        for _ in range(4):
            subpals_bgr.append(list(pal_w))
            subpals_rgb5.append(list(pal_r))
    else:
        for b in range(4):
            src_c = tile_colors_by_row_band[b] if tile_colors_by_row_band[b] else all_opaque
            wc = Counter(src_c)
            pal_rgb = quantize_weighted_rgb5_lab(wc, 15)
            pal_w = [0x0000] + [0x0001 if rgb5_to_bgr555(*c) == 0 else rgb5_to_bgr555(*c) for c in pal_rgb]
            subpals_bgr.append(pal_w)
            subpals_rgb5.append([bgr555_to_rgb5(w) for w in pal_w])

    # Assign each 8x8 tile to the best-fitting subpalette (or unified Pal 4 in single-palette mode)
    blank_tile = tuple(tuple(0 for _ in range(8)) for _ in range(8))
    tiles: List[Tuple[Tuple[int, ...], ...]] = [blank_tile]
    tile_pal_id: List[int] = [0]
    tile_rgb_reps: List[List[Optional[Tuple[int, int, int]]]] = [[None] * 64]
    tile_freq: List[int] = [0]
    tile_weight: List[int] = [1]  # 4 for horizon/ocean rows (ty >= 6), 1 for upper clouds
    tile_lookup: Dict[Tuple[int, Tuple[Tuple[int, ...], ...]], Tuple[int, int]] = {}
    for p_idx in range(4):
        tile_lookup[(p_idx, blank_tile)] = (0, 0)

    grid_words = [[0] * 64 for _ in range(8)]
    p_range = (0,) if single_palette_mode else (0, 1, 2, 3)

    for ty in range(8):
        row_w = 4 if ty >= 6 else 1
        for tx in range(64):
            pxs = tile_rgb_list[ty * 64 + tx]
            if all(p is None for p in pxs):
                grid_words[ty][tx] = (4 << 10) | 0
                continue
            best_p = 0
            best_err = 1 << 30
            best_indices: List[int] = []
            for p_idx in p_range:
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
            key = (best_p, t)
            if key in tile_lookup:
                tidx, fl = tile_lookup[key]
                tile_freq[tidx] += 1
                if row_w > tile_weight[tidx]:
                    tile_weight[tidx] = row_w
            else:
                tidx = len(tiles)
                tiles.append(t)
                tile_pal_id.append(best_p)
                pal_r = subpals_rgb5[best_p]
                tile_rgb_reps.append([None if i == 0 else pal_r[i] for i in best_indices])
                tile_freq.append(1)
                tile_weight.append(row_w)
                hflip = tuple(r[::-1] for r in t)
                vflip = t[::-1]
                hvflip = hflip[::-1]
                tile_lookup[(best_p, hvflip)] = (tidx, 0xC000)
                tile_lookup[(best_p, vflip)] = (tidx, 0x8000)
                tile_lookup[(best_p, hflip)] = (tidx, 0x4000)
                tile_lookup[(best_p, t)] = (tidx, 0x0000)
                fl = 0x0000
            grid_words[ty][tx] = ((4 + best_p) << 10) | fl | tidx

    # Exact 64-pixel orientation-aware tile-pair merge if unique tile count > 128
    # Only merges tiles within the SAME subpalette (zero palette corruption!) and protects ocean rows (ty>=6).
    if len(tiles) > CB_BG2_SKY_TILE_MAX:
        # Precompute 4 flip orientations of flat RGB555 arrays per tile for fast exact comparison
        def _rep_orient(rep: List[Optional[Tuple[int, int, int]]], fl: int) -> List[Optional[Tuple[int, int, int]]]:
            out: List[Optional[Tuple[int, int, int]]] = [None] * 64
            hf = (fl & 0x4000) != 0
            vf = (fl & 0x8000) != 0
            for y in range(8):
                sy = 7 - y if vf else y
                for x in range(8):
                    sx = 7 - x if hf else x
                    out[y * 8 + x] = rep[sy * 8 + sx]
            return out

        def _tile_rgb_err(a: List[Optional[Tuple[int, int, int]]], b: List[Optional[Tuple[int, int, int]]]) -> int:
            err = 0
            for ca, cb in zip(a, b):
                if ca is cb:
                    continue
                if ca is None or cb is None:
                    err += 2400  # Strongly preserve silhouette / transparent sky edges
                else:
                    err += color_dist2(ca, cb)
            return err

        n_orig = len(tiles)
        orients = [[_rep_orient(tile_rgb_reps[i], fl) for fl in (0x0000, 0x4000, 0x8000, 0xC000)] for i in range(n_orig)]
        # Precompute compact 8-row mean luminance+hue signatures for candidate pruning
        row_sigs = []
        for i in range(n_orig):
            rep = tile_rgb_reps[i]
            sig = []
            for y in range(8):
                r_s = g_s = b_s = nz = 0
                for x in range(8):
                    c = rep[y * 8 + x]
                    if c is not None:
                        r_s += c[0]
                        g_s += c[1]
                        b_s += c[2]
                        nz += 1
                sig.append((r_s, g_s, b_s, nz))
            row_sigs.append(sig)

        # remap[i] = (target_tile_idx, xor_flip_bits)
        remap: List[Tuple[int, int]] = [(i, 0) for i in range(n_orig)]
        active: List[int] = list(range(1, n_orig))

        # Precompute pairwise best-orientation error within same subpalette for fast greedy merges
        # Typical n_orig is 130..230, so O(N^2) within same palette is only ~15,000 pairs (< 40 ms!)
        pair_best: Dict[Tuple[int, int], Tuple[int, int]] = {}
        for idx_i in range(len(active)):
            a = active[idx_i]
            pa = tile_pal_id[a]
            ra0 = orients[a][0]
            for idx_j in range(idx_i + 1, len(active)):
                b = active[idx_j]
                if tile_pal_id[b] != pa:
                    continue
                # Fast exact 4-orientation min error (fl_b: orient b to match a)
                best_e = 1 << 30
                best_fl = 0
                for fl_idx, fl_bits in enumerate((0x0000, 0x4000, 0x8000, 0xC000)):
                    e = _tile_rgb_err(ra0, orients[b][fl_idx])
                    if e < best_e:
                        best_e = e
                        best_fl = fl_bits
                        if e == 0:
                            break
                pair_best[(a, b)] = (best_e, best_fl)

        active_set: Set[int] = set(active)
        while len(active_set) + 1 > CB_BG2_SKY_TILE_MAX:
            best_cost = 1 << 60
            best_keep = -1
            best_drop = -1
            best_xor = 0
            act_list = sorted(active_set)
            for idx_i in range(len(act_list)):
                a = act_list[idx_i]
                for idx_j in range(idx_i + 1, len(act_list)):
                    b = act_list[idx_j]
                    info = pair_best.get((a, b))
                    if info is None:
                        continue
                    e, fl_bits = info
                    # Prefer dropping lower-frequency, non-horizon tiles
                    wa = tile_freq[a] * tile_weight[a]
                    wb = tile_freq[b] * tile_weight[b]
                    if wa >= wb:
                        keep, drop, xor_fl, min_w = a, b, fl_bits, wb
                    else:
                        keep, drop, xor_fl, min_w = b, a, fl_bits, wa
                    cost = e * min_w
                    if cost < best_cost:
                        best_cost = cost
                        best_keep = keep
                        best_drop = drop
                        best_xor = xor_fl
                        if cost == 0:
                            break
                if best_cost == 0:
                    break
            if best_drop < 0:
                break
            active_set.remove(best_drop)
            tile_freq[best_keep] += tile_freq[best_drop]
            if tile_weight[best_drop] > tile_weight[best_keep]:
                tile_weight[best_keep] = tile_weight[best_drop]
            for k in range(n_orig):
                rk, rf = remap[k]
                if rk == best_drop:
                    remap[k] = (best_keep, rf ^ best_xor)

        used = [0] + sorted(active_set)
        compact = {old: new for new, old in enumerate(used)}
        tiles = [tiles[old] for old in used]
        for ty in range(8):
            for tx in range(64):
                w = grid_words[ty][tx]
                old_idx = w & 0x3FF
                old_fl = w & 0xC000
                pal_bits = w & 0x3C00
                tgt_idx, xor_fl = remap[old_idx]
                new_idx = compact[tgt_idx]
                grid_words[ty][tx] = pal_bits | (old_fl ^ xor_fl) | new_idx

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


def _rgb5_list_to_bgr555(cols: Sequence[Tuple[int, int, int]]) -> List[int]:
    out: List[int] = []
    for r, g, b in cols:
        v = rgb5_to_bgr555(r, g, b)
        out.append(0x0001 if v == 0 else v)
    return out


def collect_authoritative_sprite_tables(roms: OutRunRoms) -> Dict[str, object]:
    """
    Scans ALL 4 authoritative OutRun Rev B ROM sprite tables:
      1. SPRITE_DEF_PROPS1 (0x2B70, 68 Start-Line entries)
      2. SPRITE_DEF_PROPS2 (0x2FB2, 64 Goal/Hi-Score entries)
      3. SPRITE_MASTER_TABLE (0x1A43C, all 15 stages' scenery patterns + unused patterns)
      4. TRAFFIC_PROPS (0x4CFA, 21 entries / 6 vehicles)

    Returns complete non-fallback base mappings for 0..149, shadow-disabled type set,
    multi-palette (sprite_type, stage_id, scene_id, pal_src) variant list, per-stage
    4-scene sprite groupings, and authentic per-vehicle TRAFFIC_PROPS palettes.
    """
    # 1. SPRITE_DEF_PROPS1 (Start-Line, Stage 0 Scene 0)
    props1_by_type: Dict[int, List[Tuple[int, bool]]] = defaultdict(list)  # st -> [(pal, hw_shadow)]
    props1_raw: List[Dict[str, int]] = []
    shadow_disabled_types: Set[int] = set()
    shadow_enabled_types: Set[int] = set()
    for i in range(SPRITE_DEF_PROPS1_COUNT):
        a = SPRITE_DEF_PROPS1_ADDR + i * 16
        ctrl = roms.rom0[a + 0]
        dprops = roms.rom0[a + 1]
        sh = roms.rom0[a + 2]
        pal = roms.rom0[a + 3]
        st = roms.r16be(roms.rom0, a + 4) >> 2
        xw = roms.r16sbe(roms.rom0, a + 6)
        yw = roms.r16be(roms.rom0, a + 8)
        z_orig = roms.r16be(roms.rom0, a + 10)
        # Authentic function_holder assignment from olevelobjs.cpp:96-113
        if i <= 27:
            fh = 0
        elif i <= 43:
            fh = 7
        elif i == 44:
            fh = 4
        elif i <= 47:
            fh = 0
        else:
            fh = 8
        if st < SPRITE_TYPE_COUNT:
            hw_sh = bool(sh & 4)
            if hw_sh:
                shadow_enabled_types.add(st)
            else:
                shadow_disabled_types.add(st)
            if (pal, hw_sh) not in props1_by_type[st]:
                props1_by_type[st].append((pal, hw_sh))
            props1_raw.append({
                "idx": i,
                "ctrl": ctrl,
                "draw_props": dprops & 0x0F,
                "shadow": sh,
                "pal_src": pal,
                "st": st,
                "xw": xw,
                "yw": yw,
                "z_orig": z_orig,
                "func_holder": fh,
            })

    # Only keep shadow=3 (hardware shadow OFF) for types explicitly disabled and never enabled
    pure_shadow_disabled = shadow_disabled_types - shadow_enabled_types

    # 2. SPRITE_DEF_PROPS2 (Goal / Hi-Score, Stage 14 Scene 0)
    props2_by_type: Dict[int, List[Tuple[int, bool]]] = defaultdict(list)
    for i in range(SPRITE_DEF_PROPS2_COUNT):
        a = SPRITE_DEF_PROPS2_ADDR + i * 16
        sh = roms.rom0[a + 2]
        pal = roms.rom0[a + 3]
        st = roms.r16be(roms.rom0, a + 4) >> 2
        if st < SPRITE_TYPE_COUNT:
            hw_sh = bool(sh & 4)
            if (pal, hw_sh) not in props2_by_type[st]:
                props2_by_type[st].append((pal, hw_sh))

    def _resolve_master_draw_props(func_holder: int, hflip: bool) -> int:
        """Mirrors OLevelObjs::setup_sprite_routine (olevelobjs.cpp:198-282) anchor nibble."""
        if func_holder in (0, 4, 5, 6, 8, 9):
            return 0x08  # center X, bottom Y
        if func_holder in (1, 3, 10, 11, 14):
            return 0x02 if hflip else 0x01  # right/left X, center Y
        if func_holder in (2, 12):
            return 0x0A if hflip else 0x09  # right/left X, bottom Y
        if func_holder == 7:
            return 0x09 if hflip else 0x0A  # left/right X, bottom Y
        return 0x00  # func_holder == 13 (debris): center X, center Y

    # 3. SPRITE_MASTER_TABLE across all 15 stages
    #    - Stage 0 Scene 0 = Start Plaza (SPRITE_DEF_PROPS1 + Stage 0 events pos < 240)
    #    - Stage 0 Scene 1 = Beachfront (Stage 0 events pos >= 240, matching cb_olevelobjs.s)
    #    - Stages 1..14 Scene 0 = unified per-stage BG1 palette (all Stage s events)
    stage_scene_sprites: List[List[List[Tuple[int, int]]]] = [
        [[] for _ in range(CB_STAGE_SCENE_COUNT)] for _ in range(CB_STAGE_COUNT)
    ]
    for st, entries in sorted(props1_by_type.items()):
        for pal, _ in entries:
            stage_scene_sprites[0][0].append((st, pal))

    stage_scenery_events: List[List[Tuple[int, int, int]]] = []  # 15 x [(pos, total_sprites, pat_idx)]
    pattern_defs: Dict[int, Tuple[int, List[Dict[str, int]]]] = {}  # pat_idx -> (freq_mask, entries)
    master_by_type: Dict[int, List[Tuple[int, int, int]]] = defaultdict(list)  # st -> [(stage, scene, pal)]
    for s, so in enumerate(STAGE_ORDER):
        st_off = STAGE_MAPPING_USA[so] << 2
        st_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_ADDR + st_off)
        scenery_adr = roms.r32be(roms.rom0, st_adr + 32)
        p = scenery_adr
        seg_entries: List[Tuple[int, int, int]] = []
        for _ in range(500):
            pos = roms.r16be(roms.rom0, p)
            if pos >= 0xFFFF or pos > 0x1000:
                break
            total_spr = roms.rom0[p + 2]
            pat_idx = roms.rom0[p + 3]
            seg_entries.append((pos, total_spr, pat_idx))
            p += 4
        stage_scenery_events.append(seg_entries)

        for pos, _tot, pat_idx in seg_entries:
            scene_id = (0 if pos < STAGE0_SCENE1_START_POS else 1) if s == 0 else 0
            pat_adr = roms.r32be(roms.rom0, SPRITE_MASTER_TABLE_ADDR + pat_idx * 4)
            freq_mask = roms.r16be(roms.rom0, pat_adr + 0)
            reload_off = roms.r16be(roms.rom0, pat_adr + 2)
            base = pat_adr + 4
            if pat_idx not in pattern_defs:
                pentries: List[Dict[str, int]] = []
                for off in range(0, reload_off + 8, 8):
                    b0 = roms.rom0[base + off + 0]
                    xw_b = struct.unpack_from(">b", roms.rom0, base + off + 1)[0]
                    xw = xw_b << 4
                    yw_raw = roms.r16be(roms.rom0, base + off + 2)
                    st = roms.rom0[base + off + 5]
                    sp = roms.rom0[base + off + 7]
                    fh = (b0 >> 4) & 0x0F
                    hflip = bool(b0 & 1)
                    dp = _resolve_master_draw_props(fh, hflip)
                    pentries.append({
                        "b0": b0,
                        "xw": xw,
                        "yw_raw": yw_raw,
                        "st": st if st < SPRITE_TYPE_COUNT else 0,
                        "pal_src": sp,
                        "func_holder": fh,
                        "hflip": 1 if hflip else 0,
                        "draw_props": dp,
                    })
                pattern_defs[pat_idx] = (freq_mask, pentries)

            for pe in pattern_defs[pat_idx][1]:
                st = pe["st"]
                sp = pe["pal_src"]
                if st < SPRITE_TYPE_COUNT:
                    stage_scene_sprites[s][scene_id].append((st, sp))
                    triple = (s, scene_id, sp)
                    if triple not in master_by_type[st]:
                        master_by_type[st].append(triple)

    # Also scan remaining valid patterns 0..127 in SPRITE_MASTER_TABLE for unreferenced types
    extra_master_pal: Dict[int, int] = {}
    for pat_idx in range(128):
        pat_adr = roms.r32be(roms.rom0, SPRITE_MASTER_TABLE_ADDR + pat_idx * 4)
        if pat_adr < 0x10000 or pat_adr >= len(roms.rom0) - 16:
            continue
        reload_off = roms.r16be(roms.rom0, pat_adr + 2)
        if reload_off > 0x200:
            continue
        base = pat_adr + 4
        for off in range(0, reload_off + 8, 8):
            if base + off + 8 > len(roms.rom0):
                break
            st = roms.rom0[base + off + 5]
            sp = roms.rom0[base + off + 7]
            if st < SPRITE_TYPE_COUNT and st not in extra_master_pal:
                extra_master_pal[st] = sp

    # 4. TRAFFIC_PROPS (0x4CFA, 21 entries / 6 vehicles)
    traffic_auth_pals: Dict[int, List[int]] = defaultdict(list)
    for i in range(TRAFFIC_PROPS_COUNT):
        a = TRAFFIC_PROPS_ADDR + i * 8
        pal = roms.rom0[a + 4]
        veh = roms.rom0[a + 7]
        if veh < 6 and pal not in traffic_auth_pals[veh]:
            traffic_auth_pals[veh].append(pal)

    # Ordered unique traffic palettes: 6 primary palettes first (indices 0..5), then secondary variants (6..)
    ordered_veh_pals: List[int] = []
    for veh in range(6):
        if traffic_auth_pals[veh]:
            p0 = traffic_auth_pals[veh][0]
            if p0 not in ordered_veh_pals:
                ordered_veh_pals.append(p0)
    for veh in range(6):
        for p in traffic_auth_pals[veh][1:]:
            if p not in ordered_veh_pals:
                ordered_veh_pals.append(p)

    # Build authoritative base mapping for 0..149 (ZERO pal_src=2 fallbacks!)
    # sprite_base_usage[st] = (stage_id, scene_id, pal_src, strip_shadow)
    sprite_base_usage: Dict[int, Tuple[int, int, int, bool]] = {}
    for st in range(SPRITE_TYPE_COUNT):
        strip_sh = st not in pure_shadow_disabled
        if st in props1_by_type:
            pal, hw_sh = props1_by_type[st][0]
            sprite_base_usage[st] = (0, 0, pal, hw_sh)
        elif st in master_by_type:
            # Prefer scene 0 occurrence if available so base descriptor matches stage boot palette
            chosen = next((t for t in master_by_type[st] if t[1] == 0), master_by_type[st][0])
            sprite_base_usage[st] = (chosen[0], chosen[1], chosen[2], strip_sh)
        elif st in extra_master_pal:
            sprite_base_usage[st] = (0, 0, extra_master_pal[st], strip_sh)
        elif st in props2_by_type:
            pal, hw_sh = props2_by_type[st][0]
            sprite_base_usage[st] = (14, 0, pal, hw_sh)
        else:
            # Unreferenced/unused sprite slot: scenic palm palette 54 (NEVER Red Ferrari pal 2!)
            sprite_base_usage[st] = (0, 0, 54, strip_sh)

    # Collect ALL (st, stage_id, scene_id, pal_src, strip_shadow) variants beyond base 0..149
    # Keyed by (st, stage_id, scene_id, pal_src) so Stage 0 Scene 0/1 and EVERY Stage 1..14
    # sprite resolves to a descriptor baked strictly against THAT stage & scene's BG1 palette!
    variant_seen: Set[Tuple[int, int, int, int]] = set()
    for st, (s, sc, pal, _sh) in sprite_base_usage.items():
        variant_seen.add((st, s, sc, pal))

    sprite_variants: List[Tuple[int, int, int, int, bool]] = []  # (st, stage_id, scene_id, pal_src, strip_shadow)

    def _add_variant(st: int, s: int, sc: int, pal: int, strip_sh: bool) -> None:
        key = (st, s, sc, pal)
        if key not in variant_seen:
            variant_seen.add(key)
            sprite_variants.append((st, s, sc, pal, strip_sh))

    for st in sorted(props1_by_type.keys()):
        for pal, hw_sh in props1_by_type[st]:
            _add_variant(st, 0, 0, pal, hw_sh)
    for st in sorted(master_by_type.keys()):
        strip_sh = st not in pure_shadow_disabled
        for s, sc, pal in master_by_type[st]:
            _add_variant(st, s, sc, pal, strip_sh)
    for st in sorted(props2_by_type.keys()):
        for pal, hw_sh in props2_by_type[st]:
            _add_variant(st, 14, 0, pal, hw_sh)

    # Any Stage s sprite type shared across multiple scenes (e.g. Stage 0 palms 15, bushes 37,
    # signs 38 used in BOTH Start Plaza Scene 0 and Beachfront Scene 1) is pinned strictly to
    # the 8 Pinned Stage Base slots (1..8) so cb_pal_set_bg1_scene NEVER shifts a single pixel!
    stage_multi_scene_types: Dict[int, Set[int]] = {}
    for s in range(CB_STAGE_COUNT):
        type_scenes: Dict[int, Set[int]] = defaultdict(set)
        for sc in range(CB_STAGE_SCENE_COUNT):
            for st, _pal in stage_scene_sprites[s][sc]:
                type_scenes[st].add(sc)
        stage_multi_scene_types[s] = {st for st, scs in type_scenes.items() if len(scs) > 1}

    return {
        "sprite_base_usage": sprite_base_usage,
        "sprite_variants": sprite_variants,
        "stage_scene_sprites": stage_scene_sprites,
        "stage_multi_scene_types": stage_multi_scene_types,
        "pure_shadow_disabled": pure_shadow_disabled,
        "traffic_auth_pals": dict(traffic_auth_pals),
        "ordered_veh_pals": ordered_veh_pals,
        "props1_raw": props1_raw,
        "stage_scenery_events": stage_scenery_events,
        "pattern_defs": pattern_defs,
    }


def extract_all_stages(
    roms: Optional[OutRunRoms],
    sfx_studio_jar: Optional[Path],
    tmp_root: Path,
) -> Dict[str, object]:
    """
    Extracts 15 stage palettes (100% scenery-dedicated 8-base + 7-scene-accent BG1,
    BG2 Road0 + Skybox, BG3 Road1, CH3 Backdrop + full 64-entry sky & 16-entry ground ramps),
    15 high-fidelity skyboxes honoring tilemap_v_off, and 4-table sprite/traffic metadata.
    """
    stage_bg1_pals: List[List[int]] = []           # 15 x 16 words (Scene 0 boot palette)
    stage_bg1_scene_accents: List[List[List[int]]] = []  # 15 x 4 x 7 words (slots 9..15 per scene)
    stage_bg2_pals: List[List[int]] = []           # 15 x 96 words (Pal 2..7)
    stage_bg3_pals: List[List[int]] = []           # 15 x 8 words (Pal 4 & 5)
    stage_backdrops: List[List[int]] = []          # 15 x 8 words (backward-compat summary)
    stage_sky_ramps: List[List[int]] = []          # 15 x 64 words (full Rev B sky ramp)
    stage_gnd_ramps: List[List[int]] = []          # 15 x 16 words (full Rev B distance-shaded ground)
    stage_sky_voffs: List[int] = []                # 15 x u16 tilemap_v_off from otiles.cpp:238
    stage_sky_tiles: List[bytes] = []
    stage_sky_maps: List[bytes] = []
    stage_sky_counts: List[int] = []

    sprite_tables: Dict[str, object] = {}

    if roms is not None:
        sprite_tables = collect_authoritative_sprite_tables(roms)
        stage_scene_sprites: List[List[List[Tuple[int, int]]]] = sprite_tables["stage_scene_sprites"]
        stage_multi_scene_types: Dict[int, Set[int]] = sprite_tables["stage_multi_scene_types"]
        pure_shadow_disabled: Set[int] = sprite_tables["pure_shadow_disabled"]

        # Cache decoded sprite pixel-index histograms so palette weighting reflects actual pixel area!
        sprite_hist_cache: Dict[Tuple[int, bool], Counter] = {}

        def _get_sprite_hist(st: int, strip_sh: bool) -> Counter:
            ck = (st, strip_sh)
            if ck not in sprite_hist_cache:
                hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + st * 4)
                _, _, g = roms.decode_sprite(hdr, strip_shadow=strip_sh)
                c: Counter = Counter()
                for row in g:
                    for p in row:
                        if p != 0:
                            c[p] += 1
                sprite_hist_cache[ck] = c
            return sprite_hist_cache[ck]

        # First pass: stage road/ground/sky palettes, full ramps, skyboxes, & 8+7 BG1 palettes
        for s, so in enumerate(STAGE_ORDER):
            st_off = STAGE_MAPPING_USA[so] << 2
            st_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_ADDR + st_off)

            pal_sky_idx = roms.r16be(roms.rom0, roms.r32be(roms.rom0, st_adr + 0))
            sky_adr = roms.r32be(roms.rom0, 0x17590 + pal_sky_idx * 4)
            sky_cols = [roms.r16be(roms.rom0, sky_adr + i * 2) for i in range(64)]

            pal_gnd_idx = roms.r16be(roms.rom0, roms.r32be(roms.rom0, st_adr + 20))
            gnd_adr = roms.r32be(roms.rom0, 0x17350 + pal_gnd_idx * 4)
            gnd_cols = [roms.r16be(roms.rom0, gnd_adr + i * 2) for i in range(16)]

            stage_sky_ramps.append([s16_to_bgr555(c, opaque=False) for c in sky_cols])
            stage_gnd_ramps.append([s16_to_bgr555(c, opaque=False) for c in gnd_cols])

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

            # Ensure Stage 0 (Coconut Beach) outer rumble curbs visibly alternate crisp white & red
            # (ROM side_dk=$0999 matches road_dk=$0999; boost dark curb stripe to crisp arcade red)
            if s == 0 and side_dk == road_dk:
                side_dk = rgb5_to_bgr555(26, 2, 2)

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

            # BG3 Road 1 palettes (Pal 4 light, Pal 5 dark — RGB-matched to BG2 Pal 2/3)
            stage_bg3_pals.append([
                0x0000, road_lt, stripe_lt, side_lt,
                0x0000, road_dk, stripe_dk, side_dk,
            ])

            # Decode authentic OutRun stage skybox across all 3 pages (1536x256) honoring tilemap_v_off (otiles.cpp:238)
            s16_tpal = build_s16_tilemap_pal_for_stage(roms, so)
            idx = roms.rom0[0x17E84 + so]
            taddr = 0x17EAC + idx * 12
            fg_h, bg_h = roms.rom0[taddr], roms.rom0[taddr + 1]
            fg_a, bg_a = roms.r32be(roms.rom0, taddr + 2), roms.r32be(roms.rom0, taddr + 6)
            tilemap_v_off = roms.r16sbe(roms.rom0, taddr + 10)
            stage_sky_voffs.append(tilemap_v_off & 0xFFFF)

            fg_pages = unpack_s16_rle_layer(roms, fg_a, fg_h, 4)
            bg_pages = unpack_s16_rle_layer(roms, bg_a, bg_h, 3)

            # Slice 64 px height honoring per-stage tilemap_v_off while keeping bottom coastline/ocean waves intact
            v_trim = max(0, min(tilemap_v_off - 6, 8))
            src_y_start = 256 - v_trim - 64  # e.g. 188..251 when tilemap_v_off=10

            pano_w = 192 * 8
            pano: List[List[Optional[Tuple[int, int, int]]]] = [[None] * pano_w for _ in range(64)]
            for pg in range(3):
                for layer_page in (bg_pages[pg], fg_pages[pg]):
                    for out_y in range(64):
                        src_y = src_y_start + out_y
                        src_row = src_y >> 3
                        dy = src_y & 7
                        dst_row = pano[out_y]
                        for tx in range(64):
                            word = layer_page[src_row][tx]
                            code = word & 0x1FFF
                            if code == 0:
                                continue
                            colour = (word >> 6) & 0x7F
                            pal_base = colour << 3
                            t_off = code * 8
                            gx = (pg * 64 + tx) * 8
                            p0 = roms.tiles[t_off + dy]
                            p1 = roms.tiles[t_off + dy + 0x10000]
                            p2 = roms.tiles[t_off + dy + 0x20000]
                            if (p0 | p1 | p2) == 0:
                                continue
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
                        seam_err += 6000 if y < 48 else 1200
                    elif a is not None and b is not None:
                        seam_err += color_dist2(a, b) * (4 if y < 48 else 2)
                scenic = sum(1 for y in range(0, 48, 2) for x in range(lx, rx + 1, 4) if pano[y][x] is not None)
                score = seam_err - min(scenic, 1200) * 6
                if score < best_score:
                    best_score = score
                    best_st_tx = st_tx

            sx0 = best_st_tx * 8
            sky_grid: List[List[Optional[Tuple[int, int, int]]]] = [
                list(pano[y][sx0 : sx0 + 512]) for y in range(64)
            ]
            # Eliminate any hard wrap cliff seams across x=0 / x=511
            for y in range(64):
                row = sky_grid[y]
                if y < 48:
                    if row[0] is None and row[511] is not None:
                        for x in range(504, 512):
                            row[x] = None
                    elif row[511] is None and row[0] is not None:
                        for x in range(0, 8):
                            row[x] = None
                elif row[0] is not None and row[511] is not None and color_dist2(row[0], row[511]) > 400:
                    # Smoothly step last 4 pixels toward left wrap edge color on horizon band
                    c_l = row[0]
                    for dx in range(4):
                        row[511 - dx] = c_l if dx < 2 else row[511 - dx]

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

            # -----------------------------------------------------------------
            # 100% Scenery-Dedicated 15-Color Scene-Switched BG1 Palettes:
            #   Slots 1..8 : 8 Pinned Stage Base colors (fixed across scenes 0..3)
            #   Slots 9..15: 7 Per-Scene Accents (swapped via cb_pal_set_bg1_scene)
            # Zero traffic/Ferrari palettes ever pollute BG1!
            # -----------------------------------------------------------------
            stage_all_weights: Counter = Counter()
            scene_weights: List[Counter] = [Counter() for _ in range(CB_STAGE_SCENE_COUNT)]
            pinned_multi_s = stage_multi_scene_types.get(s, set())
            for sc in range(CB_STAGE_SCENE_COUNT):
                for st, pal_src in stage_scene_sprites[s][sc]:
                    strip_sh = st not in pure_shadow_disabled
                    hist = _get_sprite_hist(st, strip_sh)
                    spal = roms.get_sprite_palette_rgb5(pal_src)
                    skip_scene_acc = (sc >= 1) and (st in pinned_multi_s)
                    for pix_idx, cnt in hist.items():
                        col = spal[pix_idx]
                        if col != (0, 0, 0):
                            stage_all_weights[col] += cnt
                            if not skip_scene_acc:
                                scene_weights[sc][col] += cnt

            if s == 0:
                base8_rgb5 = list(STAGE0_PINNED_BASE_RGB5)
            else:
                base8_rgb5 = quantize_weighted_rgb5_lab(
                    stage_all_weights, 8, pinned_first=[(1, 1, 1)]
                )

            base8_labs = [rgb5_to_lab(c) for c in base8_rgb5]
            base8_bgr = _rgb5_list_to_bgr555(base8_rgb5)

            stage_accents_4x7: List[List[int]] = []
            for sc in range(CB_STAGE_SCENE_COUNT):
                if s == 0 and sc == 0:
                    acc7_rgb5 = list(STAGE0_SCENE0_ACCENTS_RGB5)
                else:
                    sc_w = scene_weights[1] if (s == 0 and scene_weights[1]) else stage_all_weights
                    # Focus the 7 accent slots on colors NOT already well-covered by the 8 pinned base colors
                    residual: Dict[Tuple[int, int, int], int] = {}
                    for c, cnt in sc_w.items():
                        clab = rgb5_to_lab(c)
                        min_d2 = min(lab_dist2(clab, bl) for bl in base8_labs)
                        if min_d2 > 64.0:  # CIE Lab ΔE > 8.0 from pinned base
                            residual[c] = int(cnt * math.sqrt(min_d2))
                    src_pool = residual if len(residual) >= 7 else dict(sc_w)
                    acc7_rgb5 = quantize_weighted_rgb5_lab(src_pool, 7)
                stage_accents_4x7.append(_rgb5_list_to_bgr555(acc7_rgb5))

            stage_bg1_scene_accents.append(stage_accents_4x7)
            # Boot BG1 palette for stage s = [0x0000] + 8 pinned base + Scene 0's 7 accents
            stage_bg1_pals.append([0x0000] + base8_bgr + stage_accents_4x7[0])
    else:
        # Clean-room synthetic mode: 15 distinct OutRun-inspired stage color themes
        synth_themes = [
            # (sky_top, sky_hor, gnd_lt, gnd_dk, road_lt, road_dk, curb_lt, curb_dk, accent_a, accent_b)
            ((2, 16, 31), (10, 24, 31), (26, 23, 17), (22, 19, 13), (18, 18, 19), (15, 15, 16), (30, 30, 30), (28, 4, 4), (4, 22, 6), (26, 16, 6)),   # 0 Beach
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

            # 64-entry sky ramp (0=horizon .. 63=zenith) + 16-entry distance-shaded ground ramp
            sky_ramp = [
                rgb5_to_bgr555(
                    int(round(sky_hor[0] + (sky_top[0] - sky_hor[0]) * (i / 63.0))),
                    int(round(sky_hor[1] + (sky_top[1] - sky_hor[1]) * (i / 63.0))),
                    int(round(sky_hor[2] + (sky_top[2] - sky_hor[2]) * (i / 63.0))),
                )
                for i in range(64)
            ]
            gnd_ramp = []
            for i in range(8):
                t = i / 7.0
                gnd_ramp.append(rgb5_to_bgr555(
                    max(1, int(round(gnd_lt[0] * (0.85 + 0.15 * t)))),
                    max(1, int(round(gnd_lt[1] * (0.85 + 0.15 * t)))),
                    max(1, int(round(gnd_lt[2] * (0.85 + 0.15 * t)))),
                ))
            for i in range(8):
                t = i / 7.0
                gnd_ramp.append(rgb5_to_bgr555(
                    max(1, int(round(gnd_dk[0] * (0.85 + 0.15 * t)))),
                    max(1, int(round(gnd_dk[1] * (0.85 + 0.15 * t)))),
                    max(1, int(round(gnd_dk[2] * (0.85 + 0.15 * t)))),
                ))
            stage_sky_ramps.append(sky_ramp)
            stage_gnd_ramps.append(gnd_ramp)
            stage_sky_voffs.append(10)

            c_rlt = rgb5_to_bgr555(*road_lt)
            c_rdk = rgb5_to_bgr555(*road_dk)
            c_clt = rgb5_to_bgr555(*curb_lt)
            c_cdk = rgb5_to_bgr555(*curb_dk)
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

            # 8 pinned base + 7 per-scene accents (Stage 0 Scene 0 uses locked Start-Line palette)
            base8 = list(STAGE0_PINNED_BASE_RGB5) if s == 0 else [
                (1, 1, 1), (30, 30, 30), (20, 20, 22), acc_a,
                (max(1, acc_a[0] // 2), max(1, acc_a[1] // 2), max(1, acc_a[2] // 2)),
                acc_b, (max(1, acc_b[0] // 2), max(1, acc_b[1] // 2), max(1, acc_b[2] // 2)),
                (9, 11, 15),
            ]
            acc0 = list(STAGE0_SCENE0_ACCENTS_RGB5) if s == 0 else [
                (30, 4, 4), (24, 14, 4), (30, 28, 4), (4, 16, 28),
                (4, 24, 24), (26, 20, 16), (22, 6, 16),
            ]
            acc_scenes = [_rgb5_list_to_bgr555(acc0) for _ in range(CB_STAGE_SCENE_COUNT)]
            stage_bg1_scene_accents.append(acc_scenes)
            stage_bg1_pals.append([0x0000] + _rgb5_list_to_bgr555(base8) + acc_scenes[0])

    return {
        "bg1_pals": stage_bg1_pals,
        "bg1_scene_accents": stage_bg1_scene_accents,
        "bg2_pals": stage_bg2_pals,
        "bg3_pals": stage_bg3_pals,
        "backdrops": stage_backdrops,
        "sky_ramps": stage_sky_ramps,
        "gnd_ramps": stage_gnd_ramps,
        "sky_voffs": stage_sky_voffs,
        "sky_tiles": stage_sky_tiles,
        "sky_maps": stage_sky_maps,
        "sky_counts": stage_sky_counts,
        "sprite_tables": sprite_tables,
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
    passenger_grid: Optional[List[List[int]]] = None,
    pass_dx: int = 0,
    pass_dy: int = 0,
    pass_pal_index: int = 1,
) -> Tuple[bytes, bytes, List[List[int]]]:
    """
    Packs a Ferrari pose (<= 80x40 px) plus optional passenger overlay (Man + Blonde Girl
    using OBJ Pal 1) into:
      - 4bpp CHR <= 2,048 B (64 tiles $00..$3F fitting VRAM $C000..$C7FF):
          * $00..$1F: up to 8 x 16x16 Ferrari chassis blocks (OBJ Pal 0)
          * $20..$2F: up to 16 x 8x8 Ferrari chassis trim tiles (OBJ Pal 0)
          * $30..$3F: up to 16 x 8x8 Passenger tiles (OBJ Pal 1)
      - Metasprite template: 4 B header (.byte count, 0; .word large_mask) +
        count * 4 B (.byte dx, dy, tile, attr with CB_OAM_ATTR_PRIO2=$20).
      - Combined Ferrari + Passenger silhouette grid for exact 1-bit GSU mask generation.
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

    # Greedy cover: first place up to 8 non-empty 16x16 blocks, then up to 16 8x8 tiles
    covered = [[False] * (pw // 8) for _ in range(ph // 8)]
    large_blocks: List[Tuple[int, int]] = []  # (bx_px, by_px)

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

    # Build up to 64-tile (2,048 B) CHR buffer matching SNES 16-tile-wide OBJ sheet stride
    blank_chr = bytes(32)
    chr_tiles = [blank_chr] * 64

    def extract_8x8(src: List[List[int]], sw: int, sh: int, px: int, py: int) -> bytes:
        t = [
            [src[py + y][px + x] if (0 <= py + y < sh and 0 <= px + x < sw) else 0 for x in range(8)]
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
        chr_tiles[base_tile + 0] = extract_8x8(padded, pw, ph, bx, by)
        chr_tiles[base_tile + 1] = extract_8x8(padded, pw, ph, bx + 8, by)
        chr_tiles[base_tile + 16] = extract_8x8(padded, pw, ph, bx, by + 8)
        chr_tiles[base_tile + 17] = extract_8x8(padded, pw, ph, bx + 8, by + 8)
        large_mask |= 1 << i
        pieces.append((bx - cx, by - cy, base_tile, attr))

    for j, (sx, sy) in enumerate(small_tiles):
        tile_idx = 0x20 + j
        chr_tiles[tile_idx] = extract_8x8(padded, pw, ph, sx, sy)
        pieces.append((sx - cx, sy - cy, tile_idx, attr))

    # Optional Passenger overlay (Man + Blonde Girl in OBJ Pal 1 -> tiles $30..$3F)
    # Placed AFTER Ferrari pieces in metasprite list (max 32 total OAM pieces = CB_OAM_COUNT_FERRARI)
    mask_grid = [list(row) for row in padded]
    pass_tiles_used = 0
    if passenger_grid:
        ph_p = len(passenger_grid)
        pw_p = len(passenger_grid[0]) if ph_p else 0
        if pw_p > 0 and ph_p > 0:
            ppw = ((pw_p + 7) // 8) * 8
            pph = ((ph_p + 7) // 8) * 8
            ppad = [[0] * ppw for _ in range(pph)]
            for y in range(ph_p):
                ppad[y][:pw_p] = passenger_grid[y]
            p_attr = CB_OAM_ATTR_PRIO2 | ((pass_pal_index & 7) << 1)
            # Reserve at most 16 passenger tiles and stay strictly <= 32 total pieces
            max_pass_tiles = min(16, max(0, 32 - len(pieces)))
            for ty in range(pph // 8):
                for tx in range(ppw // 8):
                    if pass_tiles_used >= max_pass_tiles:
                        break
                    if any(ppad[ty * 8 + y][tx * 8 + x] != 0 for y in range(8) for x in range(8)):
                        tid = 0x30 + pass_tiles_used
                        chr_tiles[tid] = extract_8x8(ppad, ppw, pph, tx * 8, ty * 8)
                        pieces.append((pass_dx + tx * 8, pass_dy + ty * 8, tid, p_attr))
                        pass_tiles_used += 1

            # Also paint passengers onto mask_grid (expanding top if needed) so GSU punches behind heads
            for py in range(ph_p):
                my = cy + pass_dy + py
                if 0 <= my < ph:
                    for px in range(pw_p):
                        mx = cx + pass_dx + px
                        if 0 <= mx < pw and passenger_grid[py][px] != 0:
                            mask_grid[my][mx] = 1

    if pass_tiles_used > 0:
        used_tile_count = 64
    elif small_tiles:
        used_tile_count = 48
    else:
        used_tile_count = 32
    chr_bytes = b"".join(chr_tiles[:used_tile_count])
    assert len(chr_bytes) <= CB_OAM_FERRARI_MAX_BYTES

    meta = bytearray()
    meta.extend(struct.pack("<BBH", len(pieces), 0, large_mask))
    for dx, dy, tid, a in pieces:
        meta.extend(struct.pack("<bbBB", max(-128, min(127, dx)), max(-128, min(127, dy)), tid & 0xFF, a & 0xFF))

    return chr_bytes, bytes(meta), mask_grid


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


def _pal16_from_rom(roms: OutRunRoms, pal_idx: int) -> List[int]:
    rgb5s = roms.get_sprite_palette_rgb5(pal_idx)
    out = [0x0000]
    for c in rgb5s[1:16]:
        v = rgb5_to_bgr555(*c)
        out.append(0x0001 if v == 0 else v)
    return out


def build_oam_assets(
    roms: Optional[OutRunRoms],
    sprite_tables: Optional[Dict[str, object]] = None,
) -> Dict[str, object]:
    """
    Builds OAM assets matching locked include/cb_abi.i OBJ Pal 0..7 contract:
      - OBJ Pal 0 (CGRAM 128..143): Ferrari body (2 brake-lamp words exported in cb_ferrari_brake_cols)
      - OBJ Pal 1 (CGRAM 144..159): Lossless combined Male Driver + Blonde Passenger (cb_oam_passenger_pal)
      - OBJ Pal 2 (CGRAM 160..175): Tire smoke / water spray / start lights / HUD gauge accents
      - OBJ Pal 3..7 (CGRAM 176..255): 5 dynamic unquantized traffic palettes (boot-loaded from cb_obj_vehicle_pals)
    Plus cb_obj_vehicle_pals (all authentic TRAFFIC_PROPS 15-color RGB555 palettes),
    Ferrari + Passenger 12 poses ($00..$3F <= 2,048 B), smoke CHR, and GSU masks.
    """
    # 1. Build OBJ Pal 0 (Ferrari), OBJ Pal 1 (Passengers), OBJ Pal 2 (Smoke/Spray/HUD),
    #    OBJ Pal 3..7 (Dynamic Traffic), cb_ferrari_brake_cols, and cb_obj_vehicle_pals!
    obj_vehicle_pals_list: List[List[int]] = []
    obj_vehicle_pal_src_ids: List[int] = []

    if roms is not None:
        # OBJ Pal 0: Ferrari normal (pal 2); brake toggle words from pal 2 vs pal 4 (slots 11 & 12)
        ferrari_pal0 = _pal16_from_rom(roms, 2)
        ferrari_pal4 = _pal16_from_rom(roms, 4)
        ferrari_brake_cols = [
            ferrari_pal0[11], ferrari_pal0[12],
            ferrari_pal4[11], ferrari_pal4[12],
        ]

        # OBJ Pal 1: Lossless 15-color combined Male Driver (pal 0x2D/10, 8 colors) +
        #            Blonde Passenger (pal 0x2E/9, 6 colors) + bright highlight (slot 15)
        p_man = roms.get_sprite_palette_rgb5(0x2D)   # gameplay driver (oferrari.cpp:906)
        p_girl = roms.get_sprite_palette_rgb5(0x2E)  # gameplay blonde passenger (oferrari.cpp:907)
        man_slots = [1, 2, 4, 5, 6, 7, 8, 9]         # 8 exact colors -> OBJ Pal 1 slots 1..8
        girl_slots = [1, 2, 3, 4, 5, 7]              # 6 exact colors -> OBJ Pal 1 slots 9..14
        man_remap = {src_i: dst_i for dst_i, src_i in enumerate(man_slots, start=1)}
        girl_remap = {src_i: dst_i for dst_i, src_i in enumerate(girl_slots, start=9)}

        passenger_pal1 = [0x0000]
        for si in man_slots:
            v = rgb5_to_bgr555(*p_man[si])
            passenger_pal1.append(0x0001 if v == 0 else v)
        for si in girl_slots:
            v = rgb5_to_bgr555(*p_girl[si])
            passenger_pal1.append(0x0001 if v == 0 else v)
        passenger_pal1.append(rgb5_to_bgr555(30, 30, 30))  # slot 15 highlight
        assert len(passenger_pal1) == 16

        # OBJ Pal 2: Unified tire smoke (pal 65) + water spray (pal 182) + HUD/start-light accents
        p65 = roms.get_sprite_palette_rgb5(65)
        smoke_pal2 = [0x0000] + [0x0001 if rgb5_to_bgr555(*c) == 0 else rgb5_to_bgr555(*c) for c in p65[1:16]]
        # Populate unused black slots of pal 65 with water-spray cyan & HUD pip accents
        smoke_pal2[1] = rgb5_to_bgr555(2, 2, 3)
        smoke_pal2[7] = rgb5_to_bgr555(31, 28, 4)   # HUD lit yellow highlight
        smoke_pal2[8] = rgb5_to_bgr555(4, 28, 8)    # HUD lit green body
        smoke_pal2[9] = rgb5_to_bgr555(12, 22, 31)  # Water spray light cyan
        smoke_pal2[12] = rgb5_to_bgr555(6, 7, 11)   # HUD dim outline
        smoke_pal2[13] = rgb5_to_bgr555(15, 16, 18) # HUD dim fill

        # All authentic TRAFFIC_PROPS palettes (6 primary vehicles first, then 11 alternates)
        ordered_vpals = (
            sprite_tables.get("ordered_veh_pals", [13, 28, 207, 58, 202, 114])
            if sprite_tables
            else [13, 28, 207, 58, 202, 114]
        )
        for vp_id in ordered_vpals:
            obj_vehicle_pal_src_ids.append(vp_id)
            obj_vehicle_pals_list.append(_pal16_from_rom(roms, vp_id))

        # Boot-populate OBJ Pal 3..7 (5 slots) with primary palettes for Vehicles 0..4
        veh_boot_5 = [obj_vehicle_pals_list[i % len(obj_vehicle_pals_list)] for i in range(5)]
        oam_pals_words: List[int] = ferrari_pal0 + passenger_pal1 + smoke_pal2
        for vp in veh_boot_5:
            oam_pals_words.extend(vp)
    else:
        ferrari_pal0 = [
            0x0000, rgb5_to_bgr555(2, 1, 1), rgb5_to_bgr555(14, 2, 2), rgb5_to_bgr555(22, 3, 3),
            rgb5_to_bgr555(28, 6, 5), rgb5_to_bgr555(31, 13, 10), rgb5_to_bgr555(31, 22, 20), rgb5_to_bgr555(31, 31, 31),
            rgb5_to_bgr555(16, 18, 22), rgb5_to_bgr555(22, 25, 29), rgb5_to_bgr555(26, 14, 0), rgb5_to_bgr555(16, 0, 0),
            rgb5_to_bgr555(18, 2, 2), rgb5_to_bgr555(3, 3, 4), rgb5_to_bgr555(12, 12, 14), rgb5_to_bgr555(7, 7, 8),
        ]
        ferrari_brake_cols = [
            ferrari_pal0[11], ferrari_pal0[12],
            rgb5_to_bgr555(30, 0, 0), rgb5_to_bgr555(31, 6, 4),
        ]
        passenger_pal1 = [
            0x0000,
            rgb5_to_bgr555(14, 8, 0), rgb5_to_bgr555(18, 12, 0),
            rgb5_to_bgr555(28, 22, 18), rgb5_to_bgr555(22, 14, 16), rgb5_to_bgr555(16, 10, 12),
            rgb5_to_bgr555(16, 14, 26), rgb5_to_bgr555(0, 12, 22), rgb5_to_bgr555(0, 0, 14),
            rgb5_to_bgr555(28, 22, 0), rgb5_to_bgr555(30, 28, 0),
            rgb5_to_bgr555(30, 26, 22), rgb5_to_bgr555(26, 20, 18), rgb5_to_bgr555(22, 16, 16),
            rgb5_to_bgr555(24, 0, 20), rgb5_to_bgr555(30, 30, 30),
        ]
        smoke_pal2 = [
            0x0000, rgb5_to_bgr555(2, 2, 3), rgb5_to_bgr555(16, 16, 18), rgb5_to_bgr555(20, 20, 22),
            rgb5_to_bgr555(24, 24, 26), rgb5_to_bgr555(28, 28, 30), rgb5_to_bgr555(31, 31, 31), rgb5_to_bgr555(31, 28, 4),
            rgb5_to_bgr555(4, 28, 8), rgb5_to_bgr555(12, 22, 31), rgb5_to_bgr555(22, 22, 24), rgb5_to_bgr555(26, 26, 28),
            rgb5_to_bgr555(6, 7, 11), rgb5_to_bgr555(15, 16, 18), rgb5_to_bgr555(18, 26, 31), rgb5_to_bgr555(31, 31, 31),
        ]
        synth_veh_hues = [
            (28, 28, 28), (6, 14, 28), (28, 22, 4), (4, 22, 10), (26, 8, 18), (28, 12, 4),
        ]
        for vi, (vr, vg, vb) in enumerate(synth_veh_hues):
            obj_vehicle_pal_src_ids.append(vi)
            vp = [
                0x0000, rgb5_to_bgr555(2, 2, 3),
                rgb5_to_bgr555(max(1, vr // 2), max(1, vg // 2), max(1, vb // 2)),
                rgb5_to_bgr555(vr, vg, vb),
                rgb5_to_bgr555(min(31, vr + 5), min(31, vg + 5), min(31, vb + 5)),
                rgb5_to_bgr555(30, 30, 30), rgb5_to_bgr555(18, 20, 24), rgb5_to_bgr555(10, 12, 16),
                rgb5_to_bgr555(28, 4, 4), rgb5_to_bgr555(30, 22, 4), rgb5_to_bgr555(4, 4, 5),
                rgb5_to_bgr555(14, 14, 16), rgb5_to_bgr555(8, 8, 10), rgb5_to_bgr555(22, 22, 24),
                rgb5_to_bgr555(16, 16, 18), rgb5_to_bgr555(1, 1, 1),
            ]
            obj_vehicle_pals_list.append(vp)
        oam_pals_words = ferrari_pal0 + passenger_pal1 + smoke_pal2
        for i in range(5):
            oam_pals_words.extend(obj_vehicle_pals_list[i])

    assert len(oam_pals_words) == 128
    oam_pals_bin = struct.pack("<128H", *oam_pals_words)
    ferrari_brake_cols_bin = struct.pack("<4H", *ferrari_brake_cols)
    obj_vehicle_pals_bin = b"".join(struct.pack("<16H", *vp) for vp in obj_vehicle_pals_list)

    # 2. Ferrari 12 poses + Male Driver & Blonde Passenger OAM overlay ($30..$3F, OBJ Pal 1)
    ferrari_chr_list: List[bytes] = []
    ferrari_meta_blob = bytearray()
    ferrari_meta_offsets: List[int] = []
    ferrari_masks: List[Tuple[bytes, int, int, int, int]] = []

    if roms is not None:
        # Decode Male Driver & Blonde Passenger hair frame 0 (shadow=3 -> strip_shadow=False!)
        man_hdr = roms.r32be(roms.rom0, SPRITE_PASS_FRAMES_ADDR + 0)
        girl_hdr = roms.r32be(roms.rom0, SPRITE_PASS_FRAMES_ADDR + 4)
        mw, mh, man_raw = roms.decode_sprite(man_hdr, strip_shadow=False)
        gw, gh, girl_raw = roms.decode_sprite(girl_hdr, strip_shadow=False)
        man_mapped = [[man_remap.get(p, 0) for p in row] for row in man_raw]
        girl_mapped = [[girl_remap.get(p, 0) for p in row] for row in girl_raw]
        smw = max(8, int(round(mw * 0.80)))
        smh = max(8, int(round(mh * 0.857)))
        sgw = max(8, int(round(gw * 0.80)))
        sgh = max(8, int(round(gh * 0.857)))
        man_sc = resize_indexed(man_mapped, smw, smh)
        girl_sc = resize_indexed(girl_mapped, sgw, sgh)

        pose_entries: List[Tuple[int, int]] = []  # (hdr_addr, pass_y_idx)
        for i in range(9):
            hdr = roms.r32be(roms.rom0, 0x9ECC + i * 8)
            py_idx = roms.r16be(roms.rom0, 0x9ECC + i * 8 + 4)
            pose_entries.append((hdr, py_idx))
        for idx in (2, 4, 5):
            hdr = roms.r32be(roms.rom0, 0x9F1C + idx * 8)
            pose_entries.append((hdr, 0))

        for hdr, py_idx in pose_entries:
            # Ferrari has shadow=3 (oferrari.cpp:386) -> strip_shadow=False preserves 0xA amber turn signals!
            w, h, raw_grid = roms.decode_sprite(hdr, strip_shadow=False)
            tw = min(80, max(16, int(round(w * 0.80))))
            th = min(40, max(16, int(round(h * 0.857))))
            scaled = resize_indexed(raw_grid, tw, th)

            # Compose Man + Blonde Girl onto one tight passenger overlay strip aligned to Ferrari center
            p1x = int(round(roms.r16sbe(roms.rom0, PASS1_OFFSET_ADDR + py_idx * 8) * 0.80))
            p1y = int(round(roms.r16sbe(roms.rom0, PASS1_OFFSET_ADDR + py_idx * 8 + 2) * 0.857))
            p2x = int(round(roms.r16sbe(roms.rom0, PASS2_OFFSET_ADDR + py_idx * 8) * 0.80))
            p2y = int(round(roms.r16sbe(roms.rom0, PASS2_OFFSET_ADDR + py_idx * 8 + 2) * 0.857))

            # Anchor offsets relative to Ferrari center (cx=pw//2, cy=ph//2; Ferrari bottom is at +th//2)
            bot_y = th // 2
            m_left = p1x - smw // 2
            m_top = bot_y + p1y - smh
            g_left = p2x - sgw // 2
            g_top = bot_y + p2y - sgh

            min_x = min(m_left, g_left)
            min_y = min(m_top, g_top)
            max_x = max(m_left + smw, g_left + sgw)
            max_y = max(m_top + smh, g_top + sgh)
            comb_w = max(1, max_x - min_x)
            comb_h = max(1, max_y - min_y)
            comb = [[0] * comb_w for _ in range(comb_h)]
            for y in range(smh):
                for x in range(smw):
                    if man_sc[y][x]:
                        comb[m_top - min_y + y][m_left - min_x + x] = man_sc[y][x]
            for y in range(sgh):
                for x in range(sgw):
                    if girl_sc[y][x]:
                        comb[g_top - min_y + y][g_left - min_x + x] = girl_sc[y][x]

            chr_b, meta_b, padded = pack_ferrari_pose_oam(
                scaled, pal_index=0, passenger_grid=comb, pass_dx=min_x, pass_dy=min_y, pass_pal_index=1
            )
            ferrari_chr_list.append(chr_b)
            ferrari_meta_offsets.append(len(ferrari_meta_blob))
            ferrari_meta_blob.extend(meta_b)
            ferrari_masks.append(build_dilated_ferrari_gsu_mask(padded))
    else:
        # Synthetic driver + blonde passenger strip (32x10 in OBJ Pal 1)
        synth_pass = [[0] * 32 for _ in range(10)]
        for y in range(10):
            for x in range(32):
                # Left: brown-haired driver (slots 1,2 hair; 3 skin; 7 blue shirt)
                if 2 <= x <= 11:
                    synth_pass[y][x] = 2 if y < 4 else (3 if y < 7 else 7)
                # Right: blonde passenger (slots 9,10 blonde hair; 11 skin; 14 pink top)
                elif 19 <= x <= 29:
                    synth_pass[y][x] = 10 if y < 5 else (11 if y < 7 else 14)
        for pose_idx in range(CB_FERRARI_POSE_COUNT):
            grid = make_synthetic_ferrari_pose(pose_idx)
            chr_b, meta_b, padded = pack_ferrari_pose_oam(
                grid, pal_index=0, passenger_grid=synth_pass, pass_dx=-16, pass_dy=-18, pass_pal_index=1
            )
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
        "ferrari_brake_cols": ferrari_brake_cols_bin,
        "obj_vehicle_pals": obj_vehicle_pals_bin,
        "obj_vehicle_pal_count": len(obj_vehicle_pals_list),
        "obj_vehicle_pal_src_ids": obj_vehicle_pal_src_ids,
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
    stage_bg1_scene_accents: List[List[List[int]]],
    sprite_tables: Dict[str, object],
) -> Tuple[Dict[int, bytes], bytes, int, List[Tuple[int, int, int]], Dict[Tuple[int, int, int, int], int]]:
    """
    Packs unpacked 1B/texel sprites strictly within 64 KB FX3 banks $48..$6E:
      - Descriptors 0..149  : Base world sprites baked in CIE Lab against their true
                              authoritative (stage, scene, pal_src, strip_shadow) BG1 palette
                              (ZERO pal_src=2 fallbacks!).
      - Descriptors 150..197: All 48 traffic frames (6 vehicles x 8 frames) stored as RAW
                              UNQUANTIZED 4bpp arcade indices (1..14, with 0xA->0 & 0xF->0)
                              for Pass 2 SuperFX OBJ rendering with cb_obj_vehicle_pals!
      - Descriptors 198+    : Per-(stage, scene, sprite_type, pal_src) variants across PROPS1,
                              PROPS2, and SPRITE_MASTER_TABLE (all 15 stages).
    Returns (bank_blobs, cb_sprite_desc_table_bytes, desc_count, variant_lookup_entries, desc_map).
    """
    # Build CIE Lab palettes for every (stage_id, scene_id) pair AND base-only (slots 1..8)
    stage_scene_labs: List[List[List[Tuple[float, float, float]]]] = []
    stage_base_labs: List[List[Tuple[float, float, float]]] = []
    for s in range(len(stage_bg1_pals)):
        base_8 = stage_bg1_pals[s][1:9]
        stage_base_labs.append([rgb5_to_lab(bgr555_to_rgb5(w)) for w in ([0x0000] + base_8)])
        scenes_l: List[List[Tuple[float, float, float]]] = []
        for sc in range(CB_STAGE_SCENE_COUNT):
            acc_7 = stage_bg1_scene_accents[s][sc]
            pal_words = [0x0000] + base_8 + acc_7
            scenes_l.append([rgb5_to_lab(bgr555_to_rgb5(w)) for w in pal_words])
        stage_scene_labs.append(scenes_l)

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
    dedup_cache: Dict[Tuple[object, ...], Tuple[int, int]] = {}
    variant_lookup: List[Tuple[int, int, int]] = []  # (sprite_type, pal_src, desc_idx)
    desc_map: Dict[Tuple[int, int, int, int], int] = {}  # (st, stage_id, scene_id, pal_src) -> desc_idx

    def emit_desc(bank: int, addr: int, w: int, h: int, ax: int, ay: int, flags: int, meta: int) -> int:
        nonlocal desc_count
        idx = desc_count
        desc_entries.extend(struct.pack("<HHHHhhHH", bank, addr, w, h, ax, ay, flags, meta))
        desc_count += 1
        return idx

    if roms is not None:
        sprite_base_usage: Dict[int, Tuple[int, int, int, bool]] = sprite_tables["sprite_base_usage"]
        sprite_variants: List[Tuple[int, int, int, int, bool]] = sprite_tables["sprite_variants"]
        stage_multi_scene_types: Dict[int, Set[int]] = sprite_tables.get("stage_multi_scene_types", {})

        def bake_world_sprite(
            hdr: int, stage_id: int, scene_id: int, pal_src: int, strip_sh: bool, base_only: bool = False
        ) -> Tuple[int, int, int, int]:
            w, h, grid = roms.decode_sprite(hdr, strip_shadow=strip_sh)
            src_bank = roms.rom0[hdr + 7] & 3
            src_off = roms.r16be(roms.rom0, hdr + 8)
            src_pal_rgb = roms.get_sprite_palette_rgb5(pal_src)
            dst_pal_labs = stage_base_labs[stage_id] if base_only else stage_scene_labs[stage_id][scene_id]
            lut = tuple([0] + [nearest_lab_pal_index(src_pal_rgb[i], dst_pal_labs) for i in range(1, 16)])
            cache_key = (0, src_bank, src_off, w, h, lut, 1 if strip_sh else 0)
            if cache_key in dedup_cache:
                rbank, raddr = dedup_cache[cache_key]
            else:
                blob = bytes(lut[p] for row in grid for p in row)
                # Compute 4-byte 1-shot trim/trunk footer: [split_v, min_x, max_x, 0]
                #   split_v == 0: disabled
                #   split_v == 1: full-height [min_x..max_x] trim (all rows 0..h-1)
                #   split_v >= 2: 2-zone bottom trunk [min_x..max_x] for rows >= split_v
                row_lr = []
                for row in grid:
                    l = 0
                    while l < w and lut[row[l]] == 0:
                        l += 1
                    if l == w:
                        row_lr.append((w, -1))
                    else:
                        r = w - 1
                        while r >= l and lut[row[r]] == 0:
                            r -= 1
                        row_lr.append((l, r))
                best_saved = 0
                best_hdr = (0, 0, w - 1, 0)
                suf_l, suf_r = w, -1
                for yy in range(h - 1, -1, -1):
                    l, r = row_lr[yy]
                    if l <= r:
                        if l < suf_l:
                            suf_l = l
                        if r > suf_r:
                            suf_r = r
                    if suf_l <= suf_r:
                        span_w = suf_r - suf_l + 1
                        saved = (h - yy) * (w - span_w)
                        if saved > best_saved:
                            best_saved = saved
                            sv_enc = 1 if yy == 0 else max(2, yy)
                            if sv_enc <= 254 and suf_r <= 254:
                                best_hdr = (sv_enc, suf_l, suf_r, 0)
                if best_saved * 100 < w * h * 15:
                    best_hdr = (0, 0, 0, 0)
                rbank, raddr = alloc_blob(blob + bytes(best_hdr))
                dedup_cache[cache_key] = (rbank, raddr)
            return rbank, raddr, w, h

        # 1. Base 150 SPRITE_TYPE_TABLE entries (0..149) with authoritative (stage, scene, pal, shadow)
        for st_idx in range(SPRITE_TYPE_COUNT):
            hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + st_idx * 4)
            stage_id, scene_id, pal_src, strip_sh = sprite_base_usage[st_idx]
            pin_base = st_idx in stage_multi_scene_types.get(stage_id, set())
            rbank, raddr, w, h = bake_world_sprite(hdr, stage_id, scene_id, pal_src, strip_sh, base_only=pin_base)
            fl = 0x0082 if strip_sh else 0x0080
            d_idx = emit_desc(rbank, raddr, w, h, -(w // 2), -h, fl, (stage_id << 8) | st_idx)
            desc_map[(st_idx, stage_id, scene_id, pal_src)] = d_idx

        # 2. All 6 traffic vehicles x 8 frames (150..197) — RAW UNQUANTIZED 4bpp arcade indices
        #    (0xA stripped -> 0 per otraffic.cpp:205 shadow=7, 0xF -> 0, 1..14 preserved raw for OBJ Pal 3..7!)
        for veh in range(6):
            for fr in range(8):
                hdr = roms.r32be(roms.rom0, TRAFFIC_DATA_ADDR + veh * 0x20 + fr * 4)
                w, h, grid = roms.decode_sprite(hdr, strip_shadow=True)
                src_bank = roms.rom0[hdr + 7] & 3
                src_off = roms.r16be(roms.rom0, hdr + 8)
                cache_key = (1, src_bank, src_off, w, h)
                if cache_key in dedup_cache:
                    rbank, raddr = dedup_cache[cache_key]
                else:
                    blob = bytes(p for row in grid for p in row)
                    rbank, raddr = alloc_blob(blob)
                    dedup_cache[cache_key] = (rbank, raddr)
                emit_desc(rbank, raddr, w, h, -(w // 2), -h, 0x0082, 0x8000 | (veh << 4) | fr)

        # 3. Multi-palette & per-stage (sprite_type, stage_id, scene_id, pal_src) variants (198+)
        for st_idx, stage_id, scene_id, pal_src, strip_sh in sprite_variants:
            hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + st_idx * 4)
            pin_base = st_idx in stage_multi_scene_types.get(stage_id, set())
            rbank, raddr, w, h = bake_world_sprite(hdr, stage_id, scene_id, pal_src, strip_sh, base_only=pin_base)
            fl = 0x0082 if strip_sh else 0x0080
            d_idx = emit_desc(rbank, raddr, w, h, -(w // 2), -h, fl, (stage_id << 8) | st_idx)
            desc_map[(st_idx, stage_id, scene_id, pal_src)] = d_idx
            variant_lookup.append((st_idx, pal_src, d_idx))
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
            rbank, raddr = alloc_blob(bytes(buf) + b"\x00\x00\x00\x00")
            emit_desc(rbank, raddr, w, h, -(w // 2), -h, 0x0080, i)

    return {b: bytes(data) for b, data in banks.items()}, bytes(desc_entries), desc_count, variant_lookup, desc_map


# =============================================================================
# Authentic Start-Line (SPRITE_DEF_PROPS1) & 15-Stage SPRITE_MASTER_TABLE ROM Tables
# =============================================================================
def build_scenery_rom_tables(
    roms: Optional[OutRunRoms],
    sprite_tables: Dict[str, object],
    desc_map: Dict[Tuple[int, int, int, int], int],
    oam: Dict[str, object],
) -> Dict[str, object]:
    """
    Builds compact 65816 FastROM (SNES_F6) binary tables for:
      1. cb_startline_props1 (68 x 8 B in Rev B, 16 x 8 B in synthetic)
      2. 15 per-stage SPRITE_MASTER_TABLE event lists (4 B/event)
      3. Stage-bound scenery patterns (4 B header + N x 8 B entries) where EVERY
         sprite entry already carries its exact pre-resolved per-(stage, scene)
         descriptor ID so Stages 1..14 NEVER render Stage-0-baked sprites!
      4. cb_traffic_veh_pals_tbl (6 x 8 B: per-vehicle palette indices into cb_obj_vehicle_pals)
    """
    FL_HFLIP = 0x01
    FL_NO_WIDE_ADD = 0x02
    FL_COLLIDABLE = 0x04
    FL_ZOOM2 = 0x08

    startline_buf = bytearray()
    stage_event_bins: List[bytes] = []
    stage_event_meta: List[Tuple[int, int]] = []  # (event_count, max_pos)
    pattern_bins: List[bytes] = []

    if roms is not None:
        props1_raw: List[Dict[str, int]] = sprite_tables["props1_raw"]
        stage_scenery_events: List[List[Tuple[int, int, int]]] = sprite_tables["stage_scenery_events"]
        pattern_defs: Dict[int, Tuple[int, List[Dict[str, int]]]] = sprite_tables["pattern_defs"]

        # 1. SPRITE_DEF_PROPS1 (68 Start-Line entries -> Stage 0 Scene 0 descriptors)
        for e in props1_raw:
            idx = e["idx"]
            st = e["st"]
            pal = e["pal_src"]
            d_id = desc_map.get((st, 0, 0, pal), st)
            xw = e["xw"]
            yw_px = min(255, (e["yw"] + 128) >> 8)
            z_half = max(4, min(250, e["z_orig"] >> 1))
            fh = e["func_holder"]
            fl = 0
            if e["ctrl"] & 0x01:
                fl |= FL_HFLIP
            if (e["ctrl"] & 0x04) or idx in (44, 45, 46, 47):
                # Authentic OSprites::WIDE_ROAD (bit 2 = $04): anchor directly to Road 0
                # without adding road_width<<1 (puts Right Palms in center median, Start Arch over Road 0!)
                fl |= FL_NO_WIDE_ADD
            if fh in (0, 4, 7) and idx not in (46, 47):
                fl |= FL_COLLIDABLE
            if fh in (8, 13):
                fl |= FL_ZOOM2
            dp = e["draw_props"] & 0x0F
            startline_buf.extend(struct.pack("<HhBBBB", d_id, xw, yw_px, z_half, fl, dp))

        # 2 & 3. Per-Stage SPRITE_MASTER_TABLE events + stage-and-scene-bound pattern copies
        stage_pat_map: Dict[Tuple[int, int, int], int] = {}  # (stage_id, scene_id, pat_idx) -> stage_pat_id
        for s in range(CB_STAGE_COUNT):
            ev_buf = bytearray()
            max_pos = 0
            for pos, total_spr, pat_idx in stage_scenery_events[s]:
                scene_id = (0 if pos < STAGE0_SCENE1_START_POS else 1) if s == 0 else 0
                key = (s, scene_id, pat_idx)
                if key not in stage_pat_map:
                    sp_id = len(pattern_bins)
                    stage_pat_map[key] = sp_id
                    freq_mask, pentries = pattern_defs[pat_idx]
                    pbuf = bytearray(struct.pack("<HH", freq_mask & 0xFFFF, len(pentries)))
                    for pe in pentries:
                        st = pe["st"]
                        pal = pe["pal_src"]
                        d_id = desc_map.get((st, s, scene_id, pal), st)
                        xw = pe["xw"]
                        yw_px = min(255, pe["yw_raw"] >> 1)
                        fh = pe["func_holder"]
                        fl = FL_HFLIP if pe["hflip"] else 0
                        if fh in (2, 5, 6):  # Overhead clouds / Checkpoint arches
                            fl |= FL_NO_WIDE_ADD
                        if fh in (0, 4, 7, 9, 12) and yw_px == 0:
                            fl |= FL_COLLIDABLE
                        if fh in (8, 13):
                            fl |= FL_ZOOM2
                        dp = pe["draw_props"] & 0x0F
                        pbuf.extend(struct.pack("<HhBBBB", d_id, xw, yw_px, fh, fl, dp))
                    pattern_bins.append(bytes(pbuf))
                sp_id = stage_pat_map[key]
                assert sp_id < 256, f"Stage-bound pattern count exceeded 255: {sp_id}"
                ev_buf.extend(struct.pack("<HBB", pos & 0xFFFF, total_spr & 0xFF, sp_id & 0xFF))
                if pos > max_pos:
                    max_pos = pos
            stage_event_bins.append(bytes(ev_buf))
            stage_event_meta.append((len(stage_scenery_events[s]), max_pos))

        # 4. Per-vehicle authentic TRAFFIC_PROPS palette indices inside cb_obj_vehicle_pals
        #    6 rows x 8 bytes: [count, pal_idx_0..pal_idx_6]
        ordered_vpals: List[int] = oam["obj_vehicle_pal_src_ids"]
        vpal_to_idx = {vp: i for i, vp in enumerate(ordered_vpals)}
        traffic_auth_pals: Dict[int, List[int]] = sprite_tables["traffic_auth_pals"]
        veh_pals_tbl = bytearray()
        for veh in range(6):
            idxs = [vpal_to_idx[p] for p in traffic_auth_pals.get(veh, []) if p in vpal_to_idx]
            if not idxs:
                idxs = [veh % max(1, len(ordered_vpals))]
            idxs = idxs[:7]
            row = [len(idxs)] + idxs + [idxs[0]] * (7 - len(idxs))
            veh_pals_tbl.extend(bytes(row))
    else:
        # Clean-room synthetic Start Line (16 entries: Start Arch, pillars, palms, billboards, bushes)
        synth_start = [
            (2, -300, 0, 80, FL_NO_WIDE_ADD | FL_COLLIDABLE, 0x08),
            (10, 300, 0, 80, FL_NO_WIDE_ADD | FL_COLLIDABLE, 0x08),
            (7, 0, 10, 80, FL_NO_WIDE_ADD, 0x08),
            (0, -340, 0, 24, FL_COLLIDABLE, 0x08),
            (8, 340, 0, 36, FL_HFLIP | FL_COLLIDABLE, 0x08),
            (0, -340, 0, 56, FL_COLLIDABLE, 0x08),
            (8, 340, 0, 68, FL_HFLIP | FL_COLLIDABLE, 0x08),
            (0, -340, 0, 108, FL_COLLIDABLE, 0x08),
            (8, 340, 0, 120, FL_HFLIP | FL_COLLIDABLE, 0x08),
            (1, 360, 0, 136, 0, 0x08),
            (0, -340, 0, 156, FL_COLLIDABLE, 0x08),
            (8, 340, 0, 168, FL_HFLIP | FL_COLLIDABLE, 0x08),
            (4, -220, 0, 184, FL_ZOOM2, 0x08),
            (4, 220, 0, 196, FL_ZOOM2, 0x08),
            (3, -240, 0, 212, FL_ZOOM2, 0x08),
            (3, 240, 0, 224, FL_ZOOM2, 0x08),
        ]
        for d_id, xw, yw_px, z_half, fl, dp in synth_start:
            startline_buf.extend(struct.pack("<HhBBBB", d_id, xw, yw_px, z_half, fl, dp))

        # 15 synthetic stage patterns + event lists
        synth_scenery_ids = [0, 1, 2, 3, 4, 8, 9, 10, 11, 12, 16, 17, 18, 19, 20, 24, 25, 26, 27, 28]
        for s in range(CB_STAGE_COUNT):
            pbuf = bytearray(struct.pack("<HH", 0xAAAA, 4))
            base_i = s % len(synth_scenery_ids)
            for k in range(4):
                d_id = synth_scenery_ids[(base_i + k * 3) % len(synth_scenery_ids)]
                xw = -340 if (k & 1) == 0 else 340
                fl = (FL_HFLIP if (k & 1) else 0) | FL_COLLIDABLE
                pbuf.extend(struct.pack("<HhBBBB", d_id, xw, 0, 0, fl, 0x08))
            pattern_bins.append(bytes(pbuf))

            ev_buf = bytearray()
            for e_i in range(32):
                pos = 20 + e_i * 58
                ev_buf.extend(struct.pack("<HBB", pos, 12, s))
            stage_event_bins.append(bytes(ev_buf))
            stage_event_meta.append((32, 20 + 31 * 58))

        veh_pals_tbl = bytearray()
        for veh in range(6):
            veh_pals_tbl.extend(bytes([1, veh, veh, veh, veh, veh, veh, veh]))

    return {
        "startline_props1": bytes(startline_buf),
        "startline_count": len(startline_buf) // 8,
        "stage_event_bins": stage_event_bins,
        "stage_event_meta": stage_event_meta,
        "pattern_bins": pattern_bins,
        "pattern_count": len(pattern_bins),
        "traffic_veh_pals_tbl": bytes(veh_pals_tbl),
    }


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
    tracks: Dict[str, object],
    oam: Dict[str, object],
    fx_banks: Dict[int, bytes],
    spr_desc_bin: bytes,
    spr_desc_count: int,
    variant_lookup: List[Tuple[int, int, int]],
    scenery: Dict[str, object],
    sfx_brrs: List[Tuple[str, bytes, int]],
) -> None:
    """Writes binary banks into gen/bin/ and emits gen/cb_assets.i + gen/cb_assets_rom.s."""
    # Pack Stage Palettes, Scene Accents, Backdrops & Full Sky/Ground Ramps into binary files
    bg1_pals_bin = b"".join(struct.pack("<16H", *p) for p in stages["bg1_pals"])
    bg1_accents_bin = b"".join(
        struct.pack("<7H", *acc)
        for st_scenes in stages["bg1_scene_accents"]
        for acc in st_scenes
    )
    bg2_pals_bin = b"".join(struct.pack("<96H", *p) for p in stages["bg2_pals"])
    bg3_pals_bin = b"".join(struct.pack("<8H", *p) for p in stages["bg3_pals"])
    backdrop_bin = b"".join(struct.pack("<8H", *b) for b in stages["backdrops"])
    sky_ramps_bin = b"".join(struct.pack("<64H", *r) for r in stages["sky_ramps"])
    gnd_ramps_bin = b"".join(struct.pack("<16H", *r) for r in stages["gnd_ramps"])

    p_bg1_pals = write_bin(out_dir, "stage_bg1_pals.bin", bg1_pals_bin)
    p_bg1_accents = write_bin(out_dir, "stage_bg1_scene_accents.bin", bg1_accents_bin)
    p_bg2_pals = write_bin(out_dir, "stage_bg2_pals.bin", bg2_pals_bin)
    p_bg3_pals = write_bin(out_dir, "stage_bg3_road1_pals.bin", bg3_pals_bin)
    p_backdrop = write_bin(out_dir, "stage_backdrop_cols.bin", backdrop_bin)
    p_sky_ramps = write_bin(out_dir, "stage_sky_ramps.bin", sky_ramps_bin)
    p_gnd_ramps = write_bin(out_dir, "stage_gnd_ramps.bin", gnd_ramps_bin)

    p_bg2_r0_tiles = write_bin(out_dir, "bg2_road0_tiles.bin", roads["bg2_road0_tiles"])
    p_bg2_r0_map = write_bin(out_dir, "bg2_road0_map.bin", roads["bg2_road0_map"])
    p_bg3_r1_tiles = write_bin(out_dir, "bg3_road1_tiles.bin", roads["bg3_road1_tiles"])
    p_bg3_r1_map = write_bin(out_dir, "bg3_road1_map.bin", roads["bg3_road1_map"])

    # Skyboxes distributed across SNES_F1..SNES_F4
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

    # OAM palettes, Ferrari brake words, dynamic OBJ vehicle palettes, smoke CHR, Ferrari frames & metasprites -> SNES_F5
    p_oam_pals = write_bin(out_dir, "oam_pals.bin", oam["oam_pals"])
    p_ferrari_brake = write_bin(out_dir, "ferrari_brake_cols.bin", oam["ferrari_brake_cols"])
    p_obj_veh_pals = write_bin(out_dir, "obj_vehicle_pals.bin", oam["obj_vehicle_pals"])
    p_oam_smoke = write_bin(out_dir, "oam_smoke_chr.bin", oam["oam_smoke_chr"])
    p_ferrari_meta = write_bin(out_dir, "oam_ferrari_metasprites.bin", oam["ferrari_meta_blob"])
    ferrari_chr_paths: List[str] = []
    for i, chrb in enumerate(oam["ferrari_chr_list"]):
        ferrari_chr_paths.append(write_bin(out_dir, f"oam_ferrari_{i:02d}.chr", chrb))

    # FX3 unpacked sprite banks $48..$6E
    fx_bank_paths: List[Tuple[int, str]] = []
    for bank in sorted(fx_banks.keys()):
        fx_bank_paths.append((bank, write_bin(out_dir, f"fx_spr_{bank:02x}.bin", fx_banks[bank])))

    # FX3 descriptor directory, multi-palette variant lookup table, & dilated Ferrari 1-bit masks in Bank $6F
    p_spr_desc = write_bin(out_dir, "fx_sprite_desc_table.bin", spr_desc_bin)
    var_buf = bytearray()
    for st_i, pal_i, d_i in sorted(variant_lookup):
        var_buf.extend(struct.pack("<BBH", st_i & 0xFF, pal_i & 0xFF, d_i & 0xFFFF))
    var_buf.extend(struct.pack("<BBH", 0xFF, 0xFF, 0xFFFF))  # Sentinel terminator
    p_spr_variants = write_bin(out_dir, "fx_sprite_pal_variants.bin", bytes(var_buf))

    mask_paths: List[str] = []
    for i, (mbytes, _, _, _, _) in enumerate(oam["ferrari_masks"]):
        mask_paths.append(write_bin(out_dir, f"fx_ferrari_mask_{i:02d}.msk", mbytes))

    # Scenery tables (Start-Line PROPS1, 15-stage SPRITE_MASTER_TABLE events, stage-bound patterns, traffic pal LUT) -> SNES_F6
    p_startline_props1 = write_bin(out_dir, "startline_props1.bin", scenery["startline_props1"])
    p_traffic_veh_pals = write_bin(out_dir, "traffic_veh_pals_tbl.bin", scenery["traffic_veh_pals_tbl"])
    stage_ev_paths: List[str] = []
    for s, evb in enumerate(scenery["stage_event_bins"]):
        stage_ev_paths.append(write_bin(out_dir, f"scenery_ev_{s:02d}.bin", evb))
    pat_paths: List[str] = []
    for pi, pb in enumerate(scenery["pattern_bins"]):
        pat_paths.append(write_bin(out_dir, f"scenery_pat_{pi:03d}.bin", pb))

    # Track splines (ROM5..ROM9: 3 stages/bank = 24,240 B <= 32 KB) + split/bonus/curves/wh/heightmaps (ROM10)
    track_spline_paths: List[str] = []
    track_curve_paths: List[str] = []
    track_wh_paths: List[str] = []
    for s in range(CB_STAGE_COUNT):
        track_spline_paths.append(write_bin(out_dir, f"track_spline_{s:02d}.bin", tracks["stage_splines"][s]))
        track_curve_paths.append(write_bin(out_dir, f"track_curve_{s:02d}.bin", tracks["stage_curves"][s]))
        track_wh_paths.append(write_bin(out_dir, f"track_wh_{s:02d}.bin", tracks["stage_whs"][s]))
    p_split_spline = write_bin(out_dir, "track_split_spline.bin", tracks["split_spline"])
    p_split_curve = write_bin(out_dir, "track_split_curve.bin", tracks["split_curve"])
    p_split_wh = write_bin(out_dir, "track_split_wh.bin", tracks["split_wh"])
    p_bonus_spline = write_bin(out_dir, "track_bonus_spline.bin", tracks["bonus_spline"])
    p_bonus_curve = write_bin(out_dir, "track_bonus_curve.bin", tracks["bonus_curve"])
    p_bonus_wh = write_bin(out_dir, "track_bonus_wh.bin", tracks["bonus_wh"])
    hm_paths: List[str] = []
    for hi, hmb in enumerate(tracks["heightmap_blocks"]):
        hm_paths.append(write_bin(out_dir, f"track_hm_{hi:03d}.bin", hmb))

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
        ".ifndef CB_STAGE_COUNT",
        f"CB_STAGE_COUNT              = {CB_STAGE_COUNT}",
        ".endif",
        f"CB_STAGE_SCENE_COUNT        = {CB_STAGE_SCENE_COUNT}",
        "CB_STAGE_BG1_PAL_STRIDE     = 32",
        "CB_STAGE_SCENE_ACCENT_BYTES = 14",
        "CB_STAGE_BG2_PAL_STRIDE     = 192",
        "CB_STAGE_BG3_PAL_STRIDE     = 16",
        "CB_STAGE_BACKDROP_STRIDE    = 16",
        "CB_STAGE_SKY_RAMP_STRIDE    = 128",
        "CB_STAGE_GND_RAMP_STRIDE    = 32",
        "CB_ASSET_PTR_STRIDE         = 8",
        "",
        f"CB_BG2_ROAD0_TILE_BASE      = {CB_BG2_ROAD0_TILE_BASE}",
        f"CB_BG2_ROAD0_TILE_COUNT     = {roads['bg2_road0_tile_count']}",
        ".ifndef CB_BG2_ROAD0_LIGHT_Y",
        f"CB_BG2_ROAD0_LIGHT_Y        = {CB_BG2_ROAD0_LIGHT_Y}",
        ".endif",
        ".ifndef CB_BG2_ROAD0_DARK_Y",
        f"CB_BG2_ROAD0_DARK_Y         = {CB_BG2_ROAD0_DARK_Y}",
        ".endif",
        ".ifndef CB_BG2_ROAD0_ROWS",
        f"CB_BG2_ROAD0_ROWS           = {CB_BG2_ROAD0_ROWS}",
        ".endif",
        f"CB_BG2_ROAD0_CENTER_X       = {CB_BG2_ROAD0_CENTER_X}",
        "",
        f"CB_BG3_ROAD1_TILE_COUNT     = {roads['bg3_road1_tile_count']}",
        ".ifndef CB_BG3_ROAD1_LIGHT_Y",
        f"CB_BG3_ROAD1_LIGHT_Y        = {CB_BG3_ROAD1_LIGHT_Y}",
        ".endif",
        ".ifndef CB_BG3_ROAD1_DARK_Y",
        f"CB_BG3_ROAD1_DARK_Y         = {CB_BG3_ROAD1_DARK_Y}",
        ".endif",
        ".ifndef CB_BG3_ROAD1_ROWS",
        f"CB_BG3_ROAD1_ROWS           = {CB_BG3_ROAD1_ROWS}",
        ".endif",
        ".ifndef CB_BG3_ROAD1_BLANK_Y",
        f"CB_BG3_ROAD1_BLANK_Y        = {CB_BG3_ROAD1_BLANK_Y}",
        ".endif",
        f"CB_BG3_ROAD1_CENTER_X       = {CB_BG3_ROAD1_CENTER_X}",
        "",
        ".ifndef CB_FERRARI_POSE_COUNT",
        f"CB_FERRARI_POSE_COUNT       = {CB_FERRARI_POSE_COUNT}",
        ".endif",
        f"CB_OBJ_VEH_PAL_COUNT        = {oam['obj_vehicle_pal_count']}",
        f"CB_SPRITE_DESC_COUNT        = {spr_desc_count}",
        f"CB_SPRITE_VARIANT_COUNT     = {len(variant_lookup)}",
        f"CB_STARTLINE_PROPS1_COUNT   = {scenery['startline_count']}",
        f"CB_SCENERY_PAT_COUNT        = {scenery['pattern_count']}",
        f"CB_SFX_COUNT                = {len(sfx_bank_assign)}",
        f"CB_ROAD_END_SEG             = ${CB_ROAD_END_SEG:04X}",
        f"CB_STAGE_SPLINE_LEN         = {CB_STAGE_SPLINE_LEN}",
        f"CB_SPLIT_SPLINE_LEN         = {CB_SPLIT_SPLINE_LEN}",
        f"CB_BONUS_SPLINE_LEN         = {CB_BONUS_SPLINE_LEN}",
        f"CB_HEIGHTMAP_COUNT          = {len(hm_paths)}",
        "",
        "; Bank $6F Table Binary Layouts (CB_ROM_BANK_MASK_DIR):",
        ";   cb_sprite_desc_table      : 16 B CbSpriteDesc entries (cb_abi.i)",
        ";     - Real Rev B: 0..149 base world, 150..197 raw 4bpp OBJ traffic, 198+ multi-pal variants",
        ";     - Synthetic : 0..31 procedural world & traffic objects",
        ";   cb_sprite_pal_variant_tbl : 4 B entries (.byte sprite_type, pal_src; .word desc_idx), $FFFF term",
        ";   cb_ferrari_mask_table     : 8 B entries (12 poses, dilated 2x1 interleaved GSU 1-bit MSB-first masks)",
        ";     +0: mask_addr (u16 in $6F), +2: width_bytes (u16), +4: height_gsu (u16),",
        ";     +6: lo=anchor_lx (int8 logical X), hi=anchor_gy (int8 GSU Y)",
        "",
        ".ifndef CB_ASSETS_ROM_UNIT",
        "        .import cb_stage_bg1_pals",
        "        .import cb_stage_bg1_scene_accents",
        "        .import cb_stage_bg2_pals",
        "        .import cb_stage_bg3_road1_pals",
        "        .import cb_stage_backdrop_cols",
        "        .import cb_stage_sky_ramp_tbl",
        "        .import cb_stage_gnd_ramp_tbl",
        "        .import cb_stage_sky_voff_tbl",
        "        .import cb_stage_sky_tiles_tbl",
        "        .import cb_stage_sky_map_tbl",
        "        .import cb_bg2_road0_tiles, cb_bg2_road0_tiles_end",
        "        .import cb_bg2_road0_map, cb_bg2_road0_map_end",
        "        .import cb_bg3_road1_tiles, cb_bg3_road1_tiles_end",
        "        .import cb_bg3_road1_map, cb_bg3_road1_map_end",
        "        .import cb_oam_pals",
        "        .import cb_oam_passenger_pal",
        "        .import cb_ferrari_brake_cols",
        "        .import cb_obj_vehicle_pals",
        "        .import cb_oam_smoke_chr, cb_oam_smoke_chr_end",
        "        .import cb_oam_ferrari_frames",
        "        .import cb_oam_ferrari_metasprites",
        "        .import cb_sprite_desc_table",
        "        .import cb_sprite_pal_variant_tbl",
        "        .import cb_ferrari_mask_table",
        "        .import cb_startline_props1",
        "        .import cb_stage_scenery_tbl",
        "        .import cb_scenery_pat_ptrs",
        "        .import cb_scenery_patterns",
        "        .import cb_traffic_veh_pals_tbl",
        "        .import cb_sfx_brr_table",
        "        .import cb_split_spline, cb_split_curve, cb_split_wh",
        "        .import cb_bonus_spline, cb_bonus_curve, cb_bonus_wh",
        "        .import cb_heightmap_ptrs",
    ]
    for s in range(CB_STAGE_COUNT):
        inc_lines.append(f"        .import cb_track_spline_{s:02d}, cb_track_curve_{s:02d}, cb_track_wh_{s:02d}")
    inc_lines.extend([
        ".endif",
        "",
        ".endif ; __CB_ASSETS_DEFINED__",
        "",
    ])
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
        "; Exported symbols locked in Swarm 1 ABI (#4/#6) + Workstream 2 Palette/OBJ ABI",
        ".export cb_stage_bg1_pals",
        ".export cb_stage_bg1_scene_accents",
        ".export cb_stage_bg2_pals",
        ".export cb_stage_bg3_road1_pals",
        ".export cb_stage_backdrop_cols",
        ".export cb_stage_sky_ramp_tbl",
        ".export cb_stage_gnd_ramp_tbl",
        ".export cb_stage_sky_voff_tbl",
        ".export cb_stage_sky_tiles_tbl",
        ".export cb_stage_sky_map_tbl",
        ".export cb_bg2_road0_tiles, cb_bg2_road0_tiles_end",
        ".export cb_bg2_road0_map, cb_bg2_road0_map_end",
        ".export cb_bg3_road1_tiles, cb_bg3_road1_tiles_end",
        ".export cb_bg3_road1_map, cb_bg3_road1_map_end",
        ".export cb_oam_pals",
        ".export cb_oam_passenger_pal",
        ".export cb_ferrari_brake_cols",
        ".export cb_obj_vehicle_pals",
        ".export cb_oam_smoke_chr, cb_oam_smoke_chr_end",
        ".export cb_oam_ferrari_frames",
        ".export cb_oam_ferrari_metasprites",
        ".export cb_sprite_desc_table",
        ".export cb_sprite_pal_variant_tbl",
        ".export cb_ferrari_mask_table",
        ".export cb_startline_props1",
        ".export cb_stage_scenery_tbl",
        ".export cb_scenery_pat_ptrs",
        ".export cb_scenery_patterns",
        ".export cb_traffic_veh_pals_tbl",
        ".export cb_sfx_brr_table",
        ".export cb_split_spline, cb_split_curve, cb_split_wh",
        ".export cb_bonus_spline, cb_bonus_curve, cb_bonus_wh",
        ".export cb_heightmap_ptrs",
    ]
    for s in range(CB_STAGE_COUNT):
        s_lines.append(f".export cb_track_spline_{s:02d}, cb_track_curve_{s:02d}, cb_track_wh_{s:02d}")
    s_lines.extend([
        "",
        "; ------------------------------------------------------------------------------",
        "; SNES_F0: Stage Palettes, Scene Accents, Backdrops, Full Ramps & Road 0/1",
        "; ------------------------------------------------------------------------------",
        '.segment "SNES_F0"',
        "",
        "cb_stage_bg1_pals:",
        f'        .incbin "{p_bg1_pals}"',
        "cb_stage_bg1_scene_accents:",
        f'        .incbin "{p_bg1_accents}"',
        "cb_stage_bg2_pals:",
        f'        .incbin "{p_bg2_pals}"',
        "cb_stage_bg3_road1_pals:",
        f'        .incbin "{p_bg3_pals}"',
        "cb_stage_backdrop_cols:",
        f'        .incbin "{p_backdrop}"',
        "cb_stage_sky_ramp_tbl:",
        f'        .incbin "{p_sky_ramps}"',
        "cb_stage_gnd_ramp_tbl:",
        f'        .incbin "{p_gnd_ramps}"',
        "cb_stage_sky_voff_tbl:",
        "        .word " + ", ".join(str(v) for v in stages["sky_voffs"]),
        "",
        "cb_stage_sky_tiles_tbl:",
    ])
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
        "; SNES_F5: OAM Palettes, Brake Words, Vehicle Pals, Smoke CHR, Ferrari Frames",
        "; ------------------------------------------------------------------------------",
        '.segment "SNES_F5"',
        "",
        "cb_oam_pals:",
        f'        .incbin "{p_oam_pals}"',
        "cb_oam_passenger_pal = cb_oam_pals + 32",
        "",
        "cb_ferrari_brake_cols:",
        f'        .incbin "{p_ferrari_brake}"',
        "",
        "cb_obj_vehicle_pals:",
        f'        .incbin "{p_obj_veh_pals}"',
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
        "; FX_SPR_48..FX_SPR_6E: Linear Unpacked 1B/Texel FX3 World & Raw Traffic Sprites",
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
        "; FX_MASK_6F: CbSpriteDesc Directory, Multi-Pal Variants & Ferrari 1-Bit Masks",
        "; ------------------------------------------------------------------------------",
        '.segment "FX_MASK_6F"',
        "",
        "cb_sprite_desc_table:",
        f'        .incbin "{p_spr_desc}"',
        "",
        "cb_sprite_pal_variant_tbl:",
        f'        .incbin "{p_spr_variants}"',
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
        "; SNES_F6: Authentic Start-Line (PROPS1), 15-Stage SPRITE_MASTER_TABLE & Patterns",
        "; ------------------------------------------------------------------------------",
        '.segment "SNES_F6"',
        "",
        "cb_startline_props1:",
        f'        .incbin "{p_startline_props1}"',
        "",
        "cb_traffic_veh_pals_tbl:",
        f'        .incbin "{p_traffic_veh_pals}"',
        "",
        "cb_stage_scenery_tbl:",
    ])
    for s in range(CB_STAGE_COUNT):
        ev_cnt, max_pos = scenery["stage_event_meta"][s]
        s_lines.append(
            f"        .word .loword(_cb_scen_ev_{s:02d}), ^_cb_scen_ev_{s:02d}, {ev_cnt}, {max_pos}"
        )
    s_lines.append("")
    for s, path in enumerate(stage_ev_paths):
        s_lines.append(f"_cb_scen_ev_{s:02d}:")
        s_lines.append(f'        .incbin "{path}"')
    s_lines.append("")
    s_lines.append("cb_scenery_pat_ptrs:")
    for pi in range(scenery["pattern_count"]):
        s_lines.append(f"        .word .loword(_cb_scen_pat_{pi:03d})")
    s_lines.append("")
    s_lines.append("cb_scenery_patterns:")
    for pi, path in enumerate(pat_paths):
        s_lines.append(f"_cb_scen_pat_{pi:03d}:")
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

    s_lines.extend([
        "",
        "; ------------------------------------------------------------------------------",
        "; ROM5..ROM9 ($85..$89): Authentic 15-Stage Road Splines (3 stages/bank, GSU readable)",
        "; ------------------------------------------------------------------------------",
    ])
    for s in range(CB_STAGE_COUNT):
        rom_bank_num = 5 + (s // 3)
        if s % 3 == 0:
            s_lines.append(f'.segment "ROM{rom_bank_num}"')
        s_lines.append(f"cb_track_spline_{s:02d}:")
        s_lines.append(f'        .incbin "{track_spline_paths[s]}"')

    s_lines.extend([
        "",
        "; ------------------------------------------------------------------------------",
        "; ROM10 ($8A): Split/Bonus Splines, Curve Tables, Width/Height Tables & Heightmaps",
        "; ------------------------------------------------------------------------------",
        '.segment "ROM10"',
        "",
        "cb_split_spline:",
        f'        .incbin "{p_split_spline}"',
        "cb_bonus_spline:",
        f'        .incbin "{p_bonus_spline}"',
        "",
        "cb_split_curve:",
        f'        .incbin "{p_split_curve}"',
        "cb_split_wh:",
        f'        .incbin "{p_split_wh}"',
        "cb_bonus_curve:",
        f'        .incbin "{p_bonus_curve}"',
        "cb_bonus_wh:",
        f'        .incbin "{p_bonus_wh}"',
        "",
    ])
    for s in range(CB_STAGE_COUNT):
        s_lines.append(f"cb_track_curve_{s:02d}:")
        s_lines.append(f'        .incbin "{track_curve_paths[s]}"')
        s_lines.append(f"cb_track_wh_{s:02d}:")
        s_lines.append(f'        .incbin "{track_wh_paths[s]}"')
    s_lines.append("")
    s_lines.append("cb_heightmap_ptrs:")
    for hi in range(len(hm_paths)):
        s_lines.append(f"        .word .loword(_cb_hm_{hi:03d})")
    s_lines.append("")
    for hi, path in enumerate(hm_paths):
        s_lines.append(f"_cb_hm_{hi:03d}:")
        s_lines.append(f'        .incbin "{path}"')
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

        # 1b. Authentic 15-Stage Rev B Track Splines, Split/Bonus Paths, Curves, W/H & Heightmaps
        tracks = build_track_assets(roms_obj)

        # 2. 15 Stage Palettes (100% scenery-dedicated 8+7 BG1, ramps) & 15 Skyboxes
        stages = extract_all_stages(roms_obj, sfx_jar, tmp_root)

        # 3. OAM Ferrari (12 poses + passengers), Brake Words, OBJ Vehicle Pals, Smoke CHR & GSU Masks
        oam = build_oam_assets(roms_obj, stages["sprite_tables"])

        # 4. FX3 Unpacked 1B/Texel Sprite Banks ($48..$6E) & Descriptor Dir ($6F)
        fx_banks, spr_desc_bin, spr_desc_count, variant_lookup, desc_map = pack_fx3_sprites(
            roms_obj, stages["bg1_pals"], stages["bg1_scene_accents"], stages["sprite_tables"]
        )

        # 4b. Authentic Start-Line (SPRITE_DEF_PROPS1) & 15-Stage SPRITE_MASTER_TABLE ROM Tables
        scenery = build_scenery_rom_tables(roms_obj, stages["sprite_tables"], desc_map, oam)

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
        out_dir, synthetic, stages, roads, tracks, oam, fx_banks, spr_desc_bin, spr_desc_count, variant_lookup, scenery, sfx_brrs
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
        "traffic_obj_promoted": True,
        "pal2_fallbacks": 0,
        "sprite_pal_variants": len(variant_lookup),
        "obj_vehicle_pal_count": oam["obj_vehicle_pal_count"],
        "obj_vehicle_pal_src_ids": oam["obj_vehicle_pal_src_ids"],
        "stage_sky_tile_counts": stages["sky_counts"],
        "stage_sky_voffs": stages["sky_voffs"],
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
            "fx_sprite_variant_count": len(variant_lookup),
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
