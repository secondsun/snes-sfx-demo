# AGENTS.md — `cannonball-sfx` (`OutRun` Rev B on `X-GSU` & SuperFX 3)

Project-specific contracts and hygiene rules for `snes-sfx-demo/X-GSU/cannonball-sfx/`.
All workspace-wide FX3 invariants, `sfx-optimizer --Werror` rules, and MCP routing rules in [`../../../AGENTS.md`](../../../AGENTS.md) and [`../../../.agents/rules/sfx-assembly-rules.md`](../../../.agents/rules/sfx-assembly-rules.md) apply in full.

---

## 1. Context Hygiene & Allowed Shared `X-GSU` Imports

`cannonball-sfx` is self-contained and does **not** inherit sibling isometric viewport, pass-split, Bank-`$71` atlas, or `OAM Priority 1` conventions.

### Allowed Shared `X-GSU` Headers (ONLY)
- `../common/function.i`
- `../common/control.i`
- `../common/stack.i` *(include `include/cb_abi.i` first so `__VARS_DEFINED__` binds `gsu_stack_ram` into `$70:0000..$70:01FF` instead of importing unused `common/var.i` structs)*
- `../common/util.i`
- `../gsu_maths/gsu_recip.i` *(uses `ROM3` in Bank `$03`)*
- `../gsu_maths/gsu_trig.i` *(uses `GSUDATA` in Bank `$04`)*
- `../snes_ui/ui_font_tiles.i` *(raw 2bpp glyphs ONLY — upload to VRAM `$7000` for tile indices `$100..$15F`; do NOT call `UI_LOAD_FONT_AND_PALETTES`, which targets `$E000` and overwrites `BG3` Road 1 palettes `CGRAM 16..23`)*

### Explicitly Prohibited Imports
- Do **not** include `../gsu_maths/gsu_vector.i` (use the standalone `MERGE`-free `cb_lmult` macro in `include/cb_abi.i` instead).
- Do **not** include anything under `../gsu_iso/`, `../gsu_mesh/`, or `../snes_ui/` other than `ui_font_tiles.i`.

---

## 2. Frozen Hardware Contracts (`include/cb_abi.i` & `Map.cfg`)

Do not alter `include/cb_abi.i`, `Map.cfg`, `libSFX.cfg`, or `Makefile` without Coordinator approval.

### Cartridge & 4 MB Mode `$30` ROM
- `ROM_MAPMODE = $0`, `ROM_SPEED = $1` (`Mode $30`), `ROM_CHIPSET = $18` (FX3 + battery SRAM), `ROM_ROMSIZE = $0c` (4 MB), `ROM_EXPRAMSIZE = $07` (128 KB `$70–$71`).
- Physical `.sfc` size is exact `4,194,304` bytes (`0x400000`). Never alias `$80–$BF` and `$40–$5F` as separate `MEMORY` blocks in `Map.cfg`.

### Display, Forced-Blank V-IRQ & Single-VBlank DMA
- **SNES Mode 1 (`BG3_PRIO_HIGH = 1`)** + **`2×1` HDMA Mosaic on `BG1`** (`MOSAIC = $11`): `128×192` logical pixels interleaved into a **`256×96` GSU/VRAM pixel surface** (even logical scanline `2N` at `GSU y = N, x = 2*lx`, odd `2N+1` at `GSU y = N, x = 2*lx + 1`) displayed across active scanlines **`V = 17..208`** (`256×192`).
- **Two V-IRQs (no per-scanline H-IRQ)**:
  - **`V = 209`**: disables `HDMAEN = $00`, forces blank (`INIDISP = $80`), begins PPU DMA (`V = 209..261` = 53 HDMA-free lines). Keep `z:SFX_inidisp = #$80` so `VBlankVector` preserves forced blank through `V = 1..15`. Re-enable `HDMAEN = $1F` before scanline `0`.
  - **`V = 16`**: waits for scanline 16 HBlank (`HVBJOY & $40`), locks `MOSAIC = $11`, restores display brightness (`cb_target_inidisp` -> `INIDISP`) right before scanline `17`, and re-arms `V = 209`.
  - **`libSFX` `SFX_AUTO_READOUT_FIRST = YES` Rule**: `VBlankVector` invokes `VBL_set` callbacks in `a16i16` mode (`M=0`). Every NMI and V-IRQ callback MUST begin with `RW_forced a8i16` (never `RW_push set:a8i16`).
- **GSU `128`-Row Buffer Mode (`GSU_SCMR` height = 128, 4bpp)**: `$70:2000` (`SCBR = $20`) and `$70:6000` (`SCBR = $60`), stride `512 B/col` (`32 cols × 16 tiles`). Only the first `12` tiles (`384 B = $0180`) per dirty column transfer to `BG1` VRAM (`cx * $0180` bytes / `cx * $00C0` words).
- **Mesen CE Bus Rule**: Always clear `GSU_SCMR = $00` (`RAN/RON = 0`) after `GSU_R15 == 0` before any 65816 read or DMA from `$70:xxxx`.
- **Dirty-Column Budget**: All 32 columns (`0..31`) are eligible in `dirty_col_mask`; steady-state VBlank upload cap is `<= 24` cols (`<= 20` cols on Ferrari CHR stream frames).

### Hardware-Aligned 64 KB VRAM
| Byte Addr | Size | Purpose | Register |
| :--- | :--- | :--- | :--- |
| `$0000..$2FFF` | 12 KB | `BG1` Buffer 0 (`32 cols × 12 tiles`) | `BG12NBA = $40` |
| `$3000..$3FFF` | 4 KB | `BG3` `64×32` Tilemap (HUD Prio 1 + Road 1 Prio 0) | `BG3SC = bgsc($3000, SC_SIZE_64X32)` |
| `$4000..$6FFF` | 12 KB | `BG1` Buffer 1 (`32 cols × 12 tiles`) | `BG12NBA = $42` |
| `$7000..$7FFF` | 4 KB | `BG3` 2bpp Tiles at indices **`$100..$1FF`** (`$100..$15F` font, `$160..$1FF` Road 1) | `BG34NBA = bg34nba($6000, 0)` (`$03`) |
| `$8000..$AFFF` | 12 KB | `BG2` 4bpp Tiles (384 tiles: skybox + Road 0) | `BG12NBA` high nibble `= $4` |
| `$B000..$B7FF` | 2 KB | `BG1` `32×32` Static Column-Major Tilemap (`pal = 0, prio = 1`) | `BG1SC = bgsc($B000, SC_SIZE_32X32)` |
| `$B800..$BFFF` | 2 KB | Reserved scratch | — |
| `$C000..$DFFF` | 8 KB | `OBJ` Name Table 0 (`8×8` / `16×16`) | `OBSEL = objsel($C000, OBJ_8x8_16x16, 0)` |
| `$E000..$FFFF` | 8 KB | `BG2` `64×64` Tilemap (sky + light/dark Road 0) | `BG2SC = bgsc($E000, SC_SIZE_64X64)` |

### CGRAM, 5-Channel HDMA, Windows & OAM
- `CGRAM 0`: backdrop driven by `CH3` HDMA (`$2121/$2122`).
- `CGRAM 1..15`: `BG1` Pal 0 (unified 15-color stage sprite palette).
- `CGRAM 16..23`: `BG3` 2bpp Pal 4 & 5 (`Road 1` light/dark).
- `CGRAM 24..31`: `BG3` 2bpp Pal 6 (top HUD) & Pal 7 (`"MSU-1 REQUIRED"` alert).
- `CGRAM 32..127`: `BG2` Pal 2..7 (stage skybox + `Road 0`).
- `CGRAM 128..255`: `OBJ` Pal 0..7 (Ferrari, smoke, start/goal, bottom HUD).
- `CH0` (`$210D/$210E` Mode 3): Static ROM `2×1` mosaic scroll table (`BG1` only).
- `CH1` (`$210F/$2110` Mode 3): `BG2` skybox + `Road 0`.
- `CH2` (`$2111/$2112` Mode 3): `BG3` pinned HUD (`Y = 0..23`) + `Road 1` (`Y = 24..191`).
- `CH3` (`$2121/$2122` Mode 3): `CGRAM[0]` horizon sky & ground stripes.
- `CH4` (`$2126/$2127` Mode 1): Window 1 (`WH0/WH1`, normal on `BG2` only) inner-curb mask on merges.
- Static Window 2 (`WH2 = 0, WH3 = 253`, inverted on `BG1` only): masks `BG1` rightmost 2 px safety margin (`X = 254..255`).
- OAM Priorities: Smoke/spray (`Slots 0..15`, `OAM Priority 2 = $20`), Ferrari (`Slots 16..47`, `OAM Priority 2 = $20`, latched on `BG12NBA` flip via `cb_latch_ferrari_oam`), Bottom HUD (`Slots 48..127`, `OAM Priority 3 = $30`).

---

## 3. Clean-Room Git, Worktree & Test Policy

- **Never commit copyrighted assets**: All extracted `outrun/` outputs and `.pcm`/`.msu` tracks belong in gitignored `gen/` or alongside built `.sfc` files (`**/*.pcm`, `**/*.msu`, `**/*.sfc` are ignored).
- **Synthetic CI Fallback**: `make` must link cleanly with `--Werror` both when `$(OUTRUN_ROM_DIR)` is present and when absent (`--fallback-synthetic`).
- **Worktrees**: Parallel swarm authors work only inside their dedicated `snes-sfx-demo` worktree (`./tools/cb-worktree.sh <worker>` -> `wt-<worker>/X-GSU/cannonball-sfx/`).
- **GSU Unit Tests**: Place synthetic-fixture unit tests in `snes-sfx-demo/X-GSU/tests/cb_*/` so `retro-superfx_mesen:run_sfx_test` and `tools/git-hooks/pre-commit` discover them automatically.
