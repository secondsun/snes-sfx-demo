# CannonBall FX3 — Finalized CPU ↔ GSU Contracts

Supplements frozen [`../include/cb_abi.i`](../include/cb_abi.i) with the locked Swarm 2 sub-layouts shared across `src/cpu/engine/`, `src/gsu/cb_road_*.i`, and `src/gsu/cb_sprite_*.i`.

## 1. `CannonballSceneDesc::road_reserved` (`$70:0246..$70:025F`)

| Offset | Type | Field | Notes |
| :--- | :--- | :--- | :--- |
| `+$46..+$51` | `int16[6]` | `hill_deltas[0..5]` | Hill elevation slope deltas (matches `oroad_vectors.json`) |
| `+$52` | `uint16` | `height_start` | `0` defaults to `$0100` |
| `+$54` | `uint16` | `height_end` | `0` defaults to `$0100` |
| `+$56` | `uint16` | `sky_col_upper_mid` | BGR555 (`0` falls back to `sky_col_top`) |
| `+$58` | `uint16` | `sky_col_lower_mid` | BGR555 (`0` falls back to `sky_col_mid`) |
| `+$5A` | `uint16` | `spline_len` | Entry count at `spline_bank:spline_addr` (`0` defaults to `400`) |

- `spline_bank` (`+$38`): GSU masks `& $7F` before `romb`, so 65816 FastROM banks `$85..$8F` map to GSU LoROM `$05..$0F` while FX linear banks `$48..$6F` remain untouched.
- `road_pos_fine` (`+$24`): Keep `0` when `road_pos_lo` already carries continuous stripe phase (avoids `$FF->$00` double-add pop).

## 2. Bank `$70` Road Feedback & Sprite Dirty-Column State

| Address | Size | Owner → Consumer | Layout |
| :--- | :--- | :--- | :--- |
| `$70:1C00..$70:1CBF` | `192 B` | `cb_road_proj` → `cb_sprite_blit` | `clip_y[192]` hill-crest bottom clip ceiling (`0..192`) |
| `$70:B200..$70:B209` | `10 B` | `cb_sprite_ot` (persistent) | `prev_dirty_lo[2]`, `prev_dirty_hi[2]`, cold-init sentinel `$CB52` at `$70:B208` (65816 clears `$70:B208 = 0` at boot) |
| `$70:C000..$70:C17F` | `384 B` | `cb_road_proj` → `cb_olevelobjs` | `cb_road_screen_cx[192]` signed 16-bit highway center X (`(r0_cx+r1_cx)>>1` on 6-lane merges, `r0_cx`/`r1_cx` on single/split) |
| `$70:C180..$70:C23F` | `192 B` | `cb_road_proj` → `cb_oinitengine` | `cb_road_scan_rows[192]` (`0..255` road row, `$FF` sky) |

## 3. Dual-Road Polarity & CH4 Window 1 Merge Seam

- Road 0 (`BG2`) is LEFT (`car_x + road_width`, `r0_cx <= 128`); Road 1 (`BG3`) is RIGHT (`car_x - road_width`, `r1_cx >= 128`).
- On overlapping 6-lane merges (`road_ctrl in {3..6}` and `road_width <= $F0`), CH4 Window 1 masks BG2 at `WH0 = max(0, (r0_cx + r1_cx) >> 1)`, `WH1 = 255` (zero `X=254..255` right-edge leak).
- Above the 64 px BG2 skybox (`64 - sky_dist + sky_vofs < 0`), CH4 emits `WH0 = 0, WH1 = 255` (`$FF00`) to mask BG2 cleanly over CH3's `CGRAM[0]` sky gradient.
- Horizontal road table lookups index via `y_bg2 = (row_idx * 7) >> 3` (`0..223` → `y_bg2 * 2 <= 446`), staying strictly inside valid curve range `[0..447]` (never reading `$3210` at `448..511`).

## 4. Stage-Progression Visual Verification Gate

Before declaring a `cannonball-sfx` milestone or `/swarm` wave complete, capture and visually inspect PNG screenshots via `read_file` (using `retro-superfx_mesen:run_lua_probe` `capture_frames` or `tools/run_telemetry.sh --png-frame ... --png-out ...`) at all four checkpoints:

1. **Start line**: clean sky/road horizon, player Ferrari centered, zero overscan leaks.
2. **Mid-stage traffic**: scenery + oncoming/traffic sprites depth-sorted cleanly without clipping glitches or dirty-column trails.
3. **Post-checkpoint Stage 2 palette swap**: updated sky/road/scenery palette applied seamlessly across the checkpoint transition.
4. **6-lane merge**: CH4 Window 1 seam masks BG2 cleanly at `(r0_cx + r1_cx) >> 1` with zero right-edge (`X=254..255`) leak.
