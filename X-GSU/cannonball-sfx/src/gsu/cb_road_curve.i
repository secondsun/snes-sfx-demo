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
; cb_road_read_spline_pair
; Reads signed 16-bit LE (dx, dy) spline entry at index r1 from ROM.
; Out-of-range indices (r1 < 0 or r1 >= spline_len) return default (0, $0100).
; In:       r1 = signed 16-bit spline segment index
; Out:      r2 = signed 16-bit dx
;           r3 = signed 16-bit dy
; Clobbers: r0, r2, r3, r4, r14, flags (sets ROMBR = CB_ZP_SPLINE_BANK)
; ------------------------------------------------------------------------------
function cb_road_read_spline_pair
        ; Check r1 < 0
        moves   r0, r1
        bmi     @sp_default
        nop

        ; Check r1 >= spline_len
        lms     r4, (CB_ZP_SPLINE_LEN)
        from    r1
        cmp     r4
        bge     @sp_default
        nop

        ; Set ROMBR = spline_bank & $7F (re-asserted because reciprocal_lookup_rom uses $03)
        lms     r0, (CB_ZP_SPLINE_BANK)
        romb

        ; r14 = spline_addr + (r1 << 2)
        from    r1
        add     r1
        add     r0                      ; r0 = r1 * 4
        lms     r4, (CB_ZP_SPLINE_ADDR)
        to      r14
        add     r4

        ; Read little-endian signed 16-bit dx -> r2, dy -> r3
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

        ; Lock 512-byte CBR onto cb_road_math.i leaf kernels ONCE per frame
        call    cb_road_warm_math_cache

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

        ; 3. Initialize 33-step spline walk state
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

@spline_outer:
        ; Read (xa, ya) at idx and (xb, yb) at idx + 1; advance idx += 2
        lms     r1, (CB_ZP_SPLINE_IDX)
        call    cb_road_read_spline_pair        ; r2 = xa, r3 = ya

        ; Sign-extend xa (r2) and add to 32-bit curve_x_total
        ibt     r4, #0
        moves   r0, r2
        bpl     @xa_pos
        nop
        ibt     r4, #<(-1)
@xa_pos:
        lms     r5, (CB_ZP_CXT_LO)
        lms     r6, (CB_ZP_CXT_HI)
        with    r5
        add     r2
        with    r6
        adc     r4
        sms     (CB_ZP_CXT_LO), r5
        sms     (CB_ZP_CXT_HI), r6

        ; Sign-extend ya (r3) and add to 32-bit curve_y_total
        ibt     r4, #0
        moves   r0, r3
        bpl     @ya_pos
        nop
        ibt     r4, #<(-1)
@ya_pos:
        lms     r5, (CB_ZP_CYT_LO)
        lms     r6, (CB_ZP_CYT_HI)
        with    r5
        add     r3
        with    r6
        adc     r4
        sms     (CB_ZP_CYT_LO), r5
        sms     (CB_ZP_CYT_HI), r6

        ; Read (xb, yb) at idx + 1 and advance idx += 2
        lms     r1, (CB_ZP_SPLINE_IDX)
        inc     r1
        move    r7, r1
        inc     r7
        sms     (CB_ZP_SPLINE_IDX), r7
        call    cb_road_read_spline_pair        ; r2 = xb, r3 = yb

        ; Sign-extend xb (r2) and add to curve_x_total
        ibt     r4, #0
        moves   r0, r2
        bpl     @xb_pos
        nop
        ibt     r4, #<(-1)
@xb_pos:
        lms     r5, (CB_ZP_CXT_LO)
        lms     r6, (CB_ZP_CXT_HI)
        with    r5
        add     r2
        with    r6
        adc     r4
        sms     (CB_ZP_CXT_LO), r5
        sms     (CB_ZP_CXT_HI), r6

        ; Sign-extend yb (r3) and add to curve_y_total
        ibt     r4, #0
        moves   r0, r3
        bpl     @yb_pos
        nop
        ibt     r4, #<(-1)
@yb_pos:
        lms     r5, (CB_ZP_CYT_LO)
        lms     r6, (CB_ZP_CYT_HI)
        with    r5
        add     r3
        with    r6
        adc     r4
        sms     (CB_ZP_CYT_LO), r5
        sms     (CB_ZP_CYT_HI), r6

        ; --- oroad_create_curve ---
        ; tx = curve_x_total >> 5 (signed 16-bit)
        lms     r1, (CB_ZP_CXT_HI)
        lms     r2, (CB_ZP_CXT_LO)
        .repeat 5
            with r1
            asr
            with r2
            ror
        .endrepeat
        sms     (CB_ZP_TX), r2

        ; ty = curve_y_total >> 5 (signed 16-bit)
        lms     r1, (CB_ZP_CYT_HI)
        lms     r2, (CB_ZP_CYT_LO)
        .repeat 5
            with r1
            asr
            with r2
            ror
        .endrepeat
        sms     (CB_ZP_TY), r2

        ; d0 = (tx * curve_y_dist) - (ty * curve_x_dist)
        lms     r6, (CB_ZP_CY_DIST)
        lms     r0, (CB_ZP_TX)
        to      r7
        lmult                                   ; r7:r4 = tx * curve_y_dist
        move    r8, r4

        lms     r6, (CB_ZP_CX_DIST)
        lms     r0, (CB_ZP_TY)
        to      r1
        lmult                                   ; r1:r4 = ty * curve_x_dist

        from    r8
        sub     r4
        sms     (CB_ZP_D0_LO), r0
        from    r7
        sbc     r1
        sms     (CB_ZP_D0_HI), r0

        ; d2 = ((tx * curve_x_dist) + (ty * curve_y_dist)) >> 7
        lms     r6, (CB_ZP_CX_DIST)
        lms     r0, (CB_ZP_TX)
        to      r7
        lmult                                   ; r7:r4 = tx * curve_x_dist
        move    r8, r4

        lms     r6, (CB_ZP_CY_DIST)
        lms     r0, (CB_ZP_TY)
        to      r1
        lmult                                   ; r1:r4 = ty * curve_y_dist

        from    r8
        to      r2
        add     r4
        from    r7
        to      r1
        adc     r1

        .repeat 7
            with r1
            asr
            with r2
            ror
        .endrepeat
        sms     (CB_ZP_D2_HI), r1
        sms     (CB_ZP_D2_LO), r2

        ; d1 = (d2 >> 7) + $0410
        .repeat 7
            with r1
            asr
            with r2
            ror
        .endrepeat
        iwt     r3, #$0410
        from    r2
        to      r3
        add     r3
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
        sub     r4                              ; r0 = curve_steps
        bpl     @chk_zero_steps
        nop
        iwt     r15, #@spline_done              ; if curve_steps < 0: break
        nop
@chk_zero_steps:
        bne     @steps_gt_zero
        nop
        iwt     r15, #@spline_next_iter         ; if curve_steps == 0: continue
        nop

@steps_gt_zero:
        move    r2, r0                          ; r2 = curve_steps (1..255)
        move    r9, r0                          ; save curve_steps in r9

        ; xinc = cdiv(curve_inc - curve_inc_old, curve_steps) via reciprocal_lookup_rom
        lms     r0, (CB_ZP_CURVE_INC)
        lms     r4, (CB_ZP_CURVE_INC_OLD)
        to      r1
        sub     r4
        call    cb_road_div_recip8              ; r3 = xinc

        ; Cached inner scanline interpolation (curve_steps + 1 steps)
        call    cb_road_interp_seg
        moves   r0, r3
        bne     @spline_done
        nop

        ; Commit curve_inc_old = curve_inc, curve_start = curve_end
        lms     r0, (CB_ZP_CURVE_INC)
        sms     (CB_ZP_CURVE_INC_OLD), r0
        lms     r0, (CB_ZP_CURVE_END)
        sms     (CB_ZP_CURVE_START), r0

@spline_next_iter:
        lms     r0, (CB_ZP_ITER_CNT)
        dec     r0
        sms     (CB_ZP_ITER_CNT), r0
        beq     @spline_done
        nop
        iwt     r15, #@spline_outer
        nop

@spline_done:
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

        ; 32-bit signed co0 = (car_x - road_width) << 7
        iwt     r6, #$0080
        from    r1
        to      r5
        lmult
        sms     (CB_ZP_D0_HI), r5
        sms     (CB_ZP_D0_LO), r4

        ; 32-bit signed co1 = (car_x + road_width) << 7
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

        ; Normal projected line: h0 = inc0_hi (r5), h1 = inc1_hi (r7)
        .repeat 6
            with r8
            asr
        .endrepeat
        from    r5
        add     r8
        stw     (r2)
        inc     r2
        inc     r2

        lms     r0, (CB_ZP_D1)
        moves   r0, r0
        bne     @dual_r1_inv
        nop
        from    r7
        add     r8
        bra     @dual_wr_r1
        nop
@dual_r1_inv:
        from    r7
        sub     r8
        bra     @dual_wr_r1
        nop

@dual_sentinel:
        ; Sentinel $3210: h_scroll = 0, x_off = $3210 >> 6 = 200 ($00C8)
        iwt     r8, #200
        from    r8
        stw     (r2)
        inc     r2
        inc     r2

        lms     r0, (CB_ZP_D1)
        moves   r0, r0
        beq     @dual_sent_pos
        nop
        iwt     r0, #$FF38                      ; -200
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
