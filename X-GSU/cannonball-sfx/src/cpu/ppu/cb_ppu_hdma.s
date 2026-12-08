; ==============================================================================
; cb_ppu_hdma.s — 5-Channel HDMA Driver (HDMAEN = $1F) & WRAM Double-Buffer
;
; Channels:
;   CH0 ($210D/$210E, Mode 3): Static ROM 2x1 HDMA Mosaic table (BG1 only)
;   CH1 ($210F/$2110, Mode 3): BG2 Skybox (Y < horizon_y) -> Road 0 (Y >= horizon_y)
;   CH2 ($2111/$2112, Mode 3): BG3 Pinned HUD (Y=0..23) -> Road 1 (Y >= horizon_y)
;   CH3 ($2121/$2122, Mode 3): CGRAM[0] sky gradient + alternating ground stripes
;   CH4 ($2126/$2127, Mode 1): Window 1 (WH0/WH1) BG2 inner-curb merge mask
;
; Double-Buffered WRAM Mirror ($7F:0000 / $7F:0B00):
;   Because FX3 GSU execution sets GSU_SCMR RAN=1 (claiming the Bank $70 SRAM bus),
;   CH1..CH4 HDMA streams from mirrored double buffers in EXRAM ($7F), synchronized
;   from CB_OUT0/CB_OUT1 ($70:0600/$70:1100) while GSU_SCMR=$00 and switched on
;   the exact BG12NBA flip VBlank.
; ==============================================================================

.include "cb_ppu_defs.i"

CB_HDMA_MIRROR_BYTES    = CB_OUT_DIRTY_LO_OFF   ; $0AC0 = 2,752 bytes (CH1+CH2+CH3+CH4)
CB_HDMA_MODE3_HI_OFF    = 391                   ; Byte offset of Y=96 in Mode 3 table
CB_HDMA_MODE1_HI_OFF    = 197                   ; Byte offset of Y=96 in Mode 1 table
CB_HDMA_MODE3_END_OFF   = 775                   ; Byte offset of $00 terminator in Mode 3
CB_HDMA_MODE1_END_OFF   = 389                   ; Byte offset of $00 terminator in Mode 1

; ==============================================================================
; EXRAM ($7F:0000): Double-Buffered WRAM Mirror of CB_OUT0 / CB_OUT1 HDMA Tables
; ==============================================================================
.segment "EXRAM"
cb_wram_hdma0:          .res CB_SRAM_OUT_STRIDE ; $7F:0000..$7F:0AFF
cb_wram_hdma1:          .res CB_SRAM_OUT_STRIDE ; $7F:0B00..$7F:15FF

; ==============================================================================
; ZEROPAGE Scratch (Main-Loop Leaf Only — Never Touched by V-IRQ / NMI)
; Aliases 16 bytes of libSFX main-loop ZPAD to conserve ZPAGE headroom.
; ==============================================================================
cb_hdma_out_base        = ZPAD + 0      ; EXRAM ($7F) base ($0000 or $0B00)
cb_hdma_y               = ZPAD + 2      ; Active screen Y (0..191)
cb_hdma_dy2             = ZPAD + 4      ; dy * 2 word table index (0..222)
cb_hdma_sep_fp          = ZPAD + 6      ; Exact 8.8 fixed-point half_sep DDA accumulator
cb_hdma_half_sep        = ZPAD + 8      ; Current scanline integer half_sep (px)
cb_hdma_base_inv        = ZPAD + 10     ; (128 + car_x) - curve_dx (= 256 - base_cx)
cb_hdma_tmp             = ZPAD + 12
cb_hdma_tmp2            = ZPAD + 14

.segment "ZEROPAGE": zeropage
cb_hdma_m3_off:         .res 2          ; Running byte offset in Mode 3 table (CH1/2/3)
cb_hdma_m1_off:         .res 2          ; Running byte offset in Mode 1 table (CH4)
cb_hdma_horz_y:         .res 2          ; Clamped horizon Y (80..152)
cb_hdma_road_pos:       .res 2          ; Road stripe phase scroll
cb_hdma_sky_hofs:       .res 2          ; Skybox horizontal scroll (pre-masked & $03FF)
cb_hdma_sky_vofs:       .res 2          ; Skybox vertical scroll bias
cb_hdma_cx_inv_bias:    .res 2          ; Precomputed (128 + car_x)
cb_hdma_curve_hi:       .res 2          ; Precomputed (|curve| & $FF) << 8 for 16-bit WRMPYA
cb_hdma_curve_neg:      .res 2          ; 1 if curve < 0, else 0
cb_hdma_sep_step:       .res 2          ; Exact 8.8 fixed-point per-line half_sep increment
cb_hdma_r0_sep_on:      .res 2          ; 0 if road_ctrl == CB_ROAD_R0, else 1
cb_hdma_r1_on:          .res 2          ; 1 if road_ctrl >= CB_ROAD_R1, else 0
cb_hdma_win1_on:        .res 2          ; 1 if Window 1 active on road lines, else 0
cb_hdma_r0_vbase:       .res 4          ; +0 light, +2 dark (CB_BG2_ROAD0_* - 17 - horz_y)
cb_hdma_r1_vconst:      .res 4          ; +0 light, +2 dark ((CB_BG3_ROAD1_* - 17 - horz_y) & $03FF)
cb_hdma_gnd_cols:       .res 4          ; +0 gnd_lt, +2 gnd_dk
cb_hdma_seg_end_dy2:    .res 2          ; Loop limit for road segment (96-horz_y)*2 or (192-horz_y)*2

; ==============================================================================
; RODATA: Static CH0 2x1 HDMA Mosaic Table & Road Perspective LUTs
; ==============================================================================
.segment "RODATA"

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

; Perspective stripe depth Z(dy) = 2560 / (dy + 8) for dy = 0..111 (112 words)
_cb_road_z_lut:
        .repeat 112, dy_i
            .word (2560 / (dy_i + 8))
        .endrepeat

; Perspective curve bend weight(dy) = ((111 - dy) * (111 - dy)) / 128 (0..96, 112 words)
_cb_road_curve_lut:
        .repeat 112, dy_i
            .word (((111 - dy_i) * (111 - dy_i)) / 128)
        .endrepeat

; ==============================================================================
; VBLANK Segment: Fast Buffer Switcher (Called Inside V=209 V-IRQ on Flip)
; ==============================================================================
.segment "VBLANK"

; ------------------------------------------------------------------------------
; cb_hdma_select_buffer
; Switches CH1..CH4 HDMA table pointers between cb_wram_hdma0 and cb_wram_hdma1.
; Preconditions: HDMAEN = $00 (inside V=209 V-IRQ or forced blank), DB = $80.
; In:       A (8-bit) = front_buf (0 -> cb_wram_hdma0, 1 -> cb_wram_hdma1)
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_hdma_select_buffer:
        RW_push set:a8i16
        and     #$01
        bne     @sel_buf1

        ldx     #.loword(cb_wram_hdma0 + CB_OUT_CH1_OFF)
        stx     A1T1L
        ldx     #.loword(cb_wram_hdma0 + CB_OUT_CH2_OFF)
        stx     A1T2L
        ldx     #.loword(cb_wram_hdma0 + CB_OUT_CH3_OFF)
        stx     A1T3L
        ldx     #.loword(cb_wram_hdma0 + CB_OUT_CH4_OFF)
        stx     A1T4L
        bra     @sel_done

@sel_buf1:
        ldx     #.loword(cb_wram_hdma1 + CB_OUT_CH1_OFF)
        stx     A1T1L
        ldx     #.loword(cb_wram_hdma1 + CB_OUT_CH2_OFF)
        stx     A1T2L
        ldx     #.loword(cb_wram_hdma1 + CB_OUT_CH3_OFF)
        stx     A1T3L
        ldx     #.loword(cb_wram_hdma1 + CB_OUT_CH4_OFF)
        stx     A1T4L
@sel_done:
        RW_pull
        rtl

; ==============================================================================
; CODE Segment: 5-Channel Init, Table Mirror & 60 Hz Dual-Road Table Builder
; ==============================================================================
.segment "CODE"

; ------------------------------------------------------------------------------
; cb_hdma_init
; Configures all 5 HDMA channels (CH0..CH4) pointing to static CH0 ROM table and
; WRAM double-buffer 0 (cb_wram_hdma0). Does not write HDMAEN (NMI arms $1F).
; Preconditions: Forced blank (HDMAEN = $00), DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_hdma_init:
        RW_push set:a8i16
        stz     HDMAEN

        ; CH0: BG1HOFS/BG1VOFS Mode 3 (static ROM 2x1 mosaic table)
        HDMA_set_absolute 0, HDMA_TRANS_2_LLHH, BG1HOFS, cb_hdma_ch0_mosaic
        ; CH1: BG2HOFS/BG2VOFS Mode 3 (skybox + Road 0)
        HDMA_set_absolute 1, HDMA_TRANS_2_LLHH, BG2HOFS, (cb_wram_hdma0 + CB_OUT_CH1_OFF)
        ; CH2: BG3HOFS/BG3VOFS Mode 3 (pinned HUD + Road 1)
        HDMA_set_absolute 2, HDMA_TRANS_2_LLHH, BG3HOFS, (cb_wram_hdma0 + CB_OUT_CH2_OFF)
        ; CH3: CGADD/CGDATA Mode 3 (CGRAM[0] sky gradient + ground stripes)
        HDMA_set_absolute 3, HDMA_TRANS_2_LLHH, CGADD,   (cb_wram_hdma0 + CB_OUT_CH3_OFF)
        ; CH4: WH0/WH1 Mode 1 (Window 1 normal mask on BG2 for dual-road merges)
        HDMA_set_absolute 4, HDMA_TRANS_2_LH,   WH0,     (cb_wram_hdma0 + CB_OUT_CH4_OFF)

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_init_one_out_headers (internal helper — A8, I16)
; Writes valid HDMA block headers (16-line skip, 96-line upper, 96-line lower,
; $00 terminator) and safe defaults into one CB_OUT buffer in Bank $70.
; In:       X (16-bit) = CB_SRAM_OUT0_OFF ($0600) or CB_SRAM_OUT1_OFF ($1100)
; Preconditions: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_init_one_out_headers:
        RW_push set:a8i16
        phb
        lda     #$70
        pha
        plb                                     ; DB = $70 (FX3 SRAM)

        ; Zero the entire 2,752-byte HDMA region first
        RW a16
        txy                                     ; Y = out_base
        ldx     #$0000
        lda     #$0000
@zero_loop:
        sta     a:$0000,y
        iny
        iny
        inx
        inx
        cpx     #CB_HDMA_MIRROR_BYTES
        bcc     @zero_loop

        ; Restore base into X for header writes
        tya
        sec
        sbc     #CB_HDMA_MIRROR_BYTES
        tax
        RW a8

        ; --- CH1 ($0000), CH2 ($0310), CH3 ($0620) Mode 3 headers ---
        lda     #16
        sta     a:CB_OUT_CH1_OFF + 0,x
        sta     a:CB_OUT_CH2_OFF + 0,x
        sta     a:CB_OUT_CH3_OFF + 0,x
        lda     #($80 | 96)
        sta     a:CB_OUT_CH1_OFF + 5,x
        sta     a:CB_OUT_CH1_OFF + 390,x
        sta     a:CB_OUT_CH2_OFF + 5,x
        sta     a:CB_OUT_CH2_OFF + 390,x
        sta     a:CB_OUT_CH3_OFF + 5,x
        sta     a:CB_OUT_CH3_OFF + 390,x
        stz     a:CB_OUT_CH1_OFF + CB_HDMA_MODE3_END_OFF,x
        stz     a:CB_OUT_CH2_OFF + CB_HDMA_MODE3_END_OFF,x
        stz     a:CB_OUT_CH3_OFF + CB_HDMA_MODE3_END_OFF,x

        ; --- CH4 ($0930) Mode 1 headers + disabled Window 1 (WH0=$FF, WH1=$00) ---
        lda     #16
        sta     a:CB_OUT_CH4_OFF + 0,x
        lda     #$FF
        sta     a:CB_OUT_CH4_OFF + 1,x
        stz     a:CB_OUT_CH4_OFF + 2,x
        lda     #($80 | 96)
        sta     a:CB_OUT_CH4_OFF + 3,x
        sta     a:CB_OUT_CH4_OFF + 196,x
        stz     a:CB_OUT_CH4_OFF + CB_HDMA_MODE1_END_OFF,x

        ; Fill all 192 CH4 lines with disabled window ($FF, $00)
        RW a16
        txa
        clc
        adc     #(CB_OUT_CH4_OFF + 4)
        tay
        ldx     #96
        lda     #$00FF                          ; lo=$FF (WH0), hi=$00 (WH1)
@ch4_lo:
        sta     a:$0000,y
        iny
        iny
        dex
        bne     @ch4_lo
        iny                                     ; Skip byte 196 ($80|96)
        ldx     #96
@ch4_hi:
        sta     a:$0000,y
        iny
        iny
        dex
        bne     @ch4_hi

        plb
        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_hdma_init_empty_tables
; Initializes valid headers and safe defaults in CB_OUT0, CB_OUT1, cb_wram_hdma0,
; and cb_wram_hdma1 during boot.
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_hdma_init_empty_tables:
        RW_push set:a8i16
        ldx     #CB_SRAM_OUT0_OFF
        jsr     _cb_init_one_out_headers
        ldx     #CB_SRAM_OUT1_OFF
        jsr     _cb_init_one_out_headers

        lda     #$00
        jsl     cb_hdma_mirror_sram_to_wram
        lda     #$01
        jsl     cb_hdma_mirror_sram_to_wram

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_hdma_mirror_sram_to_wram
; Copies 2,752 B ($0AC0) of CH1..CH4 HDMA tables from Bank $70 CB_OUT[buf] into
; EXRAM ($7F) cb_wram_hdma[buf] via General DMA Channel 6 (DMA6_ON = $40) ->
; WMDATA ($2180) (~16 scanlines = 1.02 ms; saves ~93 sl vs CPU copy loop).
; Channel 6 is strictly independent from HDMA CH0..CH4 ($1F) & VBlank DMA7 ($80).
; In:       A (8-bit) = buffer index (0 -> OUT0/wram0, 1 -> OUT1/wram1)
; Preconditions: GSU_SCMR = $00 (RAN/RON cleared), DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_hdma_mirror_sram_to_wram:
        RW_push set:a8i16
        and     #$01
        bne     @mirror_buf1

        ; Source: CB_OUT0 ($70:0600) -> Dest: cb_wram_hdma0 ($7F:0000)
        ldx     #CB_SRAM_OUT0_OFF
        stx     A1T6L
        ldx     #.loword(cb_wram_hdma0)
        bra     @do_dma6

@mirror_buf1:
        ; Source: CB_OUT1 ($70:1100) -> Dest: cb_wram_hdma1 ($7F:0B00)
        ldx     #CB_SRAM_OUT1_OFF
        stx     A1T6L
        ldx     #.loword(cb_wram_hdma1)

@do_dma6:
        stx     WMADDL                          ; WRAM EXRAM ($7F) low/mid offset
        lda     #$01
        sta     WMADDH                          ; WRAM bank $7F (bit 0 = 1)
        lda     #^CB_OUT0_LONG                  ; Bank $70 (FX3 SRAM)
        sta     A1B6
        ldx     #((<WMDATA << 8) | DMA_DIR_MEM_TO_PPU | DMA_TRANS_1 | DMA_INCREMENT)
        stx     DMAP6                           ; DMAP6 = $00, BBAD6 = $80 (<WMDATA)
        ldx     #CB_HDMA_MIRROR_BYTES           ; $0AC0 = 2,752 bytes
        stx     DAS6L
        lda     #DMA6_ON                        ; Trigger Channel 6 DMA ($40)
        sta     MDMAEN
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_hdma_build_dual_road
; Populates all 192 active scanlines of CH1 (BG2 Skybox + Road 0), CH2 (BG3 HUD
; + Road 1), CH3 (CGRAM[0] Sky Gradient + Ground Stripes), and CH4 (Window 1
; WH0/WH1 BG2 inner-curb merge mask) into CB_OUT[back_buf] from CannonballSceneDesc
; + cb_backdrop_cur, then mirrors CB_OUT[back_buf] -> cb_wram_hdma[back_buf].
;
; Reads from CannonballSceneDesc ($70:0200):
;   - back_buf      (0 or 1)
;   - road_pos_lo   (stripe alternation phase)
;   - road_ctrl     (CB_ROAD_R0, CB_ROAD_BOTH_P0/P1, CB_ROAD_R0_SPLIT, etc.)
;   - road_width    (0=3-lane, $D4=6-lane merge with CH4 mask, >=$EC=split road)
;   - car_x         (signed car horizontal offset)
;   - horizon_y     (target horizon scanline, clamped 48..144, typically 80)
;   - road_data_off (signed curve strength -32..+32 for Swarm 1 test harness)
;   - sky_hscroll   (BG2 skybox horizontal scroll)
;   - sky_vscroll   (BG2 skybox vertical bias)
;
; Preconditions: GSU_SCMR = $00 (RAN/RON cleared), DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_hdma_build_dual_road:
        RW_push set:a8i16
        phb                                     ; Save DB ($80); inner loops use DB = $7F

        ; Read inputs from CannonballSceneDesc ($70:0200) & snapshot backdrop into ZP
        RW a16
        lda     f:CB_DESC_LONG + CannonballSceneDesc::back_buf
        and     #$0001
        beq     @use_out0
        lda     #.loword(cb_wram_hdma1)
        bra     @got_out_base
@use_out0:
        lda     #.loword(cb_wram_hdma0)
@got_out_base:
        sta     z:cb_hdma_out_base

        lda     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_lo
        sta     z:cb_hdma_road_pos
        lda     f:CB_DESC_LONG + CannonballSceneDesc::sky_hscroll
        and     #$03FF
        sta     z:cb_hdma_sky_hofs
        lda     f:CB_DESC_LONG + CannonballSceneDesc::sky_vscroll
        sta     z:cb_hdma_sky_vofs

        ; Snapshot off-road ground stripe colors into ZP before switching DB to $7F
        lda     a:cb_backdrop_cur + CB_BD_GND_LIGHT
        sta     z:cb_hdma_gnd_cols + 0
        lda     a:cb_backdrop_cur + CB_BD_GND_DARK
        sta     z:cb_hdma_gnd_cols + 2

        ; Clamp horizon_y to even [80..152] so both Y<96 & Y>=96 segments are exact 2-line pairs
        lda     f:CB_DESC_LONG + CannonballSceneDesc::horizon_y
        cmp     #80
        bcs     @horz_min_ok
        lda     #80
@horz_min_ok:
        cmp     #152
        bcc     @horz_max_ok
        lda     #152
@horz_max_ok:
        and     #$FFFE
        sta     z:cb_hdma_horz_y

        ; Precompute loop-invariant road VOFS bases, inverted center bias, DDA & flags
        lda     #128
        clc
        adc     f:CB_DESC_LONG + CannonballSceneDesc::car_x
        sta     z:cb_hdma_cx_inv_bias           ; base_inv = (128 + car_x) - curve_dx

        lda     #(CB_BG2_ROAD0_LIGHT_Y - CB_ACTIVE_START_V)
        sec
        sbc     z:cb_hdma_horz_y
        sta     z:cb_hdma_r0_vbase + 0
        clc
        adc     #CB_BG2_ROAD0_ROWS
        sta     z:cb_hdma_r0_vbase + 2

        lda     #(CB_BG3_ROAD1_LIGHT_Y - CB_ACTIVE_START_V)
        sec
        sbc     z:cb_hdma_horz_y
        and     #$03FF
        sta     z:cb_hdma_r1_vconst + 0
        lda     #(CB_BG3_ROAD1_LIGHT_Y + CB_BG3_ROAD1_ROWS - CB_ACTIVE_START_V)
        sec
        sbc     z:cb_hdma_horz_y
        and     #$03FF
        sta     z:cb_hdma_r1_vconst + 2

        stz     z:cb_hdma_curve_neg
        lda     f:CB_DESC_LONG + CannonballSceneDesc::road_data_off
        bpl     @curve_abs_ok
        eor     #$FFFF
        inc     a
        inc     z:cb_hdma_curve_neg
@curve_abs_ok:
        and     #$00FF
        xba                                     ; |curve| in high byte for 16-bit WRMPYA
        sta     z:cb_hdma_curve_hi

        ; Exact 8.8 fixed-point linear DDA for half_sep(dy) = (road_width * hw(dy)) >> 8:
        ;   sep_fp(0)    = road_width * 10 = (rw << 3) + (rw << 1)
        ;   sep_step_fp  = (road_width * 198) >> 8   [198/256 == 86/111 exact slope!]
        lda     f:CB_DESC_LONG + CannonballSceneDesc::road_width
        sta     z:cb_hdma_tmp                   ; hold road_width
        asl     a                               ; rw * 2
        sta     z:cb_hdma_sep_fp
        asl     a                               ; rw * 4
        asl     a                               ; rw * 8
        clc
        adc     z:cb_hdma_sep_fp                ; rw * 10 (exact 8.8 fp start!)
        sta     z:cb_hdma_sep_fp

        lda     z:cb_hdma_tmp
        and     #$00FF
        ora     #($C6 << 8)                     ; $C6 = 198 in high byte (WRMPYB)
        sta     f:WRMPYA
        nop
        nop
        nop
        nop
        lda     f:RDMPYL
        xba
        and     #$00FF
        ldx     z:cb_hdma_tmp
        cpx     #$0100
        bcc     @sep_step_ok
        clc
        adc     #198                            ; + 198 if road_width >= $0100
@sep_step_ok:
        sta     z:cb_hdma_sep_step

        stz     z:cb_hdma_r0_sep_on
        lda     f:CB_DESC_LONG + CannonballSceneDesc::road_ctrl
        cmp     #CB_ROAD_R0
        beq     @chk_r1_flag
        inc     z:cb_hdma_r0_sep_on
@chk_r1_flag:
        stz     z:cb_hdma_r1_on
        cmp     #CB_ROAD_R1
        bcc     @chk_win1_flag
        inc     z:cb_hdma_r1_on
@chk_win1_flag:
        stz     z:cb_hdma_win1_on
        cmp     #CB_ROAD_BOTH_P0
        bcc     @flags_ready
        lda     z:cb_hdma_tmp                   ; road_width
        beq     @flags_ready
        cmp     #$00EC
        bcs     @flags_ready
        inc     z:cb_hdma_win1_on
@flags_ready:

        ; Switch DB = $7F (EXRAM) for fast 16-bit indexed writes (IRQs/NMI force DB=$80)
        RW a8
        lda     #$7F
        pha
        plb

        ; Ensure block headers & terminators are valid in cb_wram_hdma[back_buf] ($7F)
        ldx     z:cb_hdma_out_base
        lda     #16
        sta     a:CB_OUT_CH1_OFF + 0,x
        sta     a:CB_OUT_CH2_OFF + 0,x
        sta     a:CB_OUT_CH3_OFF + 0,x
        sta     a:CB_OUT_CH4_OFF + 0,x
        lda     #$FF
        sta     a:CB_OUT_CH4_OFF + 1,x
        stz     a:CB_OUT_CH4_OFF + 2,x
        lda     #($80 | 96)
        sta     a:CB_OUT_CH1_OFF + 5,x
        sta     a:CB_OUT_CH1_OFF + 390,x
        sta     a:CB_OUT_CH2_OFF + 5,x
        sta     a:CB_OUT_CH2_OFF + 390,x
        sta     a:CB_OUT_CH3_OFF + 5,x
        sta     a:CB_OUT_CH3_OFF + 390,x
        sta     a:CB_OUT_CH4_OFF + 3,x
        sta     a:CB_OUT_CH4_OFF + 196,x
        stz     a:CB_OUT_CH1_OFF + CB_HDMA_MODE3_END_OFF,x
        stz     a:CB_OUT_CH2_OFF + CB_HDMA_MODE3_END_OFF,x
        stz     a:CB_OUT_CH3_OFF + CB_HDMA_MODE3_END_OFF,x
        stz     a:CB_OUT_CH4_OFF + CB_HDMA_MODE1_END_OFF,x

        ; Enter pure A16 mode for all 192 scanlines (ZERO SEP/REP inside loops!)
        RW a16
        stz     z:cb_hdma_y
        lda     z:cb_hdma_out_base
        clc
        adc     #4                              ; Y=0 offset in Mode 1 table (CH4)
        tay                                     ; Y = running Mode 1 table offset
        lda     z:cb_hdma_out_base
        clc
        adc     #6                              ; Y=0 offset in Mode 3 tables (CH1/2/3)
        tax                                     ; X = running Mode 3 table offset

        ; Fast-path branchless sky fill for standard OutRun horizon (horz_y==80, sky_vofs==0)
        lda     z:cb_hdma_horz_y
        cmp     #80
        bne     @sky_loop
        lda     z:cb_hdma_sky_vofs
        bne     @sky_loop
        jsr     _cb_hdma_sky_fast80
        brl     @sky_done

; ------------------------------------------------------------------------------
; GENERAL SKY LOOP: Y = 0 .. horizon_y - 1 (pure A16, DB = $7F)
; ------------------------------------------------------------------------------
@sky_loop:
        lda     z:cb_hdma_y
        cmp     #96
        bne     @sky_no_split
        inx
        iny
@sky_no_split:
        ; sky_dist = horz_y - Y
        lda     z:cb_hdma_horz_y
        sec
        sbc     z:cb_hdma_y
        sta     z:cb_hdma_tmp

        ; --- CH1 (BG2 Skybox) ---
        lda     #64
        sec
        sbc     z:cb_hdma_tmp
        clc
        adc     z:cb_hdma_sky_vofs
        bpl     @sky_row_pos
        lda     #$0000
@sky_row_pos:
        cmp     #63
        bcc     @sky_row_ok
        lda     #63
@sky_row_ok:
        sec
        sbc     #CB_ACTIVE_START_V
        sec
        sbc     z:cb_hdma_y
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 2,x
        lda     z:cb_hdma_sky_hofs
        sta     a:CB_OUT_CH1_OFF + 0,x

        ; --- CH2 (BG3): Y=0..23 HUD (prio 1), Y>=24 blank prio 0 ---
        stz     a:CB_OUT_CH2_OFF + 0,x
        lda     z:cb_hdma_y
        cmp     #24
        bcs     @sky_bg3_blank
        lda     #(.loword(-CB_ACTIVE_START_V) & $03FF)
        sta     a:CB_OUT_CH2_OFF + 2,x
        bra     @sky_ch3
@sky_bg3_blank:
        lda     #(CB_BG3_ROAD1_BLANK_Y - CB_ACTIVE_START_V)
        sec
        sbc     z:cb_hdma_y
        and     #$03FF
        sta     a:CB_OUT_CH2_OFF + 2,x

@sky_ch3:
        ; --- CH3 (CGRAM[0] Sky Gradient) ---
        stz     a:CB_OUT_CH3_OFF + 0,x
        lda     z:cb_hdma_tmp
        cmp     #12
        bcc     @sky_c_horz
        cmp     #26
        bcc     @sky_c_low
        cmp     #42
        bcc     @sky_c_mid
        cmp     #58
        bcc     @sky_c_up
        lda     f:cb_backdrop_cur + CB_BD_SKY_TOP
        bra     @sky_c_wr
@sky_c_up:
        lda     f:cb_backdrop_cur + CB_BD_SKY_UPPER_MID
        bra     @sky_c_wr
@sky_c_mid:
        lda     f:cb_backdrop_cur + CB_BD_SKY_MID
        bra     @sky_c_wr
@sky_c_low:
        lda     f:cb_backdrop_cur + CB_BD_SKY_LOWER_MID
        bra     @sky_c_wr
@sky_c_horz:
        lda     f:cb_backdrop_cur + CB_BD_SKY_HORIZON
@sky_c_wr:
        sta     a:CB_OUT_CH3_OFF + 2,x

        ; --- CH4 (Window 1 OFF above horizon: WH0=$FF, WH1=$00) ---
        lda     #$00FF
        sta     a:CB_OUT_CH4_OFF + 0,y

        iny
        iny
        inx
        inx
        inx
        inx
        inc     z:cb_hdma_y
        lda     z:cb_hdma_y
        cmp     z:cb_hdma_horz_y
        bcs     @sky_done
        brl     @sky_loop
@sky_done:

        ; Save running Mode 3 & Mode 1 offsets & run Road loop in 2 split-free segments
        stx     z:cb_hdma_m3_off
        sty     z:cb_hdma_m1_off
        stz     z:cb_hdma_dy2

        ; If horz_y < 96, run segment 1 (Y = horz_y..95), then skip byte 96, then segment 2 (96..191)
        lda     z:cb_hdma_horz_y
        cmp     #96
        bcs     @road_seg2_setup
        lda     #96
        sec
        sbc     z:cb_hdma_horz_y
        asl     a
        sta     z:cb_hdma_seg_end_dy2
        jsr     _cb_hdma_road_segment
        ; Skip 1-byte second-half header ($80|96) at Y == 96!
        inc     z:cb_hdma_m3_off
        inc     z:cb_hdma_m1_off

@road_seg2_setup:
        lda     #CB_SCREEN_H
        sec
        sbc     z:cb_hdma_horz_y
        asl     a
        sta     z:cb_hdma_seg_end_dy2
        jsr     _cb_hdma_road_segment

@build_done:
        RW a8
        plb
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_hdma_sky_fast80 (internal fast A16 leaf, DB = $7F, X = m3_off, Y = m1_off)
; Branchless 80-line sky fill for horz_y == 80, sky_vofs == 0 (~18 scanlines!):
;   Y =  0..15: BG2VOFS = (-17-Y), BG3 HUD (-17), SKY_TOP, WH=$00FF
;   Y = 16..23: BG2VOFS = -33,     BG3 HUD (-17), SKY_TOP(16..21) / UP(22..23)
;   Y = 24..79: BG2VOFS = -33,     BG3 blank (231-Y), UP/MID/LO/HORZ bands
; Returns with X = m3_off + 80*4, Y = m1_off + 80*2.
; ------------------------------------------------------------------------------
_cb_hdma_sky_fast80:
        RW_assume a16i16
        ; Pre-fill CH4 ($00FF) for all 80 sky lines in a tight 4x-unrolled loop!
        lda     #$00FF
        ldx     #20
@sf_ch4:
        sta     a:CB_OUT_CH4_OFF + 0,y
        sta     a:CB_OUT_CH4_OFF + 2,y
        sta     a:CB_OUT_CH4_OFF + 4,y
        sta     a:CB_OUT_CH4_OFF + 6,y
        iny
        iny
        iny
        iny
        iny
        iny
        iny
        iny
        dex
        bne     @sf_ch4
        sty     z:cb_hdma_m1_off                ; Save Y = m1_off + 160!

        ; Restore X = m3_off (out_base + 6)
        lda     z:cb_hdma_out_base
        clc
        adc     #6
        tax

        ; --- Band A: Y = 0..15 (16 lines): clamped sky_row=0, HUD VOFS=-17, SKY_TOP ---
        lda     #(.loword(-CB_ACTIVE_START_V) & $03FF)
        sta     z:cb_hdma_tmp                   ; running BG2VOFS (-17 .. -32)
        lda     f:cb_backdrop_cur + CB_BD_SKY_TOP
        sta     z:cb_hdma_tmp2                  ; current sky color
        ldy     #16
@sf_a:
        lda     z:cb_hdma_sky_hofs
        sta     a:CB_OUT_CH1_OFF + 0,x
        lda     z:cb_hdma_tmp
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 2,x
        dec     z:cb_hdma_tmp
        stz     a:CB_OUT_CH2_OFF + 0,x
        lda     #(.loword(-CB_ACTIVE_START_V) & $03FF)
        sta     a:CB_OUT_CH2_OFF + 2,x
        stz     a:CB_OUT_CH3_OFF + 0,x
        lda     z:cb_hdma_tmp2
        sta     a:CB_OUT_CH3_OFF + 2,x
        inx
        inx
        inx
        inx
        dey
        bne     @sf_a

        ; --- Band B: Y = 16..21 (6 lines): BG2VOFS=-33, HUD VOFS=-17, SKY_TOP ---
        ldy     #6
        jsr     _cb_sf_hud_run

        ; --- Band C: Y = 22..23 (2 lines): BG2VOFS=-33, HUD VOFS=-17, SKY_UPPER_MID ---
        lda     f:cb_backdrop_cur + CB_BD_SKY_UPPER_MID
        sta     z:cb_hdma_tmp2
        ldy     #2
        jsr     _cb_sf_hud_run

        ; --- Bands D..G: Y = 24..79 (56 lines): BG2VOFS=-33, BG3 blank (231-Y) ---
        lda     #(CB_BG3_ROAD1_BLANK_Y - CB_ACTIVE_START_V - 24)
        sta     z:cb_hdma_tmp                   ; running BG3 blank VOFS (207 down to 152)

        ; Y = 24..37 (14 lines): SKY_UPPER_MID (already in cb_hdma_tmp2!)
        ldy     #14
        jsr     _cb_sf_blank_run
        ; Y = 38..53 (16 lines): SKY_MID
        lda     f:cb_backdrop_cur + CB_BD_SKY_MID
        sta     z:cb_hdma_tmp2
        ldy     #16
        jsr     _cb_sf_blank_run
        ; Y = 54..67 (14 lines): SKY_LOWER_MID
        lda     f:cb_backdrop_cur + CB_BD_SKY_LOWER_MID
        sta     z:cb_hdma_tmp2
        ldy     #14
        jsr     _cb_sf_blank_run
        ; Y = 68..79 (12 lines): SKY_HORIZON
        lda     f:cb_backdrop_cur + CB_BD_SKY_HORIZON
        sta     z:cb_hdma_tmp2
        ldy     #12
        jsr     _cb_sf_blank_run

        ldy     z:cb_hdma_m1_off                ; Return Y = m1_off + 160, X = m3_off + 320
        rts

_cb_sf_hud_run:
        RW_assume a16i16
        lda     z:cb_hdma_sky_hofs
        sta     a:CB_OUT_CH1_OFF + 0,x
        lda     #(.loword(-33) & $03FF)
        sta     a:CB_OUT_CH1_OFF + 2,x
        stz     a:CB_OUT_CH2_OFF + 0,x
        lda     #(.loword(-CB_ACTIVE_START_V) & $03FF)
        sta     a:CB_OUT_CH2_OFF + 2,x
        stz     a:CB_OUT_CH3_OFF + 0,x
        lda     z:cb_hdma_tmp2
        sta     a:CB_OUT_CH3_OFF + 2,x
        inx
        inx
        inx
        inx
        dey
        bne     _cb_sf_hud_run
        rts

_cb_sf_blank_run:
        RW_assume a16i16
        lda     z:cb_hdma_sky_hofs
        sta     a:CB_OUT_CH1_OFF + 0,x
        lda     #(.loword(-33) & $03FF)
        sta     a:CB_OUT_CH1_OFF + 2,x
        stz     a:CB_OUT_CH2_OFF + 0,x
        lda     z:cb_hdma_tmp
        and     #$03FF
        sta     a:CB_OUT_CH2_OFF + 2,x
        dec     z:cb_hdma_tmp
        stz     a:CB_OUT_CH3_OFF + 0,x
        lda     z:cb_hdma_tmp2
        sta     a:CB_OUT_CH3_OFF + 2,x
        inx
        inx
        inx
        inx
        dey
        bne     _cb_sf_blank_run
        rts

; ------------------------------------------------------------------------------
; _cb_hdma_road_segment (internal fast A16 leaf, DB = $7F)
; Emits road lines in 2-line pairs from z:cb_hdma_dy2 to z:cb_hdma_seg_end_dy2:
;   - 1 overlapped curve multiply + 1 Window 1 clamp per 2-line pair (56x total)
;   - Exact per-scanline 8.8 DDA half_sep, exact per-scanline stripe Z(dy),
;     exact per-scanline BG2VOFS, BG3VOFS, CH3 ground color, R0/R1 HOFS!
; ------------------------------------------------------------------------------
_cb_hdma_road_segment:
        RW_assume a16i16
@rd_pair:
        ; 1) Kick off single overlapped HW Multiply for curve_dx once per 2-line pair
        ldx     z:cb_hdma_dy2
        lda     f:_cb_road_curve_lut,x
        ora     z:cb_hdma_curve_hi
        sta     f:WRMPYA

        ; 2) While Mult runs: compute exact per-line stripes for dy (bit 0) & dy+1 (bit 1)
        ;    and step 8.8 DDA half_sep_0 (for dy) -> cb_hdma_half_sep
        lda     z:cb_hdma_sep_fp
        pha
        clc
        adc     z:cb_hdma_sep_step
        sta     z:cb_hdma_sep_fp
        pla
        xba
        and     #$00FF
        sta     z:cb_hdma_half_sep              ; half_sep for line 0 (dy)

        lda     f:_cb_road_z_lut,x
        clc
        adc     z:cb_hdma_road_pos
        and     #$0020
        sta     z:cb_hdma_tmp                   ; line 0 stripe (0 or $20)

        lda     f:_cb_road_z_lut+2,x
        clc
        adc     z:cb_hdma_road_pos
        and     #$0020
        sta     z:cb_hdma_tmp2                  ; line 1 stripe (0 or $20)

        ; 3) Read Mult -> curve_dx -> base_inv = (128 + car_x) - curve_dx
        lda     f:RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        ldx     z:cb_hdma_curve_neg
        bne     @rd_cneg
        eor     #$FFFF
        sec
        adc     z:cb_hdma_cx_inv_bias
        bra     @rd_binv_ok
@rd_cneg:
        clc
        adc     z:cb_hdma_cx_inv_bias
@rd_binv_ok:
        sta     z:cb_hdma_base_inv

        ; 4) Write CH4 (Window 1 WH0/WH1) for BOTH lines in the pair!
        ldy     z:cb_hdma_m1_off
        lda     z:cb_hdma_win1_on
        beq     @rd_w1_off
        lda     #256
        sec
        sbc     z:cb_hdma_base_inv
        bpl     @rd_w1_pos
        lda     #$0000
        bra     @rd_w1_set
@rd_w1_pos:
        cmp     #256
        bcs     @rd_w1_off
@rd_w1_set:
        ora     #$FF00
        bra     @rd_w1_wr
@rd_w1_off:
        lda     #$00FF
@rd_w1_wr:
        sta     a:CB_OUT_CH4_OFF + 0,y
        sta     a:CB_OUT_CH4_OFF + 2,y
        iny
        iny
        iny
        iny
        sty     z:cb_hdma_m1_off

        ; ======================================================================
        ; LINE 0 (dy): write CH3, CH1 VOFS/HOFS, CH2 VOFS/HOFS at offset +0/+2
        ; ======================================================================
        ldx     z:cb_hdma_m3_off
        stz     a:CB_OUT_CH3_OFF + 0,x
        lda     z:cb_hdma_tmp
        bne     @l0_dark
        lda     z:cb_hdma_gnd_cols + 0
        sta     a:CB_OUT_CH3_OFF + 2,x
        lda     z:cb_hdma_dy2
        lsr     a
        clc
        adc     z:cb_hdma_r0_vbase + 0
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 2,x
        lda     z:cb_hdma_r1_vconst + 0
        bra     @l0_r1
@l0_dark:
        lda     z:cb_hdma_gnd_cols + 2
        sta     a:CB_OUT_CH3_OFF + 2,x
        lda     z:cb_hdma_dy2
        lsr     a
        clc
        adc     z:cb_hdma_r0_vbase + 2
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 2,x
        lda     z:cb_hdma_r1_vconst + 2
@l0_r1:
        ldy     z:cb_hdma_r1_on
        beq     @l0_r1_off
        sta     a:CB_OUT_CH2_OFF + 2,x
        lda     z:cb_hdma_base_inv
        sec
        sbc     z:cb_hdma_half_sep
        and     #$03FF
        sta     a:CB_OUT_CH2_OFF + 0,x
        bra     @l0_r0h
@l0_r1_off:
        stz     a:CB_OUT_CH2_OFF + 0,x
        lda     #(CB_BG3_ROAD1_BLANK_Y - CB_ACTIVE_START_V)
        sec
        sbc     z:cb_hdma_horz_y
        sta     z:cb_hdma_tmp
        lda     z:cb_hdma_dy2
        lsr     a
        eor     #$FFFF
        sec
        adc     z:cb_hdma_tmp
        and     #$03FF
        sta     a:CB_OUT_CH2_OFF + 2,x
@l0_r0h:
        lda     z:cb_hdma_base_inv
        ldy     z:cb_hdma_r0_sep_on
        beq     @l0_r0h_wr
        clc
        adc     z:cb_hdma_half_sep
@l0_r0h_wr:
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 0,x

        ; ======================================================================
        ; LINE 1 (dy+1): step 8.8 DDA half_sep, write at offset +4/+6 (X unchanged!)
        ; ======================================================================
        lda     z:cb_hdma_sep_fp
        pha
        clc
        adc     z:cb_hdma_sep_step
        sta     z:cb_hdma_sep_fp
        pla
        xba
        and     #$00FF
        sta     z:cb_hdma_half_sep              ; exact half_sep for line 1 (dy+1)

        stz     a:CB_OUT_CH3_OFF + 4,x
        lda     z:cb_hdma_tmp2
        bne     @l1_dark
        lda     z:cb_hdma_gnd_cols + 0
        sta     a:CB_OUT_CH3_OFF + 6,x
        lda     z:cb_hdma_dy2
        lsr     a
        sec                                     ; +1 for dy+1!
        adc     z:cb_hdma_r0_vbase + 0
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 6,x
        lda     z:cb_hdma_r1_vconst + 0
        bra     @l1_r1
@l1_dark:
        lda     z:cb_hdma_gnd_cols + 2
        sta     a:CB_OUT_CH3_OFF + 6,x
        lda     z:cb_hdma_dy2
        lsr     a
        sec                                     ; +1 for dy+1!
        adc     z:cb_hdma_r0_vbase + 2
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 6,x
        lda     z:cb_hdma_r1_vconst + 2
@l1_r1:
        ldy     z:cb_hdma_r1_on
        beq     @l1_r1_off
        sta     a:CB_OUT_CH2_OFF + 6,x
        lda     z:cb_hdma_base_inv
        sec
        sbc     z:cb_hdma_half_sep
        and     #$03FF
        sta     a:CB_OUT_CH2_OFF + 4,x
        bra     @l1_r0h
@l1_r1_off:
        stz     a:CB_OUT_CH2_OFF + 4,x
        lda     #(CB_BG3_ROAD1_BLANK_Y - CB_ACTIVE_START_V - 1)
        sec
        sbc     z:cb_hdma_horz_y
        sta     z:cb_hdma_tmp
        lda     z:cb_hdma_dy2
        lsr     a
        eor     #$FFFF
        sec
        adc     z:cb_hdma_tmp
        and     #$03FF
        sta     a:CB_OUT_CH2_OFF + 6,x
@l1_r0h:
        lda     z:cb_hdma_base_inv
        ldy     z:cb_hdma_r0_sep_on
        beq     @l1_r0h_wr
        clc
        adc     z:cb_hdma_half_sep
@l1_r0h_wr:
        and     #$03FF
        sta     a:CB_OUT_CH1_OFF + 4,x

        ; Advance m3_off += 8, dy2 += 4
        txa
        clc
        adc     #8
        sta     z:cb_hdma_m3_off
        lda     z:cb_hdma_dy2
        clc
        adc     #4
        sta     z:cb_hdma_dy2
        cmp     z:cb_hdma_seg_end_dy2
        bcs     @rd_seg_done
        brl     @rd_pair
@rd_seg_done:
        rts
