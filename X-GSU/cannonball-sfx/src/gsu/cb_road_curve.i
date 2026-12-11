; ==============================================================================
; cb_road_curve.i — Clean-Room FX3 ORoad Spline Curve & Horizontal Offset Engine
;
; Mirrors tools/gen_golden_vectors.py:
;   - oroad_create_curve
;   - oroad_setup_x_data
;   - oroad_do_road_offset
; ==============================================================================

.ifndef ::__CB_ROAD_CURVE_DEFINED__
::__CB_ROAD_CURVE_DEFINED__ = 1

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; _cb_road_spline_walk_cached
; 100%-512B-cached 33-iteration ORoad spline walk (resides inside the same
; single 512B cache window as cb_road_spline_cache_prime and cb_road_sdiv32_16,
; with 1-copy inline sequential spline pair read + inlined cb_road_interp_seg!).
; In:       CB_ZP_SPLINE_*, CB_ZP_CX/CY_DIST, CB_ZP_CXT/CYT, CB_ZP_CURVE_*,
;           CB_ZP_SCANLINE, CB_ZP_ITER_CNT initialized; cache warmed.
; Out:      CB_SCR_ROAD_X populated
; Clobbers: r0, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_road_spline_walk_cached
        register mul_b = r6, mul_lo = r4
        register sp_idx, dx_sum, dy_sum, sp_len, sp_addr, elem_dx, elem_dy
        register acc_ptr, acc_val, acc_sext, acc_lo, acc_hi
        register tx, ty, p_hi, p_lo, q_hi
        register d2_hi, d2_lo, d1, d0_hi, d0_lo
        register curve_inc, curve_end, steps, diff, xinc, term, tmp

@walk_loop:
        ; Read 2 consecutive (dx, dy) spline entries at idx & idx+1 into sum (dx_sum, dy_sum)
        ibt     dx_sum, #0
        ibt     dy_sum, #0
        lms     sp_idx, (CB_ZP_SPLINE_IDX)
        lms     r0, (CB_ZP_SPLINE_BANK)
        romb
        lms     sp_len, (CB_ZP_SPLINE_LEN)
        lms     sp_addr, (CB_ZP_SPLINE_ADDR)
        ibt     r12, #2
        move    r13, r15
        moves   r0, sp_idx
        bmi     @w_def
        nop
        from    sp_idx
        cmp     sp_len
        bge     @w_def
        nop
        from    sp_idx
        add     sp_idx
        add     r0
        to      r14
        add     sp_addr
        to      elem_dx
        getbl
        inc     r14
        with    elem_dx
        getbh
        inc     r14
        to      elem_dy
        getbl
        inc     r14
        with    elem_dy
        getbh
        with    dx_sum
        add     elem_dx
        bra     @w_add_y
        nop
@w_def:
        iwt     elem_dy, #$0100
@w_add_y:
        with    dy_sum
        add     elem_dy
        inc     sp_idx
        loop
        nop
        sms     (CB_ZP_SPLINE_IDX), sp_idx

        ; Accumulate (dx_sum -> CXT, dy_sum -> CYT) & shift >> 5 -> (tx, ty)
        ibt     acc_ptr, #CB_ZP_CXT_LO          ; ZP ptr: CXT ($000E/$0010), then CYT ($0012/$0014)
        move    acc_val, dx_sum                 ; pass 0 value = dx_sum
@w_acc_loop:
        ibt     acc_sext, #0
        moves   r0, acc_val
        bpl     @w_acc_pos
        nop
        dec     acc_sext
@w_acc_pos:
        to      acc_lo
        ldw     (acc_ptr)
        with    acc_lo
        add     acc_val
        from    acc_lo
        stw     (acc_ptr)
        inc     acc_ptr
        inc     acc_ptr
        to      acc_hi
        ldw     (acc_ptr)
        with    acc_hi
        adc     acc_sext
        from    acc_hi
        stw     (acc_ptr)
        ibt     r12, #5
        move    r13, r15
        with    acc_hi
        asr
        with    acc_lo
        ror
        loop
        nop
        inc     acc_ptr
        inc     acc_ptr
        ibt     r0, #CB_ZP_CYT_LO
        from    acc_ptr
        cmp     r0
        bne     @w_acc_done
        nop
        move    tx, acc_lo                      ; tx = CXT >> 5
        move    acc_val, dy_sum                 ; pass 1 value = dy_sum
        bra     @w_acc_loop
        nop
@w_acc_done:
        move    ty, acc_lo                      ; ty = CYT >> 5

        ; d0 = (tx * curve_y_dist) - (ty * curve_x_dist)
        lms     mul_b, (CB_ZP_CY_DIST)
        from    tx
        to      p_hi
        lmult
        move    p_lo, mul_lo
        lms     mul_b, (CB_ZP_CX_DIST)
        from    ty
        to      q_hi
        lmult
        from    p_lo
        sub     mul_lo
        sms     (CB_ZP_D0_LO), r0
        from    p_hi
        sbc     q_hi
        sms     (CB_ZP_D0_HI), r0

        ; d2 = ((tx * curve_x_dist) + (ty * curve_y_dist)) >> 7  (mul_b still = CX_DIST!)
        from    tx
        to      p_hi
        lmult
        move    p_lo, mul_lo
        lms     mul_b, (CB_ZP_CY_DIST)
        from    ty
        to      q_hi
        lmult
        from    p_lo
        to      d2_lo
        add     mul_lo
        from    p_hi
        to      d2_hi
        adc     q_hi

        ibt     r12, #7
        move    r13, r15
        with    d2_hi
        asr
        with    d2_lo
        ror
        loop
        nop
        sms     (CB_ZP_D2_HI), d2_hi
        sms     (CB_ZP_D2_LO), d2_lo

        ; d1 = (d2 >> 7) + $0410
        ibt     r12, #7
        move    r13, r15
        with    d2_hi
        asr
        with    d2_lo
        ror
        loop
        nop
        iwt     d1, #$0410
        with    d1
        add     d2_lo
        sms     (CB_ZP_D1), d1

        ; curve_inc = s16(cdiv(d0, d1))
        lms     d0_hi, (CB_ZP_D0_HI)
        lms     d0_lo, (CB_ZP_D0_LO)
        call    cb_road_sdiv32_16 d0_hi, d0_lo, d1 : curve_inc
        sms     (CB_ZP_CURVE_INC), curve_inc

        ; curve_end = s16(cdiv(d2, d1) * 4)
        lms     d2_hi, (CB_ZP_D2_HI)
        lms     d2_lo, (CB_ZP_D2_LO)
        lms     d1, (CB_ZP_D1)
        call    cb_road_sdiv32_16 d2_hi, d2_lo, d1 : curve_end
        from    curve_end
        add     curve_end
        add     r0
        sms     (CB_ZP_CURVE_END), r0

        ; curve_steps = curve_end - curve_start
        lms     tmp, (CB_ZP_CURVE_START)
        sub     tmp
        bmi     @walk_done
        nop
        beq     @walk_next
        nop
        move    steps, r0

        ; xinc = cdiv(curve_inc - curve_inc_old, curve_steps) (fast-path 0!)
        lms     r0, (CB_ZP_CURVE_INC)
        lms     tmp, (CB_ZP_CURVE_INC_OLD)
        to      diff
        sub     tmp
        moves   r0, diff
        beq     @w_xinc0
        nop
        call    cb_road_div_recip8 diff, steps : xinc
        bra     @w_interp
        nop
@w_xinc0:
        ibt     xinc, #0
@w_interp:
        call    cb_road_interp_seg xinc, steps : term
        moves   r0, term
        bne     @walk_done
        nop

        lms     r0, (CB_ZP_CURVE_INC)
        sms     (CB_ZP_CURVE_INC_OLD), r0
        lms     r0, (CB_ZP_CURVE_END)
        sms     (CB_ZP_CURVE_START), r0

@walk_next:
        lms     r0, (CB_ZP_ITER_CNT)
        dec     r0
        sms     (CB_ZP_ITER_CNT), r0
        beq     @walk_done
        nop
        iwt     r15, #@walk_loop
        nop

@walk_done:
        return
endfunction

cb_road_spline_cache_end:
.export cb_road_spline_cache_end

; ------------------------------------------------------------------------------
; cb_road_read_spline_pair (resides outside 512B spline-walk window — cold init)
; Reads signed 16-bit LE (dx, dy) spline entry at index idx from ROM.
; Out-of-range indices (idx < 0 or idx >= spline_len) return default (0, $0100).
; In:       idx = signed 16-bit spline segment index
; Out:      dy = signed 16-bit dy (primary return), r2 = signed 16-bit dx
; Clobbers: r0, r2, r14, allocated registers, flags (sets ROMBR = CB_ZP_SPLINE_BANK)
; ------------------------------------------------------------------------------
function cb_road_read_spline_pair idx : dy
        register dx = r2, tmp

        moves   r0, idx
        bmi     @sp_default
        nop

        lms     tmp, (CB_ZP_SPLINE_LEN)
        from    idx
        cmp     tmp
        bge     @sp_default
        nop

        lms     r0, (CB_ZP_SPLINE_BANK)
        romb

        from    idx
        add     idx
        add     r0
        lms     tmp, (CB_ZP_SPLINE_ADDR)
        to      r14
        add     tmp

        to      dx
        getbl
        inc     r14
        with    dx
        getbh
        inc     r14

        to      dy
        getbl
        inc     r14
        with    dy
        getbh
        return  dy

@sp_default:
        ibt     dx, #0
        iwt     dy, #$0100
        return  dy
endfunction

; ------------------------------------------------------------------------------
; _cb_road_fill_sentinel
; Fills road_x[0..511] ($70:C800..$70:CBFF) with sentinel $3210 in a cached leaf.
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_road_fill_sentinel
        register ptr

        iwt     ptr, #CB_SCR_ROAD_X
        iwt     r0, #$3210
        iwt     r12, #512
        cache
        move    r13, r15
        stw     (ptr)
        inc     ptr
        inc     ptr
        loop
        nop
        return
endfunction

; ------------------------------------------------------------------------------
; cb_road_setup_x_data
; Projects 512-entry road_x curve array at CB_SCR_ROAD_X ($70:C800..$70:CBFF).
; Matches gen_golden_vectors.py::oroad_setup_x_data & oroad_create_curve.
; In:       ZP spline fields & CannonballSceneDesc::road_data_off populated
; Out:      CB_SCR_ROAD_X[0..511] populated
; Clobbers: r0, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_road_setup_x_data
        register mul_b = r6, mul_lo = r4
        register sp_idx, x_acc, y_acc, y_val
        register xx_hi, xx_lo, sum_hi, sum_lo, dist
        register num_hi, num_lo, res_dist

        ; 1. Fill road_x[0..511] with sentinel $3210 (512 words = 1024 B)
        call    _cb_road_fill_sentinel

        ; 2. Initial heading vector from start_idx and start_idx + 1
        lm      sp_idx, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_data_off)
        sms     (CB_ZP_SPLINE_IDX), sp_idx
        call    cb_road_read_spline_pair sp_idx : y_acc ; r2 = x0, y_acc = y0
        move    x_acc, r2

        lms     sp_idx, (CB_ZP_SPLINE_IDX)
        inc     sp_idx
        call    cb_road_read_spline_pair sp_idx : y_val ; r2 = x1, y_val = y1

        with    x_acc
        add     r2                              ; x_acc = s16(x0 + x1)
        with    y_acc
        add     y_val                           ; y_acc = s16(y0 + y1)

        ; Save x, y temporarily in CB_ZP_TX / CB_ZP_TY while computing dist
        sms     (CB_ZP_TX), x_acc
        sms     (CB_ZP_TY), y_acc

        ; 32-bit unsigned x*x + y*y -> (sum_hi:sum_lo)
        move    mul_b, x_acc
        from    x_acc
        to      xx_hi
        lmult                                   ; xx_hi:mul_lo = x * x
        move    xx_lo, mul_lo                   ; xx_lo = lo(x*x)

        move    mul_b, y_acc
        from    y_acc
        to      sum_hi
        lmult                                   ; sum_hi:mul_lo = y * y

        from    xx_lo
        to      sum_lo
        add     mul_lo                          ; sum_lo = lo(x*x + y*y)
        with    sum_hi
        adc     xx_hi                           ; sum_hi = hi(x*x + y*y)

        call    cb_road_isqrt32 sum_hi, sum_lo : dist
        moves   r0, dist
        bne     @dist_ok
        nop
        ibt     dist, #1
@dist_ok:
        sms     (CB_ZP_D1), dist                ; hold dist in CB_ZP_D1

        ; Lock 512-byte CBR onto [cb_road_spline_cache_start .. cb_road_spline_cache_end] ONCE!
        link    #4
        iwt     r15, #cb_road_spline_cache_prime
        nop

        ; curve_x_dist = s16(cdiv(x << 14, dist))
        ; Note: (x << 14) as 32-bit signed = ((x << 16) >> 2)
        lms     num_hi, (CB_ZP_TX)
        ibt     num_lo, #0
        with    num_hi
        asr
        with    num_lo
        ror
        with    num_hi
        asr
        with    num_lo
        ror
        lms     dist, (CB_ZP_D1)
        call    cb_road_sdiv32_16 num_hi, num_lo, dist : res_dist
        sms     (CB_ZP_CX_DIST), res_dist

        ; curve_y_dist = s16(cdiv(y << 14, dist))
        lms     num_hi, (CB_ZP_TY)
        ibt     num_lo, #0
        with    num_hi
        asr
        with    num_lo
        ror
        with    num_hi
        asr
        with    num_lo
        ror
        lms     dist, (CB_ZP_D1)
        call    cb_road_sdiv32_16 num_hi, num_lo, dist : res_dist
        sms     (CB_ZP_CY_DIST), res_dist

        ; 3. Initialize 33-step spline walk state & run 100%-512B-cached walk!
        ibt     r0, #0
        sms     (CB_ZP_CXT_LO), r0
        sms     (CB_ZP_CXT_HI), r0
        sms     (CB_ZP_CYT_LO), r0
        sms     (CB_ZP_CYT_HI), r0
        sms     (CB_ZP_CURVE_START), r0
        sms     (CB_ZP_CURVE_INC_OLD), r0
        iwt     r0, #447                        ; $037E // 2 = 447
        sms     (CB_ZP_SCANLINE), r0
        ibt     r0, #$21                        ; 33 iterations
        sms     (CB_ZP_ITER_CNT), r0

        call    _cb_road_spline_walk_cached
        return
endfunction

; ------------------------------------------------------------------------------
; cb_road_do_dual_offset
; Fused 512-entry cached pass computing BOTH road0_h ($70:CC00) and road1_h
; ($70:D000) from road_x ($70:C800), reading & shifting road_x[i] >> 6 only once.
; Matches gen_golden_vectors.py::oroad_do_road_offset for Road 0 & Road 1.
; In:       co0    = car_x + road_width (Road 0 car_offset)
;           co1    = car_x - road_width (Road 1 car_offset)
;           r1_inv = Road 1 invert flag (0 = normal, 1 = invert x_off)
; Out:      CB_SCR_ROAD0_H[0..511] and CB_SCR_ROAD1_H[0..511] populated
; Clobbers: r0, r4, r6, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_road_do_dual_offset co0, co1, r1_inv
        register mul_b = r6, mul_lo = r4, prod_hi
        register ptr_x, ptr_r0, ptr_r1
        register inc0_lo, inc0_hi, inc1_lo, inc1_hi
        register cur_x, tmp

        sms     (CB_ZP_D1), r1_inv              ; Road 1 invert flag

        ; 32-bit signed co0 = (car_x + road_width) * 117 (exact 0.80x SNES at y_bg2*2 = 0.875*z16!)
        iwt     mul_b, #117
        from    co0
        to      prod_hi
        lmult
        sms     (CB_ZP_D0_HI), prod_hi
        sms     (CB_ZP_D0_LO), mul_lo

        ; 32-bit signed co1 = (car_x - road_width) * 117
        from    co1
        to      prod_hi
        lmult
        sms     (CB_ZP_D2_HI), prod_hi
        sms     (CB_ZP_D2_LO), mul_lo

        iwt     ptr_x, #CB_SCR_ROAD_X           ; &road_x[0]
        iwt     ptr_r0, #CB_SCR_ROAD0_H         ; &road0_h[0]
        iwt     ptr_r1, #CB_SCR_ROAD1_H         ; &road1_h[0]
        ibt     inc0_lo, #0
        ibt     inc0_hi, #0
        ibt     inc1_lo, #0
        ibt     inc1_hi, #0

        iwt     r12, #512
        cache
        move    r13, r15
        to      cur_x
        ldw     (ptr_x)
        inc     ptr_x
        inc     ptr_x

        ; Check sentinel $3210 before shifting cur_x
        iwt     tmp, #$3210
        from    cur_x
        cmp     tmp
        beq     @dual_sentinel
        nop

        ; Normal projected line: scale curve deflection (road_x >> 6) by 0.8125x (13/16,
        ; matching 256/320 = 0.80x SNES screen width) and apply ORoad::output_hscroll negation.
        .repeat 6
            with cur_x
            asr
        .endrepeat
        move    tmp, cur_x
        with    tmp
        asr
        with    tmp
        asr                                     ; tmp = x_off >> 2
        with    cur_x
        sub     tmp                             ; cur_x = 0.75 * x_off
        with    tmp
        asr
        with    tmp
        asr                                     ; tmp = x_off >> 4
        with    cur_x
        add     tmp                             ; cur_x = 0.8125 * x_off (0.80x SNES!)
        from    inc0_hi
        sub     cur_x
        stw     (ptr_r0)
        inc     ptr_r0
        inc     ptr_r0

        lms     r0, (CB_ZP_D1)
        moves   r0, r0
        bne     @dual_r1_inv
        nop
        from    inc1_hi
        sub     cur_x
        bra     @dual_wr_r1
        nop
@dual_r1_inv:
        from    inc1_hi
        add     cur_x
        bra     @dual_wr_r1
        nop

@dual_sentinel:
        ; Sentinel $3210: h_scroll = 0, -0.80 * ($3210 >> 6) = -160 ($FF60)
        iwt     cur_x, #$FF60                   ; -160
        from    cur_x
        stw     (ptr_r0)
        inc     ptr_r0
        inc     ptr_r0

        lms     r0, (CB_ZP_D1)
        moves   r0, r0
        beq     @dual_sent_pos
        nop
        iwt     r0, #160                        ; +160 when Road 1 inverted
        bra     @dual_wr_r1
        nop
@dual_sent_pos:
        move    r0, cur_x

@dual_wr_r1:
        stw     (ptr_r1)
        inc     ptr_r1
        inc     ptr_r1

        ; Step 32-bit accumulators inc0 += co0, inc1 += co1
        lms     tmp, (CB_ZP_D0_LO)
        with    inc0_lo
        add     tmp
        lms     tmp, (CB_ZP_D0_HI)
        with    inc0_hi
        adc     tmp

        lms     tmp, (CB_ZP_D2_LO)
        with    inc1_lo
        add     tmp
        lms     tmp, (CB_ZP_D2_HI)
        with    inc1_hi
        adc     tmp

        loop
        nop

        return
endfunction

.endif ; __CB_ROAD_CURVE_DEFINED__
