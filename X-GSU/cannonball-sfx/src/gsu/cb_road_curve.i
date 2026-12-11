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
; single 512B cache window as cb_road_warm_math_cache and cb_road_sdiv32_16,
; with 1-copy inline sequential spline pair read + inlined cb_road_interp_seg!).
; In:       CB_ZP_SPLINE_*, CB_ZP_CX/CY_DIST, CB_ZP_CXT/CYT, CB_ZP_CURVE_*,
;           CB_ZP_SCANLINE, CB_ZP_ITER_CNT initialized; cache warmed.
; Out:      CB_SCR_ROAD_X populated
; Clobbers: r0..r9, r12, r13, r14, flags
; ------------------------------------------------------------------------------
function _cb_road_spline_walk_cached
@walk_loop:
        ; Read 2 consecutive (dx, dy) spline entries at idx & idx+1 into sum (r2, r3)
        ibt     r2, #0
        ibt     r3, #0
        lms     r1, (CB_ZP_SPLINE_IDX)
        lms     r0, (CB_ZP_SPLINE_BANK)
        romb
        lms     r6, (CB_ZP_SPLINE_LEN)
        lms     r7, (CB_ZP_SPLINE_ADDR)
        ibt     r12, #2
        move    r13, r15
        moves   r0, r1
        bmi     @w_def
        nop
        from    r1
        cmp     r6
        bge     @w_def
        nop
        from    r1
        add     r1
        add     r0
        to      r14
        add     r7
        to      r4
        getbl
        inc     r14
        with    r4
        getbh
        inc     r14
        to      r5
        getbl
        inc     r14
        with    r5
        getbh
        with    r2
        add     r4
        bra     @w_add_y
        nop
@w_def:
        iwt     r5, #$0100
@w_add_y:
        with    r3
        add     r5
        inc     r1
        loop
        nop
        sms     (CB_ZP_SPLINE_IDX), r1

        ; Accumulate (r2 -> CXT, r3 -> CYT) & shift >> 5 -> (r8 = tx, r9 = ty)
        ibt     r7, #CB_ZP_CXT_LO               ; ZP ptr: CXT ($000E/$0010), then CYT ($0012/$0014)
        move    r1, r2                          ; pass 0 value = dx_sum
@w_acc_loop:
        ibt     r4, #0
        moves   r0, r1
        bpl     @w_acc_pos
        nop
        dec     r4
@w_acc_pos:
        to      r5
        ldw     (r7)
        with    r5
        add     r1
        from    r5
        stw     (r7)
        inc     r7
        inc     r7
        to      r6
        ldw     (r7)
        with    r6
        adc     r4
        from    r6
        stw     (r7)
        ibt     r12, #5
        move    r13, r15
        with    r6
        asr
        with    r5
        ror
        loop
        nop
        inc     r7
        inc     r7
        ibt     r0, #CB_ZP_CYT_LO
        from    r7
        cmp     r0
        bne     @w_acc_done
        nop
        move    r8, r5                          ; r8 = tx = CXT >> 5
        move    r1, r3                          ; pass 1 value = dy_sum
        bra     @w_acc_loop
        nop
@w_acc_done:
        move    r9, r5                          ; r9 = ty = CYT >> 5

        ; d0 = (tx * curve_y_dist) - (ty * curve_x_dist)
        lms     r6, (CB_ZP_CY_DIST)
        from    r8
        to      r7
        lmult
        move    r5, r4
        lms     r6, (CB_ZP_CX_DIST)
        from    r9
        to      r1
        lmult
        from    r5
        sub     r4
        sms     (CB_ZP_D0_LO), r0
        from    r7
        sbc     r1
        sms     (CB_ZP_D0_HI), r0

        ; d2 = ((tx * curve_x_dist) + (ty * curve_y_dist)) >> 7  (r6 still = CX_DIST!)
        from    r8
        to      r7
        lmult
        move    r5, r4
        lms     r6, (CB_ZP_CY_DIST)
        from    r9
        to      r1
        lmult
        from    r5
        to      r2
        add     r4
        from    r7
        to      r1
        adc     r1

        ibt     r12, #7
        move    r13, r15
        with    r1
        asr
        with    r2
        ror
        loop
        nop
        sms     (CB_ZP_D2_HI), r1
        sms     (CB_ZP_D2_LO), r2

        ; d1 = (d2 >> 7) + $0410 -> r3
        ibt     r12, #7
        move    r13, r15
        with    r1
        asr
        with    r2
        ror
        loop
        nop
        iwt     r3, #$0410
        with    r3
        add     r2
        sms     (CB_ZP_D1), r3

        ; curve_inc = s16(cdiv(d0, d1))
        lms     r1, (CB_ZP_D0_HI)
        lms     r2, (CB_ZP_D0_LO)
        call    cb_road_sdiv32_16
        sms     (CB_ZP_CURVE_INC), r3

        ; curve_end = s16(cdiv(d2, d1) * 4)
        lms     r1, (CB_ZP_D2_HI)
        lms     r2, (CB_ZP_D2_LO)
        lms     r3, (CB_ZP_D1)
        call    cb_road_sdiv32_16
        from    r3
        add     r3
        add     r0
        sms     (CB_ZP_CURVE_END), r0

        ; curve_steps = curve_end - curve_start
        lms     r4, (CB_ZP_CURVE_START)
        sub     r4
        bmi     @walk_done
        nop
        beq     @walk_next
        nop
        move    r2, r0
        move    r9, r0

        ; xinc = cdiv(curve_inc - curve_inc_old, curve_steps) (fast-path 0!)
        lms     r0, (CB_ZP_CURVE_INC)
        lms     r4, (CB_ZP_CURVE_INC_OLD)
        to      r1
        sub     r4
        moves   r0, r1
        beq     @w_xinc0
        nop
        call    cb_road_div_recip8
        bra     @w_interp
        nop
@w_xinc0:
        ibt     r3, #0
@w_interp:
        call    cb_road_interp_seg
        moves   r0, r3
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
; Reads signed 16-bit LE (dx, dy) spline entry at index r1 from ROM.
; Out-of-range indices (r1 < 0 or r1 >= spline_len) return default (0, $0100).
; In:       r1 = signed 16-bit spline segment index
; Out:      r2 = signed 16-bit dx, r3 = signed 16-bit dy
; Clobbers: r0, r2, r3, r4, r14, flags (sets ROMBR = CB_ZP_SPLINE_BANK)
; ------------------------------------------------------------------------------
function cb_road_read_spline_pair
        moves   r0, r1
        bmi     @sp_default
        nop

        lms     r4, (CB_ZP_SPLINE_LEN)
        from    r1
        cmp     r4
        bge     @sp_default
        nop

        lms     r0, (CB_ZP_SPLINE_BANK)
        romb

        from    r1
        add     r1
        add     r0
        lms     r4, (CB_ZP_SPLINE_ADDR)
        to      r14
        add     r4

        to      r2
        getbl
        inc     r14
        with    r2
        getbh
        inc     r14

        to      r3
        getbl
        inc     r14
        with    r3
        getbh
        return

@sp_default:
        ibt     r2, #0
        iwt     r3, #$0100
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_fill_sentinel
; Fills road_x[0..511] ($70:C800..$70:CBFF) with sentinel $3210 in a cached leaf.
; Clobbers: r0, r1, r12, r13, flags
; ------------------------------------------------------------------------------
function _cb_road_fill_sentinel
        iwt     r1, #CB_SCR_ROAD_X
        iwt     r0, #$3210
        iwt     r12, #512
        cache
        move    r13, r15
        stw     (r1)
        inc     r1
        inc     r1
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
; Clobbers: r0..r9, r12, r13, r14, flags
; ------------------------------------------------------------------------------
function cb_road_setup_x_data
        ; 1. Fill road_x[0..511] with sentinel $3210 (512 words = 1024 B)
        call    _cb_road_fill_sentinel

        ; 2. Initial heading vector from start_idx and start_idx + 1
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_data_off)
        sms     (CB_ZP_SPLINE_IDX), r1
        call    cb_road_read_spline_pair        ; r2 = x0, r3 = y0
        move    r8, r2
        move    r9, r3

        lms     r1, (CB_ZP_SPLINE_IDX)
        inc     r1
        call    cb_road_read_spline_pair        ; r2 = x1, r3 = y1

        from    r8
        to      r8
        add     r2                              ; r8 = x = s16(x0 + x1)
        from    r9
        to      r9
        add     r3                              ; r9 = y = s16(y0 + y1)

        ; Save x, y temporarily in CB_ZP_TX / CB_ZP_TY while computing dist
        sms     (CB_ZP_TX), r8
        sms     (CB_ZP_TY), r9

        ; 32-bit unsigned x*x + y*y -> (r1:r2)
        move    r6, r8
        from    r8
        to      r5
        lmult                                   ; r5:r4 = x * x
        move    r7, r4                          ; r7 = lo(x*x)

        move    r6, r9
        from    r9
        to      r1
        lmult                                   ; r1:r4 = y * y

        from    r7
        to      r2
        add     r4                              ; r2 = lo(x*x + y*y)
        with    r1
        adc     r5                              ; r1 = hi(x*x + y*y)

        call    cb_road_isqrt32                 ; r3 = dist
        moves   r0, r3
        bne     @dist_ok
        nop
        ibt     r3, #1
@dist_ok:
        sms     (CB_ZP_D1), r3                  ; hold dist in CB_ZP_D1

        ; Lock 512-byte CBR onto [cb_road_spline_cache_start .. cb_road_spline_cache_end] ONCE!
        ; Note: cb_road_sdiv32_16 is at cb_road_spline_cache_start; execute `cache` inside it?
        ; Wait — call the 1-instruction cache prime right at cb_road_spline_cache_start!
        link    #4
        iwt     r15, #cb_road_spline_cache_prime
        nop

        ; curve_x_dist = s16(cdiv(x << 14, dist))
        ; Note: (x << 14) as 32-bit signed = ((x << 16) >> 2)
        lms     r1, (CB_ZP_TX)
        ibt     r2, #0
        with    r1
        asr
        with    r2
        ror
        with    r1
        asr
        with    r2
        ror
        lms     r3, (CB_ZP_D1)
        call    cb_road_sdiv32_16
        sms     (CB_ZP_CX_DIST), r3

        ; curve_y_dist = s16(cdiv(y << 14, dist))
        lms     r1, (CB_ZP_TY)
        ibt     r2, #0
        with    r1
        asr
        with    r2
        ror
        with    r1
        asr
        with    r2
        ror
        lms     r3, (CB_ZP_D1)
        call    cb_road_sdiv32_16
        sms     (CB_ZP_CY_DIST), r3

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
; In:       r1 = car_x - road_width (Road 0 car_offset)
;           r2 = car_x + road_width (Road 1 car_offset)
;           r3 = Road 1 invert flag (0 = normal, 1 = invert x_off)
; Out:      CB_SCR_ROAD0_H[0..511] and CB_SCR_ROAD1_H[0..511] populated
; Clobbers: r0..r9, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_road_do_dual_offset
        sms     (CB_ZP_D1), r3                  ; Road 1 invert flag

        ; 32-bit signed co0 = (car_x + road_width) * 117 (exact 0.80x SNES at y_bg2*2 = 0.875*z16!)
        iwt     r6, #117
        from    r1
        to      r5
        lmult
        sms     (CB_ZP_D0_HI), r5
        sms     (CB_ZP_D0_LO), r4

        ; 32-bit signed co1 = (car_x - road_width) * 117
        from    r2
        to      r5
        lmult
        sms     (CB_ZP_D2_HI), r5
        sms     (CB_ZP_D2_LO), r4

        iwt     r1, #CB_SCR_ROAD_X              ; &road_x[0]
        iwt     r2, #CB_SCR_ROAD0_H             ; &road0_h[0]
        iwt     r3, #CB_SCR_ROAD1_H             ; &road1_h[0]
        ibt     r4, #0                          ; inc0_lo
        ibt     r5, #0                          ; inc0_hi
        ibt     r6, #0                          ; inc1_lo
        ibt     r7, #0                          ; inc1_hi

        iwt     r12, #512
        cache
        move    r13, r15
        to      r8
        ldw     (r1)
        inc     r1
        inc     r1

        ; Check sentinel $3210 before shifting r8
        iwt     r9, #$3210
        from    r8
        cmp     r9
        beq     @dual_sentinel
        nop

        ; Normal projected line: scale curve deflection (road_x >> 6) by 0.8125x (13/16,
        ; matching 256/320 = 0.80x SNES screen width) and apply ORoad::output_hscroll negation.
        .repeat 6
            with r8
            asr
        .endrepeat
        move    r9, r8
        with    r9
        asr
        with    r9
        asr                                     ; r9 = x_off >> 2
        with    r8
        sub     r9                              ; r8 = 0.75 * x_off
        with    r9
        asr
        with    r9
        asr                                     ; r9 = x_off >> 4
        with    r8
        add     r9                              ; r8 = 0.8125 * x_off (0.80x SNES!)
        from    r5
        sub     r8
        stw     (r2)
        inc     r2
        inc     r2

        lms     r0, (CB_ZP_D1)
        moves   r0, r0
        bne     @dual_r1_inv
        nop
        from    r7
        sub     r8
        bra     @dual_wr_r1
        nop
@dual_r1_inv:
        from    r7
        add     r8
        bra     @dual_wr_r1
        nop

@dual_sentinel:
        ; Sentinel $3210: h_scroll = 0, -0.80 * ($3210 >> 6) = -160 ($FF60)
        iwt     r8, #$FF60                      ; -160
        from    r8
        stw     (r2)
        inc     r2
        inc     r2

        lms     r0, (CB_ZP_D1)
        moves   r0, r0
        beq     @dual_sent_pos
        nop
        iwt     r0, #160                        ; +160 when Road 1 inverted
        bra     @dual_wr_r1
        nop
@dual_sent_pos:
        move    r0, r8

@dual_wr_r1:
        stw     (r3)
        inc     r3
        inc     r3

        ; Step 32-bit accumulators inc0 += co0, inc1 += co1
        lms     r9, (CB_ZP_D0_LO)
        with    r4
        add     r9
        lms     r9, (CB_ZP_D0_HI)
        with    r5
        adc     r9

        lms     r9, (CB_ZP_D2_LO)
        with    r6
        add     r9
        lms     r9, (CB_ZP_D2_HI)
        with    r7
        adc     r9

        loop
        nop

        return
endfunction

.endif ; __CB_ROAD_CURVE_DEFINED__
