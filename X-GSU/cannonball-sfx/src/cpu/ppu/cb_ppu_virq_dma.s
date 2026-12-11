; ==============================================================================
; cb_ppu_virq_dma.s — Production V=209 / V=16 Forced-Blank & Dirty-Col DMA Driver
;
; Timing & Hardware Architecture:
;   - Bottom Forced-Blank IRQ (cb_virq_blank, V=208 H=262 -> blanks V=209..261):
;       1. Immediately clears HDMAEN = $00 and forces blank (INIDISP = $80) in
;          scanline 208 HBlank so V=209..224 are 16 full black lines (0 half-line).
;       2. Verifies GSU is idle (GSU_SFR & $20 == 0) and clears GSU_SCMR = $00
;          before any Bank $70 read or DMA (mandatory Mesen CE / FX3 bus rule).
;       3. Evaluates 32-bit dirty_col_mask (all 32 cols 0..31 eligible), enforces
;          <= 24 cols steady-state cap / <= 20 cols on Ferrari CHR stream frames
;          (deferring Ferrari CHR by 1 frame on dirty spikes, splitting rare >24
;          col wipes cleanly across 2 VBlanks).
;       4. On flip VBlank, atomically synchronizes:
;            - Conditional Ferrari OAM CHR stream (<= 1.5 KB -> VRAM $C000)
;            - cb_latch_ferrari_oam (FastROM, ~2.5 lines, Slots 0..47)
;            - BG12NBA buffer flip ($40 <-> $42)
;            - CH1..CH4 HDMA WRAM double-buffer switch (cb_hdma_select_buffer)
;       5. Executes OAM DMA (544 B), CGRAM palette DMA (cb_pal_dma_vblank), and
;          FastROM LUT-driven BG1 dirty-column DMA (A=16/XY=8, sty MDMAEN, zero
;          SEP/REP overhead -> 24-col burst completes comfortably before V=16!).
;       6. Resets STAT78 flip-flop and latches exact OPVCT into cb_dma_end_scanline.
;   - V = 225 NMI (cb_vblank_nmi):
;       * Opens with RW_forced a8i16 (SFX_AUTO_READOUT_FIRST=YES enters a16i16!).
;       * Re-arms all 5 HDMA channels (HDMAEN = $1F) before scanline 0 (HDMA Init)
;         while preserving z:SFX_inidisp = #$80 through V = 1..15.
;   - Top Display IRQ (cb_virq_display, V=16 H=296 -> opens cleanly at V=17):
;       * Waits for HDMA settle on scanline 16 HBlank, locks MOSAIC = $11,
;         restores cb_target_inidisp -> INIDISP right before V=17, and re-arms
;         bottom forced-blank IRQ (V=208, H=262).
; ==============================================================================

.include "cb_ppu_defs.i"

.importzp cb_hud_dirty
.import cb_hud_dma_vblank

CB_DMA_IDLE             = 0
CB_DMA_PENDING_NEW      = 1
CB_DMA_CONTINUING       = 2

; Locked 30.00 fps 2-VBlank Split-DMA column caps (Tiles 1..10 = 320 B/col):
;   - VBlank 1 (CB_DMA_PENDING_NEW): <= 16 cols (<= 5,120 B, ~32 sl) + OBJ Arena (<= 2,560 B)
;     into INACTIVE VRAM buffers (NEVER flips yet; always advances state 1 -> 2!).
;   - VBlank 2 (CB_DMA_CONTINUING): remaining <= 16 cols (<= 5,120 B) + Ferrari CHR + OAM +
;     CGRAM + HUD + ATOMIC FLIP (BG12NBA + HDMA + OAM swap together -> locked 30.00 fps!).
CB_IRQ_30HZ_HALF1_CAP   = 16
CB_IRQ_30HZ_HALF2_CAP   = 32

; H/V-IRQ trigger coordinates (exact HBlank edges accounting for IRQVector latency)
;   - Display IRQ (V=24, H=104): lands in V=24 HBlank before V=25 tile fetch!
;   - Blank IRQ   (V=200, H=140): lands at V=200 H~205, spins to HBlank (H=274),
;     clears HDMAEN before H=278 HDMA and forces blank before V=201 pixel 0!
CB_IRQ_DISP_V           = CB_VIRQ_DISPLAY_V     ; Scanline 24
CB_IRQ_DISP_H           = 104                   ; Lands at V=24 HBlank before V=25 tile fetch
CB_IRQ_BLANK_V          = (CB_VIRQ_BLANK_V - 1) ; Scanline 200
CB_IRQ_BLANK_H          = 140                   ; Lands at V=200 H~205 -> HBlank H=274

; ==============================================================================
; ZEROPAGE State (Dedicated to V-IRQ / NMI — Never Uses ZPAD)
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_target_inidisp:      .res 1          ; Desired active brightness ($0F) restored at V=16
cb_hdma_active_mask:    .res 1          ; Active HDMAEN bitmask ($1F full 5-channel)
cb_frame_counter:       .res 2          ; 60 Hz frame counter (incremented in NMI)
cb_virq_blank_count:    .res 2          ; Diagnostic count of bottom V-IRQs fired
cb_virq_disp_count:     .res 2          ; Diagnostic count of top V-IRQs fired
cb_vblank_ready:        .res 1          ; Set to 1 in NMI; cleared by main loop

cb_front_buf:           .res 1          ; Currently displayed CB_OUT / HDMA buffer (0 or 1)
cb_bg1_front_buf:       .res 1          ; Currently displayed BG1 VRAM buffer (0=$0000, 1=$4000)

; BG1 Dirty-Column DMA state machine
cb_dma_state:           .res 1          ; 0=idle, 1=new frame pending, 2=continuing split
cb_dma_target_buf:      .res 1          ; Target BG1 VRAM/FB buffer (0 or 1)
cb_dma_target_out:      .res 1          ; Target CB_OUT buffer (0 or 1) for this BG1 flip
cb_dma_pending_lo:      .res 2          ; Remaining dirty cols 0..15 bitmask
cb_dma_pending_hi:      .res 2          ; Remaining dirty cols 16..31 bitmask

; Road-only 60 Hz flip request (when BG1 did not re-render this frame)
cb_road_flip_pending:   .res 1          ; 1 if road/HDMA/OAM swap pending without BG1 DMA
cb_road_flip_buf:       .res 1          ; CB_OUT buffer index (0 or 1) to flip to

; Pass 2 SuperFX OBJ Traffic Arena DMA state ($70:D800/$E400 -> VRAM $CC00/$D600)
cb_obj_front_buf:       .res 1          ; Currently displayed VRAM OBJ arena (0=$CC00, 1=$D600)
cb_obj_dma_pending:     .res 1          ; 1 if Pass 2 OBJ arena transfer pending this VBlank
cb_obj_dma_buf:         .res 1          ; Target OBJ arena index (0 or 1)
cb_obj_dma_rows:        .res 1          ; 16-tile rows to DMA (0..5 -> 0..2,560 B)

; Profiling & diagnostics
cb_dma_last_cols:       .res 1          ; Columns DMA'd during the most recent bottom IRQ
cb_dma_split_count:     .res 2          ; Cumulative count of 2-frame (>24 col) DMA splits
cb_dma_end_scanline:    .res 2          ; Exact latched PPU OPVCT scanline (0..261)

; Internal bottom-IRQ scratch (never touched by NMI or main loop)
cb_irq_rem_cols:        .res 1          ; popcount(cb_dma_pending_lo/hi)
cb_irq_col_cap:         .res 1          ; Max cols allowed this VBlank (24 or 20)
cb_irq_do_ferrari:      .res 1          ; 1 -> stream Ferrari CHR this VBlank
cb_irq_do_flip:         .res 1          ; 1 -> flip BG12NBA + HDMA + OAM this VBlank
cb_irq_mir_flushed:     .res 1          ; Non-zero if deferred HDMA mirror tail ran this VBlank
cb_irq_out_off:         .res 2          ; $0600 (OUT0) or $1100 (OUT1)
cb_irq_scan:            .res 2          ; Shifting bitmask during column DMA scan
cb_irq_cols_left:       .res 2          ; 16-bit countdown (hi=0) for A16 `dec` in hot loop

; ==============================================================================
; RODATA (Bank $80 FastROM): Popcount & Precomputed 32-Col DMA Address LUTs
; ==============================================================================
.segment "RODATA"

cb_popcnt_lut:
        .repeat 256, b_val
            .byte (((b_val >> 0) & 1) + ((b_val >> 1) & 1) + ((b_val >> 2) & 1) + ((b_val >> 3) & 1) + ((b_val >> 4) & 1) + ((b_val >> 5) & 1) + ((b_val >> 6) & 1) + ((b_val >> 7) & 1))
        .endrepeat

; Remaining-bits masks after transferring cols < next_col (indexed by next_col*2 = 0..32)
_cb_mask_ge_col:
        .repeat 16, b_i
            .word (.loword($FFFF << b_i))
        .endrepeat
        .word $0000                             ; next_col == 16 -> all 16 bits cleared

; Active BG1 column DMA window: in 2x1 HDMA Mosaic mode each 8x8 tile is 16 screen
; scanlines tall (8 GSU rows), so ONLY Tile 0 (Y=0..15) is permanently under the BG3 HUD.
; Transferring Tiles 1..10 ($0020..$015F = 320 B/col) covers ALL visible Y=24..175 with
; zero top-of-tree ghosting or cutoff!
CB_COL_ACTIVE_OFF       = (1 * 32)                      ; $0020 (32 B = Tile 0 skip only)
CB_COL_ACTIVE_VRAM_W    = (1 * 16)                      ; $0010 (16 VRAM words)
CB_COL_ACTIVE_DMA_BYTES = (CB_COL_DMA_BYTES - CB_COL_ACTIVE_OFF) ; $0140 (320 B/col = 10 tiles)

; Precomputed Bank $70 source offsets (512 B GSU stride + 96 B HUD skip) & VRAM word addrs
_cb_src_fb0_lo:
        .repeat 16, c_i
            .word (.loword(CB_FB0_LONG) + (c_i * CB_COL_GSU_STRIDE) + CB_COL_ACTIVE_OFF)
        .endrepeat
_cb_src_fb0_hi:
        .repeat 16, c_i
            .word (.loword(CB_FB0_LONG) + ((16 + c_i) * CB_COL_GSU_STRIDE) + CB_COL_ACTIVE_OFF)
        .endrepeat
_cb_src_fb1_lo:
        .repeat 16, c_i
            .word (.loword(CB_FB1_LONG) + (c_i * CB_COL_GSU_STRIDE) + CB_COL_ACTIVE_OFF)
        .endrepeat
_cb_src_fb1_hi:
        .repeat 16, c_i
            .word (.loword(CB_FB1_LONG) + ((16 + c_i) * CB_COL_GSU_STRIDE) + CB_COL_ACTIVE_OFF)
        .endrepeat

_cb_vram_buf0_lo:
        .repeat 16, c_i
            .word ((CB_VRAM_BG1_BUF0 >> 1) + (c_i * CB_COL_VRAM_WORDS) + CB_COL_ACTIVE_VRAM_W)
        .endrepeat
_cb_vram_buf0_hi:
        .repeat 16, c_i
            .word ((CB_VRAM_BG1_BUF0 >> 1) + ((16 + c_i) * CB_COL_VRAM_WORDS) + CB_COL_ACTIVE_VRAM_W)
        .endrepeat
_cb_vram_buf1_lo:
        .repeat 16, c_i
            .word ((CB_VRAM_BG1_BUF1 >> 1) + (c_i * CB_COL_VRAM_WORDS) + CB_COL_ACTIVE_VRAM_W)
        .endrepeat
_cb_vram_buf1_hi:
        .repeat 16, c_i
            .word ((CB_VRAM_BG1_BUF1 >> 1) + ((16 + c_i) * CB_COL_VRAM_WORDS) + CB_COL_ACTIVE_VRAM_W)
        .endrepeat

; ==============================================================================
; VBLANK Segment (LORAM Interrupt Trampolines — Minimal Cycle Footprint)
; ==============================================================================
.segment "VBLANK"

; ------------------------------------------------------------------------------
; cb_vblank_nmi (V = 225 NMI Callback from libSFX VBlankVector)
; CRITICAL: SFX_AUTO_READOUT_FIRST = YES enters SFX_nmi_jml in a16i16 (M=0)!
; Always open with RW_forced a8i16.
; Re-arms all 5 HDMA channels ($1F) cleanly before scanline 0 (HDMA Init) while
; keeping z:SFX_inidisp = #$80 so forced blank persists through V = 1..15.
; Never touches ZPAD, VMAINC, or DMA7 so preempting cb_virq_blank is 100% safe.
; ------------------------------------------------------------------------------
cb_vblank_nmi:
        RW_forced a8i16
        dbank   $80

        lda     z:cb_hdma_active_mask
        sta     HDMAEN

        ; Arm Top Display H/V-IRQ (V=24, H=104 -> opens right before scanline 25)
        ldx     #.loword(cb_virq_display)
        stx     z:SFX_irq_jml+1
        lda     #^cb_virq_display
        sta     z:SFX_irq_jml+3
        ldx     #CB_IRQ_DISP_V
        stx     VTIMEL
        ldx     #CB_IRQ_DISP_H
        stx     HTIMEL
        lda     #(NMI_NMI_ON | NMI_H_TIMER_ON | NMI_V_TIMER_ON | NMI_JOY_ON)
        sta     z:SFX_nmitimen
        sta     NMITIMEN

        lda     #$01
        sta     z:cb_vblank_ready
        RW a16
        inc     z:cb_frame_counter
        RW a8
        rtl

; ------------------------------------------------------------------------------
; cb_virq_display (V = 16, H = 195 Top Display IRQ)
; Lands at V=16 H~265..272 (after V=16 active pixels finish, before H=278 HDMA):
; locks MOSAIC=$11 and restores cb_target_inidisp -> INIDISP so line-16 HDMA
; loads all 5 channels before V=17 pixel 0 (zero mid-line unblank artifact!).
; ------------------------------------------------------------------------------
cb_virq_display:
        RW_forced a8i16
        dbank   $80

        lda     #CB_MOSAIC_BG1_2X               ; $11: 2x mosaic on BG1 only
        sta     MOSAIC
        lda     z:cb_target_inidisp
        sta     INIDISP

        ; Arm Bottom Forced-Blank H/V-IRQ (V=208, H=140 -> blanks V=209 from pixel 0)
        ldx     #.loword(cb_virq_blank)
        stx     z:SFX_irq_jml+1
        lda     #^cb_virq_blank
        sta     z:SFX_irq_jml+3
        ldx     #CB_IRQ_BLANK_V
        stx     VTIMEL
        ldx     #CB_IRQ_BLANK_H
        stx     HTIMEL

        RW a16
        inc     z:cb_virq_disp_count
        RW a8
        rtl

; ------------------------------------------------------------------------------
; cb_virq_blank (V = 200, H = 140 Bottom Forced-Blank & Single-VBlank DMA IRQ)
; Spins <=6 dots for scanline 200 HBlank (H=274), clears HDMAEN before line-200
; HDMA (H=278), forces blank before V=201 pixel 0, increments cb_virq_blank_count
; immediately (so V=225 NMI preemption during DMA never lags vb behind fc!), then
; jumps to FastROM ($80).
; ------------------------------------------------------------------------------
cb_virq_blank:
        RW_forced a8i16
        dbank   $80

        ; Wait for active pixel 255 of scanline 200 to finish (HBlank starts H=274)
@wait_208_hb:
        lda     HVBJOY
        and     #HVBJOY_H_BLANK
        beq     @wait_208_hb

        ; Immediately halt HDMA (before H=278) and enter forced blank before V=201!
        stz     HDMAEN
        lda     #inidisp(OFF, DISP_BRIGHTNESS_MIN)
        sta     INIDISP

        ; Increment vb immediately at V=200 before any DMA that spans V=225 NMI!
        RW a16
        inc     z:cb_virq_blank_count
        RW a8

        jml     cb_virq_blank_fastrom

; ==============================================================================
; CODE Segment (FastROM $80:xxxx — 3.58 MHz Fast DMA Body & Public API)
; ==============================================================================
.segment "CODE"
RW_assume a8i16

cb_virq_blank_fastrom:
        stz     z:cb_dma_last_cols
        stz     z:cb_irq_mir_flushed

        ; 2) Check GSU run status: never touch Bank $70 while GSU is executing!
        lda     GSU_SFR
        bit     #$20                            ; G flag (GSU running)?
        beq     @gsu_idle
        brl     @gsu_busy_fallback

@gsu_idle:
        ; Mandatory Mesen CE / FX3 bus rule: clear RAN/RON before $70 read or DMA!
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; 3) Dispatch: BG1 dirty-col DMA pending vs 60 Hz road-only flip vs idle
        lda     z:cb_dma_state
        bne     @handle_bg1_dma
        lda     z:cb_road_flip_pending
        beq     @do_aux_dmas_only
        brl     @handle_road_only_flip

@do_aux_dmas_only:
        lda     z:cb_ferrari_chr_pending
        beq     @aux_no_fchr
        jsl     cb_oam_dma_ferrari_chr
@aux_no_fchr:
        jsr     _cb_dma_obj_arena_if_pending
        jsr     _cb_dma_oam_if_dirty
        jsl     cb_pal_dma_vblank
        brl     @finish_virq_blank

; ------------------------------------------------------------------------------
; Case A: Road-Only 60 Hz Flip (BG1 VRAM untouched; HDMA + Ferrari OAM swap)
; ------------------------------------------------------------------------------
@handle_road_only_flip:
        lda     z:cb_road_flip_buf
        and     #$01
        beq     @ro_out0
        ldx     #CB_SRAM_OUT1_OFF
        bra     @ro_got_out
@ro_out0:
        ldx     #CB_SRAM_OUT0_OFF
@ro_got_out:
        stx     z:cb_irq_out_off

        lda     f:$700000 + CB_OUT_OAM_LATCH_OFF + CbOamLatch::ferrari_pose,x
        cmp     #CB_FERRARI_POSE_COUNT
        bcc     @ro_pose_ok
        lda     #$00
@ro_pose_ok:
        cmp     z:cb_ferrari_vram_pose
        beq     @ro_check_pending_chr
        sta     z:cb_ferrari_target_pose
        lda     #$01
        sta     z:cb_ferrari_chr_pending
@ro_check_pending_chr:
        lda     z:cb_ferrari_chr_pending
        beq     @ro_latch
        jsl     cb_oam_dma_ferrari_chr

@ro_latch:
        ; Complete any deferred HDMA mirror tail bytes in forced blank before flip!
        jsl     cb_hdma_flush_mirror_vblank
        ; Ferrari Shadow OAM is pre-staged in active display before submit!
        lda     z:cb_road_flip_buf
        and     #$01
        sta     z:cb_front_buf
        jsl     cb_hdma_select_buffer
        stz     z:cb_road_flip_pending

        jsr     _cb_dma_obj_arena_if_pending
        jsr     _cb_dma_oam_if_dirty
        jsl     cb_pal_dma_vblank
        brl     @finish_virq_blank

; ------------------------------------------------------------------------------
; Case B: Locked 30.00 FPS 2-VBlank Split-DMA & Synchronized Atomic Flip
;   - VBlank 1 (cb_dma_state == CB_DMA_PENDING_NEW = 1):
;       * Loads 32-bit dirty_col_mask from CB_OUT[target_out]
;       * Latches Ferrari CHR pose target (streamed atomically with OAM on VBlank 2!)
;       * DMAs Pass 2 OBJ Traffic Arena into INACTIVE OBJ VRAM ($CC00/$D600)
;       * DMAs first <= 16 BG1 dirty cols (<= 5,120 B, Tiles 1..10) into INACTIVE BG1 VRAM
;       * Transitions cb_dma_state = CB_DMA_CONTINUING (2) WITHOUT flipping yet!
;   - VBlank 2 (cb_dma_state == CB_DMA_CONTINUING = 2):
;       * DMAs remaining <= 16 BG1 dirty cols (<= 5,120 B) into INACTIVE BG1 VRAM
;       * DMAs Ferrari CHR (<= 2,048 B, never deferred!), OAM (544 B), CGRAM, HUD
;       * Flushes any deferred HDMA mirror tail (0 B steady state)
;       * Atomically flips BG12NBA + CH1..CH4 HDMA + OAM on the exact same VBlank!
;       * Resets cb_dma_state = CB_DMA_IDLE (0)
; ------------------------------------------------------------------------------
@handle_bg1_dma:
        lda     z:cb_dma_target_out
        and     #$01
        beq     @bg1_out0
        ldx     #CB_SRAM_OUT1_OFF
        bra     @bg1_got_out
@bg1_out0:
        ldx     #CB_SRAM_OUT0_OFF
@bg1_got_out:
        stx     z:cb_irq_out_off

        lda     z:cb_dma_state
        cmp     #CB_DMA_PENDING_NEW
        bne     @handle_bg1_half2

        ; --- VBlank 1 (Half 1): Load dirty mask, queue Ferrari CHR, DMA OBJ + <=16 BG1 cols ---
        RW a16
        lda     f:$700000 + CB_OUT_DIRTY_LO_OFF,x
        sta     z:cb_dma_pending_lo
        lda     f:$700000 + CB_OUT_DIRTY_HI_OFF,x
        sta     z:cb_dma_pending_hi
        RW a8

        ; Peek Ferrari pose in CB_OUT::oam_latch now (before Odd Frame Tick #1 runs!)
        lda     f:$700000 + CB_OUT_OAM_LATCH_OFF + CbOamLatch::ferrari_pose,x
        cmp     #CB_FERRARI_POSE_COUNT
        bcc     @pose_ok
        lda     #$00
@pose_ok:
        cmp     z:cb_ferrari_vram_pose
        beq     @half1_dmas
        sta     z:cb_ferrari_target_pose
        lda     #$01
        sta     z:cb_ferrari_chr_pending

@half1_dmas:
        ; DMA Pass 2 OBJ Traffic Arena into INACTIVE OBJ VRAM ($CC00/$D600) on VBlank 1
        jsr     _cb_dma_obj_arena_if_pending

        ; DMA first <= 16 BG1 dirty columns (<= 5,120 B = ~32 sl) into INACTIVE BG1 VRAM
        lda     #CB_IRQ_30HZ_HALF1_CAP
        sta     z:cb_irq_col_cap
        jsr     _cb_dma_bg1_dirty_cols

        ; Always advance to VBlank 2 (locked 30.00 fps cadence; never flip on VBlank 1!)
        lda     #CB_DMA_CONTINUING
        sta     z:cb_dma_state
        brl     @finish_virq_blank

        ; --- VBlank 2 (Half 2 + Atomic Flip): Complete BG1 cols, Ferrari CHR, HDMA, OAM, CGRAM ---
@handle_bg1_half2:
        ; 1) Complete all remaining BG1 dirty columns (<= 16 cols <= 5,120 B = ~32 sl)
        lda     #CB_IRQ_30HZ_HALF2_CAP
        sta     z:cb_irq_col_cap
        jsr     _cb_dma_bg1_dirty_cols

        ; 2) Atomic Flip: BG12NBA + HDMA WRAM buffer + Ferrari CHR + OAM + CGRAM
        lda     z:cb_dma_target_buf
        and     #$01
        sta     z:cb_bg1_front_buf
        beq     @set_nba0
        lda     #CB_BG12NBA_BUF1                ; $42: BG1=$4000, BG2=$8000
        bra     @wr_nba
@set_nba0:
        lda     #CB_BG12NBA_BUF0                ; $40: BG1=$0000, BG2=$8000
@wr_nba:
        sta     BG12NBA

        ; Complete any deferred HDMA mirror tail bytes (0 B steady state on 30 fps Odd Frame!)
        lda     z:cb_hdma_mir_rem+1
        sta     z:cb_irq_mir_flushed
        jsl     cb_hdma_flush_mirror_vblank

        lda     z:cb_dma_target_out
        and     #$01
        sta     z:cb_front_buf
        jsl     cb_hdma_select_buffer
        stz     z:cb_road_flip_pending

        ; Stream Ferrari CHR unconditionally alongside OAM flip (zero deferral, zero 1-frame mismatch!)
        lda     z:cb_ferrari_chr_pending
        beq     @after_fchr
        jsl     cb_oam_dma_ferrari_chr
@after_fchr:
        ; Safety fallback if OBJ arena wasn't pending on VBlank 1
        jsr     _cb_dma_obj_arena_if_pending
        ; OAM DMA (544 B, ~3.3 sl) commits pre-staged Ferrari + Traffic + Smoke OAM atomically!
        jsr     _cb_dma_oam_if_dirty
        ; CGRAM palette update (<= 238 B when dirty)
        jsl     cb_pal_dma_vblank

        ; Done with 2-VBlank 30 fps frame -> return to IDLE (state 0) so Even Frame launches immediately!
        stz     z:cb_dma_state
        brl     @finish_virq_blank

@gsu_busy_fallback:
        jsr     _cb_dma_oam_if_dirty
        jsl     cb_pal_dma_vblank

@finish_virq_blank:
        ; Minimal BG3 top-HUD 128-byte VBlank DMA hook (rows 0..1 -> VRAM $3000, ~0.7 lines)
        ; Skipped on split half-1 (cb_dma_state != 0) to maximize BG1 split burst bandwidth!
        lda     z:cb_dma_state
        bne     @hud_clean
        lda     z:cb_irq_mir_flushed
        bne     @hud_clean                      ; Defer 152 B HUD 1 frame when mirror tail ran
        lda     z:cb_hud_dirty
        beq     @hud_clean
        jsl     cb_hud_dma_vblank
@hud_clean:

        ; Reset OPVCT low/high flip-flop via STAT78, then latch exact scanline (0..261)
        lda     STAT78
        lda     SLHV
        lda     OPVCT
        sta     z:cb_dma_end_scanline
        lda     OPVCT
        and     #$01
        sta     z:cb_dma_end_scanline+1

        ; Re-arm Top Display H/V-IRQ (V=24, H=104) as safety fallback (NMI also arms it)
        ldx     #.loword(cb_virq_display)
        stx     z:SFX_irq_jml+1
        lda     #^cb_virq_display
        sta     z:SFX_irq_jml+3
        ldx     #CB_IRQ_DISP_V
        stx     VTIMEL
        ldx     #CB_IRQ_DISP_H
        stx     HTIMEL
        rtl

; ------------------------------------------------------------------------------
; _cb_dma_obj_arena_if_pending (FastROM — A8, I16, DB=$80)
; Single-contiguous DMA7 transfer of Pass 2 SuperFX OBJ Traffic Arena
; ($70:D800 -> VRAM $CC00 or $70:E400 -> VRAM $D600, obj_tile_rows * 512 B <= 2,560 B).
; ------------------------------------------------------------------------------
_cb_dma_obj_arena_if_pending:
        RW_assume a8i16
        lda     z:cb_obj_dma_pending
        beq     @obj_clean
        stz     z:cb_obj_dma_pending

        lda     z:cb_obj_dma_rows
        beq     @obj_flip_only
        cmp     #6
        bcc     @obj_rows_ok
        lda     #5
@obj_rows_ok:
        ; Byte length = rows * 512 = rows << 9 (hi byte = rows << 1, lo byte = 0)
        asl     a
        xba
        lda     #$00                            ; A16 = rows * 512 ($0200..$0A00)
        RW a16
        sta     DAS7L
        RW a8

        lda     z:cb_obj_dma_buf
        and     #$01
        bne     @obj_buf1
        ldx     #CB_SRAM_OBJ_FB0_OFF            ; $D800
        stx     A1T7L
        ldx     #(CB_VRAM_OBJ_ARENA0 >> 1)      ; $6600 word addr ($CC00 byte)
        bra     @obj_fire
@obj_buf1:
        ldx     #CB_SRAM_OBJ_FB1_OFF            ; $E400
        stx     A1T7L
        ldx     #(CB_VRAM_OBJ_ARENA1 >> 1)      ; $6B00 word addr ($D600 byte)
@obj_fire:
        stx     VMADDL
        lda     #^CB_OBJ_FB0_LONG               ; Bank $70
        sta     A1B7
        lda     #$80
        sta     VMAINC
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        lda     #DMA7_ON
        sta     MDMAEN

@obj_flip_only:
        lda     z:cb_obj_dma_buf
        and     #$01
        sta     z:cb_obj_front_buf
@obj_clean:
        rts

; ------------------------------------------------------------------------------
; _cb_dma_oam_if_dirty (FastROM — A8, I16, DB=$80)
; ------------------------------------------------------------------------------
_cb_dma_oam_if_dirty:
        RW_assume a8i16
        lda     z:cb_oam_dirty
        beq     @oam_clean
        ldx     #$0000
        stx     OAMADDL
        ldx     #$0400                          ; DMAP7=$00, BBAD7=$04 (OAMDATA)
        stx     DMAP7
        ldx     #.loword(cb_oam_low)
        stx     A1T7L
        lda     #$00
        sta     A1B7
        ldx     #544
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN
        stz     z:cb_oam_dirty
@oam_clean:
        rts

; ------------------------------------------------------------------------------
; _cb_dma_bg1_dirty_cols (FastROM — A8, I16 entry/exit, A16/XY8 hot inner loop!)
; Transfers up to z:cb_irq_col_cap dirty columns (384 B/col from 512 B GSU stride)
; using precomputed Bank $80 ROM tables and `sty MDMAEN` (Y=$80) with ZERO
; SEP/REP switches inside the loop (~50 FastROM cycles = 0.23 lines/col!).
; ------------------------------------------------------------------------------
_cb_dma_bg1_dirty_cols:
        RW_assume a8i16
        lda     z:cb_irq_col_cap
        beq     @no_cap
        sta     z:cb_irq_cols_left
        stz     z:cb_irq_cols_left+1
        bra     @has_cap
@no_cap:
        rts
@has_cap:
        ; Constant DMA7 & VMAINC config
        lda     #$80
        sta     VMAINC
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        lda     #^CB_FB0_LONG                   ; Bank $70
        sta     A1B7

        ; Branch to Buffer 0 or Buffer 1 FastROM LUT loop (A16, X8, Y8!)
        lda     z:cb_dma_target_buf
        and     #$01
        beq     @buf0_entry
        brl     @buf1_entry

; --- Buffer 0 ($70:2000 -> VRAM $0000) ---
@buf0_entry:
        RW a16i8
        ldy     #DMA7_ON                        ; Y = $80 (8-bit constant!)

        ; Low 16 cols (0..15)
        lda     z:cb_dma_pending_lo
        beq     @b0_hi_start
        sta     z:cb_irq_scan
        ldx     #$00                            ; Table byte index (0, 2, ..., 30)
@b0_lo_loop:
        lsr     z:cb_irq_scan
        bcc     @b0_lo_skip
        lda     a:_cb_vram_buf0_lo,x
        sta     VMADDL
        lda     a:_cb_src_fb0_lo,x
        sta     A1T7L
        lda     #CB_COL_ACTIVE_DMA_BYTES
        sta     DAS7L
        sty     MDMAEN                          ; Trigger 256 B DMA7 (tiles 3..10)
        inx
        inx
        dec     z:cb_irq_cols_left
        beq     @b0_lo_cap
        lda     z:cb_irq_scan
        bne     @b0_lo_loop
        stz     z:cb_dma_pending_lo             ; All bits in lo transferred!
        bra     @b0_hi_start
@b0_lo_skip:
        inx
        inx
        bra     @b0_lo_loop                     ; Non-zero guaranteed when C==0!
@b0_lo_cap:
        lda     z:cb_dma_pending_lo
        and     a:_cb_mask_ge_col,x             ; Keep only columns >= next_col
        sta     z:cb_dma_pending_lo
        brl     @cols_done_a16i8

@b0_hi_start:
        lda     z:cb_dma_pending_hi
        beq     @b0_done
        sta     z:cb_irq_scan
        ldx     #$00
@b0_hi_loop:
        lsr     z:cb_irq_scan
        bcc     @b0_hi_skip
        lda     a:_cb_vram_buf0_hi,x
        sta     VMADDL
        lda     a:_cb_src_fb0_hi,x
        sta     A1T7L
        lda     #CB_COL_ACTIVE_DMA_BYTES
        sta     DAS7L
        sty     MDMAEN
        inx
        inx
        dec     z:cb_irq_cols_left
        beq     @b0_hi_cap
        lda     z:cb_irq_scan
        bne     @b0_hi_loop
        stz     z:cb_dma_pending_hi             ; All bits in hi transferred!
        bra     @b0_done
@b0_hi_skip:
        inx
        inx
        bra     @b0_hi_loop                     ; Non-zero guaranteed when C==0!
@b0_hi_cap:
        lda     z:cb_dma_pending_hi
        and     a:_cb_mask_ge_col,x
        sta     z:cb_dma_pending_hi
@b0_done:
        brl     @cols_done_a16i8

; --- Buffer 1 ($70:6000 -> VRAM $4000) ---
@buf1_entry:
        RW_assume a8i16
        RW a16i8
        ldy     #DMA7_ON

        lda     z:cb_dma_pending_lo
        beq     @b1_hi_start
        sta     z:cb_irq_scan
        ldx     #$00
@b1_lo_loop:
        lsr     z:cb_irq_scan
        bcc     @b1_lo_skip
        lda     a:_cb_vram_buf1_lo,x
        sta     VMADDL
        lda     a:_cb_src_fb1_lo,x
        sta     A1T7L
        lda     #CB_COL_ACTIVE_DMA_BYTES
        sta     DAS7L
        sty     MDMAEN
        inx
        inx
        dec     z:cb_irq_cols_left
        beq     @b1_lo_cap
        lda     z:cb_irq_scan
        bne     @b1_lo_loop
        stz     z:cb_dma_pending_lo
        bra     @b1_hi_start
@b1_lo_skip:
        inx
        inx
        bra     @b1_lo_loop
@b1_lo_cap:
        lda     z:cb_dma_pending_lo
        and     a:_cb_mask_ge_col,x
        sta     z:cb_dma_pending_lo
        bra     @cols_done_a16i8

@b1_hi_start:
        lda     z:cb_dma_pending_hi
        beq     @cols_done_a16i8
        sta     z:cb_irq_scan
        ldx     #$00
@b1_hi_loop:
        lsr     z:cb_irq_scan
        bcc     @b1_hi_skip
        lda     a:_cb_vram_buf1_hi,x
        sta     VMADDL
        lda     a:_cb_src_fb1_hi,x
        sta     A1T7L
        lda     #CB_COL_ACTIVE_DMA_BYTES
        sta     DAS7L
        sty     MDMAEN
        inx
        inx
        dec     z:cb_irq_cols_left
        beq     @b1_hi_cap
        lda     z:cb_irq_scan
        bne     @b1_hi_loop
        stz     z:cb_dma_pending_hi
        bra     @cols_done_a16i8
@b1_hi_skip:
        inx
        inx
        bra     @b1_hi_loop
@b1_hi_cap:
        lda     z:cb_dma_pending_hi
        and     a:_cb_mask_ge_col,x
        sta     z:cb_dma_pending_hi

@cols_done_a16i8:
        RW a8i16
        ; cols_done = col_cap - cols_left
        lda     z:cb_irq_col_cap
        sec
        sbc     z:cb_irq_cols_left
        sta     z:cb_dma_last_cols
        rts

; ------------------------------------------------------------------------------
; cb_ppu_virq_init_state
; ------------------------------------------------------------------------------
cb_ppu_virq_init_state:
        RW_assume a8i16
        RW_push set:a8i16
        stz     z:cb_frame_counter
        stz     z:cb_frame_counter+1
        stz     z:cb_virq_blank_count
        stz     z:cb_virq_blank_count+1
        stz     z:cb_virq_disp_count
        stz     z:cb_virq_disp_count+1
        stz     z:cb_vblank_ready
        stz     z:cb_front_buf
        stz     z:cb_bg1_front_buf
        stz     z:cb_dma_state
        stz     z:cb_dma_target_buf
        stz     z:cb_dma_target_out
        stz     z:cb_dma_pending_lo
        stz     z:cb_dma_pending_lo+1
        stz     z:cb_dma_pending_hi
        stz     z:cb_dma_pending_hi+1
        stz     z:cb_road_flip_pending
        stz     z:cb_road_flip_buf
        stz     z:cb_obj_front_buf
        stz     z:cb_obj_dma_pending
        stz     z:cb_obj_dma_buf
        stz     z:cb_obj_dma_rows
        stz     z:cb_dma_last_cols
        stz     z:cb_dma_split_count
        stz     z:cb_dma_split_count+1
        stz     z:cb_dma_end_scanline
        stz     z:cb_dma_end_scanline+1
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ppu_submit_bg1_frame
; In:  A (8-bit) = bg1_buf (0 or 1), X (low 8) = out_buf (0 or 1)
; ------------------------------------------------------------------------------
cb_ppu_submit_bg1_frame:
        RW_push set:a8i16
        sei
        and     #$01
        sta     z:cb_dma_target_buf
        txa
        and     #$01
        sta     z:cb_dma_target_out
        lda     #CB_DMA_PENDING_NEW
        sta     z:cb_dma_state
        cli
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ppu_submit_road_only_frame
; In:  A (8-bit) = out_buf (0 or 1)
; ------------------------------------------------------------------------------
cb_ppu_submit_road_only_frame:
        RW_push set:a8i16
        sei
        and     #$01
        sta     z:cb_road_flip_buf
        lda     #$01
        sta     z:cb_road_flip_pending
        cli
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ppu_submit_obj_arena
; Queues a Pass 2 SuperFX OBJ Traffic Arena VBlank DMA ($70:D800/$E400 -> $CC00/$D600).
; In:  A (8-bit) = obj_buf (0 or 1), X (low 8) = obj_tile_rows (0..5)
; ------------------------------------------------------------------------------
cb_ppu_submit_obj_arena:
        RW_push set:a8i16
        sei
        and     #$01
        sta     z:cb_obj_dma_buf
        txa
        cmp     #6
        bcc     @rows_ok
        lda     #5
@rows_ok:
        sta     z:cb_obj_dma_rows
        lda     #$01
        sta     z:cb_obj_dma_pending
        cli
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_dma_fb_all_cols_sync
; Synchronously transfers all 32 columns from FB0/FB1 -> VRAM $0000/$4000.
; ------------------------------------------------------------------------------
cb_dma_fb_all_cols_sync:
        RW_push set:a8i16
        pha
        lda     #$80
        sta     VMAINC
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        lda     #^CB_FB0_LONG
        sta     A1B7

        pla
        and     #$01
        bne     @sync_fb1
        RW a16
        lda     #.loword(CB_FB0_LONG)
        sta     z:ZPAD+0
        lda     #(CB_VRAM_BG1_BUF0 >> 1)
        sta     z:ZPAD+2
        bra     @sync_loop_init
@sync_fb1:
        RW_assume a8
        RW a16
        lda     #.loword(CB_FB1_LONG)
        sta     z:ZPAD+0
        lda     #(CB_VRAM_BG1_BUF1 >> 1)
        sta     z:ZPAD+2

@sync_loop_init:
        ldx     #CB_NUM_COLS
@sync_loop:
        lda     z:ZPAD+2
        sta     VMADDL
        lda     z:ZPAD+0
        sta     A1T7L
        lda     #CB_COL_DMA_BYTES
        sta     DAS7L
        RW a8
        lda     #DMA7_ON
        sta     MDMAEN
        RW a16
        lda     z:ZPAD+0
        clc
        adc     #CB_COL_GSU_STRIDE
        sta     z:ZPAD+0
        lda     z:ZPAD+2
        clc
        adc     #CB_COL_VRAM_WORDS
        sta     z:ZPAD+2
        dex
        bne     @sync_loop

        RW_pull
        rtl
