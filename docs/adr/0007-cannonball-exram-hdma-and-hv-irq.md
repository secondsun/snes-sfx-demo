# CannonBall FX3 EXRAM `$7F` HDMA Mirror and H/V-IRQ Forced-Blank Timing

Status: accepted

The original CannonBall (`OutRun` Rev B) FX3 architecture placed double-buffered `CH1..CH4` HDMA tables in Bank `$70` (`CB_OUT0` at `$70:0600` and `CB_OUT1` at `$70:1100`) and triggered forced blank via pure V-IRQs at `V = 209` and `V = 16`. During Swarm 1 hardware bring-up in Mesen CE, two bus and raster constraints required targeted adaptations:

1. **Bank `$70` HDMA Contention Under `RAN = 1`**: While FX3 executes (`GSU_SCMR` bit 3 `RAN = 1`), Mesen CE locks out 65816 and DMA/HDMA reads from `$70:xxxx` (returning `$00`). Pointing SNES `CH1..CH4` HDMA channels directly at `CB_OUT0`/`CB_OUT1` in Bank `$70` causes HDMA corruption whenever the GSU renders the next frame concurrently during active display.
2. **Half-Scanline Slivers on Pure V-IRQs**: Firing a pure V-IRQ at `V = 209` or `V = 16` (`H = 0`) either leaves a partial scanline visible after `IRQVector` latency (~65 dots) or burns active CPU time spinning on `HVBJOY` across an entire scanline before scanline-16 HDMA (`H = 278`).

We decided to:

- **Mirror active `CB_OUT` tables to EXRAM `$7F`**: During VBlank (after `GSU_SCMR = $00` releases Bank `$70`), `cb_hdma_mirror_sram_to_wram` copies the active `CH1..CH4` tables (~2.7 KB) into double-buffered WRAM slots `cb_wram_hdma0` (`$7F:0000`) and `cb_wram_hdma1` (`$7F:0B00`). `CH1..CH4` HDMA reads exclusively from `$7F` during active display while FX3 writes the next frame freely into Bank `$70`.
- **Use exact H/V-IRQ raster coordinates**:
  - Bottom forced-blank IRQ (`cb_virq_blank`) fires at **`V = 208, H = 140`** (landing at `H ~ 205`, spinning briefly to HBlank `H = 274` to clear `HDMAEN = $00` before `H = 278` HDMA and set `INIDISP = $80` before `V = 209` dot 0).
  - Top display IRQ (`cb_virq_display`) fires at **`V = 16, H = 104`** (landing cleanly in `V = 16` HBlank to lock `MOSAIC = $11` and restore `cb_target_inidisp -> INIDISP` before `V = 17` dot 0).

## Consequences

- **Zero bus contention & locked 60 FPS**: FX3 renders concurrently into `$70` without disturbing `CH1..CH4` HDMA; worst-case 24-column `BG1` dirty-column bursts complete by `V = 15` (`late = 0`, 1:1:1 NMI/V-IRQ lockstep across 340+ frames).
- **Pixel-exact active borders**: Scanlines `V = 1..16` and `V = 209..224` measure `0` non-black pixels, and scanlines `V = 17` and `V = 208` render `256/256` active pixels with zero mid-scanline slivers.
- **Zero-page discipline**: `ZEROPAGE` (`ZPAGE`, 224 bytes) is tight when shared across PPU/DMA/HDMA state; new engine modules (`src/cpu/engine/`) should place persistent state in `LORAM`/`HIRAM` and reserve `ZPAGE` for hot inner-loop pointers.
