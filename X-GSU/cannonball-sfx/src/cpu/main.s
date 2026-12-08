; ==============================================================================
; main.s — CannonBall (OutRun Rev B) 65816 PPU Boot & 60 Hz Dual-Road Harness
;
; Integrates the modular Swarm 1 PPU driver (src/cpu/ppu/):
;   1. 4 MB FX3 Mode $30 (ROM_CHIPSET = $18, 128 KB battery SRAM $70-$71)
;   2. Mandatory MSU-1 ("S-MSU1" + Track 1) boot gate + Track 1 looped playback
;   3. Hardware-aligned 64 KB VRAM + static column-major BG1 + BG2 Sky/Road 0 +
;      BG3 HUD/Road 1 + OBJ Ferrari/Smoke/HUD
;   4. 5-Channel HDMA (CH0 BG1 2x1 Mosaic, CH1 BG2, CH2 BG3, CH3 CGRAM[0],
;      CH4 Window 1 inner-curb merge mask) + Static Window 2 (X=254..255 clip)
;   5. V=209 / V=16 V-IRQ forced-blank + single-VBlank dirty-column DMA
;      (<= 24 cols steady / <= 20 cols on Ferrari CHR stream, 2-frame >24 split)
;      synchronized with BG12NBA flip & cb_latch_ferrari_oam (OAM Priority 2)
;   6. Stage-fork RGB555 palette cross-fader (cb_ppu_palette.s)
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"
.include "cb_hud.i"
.include "ppu/cb_ppu_defs.i"

.export cb_hud_show_msu_required

.import __VBLANK_LOAD__, __VBLANK_RUN__, __VBLANK_SIZE__
.import __MAIN_LOOP_LOAD__, __MAIN_LOOP_RUN__, __MAIN_LOOP_SIZE__
.import cb_gsu_entry

; ==============================================================================
; Locked Bank $70 / $71 SRAM Segment Reservations (Linker Enforces Non-Overlap)
; ==============================================================================
.segment "CB_DESC"
cb_scene_desc:
.export cb_scene_desc
        .res .sizeof(CannonballSceneDesc)

.segment "CB_OUT"
cb_out0:
.export cb_out0
        .res CB_SRAM_OUT_STRIDE
cb_out1:
.export cb_out1
        .res CB_SRAM_OUT_STRIDE
cb_clip_y:
.export cb_clip_y
        .res CB_SCREEN_H

.segment "CB_FB0"
cb_fb0:
.export cb_fb0
        .res $4000

.segment "CB_FB1"
cb_fb1:
.export cb_fb1
        .res $4000

.segment "CB_OTRAM"
cb_ot_head:
.export cb_ot_head
        .res (CB_OT_BUCKETS * 2)
cb_render_queue:
.export cb_render_queue
        .res (CB_MAX_SPRITES * .sizeof(CbSpriteCmd))

.segment "CB_HISCORE"
cb_hiscore_sram:
.export cb_hiscore_sram
        .res 128

; ==============================================================================
; ZEROPAGE Demo Harness State
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_lmult_result:        .res 2          ; Echo of GSU cb_lmult diagnostic ($0780)
cb_demo_tick:           .res 2          ; 60 Hz animation tick counter
cb_demo_road_pos:       .res 2          ; Scrolling road phase
cb_demo_sky_h:          .res 2          ; Skybox parallax scroll
cb_demo_road_w:         .res 2          ; Current road_width (0..$140)
cb_demo_road_ctrl:      .res 2          ; Current CB_ROAD_*
cb_demo_curve:          .res 2          ; Signed curve strength (-24..+24)
cb_demo_car_x:          .res 2          ; Signed car X offset
cb_demo_ferrari_x:      .res 2          ; Ferrari screen X
cb_demo_ferrari_pose:   .res 2          ; Ferrari pose (0..2)
cb_demo_ferrari_flags:  .res 2          ; Ferrari flags (bit0=HFLIP, bit1=brake, bit2=vis)
cb_demo_bg1_prev_col:   .res 2          ; Per-buffer (FB0/FB1) previous foreground pole col
cb_demo_bg1_cur_col:    .res 1          ; Current animated foreground pole column (0..31)
cb_demo_bg1_dirty_lo:   .res 2          ; Dirty mask cols 0..15 for current back FB
cb_demo_bg1_dirty_hi:   .res 2          ; Dirty mask cols 16..31 for current back FB
cb_demo_back_out:       .res 1          ; Target CB_OUT buffer (0 or 1)
cb_demo_back_bg1:       .res 1          ; Target BG1 FB buffer (0 or 1)
cb_demo_tmp:            .res 2
cb_demo_tmp2:           .res 2
cb_msu_status_snap:     .res 1          ; Snapshot of MSU_STATUS after Track 1 start
.export cb_lmult_result, cb_demo_tick, cb_demo_road_w, cb_demo_road_ctrl, cb_msu_status_snap

; ==============================================================================
; RODATA: Top HUD Strings & Smooth S-Curve / Animation Tables
; ==============================================================================
.segment "RODATA"

cb_str_hud_row0:        .asciiz "TIME 80   SCORE 0012400  STAGE 1"
cb_str_hud_row1:        .asciiz "CANNONBALL FX3   60HZ DUAL-ROAD"

; 64-entry signed curve table (-20..+20) for smooth sweeping OutRun S-curves
cb_demo_curve_tbl:
        .byte   0,   2,   4,   6,   8,  10,  12,  14
        .byte  16,  17,  18,  19,  20,  20,  20,  19
        .byte  18,  17,  16,  14,  12,  10,   8,   6
        .byte   4,   2,   0, <(-2), <(-4), <(-6), <(-8), <(-10)
        .byte <(-12), <(-14), <(-16), <(-17), <(-18), <(-19), <(-20), <(-20)
        .byte <(-20), <(-19), <(-18), <(-17), <(-16), <(-14), <(-12), <(-10)
        .byte <(-8), <(-6), <(-4), <(-2),   0,   1,   2,   3
        .byte   4,   4,   3,   2,   1,   0, <(-1), <(-1)

; ==============================================================================
; MAIN_LOOP Segment (Copied to HIRAM $7E:2000 at Boot)
; ==============================================================================
.segment "MAIN_LOOP"

cb_main_loop:
        RW_forced a8i16
        dbank   $80
@wait_frame:
        lda     z:cb_vblank_ready
        bne     @do_frame
        wai
        bra     @wait_frame

@do_frame:
        stz     z:cb_vblank_ready
        jsl     cb_demo_step_60hz
        bra     cb_main_loop

; ==============================================================================
; CODE Segment (ROM0 $80:8000): Boot, MSU-1 Gate, Init & 60 Hz Demo Harness
; ==============================================================================
.segment "CODE"

Main:
        RW_forced a8i16
        dbank   $80

        ; Keep screen in forced blank during initialization
        lda     #inidisp(OFF, DISP_BRIGHTNESS_MIN)
        sta     z:SFX_inidisp
        sta     INIDISP

        ; Copy VBLANK (NMI + V-IRQs) into LORAM and MAIN_LOOP into HIRAM
        memcpy  __VBLANK_RUN__, __VBLANK_LOAD__, __VBLANK_SIZE__
        memcpy  __MAIN_LOOP_RUN__, __MAIN_LOOP_LOAD__, __MAIN_LOOP_SIZE__

        ; Initialize BG3 font ($7000 -> tiles $100..$15F) and Pal 6..7 (CGRAM 24..31)
        jsr     cb_hud_init_vram

        ; ----------------------------------------------------------------------
        ; 1. Mandatory MSU-1 ("S-MSU1" + Track 1) Boot Gate
        ;    Halts on BG3 "MSU-1 REQUIRED" alert screen if .msu / Track 1 absent!
        ; ----------------------------------------------------------------------
        jsl     cb_msu1_boot_gate

        ; ----------------------------------------------------------------------
        ; 2. Verify FX3 GSU Execution & Standalone MERGE-free cb_lmult ($0780)
        ; ----------------------------------------------------------------------
        jsr     cb_verify_gsu_lmult

        ; ----------------------------------------------------------------------
        ; 3. Full Hardware-Aligned 64 KB VRAM, Dual-Road, OAM & 5-Ch HDMA Init
        ; ----------------------------------------------------------------------
        lda     #$00                            ; Stage 0 (Coconut Beach)
        jsl     cb_ppu_init_all

        ; Write BG3 Priority-1 Top HUD strings into rows 0..1 (preserves Road 1 rows 3..30!)
        ldx     #.loword(cb_str_hud_row0)
        ldy     #(0 * 32 + 0)
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ldx     #.loword(cb_str_hud_row1)
        ldy     #(1 * 32 + 0)
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ; Build Priority-3 Bottom HUD tachometer gauge (Slots 48..55)
        lda     #6
        jsl     cb_oam_build_hud_gauges

        ; ----------------------------------------------------------------------
        ; 4. Start MSU-1 Track 1 Looped Playback (Magical Sound Shower)
        ; ----------------------------------------------------------------------
        lda     #$D0                            ; Comfortable music volume
        jsl     cb_msu1_set_volume
        ldx     #$0001                          ; Track 1
        lda     #$03                            ; Play + Repeat Loop
        jsl     cb_msu1_play_track
        lda     MSU_STATUS
        sta     z:cb_msu_status_snap

        ; ----------------------------------------------------------------------
        ; 5. Build Initial BG1 2x1 Mosaic Roadside Overlay + Frame 0 Dual-Road
        ; ----------------------------------------------------------------------
        jsr     cb_demo_init_state
        jsr     cb_demo_init_bg1_buffers

        ; Populate Frame 0 HDMA & Ferrari OAM into CB_OUT0 and sync to hardware
        jsl     cb_demo_step_60hz
        ; Immediately mirror/latch Frame 0 so scanline 17 opens directly on live scene
        lda     z:cb_demo_back_out
        jsl     cb_hdma_select_buffer
        lda     z:cb_demo_back_out
        beq     @init_latch0
        ldx     #CB_SRAM_OUT1_OFF
        bra     @do_init_latch
@init_latch0:
        ldx     #CB_SRAM_OUT0_OFF
@do_init_latch:
        jsl     cb_latch_ferrari_oam
        OAM_memcpy cb_oam_low
        stz     z:cb_oam_dirty
        stz     z:cb_dma_state
        stz     z:cb_road_flip_pending

        ; ----------------------------------------------------------------------
        ; 6. Arm 5-Channel HDMA ($1F) + V=16 / V=209 V-IRQs & Enter 60 Hz Loop
        ; ----------------------------------------------------------------------
        jsl     cb_ppu_enable_display
        jml     cb_main_loop

; ------------------------------------------------------------------------------
; cb_verify_gsu_lmult
; Runs Phase 0 GSU entry once to confirm FX3 execution and cb_lmult ($0780),
; then clears GSU_SCMR = $00 (RAN/RON = 0) before returning to 65816 PPU init.
; ------------------------------------------------------------------------------
cb_verify_gsu_lmult:
        RW_push set:a8i16
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        RW a16
        lda     #CB_CMD_TEST_GRID
        sta     f:CB_DESC_LONG + CannonballSceneDesc::cmd
        lda     #$0000
        sta     f:CB_DESC_LONG + CannonballSceneDesc::flags
        lda     #$0001
        sta     f:CB_DESC_LONG + CannonballSceneDesc::frame_id
        lda     #$0000
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf

        RW a8
        lda     #CB_GSU_PBR
        sta     GSU_PBR
        lda     #CB_GSU_ROMBR_LUT
        sta     GSU_ROMBR
        lda     #CB_GSU_SCBR_FB0
        sta     GSU_SCBR
        lda     #CB_GSU_CFGR
        sta     GSU_CFGR
        lda     #CB_GSU_CLSR
        sta     GSU_CLSR
        lda     #CB_GSU_SCMR_RUN
        sta     GSU_SCMR

        RW a16
        lda     #.loword(cb_gsu_entry)
        sta     GSU_R15
        RW a8
@wait_gsu:
        lda     GSU_SFR
        and     #$20
        bne     @wait_gsu

        ; Mandatory Mesen CE / FX3 bus rule: clear GSU_SCMR = $00 before $70 read!
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        RW a16
        lda     f:CB_OUT0_LONG + CB_OUT_HORIZON_Y_OFF
        sta     z:cb_lmult_result
        RW a8
        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_demo_init_state
; Initializes 60 Hz dual-road animation state.
; ------------------------------------------------------------------------------
cb_demo_init_state:
        RW_push set:a8i16
        RW a16
        stz     z:cb_demo_tick
        stz     z:cb_demo_road_pos
        stz     z:cb_demo_sky_h
        lda     #$00C0                          ; Start entering 6-lane merge!
        sta     z:cb_demo_road_w
        lda     #CB_ROAD_BOTH_P0
        sta     z:cb_demo_road_ctrl
        stz     z:cb_demo_curve
        stz     z:cb_demo_car_x
        lda     #128
        sta     z:cb_demo_ferrari_x
        stz     z:cb_demo_ferrari_pose
        lda     #$0004                          ; Visible, no HFLIP, no brake
        sta     z:cb_demo_ferrari_flags
        RW a8
        lda     #18
        sta     z:cb_demo_bg1_prev_col+0
        sta     z:cb_demo_bg1_prev_col+1
        sta     z:cb_demo_bg1_cur_col
        RW_pull
        rts

; ------------------------------------------------------------------------------
; _cb_clear_fb_sram (internal helper — A8, I16)
; Zeroes all 16 KB of CB_FB0 ($70:2000) or CB_FB1 ($70:6000) in FX3 SRAM.
; In: A (8-bit) = buf_idx (0 or 1). Precondition: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_clear_fb_sram:
        RW_push set:a8i16
        phb
        and     #$01
        bne     @clr_fb1
        ldx     #.loword(CB_FB0_LONG)
        bra     @clr_go
@clr_fb1:
        ldx     #.loword(CB_FB1_LONG)
@clr_go:
        lda     #$70
        pha
        plb
        RW a16
        ldy     #$2000                          ; 8192 words = 16 KB
        lda     #$0000
@clr_loop:
        sta     a:$0000,x
        inx
        inx
        dey
        bne     @clr_loop
        plb
        RW_pull
        rts

; ------------------------------------------------------------------------------
; _cb_fill_col_4bpp_tile (internal helper — A8, I16)
; Fills one 8x8 4bpp tile (32 B) in Bank $70 FB column with a solid color (0..15)
; OR a crisp 2x1 interleaved stripe (even rows color_e, odd rows color_o).
; In:  X = Bank $70 byte address of tile (col_base + tile_y * 32)
;      A (8-bit) = 4bpp color (0..15) for full 8x8 tile
;      Y (low 8) = horizontal pixel bitmask ($FF = all 8 px, $03 = rightmost 2 px)
; Precondition: DB = $70, GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_fill_col_4bpp_tile:
        RW_push set:a8i16
        sta     z:cb_demo_tmp                   ; color (0..15)
        tya
        sta     z:cb_demo_tmp+1                 ; pixel mask

        ; Compute bp0, bp1, bp2, bp3 mask bytes once
        stz     z:cb_demo_tmp2                  ; bp0
        stz     z:cb_demo_tmp2+1                ; bp1
        lda     z:cb_demo_tmp
        bit     #$01
        beq     @nb0
        lda     z:cb_demo_tmp+1
        sta     z:cb_demo_tmp2
@nb0:
        lda     z:cb_demo_tmp
        bit     #$02
        beq     @nb1
        lda     z:cb_demo_tmp+1
        sta     z:cb_demo_tmp2+1
@nb1:
        RW a16
        lda     z:cb_demo_tmp2                  ; lo=bp0, hi=bp1
        .repeat 8, r_i
            sta a:$0000 + (r_i * 2),x
        .endrepeat
        RW a8

        stz     z:cb_demo_tmp2                  ; bp2
        stz     z:cb_demo_tmp2+1                ; bp3
        lda     z:cb_demo_tmp
        bit     #$04
        beq     @nb2
        lda     z:cb_demo_tmp+1
        sta     z:cb_demo_tmp2
@nb2:
        lda     z:cb_demo_tmp
        bit     #$08
        beq     @nb3
        lda     z:cb_demo_tmp+1
        sta     z:cb_demo_tmp2+1
@nb3:
        RW a16
        lda     z:cb_demo_tmp2                  ; lo=bp2, hi=bp3
        .repeat 8, r_i
            sta a:$0010 + (r_i * 2),x
        .endrepeat
        txa
        clc
        adc     #32
        tax
        RW a8

        RW_pull
        rts

; ------------------------------------------------------------------------------
; _cb_draw_bg1_static_scenery (internal helper — A8, I16)
; Draws transparent-background OutRun BG1 2x1 Mosaic foreground elements into
; CB_FB0 ($70:2000) or CB_FB1 ($70:6000):
;   - Left roadside palm tree silhouette (cols 1..3, tile rows 3..10: green fronds
;     + warm brown trunk)
;   - Right roadside palm tree + OutRun billboard (cols 27..29, tile rows 3..10)
;   - Rightmost 2-px BRIGHT RED safety margin (col 31, mask $03 -> X=254..255,
;     tile rows 2..11): clipped invisibly by Static Window 2 (WH2=0, WH3=253)!
; In: A (8-bit) = buf_idx (0 or 1). Precondition: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_draw_bg1_static_scenery:
        RW_push set:a8i16
        phb
        and     #$01
        bne     @sc_fb1
        RW a16
        lda     #.loword(CB_FB0_LONG)
        bra     @sc_got
@sc_fb1:
        RW_assume a8
        RW a16
        lda     #.loword(CB_FB1_LONG)
@sc_got:
        pha                                     ; fb_base on stack (1,s)
        RW a8
        lda     #$70
        pha
        plb                                     ; DB = $70

        ; --- Left Palm Tree: Trunk in col 2 (tiles 5..10, color 5 trunk brown) ---
        RW a16
        lda     1,s
        clc
        adc     #(2 * CB_COL_GSU_STRIDE + 5 * 32)
        tax
        RW a8
        ldy     #$003C                          ; Center 4 px of col 2
        lda     #$05                            ; Trunk brown
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile          ; Tile 6 (X auto-advanced +32!)
        jsr     _cb_fill_col_4bpp_tile          ; Tile 7
        jsr     _cb_fill_col_4bpp_tile          ; Tile 8
        jsr     _cb_fill_col_4bpp_tile          ; Tile 9
        jsr     _cb_fill_col_4bpp_tile          ; Tile 10

        ; Left Palm Fronds: col 1 (tiles 3..4), col 2 (tiles 3..4), col 3 (tiles 3..4)
        RW a16
        lda     1,s
        clc
        adc     #(1 * CB_COL_GSU_STRIDE + 3 * 32)
        tax
        RW a8
        ldy     #$003F
        lda     #$03                            ; Bright palm green
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FC
        lda     #$02                            ; Mid palm green
        jsr     _cb_fill_col_4bpp_tile

        RW a16
        lda     1,s
        clc
        adc     #(2 * CB_COL_GSU_STRIDE + 3 * 32)
        tax
        RW a8
        ldy     #$00FF
        lda     #$03
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FF
        lda     #$02
        jsr     _cb_fill_col_4bpp_tile

        RW a16
        lda     1,s
        clc
        adc     #(3 * CB_COL_GSU_STRIDE + 3 * 32)
        tax
        RW a8
        ldy     #$00FC
        lda     #$03
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$003F
        lda     #$02
        jsr     _cb_fill_col_4bpp_tile

        ; --- Right OutRun Billboard (cols 27..29, tiles 4..6 blue/white sign + post) ---
        RW a16
        lda     1,s
        clc
        adc     #(27 * CB_COL_GSU_STRIDE + 4 * 32)
        tax
        RW a8
        ldy     #$00FF
        lda     #$08                            ; Sign blue
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FF
        lda     #$0F                            ; White stripe
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FF
        lda     #$08
        jsr     _cb_fill_col_4bpp_tile

        RW a16
        lda     1,s
        clc
        adc     #(28 * CB_COL_GSU_STRIDE + 4 * 32)
        tax
        RW a8
        ldy     #$00FF
        lda     #$08
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FF
        lda     #$0E                            ; Gold center
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FF
        lda     #$08
        jsr     _cb_fill_col_4bpp_tile
        ; Signpost legs down to ground (tiles 7..10)
        ldy     #$003C
        lda     #$0C                            ; Metallic gray post
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile

        RW a16
        lda     1,s
        clc
        adc     #(29 * CB_COL_GSU_STRIDE + 4 * 32)
        tax
        RW a8
        ldy     #$00FF
        lda     #$08
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FF
        lda     #$0F
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$00FF
        lda     #$08
        jsr     _cb_fill_col_4bpp_tile

        ; --- Rightmost 2-px Safety Margin (col 31, mask $03 = X=254..255, color 4 RED) ---
        ; Static Window 2 (WH2=0, WH3=253 inverted on BG1) MUST clip this bright red bar!
        RW a16
        lda     1,s
        clc
        adc     #(31 * CB_COL_GSU_STRIDE + 2 * 32)
        tax
        RW a8
        ldy     #$0003                          ; Pixels 6..7 (logical lx=127 -> X=254..255)
        lda     #$04                            ; Bright RED (must NOT appear on screen!)
        jsr     _cb_fill_col_4bpp_tile          ; Tile 2
        jsr     _cb_fill_col_4bpp_tile          ; Tile 3
        jsr     _cb_fill_col_4bpp_tile          ; Tile 4
        jsr     _cb_fill_col_4bpp_tile          ; Tile 5
        jsr     _cb_fill_col_4bpp_tile          ; Tile 6
        jsr     _cb_fill_col_4bpp_tile          ; Tile 7
        jsr     _cb_fill_col_4bpp_tile          ; Tile 8
        jsr     _cb_fill_col_4bpp_tile          ; Tile 9
        jsr     _cb_fill_col_4bpp_tile          ; Tile 10
        jsr     _cb_fill_col_4bpp_tile          ; Tile 11

        plb
        RW a16
        pla                                     ; Pop fb_base
        RW_pull
        rts

; ------------------------------------------------------------------------------
; _cb_draw_bg1_foreground_pillar (internal helper — A8, I16)
; Draws (or erases) a crisp 1-column BG1 Priority-1 foreground checkered
; finish/milepost banner at column `col` (tiles 5..11 -> screen Y=80..191) to
; visibly demonstrate OAM Priority 2 Ferrari passing UNDER BG1 Priority 1 AND
; to exercise live per-frame dirty-column DMA + BG12NBA double-buffer flipping!
; In:  A (8-bit) = buf_idx (0 or 1), X (low 8) = col (0..30), Y (low 8) = 1 draw / 0 erase
; ------------------------------------------------------------------------------
_cb_draw_bg1_foreground_pillar:
        RW_push set:a8i16
        phb
        sty     z:cb_demo_tmp                   ; draw_flag
        pha                                     ; buf_idx on stack
        txa
        and     #$1F
        RW a16
        and     #$001F
        ; col * 512 = (col << 9)
        xba                                     ; col << 8
        asl     a                               ; col << 9
        sta     z:cb_demo_tmp2
        RW a8
        pla                                     ; buf_idx
        and     #$01
        bne     @pil_fb1
        RW a16
        lda     #.loword(CB_FB0_LONG)
        bra     @pil_add
@pil_fb1:
        RW_assume a8
        RW a16
        lda     #.loword(CB_FB1_LONG)
@pil_add:
        clc
        adc     z:cb_demo_tmp2
        adc     #(6 * 32)                       ; Start at tile row 6 (screen Y = 96..191)
        tax
        RW a8
        lda     #$70
        pha
        plb                                     ; DB = $70

        lda     z:cb_demo_tmp
        beq     @erase_pil

        ; Draw bright yellow/white/blue OutRun foreground marker pole (tiles 6..11)
        ldy     #$00FF
        lda     #$0E                            ; Bright yellow header cap (tile 6)
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$003C
        lda     #$0F                            ; Crisp white shaft (tile 7)
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$003C
        lda     #$09                            ; Sky-blue stripe (tile 8)
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$003C
        lda     #$0F                            ; White stripe (tile 9 — overlaps Ferrari right edge!)
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$003C
        lda     #$0E                            ; Yellow stripe (tile 10 — overlaps Ferrari right edge!)
        jsr     _cb_fill_col_4bpp_tile
        ldy     #$003C
        lda     #$0F                            ; White base (tile 11)
        jsr     _cb_fill_col_4bpp_tile
        bra     @pil_done

@erase_pil:
        ldy     #$00FF
        lda     #$00                            ; Transparent erase (tiles 6..11)
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile
        jsr     _cb_fill_col_4bpp_tile

@pil_done:
        plb
        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_demo_init_bg1_buffers
; Initializes both CB_FB0 and CB_FB1 with transparent backgrounds + roadside
; palm/billboard scenery + Window 2 red margin strip, and DMAs both to VRAM.
; Preconditions: Forced blank (INIDISP = $80), GSU_SCMR = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_demo_init_bg1_buffers:
        RW_push set:a8i16
        lda     #$00
        jsr     _cb_clear_fb_sram
        lda     #$01
        jsr     _cb_clear_fb_sram

        lda     #$00
        jsr     _cb_draw_bg1_static_scenery
        lda     #$01
        jsr     _cb_draw_bg1_static_scenery

        ; Place initial foreground pillar at col 18 (right next to Ferrari right edge!)
        lda     #$00
        ldx     #18
        ldy     #$0001
        jsr     _cb_draw_bg1_foreground_pillar
        lda     #$01
        ldx     #18
        ldy     #$0001
        jsr     _cb_draw_bg1_foreground_pillar

        ; Sync both VRAM BG1 buffers ($0000 and $4000) during boot forced blank
        lda     #$00
        jsl     cb_dma_fb_all_cols_sync
        lda     #$01
        jsl     cb_dma_fb_all_cols_sync

        RW_pull
        rts

; ------------------------------------------------------------------------------
; _cb_set_dirty_col_bit (internal helper — A8, I16)
; Sets bit `col` (0..31) in z:cb_demo_bg1_dirty_lo / z:cb_demo_bg1_dirty_hi.
; In: A (8-bit) = col (0..31)
; ------------------------------------------------------------------------------
_cb_set_dirty_col_bit:
        RW_push set:a8i16
        and     #$1F
        cmp     #16
        bcs     @hi_bit
        ; Low 16 bits
        pha
        lda     #$00
        xba
        pla
        and     #$0F
        tax
        RW a16
        lda     #$0001
        cpx     #$0000
        beq     @or_lo
@sh_lo:
        asl     a
        dex
        bne     @sh_lo
@or_lo:
        ora     z:cb_demo_bg1_dirty_lo
        sta     z:cb_demo_bg1_dirty_lo
        bra     @bit_done

@hi_bit:
        RW_assume a8
        sec
        sbc     #16
        pha
        lda     #$00
        xba
        pla
        and     #$0F
        tax
        RW a16
        lda     #$0001
        cpx     #$0000
        beq     @or_hi
@sh_hi:
        asl     a
        dex
        bne     @sh_hi
@or_hi:
        ora     z:cb_demo_bg1_dirty_hi
        sta     z:cb_demo_bg1_dirty_hi
@bit_done:
        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_demo_step_60hz
; Advances the 60 Hz Dual-Road Split/Merge + Ferrari + Stage Cross-Fade + BG1
; Dirty-Column demo by 1 frame and submits the back buffer for V=209 DMA/flip.
; ------------------------------------------------------------------------------
cb_demo_step_60hz:
        RW_push set:a8i16
        dbank   $80

        ; Ensure CPU owns Bank $70 SRAM (GSU is idle in Swarm 1)
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; Pick back buffers opposite current front buffers
        lda     z:cb_front_buf
        eor     #$01
        and     #$01
        sta     z:cb_demo_back_out

        lda     z:cb_bg1_front_buf
        eor     #$01
        and     #$01
        sta     z:cb_demo_back_bg1

        ; Advance road stripe scroll (+6 per frame -> crisp 60 Hz OutRun speed)
        RW a16
        lda     z:cb_demo_road_pos
        clc
        adc     #6
        sta     z:cb_demo_road_pos

        ; Advance 512-frame demo phase (0..511)
        lda     z:cb_demo_tick
        and     #$01FF
        sta     z:cb_demo_tmp                   ; phase = 0..511

        ; --- Phase 0..159: 6-Lane Merge Showcase (CH4 Window 1 actively masking!) ---
        cmp     #160
        bcs     @chk_split
        lda     #CB_ROAD_BOTH_P0
        sta     z:cb_demo_road_ctrl
        ; Smoothly ramp road_width $A8 -> $D4 across frames 0..44, hold $D4 on 44..159
        lda     z:cb_demo_tmp
        cmp     #44
        bcc     @ramp_to_6lane
        lda     #$00D4                          ; Full 6-lane highway merge (CH4 active!)
        bra     @store_rw
@ramp_to_6lane:
        clc
        adc     #$00A8
        bra     @store_rw

        ; --- Phase 160..319: Split Highway Fork (CH4 Window 1 turns OFF >= $EC!) ---
@chk_split:
        cmp     #320
        bcs     @chk_3lane
        lda     #CB_ROAD_R0_SPLIT
        sta     z:cb_demo_road_ctrl
        lda     z:cb_demo_tmp
        sec
        sbc     #160                            ; 0..159
        cmp     #96
        bcc     @ramp_to_split
        lda     #$0134                          ; Wide split highway with sandy median!
        bra     @store_rw
@ramp_to_split:
        clc
        adc     #$00D4                          ; $D4 -> $134 smoothly crossing $EC!
        bra     @store_rw

        ; --- Phase 320..415: Narrow Back to 3-Lane Single Road ---
@chk_3lane:
        cmp     #416
        bcs     @phase_remerge
        lda     z:cb_demo_tmp
        sec
        sbc     #320                            ; 0..95
        asl     a                               ; 0..190
        asl     a                               ; 0..380
        cmp     #$0134
        bcc     @sub_rw
        lda     #$0000
        sta     z:cb_demo_road_w
        lda     #CB_ROAD_R0                     ; Pure 3-lane single road!
        sta     z:cb_demo_road_ctrl
        bra     @after_phase
@sub_rw:
        sta     z:cb_demo_tmp2
        lda     #$0134
        sec
        sbc     z:cb_demo_tmp2
        sta     z:cb_demo_road_w
        lda     #CB_ROAD_BOTH_P0
        sta     z:cb_demo_road_ctrl
        bra     @after_phase

        ; --- Phase 416..511: Smooth Ramp 3-Lane -> 6-Lane Merge ---
@phase_remerge:
        lda     #CB_ROAD_BOTH_P0
        sta     z:cb_demo_road_ctrl
        lda     z:cb_demo_tmp
        sec
        sbc     #416                            ; 0..95
        asl     a                               ; 0..190 ($00..$BE)
        cmp     #$00A8
        bcc     @store_rw
        lda     #$00A8
@store_rw:
        sta     z:cb_demo_road_w

@after_phase:
        ; Trigger smooth 64-frame stage-fork palette cross-fade at tick 200 & tick 340
        lda     z:cb_demo_tmp
        cmp     #200
        bne     @chk_fade_back
        RW a8
        lda     #$01                            ; Stage 1 (Devil's Canyon Sunset)
        ldx     #$0002                          ; 2 frames/step = 64-frame cross-fade
        jsl     cb_pal_start_crossfade
        RW a16
        bra     @do_curve
@chk_fade_back:
        cmp     #340
        bne     @do_curve
        RW a8
        lda     #$00                            ; Stage 0 (Coconut Beach)
        ldx     #$0002
        jsl     cb_pal_start_crossfade
        RW a16

@do_curve:
        ; Smooth S-curve from cb_demo_curve_tbl[(tick >> 3) & 63]
        lda     z:cb_demo_tick
        lsr     a
        lsr     a
        lsr     a
        and     #$003F
        tax
        RW a8
        lda     f:cb_demo_curve_tbl,x
        RW a16
        and     #$00FF
        bit     #$0080
        beq     @c_pos
        ora     #$FF00
@c_pos:
        sta     z:cb_demo_curve

        ; Parallax scroll BG2 skybox gently with road curve
        lda     z:cb_demo_sky_h
        clc
        adc     z:cb_demo_curve
        sta     z:cb_demo_sky_h

        ; Interactive joypad steering override (if user presses Left/Right/B)
        lda     z:SFX_joy1cont
        bit     #JOY_LEFT
        beq     @chk_joy_r
        lda     z:cb_demo_car_x
        sec
        sbc     #2
        sta     z:cb_demo_car_x
        bra     @ferrari_anim
@chk_joy_r:
        bit     #JOY_RIGHT
        beq     @auto_car_sway
        lda     z:cb_demo_car_x
        clc
        adc     #2
        sta     z:cb_demo_car_x
        bra     @ferrari_anim

@auto_car_sway:
        ; Gentle car sway centered near highway center
        lda     z:cb_demo_curve
        bpl     @sway_p
        ora     #$FF00
        bra     @sway_st
@sway_p:
        and     #$00FF
@sway_st:
        ; car_x = curve / 2 (subtle lane tracking)
        cmp     #$8000
        ror     a
        sta     z:cb_demo_car_x

@ferrari_anim:
        ; Place Ferrari at center X = 128 + (curve / 4) and select steering pose (0..2)
        lda     z:cb_demo_curve
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        clc
        adc     #128
        sta     z:cb_demo_ferrari_x

        ; Steering pose + HFLIP + brake lights on sharp curves
        lda     #$0004                          ; Visible
        sta     z:cb_demo_ferrari_flags
        lda     z:cb_demo_curve
        bpl     @pose_right
        ; Turning left -> HFLIP = 1, pose from |curve|
        eor     #$FFFF
        inc     a
        tay
        lda     #$0005                          ; Visible + HFLIP
        sta     z:cb_demo_ferrari_flags
        tya
        bra     @pose_mag
@pose_right:
@pose_mag:
        cmp     #16
        bcc     @pose_mid
        lda     #$0002                          ; Sharp turn pose 2 + brake lights!
        sta     z:cb_demo_ferrari_pose
        lda     z:cb_demo_ferrari_flags
        ora     #$0002                          ; Brake lights ON (OBJ Pal 1)
        sta     z:cb_demo_ferrari_flags
        bra     @write_desc
@pose_mid:
        cmp     #7
        bcc     @pose_str
        lda     #$0001                          ; Mild turn pose 1
        sta     z:cb_demo_ferrari_pose
        bra     @write_desc
@pose_str:
        stz     z:cb_demo_ferrari_pose          ; Straight pose 0

@write_desc:
        ; ----------------------------------------------------------------------
        ; Populate CannonballSceneDesc ($70:0200) & CB_OUT[back]::oam_latch
        ; ----------------------------------------------------------------------
        lda     z:cb_demo_back_out
        and     #$0001
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf
        lda     z:cb_demo_tick
        sta     f:CB_DESC_LONG + CannonballSceneDesc::frame_id
        lda     z:cb_demo_road_pos
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_lo
        lda     z:cb_demo_road_ctrl
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_ctrl
        lda     z:cb_demo_road_w
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_width
        lda     z:cb_demo_car_x
        sta     f:CB_DESC_LONG + CannonballSceneDesc::car_x
        lda     #80                             ; Horizon scanline Y = 80 (112 road lines!)
        sta     f:CB_DESC_LONG + CannonballSceneDesc::horizon_y
        lda     z:cb_demo_curve
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_data_off
        lda     z:cb_demo_sky_h
        lsr     a
        lsr     a
        lsr     a
        and     #$01FF
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_hscroll
        lda     #$0000
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_vscroll

        ; Write CbOamLatch into CB_OUT[back_out] + CB_OUT_OAM_LATCH_OFF
        lda     z:cb_demo_back_out
        and     #$0001
        beq     @lat_out0
        ldx     #(CB_SRAM_OUT1_OFF + CB_OUT_OAM_LATCH_OFF)
        bra     @lat_wr
@lat_out0:
        ldx     #(CB_SRAM_OUT0_OFF + CB_OUT_OAM_LATCH_OFF)
@lat_wr:
        lda     z:cb_demo_ferrari_x
        sta     f:$700000 + CbOamLatch::ferrari_x,x
        lda     #168                            ; Center Y=168 -> 40px Rev B Testarossa fits Y=148..188 (<191)
        sta     f:$700000 + CbOamLatch::ferrari_y,x
        lda     z:cb_demo_ferrari_pose
        sta     f:$700000 + CbOamLatch::ferrari_pose,x
        lda     z:cb_demo_ferrari_flags
        sta     f:$700000 + CbOamLatch::ferrari_flags,x

        ; Animate rear-wheel tire smoke puffs symmetrically behind rear tires (Y=172..187)
        lda     z:cb_demo_ferrari_x
        sec
        sbc     #30                             ; [-30..-14], symmetric with [+14..+30]
        sta     f:$700000 + CbOamLatch::smoke_l_x,x
        lda     #172
        sta     f:$700000 + CbOamLatch::smoke_l_y,x
        lda     z:cb_demo_tick
        lsr     a
        lsr     a
        and     #$0007                          ; Smoke anim frame 0..7 (Pal 4)
        sta     f:$700000 + CbOamLatch::smoke_l_frame,x

        lda     z:cb_demo_ferrari_x
        clc
        adc     #14
        sta     f:$700000 + CbOamLatch::smoke_r_x,x
        lda     #172
        sta     f:$700000 + CbOamLatch::smoke_r_y,x
        lda     z:cb_demo_tick
        lsr     a
        lsr     a
        clc
        adc     #3
        and     #$0007
        sta     f:$700000 + CbOamLatch::smoke_r_frame,x

        ; ----------------------------------------------------------------------
        ; Advance Stage-Fork Palette Cross-Fade & Build 5-Ch HDMA Tables
        ; ----------------------------------------------------------------------
        RW a8
        jsl     cb_pal_tick_crossfade
        jsl     cb_hdma_build_dual_road

        ; Animate Priority-3 bottom tachometer bar (5..8 lit pips)
        lda     z:cb_demo_tick
        lsr     a
        lsr     a
        lsr     a
        and     #$03
        clc
        adc     #5
        jsl     cb_oam_build_hud_gauges

        ; ----------------------------------------------------------------------
        ; Update BG1 2x1 Mosaic Foreground Pillar & Submit Dirty-Column DMA
        ; ----------------------------------------------------------------------
        lda     z:cb_dma_state
        beq     @bg1_dma_free
        brl     @submit_road_only               ; Wait if a 2-frame BG1 split is in progress
@bg1_dma_free:

        ; Animate foreground BG1 Priority-1 pole smoothly across cols 17..23
        ; (At col 18..19 it visibly passes IN FRONT OF Ferrari's right fender,
        ; proving OAM Priority 2 Ferrari renders BELOW BG1 Priority 1!)
        RW a16
        stz     z:cb_demo_bg1_dirty_lo
        stz     z:cb_demo_bg1_dirty_hi
        lda     z:cb_demo_tick
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        and     #$0007                          ; 0..7
        RW a8
        clc
        adc     #17                             ; Cols 17..24
        sta     z:cb_demo_bg1_cur_col

        ; Erase old pillar & draw new pillar ONLY when column moved (saves 30 scanlines/frame!)
        lda     #$00
        xba
        lda     z:cb_demo_back_bg1
        and     #$01
        tax
        lda     z:cb_demo_bg1_prev_col,x
        cmp     z:cb_demo_bg1_cur_col
        beq     @pil_same_col

        pha                                     ; Save prev_col BEFORE _cb_set_dirty_col_bit!
        jsr     _cb_set_dirty_col_bit
        lda     #$00
        xba
        pla
        tax
        lda     z:cb_demo_back_bg1
        ldy     #$0000                          ; Erase
        jsr     _cb_draw_bg1_foreground_pillar

        ; Draw new pillar column in back FB & mark dirty
        lda     z:cb_demo_bg1_cur_col
        jsr     _cb_set_dirty_col_bit
        lda     #$00
        xba
        lda     z:cb_demo_bg1_cur_col
        tax
        lda     z:cb_demo_back_bg1
        ldy     #$0001                          ; Draw
        jsr     _cb_draw_bg1_foreground_pillar
        bra     @pil_store_prev

@pil_same_col:
        ; Pillar didn't move this frame; still mark 1 column dirty to exercise live BG12NBA flip
        lda     z:cb_demo_bg1_cur_col
        jsr     _cb_set_dirty_col_bit

@pil_store_prev:

        ; Also mark col 31 (Window 2 safety strip) dirty periodically and exercise
        ; a 28-column burst every 128 frames to prove >24-col 2-frame DMA split!
        RW a16
        lda     z:cb_demo_tick
        and     #$007F
        cmp     #96
        bne     @write_dirty_mask
        ; 28-column wipe burst (cols 0..27 -> forces 24 + 4 2-frame split!)
        lda     #$FFFF
        sta     z:cb_demo_bg1_dirty_lo
        lda     #$0FFF
        sta     z:cb_demo_bg1_dirty_hi

@write_dirty_mask:
        ; Write dirty_col_mask into CB_OUT[back_out]
        lda     z:cb_demo_back_out
        and     #$0001
        beq     @dm_out0
        ldx     #CB_SRAM_OUT1_OFF
        bra     @dm_wr
@dm_out0:
        ldx     #CB_SRAM_OUT0_OFF
@dm_wr:
        lda     z:cb_demo_bg1_dirty_lo
        sta     f:$700000 + CB_OUT_DIRTY_LO_OFF,x
        lda     z:cb_demo_bg1_dirty_hi
        sta     f:$700000 + CB_OUT_DIRTY_HI_OFF,x

        ; Update per-buffer prev_col for THIS back FB
        RW a8
        lda     #$00
        xba
        lda     z:cb_demo_back_bg1
        and     #$01
        tax
        lda     z:cb_demo_bg1_cur_col
        sta     z:cb_demo_bg1_prev_col,x

        ; Submit synchronized BG1 + Road + OAM flip!
        lda     #$00
        xba
        lda     z:cb_demo_back_out
        tax
        lda     z:cb_demo_back_bg1
        jsl     cb_ppu_submit_bg1_frame
        bra     @inc_tick

@submit_road_only:
        lda     z:cb_demo_back_out
        jsl     cb_ppu_submit_road_only_frame

@inc_tick:
        RW a16
        inc     z:cb_demo_tick
        RW a8
        RW_pull
        rtl
