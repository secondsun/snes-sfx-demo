; ==============================================================================
; cb_road_proj.i — Top-Level FX3 ORoad Scanline Projector & 4-Channel HDMA Engine
;
; Entry point:
;   function cb_road_render_frame
;
; Allowed shared X-GSU imports ONLY:
;   ../common/{stack,function,control,util}.i, ../gsu_maths/gsu_recip.i
;   + standalone cb_lmult from include/cb_abi.i.
; ==============================================================================

.ifndef ::__CB_ROAD_PROJ_DEFINED__
::__CB_ROAD_PROJ_DEFINED__ = 1

.ifndef ::__MBSFX_INC__
.include "libSFX.i"
.endif
.include "cb_abi.i"

; Prevent common/var.i from allocating unused 3D/RNC globals into GSURAM
.ifndef __VARS_DEFINED__
__VARS_DEFINED__ = 1
.endif

.include "../common/stack.i"
.include "../common/function.i"
.include "../common/control.i"
.include "../common/util.i"
.include "../gsu_maths/gsu_recip.i"

; ==============================================================================
; 1. Frozen CannonballSceneDesc::road_reserved (+$46..+$5F) Sub-Layout Offsets
; ==============================================================================
CB_DESC_HILL_DELTAS_OFF         = $0046 ; +$46..+$51: 6 signed words hill_deltas[0..5]
CB_DESC_HEIGHT_START_OFF        = $0052 ; +$52: uint16 height_start (0 -> $0100)
CB_DESC_HEIGHT_END_OFF          = $0054 ; +$54: uint16 height_end   (0 -> $0100)
CB_DESC_SKY_UPPER_MID_OFF       = $0056 ; +$56: uint16 sky_col_upper_mid (0 -> sky_col_top)
CB_DESC_SKY_LOWER_MID_OFF       = $0058 ; +$58: uint16 sky_col_lower_mid (0 -> sky_col_mid)
CB_DESC_SPLINE_LEN_OFF          = $005A ; +$5A: uint16 spline_len (0 -> 400)

; ==============================================================================
; 2. Bank $70 Road Scratch & CPU-Visible Alignment Tables ($70:C000..$70:FFFF)
; ==============================================================================
CB_ROAD_SCREEN_CX_OFF           = $C000 ; $70:C000..$70:C17F (192 signed words: active highway/road center X)
CB_ROAD_SCAN_ROWS_OFF           = $C180 ; $70:C180..$70:C23F (192 bytes: 0..255 or $FF sky)

; Internal word-aligned road projection scratch ($70:C240..$70:D7FF)
CB_SCR_SCAN_ROWS_W              = $C240 ; $70:C240..$70:C3BF (192 signed words: -1 or 0..255)
CB_SCR_CLIP_Y_W                 = $C3C0 ; $70:C3C0..$70:C53F (192 signed words: 0..192)
CB_SCR_SEC_LEN                  = $C540 ; $70:C540..$70:C54F (7 words: sec[0..6])
CB_SCR_ROAD_X                   = $C800 ; $70:C800..$70:CBFF (512 signed words: road_x)
CB_SCR_ROAD0_H                  = $CC00 ; $70:CC00..$70:CFFF (512 signed words: road0_h)
CB_SCR_ROAD1_H                  = $D000 ; $70:D000..$70:D3FF (512 signed words: road1_h)
CB_SCR_ROAD_Y                   = $D400 ; $70:D400..$70:D7FF (512 signed words: road_y)

; ==============================================================================
; 3. Ephemeral Bank $70 Zero-Page GSU Scratch ($70:0000..$70:007E, even offsets)
; ==============================================================================
CB_ZP_OUT_BASE                  = $0000
CB_ZP_HORIZON_SNES              = $0002
CB_ZP_SPLINE_BANK               = $0004
CB_ZP_SPLINE_ADDR               = $0006
CB_ZP_SPLINE_LEN                = $0008
CB_ZP_CX_DIST                   = $000A
CB_ZP_CY_DIST                   = $000C
CB_ZP_CXT_LO                    = $000E
CB_ZP_CXT_HI                    = $0010
CB_ZP_CYT_LO                    = $0012
CB_ZP_CYT_HI                    = $0014
CB_ZP_CURVE_START               = $0016
CB_ZP_CURVE_INC_OLD             = $0018
CB_ZP_CURVE_INC                 = $001A
CB_ZP_CURVE_END                 = $001C
CB_ZP_SCANLINE                  = $001E
CB_ZP_SPLINE_IDX                = $0020
CB_ZP_ITER_CNT                  = $0022
CB_ZP_TX                        = $0024
CB_ZP_TY                        = $0026
CB_ZP_D0_LO                     = $0028
CB_ZP_D0_HI                     = $002A
CB_ZP_D2_LO                     = $002C
CB_ZP_D2_HI                     = $002E
CB_ZP_D1                        = $0030
CB_ZP_CPE_LO                    = $0032
CB_ZP_CPE_HI                    = $0034
CB_ZP_TH_LO                     = $0036
CB_ZP_TH_HI                     = $0038
CB_ZP_Y_PTR                     = $003A
CB_ZP_RECIP_85                  = $003C
CB_ZP_ROAD_CTRL                 = $003E
CB_ZP_ROAD_WIDTH                = $0040
CB_ZP_STRIPE_PHASE              = $0042
CB_ZP_SKY_HOFS                  = $0044
CB_ZP_SKY_VOFS                  = $0046
CB_ZP_SKY_UPPER_MID             = $0048
CB_ZP_SKY_LOWER_MID             = $004A
CB_ZP_ROW_IDX                   = $0056
CB_ZP_STRIPE_DARK               = $0058
CB_ZP_R1_ON                     = $005A
CB_ZP_WIN1_ON                   = $005C

; Sub-modules (reside in GSUCODE Bank $03)
.include "cb_road_math.i"
.include "cb_road_curve.i"
.include "cb_road_yclip.i"
.include "cb_road_hdma.i"

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; cb_road_render_frame
; Top-level FX3 ORoad scanline projector & 4-channel HDMA table generator.
; Reads CannonballSceneDesc at $70:0200, computes road_x, road0_h, road1_h,
; road_y, horizon_snes_y, clip_y[192] ($70:1C00), cb_road_screen_cx[192]
; ($70:C000), cb_road_scan_rows[192] ($70:C180), and populates CH1..CH4 HDMA
; tables + CB_OUT_HORIZON_Y_OFF in CB_OUT[back_buf] ($70:0600 or $70:1100).
; In:       CannonballSceneDesc populated at $70:0200
; Out:      Bank $70 CB_OUT[back_buf], clip_y[192], and road scratch populated
; Clobbers: r0..r9, r12, r13, r14, flags
; ------------------------------------------------------------------------------
function cb_road_render_frame
        ; Ensure RAMBR = Bank $70 ($00)
        ibt     r0, #$00
        ramb

        ; Latch & mask spline_bank (& $7F so $85..$8F -> $05..$0F and $48..$6F stay linear)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::spline_bank)
        iwt     r1, #$007F
        and     r1
        sms     (CB_ZP_SPLINE_BANK), r0

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::spline_addr)
        sms     (CB_ZP_SPLINE_ADDR), r0

        lm      r1, (CB_SRAM_DESC_OFF + CB_DESC_SPLINE_LEN_OFF)
        moves   r0, r1
        bne     @splen_ok
        nop
        iwt     r1, #400
@splen_ok:
        sms     (CB_ZP_SPLINE_LEN), r1

        ; 1. Project 512-entry horizontal curve road_x
        call    cb_road_setup_x_data

        ; 2. Compute Road 0 & Road 1 horizontal offsets in one fused cached pass
        ;    Road 0 (BG2) is LEFT (car_x + road_width), Road 1 (BG3) is RIGHT (car_x - road_width)
        ;    r1_inv = 1 for CB_ROAD_BOTH_P0_INV (5), CB_ROAD_BOTH_P1_INV (6), CB_ROAD_R1_SPLIT (8)
        lm      r5, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        sms     (CB_ZP_ROAD_CTRL), r5
        ibt     r3, #0
        ibt     r4, #CB_ROAD_BOTH_P0_INV
        from    r5
        cmp     r4
        beq     @r1_is_inv
        nop
        ibt     r4, #CB_ROAD_BOTH_P1_INV
        from    r5
        cmp     r4
        beq     @r1_is_inv
        nop
        ibt     r4, #CB_ROAD_R1_SPLIT
        from    r5
        cmp     r4
        bne     @r1_inv_ready
        nop
@r1_is_inv:
        ibt     r3, #1
@r1_inv_ready:
        lm      r6, (CB_SRAM_DESC_OFF + CannonballSceneDesc::car_x)
        lm      r4, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        from    r6
        to      r1
        add     r4                              ; r1 = car_x + road_width (Road 0 BG2 LEFT)
        from    r6
        to      r2
        sub     r4                              ; r2 = car_x - road_width (Road 1 BG3 RIGHT)
        call    cb_road_do_dual_offset

        ; 4. Project elevation road_y, horizon_snes_y, scan_rows[192], clip_y[192], screen_cx[192]
        call    cb_road_project_y_and_clip

        ; 5. Emit double-buffered CH1..CH4 HDMA tables into CB_OUT[back_buf]
        call    cb_road_emit_hdma

        return
endfunction

.endif ; __CB_ROAD_PROJ_DEFINED__
