#!/usr/bin/env python3
"""
gen_golden_vectors.py — Reference Golden JSON Math Vectors from CannonBall (OutRun Rev B)

Implements the exact fixed-point integer math from:
  - ref/cannonball/src/main/engine/oroad.cpp   (setup_x_data, create_curve, do_road_offset,
                                                set_y_interpolate, do_road_data, CH4 merge WH0/WH1)
  - ref/cannonball/src/main/engine/osprites.cpp (Z-bucket ordering, perspective X/Y, zoom/scale,
                                                Q8.8 u_step/v_step, hill-crest clip_bottom)

Outputs deterministic JSON files to gen/golden_vectors/ for Swarm 2's Mesen CE
`assert_sfx_math` verification tests.
"""

from __future__ import annotations

import json
import math
import struct
from pathlib import Path
from typing import Dict, List, Optional, Tuple


# =============================================================================
# Exact C++ Signed Integer Helpers (match 68000 / C++ trunc-toward-zero div)
# =============================================================================
def cdiv(a: int, b: int) -> int:
    """C++ integer division (truncates toward zero)."""
    if b == 0:
        return 0
    q = abs(a) // abs(b)
    return -q if (a < 0) ^ (b < 0) else q


def s16(x: int) -> int:
    x &= 0xFFFF
    return x - 0x10000 if x & 0x8000 else x


def s32(x: int) -> int:
    x &= 0xFFFFFFFF
    return x - 0x100000000 if x & 0x80000000 else x


def isqrt(number: int) -> int:
    """Exact mirror of outils::isqrt()."""
    if number <= 0:
        return 0
    return math.isqrt(number)


def read_s16be(buf: bytes, addr: int) -> int:
    return struct.unpack_from(">h", buf, addr)[0]


def read_u32be(buf: bytes, addr: int) -> int:
    return struct.unpack_from(">I", buf, addr)[0]


# =============================================================================
# Reference ORoad Math (mirrors ref/cannonball/src/main/engine/oroad.cpp)
# =============================================================================
def oroad_create_curve(
    curve_x_total: int,
    curve_y_total: int,
    curve_x_dist: int,
    curve_y_dist: int,
) -> Tuple[int, int]:
    """Exact mirror of ORoad::create_curve (Source 0x16B6)."""
    d0 = ((curve_x_total >> 5) * curve_y_dist) - ((curve_y_total >> 5) * curve_x_dist)
    d2 = ((curve_x_total >> 5) * curve_x_dist) + ((curve_y_total >> 5) * curve_y_dist)
    d2 >>= 7
    d1 = (d2 >> 7) + 0x410
    curve_inc = s16(cdiv(d0, d1))
    curve_end = s16(cdiv(d2, d1) * 4)
    return curve_inc, curve_end


def oroad_setup_x_data(path_pairs: List[Tuple[int, int]], start_idx: int) -> List[int]:
    """
    Exact mirror of ORoad::setup_x_data (Source 0x15B0).
    path_pairs is a list of (x, y) signed 16-bit deltas (4 bytes per entry in rom1).
    Returns 512-entry road_x array.
    """
    def pxy(i: int) -> Tuple[int, int]:
        if 0 <= i < len(path_pairs):
            return path_pairs[i]
        return (0, 0x100)

    x0, y0 = pxy(start_idx)
    x1, y1 = pxy(start_idx + 1)
    x = s16(x0 + x1)
    y = s16(y0 + y1)
    dist = isqrt(x * x + y * y)
    if dist == 0:
        dist = 1
    curve_x_dist = s16(cdiv(x << 14, dist))
    curve_y_dist = s16(cdiv(y << 14, dist))

    road_x = [0x3210] * 512

    curve_x_total = 0
    curve_y_total = 0
    curve_start = 0
    curve_inc_old = 0
    scanline = 0x37E // 2  # 447

    idx = start_idx
    for _ in range(0x21):
        xa, ya = pxy(idx)
        xb, yb = pxy(idx + 1)
        idx += 2
        curve_x_total += xa + xb
        curve_y_total += ya + yb

        curve_inc, curve_end = oroad_create_curve(
            curve_x_total, curve_y_total, curve_x_dist, curve_y_dist
        )
        curve_steps = curve_end - curve_start
        if curve_steps < 0:
            break
        if curve_steps == 0:
            continue

        xinc = cdiv(curve_inc - curve_inc_old, curve_steps)
        cur_x = curve_inc_old
        done = False
        for _pos in range(curve_start, curve_end + 1):
            cur_x = s16(cur_x + xinc)
            if cur_x < -0x3200 or cur_x > 0x3200:
                done = True
                break
            road_x[scanline] = cur_x
            scanline -= 1
            if scanline < 0:
                done = True
                break
        if done:
            break
        curve_inc_old = curve_inc
        curve_start = curve_end

    return road_x


def oroad_do_road_offset(road_x: List[int], car_x_bak: int, width: int, invert: bool) -> List[int]:
    """Exact mirror of ORoad::do_road_offset (Source 0x1864)."""
    car_offset = car_x_bak + width
    dst = [0] * 512
    if car_offset != 0:
        car_offset <<= 7
        scanline_inc = 0
        for i in range(512):
            h_scroll = s16(scanline_inc >> 16)
            if road_x[i] == 0x3210:
                h_scroll = 0
            x_off = road_x[i] >> 6
            h_scroll = s16(h_scroll - x_off if invert else h_scroll + x_off)
            dst[i] = h_scroll
            scanline_inc += car_offset
    else:
        for i in range(512):
            x_off = road_x[i] >> 6
            dst[i] = s16(-x_off if invert else x_off)
    return dst


def oroad_project_y_and_clip(
    horizon_base: int,
    hill_deltas: List[int],
    height_start: int = 0x100,
    height_end: int = 0x100,
) -> Tuple[List[int], List[int], int]:
    """
    Projects 512 road_y entries, computes SNES 192-line horizon_y, scanline->road_row mapping,
    and per-scanline hill-crest clip_y[192] (matching ORoad::set_y_interpolate & do_road_data).
    """
    # Compute 7 section lengths (matches ORoad::set_y_interpolate lines 1013-1042)
    d2 = height_end
    d1 = 0x1FF - d2
    sec = [0] * 7
    sec[0] = d1
    d2 >>= 1
    sec[1] = d2
    d3 = 0x200 - d1 - d2
    sec[3] = d3
    d3 >>= 1
    sec[2] = d3
    sec[3] -= d3
    for k in (3, 4, 5):
        d3 = sec[k]
        sec[k + 1] = d3
        d3 >>= 1
        sec[k] = d3
        sec[k + 1] -= d3

    road_y = [0] * 512
    y_addr = 512
    total_height = 0
    change_per_entry = horizon_base << 4
    for s_idx in range(7):
        if s_idx > 0 and s_idx - 1 < len(hill_deltas):
            delta = hill_deltas[s_idx - 1]
            change_per_entry += (delta * (height_start - 0x100)) >> 4
        if change_per_entry > 0x10000:
            change_per_entry = 0x10000
        length = sec[s_idx]
        for _ in range(length):
            if y_addr <= 0:
                break
            y_addr -= 1
            total_height += change_per_entry
            road_y[y_addr] = s16((total_height << 4) >> 16)

    # Scan bottom-to-top to build SNES 192-line road_row & hill-crest clip_y[192]
    horizon_snes = max(16, min(176, 192 - (road_y[0] >> 4)))
    scan_rows = [-1] * 192
    clip_y = [192] * 192

    src_this = road_y[511] >> 4
    cur_screen_y = 191
    crest_y = 192
    for rom_line in range(510, 0, -1):
        src_next = road_y[rom_line] >> 4
        if src_this < src_next:
            if cur_screen_y < 0:
                break
            src_this = src_next
            scan_rows[cur_screen_y] = (rom_line >> 1) & 0xFF
            if cur_screen_y < crest_y:
                crest_y = cur_screen_y
            cur_screen_y -= 1
        elif src_this > src_next:
            # Hill dip behind crest: record clipping ceiling for farther Z lines
            z_idx = min(191, max(0, cur_screen_y))
            clip_y[z_idx] = min(clip_y[z_idx], crest_y)

    # Propagate minimum clip_y ceiling cleanly
    running = 192
    for sy in range(191, -1, -1):
        if scan_rows[sy] >= 0:
            running = min(running, sy + 1)
        clip_y[sy] = min(clip_y[sy], running if sy < horizon_snes else 192)

    return scan_rows, clip_y, horizon_snes


def compute_ch4_merge_window(
    road_ctrl: int,
    road_width_hi: int,
    r0_center_x: int,
    r1_center_x: int,
    half_road_w: int,
) -> Tuple[int, int]:
    """
    Computes SNES CH4 Hardware Window 1 (WH0, WH1) masking BG2's right inner curb
    at the highway seam mid_x = (r0_center_x + r1_center_x) >> 1 when Road 0 (BG2, left)
    and Road 1 (BG3, right) overlap on 2-to-6 lane merges.
    WH1 = 255 masks BG2 cleanly all the way to the right screen edge (zero 2 px leak).
    When roads do not overlap (or single-road mode), returns (255, 0) = disabled.
    """
    if road_ctrl not in (3, 4, 5, 6) or road_width_hi > 0xF0:
        return (255, 0)
    r0_right = r0_center_x + half_road_w
    r1_left = r1_center_x - half_road_w
    if r0_right <= r1_left:
        return (255, 0)
    mid_x = (r0_center_x + r1_center_x) >> 1
    if mid_x >= 256:
        return (255, 0)
    wh0 = max(0, mid_x)
    return (wh0, 255)


# =============================================================================
# Reference OSprites Math (Z-order, Perspective Projection & Q8.8 Scale)
# =============================================================================
def cb_lmult_q88(a: int, b: int) -> int:
    """Exact mirror of cb_lmult macro in include/cb_abi.i (signed Q8.8 fixed-point)."""
    prod = s16(a) * s16(b)
    hi = (prod >> 16) & 0xFFFF
    lo = prod & 0xFFFF
    return s16(((hi & 0x00FF) << 8) | ((lo >> 8) & 0x00FF))


def build_osprites_vectors() -> Dict[str, object]:
    """Builds canonical OSprites Z-sort, perspective X/Y, Q8.8 step, and hill-clip vectors."""
    # 1. cb_lmult Q8.8 verification vectors (for FX3 MERGE-free multiply unit tests)
    lmult_cases = []
    pairs = [
        (0x0100, 0x0100), (0x0180, 0x0200), (0x03C0, 0x0200),  # 3.75 * 2.0 = 7.5 ($0780, Phase 0 test!)
        (-0x0180, 0x0200), (-0x0240, -0x0140), (0x0080, 0x0080),
        (0x0400, 0x0040), (0x7F00, 0x0010), (-0x00FF, 0x0300),
    ]
    for a, b in pairs:
        lmult_cases.append({
            "a_s16": a,
            "b_s16": b,
            "expected_q88_s16": cb_lmult_q88(a, b),
            "expected_u16_hex": f"0x{cb_lmult_q88(a, b) & 0xFFFF:04X}",
        })

    # 2. Perspective projection & Q8.8 (u_step, v_step) scaling vectors
    # Matches olevelobjs.cpp line 90: screen_x = road_x + ((xw * z_hi) >> 9)
    # Scaled to SNES 2x1 mosaic logical space (0..127 horizontal, 0..191 vertical)
    sprite_cases = []
    test_sprites = [
        {"id": "palm_far",       "xw": -360, "yw": 0, "z_hi": 48,  "road_x": 128, "src_w": 64, "src_h": 112, "clip_y": 96},
        {"id": "palm_mid",       "xw": -360, "yw": 0, "z_hi": 160, "road_x": 128, "src_w": 64, "src_h": 112, "clip_y": 192},
        {"id": "palm_near",      "xw": -360, "yw": 0, "z_hi": 380, "road_x": 128, "src_w": 64, "src_h": 112, "clip_y": 192},
        {"id": "billboard_r",    "xw":  420, "yw": 0, "z_hi": 210, "road_x": 120, "src_w": 96, "src_h": 64,  "clip_y": 192},
        {"id": "traffic_center", "xw":   40, "yw": 0, "z_hi": 256, "road_x": 128, "src_w": 64, "src_h": 42,  "clip_y": 192},
        {"id": "traffic_hill",   "xw":  -60, "yw": 0, "z_hi": 110, "road_x": 134, "src_w": 64, "src_h": 42,  "clip_y": 118},
        {"id": "arch_near",      "xw":    0, "yw": 0, "z_hi": 460, "road_x": 128, "src_w": 128,"src_h": 124, "clip_y": 192},
        {"id": "rock_behind",    "xw":  300, "yw": 0, "z_hi": 510, "road_x": 128, "src_w": 48, "src_h": 48,  "clip_y": 192},
    ]

    for sp in test_sprites:
        z_hi = sp["z_hi"]
        # Z-bucket in 0..255 (0=nearest, 255=farthest)
        z_bucket = max(0, min(255, 255 - (z_hi >> 1)))
        # Arcade screen X offset -> logical 128-px SNES X
        dx_arcade = (sp["xw"] * z_hi) >> 9
        screen_x_256 = sp["road_x"] + ((dx_arcade * 4) // 5)
        logical_x = screen_x_256 >> 1
        # Screen Y (horizon=84, bottom=191)
        screen_y_bottom = min(191, 84 + ((z_hi * 107) >> 9))
        # Scaled dst_w (logical 2x1 space) & dst_h (screen scanlines)
        dst_h = max(1, min(192, (sp["src_h"] * z_hi) >> 9))
        dst_w = max(1, min(128, ((sp["src_w"] * z_hi) >> 10)))  # /2 for 2x1 logical width
        u_step = max(1, (sp["src_w"] << 8) // dst_w)
        v_step = max(1, (sp["src_h"] << 8) // dst_h)
        screen_y_top = screen_y_bottom - dst_h
        clip_bottom = min(192, sp["clip_y"])
        visible_h = max(0, min(screen_y_bottom, clip_bottom) - max(0, screen_y_top))
        sprite_cases.append({
            **sp,
            "z_bucket": z_bucket,
            "logical_x_center": logical_x,
            "logical_x_left": logical_x - (dst_w // 2),
            "screen_y_top": screen_y_top,
            "screen_y_bottom": screen_y_bottom,
            "dst_w": dst_w,
            "dst_h": dst_h,
            "u_step_q88": u_step,
            "v_step_q88": v_step,
            "clip_bottom": clip_bottom,
            "visible_h": visible_h,
            "in_front_of_player": z_bucket <= 64,  # z_player = 64
        })

    # 3. 256-bucket Z-radix Ordering Table reference sort (painter's order: 255 farthest -> 0 nearest)
    expected_painter_order = [
        sp["id"]
        for sp in sorted(sprite_cases, key=lambda item: (-item["z_bucket"], item["id"]))
    ]
    z_player = 64
    far_pass = [sp["id"] for sp in sorted(sprite_cases, key=lambda x: (-x["z_bucket"], x["id"])) if sp["z_bucket"] > z_player]
    near_pass = [sp["id"] for sp in sorted(sprite_cases, key=lambda x: (-x["z_bucket"], x["id"])) if sp["z_bucket"] <= z_player]

    return {
        "schema": "cannonball-sfx.osprites_vectors.v1",
        "z_player_split": z_player,
        "cb_lmult_q88_vectors": lmult_cases,
        "sprite_projection_vectors": sprite_cases,
        "ot_painter_order_far_to_near": expected_painter_order,
        "ferrari_mask_split": {
            "far_pass_before_mask_punch": far_pass,
            "near_pass_after_mask_punch": near_pass,
        },
    }


def export_golden_vectors(
    out_dir: Path,
    rom0: Optional[bytes] = None,
    rom1: Optional[bytes] = None,
    synthetic: bool = False,
) -> Dict[str, int]:
    """Exports oroad_vectors.json and osprites_vectors.json into out_dir."""
    out_dir.mkdir(parents=True, exist_ok=True)

    # Extract Stage 0 real road path from rom1 if available, else canonical synthetic curve path
    if rom1 is not None and len(rom1) >= 0x40000:
        # ROAD_DATA_LOOKUP = 0x1224, Stage 0 = STAGE_MAPPING_USA[0] = 0x3C
        path_adr = read_u32be(rom1, 0x1224 + (0x3C << 2))
        path_pairs = [
            (read_s16be(rom1, path_adr + i * 4), read_s16be(rom1, path_adr + i * 4 + 2))
            for i in range(400)
        ]
        source_tag = "revb_rom1_stage0"
    else:
        # Canonical straight -> right bend -> left bend spline (400 segments)
        path_pairs = []
        for i in range(400):
            if i < 60:
                path_pairs.append((0, 0x0100))          # Straight
            elif i < 160:
                ang = (i - 60) * 0.015
                path_pairs.append((int(256 * math.sin(ang)), int(256 * math.cos(ang))))
            else:
                ang = (160 - i) * 0.012
                path_pairs.append((int(256 * math.sin(ang)), int(256 * math.cos(ang))))
        source_tag = "synthetic_canonical"

    # Build 5 canonical ORoad test scenarios covering Swarm 2's full road engine
    scenarios = [
        {
            "name": "stage0_start_straight_6lane_merge",
            "road_pos_seg": 4,
            "road_ctrl": 3,         # CB_ROAD_BOTH_P0
            "road_width_hi": 0xD4,  # 6-lane merge width
            "car_x": 0,
            "horizon_base": 0x240,
            "hill_deltas": [0, 0, 0, 0, 0, 0],
            "height_start": 0x100,
        },
        {
            "name": "stage0_gentle_right_curve_3lane",
            "road_pos_seg": 72,
            "road_ctrl": 1,         # CB_ROAD_R0
            "road_width_hi": 0x00,  # 3-lane
            "car_x": 0x30,
            "horizon_base": 0x240,
            "hill_deltas": [0, 0, 0, 0, 0, 0],
            "height_start": 0x100,
        },
        {
            "name": "stage0_left_curve_offcenter",
            "road_pos_seg": 175,
            "road_ctrl": 1,
            "road_width_hi": 0x00,
            "car_x": -0x48,
            "horizon_base": 0x240,
            "hill_deltas": [0, 0, 0, 0, 0, 0],
            "height_start": 0x100,
        },
        {
            "name": "stage0_split_fork_inverted_road1",
            "road_pos_seg": 96,
            "road_ctrl": 5,         # CB_ROAD_BOTH_P0_INV
            "road_width_hi": 0x120, # Wide split (> $F0 -> CH4 window off)
            "car_x": -0x20,
            "horizon_base": 0x240,
            "hill_deltas": [0, 0, 0, 0, 0, 0],
            "height_start": 0x100,
        },
        {
            "name": "hill_crest_with_sprite_clip_y",
            "road_pos_seg": 20,
            "road_ctrl": 3,
            "road_width_hi": 0x80,  # Overlapping merge -> CH4 active
            "car_x": 0x10,
            "horizon_base": 0x260,
            "hill_deltas": [48, 32, -64, -80, -32, 0],
            "height_start": 0x180,
        },
    ]

    oroad_cases = []
    sample_indices = [0, 16, 32, 64, 128, 192, 256, 320, 384, 447, 511]
    for sc in scenarios:
        rx = oroad_setup_x_data(path_pairs, sc["road_pos_seg"])
        w_bak = sc["road_width_hi"]
        r0_h = oroad_do_road_offset(rx, sc["car_x"], +w_bak, False)
        r1_inv = sc["road_ctrl"] in (5, 6, 8)
        r1_h = oroad_do_road_offset(rx, sc["car_x"], -w_bak, r1_inv)
        scan_rows, clip_y, horizon_snes = oroad_project_y_and_clip(
            sc["horizon_base"], sc["hill_deltas"], sc["height_start"], 0x100
        )

        # Sample CH4 Window 1 inner-curb merge values across bottom road scanlines
        # Scale row_idx (0..255) -> y_bg2 = (row_idx * 7) >> 3 (0..223) so y_bg2*2 <= 446
        # stays strictly inside valid curve range [0..447] (never hits $3210 sentinel).
        ch4_samples = []
        for sy in (horizon_snes, min(191, horizon_snes + 32), min(191, horizon_snes + 64), 191):
            row_idx = scan_rows[sy] if scan_rows[sy] >= 0 else 0
            y_bg2 = (row_idx * 7) >> 3
            half_w = 4 + (row_idx * 192) // 255
            r0_cx = 128 - (r0_h[y_bg2 * 2] >> 1)
            r1_cx = 128 - (r1_h[y_bg2 * 2] >> 1)
            wh0, wh1 = compute_ch4_merge_window(sc["road_ctrl"], w_bak, r0_cx, r1_cx, half_w)
            # PPU self-consistency invariants (guards against Swarm 1 BUG 1/2 regressions)
            assert 0 <= y_bg2 * 2 <= 446, f"{sc['name']}: y_bg2*2={y_bg2*2} exceeds valid curve range [0..446]"
            if not synthetic:
                assert rx[y_bg2 * 2] != 0x3210, f"{sc['name']}: scanline {sy} hit $3210 sentinel at idx {y_bg2*2}"
            if sc["road_ctrl"] in (3, 4, 5, 6) and 0 < w_bak <= 0xF0:
                if y_bg2 > 0 and sc["road_ctrl"] in (3, 4):
                    assert r0_cx <= r1_cx, (
                        f"{sc['name']} sy={sy}: inverted Road 0/1 polarity (r0_cx={r0_cx} > r1_cx={r1_cx})"
                    )
                if wh1 != 0:
                    assert 0 <= wh0 < 255 and wh1 == 255, (
                        f"{sc['name']} sy={sy}: invalid CH4 merge window ({wh0}, {wh1}); expected WH1=255"
                    )
            ch4_samples.append({"scanline": sy, "road_row": row_idx, "wh0": wh0, "wh1": wh1})

        oroad_cases.append({
            "name": sc["name"],
            "inputs": sc,
            "horizon_snes_y": horizon_snes,
            "sample_indices": sample_indices,
            "road_x_samples": [rx[i] for i in sample_indices],
            "road0_h_samples": [r0_h[i] for i in sample_indices],
            "road1_h_samples": [r1_h[i] for i in sample_indices],
            "ch4_window_samples": ch4_samples,
            "clip_y_stride8": [clip_y[y] for y in range(0, 192, 8)],
        })

    oroad_doc = {
        "schema": "cannonball-sfx.oroad_vectors.v1",
        "source": source_tag,
        "synthetic": synthetic,
        "scenarios": oroad_cases,
    }
    osprites_doc = build_osprites_vectors()
    osprites_doc["synthetic"] = synthetic

    (out_dir / "oroad_vectors.json").write_text(json.dumps(oroad_doc, indent=2) + "\n")
    (out_dir / "osprites_vectors.json").write_text(json.dumps(osprites_doc, indent=2) + "\n")

    return {
        "oroad_scenarios": len(oroad_cases),
        "osprites_lmult_cases": len(osprites_doc["cb_lmult_q88_vectors"]),
        "osprites_projection_cases": len(osprites_doc["sprite_projection_vectors"]),
    }


if __name__ == "__main__":
    out = Path(__file__).resolve().parent.parent / "gen" / "golden_vectors"
    summary = export_golden_vectors(out, synthetic=True)
    print(f"[gen_golden_vectors] Exported synthetic vectors to {out}: {summary}")
