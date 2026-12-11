#!/usr/bin/env python3
"""
verify_assets.py — CannonBall-SFX Offline Asset, Palette & Audio Golden Verifier.

Audits extracted assets in `gen/` against authoritative OutRun Rev B arcade ROMs
in `--rom-dir` across five mechanical quality gates:
  1. pal_src Coverage Audit:
       Scans SPRITE_DEF_PROPS1 (0x2B70), SPRITE_DEF_PROPS2 (0x2FB2),
       SPRITE_MASTER_TABLE (0x1A43C across all 15 stages), and TRAFFIC_PROPS
       (0x4CFA) / TRAFFIC_DATA (0x5424), comparing against gen/ descriptors and
       extracted sprite blobs to count pal_src=2 fallback misses, traffic
       palette mismatches, and multi-palette collisions per sprite_type.
  2. 0xA Hardware Shadow Nibble Audit:
       Compares decoded ROM sprites vs gen/bin/fx_spr_*.bin and
       gen/bin/oam_ferrari_*.chr to report opaque 0xA shadow blotches on world
       sprites, traffic frames, and Ferrari poses (distinguishing hardware
       shadow-enabled sprites from shadow-disabled sprites).
  3. Scenery & Vehicle Color Fidelity (CIE Lab ΔE) + 3-Panel Visual Preview:
       Computes CIE76 Lab ΔE for Start-Line hero scenery (START banner 112/113,
       light towers 13/119, palms 15, huts/bushes 52, flagman 121/122, crowds
       137..144) and all 6 traffic vehicles against true-color Rev B RGBA.
       When --preview-dir is passed, renders a crisp 3-panel 2x side-by-side
       contact sheet PNG (`startline_15col_preview.png`).
  4. MSU-1 Audio Audit (--audio, enabled by default):
       Parses gen/CannonBall-1..4.pcm ("MSU1" header, duration, loop start,
       loop length, peak amplitude) and traces ALL enabled channels of
       DATA_MAGICAL, DATA_BREEZE, DATA_SPLASH, DATA_LASTWAVE in epr-10187.88
       using the corrected `not (fm_flags & 0x40)` SAMPLE_LEVEL check to flag
       truncated tracks or truncated channel loops.
  5. BRR SFX Pitch Audit:
       Parses Z80 0x93 <VOICE_PITCH> commands for the 18 SegaPCM SFX in
       epr-10187.88 and compares authentic SegaPCM rates (`125 * delta` Hz,
       SPC pitch `delta * 16`) against emitted pitch tables / default SPC pitch.

Exit Code Contract:
  0 — All active gates PASS.
  1 — One or more gates FAIL (violations detected).
  2 — CLI / environment error (missing ROMs or gen directory).
"""

from __future__ import annotations

import argparse
from collections import defaultdict
import json
import math
import re
import struct
import sys
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Set, Tuple

# Import OutRunRoms and color/PNG helpers from sibling tools/extract_assets.py
TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import extract_assets as ea  # noqa: E402


# =============================================================================
# Authoritative OutRun Rev B ROM Addresses & Constants
# =============================================================================
SPRITE_DEF_PROPS1_ADDR = 0x2B70   # 68 Start-Line entries (count at 0x2B6E = 0x44)
SPRITE_DEF_PROPS1_COUNT = 68
SPRITE_DEF_PROPS2_ADDR = 0x2FB2   # 64 Hi-Score/Goal entries (count at 0x2FB0 = 0x40)
SPRITE_DEF_PROPS2_COUNT = 64
SPRITE_TYPE_TABLE_ADDR = 0x11ED2  # 150 sprite frame header pointers
SPRITE_TYPE_COUNT = 150
SPRITE_MASTER_TABLE_ADDR = 0x1A43C
ROAD_SEG_TABLE_ADDR = 0xE528
TRAFFIC_PROPS_ADDR = 0x4CFA       # 21 entries x 8 B (vehicle types 0..5)
TRAFFIC_PROPS_COUNT = 21
TRAFFIC_DATA_ADDR = 0x5424        # 6 vehicles x 8 frames x 4 B

# Current hardcoded traffic palettes used by extract_assets.py
EXTRACT_TRAFFIC_DEFAULT_PALS = [13, 15, 17, 19, 21, 23]

# Key Start-Line hero sprites (type_id, name, authentic_pal, shadow_hw_enabled)
STARTLINE_HERO_SPECS: List[Tuple[int, str, int, bool]] = [
    (112, "START_L", 69, False),
    (113, "START_R", 69, False),
    (13, "TOWER_L", 122, False),
    (119, "TOWER_R", 122, False),
    (15, "PALM", 54, True),
    (52, "BUSH_HUT", 103, True),
    (121, "FLAGMAN_1", 9, True),
    (122, "FLAGMAN_2", 9, True),
    (137, "CROWD_137", 190, True),
    (138, "CROWD_138", 190, True),
    (139, "CROWD_139", 191, True),
    (140, "CROWD_140", 191, True),
    (141, "CROWD_141", 191, True),
    (142, "CROWD_142", 192, True),
    (143, "CROWD_143", 193, True),
    (144, "CROWD_144", 193, True),
]

# Locked Target 15-Color Scene-Switched BG1 Palette for Stage 0 Start-Line:
#   Slot 0      : Transparent
#   Slots 1..8  : 8 Pinned Stage-0 Base colors (shared across Stage 0 scenery)
#   Slots 9..15 : 7 Start-Line Accents (swapped out cleanly past Start-Line)
LOCKED_STARTLINE_BG1_RGB5: List[Tuple[int, int, int]] = [
    (0, 0, 0),     # 0: transparent
    # --- 8 Pinned Stage-0 Base ---
    (1, 1, 1),     # 1: opaque black / outline
    (30, 30, 30),  # 2: bright white (START sign, tower, clouds)
    (22, 23, 24),  # 3: cool light grey / silver
    (0, 13, 8),    # 4: deep palm green
    (2, 22, 2),    # 5: bright palm green
    (24, 19, 15),  # 6: warm sand / light trunk / hut roof
    (18, 13, 10),  # 7: mid trunk brown / warm shadow
    (9, 11, 15),   # 8: dark slate / navy shadow
    # --- 7 Start-Line Accents ---
    (30, 0, 0),    # 9: signal red (START letters, tower lights)
    (22, 0, 12),   # 10: deep red / magenta crowd & hut trim
    (30, 28, 0),   # 11: signal yellow / gold (lights, flagman)
    (25, 13, 2),   # 12: warm orange / amber accent
    (0, 9, 23),    # 13: royal blue (tower pillars, outfits)
    (0, 22, 26),   # 14: bright cyan / teal (START trim, crowd)
    (30, 25, 21),  # 15: warm skin / cream (flagman, crowds)
]

# Z80 Music Track Header Pointer Addresses (from osoundadr.hpp)
Z80_MUSIC_TRACKS: List[Tuple[int, str, int]] = [
    (1, "Magical Sound Shower", 0x3D5F),
    (2, "Passing Breeze", 0x0E26),
    (3, "Splash Wave", 0x20C8),
    (4, "Last Wave", 0x5F2D),
]

# Z80 Standalone SegaPCM SFX Sequence Header Pointers (from osoundadr.hpp)
Z80_PCM_SFX_SEQS: List[Tuple[str, int]] = [
    ("DATA_SAFETY", 0x69A9),
    ("DATA_SLIP", 0x69E6),
    ("DATA_CRASH1", 0x6C15),
    ("DATA_CRASH2", 0x6C8A),
    ("DATA_REBOUND", 0x6CFF),
    ("DATA_WEIRD", 0x6D61),
    ("DATA_CHEERS", 0x6F16),
    ("DATA_CHEERS2", 0x6F53),
    ("DATA_VOICE1", 0x6F91),
    ("DATA_VOICE2", 0x6FCA),
    ("DATA_VOICE3", 0x7003),
    ("DATA_WAVE", 0x748B),
]

# MML Opcodes (cmd & 0x3F when 0x80 <= b < 0xBF)
MML_TEMPO = 0x01
MML_SAMPLE_LEVEL = 0x02
MML_SEAMLESS = 0x03
MML_END_FM_TRACK = 0x04
MML_NOISE_ON = 0x05
MML_SET_TL = 0x06
MML_KEY_FRACTIONS = 0x07
MML_CALL = 0x08
MML_RET = 0x09
MML_LOOP_FOREVER = 0x0A
MML_TRANSPOSE = 0x0B
MML_LOOP = 0x0C
MML_PITCH_BEND_START = 0x0D
MML_PITCH_BEND_END = 0x0E
MML_LOAD_PATCH = 0x11
MML_NOISE_OFF = 0x12
MML_VOICE_PITCH = 0x13
MML_FIXED_TEMPO = 0x14
MML_LONG = 0x15
MML_RIGHT_CH_ONLY = 0x16
MML_LEFT_CH_ONLY = 0x17
MML_BOTH_CH = 0x18
MML_PCM_FINALIZE = 0x19

# Gate Thresholds
GATE_STARTLINE_MEAN_DE_MAX = 15.0
GATE_STARTLINE_WORST_DE_MAX = 22.0
GATE_TRAFFIC_MEAN_DE_MAX = 12.0
GATE_MSU_TRUNCATION_TOL_SEC = 0.50
GATE_SFX_PITCH_RATIO_TOL = 0.05  # 5% (~0.85 semitone)


# =============================================================================
# Color Math (CIE Lab D65 / CIE76 ΔE) & SNES Tile Decoding
# =============================================================================
_LAB_CACHE: Dict[Tuple[int, int, int], Tuple[float, float, float]] = {}


def rgb5_to_lab(rgb5: Tuple[int, int, int]) -> Tuple[float, float, float]:
    cached = _LAB_CACHE.get(rgb5)
    if cached is not None:
        return cached
    r8, g8, b8 = ea.rgb5_to_rgb8(*rgb5)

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


def delta_e(lab1: Tuple[float, float, float], lab2: Tuple[float, float, float]) -> float:
    dl = lab1[0] - lab2[0]
    da = lab1[1] - lab2[1]
    db = lab1[2] - lab2[2]
    return math.sqrt(dl * dl + da * da + db * db)


def nearest_lab_palette_index(
    rgb5: Tuple[int, int, int],
    pal_labs: Sequence[Tuple[float, float, float]],
) -> Tuple[int, float]:
    lab = rgb5_to_lab(rgb5)
    best_i = 1
    best_d = 1e9
    for i in range(1, len(pal_labs)):
        d = delta_e(lab, pal_labs[i])
        if d < best_d:
            best_d = d
            best_i = i
            if d == 0.0:
                break
    return best_i, best_d


def decode_snes_4bpp_tile(tile_bytes: bytes) -> List[List[int]]:
    rows: List[List[int]] = []
    for y in range(8):
        bp0 = tile_bytes[y * 2]
        bp1 = tile_bytes[y * 2 + 1]
        bp2 = tile_bytes[16 + y * 2]
        bp3 = tile_bytes[16 + y * 2 + 1]
        row = []
        for x in range(8):
            bit = 7 - x
            p = (
                ((bp0 >> bit) & 1)
                | (((bp1 >> bit) & 1) << 1)
                | (((bp2 >> bit) & 1) << 2)
                | (((bp3 >> bit) & 1) << 3)
            )
            row.append(p)
        rows.append(row)
    return rows


# =============================================================================
# Generated Artifact Loader (`gen/`)
# =============================================================================
class GenAssets:
    def __init__(self, gen_dir: Path) -> None:
        self.gen_dir = gen_dir
        self.bin_dir = gen_dir / "bin"
        self.report: Dict[str, object] = {}
        self.cb_assets_i_text = ""
        self.cb_assets_rom_s_text = ""
        self.bg1_pals_rgb5: List[List[Tuple[int, int, int]]] = []
        self.descs: List[Tuple[int, int, int, int, int, int, int, int]] = []
        self.fx_banks: Dict[int, bytes] = {}
        self.ferrari_chrs: List[bytes] = []
        self.oam_pals_rgb5: List[List[Tuple[int, int, int]]] = []

    def _find_file(self, *candidates: Path) -> Optional[Path]:
        for p in candidates:
            if p.is_file():
                return p
        return None

    def load(self) -> List[str]:
        errors: List[str] = []
        report_p = self.gen_dir / "asset_report.json"
        if report_p.is_file():
            self.report = json.loads(report_p.read_text(encoding="utf-8"))
        else:
            errors.append(f"Missing {report_p}")

        inc_p = self.gen_dir / "cb_assets.i"
        if inc_p.is_file():
            self.cb_assets_i_text = inc_p.read_text(encoding="utf-8", errors="replace")
        else:
            errors.append(f"Missing {inc_p}")

        rom_s_p = self.gen_dir / "cb_assets_rom.s"
        if rom_s_p.is_file():
            self.cb_assets_rom_s_text = rom_s_p.read_text(encoding="utf-8", errors="replace")
        else:
            errors.append(f"Missing {rom_s_p}")

        # Stage BG1 palettes (15 x 16 BGR555 words)
        bg1_p = self._find_file(self.bin_dir / "stage_bg1_pals.bin", self.gen_dir / "stage_bg1_pals.bin")
        if bg1_p is None:
            errors.append("Missing stage_bg1_pals.bin")
        else:
            raw = bg1_p.read_bytes()
            n_stages = len(raw) // 32
            for s in range(n_stages):
                words = struct.unpack_from("<16H", raw, s * 32)
                self.bg1_pals_rgb5.append([ea.bgr555_to_rgb5(w) for w in words])

        # Sprite descriptor table (16 B CbSpriteDesc entries)
        desc_p = self._find_file(
            self.bin_dir / "fx_sprite_desc_table.bin",
            self.gen_dir / "cb_spr_desc.bin",
            self.bin_dir / "cb_spr_desc.bin",
        )
        if desc_p is None:
            errors.append("Missing fx_sprite_desc_table.bin / cb_spr_desc.bin")
        else:
            raw = desc_p.read_bytes()
            for off in range(0, len(raw) - (len(raw) % 16), 16):
                self.descs.append(struct.unpack_from("<HHHHhhHH", raw, off))

        # FX3 sprite banks ($48..$6E)
        bank_files = list(self.bin_dir.glob("fx_spr_*.bin")) + list(self.gen_dir.glob("cb_fx_bank_*.bin"))
        for bp in sorted(bank_files):
            m = re.search(r"([0-9a-fA-F]{2})\.bin$", bp.name)
            if m:
                self.fx_banks[int(m.group(1), 16)] = bp.read_bytes()
        if not self.fx_banks:
            errors.append("No FX3 sprite bank binaries found (fx_spr_*.bin / cb_fx_bank_*.bin)")

        # Ferrari 12 OAM poses
        for i in range(ea.CB_FERRARI_POSE_COUNT):
            fp = self._find_file(
                self.bin_dir / f"oam_ferrari_{i:02d}.chr",
                self.gen_dir / f"cb_oam_ferrari_{i:02d}.bin",
                self.bin_dir / f"cb_oam_ferrari_{i:02d}.bin",
            )
            if fp is not None:
                self.ferrari_chrs.append(fp.read_bytes())

        # OAM palettes (optional)
        oam_p = self._find_file(self.bin_dir / "oam_pals.bin", self.gen_dir / "oam_pals.bin")
        if oam_p is not None:
            raw = oam_p.read_bytes()
            for p_idx in range(len(raw) // 32):
                words = struct.unpack_from("<16H", raw, p_idx * 32)
                self.oam_pals_rgb5.append([ea.bgr555_to_rgb5(w) for w in words])

        return errors

    def get_desc_blob(self, desc_idx: int) -> Optional[Tuple[int, int, int, bytes]]:
        """Returns (w, h, stage_id_meta, linear_1b_texels) for descriptor index."""
        if desc_idx < 0 or desc_idx >= len(self.descs):
            return None
        bank, addr, w, h, _ax, _ay, _flags, meta = self.descs[desc_idx]
        bdata = self.fx_banks.get(bank)
        if bdata is None or addr + w * h > len(bdata):
            return None
        return w, h, (meta >> 8) & 0xFF, bdata[addr : addr + w * h]


# =============================================================================
# Audit 1: pal_src Coverage Audit
# =============================================================================
def audit_pal_src_coverage(roms: OutRunRoms, gen: GenAssets) -> Dict[str, object]:
    # 1. SPRITE_DEF_PROPS1 (0x2B70, 68 entries)
    props1_entries: List[Tuple[int, int, int]] = []  # (type, pal_src, shadow)
    props1_by_type: Dict[int, Set[int]] = defaultdict(set)
    props1_shadow_by_type: Dict[int, Set[bool]] = defaultdict(set)
    for i in range(SPRITE_DEF_PROPS1_COUNT):
        a = SPRITE_DEF_PROPS1_ADDR + i * 16
        sh = roms.rom0[a + 2]
        pal = roms.rom0[a + 3]
        st = roms.r16be(roms.rom0, a + 4) >> 2
        if st < SPRITE_TYPE_COUNT:
            props1_entries.append((st, pal, sh))
            props1_by_type[st].add(pal)
            props1_shadow_by_type[st].add(bool(sh & 4))

    # 2. SPRITE_DEF_PROPS2 (0x2FB2, 64 entries)
    props2_entries: List[Tuple[int, int, int]] = []
    props2_by_type: Dict[int, Set[int]] = defaultdict(set)
    for i in range(SPRITE_DEF_PROPS2_COUNT):
        a = SPRITE_DEF_PROPS2_ADDR + i * 16
        sh = roms.rom0[a + 2]
        pal = roms.rom0[a + 3]
        st = roms.r16be(roms.rom0, a + 4) >> 2
        if st < SPRITE_TYPE_COUNT:
            props2_entries.append((st, pal, sh))
            props2_by_type[st].add(pal)

    # 3. SPRITE_MASTER_TABLE (0x1A43C across all 15 stages)
    master_by_type: Dict[int, Set[int]] = defaultdict(set)
    master_stage_pal: Dict[int, Set[Tuple[int, int]]] = defaultdict(set)
    master_first: Dict[int, Tuple[int, int]] = {}
    master_patterns_visited: Set[int] = set()
    for s, so in enumerate(ea.STAGE_ORDER):
        st_off = ea.STAGE_MAPPING_USA[so] << 2
        st_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_ADDR + st_off)
        scenery_adr = roms.r32be(roms.rom0, st_adr + 32)
        p = scenery_adr
        for _ in range(500):
            pos = roms.r16be(roms.rom0, p)
            if pos >= 0xFFFF or pos > 0x1000:
                break
            pat_idx = roms.rom0[p + 3]
            master_patterns_visited.add(pat_idx)
            p += 4
            pat_adr = roms.r32be(roms.rom0, SPRITE_MASTER_TABLE_ADDR + pat_idx * 4)
            reload_off = roms.r16be(roms.rom0, pat_adr + 2)
            base = pat_adr + 4
            for off in range(0, reload_off + 8, 8):
                st = roms.rom0[base + off + 5]
                sp = roms.rom0[base + off + 7]
                if st < SPRITE_TYPE_COUNT:
                    master_by_type[st].add(sp)
                    master_stage_pal[st].add((s, sp))
                    if st not in master_first:
                        master_first[st] = (s, sp)

    # 4. TRAFFIC_PROPS (0x4CFA) & TRAFFIC_DATA (0x5424)
    traffic_auth_pals: Dict[int, List[int]] = defaultdict(list)
    for i in range(TRAFFIC_PROPS_COUNT):
        a = TRAFFIC_PROPS_ADDR + i * 8
        pal = roms.rom0[a + 4]
        veh = roms.rom0[a + 7]
        if veh < 6 and pal not in traffic_auth_pals[veh]:
            traffic_auth_pals[veh].append(pal)

    # Union of all authoritative palettes per sprite_type across all 3 world tables
    all_auth_pals: Dict[int, Set[int]] = defaultdict(set)
    for tbl in (props1_by_type, props2_by_type, master_by_type):
        for st, pals in tbl.items():
            all_auth_pals[st].update(pals)

    # Directly inspect extracted gen/ blobs to classify each sprite_type's actual pal_src!
    def _blob_matches_pal(
        grid: List[List[int]],
        blob: bytes,
        pal_src: int,
        dst_pal_rgb5: List[Tuple[int, int, int]],
        strip_0xa: bool = False,
    ) -> bool:
        src_pal = roms.get_sprite_palette_rgb5(pal_src)
        lut_rgb = [0] + [ea.nearest_pal_index(src_pal[i], dst_pal_rgb5) for i in range(1, 16)]
        dst_labs = [rgb5_to_lab(c) for c in dst_pal_rgb5]
        lut_lab = [0] + [nearest_lab_palette_index(src_pal[i], dst_labs)[0] for i in range(1, 16)]
        h = len(grid)
        w = len(grid[0]) if h else 0
        if len(blob) != w * h:
            return False
        mism_rgb = 0
        mism_lab = 0
        for y in range(h):
            row = grid[y]
            row_off = y * w
            for x in range(w):
                p = row[x]
                if strip_0xa and p == 0xA:
                    exp_rgb = 0
                    exp_lab = 0
                else:
                    exp_rgb = lut_rgb[p]
                    exp_lab = lut_lab[p]
                got = blob[row_off + x]
                if got != exp_rgb:
                    mism_rgb += 1
                if got != exp_lab:
                    mism_lab += 1
            if mism_rgb > 0 and mism_lab > 0:
                return False
        return mism_rgb == 0 or mism_lab == 0

    # Check Start-Line PROPS1 sprites (16 unique types) against actual gen/ blobs
    startline_pal2_fallbacks: List[Dict[str, object]] = []
    startline_ok: List[int] = []
    for st in sorted(props1_by_type.keys()):
        expected_pals = sorted(props1_by_type[st])
        desc_info = gen.get_desc_blob(st)
        if desc_info is None:
            startline_pal2_fallbacks.append({"type": st, "expected_pals": expected_pals, "reason": "missing_desc"})
            continue
        _w, _h, stage_id, blob = desc_info
        hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + st * 4)
        _, _, grid = roms.decode_sprite(hdr)
        dst_pal = gen.bg1_pals_rgb5[stage_id] if stage_id < len(gen.bg1_pals_rgb5) else gen.bg1_pals_rgb5[0]
        matched_auth = any(
            _blob_matches_pal(grid, blob, ep, dst_pal, strip_0xa=False)
            or _blob_matches_pal(grid, blob, ep, dst_pal, strip_0xa=True)
            for ep in expected_pals
        )
        if matched_auth:
            startline_ok.append(st)
        else:
            is_pal2 = _blob_matches_pal(grid, blob, 2, dst_pal, strip_0xa=False)
            startline_pal2_fallbacks.append({
                "type": st,
                "expected_pals": expected_pals,
                "gen_stage_id": stage_id,
                "matched_pal2_fallback": is_pal2,
            })

    # Check all 150 SPRITE_TYPE_TABLE entries for pal_src=2 fallback
    total_pal2_fallbacks = 0
    unmapped_by_master = 0
    for st in range(SPRITE_TYPE_COUNT):
        if st not in master_first:
            unmapped_by_master += 1
        desc_info = gen.get_desc_blob(st)
        if desc_info is None:
            continue
        _w, _h, stage_id, blob = desc_info
        hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + st * 4)
        _, _, grid = roms.decode_sprite(hdr)
        dst_pal = gen.bg1_pals_rgb5[stage_id] if stage_id < len(gen.bg1_pals_rgb5) else gen.bg1_pals_rgb5[0]
        auth_pals = all_auth_pals.get(st, set())
        if 2 not in auth_pals and _blob_matches_pal(grid, blob, 2, dst_pal, strip_0xa=False):
            total_pal2_fallbacks += 1

    # Multi-palette collisions per sprite_type
    master_collisions = {st: sorted(pals) for st, pals in master_by_type.items() if len(pals) > 1}
    all_collisions = {st: sorted(pals) for st, pals in all_auth_pals.items() if len(pals) > 1}

    # Traffic palette audit (check whether gen/ traffic descriptors use authentic TRAFFIC_PROPS palettes)
    traffic_mismatches: List[Dict[str, object]] = []
    traffic_has_oam_bank = (
        (bool(gen.report.get("traffic_obj_promoted")) and (gen.bin_dir / "obj_vehicle_pals.bin").is_file())
        or bool(list(gen.bin_dir.glob("oam_traffic_*.chr")))
    )
    if not traffic_has_oam_bank and len(gen.descs) >= 198:
        dst_pal0 = gen.bg1_pals_rgb5[0]
        for veh in range(6):
            desc_info = gen.get_desc_blob(150 + veh * 8)
            if desc_info is None:
                continue
            _w, _h, _st, blob = desc_info
            hdr = roms.r32be(roms.rom0, TRAFFIC_DATA_ADDR + veh * 0x20)
            _, _, grid = roms.decode_sprite(hdr)
            auth = traffic_auth_pals[veh]
            matched_auth = any(
                _blob_matches_pal(grid, blob, ap, dst_pal0, strip_0xa=False)
                or _blob_matches_pal(grid, blob, ap, dst_pal0, strip_0xa=True)
                for ap in auth
            )
            if not matched_auth:
                matched_buggy = _blob_matches_pal(grid, blob, EXTRACT_TRAFFIC_DEFAULT_PALS[veh], dst_pal0, strip_0xa=False)
                traffic_mismatches.append({
                    "vehicle": veh,
                    "authentic_pals": auth,
                    "current_default_pal": EXTRACT_TRAFFIC_DEFAULT_PALS[veh],
                    "matched_wrong_default": matched_buggy,
                })

    # Gate verdict
    passed = (
        len(startline_pal2_fallbacks) == 0
        and len(traffic_mismatches) == 0
    )

    return {
        "passed": passed,
        "tables_scanned": {
            "SPRITE_DEF_PROPS1_entries": len(props1_entries),
            "SPRITE_DEF_PROPS1_unique_types": len(props1_by_type),
            "SPRITE_DEF_PROPS2_entries": len(props2_entries),
            "SPRITE_DEF_PROPS2_unique_types": len(props2_by_type),
            "SPRITE_MASTER_TABLE_patterns": len(master_patterns_visited),
            "SPRITE_MASTER_TABLE_unique_types": len(master_by_type),
            "TRAFFIC_PROPS_entries": TRAFFIC_PROPS_COUNT,
            "TRAFFIC_PROPS_vehicles": {str(k): v for k, v in sorted(traffic_auth_pals.items())},
        },
        "gen_desc_count": len(gen.descs),
        "startline_types_ok": len(startline_ok),
        "startline_pal2_fallback_count": len(startline_pal2_fallbacks),
        "startline_pal2_fallbacks": startline_pal2_fallbacks,
        "unmapped_by_master_table_count": unmapped_by_master,
        "total_types_matching_pal2_fallback": total_pal2_fallbacks,
        "master_table_multi_pal_collision_count": len(master_collisions),
        "all_tables_multi_pal_collision_count": len(all_collisions),
        "multi_pal_collisions_sample": {str(k): v for k, v in sorted(all_collisions.items())[:12]},
        "traffic_oam_promoted": traffic_has_oam_bank,
        "traffic_pal_mismatch_count": len(traffic_mismatches),
        "traffic_pal_mismatches": traffic_mismatches,
    }


# =============================================================================
# Audit 2: 0xA Hardware Shadow Nibble Audit
# =============================================================================
def audit_shadow_nibble(roms: OutRunRoms, gen: GenAssets) -> Dict[str, object]:
    # Determine which Start-Line sprites explicitly disable hardware shadow (shadow byte bit 2 == 0)
    shadow_disabled_types: Set[int] = set()
    shadow_enabled_types: Set[int] = set()
    for i in range(SPRITE_DEF_PROPS1_COUNT):
        a = SPRITE_DEF_PROPS1_ADDR + i * 16
        sh = roms.rom0[a + 2]
        st = roms.r16be(roms.rom0, a + 4) >> 2
        if st < SPRITE_TYPE_COUNT:
            if sh & 4:
                shadow_enabled_types.add(st)
            else:
                shadow_disabled_types.add(st)

    # 1. World sprites (0..149)
    world_rom_has_0xa = 0
    world_rom_0xa_px = 0
    world_gen_baked_sprites = 0
    world_gen_baked_px = 0
    world_shadow_hw_baked_sprites = 0
    world_shadow_hw_baked_px = 0
    world_nonshadow_0xa_sprites = 0

    for st in range(SPRITE_TYPE_COUNT):
        hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + st * 4)
        w, h, grid = roms.decode_sprite(hdr)
        cnt_a = sum(1 for row in grid for p in row if p == 0xA)
        if cnt_a == 0:
            continue
        world_rom_has_0xa += 1
        world_rom_0xa_px += cnt_a
        desc_info = gen.get_desc_blob(st)
        if desc_info is None:
            continue
        dw, dh, _stage, blob = desc_info
        baked = 0
        for y in range(min(h, dh)):
            row = grid[y]
            row_off = y * dw
            for x in range(min(w, dw)):
                if row[x] == 0xA and blob[row_off + x] != 0:
                    baked += 1
        if baked > 0:
            world_gen_baked_sprites += 1
            world_gen_baked_px += baked
            if st in shadow_disabled_types and st not in shadow_enabled_types:
                world_nonshadow_0xa_sprites += 1
            else:
                world_shadow_hw_baked_sprites += 1
                world_shadow_hw_baked_px += baked

    # 2. Traffic frames (6 vehicles x 8 frames = 48; otraffic.cpp:205 sets shadow=7 => hardware shadow ON)
    traffic_rom_has_0xa = 0
    traffic_rom_0xa_px = 0
    traffic_gen_baked_frames = 0
    traffic_gen_baked_px = 0
    for veh in range(6):
        for fr in range(8):
            hdr = roms.r32be(roms.rom0, TRAFFIC_DATA_ADDR + veh * 0x20 + fr * 4)
            w, h, grid = roms.decode_sprite(hdr)
            cnt_a = sum(1 for row in grid for p in row if p == 0xA)
            if cnt_a == 0:
                continue
            traffic_rom_has_0xa += 1
            traffic_rom_0xa_px += cnt_a
            desc_info = gen.get_desc_blob(150 + veh * 8 + fr)
            if desc_info is None:
                continue
            dw, dh, _stage, blob = desc_info
            baked = 0
            for y in range(min(h, dh)):
                row = grid[y]
                row_off = y * dw
                for x in range(min(w, dw)):
                    if row[x] == 0xA and blob[row_off + x] != 0:
                        baked += 1
            if baked > 0:
                traffic_gen_baked_frames += 1
                traffic_gen_baked_px += baked

    # 3. Ferrari OAM poses (12 poses; note oferrari.cpp:386 sets shadow=3 => pal[2][0xA]=(26,14,0) amber turn signals)
    pose_hdrs = [roms.r32be(roms.rom0, 0x9ECC + i * 8) for i in range(9)] + [
        roms.r32be(roms.rom0, 0x9F1C + idx * 8) for idx in (2, 4, 5)
    ]
    ferrari_rom_has_0xa = 0
    ferrari_rom_0xa_px = 0
    ferrari_gen_has_0xa = 0
    ferrari_gen_0xa_px = 0
    for i, hdr in enumerate(pose_hdrs):
        _w, _h, grid = roms.decode_sprite(hdr)
        cnt_a = sum(1 for row in grid for p in row if p == 0xA)
        if cnt_a > 0:
            ferrari_rom_has_0xa += 1
            ferrari_rom_0xa_px += cnt_a
        if i < len(gen.ferrari_chrs):
            chr_b = gen.ferrari_chrs[i]
            gen_a = 0
            for t in range(len(chr_b) // 32):
                tile = decode_snes_4bpp_tile(chr_b[t * 32 : (t + 1) * 32])
                gen_a += sum(1 for row in tile for p in row if p == 0xA)
            if gen_a > 0:
                ferrari_gen_has_0xa += 1
                ferrari_gen_0xa_px += gen_a

    # Gate fails if any hardware-shadow-enabled world sprite or traffic frame still bakes 0xA opaque!
    passed = (world_shadow_hw_baked_sprites == 0) and (traffic_gen_baked_frames == 0)

    return {
        "passed": passed,
        "world_sprites": {
            "rom_with_0xa": world_rom_has_0xa,
            "rom_0xa_pixels": world_rom_0xa_px,
            "gen_baked_opaque_total": world_gen_baked_sprites,
            "gen_baked_opaque_pixels": world_gen_baked_px,
            "gen_shadow_hw_baked_violations": world_shadow_hw_baked_sprites,
            "gen_shadow_hw_baked_pixels": world_shadow_hw_baked_px,
            "gen_shadow_disabled_intentional_0xa": world_nonshadow_0xa_sprites,
        },
        "traffic_frames": {
            "rom_with_0xa": traffic_rom_has_0xa,
            "rom_0xa_pixels": traffic_rom_0xa_px,
            "gen_baked_opaque_violations": traffic_gen_baked_frames,
            "gen_baked_opaque_pixels": traffic_gen_baked_px,
        },
        "ferrari_poses": {
            "rom_with_0xa": ferrari_rom_has_0xa,
            "rom_0xa_pixels": ferrari_rom_0xa_px,
            "gen_oam_chr_with_0xa": ferrari_gen_has_0xa,
            "gen_oam_chr_0xa_pixels": ferrari_gen_0xa_px,
            "hw_shadow_enabled": False,
            "note": "oferrari.cpp:386 sets shadow=3 (OFF); pal[2][0xA]=(26,14,0) is amber turn signals, not hardware shadow.",
        },
    }


# =============================================================================
# Audit 3: Scenery & Vehicle Color Fidelity (CIE Lab ΔE)
# =============================================================================
def audit_color_fidelity(roms: OutRunRoms, gen: GenAssets) -> Dict[str, object]:
    target_labs = [rgb5_to_lab(c) for c in LOCKED_STARTLINE_BG1_RGB5]

    # 1. Start-Line scenery (16 hero sprites)
    startline_per_sprite: List[Dict[str, object]] = []
    cur_all_de: List[float] = []
    tgt_all_de: List[float] = []

    for st_id, name, auth_pal, sh_hw in STARTLINE_HERO_SPECS:
        hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + st_id * 4)
        w, h, grid = roms.decode_sprite(hdr)
        true_pal = roms.get_sprite_palette_rgb5(auth_pal)

        desc_info = gen.get_desc_blob(st_id)
        if desc_info is None:
            startline_per_sprite.append({"type": st_id, "name": name, "error": "missing_desc"})
            continue
        dw, dh, stage_id, blob = desc_info
        gen_pal = gen.bg1_pals_rgb5[stage_id] if stage_id < len(gen.bg1_pals_rgb5) else gen.bg1_pals_rgb5[0]

        cur_des: List[float] = []
        tgt_des: List[float] = []
        for y in range(min(h, dh)):
            row = grid[y]
            row_off = y * dw
            for x in range(min(w, dw)):
                p = row[x]
                if p == 0 or (sh_hw and p == 0xA):
                    continue
                tlab = rgb5_to_lab(true_pal[p])
                gp = blob[row_off + x]
                glab = rgb5_to_lab(gen_pal[gp])
                cur_des.append(delta_e(tlab, glab))
                _, td = nearest_lab_palette_index(true_pal[p], target_labs)
                tgt_des.append(td)

        cur_mean = sum(cur_des) / len(cur_des) if cur_des else 0.0
        tgt_mean = sum(tgt_des) / len(tgt_des) if tgt_des else 0.0
        cur_all_de.extend(cur_des)
        tgt_all_de.extend(tgt_des)
        startline_per_sprite.append({
            "type": st_id,
            "name": name,
            "auth_pal": auth_pal,
            "shadow_hw": sh_hw,
            "pixels": len(cur_des),
            "gen_mean_de": round(cur_mean, 2),
            "target_15col_mean_de": round(tgt_mean, 2),
        })

    startline_mean_de = sum(cur_all_de) / len(cur_all_de) if cur_all_de else 999.0
    startline_target_mean_de = sum(tgt_all_de) / len(tgt_all_de) if tgt_all_de else 0.0
    startline_worst_de = max((s.get("gen_mean_de", 0.0) for s in startline_per_sprite), default=0.0)

    # 2. Traffic vehicles (6 vehicles x 8 frames)
    # Build authentic primary palette per vehicle from TRAFFIC_PROPS (0x4CFA)
    auth_veh_primary_pal: Dict[int, int] = {}
    for i in range(TRAFFIC_PROPS_COUNT):
        a = TRAFFIC_PROPS_ADDR + i * 8
        veh = roms.rom0[a + 7]
        if veh < 6 and veh not in auth_veh_primary_pal:
            auth_veh_primary_pal[veh] = roms.rom0[a + 4]

    st0_gen_pal = gen.bg1_pals_rgb5[0] if gen.bg1_pals_rgb5 else [(0, 0, 0)] * 16
    traffic_per_vehicle: List[Dict[str, object]] = []
    tr_all_de_auth: List[float] = []
    tr_all_de_samepal: List[float] = []

    obj_veh_pals_path = gen.bin_dir / "obj_vehicle_pals.bin"
    use_obj_veh_pals = bool(gen.report.get("traffic_obj_promoted")) and obj_veh_pals_path.is_file()
    obj_veh_pals_rgb5: List[List[Tuple[int, int, int]]] = []
    if use_obj_veh_pals:
        raw_vp = obj_veh_pals_path.read_bytes()
        for idx in range(len(raw_vp) // 32):
            words = struct.unpack_from("<16H", raw_vp, idx * 32)
            obj_veh_pals_rgb5.append([(w & 31, (w >> 5) & 31, (w >> 10) & 31) for w in words])

    for veh in range(6):
        auth_pal_idx = auth_veh_primary_pal.get(veh, EXTRACT_TRAFFIC_DEFAULT_PALS[veh])
        cur_pal_idx = EXTRACT_TRAFFIC_DEFAULT_PALS[veh]
        auth_pal_rgb = roms.get_sprite_palette_rgb5(auth_pal_idx)
        cur_pal_rgb = roms.get_sprite_palette_rgb5(cur_pal_idx)
        render_pal_rgb = obj_veh_pals_rgb5[veh] if (use_obj_veh_pals and veh < len(obj_veh_pals_rgb5)) else st0_gen_pal
        des_auth: List[float] = []
        des_same: List[float] = []

        for fr in range(8):
            hdr = roms.r32be(roms.rom0, TRAFFIC_DATA_ADDR + veh * 0x20 + fr * 4)
            w, h, grid = roms.decode_sprite(hdr)
            desc_info = gen.get_desc_blob(150 + veh * 8 + fr)
            if desc_info is None:
                continue
            dw, dh, _st, blob = desc_info
            for y in range(min(h, dh)):
                row = grid[y]
                row_off = y * dw
                for x in range(min(w, dw)):
                    p = row[x]
                    if p == 0 or p == 0xA:
                        continue
                    gp = blob[row_off + x]
                    glab = rgb5_to_lab(render_pal_rgb[gp])
                    des_auth.append(delta_e(rgb5_to_lab(auth_pal_rgb[p]), glab))
                    des_same.append(delta_e(rgb5_to_lab(cur_pal_rgb[p]), glab))

        mean_auth = sum(des_auth) / len(des_auth) if des_auth else 0.0
        mean_same = sum(des_same) / len(des_same) if des_same else 0.0
        tr_all_de_auth.extend(des_auth)
        tr_all_de_samepal.extend(des_same)
        traffic_per_vehicle.append({
            "vehicle": veh,
            "auth_primary_pal": auth_pal_idx,
            "extracted_pal_assumed": cur_pal_idx,
            "gen_bg1_mean_de_vs_auth_pal": round(mean_auth, 2),
            "gen_bg1_mean_de_vs_assumed_pal": round(mean_same, 2),
            "target_obj_mean_de": 0.0,
        })

    traffic_mean_de_auth = sum(tr_all_de_auth) / len(tr_all_de_auth) if tr_all_de_auth else 999.0
    traffic_mean_de_same = sum(tr_all_de_samepal) / len(tr_all_de_samepal) if tr_all_de_samepal else 999.0

    passed = (
        startline_mean_de <= GATE_STARTLINE_MEAN_DE_MAX
        and startline_worst_de <= GATE_STARTLINE_WORST_DE_MAX
        and traffic_mean_de_auth <= GATE_TRAFFIC_MEAN_DE_MAX
    )

    return {
        "passed": passed,
        "thresholds": {
            "startline_mean_de_max": GATE_STARTLINE_MEAN_DE_MAX,
            "startline_worst_de_max": GATE_STARTLINE_WORST_DE_MAX,
            "traffic_mean_de_max": GATE_TRAFFIC_MEAN_DE_MAX,
        },
        "startline": {
            "gen_overall_mean_de": round(startline_mean_de, 2),
            "gen_worst_sprite_de": round(startline_worst_de, 2),
            "target_15col_overall_mean_de": round(startline_target_mean_de, 2),
            "sprites": startline_per_sprite,
        },
        "traffic": {
            "gen_overall_mean_de_vs_auth_pal": round(traffic_mean_de_auth, 2),
            "gen_overall_mean_de_vs_assumed_pal": round(traffic_mean_de_same, 2),
            "target_obj_mean_de": 0.0,
            "vehicles": traffic_per_vehicle,
        },
    }


# =============================================================================
# Visual Preview Generator (`startline_15col_preview.png`)
# =============================================================================
# Compact 5x7 uppercase/ASCII bitmap font for razor-sharp labels with zero deps
_FONT_5X7: Dict[str, Tuple[str, ...]] = {
    "A": ("01110", "10001", "10001", "11111", "10001", "10001", "10001"),
    "B": ("11110", "10001", "10001", "11110", "10001", "10001", "11110"),
    "C": ("01110", "10001", "10000", "10000", "10000", "10001", "01110"),
    "D": ("11100", "10010", "10001", "10001", "10001", "10010", "11100"),
    "E": ("11111", "10000", "10000", "11110", "10000", "10000", "11111"),
    "F": ("11111", "10000", "10000", "11110", "10000", "10000", "10000"),
    "G": ("01110", "10001", "10000", "10111", "10001", "10001", "01110"),
    "H": ("10001", "10001", "10001", "11111", "10001", "10001", "10001"),
    "I": ("01110", "00100", "00100", "00100", "00100", "00100", "01110"),
    "J": ("00111", "00010", "00010", "00010", "10010", "10010", "01100"),
    "K": ("10001", "10010", "10100", "11000", "10100", "10010", "10001"),
    "L": ("10000", "10000", "10000", "10000", "10000", "10000", "11111"),
    "M": ("10001", "11011", "10101", "10101", "10001", "10001", "10001"),
    "N": ("10001", "11001", "10101", "10011", "10001", "10001", "10001"),
    "O": ("01110", "10001", "10001", "10001", "10001", "10001", "01110"),
    "P": ("11110", "10001", "10001", "11110", "10000", "10000", "10000"),
    "Q": ("01110", "10001", "10001", "10001", "10101", "10010", "01101"),
    "R": ("11110", "10001", "10001", "11110", "10100", "10010", "10001"),
    "S": ("01111", "10000", "10000", "01110", "00001", "00001", "11110"),
    "T": ("11111", "00100", "00100", "00100", "00100", "00100", "00100"),
    "U": ("10001", "10001", "10001", "10001", "10001", "10001", "01110"),
    "V": ("10001", "10001", "10001", "10001", "10001", "01010", "00100"),
    "W": ("10001", "10001", "10001", "10101", "10101", "11011", "10001"),
    "X": ("10001", "10001", "01010", "00100", "01010", "10001", "10001"),
    "Y": ("10001", "10001", "01010", "00100", "00100", "00100", "00100"),
    "Z": ("11111", "00001", "00010", "00100", "01000", "10000", "11111"),
    "0": ("01110", "10001", "10011", "10101", "11001", "10001", "01110"),
    "1": ("00100", "01100", "00100", "00100", "00100", "00100", "01110"),
    "2": ("01110", "10001", "00001", "00110", "01000", "10000", "11111"),
    "3": ("11110", "00001", "00001", "01110", "00001", "00001", "11110"),
    "4": ("00010", "00110", "01010", "10010", "11111", "00010", "00010"),
    "5": ("11111", "10000", "11110", "00001", "00001", "10001", "01110"),
    "6": ("01110", "10000", "11110", "10001", "10001", "10001", "01110"),
    "7": ("11111", "00001", "00010", "00100", "01000", "01000", "01000"),
    "8": ("01110", "10001", "10001", "01110", "10001", "10001", "01110"),
    "9": ("01110", "10001", "10001", "01111", "00001", "00001", "01110"),
    " ": ("00000", "00000", "00000", "00000", "00000", "00000", "00000"),
    "-": ("00000", "00000", "00000", "11111", "00000", "00000", "00000"),
    "+": ("00000", "00100", "00100", "11111", "00100", "00100", "00000"),
    ":": ("00000", "00100", "00100", "00000", "00100", "00100", "00000"),
    ".": ("00000", "00000", "00000", "00000", "00000", "01100", "01100"),
    ",": ("00000", "00000", "00000", "00000", "00100", "00100", "01000"),
    "/": ("00001", "00010", "00010", "00100", "01000", "01000", "10000"),
    "(": ("00010", "00100", "01000", "01000", "01000", "00100", "00010"),
    ")": ("01000", "00100", "00010", "00010", "00010", "00100", "01000"),
    "=": ("00000", "00000", "11111", "00000", "11111", "00000", "00000"),
    "_": ("00000", "00000", "00000", "00000", "00000", "00000", "11111"),
    "!": ("00100", "00100", "00100", "00100", "00100", "00000", "00100"),
    "%": ("11001", "11010", "00010", "00100", "01000", "01011", "10011"),
    "x": ("00000", "00000", "10001", "01010", "00100", "01010", "10001"),
    "|": ("00100", "00100", "00100", "00100", "00100", "00100", "00100"),
    "[": ("01110", "01000", "01000", "01000", "01000", "01000", "01110"),
    "]": ("01110", "00010", "00010", "00010", "00010", "00010", "01110"),
}


class Canvas:
    def __init__(self, w: int, h: int, bg: Tuple[int, int, int] = (18, 20, 26)) -> None:
        self.w = w
        self.h = h
        self.buf = bytearray(w * h * 4)
        self.fill_rect(0, 0, w, h, bg)

    def set_px(self, x: int, y: int, rgb: Tuple[int, int, int]) -> None:
        if 0 <= x < self.w and 0 <= y < self.h:
            o = (y * self.w + x) * 4
            self.buf[o] = rgb[0]
            self.buf[o + 1] = rgb[1]
            self.buf[o + 2] = rgb[2]
            self.buf[o + 3] = 255

    def fill_rect(self, x0: int, y0: int, rw: int, rh: int, rgb: Tuple[int, int, int]) -> None:
        x1 = max(0, x0)
        y1 = max(0, y0)
        x2 = min(self.w, x0 + rw)
        y2 = min(self.h, y0 + rh)
        if x1 >= x2 or y1 >= y2:
            return
        row_bytes = bytes((rgb[0], rgb[1], rgb[2], 255)) * (x2 - x1)
        stride = self.w * 4
        for y in range(y1, y2):
            off = y * stride + x1 * 4
            self.buf[off : off + len(row_bytes)] = row_bytes

    def draw_rect_outline(self, x0: int, y0: int, rw: int, rh: int, rgb: Tuple[int, int, int], thick: int = 1) -> None:
        self.fill_rect(x0, y0, rw, thick, rgb)
        self.fill_rect(x0, y0 + rh - thick, rw, thick, rgb)
        self.fill_rect(x0, y0, thick, rh, rgb)
        self.fill_rect(x0 + rw - thick, y0, thick, rh, rgb)

    def draw_text(self, x: int, y: int, text: str, rgb: Tuple[int, int, int], scale: int = 2) -> None:
        cx = x
        for ch in text:
            key = ch if ch in _FONT_5X7 else ch.upper()
            glyph = _FONT_5X7.get(key, _FONT_5X7[" "])
            for gy, row in enumerate(glyph):
                for gx, bit in enumerate(row):
                    if bit == "1":
                        self.fill_rect(cx + gx * scale, y + gy * scale, scale, scale, rgb)
            cx += 6 * scale

    def blit_rgb_grid_scaled(
        self,
        grid_rgb: List[List[Optional[Tuple[int, int, int]]]],
        dst_x: int,
        dst_y: int,
        dst_w: int,
        dst_h: int,
        hflip: bool = False,
    ) -> None:
        sh = len(grid_rgb)
        sw = len(grid_rgb[0]) if sh else 0
        if sw == 0 or sh == 0 or dst_w <= 0 or dst_h <= 0:
            return
        for dy in range(dst_h):
            py = dst_y + dy
            if py < 0 or py >= self.h:
                continue
            sy = (dy * sh) // dst_h
            srow = grid_rgb[sy]
            for dx in range(dst_w):
                px = dst_x + dx
                if px < 0 or px >= self.w:
                    continue
                sx = (dx * sw) // dst_w
                if hflip:
                    sx = sw - 1 - sx
                c = srow[sx]
                if c is not None:
                    o = (py * self.w + px) * 4
                    self.buf[o] = c[0]
                    self.buf[o + 1] = c[1]
                    self.buf[o + 2] = c[2]
                    self.buf[o + 3] = 255


def _render_startline_backdrop(roms: OutRunRoms, panel_w: int, panel_h: int) -> Canvas:
    """Renders Stage 0 Coconut Beach sky, sand, and perspective 3-lane road."""
    c = Canvas(panel_w, panel_h, (0, 148, 255))
    st_off = ea.STAGE_MAPPING_USA[0] << 2
    st_adr = roms.r32be(roms.rom0, ROAD_SEG_TABLE_ADDR + st_off)
    pal_sky_idx = roms.r16be(roms.rom0, roms.r32be(roms.rom0, st_adr + 0))
    sky_adr = roms.r32be(roms.rom0, 0x17590 + pal_sky_idx * 4)
    sky_top = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(roms.r16be(roms.rom0, sky_adr + 47 * 2)))
    sky_hor = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(roms.r16be(roms.rom0, sky_adr + 0 * 2)))

    pal_gnd_idx = roms.r16be(roms.rom0, roms.r32be(roms.rom0, st_adr + 20))
    gnd_adr = roms.r32be(roms.rom0, 0x17350 + pal_gnd_idx * 4)
    gnd_lt = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(roms.r16be(roms.rom0, gnd_adr + 0 * 2)))
    gnd_dk = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(roms.r16be(roms.rom0, gnd_adr + 8 * 2)))

    r_str = roms.r32be(roms.rom0, roms.r32be(roms.rom0, st_adr + 8))
    r_side = roms.r32be(roms.rom0, roms.r32be(roms.rom0, st_adr + 12))
    r_road = roms.r32be(roms.rom0, roms.r32be(roms.rom0, st_adr + 16))
    road_lt = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(r_road >> 16))
    road_dk = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(r_road & 0xFFFF))
    side_lt = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(r_side >> 16))
    side_dk = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(r_side & 0xFFFF))
    dash_col = ea.rgb5_to_rgb8(*ea.s16_to_rgb5(r_str & 0xFFFF))

    horizon_y = 84
    # Sky gradient + subtle bright horizon band
    for y in range(horizon_y):
        t = y / max(1, horizon_y - 1)
        r = int(sky_top[0] * (1.0 - t) + min(255, sky_hor[0] + 60) * t)
        g = int(sky_top[1] * (1.0 - t) + min(255, sky_hor[1] + 55) * t)
        b = int(sky_top[2] * (1.0 - t) + min(255, sky_hor[2] + 10) * t)
        c.fill_rect(0, y, panel_w, 1, (r, g, b))

    # Distant ocean / coastal skyline band above horizon
    c.fill_rect(0, horizon_y - 10, panel_w // 2 - 28, 10, (0, 108, 214))
    c.fill_rect(0, horizon_y - 2, panel_w // 2 - 20, 2, (165, 224, 245))

    # Perspective ground + 3-lane Start-Line road
    cx = panel_w // 2
    for y in range(horizon_y, panel_h):
        dy = y - horizon_y
        t = dy / max(1, panel_h - horizon_y - 1)
        stripe = int(math.pow(max(0.01, t), 0.55) * 14.0) & 1
        gnd_c = gnd_lt if stripe == 0 else gnd_dk
        c.fill_rect(0, y, panel_w, 1, gnd_c)

        half_w = int(10 + t * 114)
        curb_w = max(2, int(2 + t * 10))
        curb_c = side_lt if stripe == 0 else side_dk
        road_c = road_lt if stripe == 0 else road_dk
        c.fill_rect(cx - half_w - curb_w, y, (half_w + curb_w) * 2, 1, curb_c)
        c.fill_rect(cx - half_w, y, half_w * 2, 1, road_c)

        if stripe == 1 and half_w > 18:
            lw = max(1, int(1 + t * 2.5))
            lane_dx = int(half_w * 0.34)
            c.fill_rect(cx - lane_dx - lw // 2, y, lw, 1, dash_col)
            c.fill_rect(cx + lane_dx - lw // 2, y, lw, 1, dash_col)

    return c


def generate_startline_preview_png(
    roms: OutRunRoms,
    gen: GenAssets,
    fidelity: Dict[str, object],
    out_path: Path,
) -> Path:
    """
    Renders a crisp 3-panel 2x contact sheet PNG comparing:
      Panel 1: Arcade Rev B True-Color (0xA hardware shadow stripped cleanly)
      Panel 2: Current gen/ Broken Palette (pal_src=2 + 0xA blotches + polluted BG1)
      Panel 3: Locked Target 15-Col Scene-Switched BG1 (8 Base + 7 Accent) + Unquantized OBJ Vehicles
    """
    panel_w, panel_h = 320, 200
    scale = 2
    spw, sph = panel_w * scale, panel_h * scale  # 640 x 400 per panel
    pad = 16
    hdr_h = 56
    ftr_h = 68
    total_w = pad * 4 + spw * 3
    total_h = hdr_h + sph + ftr_h + pad

    sheet = Canvas(total_w, total_h, (15, 17, 23))
    target_labs = [rgb5_to_lab(c) for c in LOCKED_STARTLINE_BG1_RGB5]
    target_rgb8 = [ea.rgb5_to_rgb8(*c) for c in LOCKED_STARTLINE_BG1_RGB5]
    st0_gen_rgb8 = [ea.rgb5_to_rgb8(*c) for c in (gen.bg1_pals_rgb5[0] if gen.bg1_pals_rgb5 else [(0, 0, 0)] * 16)]

    def make_true_grid(hdr_addr: int, pal_idx: int, strip_0xa: bool) -> List[List[Optional[Tuple[int, int, int]]]]:
        _w, _h, grid = roms.decode_sprite(hdr_addr)
        pal8 = [ea.rgb5_to_rgb8(*c) for c in roms.get_sprite_palette_rgb5(pal_idx)]
        return [
            [None if (p == 0 or (strip_0xa and p == 0xA)) else pal8[p] for p in row]
            for row in grid
        ]

    def make_target15_grid(hdr_addr: int, pal_idx: int, strip_0xa: bool) -> List[List[Optional[Tuple[int, int, int]]]]:
        _w, _h, grid = roms.decode_sprite(hdr_addr)
        pal5 = roms.get_sprite_palette_rgb5(pal_idx)
        lut = [0] + [nearest_lab_palette_index(pal5[i], target_labs)[0] for i in range(1, 16)]
        return [
            [None if (p == 0 or (strip_0xa and p == 0xA)) else target_rgb8[lut[p]] for p in row]
            for row in grid
        ]

    def make_gen_desc_grid(desc_idx: int) -> List[List[Optional[Tuple[int, int, int]]]]:
        info = gen.get_desc_blob(desc_idx)
        if info is None:
            return [[None]]
        dw, dh, stage_id, blob = info
        gpal = gen.bg1_pals_rgb5[stage_id] if stage_id < len(gen.bg1_pals_rgb5) else gen.bg1_pals_rgb5[0]
        pal8 = [ea.rgb5_to_rgb8(*c) for c in gpal]
        out: List[List[Optional[Tuple[int, int, int]]]] = []
        for y in range(dh):
            off = y * dw
            out.append([None if blob[off + x] == 0 else pal8[blob[off + x]] for x in range(dw)])
        return out

    # Scene composition list (back-to-front):
    # (kind, id_or_veh, auth_pal, strip_0xa, cx, bottom_y, scale_factor, hflip)
    # kind: "world" -> SPRITE_TYPE_TABLE[id], "traffic" -> TRAFFIC_DATA[veh, fr=0]
    scene_items: List[Tuple[str, int, int, bool, int, int, float, bool]] = [
        # Distant beach huts / arches (type 52, pal 103)
        ("world", 52, 103, True, 44, 118, 0.42, False),
        ("world", 52, 103, True, 276, 118, 0.42, True),
        # Coconut Beach palms (type 15, pal 54)
        ("world", 15, 54, True, 22, 134, 0.56, False),
        ("world", 15, 54, True, 298, 134, 0.56, True),
        ("world", 15, 54, True, 48, 152, 0.72, False),
        ("world", 15, 54, True, 272, 152, 0.72, True),
        # Start-Line Light Towers (type 13 left, type 119 right, pal 122, shadow OFF!)
        ("world", 13, 122, False, 74, 154, 0.80, False),
        ("world", 119, 122, False, 246, 154, 0.80, False),
        # START Overhead Banner (type 112 left + type 113 right, pal 69, shadow OFF!)
        ("world", 112, 69, False, 115, 76, 0.40, False),
        ("world", 113, 69, False, 205, 76, 0.40, False),
        # Two Traffic Cars on the road (authentic Lorry pal 13 & pal 15 from TRAFFIC_PROPS)
        ("traffic", 0, 13, True, 136, 144, 0.85, False),
        ("traffic_p15", 0, 15, True, 188, 158, 0.90, False),
        # Foreground Spectator Crowds (137..142)
        ("world", 137, 190, True, 24, 178, 0.75, False),
        ("world", 138, 190, True, 44, 184, 0.80, False),
        ("world", 139, 191, True, 66, 188, 0.85, False),
        ("world", 140, 191, True, 256, 182, 0.78, True),
        ("world", 141, 191, True, 276, 188, 0.82, True),
        ("world", 142, 192, True, 298, 192, 0.85, True),
        # Start Flagman waving checkered flag (type 121, pal 9)
        ("world", 121, 9, True, 88, 194, 0.92, False),
    ]

    base_backdrop = _render_startline_backdrop(roms, panel_w, panel_h)

    def render_panel(mode: str) -> Canvas:
        p = Canvas(panel_w, panel_h)
        p.buf[:] = base_backdrop.buf
        for kind, sid, auth_pal, strip_a, cx, bot_y, sc, hflip in scene_items:
            if kind == "world":
                hdr = roms.r32be(roms.rom0, SPRITE_TYPE_TABLE_ADDR + sid * 4)
                if mode == "true":
                    grid_rgb = make_true_grid(hdr, auth_pal, strip_0xa=strip_a)
                elif mode == "gen":
                    grid_rgb = make_gen_desc_grid(sid)
                else:
                    grid_rgb = make_target15_grid(hdr, auth_pal, strip_0xa=strip_a)
            elif kind == "traffic":
                # traffic vehicle 0 straight frame (pal 13)
                hdr = roms.r32be(roms.rom0, TRAFFIC_DATA_ADDR + sid * 0x20)
                if mode == "true" or mode == "target":
                    # Panel 1 & Panel 3 render traffic unquantized (OBJ true-color, 0xA stripped)
                    grid_rgb = make_true_grid(hdr, auth_pal, strip_0xa=True)
                else:
                    grid_rgb = make_gen_desc_grid(150 + sid * 8)
            else:
                # traffic vehicle 0 (pal 15) — in Panel 2 reproduces current gen/ BG1 quantization + 0xA blotch
                hdr = roms.r32be(roms.rom0, TRAFFIC_DATA_ADDR + sid * 0x20 + 2 * 4)
                if mode == "true" or mode == "target":
                    grid_rgb = make_true_grid(hdr, auth_pal, strip_0xa=True)
                else:
                    _w, _h, raw_g = roms.decode_sprite(hdr)
                    src_pal5 = roms.get_sprite_palette_rgb5(auth_pal)
                    dst_pal5 = gen.bg1_pals_rgb5[0] if gen.bg1_pals_rgb5 else [(0, 0, 0)] * 16
                    lut = [0] + [ea.nearest_pal_index(src_pal5[i], dst_pal5) for i in range(1, 16)]
                    grid_rgb = [
                        [None if p == 0 else st0_gen_rgb8[lut[p]] for p in row]
                        for row in raw_g
                    ]

            sh = len(grid_rgb)
            sw = len(grid_rgb[0]) if sh else 0
            dw = max(1, int(round(sw * sc)))
            dh = max(1, int(round(sh * sc)))
            p.blit_rgb_grid_scaled(grid_rgb, cx - dw // 2, bot_y - dh, dw, dh, hflip=hflip)
        return p

    panels = [
        (
            "1. ARCADE REV B TRUE-COLOR",
            "0xA HW SHADOW STRIPPED  |  REFERENCE dE = 0.0",
            (95, 225, 130),
            render_panel("true"),
            None,
        ),
        (
            "2. CURRENT gen/ BROKEN PALETTE",
            f"pal_src=2 + 0xA BLOTCHES  |  START dE={fidelity['startline']['gen_overall_mean_de']:.1f}  CARS dE={fidelity['traffic']['gen_overall_mean_de_vs_assumed_pal']:.1f}",
            (255, 105, 97),
            render_panel("gen"),
            ("CURRENT gen/ BG1 PAL (TRAFFIC-POLLUTED)", st0_gen_rgb8, False),
        ),
        (
            "3. TARGET: 15-COL BG1 + OBJ CARS",
            f"8 STAGE-0 BASE + 7 ACCENTS  |  START dE={fidelity['startline']['target_15col_overall_mean_de']:.1f}  OBJ CARS dE=0.0",
            (96, 196, 255),
            render_panel("target"),
            ("LOCKED 15-COL BG1: [1..8 BASE] | [9..15 START ACCENTS]", target_rgb8, True),
        ),
    ]

    for idx, (title, subtitle, accent_col, pcanvas, swatch_spec) in enumerate(panels):
        px0 = pad + idx * (spw + pad)
        py0 = hdr_h

        # Header text
        sheet.draw_text(px0, 10, title, accent_col, scale=2)
        sheet.draw_text(px0, 32, subtitle, (205, 212, 224), scale=1)

        # Nearest-neighbor 2x blit of panel into sheet
        src = pcanvas.buf
        dst = sheet.buf
        src_stride = panel_w * 4
        dst_stride = total_w * 4
        for y in range(panel_h):
            srow_off = y * src_stride
            drow_buf = bytearray(spw * 4)
            for x in range(panel_w):
                so = srow_off + x * 4
                r, g, b, a = src[so], src[so + 1], src[so + 2], src[so + 3]
                do = x * 8
                drow_buf[do] = r
                drow_buf[do + 1] = g
                drow_buf[do + 2] = b
                drow_buf[do + 3] = a
                drow_buf[do + 4] = r
                drow_buf[do + 5] = g
                drow_buf[do + 6] = b
                drow_buf[do + 7] = a
            row_bytes = bytes(drow_buf)
            dy0 = (py0 + y * 2) * dst_stride + px0 * 4
            dy1 = (py0 + y * 2 + 1) * dst_stride + px0 * 4
            dst[dy0 : dy0 + len(row_bytes)] = row_bytes
            dst[dy1 : dy1 + len(row_bytes)] = row_bytes

        sheet.draw_rect_outline(px0 - 2, py0 - 2, spw + 4, sph + 4, accent_col, thick=2)

        # Footer palette swatch bar
        fy = py0 + sph + 10
        if swatch_spec is None:
            sheet.draw_text(px0, fy + 4, "UNQUANTIZED SYSTEM 16B PALETTES (15-BIT RGB555)", (175, 185, 200), scale=1)
            sheet.draw_text(px0, fy + 22, "SPRITES: START(69) TOWERS(122) PALMS(54) HUTS(103)", (145, 155, 170), scale=1)
            sheet.draw_text(px0, fy + 36, "         CROWDS(190-192) FLAGMAN(9) CARS(13,15)", (145, 155, 170), scale=1)
        else:
            s_label, pal_cols, split_8_7 = swatch_spec
            sheet.draw_text(px0, fy, s_label, (210, 218, 230), scale=1)
            sw_y = fy + 14
            sw_h = 28
            sw_w = 34
            gap = 4
            for slot in range(1, 16):
                extra = 12 if (split_8_7 and slot >= 9) else 0
                sx = px0 + (slot - 1) * (sw_w + gap) + extra
                sheet.fill_rect(sx, sw_y, sw_w, sw_h, pal_cols[slot])
                sheet.draw_rect_outline(sx, sw_y, sw_w, sw_h, (90, 96, 110), thick=1)
                sheet.draw_text(sx + 8, sw_y + sw_h + 4, f"{slot:02d}", (160, 168, 182), scale=1)
            if split_8_7:
                div_x = px0 + 8 * (sw_w + gap) + 4
                sheet.fill_rect(div_x, sw_y - 2, 2, sw_h + 4, (96, 196, 255))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    ea.write_rgba_png(out_path, total_w, total_h, bytes(sheet.buf))
    return out_path


# =============================================================================
# Audit 4: MSU-1 Audio & Multi-Channel Z80 MML Timing Audit
# =============================================================================
def _trace_z80_mml_channel(z80: bytes, ch_adr: int) -> Dict[str, object]:
    """
    Traces one Z80 MML channel at 125 Hz using the corrected `not (fm_flags & 0x40)`
    check for SAMPLE_LEVEL (0x82) and GOTO-aware LOOP_FOREVER (0x8A) handling.
    """
    def r16(a: int) -> int:
        return struct.unpack_from("<H", z80, a)[0]

    flags = z80[ch_adr]
    fm_flags = z80[ch_adr + 1]
    if (flags & 0x80) == 0:
        return {"status": "DISABLED", "fm_flags": fm_flags, "loop_ticks": 0, "end_ticks": 0}

    tempo = z80[ch_adr + 2]
    pos = r16(ch_adr + 7)
    mem_off = z80[ch_adr + 0x0A]
    fm_marker = z80[ch_adr + 0x0D]

    stack: Dict[int, int] = {}
    loops: Dict[int, int] = {}
    first_seen: Dict[int, int] = {pos: 0}
    ticks = 0

    for _ in range(500000):
        b = z80[pos]
        if b < 0x80 or b >= 0xBF:
            pos += 1
            dur = z80[pos]
            if fm_marker & 2:
                if fm_marker & 1:
                    fm_marker &= ~1
                    pos += 1
                    dur += z80[pos] << 8
            else:
                dur = (tempo * dur) & 0xFFFF
            pos += 1
            ticks += dur
        else:
            cmd = b & 0x3F
            pos += 1
            if cmd == MML_TEMPO:
                tempo = z80[pos]
                pos += 1
            elif cmd == MML_SAMPLE_LEVEL:
                # Corrected hardware check from osound.cpp:676:
                # BIT_6 (0x40) == 1 => PCM channel (2 bytes: vol_l, vol_r)
                # BIT_6 (0x40) == 0 => YM channel (1 byte: FM_MARKER)
                if not (fm_flags & 0x40):
                    fm_marker = z80[pos]
                    pos += 1
                else:
                    pos += 2
            elif cmd in (
                MML_SEAMLESS,
                MML_NOISE_ON,
                MML_PITCH_BEND_END,
                MML_NOISE_OFF,
                MML_RIGHT_CH_ONLY,
                MML_LEFT_CH_ONLY,
                MML_BOTH_CH,
            ):
                pass
            elif cmd in (MML_END_FM_TRACK, MML_PCM_FINALIZE):
                return {"status": "END", "fm_flags": fm_flags, "loop_ticks": 0, "end_ticks": ticks}
            elif cmd in (MML_SET_TL, MML_KEY_FRACTIONS, MML_TRANSPOSE, MML_LOAD_PATCH, MML_VOICE_PITCH):
                pos += 1
            elif cmd == MML_CALL:
                target = r16(pos)
                mem_off = (mem_off - 2) & 0xFF
                stack[mem_off] = pos + 2
                pos = target
            elif cmd == MML_RET:
                pos = stack[mem_off]
                mem_off = (mem_off + 2) & 0xFF
            elif cmd == MML_LOOP_FOREVER:
                target = r16(pos)
                if target in first_seen:
                    return {
                        "status": "LOOP",
                        "fm_flags": fm_flags,
                        "loop_ticks": first_seen[target],
                        "end_ticks": ticks,
                    }
                # Unconditional jump into shared MML stream (e.g. Passing Breeze ch01/ch02 -> ch00)
                pos = target
            elif cmd == MML_LOOP:
                lid = z80[pos]
                lcnt = z80[pos + 1]
                target = r16(pos + 2)
                if loops.get(lid, 0) == 0:
                    loops[lid] = lcnt
                loops[lid] -= 1
                pos = target if loops[lid] != 0 else pos + 4
            elif cmd == MML_PITCH_BEND_START:
                pos += 3
            elif cmd == MML_FIXED_TEMPO:
                fm_marker |= 2
            elif cmd == MML_LONG:
                fm_marker |= 1
            else:
                return {"status": f"UNK_0x{cmd:02X}", "fm_flags": fm_flags, "loop_ticks": 0, "end_ticks": ticks}
        if pos not in first_seen:
            first_seen[pos] = ticks

    return {"status": "TIMEOUT", "fm_flags": fm_flags, "loop_ticks": 0, "end_ticks": ticks}


def audit_msu1_audio(roms: OutRunRoms, gen_dir: Path) -> Dict[str, object]:
    z80 = roms.z80
    sample_rate = 44100
    track_reports: List[Dict[str, object]] = []
    violations: List[str] = []

    for tid, name, ptr_adr in Z80_MUSIC_TRACKS:
        hdr = struct.unpack_from("<H", z80, ptr_adr)[0]
        nch = z80[hdr]
        ch_results = []
        active_end_ticks: List[int] = []
        loop_lengths_ticks: List[int] = []
        loop_starts_ticks: List[int] = []
        ch0_info: Optional[Dict[str, object]] = None

        for c in range(nch):
            ch_adr = struct.unpack_from("<H", z80, hdr + 1 + c * 2)[0]
            res = _trace_z80_mml_channel(z80, ch_adr)
            res["ch"] = c
            ch_results.append(res)
            if c == 0:
                ch0_info = res
            if res["status"] != "DISABLED":
                active_end_ticks.append(int(res["end_ticks"]))
                if res["status"] == "LOOP":
                    loop_starts_ticks.append(int(res["loop_ticks"]))
                    loop_lengths_ticks.append(int(res["end_ticks"]) - int(res["loop_ticks"]))

        max_end_ticks = max(active_end_ticks) if active_end_ticks else 0
        expected_min_dur_sec = max_end_ticks / 125.0
        ch0_end_sec = (int(ch0_info["end_ticks"]) / 125.0) if ch0_info else 0.0

        # Compute LCM loop length across looping channels (capped if mixed END+LOOP like Splash Wave)
        any_end = any(r["status"] == "END" for r in ch_results if r["status"] != "DISABLED")
        all_loop = bool(loop_lengths_ticks) and not any_end
        composite_loop_ticks = 0
        if all_loop:
            lcm_v = 1
            for ll in loop_lengths_ticks:
                if ll > 0:
                    lcm_v = math.lcm(lcm_v, ll)
            composite_loop_ticks = lcm_v
        expected_loop_len_sec = composite_loop_ticks / 125.0 if all_loop else 0.0

        # Parse generated PCM file
        pcm_path = gen_dir / f"CannonBall-{tid}.pcm"
        track_issues: List[str] = []
        pcm_info: Dict[str, object] = {"path": str(pcm_path), "exists": pcm_path.is_file()}

        if not pcm_path.is_file():
            track_issues.append(f"Missing {pcm_path.name}")
        else:
            raw = pcm_path.read_bytes()
            if len(raw) < 8 or raw[:4] != b"MSU1":
                track_issues.append(f"Invalid MSU1 magic header in {pcm_path.name}")
            else:
                loop_samp = struct.unpack_from("<I", raw, 4)[0]
                total_samp = (len(raw) - 8) // 4
                dur_sec = total_samp / sample_rate
                loop_sec = loop_samp / sample_rate
                loop_len_sec = max(0.0, dur_sec - loop_sec)

                mv = memoryview(raw)[8 : 8 + total_samp * 4].cast("h")
                peak_amp = max(abs(min(mv)), abs(max(mv))) if len(mv) else 0

                pcm_info.update({
                    "magic": "MSU1",
                    "total_samples": total_samp,
                    "duration_sec": round(dur_sec, 2),
                    "loop_sample": loop_samp,
                    "loop_start_sec": round(loop_sec, 2),
                    "loop_length_sec": round(loop_len_sec, 2),
                    "peak_amplitude": int(peak_amp),
                })

                if peak_amp == 0:
                    track_issues.append("PCM audio is completely silent (peak=0)")
                if dur_sec + GATE_MSU_TRUNCATION_TOL_SEC < expected_min_dur_sec:
                    delta_s = expected_min_dur_sec - dur_sec
                    track_issues.append(
                        f"Track truncated by {delta_s:.2f}s (PCM={dur_sec:.2f}s vs all-channel end={expected_min_dur_sec:.2f}s; ch0={ch0_end_sec:.2f}s)"
                    )
                if all_loop and expected_loop_len_sec > 0.0:
                    if loop_len_sec + GATE_MSU_TRUNCATION_TOL_SEC < expected_loop_len_sec:
                        track_issues.append(
                            f"Loop region truncated (PCM loop_len={loop_len_sec:.2f}s vs composite multi-channel loop={expected_loop_len_sec:.2f}s)"
                        )

        for iss in track_issues:
            violations.append(f"Track {tid} ({name}): {iss}")

        track_reports.append({
            "track_id": tid,
            "name": name,
            "active_channels": sum(1 for r in ch_results if r["status"] != "DISABLED"),
            "ch0_end_sec": round(ch0_end_sec, 2),
            "all_channel_max_end_sec": round(expected_min_dur_sec, 2),
            "all_channels_loop": all_loop,
            "composite_loop_len_sec": round(expected_loop_len_sec, 2),
            "pcm": pcm_info,
            "issues": track_issues,
            "channels": [
                {
                    "ch": r["ch"],
                    "fm_flags": f"0x{r['fm_flags']:02X}",
                    "status": r["status"],
                    "loop_sec": round(int(r["loop_ticks"]) / 125.0, 2),
                    "end_sec": round(int(r["end_ticks"]) / 125.0, 2),
                }
                for r in ch_results
                if r["status"] != "DISABLED"
            ],
        })

    return {
        "passed": len(violations) == 0,
        "tracks": track_reports,
        "violation_count": len(violations),
        "violations": violations,
    }


# =============================================================================
# Audit 5: BRR SFX Pitch Audit (Z80 0x93 <VOICE_PITCH> vs SNES S-DSP)
# =============================================================================
def _parse_emitted_sfx_pitches(project_dir: Path, gen: GenAssets) -> Tuple[str, Dict[int, int]]:
    """
    Discovers emitted SNES S-DSP 14-bit pitch values for SFX 0..17 from:
      1. gen/asset_report.json ("sfx_pitches") if present
      2. gen/cb_assets_rom.s (`cb_sfx_pitch_table:` or per-SFX pitch words)
      3. src/smp/cb_smp_driver.s700 (`smp_sfx_pitch_*`)
      4. Fallback: global `CB_SPC_DEFAULT_PITCH_LO/HI` from src/smp/cb_smp_defs.i700 ($0800 = 16 kHz)
    """
    if isinstance(gen.report.get("sfx_pitches"), list) and len(gen.report["sfx_pitches"]) >= 18:
        return "asset_report.json", {i: int(gen.report["sfx_pitches"][i]) for i in range(18)}

    # Check gen/cb_assets_rom.s for a per-SFX pitch table (cb_sfx_pitch_table)
    m_tbl = re.search(
        r"cb_sfx_pitch_table\s*:(.*?)(?:\n[A-Za-z_][A-Za-z0-9_]*\s*:|\n\.segment|\Z)",
        gen.cb_assets_rom_s_text,
        re.DOTALL,
    )
    if m_tbl:
        vals: List[int] = []
        for line in m_tbl.group(1).splitlines():
            code = line.split(";", 1)[0].strip()
            if code.lower().startswith(".word"):
                for tok in code[5:].split(","):
                    t = tok.strip()
                    if t.startswith("$"):
                        vals.append(int(t[1:], 16))
                    elif t.isdigit():
                        vals.append(int(t))
        if len(vals) >= 18:
            return "gen/cb_assets_rom.s:cb_sfx_pitch_table", {i: vals[i] for i in range(18)}

    # Check src/cpu/audio/cb_audio.s:cb_sfx_pitch_table
    audio_s = project_dir / "src" / "cpu" / "audio" / "cb_audio.s"
    if audio_s.is_file():
        atxt = audio_s.read_text(encoding="utf-8", errors="replace")
        m_aud = re.search(
            r"cb_sfx_pitch_table\s*:\s*\n((?:\s*(?:\.word\b|;).*?\n)+)",
            atxt,
            re.DOTALL,
        )
        if m_aud:
            vals = []
            for line in m_aud.group(1).splitlines():
                code = line.split(";", 1)[0].strip()
                if code.lower().startswith(".word"):
                    for tok in code[5:].split(","):
                        t = tok.strip()
                        if t.startswith("$"):
                            vals.append(int(t[1:], 16))
                        elif t.isdigit():
                            vals.append(int(t))
            if len(vals) >= 18:
                return "src/cpu/audio/cb_audio.s:cb_sfx_pitch_table", {i: vals[i] for i in range(18)}

    # Check src/smp/cb_smp_defs.i700 for CB_SPC_DEFAULT_PITCH_LO / HI
    default_lo = 0x00
    default_hi = 0x08
    smp_defs = project_dir / "src" / "smp" / "cb_smp_defs.i700"
    if smp_defs.is_file():
        txt = smp_defs.read_text(encoding="utf-8", errors="replace")
        ml = re.search(r"CB_SPC_DEFAULT_PITCH_LO\s*=\s*\$([0-9A-Fa-f]+)", txt)
        mh = re.search(r"CB_SPC_DEFAULT_PITCH_HI\s*=\s*\$([0-9A-Fa-f]+)", txt)
        if ml:
            default_lo = int(ml.group(1), 16)
        if mh:
            default_hi = int(mh.group(1), 16)

    default_pitch = (default_hi << 8) | default_lo
    return f"global CB_SPC_DEFAULT_PITCH (${default_pitch:04X})", {i: default_pitch for i in range(18)}


def audit_brr_sfx_pitches(roms: OutRunRoms, gen: GenAssets, project_dir: Path) -> Dict[str, object]:
    z80 = roms.z80

    # Parse authentic Z80 0x93 <VOICE_PITCH> bytes from all standalone PCM SFX sequences
    z80_pitches_by_sfx: Dict[int, List[int]] = defaultdict(list)
    for _seq_name, ptr_adr in Z80_PCM_SFX_SEQS:
        hdr = struct.unpack_from("<H", z80, ptr_adr)[0]
        nch = z80[hdr]
        for c in range(nch):
            ch_adr = struct.unpack_from("<H", z80, hdr + 1 + c * 2)[0]
            pos = struct.unpack_from("<H", z80, ch_adr + 7)[0]
            cur_pitch: Optional[int] = None
            p = pos
            end_limit = min(len(z80), pos + 160)
            while p < end_limit:
                b = z80[p]
                if b == 0x93 and p + 1 < len(z80):
                    cur_pitch = z80[p + 1]
                    p += 2
                elif b == 0x82:
                    p += 3
                elif b in (0x84, 0x99, 0x8A):
                    break
                elif 0xD0 <= b <= 0xE1:
                    sfx_id = b - 0xD0
                    if cur_pitch is not None and cur_pitch not in z80_pitches_by_sfx[sfx_id]:
                        z80_pitches_by_sfx[sfx_id].append(cur_pitch)
                    p += 2
                elif b == 0x8C:
                    p += 5
                elif b == 0x88:
                    p += 3
                elif b in (0x94, 0x95):
                    p += 1
                elif b < 0x80:
                    p += 2
                else:
                    p += 1

    pitch_source, emitted_pitches = _parse_emitted_sfx_pitches(project_dir, gen)

    sfx_rows: List[Dict[str, object]] = []
    mismatches: List[Dict[str, object]] = []

    for idx, name in enumerate(ea.PCM_SFX_NAMES):
        z_pitches = z80_pitches_by_sfx.get(idx, [])
        emitted_spc = emitted_pitches.get(idx, 0x0800)
        emitted_hz = (emitted_spc / 4096.0) * 32000.0

        if not z_pitches:
            sfx_rows.append({
                "sfx_id": idx,
                "name": name,
                "z80_voice_pitch": None,
                "expected_hz": None,
                "expected_spc_pitch": None,
                "emitted_spc_pitch": f"${emitted_spc:04X}",
                "emitted_hz": round(emitted_hz, 1),
                "status": "UNUSED_IN_Z80_MML",
            })
            continue

        # Primary channel pitch (first channel's 0x93 value)
        primary_delta = z_pitches[0]
        expected_hz = primary_delta * 125.0  # SegaPCM: 32000 * delta / 256
        expected_spc = primary_delta * 16    # S-DSP: (expected_hz / 32000) * 4096
        ratio = emitted_hz / expected_hz if expected_hz > 0 else 1.0
        semitones = 12.0 * math.log2(ratio) if ratio > 0 else 0.0
        is_mismatch = abs(ratio - 1.0) > GATE_SFX_PITCH_RATIO_TOL

        row = {
            "sfx_id": idx,
            "name": name,
            "z80_voice_pitch": f"0x{primary_delta:02X}",
            "z80_all_pitches": [f"0x{v:02X}" for v in z_pitches[:6]],
            "expected_hz": round(expected_hz, 1),
            "expected_spc_pitch": f"${expected_spc:04X}",
            "emitted_spc_pitch": f"${emitted_spc:04X}",
            "emitted_hz": round(emitted_hz, 1),
            "speed_ratio": round(ratio, 3),
            "semitone_error": round(semitones, 2),
            "status": "MISMATCH" if is_mismatch else "OK",
        }
        sfx_rows.append(row)
        if is_mismatch:
            mismatches.append(row)

    return {
        "passed": len(mismatches) == 0,
        "emitted_pitch_source": pitch_source,
        "active_z80_sfx_count": sum(1 for r in sfx_rows if r["status"] != "UNUSED_IN_Z80_MML"),
        "mismatch_count": len(mismatches),
        "mismatches": mismatches,
        "sfx": sfx_rows,
    }


# =============================================================================
# CLI & Structured Report Printer
# =============================================================================
def _badge(ok: bool) -> str:
    return "PASS" if ok else "FAIL [RED]"


def print_report(results: Dict[str, object], preview_path: Optional[Path]) -> None:
    print("=" * 78)
    print("CANNONBALL-SFX OFFLINE ASSET, PALETTE & AUDIO GOLDEN VERIFIER")
    print("=" * 78)

    # 1. pal_src Coverage
    p1 = results["pal_src_coverage"]
    t = p1["tables_scanned"]
    print(f"\n[1] pal_src Coverage Audit: {_badge(p1['passed'])}")
    print(
        f"    Scanned ROM tables: PROPS1={t['SPRITE_DEF_PROPS1_entries']} entries ({t['SPRITE_DEF_PROPS1_unique_types']} types), "
        f"PROPS2={t['SPRITE_DEF_PROPS2_entries']} entries ({t['SPRITE_DEF_PROPS2_unique_types']} types), "
        f"MASTER={t['SPRITE_MASTER_TABLE_patterns']} patterns ({t['SPRITE_MASTER_TABLE_unique_types']} types), "
        f"TRAFFIC_PROPS={t['TRAFFIC_PROPS_entries']} entries"
    )
    print(
        f"    Start-Line PROPS1 pal_src=2 fallbacks : {p1['startline_pal2_fallback_count']}/{t['SPRITE_DEF_PROPS1_unique_types']} "
        f"(types: {[x['type'] for x in p1['startline_pal2_fallbacks']]})"
    )
    print(
        f"    Total SPRITE_TYPE_TABLE unmapped      : {p1['unmapped_by_master_table_count']}/150 "
        f"(gen/ blobs matching pal_src=2 fallback: {p1['total_types_matching_pal2_fallback']})"
    )
    print(
        f"    Multi-palette collisions per type     : {p1['master_table_multi_pal_collision_count']} in MASTER_TABLE "
        f"({p1['all_tables_multi_pal_collision_count']} across all tables; gen/ descs={p1['gen_desc_count']})"
    )
    print(
        f"    Traffic pal_src mismatches            : {p1['traffic_pal_mismatch_count']}/6 vehicles "
        f"(OAM promoted={p1['traffic_oam_promoted']})"
    )
    for tm in p1["traffic_pal_mismatches"]:
        print(
            f"      - Vehicle {tm['vehicle']}: gen/ used pal {tm['current_default_pal']} "
            f"(authentic TRAFFIC_PROPS pals={tm['authentic_pals']})"
        )

    # 2. 0xA Shadow Nibble Audit
    p2 = results["shadow_nibble_audit"]
    ws, tr, fe = p2["world_sprites"], p2["traffic_frames"], p2["ferrari_poses"]
    print(f"\n[2] 0xA Hardware Shadow Nibble Audit: {_badge(p2['passed'])}")
    print(
        f"    World sprites (0..149) : {ws['rom_with_0xa']}/150 have 0xA in ROM ({ws['rom_0xa_pixels']} px); "
        f"{ws['gen_baked_opaque_total']} baked opaque in gen/ ({ws['gen_baked_opaque_pixels']} px) "
        f"[{ws['gen_shadow_hw_baked_violations']} HW-shadow violations / {ws['gen_shadow_disabled_intentional_0xa']} intentional shadow=3]"
    )
    print(
        f"    Traffic frames (48)    : {tr['rom_with_0xa']}/48 have 0xA in ROM ({tr['rom_0xa_pixels']} px); "
        f"{tr['gen_baked_opaque_violations']} baked opaque in gen/ ({tr['gen_baked_opaque_pixels']} px)"
    )
    print(
        f"    Ferrari poses (12)     : {fe['rom_with_0xa']}/12 have 0xA in ROM ({fe['rom_0xa_pixels']} px); "
        f"{fe['gen_oam_chr_with_0xa']}/12 retain nibble 0xA in OAM CHR ({fe['gen_oam_chr_0xa_pixels']} px; shadow=3 amber signals)"
    )

    # 3. Color Fidelity
    p3 = results["color_fidelity"]
    sl, tf = p3["startline"], p3["traffic"]
    print(f"\n[3] Scenery & Vehicle Color Fidelity (CIE Lab dE): {_badge(p3['passed'])}")
    print(
        f"    Start-Line Overall dE  : current gen/ = {sl['gen_overall_mean_de']:.2f} "
        f"(worst = {sl['gen_worst_sprite_de']:.2f})  ->  Locked 15-Col Target = {sl['target_15col_overall_mean_de']:.2f}"
    )
    for sp in sl["sprites"]:
        if "error" not in sp:
            print(
                f"      - {sp['name']:10s} (type {sp['type']:3d}, pal {sp['auth_pal']:3d}): "
                f"gen dE={sp['gen_mean_de']:5.2f}  ->  target 15-col dE={sp['target_15col_mean_de']:5.2f}"
            )
    print(
        f"    Traffic Overall dE     : current gen/ BG1 = {tf['gen_overall_mean_de_vs_auth_pal']:.2f} (vs auth pal) / "
        f"{tf['gen_overall_mean_de_vs_assumed_pal']:.2f} (vs [13..23])  ->  Target OBJ = 0.00"
    )
    if preview_path is not None:
        print(f"    Preview PNG written    : {preview_path}")

    # 4. MSU-1 Audio
    if "msu1_audio" in results:
        p4 = results["msu1_audio"]
        print(f"\n[4] MSU-1 Multi-Channel Audio Audit: {_badge(p4['passed'])}")
        for tk in p4["tracks"]:
            pcm = tk["pcm"]
            dur_s = pcm.get("duration_sec", 0.0)
            lp_s = pcm.get("loop_start_sec", 0.0)
            ll_s = pcm.get("loop_length_sec", 0.0)
            pk = pcm.get("peak_amplitude", 0)
            st_lbl = "OK" if not tk["issues"] else "FAIL"
            print(
                f"    Track {tk['track_id']} ({tk['name']:20s}) [{st_lbl}]: "
                f"PCM={dur_s:6.2f}s (loop={lp_s:6.2f}s, len={ll_s:5.2f}s, peak={pk:5d}) | "
                f"Z80 all-ch end={tk['all_channel_max_end_sec']:6.2f}s (ch0={tk['ch0_end_sec']:6.2f}s, "
                f"comp_loop={tk['composite_loop_len_sec']:5.2f}s)"
            )
            for iss in tk["issues"]:
                print(f"      ! {iss}")

    # 5. BRR SFX Pitch Audit
    if "brr_sfx_pitch" in results:
        p5 = results["brr_sfx_pitch"]
        print(f"\n[5] BRR SFX Pitch Audit (Z80 0x93 vs S-DSP): {_badge(p5['passed'])}")
        print(
            f"    Emitted pitch source   : {p5['emitted_pitch_source']} | "
            f"Mismatches: {p5['mismatch_count']}/{p5['active_z80_sfx_count']} active Z80 SFX"
        )
        for row in p5["mismatches"]:
            print(
                f"      - [{row['sfx_id']:2d}] {row['name']:16s}: Z80 {row['z80_voice_pitch']} "
                f"({row['expected_hz']:7.1f} Hz, SPC {row['expected_spc_pitch']}) vs "
                f"emitted {row['emitted_spc_pitch']} ({row['emitted_hz']:7.1f} Hz) -> "
                f"{row['speed_ratio']:.2f}x ({row['semitone_error']:+.2f} st)"
            )

    print("\n" + "=" * 78)
    print(f"OVERALL VERDICT: {'PASS (exit 0)' if results['all_passed'] else 'FAIL [RED] (exit 1)'}")
    print("=" * 78)


def main(argv: Optional[Sequence[str]] = None) -> int:
    project_dir = TOOLS_DIR.parent
    umbrella = TOOLS_DIR.parents[3]

    parser = argparse.ArgumentParser(
        description="CannonBall-SFX offline asset, palette, and audio golden verifier."
    )
    parser.add_argument("--rom-dir", type=Path, default=umbrella / "outrun", help="Path to OutRun Rev B ROM directory.")
    parser.add_argument("--gen-dir", type=Path, default=project_dir / "gen", help="Path to generated gen/ directory.")
    parser.add_argument("--audio", action="store_true", default=True, help="Run MSU-1 and BRR SFX pitch audits (default: enabled).")
    parser.add_argument("--no-audio", action="store_false", dest="audio", help="Skip audio audits.")
    parser.add_argument("--preview-dir", type=Path, default=None, help="Output directory for startline_15col_preview.png.")
    parser.add_argument("--json-out", type=Path, default=None, help="Optional JSON report output path.")
    parser.add_argument("--strict", action="store_true", help="Strict mode (enforce zero warnings/multi-palette collisions).")
    args = parser.parse_args(argv)

    roms = ea.OutRunRoms(args.rom_dir)
    if not roms.load():
        print(f"[verify_assets] ERROR: Could not load 31-file OutRun Rev B ROM set from {args.rom_dir}", file=sys.stderr)
        return 2

    gen = GenAssets(args.gen_dir)
    gen_errors = gen.load()
    if gen_errors:
        print(f"[verify_assets] ERROR: Incomplete gen/ directory ({args.gen_dir}):", file=sys.stderr)
        for e in gen_errors:
            print(f"  - {e}", file=sys.stderr)
        return 2

    res_pal = audit_pal_src_coverage(roms, gen)
    res_0xa = audit_shadow_nibble(roms, gen)
    res_col = audit_color_fidelity(roms, gen)

    preview_path: Optional[Path] = None
    if args.preview_dir is not None:
        preview_path = generate_startline_preview_png(
            roms, gen, res_col, args.preview_dir / "startline_15col_preview.png"
        )

    results: Dict[str, object] = {
        "rom_dir": str(args.rom_dir.resolve()),
        "gen_dir": str(args.gen_dir.resolve()),
        "strict": args.strict,
        "pal_src_coverage": res_pal,
        "shadow_nibble_audit": res_0xa,
        "color_fidelity": res_col,
    }
    if preview_path is not None:
        results["preview_png"] = str(preview_path.resolve())

    gate_checks = [res_pal["passed"], res_0xa["passed"], res_col["passed"]]
    if args.strict:
        gate_checks.append(res_pal["master_table_multi_pal_collision_count"] == 0)

    if args.audio:
        res_msu = audit_msu1_audio(roms, args.gen_dir)
        res_sfx = audit_brr_sfx_pitches(roms, gen, project_dir)
        results["msu1_audio"] = res_msu
        results["brr_sfx_pitch"] = res_sfx
        gate_checks.extend([res_msu["passed"], res_sfx["passed"]])

    all_passed = all(gate_checks)
    results["all_passed"] = all_passed

    print_report(results, preview_path)

    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")

    return 0 if all_passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
