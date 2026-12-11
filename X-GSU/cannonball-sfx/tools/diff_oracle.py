#!/usr/bin/env python3
"""Lockstep differential comparator for CannonBall-SFX (Oracle vs Mesen CE SNES).

Compares per-frame JSONL telemetry emitted by the C++ CannonBall oracle against
per-frame JSONL telemetry emitted by `tools/mesen_diff.lua` on `CannonBall.sfc`,
evaluates hard numeric gates across timing, physics/road, sprites, and gameplay,
and optionally generates a labeled PNG montage from captured screenshots.

Usage:
  python3 tools/diff_oracle.py \\
    --oracle-jsonl /tmp/oracle.jsonl \\
    --snes-jsonl /tmp/snes.jsonl \\
    [--snes-png-dir /tmp/snes_pngs] \\
    [--oracle-png-dir /tmp/oracle_pngs] \\
    [--montage-out /tmp/montage.png] \\
    [--suite all|timing|road|sprites|gameplay]
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any


GAME_STATE_ALIASES: dict[str, int] = {
    "ATTRACT": 0,
    "TITLE": 0,
    "GS_ATTRACT": 0,
    "CB_GS_ATTRACT": 0,
    "MUSIC": 1,
    "MUSIC_SELECT": 1,
    "GS_MUSIC": 1,
    "CB_GS_MUSIC_SELECT": 1,
    "COUNTDOWN": 2,
    "START": 2,
    "GS_START1": 2,
    "GS_START2": 2,
    "GS_START3": 2,
    "CB_GS_COUNTDOWN": 2,
    "RACE": 3,
    "INGAME": 3,
    "GS_INGAME": 3,
    "CB_GS_RACE": 3,
    "GOAL": 4,
    "BONUS": 4,
    "GS_BONUS": 4,
    "CB_GS_GOAL": 4,
    "GAMEOVER": 5,
    "GAME_OVER": 5,
    "GS_GAMEOVER": 5,
    "CB_GS_GAMEOVER": 5,
    "NAME_ENTRY": 6,
    "HISCORE": 6,
    "BEST_OR": 6,
    "GS_BEST1": 6,
    "GS_BEST2": 6,
    "CB_GS_NAME_ENTRY": 6,
}


@dataclass
class GateResult:
    suite: str
    name: str
    observed: str
    threshold: str
    passed: bool
    detail: str = ""


def load_jsonl(path: Path) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    with path.open("r", encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError as exc:
                raise ValueError(f"{path}:{lineno}: invalid JSON: {exc}") from exc
            if not isinstance(obj, dict):
                raise ValueError(f"{path}:{lineno}: expected JSON object")
            rows.append(obj)
    return rows


def normalize_game_state(val: Any) -> int | None:
    if val is None:
        return None
    if isinstance(val, bool):
        return int(val)
    if isinstance(val, (int, float)):
        return int(val)
    s = str(val).strip().upper()
    if s in GAME_STATE_ALIASES:
        return GAME_STATE_ALIASES[s]
    try:
        return int(s, 0)
    except ValueError:
        return None


def get_num(row: dict[str, Any], *keys: str) -> float | None:
    for k in keys:
        if k in row and row[k] is not None:
            v = row[k]
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                return float(v)
    return None


# Map CannonBall ref/cannonball outrun.hpp GameState enum (0..20) to canonical
# high-level phase (0..6) matching SNES CB_GS_* for cross-engine comparison.
CANNONBALL_GS_TO_PHASE: dict[int, int] = {
    0: 0,   # GS_INIT -> ATTRACT
    1: 0,   # GS_ATTRACT -> ATTRACT
    2: 0,   # GS_INIT_BEST1 -> ATTRACT
    3: 0,   # GS_BEST1 -> ATTRACT
    4: 0,   # GS_INIT_LOGO -> ATTRACT
    5: 0,   # GS_LOGO -> ATTRACT
    6: 1,   # GS_INIT_MUSIC -> MUSIC_SELECT
    7: 1,   # GS_MUSIC -> MUSIC_SELECT
    8: 2,   # GS_INIT_GAME -> COUNTDOWN
    9: 2,   # GS_START1 -> COUNTDOWN
    10: 2,  # GS_START2 -> COUNTDOWN
    11: 2,  # GS_START3 -> COUNTDOWN
    12: 3,  # GS_INGAME -> RACE
    13: 4,  # GS_INIT_BONUS -> GOAL
    14: 4,  # GS_BONUS -> GOAL
    15: 5,  # GS_INIT_GAMEOVER -> GAMEOVER
    16: 5,  # GS_GAMEOVER -> GAMEOVER
    17: 5,  # GS_INIT_MAP -> GAMEOVER
    18: 5,  # GS_MAP -> GAMEOVER
    19: 6,  # GS_INIT_BEST2 -> NAME_ENTRY
    20: 6,  # GS_BEST2 -> NAME_ENTRY
}


def extract_road0_h_scalar(row: dict[str, Any]) -> float | None:
    val = row.get("road0_h_sample")
    if val is None:
        val = row.get("road0_h")
    if val is None:
        val = row.get("cur_curve")
    if val is None:
        return None
    if isinstance(val, (int, float)) and not isinstance(val, bool):
        return float(val)
    if isinstance(val, list) and val:
        nums = [float(x) for x in val if isinstance(x, (int, float))]
        if not nums:
            return None
        # For a scanline curve array (horizon..near), compare upper-road vs bottom-road lateral shift
        if len(nums) >= 4:
            return nums[1] - nums[-1]
        return sum(nums) / len(nums)
    return None


def filter_active_snes_rows(snes_rows: list[dict[str, Any]], warmup: int) -> list[dict[str, Any]]:
    """Drop pre-boot SNES frames before NMI/V-IRQ display enable (fc == 0 or WRAM garbage)."""
    active: list[dict[str, Any]] = []
    has_fc = any("fc" in r for r in snes_rows)
    if has_fc:
        for r in snes_rows:
            frame = int(r.get("frame", 0))
            fc = int(r.get("fc", 0))
            if fc > 0 and fc <= frame + 2:
                active.append(r)
    if active:
        return active
    return [r for r in snes_rows if int(r.get("frame", 0)) > warmup]


def align_rows(
    oracle_rows: list[dict[str, Any]],
    snes_rows: list[dict[str, Any]],
    align_mode: str,
    warmup: int,
) -> tuple[list[tuple[dict[str, Any], dict[str, Any]]], list[dict[str, Any]]]:
    active_snes = filter_active_snes_rows(snes_rows, warmup)

    if align_mode == "frame":
        o_by_f = {int(r.get("frame", idx + 1)): r for idx, r in enumerate(oracle_rows)}
        pairs = []
        for idx, sr in enumerate(active_snes):
            f = int(sr.get("frame", idx + 1))
            if f in o_by_f:
                pairs.append((o_by_f[f], sr))
        return pairs, active_snes

    if align_mode == "fc":
        o_by_f = {int(r.get("frame", idx + 1)): r for idx, r in enumerate(oracle_rows)}
        pairs = []
        for sr in active_snes:
            fc = int(sr.get("fc", 0))
            if fc in o_by_f:
                pairs.append((o_by_f[fc], sr))
        return pairs, active_snes

    # Auto alignment: pair active SNES frames (post-boot) sequentially with oracle frames
    n = min(len(oracle_rows), len(active_snes))
    pairs = [(oracle_rows[i], active_snes[i]) for i in range(n)]
    return pairs, active_snes


def eval_timing_gates(active_snes: list[dict[str, Any]]) -> list[GateResult]:
    results: list[GateResult] = []
    if not active_snes:
        results.append(
            GateResult("timing", "active_frames", "0", "> 0", False, "No active post-boot SNES frames found")
        )
        return results

    # Steady-state frames after first active frame (frame fc==1 may fire vd before first bottom vb)
    steady = [r for r in active_snes if int(r.get("fc", 0)) >= 2] or active_snes
    last = steady[-1]

    # 1. vb == vd == fc
    vb_mismatches = []
    for r in steady:
        fc = int(r.get("fc", 0))
        vb = int(r.get("vb", 0))
        vd = int(r.get("vd", 0))
        if vb != fc or vd != fc:
            vb_mismatches.append((int(r.get("frame", 0)), fc, vb, vd))
    last_fc = int(last.get("fc", 0))
    last_vb = int(last.get("vb", 0))
    last_vd = int(last.get("vd", 0))
    vb_ok = (len(vb_mismatches) == 0) and (last_vb == last_vd == last_fc)
    vb_detail = ""
    if vb_mismatches:
        f0, fc0, vb0, vd0 = vb_mismatches[0]
        vb_detail = f"{len(vb_mismatches)}/{len(steady)} frames diverged (first @f{f0}: fc={fc0} vb={vb0} vd={vd0})"
    results.append(
        GateResult(
            "timing",
            "vb == vd == fc",
            f"vb={last_vb} vd={last_vd} fc={last_fc}",
            "vb == vd == fc",
            vb_ok,
            vb_detail,
        )
    )

    # 2. splits == 0
    max_splits = max(int(r.get("splits", 0)) for r in active_snes)
    results.append(
        GateResult(
            "timing",
            "splits",
            str(max_splits),
            "== 0",
            max_splits == 0,
            "" if max_splits == 0 else f"{max_splits} 2-frame DMA split(s) occurred",
        )
    )

    # 3. bot_blank == 0
    bad_bb = [(int(r.get("frame", 0)), int(r.get("bot_blank", 0))) for r in active_snes if int(r.get("bot_blank", 0)) > 0]
    max_bb = max((int(r.get("bot_blank", 0)) for r in active_snes), default=0)
    bb_detail = ""
    if bad_bb:
        bb_detail = f"{len(bad_bb)}/{len(active_snes)} active frames leaked (first @f{bad_bb[0][0]}: {bad_bb[0][1]} px)"
    results.append(
        GateResult(
            "timing",
            "bot_blank",
            f"{max_bb} px",
            "== 0",
            max_bb == 0,
            bb_detail,
        )
    )

    # 4. max_oam_slivers <= 34
    max_slivers = max(int(r.get("max_oam_slivers", 0)) for r in active_snes)
    over_sliver_frames = [int(r.get("frame", 0)) for r in active_snes if int(r.get("max_oam_slivers", 0)) > 34]
    sl_detail = ""
    if over_sliver_frames:
        sl_detail = f"exceeded 34 slivers on {len(over_sliver_frames)} frame(s) (first @f{over_sliver_frames[0]})"
    results.append(
        GateResult(
            "timing",
            "max_oam_slivers",
            str(max_slivers),
            "<= 34",
            max_slivers <= 34,
            sl_detail,
        )
    )

    # 5. bg1_fps >= 59.5
    if len(steady) >= 2 and "bg1_submits" in steady[0] and "bg1_submits" in steady[-1]:
        d_submits = int(steady[-1]["bg1_submits"]) - int(steady[0]["bg1_submits"])
        d_frames = max(1, int(steady[-1].get("frame", len(steady))) - int(steady[0].get("frame", 1)))
        bg1_fps = (d_submits / d_frames) * 60.0
    elif len(steady) >= 2:
        d_fc = int(steady[-1].get("fc", 0)) - int(steady[0].get("fc", 0))
        d_frames = max(1, int(steady[-1].get("frame", len(steady))) - int(steady[0].get("frame", 1)))
        bg1_fps = (d_fc / d_frames) * 60.0
    else:
        bg1_fps = 0.0

    results.append(
        GateResult(
            "timing",
            "bg1_fps",
            f"{bg1_fps:.2f} fps",
            ">= 59.50 fps",
            bg1_fps >= 59.5,
            "" if bg1_fps >= 59.5 else f"effective BG1 rate {bg1_fps:.2f} fps below 59.5 fps lockstep target",
        )
    )

    return results


def eval_road_gates(
    pairs: list[tuple[dict[str, Any], dict[str, Any]]],
    road_pos_tol: float,
    curve_deadzone: float,
) -> list[GateResult]:
    results: list[GateResult] = []
    if not pairs:
        results.append(GateResult("road", "aligned_frames", "0", "> 0", False, "No aligned oracle/SNES frames"))
        return results

    # 1. game_state match (auto-maps CannonBall 0..20 enum to SNES 0..6 phases if needed)
    raw_ogs = [normalize_game_state(o.get("game_state")) for o, _ in pairs]
    raw_sgs = [normalize_game_state(s.get("game_state")) for _, s in pairs]
    oracle_uses_cb_enum = any(v is not None and v > 6 for v in raw_ogs) and all(
        v is None or v <= 6 for v in raw_sgs
    )
    gs_total = 0
    gs_mismatch: list[tuple[int, int, int]] = []
    for (o, s), ogs, sgs in zip(pairs, raw_ogs, raw_sgs):
        if ogs is not None and sgs is not None:
            o_cmp = CANNONBALL_GS_TO_PHASE.get(ogs, ogs) if oracle_uses_cb_enum else ogs
            gs_total += 1
            if o_cmp != sgs:
                gs_mismatch.append((int(s.get("frame", 0)), o_cmp, sgs))
    if gs_total > 0:
        gs_ok = len(gs_mismatch) == 0
        detail = ""
        if gs_mismatch:
            f0, ov, sv = gs_mismatch[0]
            detail = f"{len(gs_mismatch)}/{gs_total} mismatches (first @f{f0}: oracle={ov} snes={sv})"
        results.append(
            GateResult("road", "game_state_match", f"{gs_total - len(gs_mismatch)}/{gs_total}", "100%", gs_ok, detail)
        )

    # 2. stage_id match
    st_total = 0
    st_mismatch: list[tuple[int, int, int]] = []
    for o, s in pairs:
        ost = get_num(o, "stage_id", "stage")
        sst = get_num(s, "stage_id", "stage")
        if ost is not None and sst is not None:
            st_total += 1
            if int(ost) != int(sst):
                st_mismatch.append((int(s.get("frame", 0)), int(ost), int(sst)))
    if st_total > 0:
        st_ok = len(st_mismatch) == 0
        detail = ""
        if st_mismatch:
            f0, ov, sv = st_mismatch[0]
            detail = f"{len(st_mismatch)}/{st_total} mismatches (first @f{f0}: oracle={ov} snes={sv})"
        results.append(
            GateResult("road", "stage_id_match", f"{st_total - len(st_mismatch)}/{st_total}", "100%", st_ok, detail)
        )

    # 3. road_pos drift tolerance (auto-normalize 16.16 fixed-point vs integer segments)
    o_positions = [get_num(o, "road_pos", "road_seg") for o, _ in pairs]
    s_positions = [get_num(s, "road_pos", "road_seg") for _, s in pairs]
    valid_pos = [(o_p, s_p, int(s.get("frame", 0))) for (o, s), o_p, s_p in zip(pairs, o_positions, s_positions) if o_p is not None and s_p is not None]
    if valid_pos:
        o_is_fp16 = max(abs(x[0]) for x in valid_pos) > 8192
        s_is_fp16 = max(abs(x[1]) for x in valid_pos) > 8192
        drifts: list[tuple[float, int, float, float]] = []
        for o_p, s_p, f in valid_pos:
            o_seg = (o_p / 65536.0) if o_is_fp16 else o_p
            s_seg = (s_p / 65536.0) if s_is_fp16 else s_p
            drifts.append((abs(s_seg - o_seg), f, o_seg, s_seg))
        max_drift, worst_f, worst_o, worst_s = max(drifts, key=lambda t: t[0])
        pos_ok = max_drift <= road_pos_tol
        detail = "" if pos_ok else f"worst @f{worst_f}: oracle={worst_o:.1f} snes={worst_s:.1f}"
        results.append(
            GateResult("road", "road_pos_drift", f"{max_drift:.2f} seg", f"<= {road_pos_tol:.2f} seg", pos_ok, detail)
        )

    # 4. road_ctrl / rd_split_state match
    rc_total = 0
    rc_mismatch: list[tuple[int, int, int]] = []
    sp_total = 0
    sp_mismatch: list[tuple[int, int, int]] = []
    for o, s in pairs:
        orc = get_num(o, "road_ctrl")
        src = get_num(s, "road_ctrl")
        if orc is not None and src is not None:
            rc_total += 1
            if int(orc) != int(src):
                rc_mismatch.append((int(s.get("frame", 0)), int(orc), int(src)))
        osp = get_num(o, "rd_split_state")
        ssp = get_num(s, "rd_split_state")
        if osp is not None and ssp is not None:
            sp_total += 1
            if int(osp) != int(ssp):
                sp_mismatch.append((int(s.get("frame", 0)), int(osp), int(ssp)))

    if rc_total > 0:
        rc_ok = len(rc_mismatch) == 0
        detail = ""
        if rc_mismatch:
            f0, ov, sv = rc_mismatch[0]
            detail = f"{len(rc_mismatch)}/{rc_total} mismatches (first @f{f0}: oracle={ov} snes={sv})"
        results.append(
            GateResult("road", "road_ctrl_match", f"{rc_total - len(rc_mismatch)}/{rc_total}", "100%", rc_ok, detail)
        )
    if sp_total > 0:
        sp_ok = len(sp_mismatch) == 0
        detail = ""
        if sp_mismatch:
            f0, ov, sv = sp_mismatch[0]
            detail = f"{len(sp_mismatch)}/{sp_total} mismatches (first @f{f0}: oracle={ov} snes={sv})"
        results.append(
            GateResult("road", "rd_split_state_match", f"{sp_total - len(sp_mismatch)}/{sp_total}", "100%", sp_ok, detail)
        )

    # 5. road0_h curve sign parity
    curve_checked = 0
    curve_agree = 0
    first_inv: tuple[int, float, float] | None = None
    for o, s in pairs:
        oh = extract_road0_h_scalar(o)
        sh = extract_road0_h_scalar(s)
        if oh is None or sh is None:
            continue
        if abs(oh) > curve_deadzone:
            curve_checked += 1
            if (oh > 0 and sh > 0) or (oh < 0 and sh < 0):
                curve_agree += 1
            elif first_inv is None:
                first_inv = (int(s.get("frame", 0)), oh, sh)
    if curve_checked > 0:
        parity = (curve_agree / curve_checked) * 100.0
        ok = parity >= 95.0
        detail = ""
        if first_inv is not None and not ok:
            detail = f"first sign mismatch @f{first_inv[0]}: oracle={first_inv[1]:.1f} snes={first_inv[2]:.1f}"
        results.append(
            GateResult("road", "road0_h_sign_parity", f"{parity:.1f}% ({curve_agree}/{curve_checked})", ">= 95.0%", ok, detail)
        )
    else:
        results.append(
            GateResult("road", "road0_h_sign_parity", "N/A (straight)", ">= 95.0%", True, f"no frames exceeded curve deadzone > {curve_deadzone}")
        )

    return results


def eval_sprite_gates(
    pairs: list[tuple[dict[str, Any], dict[str, Any]]],
    ratio_min: float,
    ratio_max: float,
) -> list[GateResult]:
    results: list[GateResult] = []
    if not pairs:
        results.append(GateResult("sprites", "aligned_frames", "0", "> 0", False, "No aligned frames"))
        return results

    def window_stats(sub: list[tuple[dict[str, Any], dict[str, Any]]]) -> tuple[float, float, int, int]:
        o_vals = [int(get_num(o, "sprites_visible", "spr_cnt", "sprite_count", "active_sprites") or 0) for o, _ in sub]
        s_vals = [int(get_num(s, "spr_cnt", "sprites_visible", "sprite_count") or 0) for _, s in sub]
        if not sub:
            return 0.0, 0.0, 0, 0
        return (sum(o_vals) / len(o_vals), sum(s_vals) / len(s_vals), max(o_vals), max(s_vals))

    split_idx = min(60, max(1, len(pairs) // 3))
    start_win = pairs[:split_idx]
    mid_win = pairs[split_idx:] if len(pairs) > split_idx else pairs

    for label, win in (("start_line_sprites", start_win), ("mid_stage_sprites", mid_win)):
        o_mean, s_mean, o_max, s_max = window_stats(win)
        if o_mean <= 0.0:
            ok = s_max <= 128
            obs = f"snes={s_mean:.1f} (oracle={o_mean:.1f})"
            thr = "oracle=0, snes<=128"
            detail = ""
        else:
            ratio = s_mean / o_mean
            ok = (ratio_min <= ratio <= ratio_max) and (s_max <= 128)
            obs = f"snes={s_mean:.1f}/f oracle={o_mean:.1f}/f (ratio={ratio:.2f}x, max={s_max})"
            thr = f"{ratio_min:.2f}x..{ratio_max:.2f}x"
            detail = "" if ok else f"sprite density ratio {ratio:.2f}x outside [{ratio_min:.2f}x, {ratio_max:.2f}x]"
        results.append(GateResult("sprites", label, obs, thr, ok, detail))

    return results


def eval_gameplay_gates(
    pairs: list[tuple[dict[str, Any], dict[str, Any]]],
    speed_tol: float,
    car_x_tol: float,
) -> list[GateResult]:
    results: list[GateResult] = []
    if not pairs:
        results.append(GateResult("gameplay", "aligned_frames", "0", "> 0", False, "No aligned frames"))
        return results

    # 1. car_speed tracking
    sp_diffs = []
    for o, s in pairs:
        ov = get_num(o, "car_speed", "speed")
        sv = get_num(s, "car_speed", "speed")
        if ov is not None and sv is not None:
            sp_diffs.append((abs(sv - ov), int(s.get("frame", 0)), ov, sv))
    if sp_diffs:
        mean_sp = sum(d[0] for d in sp_diffs) / len(sp_diffs)
        worst = max(sp_diffs, key=lambda d: d[0])
        ok = mean_sp <= speed_tol
        detail = "" if ok else f"worst @f{worst[1]}: oracle={worst[2]:.0f} snes={worst[3]:.0f}"
        results.append(GateResult("gameplay", "car_speed_mae", f"{mean_sp:.1f} km/h", f"<= {speed_tol:.1f} km/h", ok, detail))

    # 2. car_x tracking
    cx_diffs = []
    for o, s in pairs:
        ov = get_num(o, "car_x")
        sv = get_num(s, "car_x")
        if ov is not None and sv is not None:
            cx_diffs.append((abs(sv - ov), int(s.get("frame", 0)), ov, sv))
    if cx_diffs:
        mean_cx = sum(d[0] for d in cx_diffs) / len(cx_diffs)
        worst = max(cx_diffs, key=lambda d: d[0])
        ok = mean_cx <= car_x_tol
        detail = "" if ok else f"worst @f{worst[1]}: oracle={worst[2]:.0f} snes={worst[3]:.0f}"
        results.append(GateResult("gameplay", "car_x_mae", f"{mean_cx:.1f}", f"<= {car_x_tol:.1f}", ok, detail))

    # 3. car_gear match
    gear_total = 0
    gear_mismatch = 0
    for o, s in pairs:
        ov = get_num(o, "car_gear", "gear")
        sv = get_num(s, "car_gear", "gear")
        if ov is not None and sv is not None:
            gear_total += 1
            if int(ov) != int(sv):
                gear_mismatch += 1
    if gear_total > 0:
        match_pct = ((gear_total - gear_mismatch) / gear_total) * 100.0
        ok = match_pct >= 90.0
        results.append(
            GateResult(
                "gameplay",
                "car_gear_match",
                f"{match_pct:.1f}% ({gear_total - gear_mismatch}/{gear_total})",
                ">= 90.0%",
                ok,
                "" if ok else f"{gear_mismatch} frame(s) gear mismatch",
            )
        )

    # 4. score monotonicity
    scores = [int(get_num(s, "score") or 0) for _, s in pairs]
    score_drops = sum(1 for i in range(1, len(scores)) if scores[i] < scores[i - 1])
    results.append(
        GateResult(
            "gameplay",
            "score_monotonic",
            f"drops={score_drops} final={scores[-1] if scores else 0}",
            "drops == 0",
            score_drops == 0,
            "" if score_drops == 0 else f"score decreased on {score_drops} transition(s)",
        )
    )

    return results


def _frame_num_from_path(p: Path) -> int:
    m = re.search(r"(\d+)", p.stem)
    return int(m.group(1)) if m else 0


def build_montage(snes_png_dir: Path, montage_out: Path, oracle_png_dir: Path | None) -> bool:
    snes_pngs = sorted(snes_png_dir.glob("*.png"), key=_frame_num_from_path)
    if not snes_pngs:
        print(f"[diff_oracle] WARN: no PNGs found in {snes_png_dir}; skipping montage", file=sys.stderr)
        return False

    try:
        from PIL import Image, ImageDraw
    except ImportError:
        print(
            "[diff_oracle] WARN: Pillow (PIL) not installed in this Python; skipping montage "
            "(hint: run with ./tools/mesen-mcp/.venv/bin/python)",
            file=sys.stderr,
        )
        return False

    oracle_by_frame: dict[int, Path] = {}
    if oracle_png_dir and oracle_png_dir.is_dir():
        for op in oracle_png_dir.glob("*.png"):
            oracle_by_frame[_frame_num_from_path(op)] = op

    tiles: list[tuple[str, Any]] = []
    for sp in snes_pngs:
        fnum = _frame_num_from_path(sp)
        s_img = Image.open(sp).convert("RGB")
        if fnum in oracle_by_frame:
            o_img = Image.open(oracle_by_frame[fnum]).convert("RGB")
            o_resized = o_img.resize(s_img.size, Image.Resampling.NEAREST)
            pair_w = s_img.width * 2 + 4
            pair_h = s_img.height
            pair = Image.new("RGB", (pair_w, pair_h), (24, 24, 24))
            pair.paste(o_resized, (0, 0))
            pair.paste(s_img, (s_img.width + 4, 0))
            tiles.append((f"f{fnum:04d}  ORACLE | SNES", pair))
        else:
            tiles.append((f"f{fnum:04d}  SNES", s_img))

    cell_w = max(im.width for _, im in tiles)
    cell_h = max(im.height for _, im in tiles)
    label_h = 18
    pad = 8
    cols = 1 if oracle_by_frame else min(3, max(1, len(tiles)))
    rows = math.ceil(len(tiles) / cols)

    canvas_w = cols * (cell_w + pad) + pad
    canvas_h = rows * (cell_h + label_h + pad) + pad
    canvas = Image.new("RGB", (canvas_w, canvas_h), (16, 16, 20))
    draw = ImageDraw.Draw(canvas)

    for idx, (label, img) in enumerate(tiles):
        r = idx // cols
        c = idx % cols
        x0 = pad + c * (cell_w + pad)
        y0 = pad + r * (cell_h + label_h + pad)
        draw.text((x0 + 2, y0 + 2), label, fill=(235, 235, 235))
        canvas.paste(img, (x0, y0 + label_h))

    montage_out.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(montage_out)
    print(f"[diff_oracle] saved montage ({len(tiles)} frame(s)): {montage_out}")
    return True


def print_summary_table(
    results: list[GateResult],
    oracle_path: Path,
    snes_path: Path,
    suite: str,
    aligned_count: int,
    active_count: int,
) -> None:
    print(f"CannonBall-SFX Lockstep Diff  [suite={suite}, active_snes={active_count}, aligned={aligned_count}]")
    print(f"  oracle: {oracle_path}")
    print(f"  snes  : {snes_path}")
    print()

    headers = ("Suite", "Gate", "Observed", "Threshold", "Status")
    table_rows = [
        (r.suite, r.name, r.observed, r.threshold, "PASS" if r.passed else "FAIL")
        for r in results
    ]
    widths = [
        max(len(headers[i]), *(len(row[i]) for row in table_rows)) if table_rows else len(headers[i])
        for i in range(len(headers))
    ]
    fmt = "  ".join(f"{{:<{w}}}" for w in widths)
    sep = "  ".join("-" * w for w in widths)
    print(fmt.format(*headers))
    print(sep)
    for row in table_rows:
        print(fmt.format(*row))

    failures = [r for r in results if not r.passed]
    if failures:
        print("\nFailure details:")
        for r in failures:
            msg = r.detail or f"observed={r.observed}, expected {r.threshold}"
            print(f"  - [{r.suite}.{r.name}] {msg}")

    passed_cnt = len(results) - len(failures)
    verdict = "PASS" if not failures else "FAIL"
    print(f"\n[diff_oracle] {verdict} ({passed_cnt}/{len(results)} gates passed)")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        description="Compare CannonBall C++ oracle JSONL vs Mesen CE SNES JSONL."
    )
    parser.add_argument("--oracle-jsonl", type=Path, required=True, help="Path to oracle JSONL telemetry.")
    parser.add_argument("--snes-jsonl", type=Path, required=True, help="Path to SNES Mesen JSONL telemetry.")
    parser.add_argument("--snes-png-dir", type=Path, default=None, help="Optional directory of SNES frame PNGs.")
    parser.add_argument("--oracle-png-dir", type=Path, default=None, help="Optional directory of oracle frame PNGs.")
    parser.add_argument("--montage-out", type=Path, default=None, help="Optional output PNG montage path.")
    parser.add_argument(
        "--suite",
        choices=("all", "timing", "road", "sprites", "gameplay"),
        default="all",
        help="Gate suite to evaluate (default: all).",
    )
    parser.add_argument(
        "--align",
        choices=("auto", "frame", "fc"),
        default="auto",
        help="Frame alignment strategy (default: auto).",
    )
    parser.add_argument("--warmup-frames", type=int, default=20, help="Fallback SNES boot warmup frames.")
    parser.add_argument("--road-pos-tol", type=float, default=16.0, help="Max allowed road_pos drift in segments.")
    parser.add_argument("--curve-deadzone", type=float, default=2.0, help="Min |road0_h| for curve sign parity check.")
    parser.add_argument("--sprite-ratio-min", type=float, default=0.5, help="Min SNES/oracle mean sprite density ratio.")
    parser.add_argument("--sprite-ratio-max", type=float, default=2.5, help="Max SNES/oracle mean sprite density ratio.")
    parser.add_argument("--speed-tol", type=float, default=25.0, help="Max allowed mean |car_speed| error (km/h).")
    parser.add_argument("--car-x-tol", type=float, default=48.0, help="Max allowed mean |car_x| error.")
    args = parser.parse_args(argv)

    if not args.oracle_jsonl.is_file():
        print(f"Error: oracle JSONL not found: {args.oracle_jsonl}", file=sys.stderr)
        return 1
    if not args.snes_jsonl.is_file():
        print(f"Error: SNES JSONL not found: {args.snes_jsonl}", file=sys.stderr)
        return 1

    oracle_rows = load_jsonl(args.oracle_jsonl)
    snes_rows = load_jsonl(args.snes_jsonl)
    pairs, active_snes = align_rows(oracle_rows, snes_rows, args.align, args.warmup_frames)

    results: list[GateResult] = []
    suites = ("timing", "road", "sprites", "gameplay") if args.suite == "all" else (args.suite,)
    for s in suites:
        if s == "timing":
            results.extend(eval_timing_gates(active_snes))
        elif s == "road":
            results.extend(eval_road_gates(pairs, args.road_pos_tol, args.curve_deadzone))
        elif s == "sprites":
            results.extend(eval_sprite_gates(pairs, args.sprite_ratio_min, args.sprite_ratio_max))
        elif s == "gameplay":
            results.extend(eval_gameplay_gates(pairs, args.speed_tol, args.car_x_tol))

    print_summary_table(
        results,
        args.oracle_jsonl,
        args.snes_jsonl,
        args.suite,
        len(pairs),
        len(active_snes),
    )

    if args.montage_out and args.snes_png_dir:
        build_montage(args.snes_png_dir, args.montage_out, args.oracle_png_dir)

    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
