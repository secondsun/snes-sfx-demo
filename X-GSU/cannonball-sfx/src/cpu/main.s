; ==============================================================================
; main.s — CannonBall (OutRun Rev B) 65816 Phase 0 Boot & PPU Shell
;
; Verifies:
;   1. 4 MB FX3 Mode $30 (ROM_CHIPSET = $18, 128 KB battery SRAM $70-$71) boot
;   2. Mandatory "S-MSU1" + Track 1 boot gate (BG3 "MSU-1 REQUIRED" halt screen)
;   3. Hardware-aligned 64 KB VRAM + static column-major BG1 tilemap
;   4. GSU 128-row 4bpp execution + GSU_SCMR RAN/RON clear + 32-col BG1 DMA
;   5. V=209 / V=16 V-IRQ forced-blank cadence + CH0 2x1 HDMA Mosaic + Window 2
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"
.include "cb_hud.i"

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
; Zeropage / LORAM Runtime State
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_target_inidisp:      .res 1          ; Desired active brightness ($0F) restored at V=16
cb_hdma_active_mask:    .res 1          ; Active HDMAEN bitmask ($01 Phase 0 / $1F full)
cb_frame_counter:       .res 2          ; 60 Hz frame counter
cb_virq_blank_count:    .res 2          ; Diagnostic count of V=209 V-IRQs fired
cb_virq_disp_count:     .res 2          ; Diagnostic count of V=16 V-IRQs fired
cb_msu_detected:        .res 1          ; 1 if S-MSU1 + Track 1 passed, 0 if missing
cb_lmult_result:        .res 2          ; Echo of GSU cb_lmult diagnostic ($0780)
.export cb_target_inidisp, cb_frame_counter, cb_virq_blank_count, cb_virq_disp_count
.export cb_msu_detected, cb_lmult_result

; ==============================================================================
; RODATA: Phase 0 BG1 Palette & Static CH0 2x1 HDMA Mosaic Table
; ==============================================================================
.segment "RODATA"

; 16-color BGR555 diagnostic palette for BG1 Pal 0 (CGRAM 0..15)
cb_phase0_bg1_palette:
        .word rgb( 0,  0,  0)           ;  0: Transparent / backdrop
        .word rgb( 3,  4, 10)           ;  1: Dark navy (checkerboard A)
        .word rgb( 2,  9, 12)           ;  2: Deep teal (checkerboard B)
        .word rgb( 8, 16, 24)           ;  3: Sky blue
        .word rgb(31,  2,  2)           ;  4: Bright red (Window 2 margin test — must be clipped!)
        .word rgb(31, 14,  2)           ;  5: Orange
        .word rgb(31, 26,  4)           ;  6: Gold
        .word rgb(18, 28,  6)           ;  7: Lime
        .word rgb( 4, 24, 10)           ;  8: Emerald
        .word rgb( 4, 26, 22)           ;  9: Aqua
        .word rgb( 4, 31,  8)           ; 10: Bright green (bottom odd row 191)
        .word rgb( 4, 30, 31)           ; 11: Bright cyan (diagonal even)
        .word rgb(10, 18, 31)           ; 12: Periwinkle (diagonal odd)
        .word rgb(31,  4, 28)           ; 13: Bright magenta (H-grid ODD row 2N+1)
        .word rgb(31, 31,  4)           ; 14: Bright yellow (H-grid EVEN row 2N)
        .word rgb(31, 31, 31)           ; 15: Pure white (V-grid / border)
cb_phase0_bg1_palette_end:

; Static ROM CH0 HDMA Table: BG1 2x1 HDMA Mosaic ($210D/$210E, Mode 3: 4 B/line)
;   - 16 non-repeat forced-blank lines (V = 1..16): dummy HOFS=0, VOFS=0
;   - 96 continuous lines (V = 17..112): N = 0..47 (even: HOFS=0, odd: HOFS=1, VOFS=(-17-N))
;   - 96 continuous lines (V = 113..208): N = 48..95
;   - $00 terminator
.macro _cb_ch0_pair n_idx
        .word $0000, (.loword(-17 - (n_idx)) & $03FF)   ; Even active scanline 2N (HOFS=0)
        .word $0001, (.loword(-17 - (n_idx)) & $03FF)   ; Odd  active scanline 2N+1 (HOFS=1)
.endmac

cb_hdma_ch0_mosaic:
        .byte 16                                        ; Skip 16 top forced-blank lines (V=1..16)
        .word $0000, $0000
        .byte $80 | 96                                  ; 96 continuous lines: V = 17..112 (N=0..47)
        .repeat 48, n_lo
            _cb_ch0_pair n_lo
        .endrepeat
        .byte $80 | 96                                  ; 96 continuous lines: V = 113..208 (N=48..95)
        .repeat 48, n_hi
            _cb_ch0_pair (48 + n_hi)
        .endrepeat
        .byte $00                                       ; End of HDMA table
cb_hdma_ch0_mosaic_end:

; ==============================================================================
; VBLANK Segment (Copied to LORAM at Boot — Houses NMI & V-IRQ Callbacks)
; ==============================================================================
.segment "VBLANK"

; VBlank NMI Callback (called from libSFX VBlankVector at V = 225)
; NOTE: With SFX_AUTO_READOUT_FIRST = YES, VBlankVector enters SFX_nmi_jml in a16i16!
; Always use RW_forced a8i16 at interrupt callback entry.
; Re-enables HDMA before scanline 0 (HDMA Init) and arms V=16 display V-IRQ.
; z:SFX_inidisp remains $80 so VBlankVector keeps forced blank until V=16!
cb_vblank_nmi:
        RW_forced a8i16
        dbank   $80

        ; Re-arm CH0 HDMA so scanline 0 HDMA Init latches the table start cleanly
        lda     z:cb_hdma_active_mask
        sta     HDMAEN

        ; Arm V=16 V-IRQ (cb_virq_display)
        ldx     #.loword(cb_virq_display)
        stx     z:SFX_irq_jml+1
        lda     #^cb_virq_display
        sta     z:SFX_irq_jml+3
        ldx     #CB_VIRQ_DISPLAY_V
        stx     VTIMEL

        RW a16
        inc     z:cb_frame_counter
        RW a8
        rtl

; Top V-IRQ (V = 16): waits for end-of-line HBlank, turns display ON for V = 17,
; locks BG1 2x mosaic phase, and re-arms V = 209 forced-blank V-IRQ.
cb_virq_display:
        RW_forced a8i16
        dbank   $80

        ; Wait until HBlank of scanline 16 so scanline 16 stays black and V=17 opens cleanly
@wait_hblank:
        lda     HVBJOY
        and     #HVBJOY_H_BLANK
        beq     @wait_hblank

        lda     #CB_MOSAIC_BG1_2X
        sta     MOSAIC
        lda     z:cb_target_inidisp
        sta     INIDISP

        ; Re-arm V=209 V-IRQ (cb_virq_blank)
        ldx     #.loword(cb_virq_blank)
        stx     z:SFX_irq_jml+1
        lda     #^cb_virq_blank
        sta     z:SFX_irq_jml+3
        ldx     #CB_VIRQ_BLANK_V
        stx     VTIMEL

        RW a16
        inc     z:cb_virq_disp_count
        RW a8
        rtl

; Bottom V-IRQ (V = 209): immediately halts HDMA and enables forced blank ($80),
; opening the 53-line HDMA-free DMA window (V = 209..261) ahead of V = 225 NMI.
cb_virq_blank:
        RW_forced a8i16
        dbank   $80

        stz     HDMAEN
        lda     #inidisp(OFF, DISP_BRIGHTNESS_MIN)
        sta     INIDISP

        ; Re-arm V=16 V-IRQ as safety fallback (NMI also arms V=16)
        ldx     #.loword(cb_virq_display)
        stx     z:SFX_irq_jml+1
        lda     #^cb_virq_display
        sta     z:SFX_irq_jml+3
        ldx     #CB_VIRQ_DISPLAY_V
        stx     VTIMEL

        RW a16
        inc     z:cb_virq_blank_count
        RW a8
        rtl

; ==============================================================================
; MAIN_LOOP Segment (Copied to HIRAM $7E:2000 at Boot)
; ==============================================================================
.segment "MAIN_LOOP"

cb_main_loop:
        wai
        bra     cb_main_loop

; ==============================================================================
; CODE Segment (ROM0 $80:8000): Boot, MSU-1 Gate, Static Map & GSU Launch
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
        ; Mandatory MSU-1 ("S-MSU1") + Track 1 Presence Gate
        ; ----------------------------------------------------------------------
        stz     z:cb_msu_detected
        jsr     cb_check_msu1
        bne     @msu_ok
        jsr     cb_hud_show_msu_required        ; Halts on "MSU-1 REQUIRED" screen
@msu_ok:
        lda     #$01
        sta     z:cb_msu_detected

        ; ----------------------------------------------------------------------
        ; Phase 0 Display Setup: Static Column-Major BG1 Tilemap + BG3 Top HUD
        ; ----------------------------------------------------------------------
        jsr     cb_upload_bg1_static_map
        CGRAM_memcpy CB_CGRAM_BG1_PAL, cb_phase0_bg1_palette, (cb_phase0_bg1_palette_end - cb_phase0_bg1_palette)

        jsr     cb_hud_clear_map
        ldx     #.loword(cb_str_phase0_hud)
        ldy     #(0 * 32 + 3)                   ; Top HUD row 0, col 3
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ; ----------------------------------------------------------------------
        ; Populate CannonballSceneDesc & Run FX3 GSU Test Grid Kernel
        ; ----------------------------------------------------------------------
        jsr     cb_run_gsu_phase0_grid

        ; Clear GSU_SCMR (RAN/RON=0) before any 65816 read or DMA from $70:xxxx!
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; Read back GSU cb_lmult diagnostic output ($0780 expected)
        RW a16
        lda     f:CB_OUT0_LONG + CB_OUT_HORIZON_Y_OFF
        sta     z:cb_lmult_result
        RW a8

        ; DMA all 32 columns (384 B/col, stride 512 B) from FB0 ($70:2000) -> VRAM $0000
        jsr     cb_dma_fb0_all_cols

        ; ----------------------------------------------------------------------
        ; Configure Mode 1 (BG3 High), Aligned VRAM, Static Window 2 & CH0 HDMA
        ; ----------------------------------------------------------------------
        lda     #bgmode(BG_MODE_1, BG3_PRIO_HIGH, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8)
        sta     BGMODE
        lda     #bgsc(CB_VRAM_BG1_MAP, SC_SIZE_32X32)
        sta     BG1SC
        lda     #bgsc(CB_VRAM_BG2_MAP, SC_SIZE_64X64)
        sta     BG2SC
        lda     #bgsc(CB_VRAM_BG3_MAP, SC_SIZE_64X32)
        sta     BG3SC
        lda     #CB_BG12NBA_BUF0
        sta     BG12NBA
        lda     #CB_BG34NBA_VAL
        sta     BG34NBA
        lda     #objsel(CB_VRAM_OBJ_BASE, OBJ_8x8_16x16, 0)
        sta     OBJSEL

        ; Static BG3 scroll: row 0 aligned to active top scanline 17 (VOFS = -17)
        stz     BG3HOFS
        stz     BG3HOFS
        lda     #<(-17)
        sta     BG3VOFS
        lda     #>(-17)
        sta     BG3VOFS

        ; Window 1 (inactive: WH0=$FF, WH1=$00) & Static Window 2 (0..253 inverted on BG1)
        lda     #$FF
        sta     WH0
        stz     WH1
        lda     #CB_WIN2_LEFT
        sta     WH2
        lda     #CB_WIN2_RIGHT
        sta     WH3
        lda     #CB_W12SEL_CFG
        sta     W12SEL
        stz     W34SEL
        stz     WOBJSEL
        stz     WBGLOG
        stz     WOBJLOG

        ; Enable BG1 + BG3 on Main Screen, with Window masking on BG1 & BG2
        lda     #tm(ON, OFF, ON, OFF, OFF)
        sta     TM
        lda     #CB_TMW_CFG
        sta     TMW
        stz     TS
        stz     TSW

        ; Configure CH0 HDMA (BG1HOFS/BG1VOFS Mode 3 static 2x1 mosaic table)
        HDMA_set_absolute 0, HDMA_TRANS_2_LLHH, BG1HOFS, cb_hdma_ch0_mosaic
        lda     #CB_HDMA_MASK_BG1_ONLY
        sta     z:cb_hdma_active_mask

        ; Keep z:SFX_inidisp = $80 (forced blank during VBlank & V=1..15);
        ; cb_virq_display restores cb_target_inidisp ($0F) right before scanline 17!
        lda     #inidisp(OFF, DISP_BRIGHTNESS_MIN)
        sta     z:SFX_inidisp
        lda     #inidisp(ON, DISP_BRIGHTNESS_MAX)
        sta     z:cb_target_inidisp

        ; Register NMI and V=16 V-IRQ, enable NMI + V-IRQ + auto-joypad
        VBL_set cb_vblank_nmi
        IRQ_set CB_VIRQ_DISPLAY_V, cb_virq_display
        lda     #(NMI_NMI_ON | NMI_V_TIMER_ON | NMI_JOY_ON)
        sta     z:SFX_nmitimen
        sta     NMITIMEN
        cli

        ; Jump to HIRAM 60 Hz main loop
        jml     cb_main_loop

; ------------------------------------------------------------------------------
; cb_check_msu1
; Verifies MSU-1 signature ("S-MSU1" at $2002..$2007) and Track 1 presence.
; Out: A = 1 (Z=0) if MSU-1 + Track 1 OK; A = 0 (Z=1) if missing.
; ------------------------------------------------------------------------------
cb_check_msu1:
        RW_push set:a8i16
        ldx     MSU_ID
        cpx     #$2D53                  ; "S-"
        bne     @fail
        ldx     MSU_ID+2
        cpx     #$534D                  ; "MS"
        bne     @fail
        ldx     MSU_ID+4
        cpx     #$3155                  ; "U1"
        bne     @fail

        ; Probe Track 1 existence via MSU_TRACK + MSU_STATUS bit 3 (Audio Error)
        ldx     #$0001
        stx     MSU_TRACK
@wait_busy:
        lda     MSU_STATUS
        bit     #$40                    ; Audio Busy?
        bne     @wait_busy
        bit     #$08                    ; Audio Track Missing?
        bne     @fail

        ; Stop track after probe (volume 0, control 0)
        stz     MSU_CONTROL
        stz     MSU_VOLUME
        lda     #$01
        bra     @done
@fail:
        lda     #$00
@done:
        RW_pull
        cmp     #$00
        rts

; ------------------------------------------------------------------------------
; cb_upload_bg1_static_map
; Uploads the 100% static 32x32 column-major BG1 tilemap to VRAM $B000.
; For rows cy = 0..11, cols cx = 0..31: entry = (cx * 12 + cy) | $2000 (pal=0, prio=1).
; For rows cy = 12..31: entry = $2000 (tile 0).
; Preconditions: Forced blank, DB = $80.
; ------------------------------------------------------------------------------
cb_upload_bg1_static_map:
        RW_push set:a8i16
        lda     #$80
        sta     VMAINC
        ldx     #(CB_VRAM_BG1_MAP >> 1)
        stx     VMADDL

        RW a16
        ; Outer loop: row cy = 0..11 (stored in ZPAD+0)
        stz     z:ZPAD+0
@row_loop:
        lda     z:ZPAD+0
        cmp     #CB_TILES_PER_COL
        bcs     @pad_rows

        ; Inner loop: col cx = 0..31; tile = cx * 12 + cy (step +12 per col)
        ora     #$2000                  ; priority = 1, palette = 0, tile = cy
        ldx     #CB_NUM_COLS
@col_loop:
        sta     VMDATAL
        clc
        adc     #CB_TILES_PER_COL       ; next column (+12 tiles)
        dex
        bne     @col_loop

        inc     z:ZPAD+0
        bra     @row_loop

        ; Pad remaining 20 rows (20 * 32 = 640 entries) with priority-1 tile 0
@pad_rows:
        ldx     #(20 * 32)
        lda     #$2000
@pad_loop:
        sta     VMDATAL
        dex
        bne     @pad_loop

        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_run_gsu_phase0_grid
; Writes CannonballSceneDesc (CB_CMD_TEST_GRID), launches FX3 GSU, and polls stop.
; Preconditions: DB = $80.
; ------------------------------------------------------------------------------
cb_run_gsu_phase0_grid:
        RW_push set:a8i16
        ; Ensure CPU owns $70 SRAM while writing descriptor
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
        ; Configure FX3 GSU: Bank $03 code, Bank $04 LUTs, FB0 ($70:2000), 128-row 4bpp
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

        ; Launch GSU at cb_gsu_entry (writing R15 MSB triggers GO)
        RW a16
        lda     #.loword(cb_gsu_entry)
        sta     GSU_R15
        RW a8

        ; Poll GSU_SFR bit 5 (G flag) until STOP clears it
@wait_gsu:
        lda     GSU_SFR
        and     #$20
        bne     @wait_gsu

        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_dma_fb0_all_cols
; Transfers all 32 columns (384 B/col from 512 B GSU stride) from FB0 ($70:2000)
; to VRAM BG1 Buffer 0 ($0000..$2FFF) using DMA Channel 7.
; Preconditions: Forced blank, GSU_SCMR = $00 (RAN/RON cleared), DB = $80.
; ------------------------------------------------------------------------------
cb_dma_fb0_all_cols:
        RW_push set:a8i16
        lda     #$80
        sta     VMAINC

        ; DMA7 fixed setup: A->B increment, Mode 1 (VMDATAL/VMDATAH), bank $70
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        lda     #^CB_FB0_LONG
        sta     A1B7

        RW a16
        lda     #.loword(CB_FB0_LONG)
        sta     z:ZPAD+0                ; Source offset in Bank $70 (steps +$0200)
        lda     #(CB_VRAM_BG1_BUF0 >> 1)
        sta     z:ZPAD+2                ; VRAM word addr (steps +$00C0)
        ldx     #CB_NUM_COLS            ; 32 columns

@col_dma_loop:
        lda     z:ZPAD+2
        sta     VMADDL
        lda     z:ZPAD+0
        sta     A1T7L
        lda     #CB_COL_DMA_BYTES       ; 384 bytes ($0180)
        sta     DAS7L

        RW a8
        lda     #DMA7_ON
        sta     MDMAEN
        RW a16

        lda     z:ZPAD+0
        clc
        adc     #CB_COL_GSU_STRIDE      ; +$0200 (512 B stride in GSU 128-row mode)
        sta     z:ZPAD+0

        lda     z:ZPAD+2
        clc
        adc     #CB_COL_VRAM_WORDS      ; +$00C0 (192 words = 384 B in VRAM)
        sta     z:ZPAD+2

        dex
        bne     @col_dma_loop

        RW_pull
        rts
