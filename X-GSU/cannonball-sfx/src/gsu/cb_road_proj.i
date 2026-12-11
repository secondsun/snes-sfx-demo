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
; Persistent road curve & elevation cache ($70:C550..$70:C56F, invalidated at boot)
CB_SCR_X_CACHE_MAGIC            = $C550 ; $CB77 when CB_SCR_ROAD_X is valid
CB_SCR_Y_CACHE_MAGIC            = $C552 ; $CB77 when ROAD_Y/SCAN_ROWS_W/CLIP_Y_W valid
CB_SCR_CACHE_MAGIC_VAL          = $CB77
CB_SCR_PREV_SP_BANK             = $C554
CB_SCR_PREV_SP_ADDR             = $C556
CB_SCR_PREV_SP_LEN              = $C558
CB_SCR_PREV_RDOFF               = $C55A
CB_SCR_PREV_HSTART              = $C55C
CB_SCR_PREV_HEND                = $C55E
CB_SCR_PREV_HBASE               = $C560
CB_SCR_PREV_HD0                 = $C562 ; $C562..$C56D (6 words: hill_deltas[0..5])
CB_SCR_CACHED_HORZ              = $C56E ; Cached CB_ZP_HORIZON_SNES
CB_SCR_OFF_CACHE_MAGIC          = $C570 ; $CB77 when ROAD0_H / ROAD1_H are valid
CB_SCR_PREV_CO0                 = $C572 ; Cached (car_x + road_width)
CB_SCR_PREV_CO1                 = $C574 ; Cached (car_x - road_width)
CB_SCR_PREV_R1INV               = $C576 ; Cached r1_inv (0/1)
CB_SCR_PREV_RCTRL               = $C578 ; Cached road_ctrl (0..8)
CB_SCR_CACHED_RTOP              = $C57A ; Cached CB_ZP_ROAD_TOP (min(horizon_snes, crest_y))
CB_SCR_Y_KNOTS                  = $C580 ; $C580..$C58F (8 words: B-spline junction scanlines, 0 term)
CB_ROAD_Z_CLIP_Y                = $C600 ; $70:C600..$70:C6FF (256 bytes: per-z_half hill-crest clip ceiling)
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
CB_ZP_HFINAL_LO                 = $004C
CB_ZP_HFINAL_HI                 = $004E
CB_ZP_KNOT_PTR                  = $0050
CB_ZP_R0_ON                     = $0052
CB_ZP_ROW_IDX                   = $0056
CB_ZP_STRIPE_DARK               = $0058
CB_ZP_R1_ON                     = $005A
CB_ZP_WIN1_MODE                 = $005C
CB_ZP_WIN1_ON                   = $005C
CB_ZP_ROAD_TOP                  = $005E ; min(horizon_snes, crest_y) sky/road HDMA split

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
        register tmp, sp_len, rd_off, magic, prev_val
        register r_ctrl, r1_inv, car_x, r_width, co0, co1

        ; Ensure RAMBR = Bank $70 ($00)
        ibt     r0, #$00
        ramb

        ; Latch & mask spline_bank (& $7F so $85..$8F -> $05..$0F and $48..$6F stay linear)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::spline_bank)
        iwt     tmp, #$007F
        and     tmp
        sms     (CB_ZP_SPLINE_BANK), r0

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::spline_addr)
        sms     (CB_ZP_SPLINE_ADDR), r0

        lm      sp_len, (CB_SRAM_DESC_OFF + CB_DESC_SPLINE_LEN_OFF)
        moves   r0, sp_len
        bne     @splen_ok
        nop
        iwt     sp_len, #400
@splen_ok:
        sms     (CB_ZP_SPLINE_LEN), sp_len

        ; 1. Project 512-entry horizontal curve road_x (skip if spline & road_data_off unchanged!)
        lm      rd_off, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_data_off)
        lm      r0, (CB_SCR_X_CACHE_MAGIC)
        iwt     magic, #CB_SCR_CACHE_MAGIC_VAL
        cmp     magic
        bne     @x_cache_miss
        nop
        lms     r0, (CB_ZP_SPLINE_BANK)
        lm      prev_val, (CB_SCR_PREV_SP_BANK)
        cmp     prev_val
        bne     @x_cache_miss
        nop
        lms     r0, (CB_ZP_SPLINE_ADDR)
        lm      prev_val, (CB_SCR_PREV_SP_ADDR)
        cmp     prev_val
        bne     @x_cache_miss
        nop
        lms     r0, (CB_ZP_SPLINE_LEN)
        lm      prev_val, (CB_SCR_PREV_SP_LEN)
        cmp     prev_val
        bne     @x_cache_miss
        nop
        lm      prev_val, (CB_SCR_PREV_RDOFF)
        from    rd_off
        cmp     prev_val
        beq     @x_cache_hit
        nop

@x_cache_miss:
        lms     r0, (CB_ZP_SPLINE_BANK)
        sm      (CB_SCR_PREV_SP_BANK), r0
        lms     r0, (CB_ZP_SPLINE_ADDR)
        sm      (CB_SCR_PREV_SP_ADDR), r0
        lms     r0, (CB_ZP_SPLINE_LEN)
        sm      (CB_SCR_PREV_SP_LEN), r0
        sm      (CB_SCR_PREV_RDOFF), rd_off
        ibt     r0, #0
        sm      (CB_SCR_OFF_CACHE_MAGIC), r0    ; Invalidate ROAD0_H / ROAD1_H cache!
        call    cb_road_setup_x_data
        iwt     r0, #CB_SCR_CACHE_MAGIC_VAL
        sm      (CB_SCR_X_CACHE_MAGIC), r0
@x_cache_hit:

        ; 2. Compute Road 0 & Road 1 horizontal offsets in one fused cached pass
        ;    (Skip if ROAD_X was a cache HIT and (co0, co1, r1_inv) are unchanged!)
        ;    Road 0 (BG2) is LEFT (car_x + road_width), Road 1 (BG3) is RIGHT (car_x - road_width)
        ;    r1_inv = 1 for CB_ROAD_BOTH_P0_INV (5), CB_ROAD_BOTH_P1_INV (6), CB_ROAD_R1_SPLIT (8)
        lm      r_ctrl, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        sms     (CB_ZP_ROAD_CTRL), r_ctrl
        ibt     r1_inv, #0
        ibt     tmp, #CB_ROAD_BOTH_P0_INV
        from    r_ctrl
        cmp     tmp
        beq     @r1_is_inv
        nop
        ibt     tmp, #CB_ROAD_BOTH_P1_INV
        from    r_ctrl
        cmp     tmp
        beq     @r1_is_inv
        nop
        ibt     tmp, #CB_ROAD_R1_SPLIT
        from    r_ctrl
        cmp     tmp
        bne     @r1_inv_ready
        nop
@r1_is_inv:
        ibt     r1_inv, #1
@r1_inv_ready:
        lm      car_x, (CB_SRAM_DESC_OFF + CannonballSceneDesc::car_x)
        lm      r_width, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        from    car_x
        to      co0
        add     r_width                         ; co0 = car_x + road_width (Road 0 BG2 LEFT)
        from    car_x
        to      co1
        sub     r_width                         ; co1 = car_x - road_width (Road 1 BG3 RIGHT)

        lm      r0, (CB_SCR_OFF_CACHE_MAGIC)
        iwt     prev_val, #CB_SCR_CACHE_MAGIC_VAL
        cmp     prev_val
        bne     @off_cache_miss
        nop
        lm      prev_val, (CB_SCR_PREV_CO0)
        from    co0
        cmp     prev_val
        bne     @off_cache_miss
        nop
        lm      prev_val, (CB_SCR_PREV_CO1)
        from    co1
        cmp     prev_val
        bne     @off_cache_miss
        nop
        lm      prev_val, (CB_SCR_PREV_R1INV)
        from    r1_inv
        cmp     prev_val
        bne     @off_cache_miss
        nop
        lms     r0, (CB_ZP_ROAD_CTRL)
        lm      prev_val, (CB_SCR_PREV_RCTRL)
        cmp     prev_val
        beq     @off_cache_hit
        nop

@off_cache_miss:
        sm      (CB_SCR_PREV_CO0), co0
        sm      (CB_SCR_PREV_CO1), co1
        sm      (CB_SCR_PREV_R1INV), r1_inv
        lms     r0, (CB_ZP_ROAD_CTRL)
        sm      (CB_SCR_PREV_RCTRL), r0
        call    cb_road_do_dual_offset co0, co1, r1_inv
        iwt     r0, #CB_SCR_CACHE_MAGIC_VAL
        sm      (CB_SCR_OFF_CACHE_MAGIC), r0
@off_cache_hit:

        ; 4. Project elevation road_y, horizon_snes_y, scan_rows[192], clip_y[192], screen_cx[192]
        call    cb_road_project_y_and_clip

        ; 5. Emit double-buffered CH1..CH4 HDMA tables into CB_OUT[back_buf]
        call    cb_road_emit_hdma

        return
endfunction

.endif ; __CB_ROAD_PROJ_DEFINED__
