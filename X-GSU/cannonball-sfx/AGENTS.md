# AGENTS.md — `cannonball-sfx` (`OutRun` Rev B on `X-GSU` & SuperFX 3)

Project pointers, unwritten hardware gotchas, and tooling contracts for `snes-sfx-demo/X-GSU/cannonball-sfx/`.
Workspace-wide FX3 rules and MCP routing live in [`../../../AGENTS.md`](../../../AGENTS.md) and [`../../../.agents/rules/sfx-assembly-rules.md`](../../../.agents/rules/sfx-assembly-rules.md).

---

## 1. Single Sources of Truth (Read Before Editing)

- **Hardware, VRAM, CGRAM, OAM, SRAM & Struct ABI**: [`include/cb_abi.i`](include/cb_abi.i) (frozen without Coordinator sign-off; includes standalone FX3 `MERGE`-free `cb_lmult`).
- **Cartridge & 4 MB Mode `$30` Linker Layout**: [`libSFX.cfg`](libSFX.cfg) and [`Map.cfg`](Map.cfg) (exact `4,194,304` B; never alias `$80–$BF` and `$40–$5F` as separate `MEMORY` blocks).
- **Generated Asset Manifest & PPU Driver Symbols**: `gen/cb_assets.i` (emitted by [`tools/extract_assets.py`](tools/extract_assets.py)) and [`src/cpu/ppu/cb_ppu_defs.i`](src/cpu/ppu/cb_ppu_defs.i).
- **EXRAM `$7F` HDMA Mirror & H/V-IRQ Architecture**: [`../../docs/adr/0007-cannonball-exram-hdma-and-hv-irq.md`](../../docs/adr/0007-cannonball-exram-hdma-and-hv-irq.md).
- **CPU ↔ GSU Sub-Contracts (`road_reserved`, `$70:B200`/`$70:C000`, CH4 seam)**: [`docs/gsu-contracts.md`](docs/gsu-contracts.md).

---

## 2. Shared `X-GSU` Imports & Mechanical Guardrails

`cannonball-sfx` is self-contained. Import only these shared `X-GSU` headers (enforced automatically by [`tools/check_invariants.py`](tools/check_invariants.py)):
- `../common/function.i`, `../common/control.i`, `../common/stack.i` *(include `cb_abi.i` and set `__VARS_DEFINED__ = 1` first so `gsu_stack_ram` binds in `$70:0080..$70:01FF`)*, `../common/util.i`
- `../gsu_maths/gsu_recip.i` (`ROM3` Bank `$03`), `../gsu_maths/gsu_trig.i` (`GSUDATA` Bank `$04`)
- `../snes_ui/ui_font_tiles.i` *(raw glyphs uploaded to `VRAM $7000` via [`include/cb_hud.i`](include/cb_hud.i) only — keeps `BG3` Road 1 palettes `CGRAM 16..23` intact)*

Use `cb_lmult` from `include/cb_abi.i` for fixed-point multiplication instead of importing `gsu_vector.i`.

---

## 3. Unwritten Hardware & `ca65`/`libSFX` Gotchas

1. **`SFX_AUTO_READOUT_FIRST = YES` interrupt entry**: `libSFX`'s `VBlankVector` calls `VBL_set` callbacks in `a16i16` (`M=0`). Every `VBL_set` / `IRQ_set` callback must begin with `RW_forced a8i16` (enforced by `tools/check_invariants.py`).
2. **EXRAM `$7F` HDMA mirror & H/V-IRQ edges**: Clear `GSU_SCMR = $00` before any 65816 read/DMA from `$70:xxxx`, mirror active `CB_OUT` HDMA tables into `$7F:0000`/`$7F:0B00` during VBlank, and keep `z:SFX_inidisp = #$80` so `cb_virq_display` (`V=16, H=104`) opens active display cleanly before `V=17` dot 0 and `cb_virq_blank` (`V=208, H=140`) blanks `V=209..224`.
3. **`ca65` & `libSFX` macro pitfalls**:
   - `RW_push`/`RW_pull` are tracked lexically at assemble time — keep every `RW_push` paired 1-to-1 with a single `RW_pull` (route early exits to one tail label).
   - 24-bit far expressions omit outer parentheses (`lda f:CB_DESC_LONG + 2`, not `lda f:(...)`).
   - Use `brl` for long 65816 branches (`> ±127` B) and `iwt r15, #label; nop` for long GSU branches.
   - `ZPAGE` is tight (`cb_ppu_virq_dma.s` owns dedicated ZP state; never clobber `ZPAD` inside interrupts). Place new 65816 engine state in `LORAM`/`HIRAM`.

---

## 4. Build, Worktree & Verification Commands

- **Worktrees**: Create isolated branches with `../../../tools/cb-worktree.sh <worker>` (automatically symlinks compiled `libSFX/tools` binaries; run `--sync-tools` to refresh existing worktrees).
- **Builds (`--Werror`, `0` spills)**:
  - Real Rev B (`outrun/`): `make clean all SFX_OPT_FLAGS="--Werror --stats"`
  - Clean-room CI synthetic: `make clean all FALLBACK_SYNTHETIC=1 SFX_OPT_FLAGS="--Werror --stats"`
- **Invariant Lint**: `python3 tools/check_invariants.py` (runs in `pre-commit` and CI; enforces `.include` allowlist, `RW_forced` on interrupts, and zero tracked `gen/`/`.pcm`/`.msu`/`.sfc` files).
- **MCP Bridge (when `call_mcp_tool` is absent, e.g. `/swarm` workers)**: Run `../../../tools/mcp-cli.py <lsp|mesen|studio> <tool> '<json>'` instead of grepping `.s`/`.i`/`.cpu.sym` or invoking Mesen directly.
- **Headless Telemetry & Budget Gate**: `./tools/run_telemetry.sh --frames 340 --profile-stages --assert-budget [--png-frame 60 --png-out /path/out.png]` (auto-reads `CannonBall.cpu.sym`, profiles `ENG`/`GSU`/`OAM`/`DMA6` ms, and enforces `late == 0`, `<16.64 ms`, and clean overscan edges).
- **GSU Unit Tests**: Place synthetic-fixture tests in `../tests/cb_*/` so `run_sfx_test` and `pre-commit` discover them automatically.
