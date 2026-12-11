; ==============================================================================
; cb_road_math.i — Clean-Room FX3 Fixed-Point & Integer Division Helpers for ORoad
;
; Included inside cb_road_setup_x_data's single 512-byte CBR window so all hot
; leaf loops (isqrt32, sdiv32_16, div_recip8, interp_seg) execute in 1-cycle
; instruction cache residency with zero per-call cache flushes!
; ==============================================================================

.ifndef ::__CB_ROAD_MATH_DEFINED__
::__CB_ROAD_MATH_DEFINED__ = 1

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; Cold/Non-Loop Road Math Helpers (Reside OUTSIDE the 512B spline-walk window)
; ------------------------------------------------------------------------------

; ------------------------------------------------------------------------------
; cb_road_isqrt32
; Exact 16-iteration restoring binary integer square root matching math.isqrt().
; Called ONCE per road_x miss (before spline walk cache warm).
; In:       r1 = n_hi, r2 = n_lo
; Out:      r3 = floor(sqrt(N))
; Clobbers: r0..r7, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_road_isqrt32
        ibt     r3, #0
        ibt     r4, #0
        ibt     r5, #0

        iwt     r12, #16
        move    r13, r15
        with    r2
        add     r2
        with    r1
        adc     r1
        with    r5
        adc     r5
        with    r4
        adc     r4

        with    r2
        add     r2
        with    r1
        adc     r1
        with    r5
        adc     r5
        with    r4
        adc     r4

        with    r3
        add     r3

        ibt     r6, #0
        from    r3
        to      r7
        add     r3
        with    r6
        adc     #0
        with    r7
        or      #1

        from    r5
        sub     r7
        move    r7, r0
        from    r4
        sbc     r6
        bcc     @isqrt_skip
        nop
        move    r4, r0
        move    r5, r7
        inc     r3
@isqrt_skip:
        loop
        nop

        return
endfunction

; ------------------------------------------------------------------------------
; cb_road_div_recip8
; Fast exact signed 16-by-8 truncating division cdiv(num16, steps8) for steps8
; in 1..255 using gsu_recip.i::reciprocal_lookup_rom + 1-step remainder check.
; In:       r1 = signed 16-bit dividend, r2 = unsigned 8-bit divisor (1..255)
; Out:      r3 = signed 16-bit quotient cdiv(r1, r2)
; Clobbers: r0..r8, r14, flags (sets ROMBR = $03)
; ------------------------------------------------------------------------------
function cb_road_div_recip8
        moves   r0, r1
        beq     @dr8_zero
        nop
        moves   r0, r2
        bne     @dr8_nz
        nop
@dr8_zero:
        ibt     r3, #0
        return

@dr8_nz:
        move    r8, r1
        moves   r0, r1
        bpl     @dr8_abs_ok
        nop
        with    r1
        not
        inc     r1
@dr8_abs_ok:

        ibt     r3, #1
        from    r2
        cmp     r3
        bne     @dr8_chk2
        nop
        move    r5, r1
        bra     @dr8_apply_sign
        nop

@dr8_chk2:
        ibt     r3, #2
        from    r2
        cmp     r3
        bne     @dr8_lut
        nop
        from    r1
        to      r5
        lsr
        bra     @dr8_apply_sign
        nop

@dr8_lut:
        reciprocal_lookup_rom r2, r6
        from    r1
        to      r5
        lmult

        move    r6, r2
        from    r5
        lmult

        from    r1
        cmp     r4
        bcs     @dr8_chk_inc
        nop
        dec     r5
        bra     @dr8_apply_sign
        nop

@dr8_chk_inc:
        from    r1
        sub     r4
        cmp     r2
        bcc     @dr8_apply_sign
        nop
        inc     r5

@dr8_apply_sign:
        moves   r0, r8
        bpl     @dr8_pos
        nop
        from    r5
        not
        add     #1
        move    r3, r0
        return

@dr8_pos:
        move    r3, r5
        return
endfunction

; ------------------------------------------------------------------------------
; cb_road_interp_seg (inlined by sfx-optimizer inside _cb_road_spline_walk_cached)
; Cached inner scanline curve segment stepper (up to 133 steps per segment).
; In:       r3 = xinc, r9 = curve_steps
; Out:      r3 = 0 (continue outer walk) or 1 (done/terminated)
; Clobbers: r0..r9, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_road_interp_seg
        move    r12, r9
        inc     r12                             ; r12 = curve_steps + 1
        lms     r5, (CB_ZP_CURVE_INC_OLD)       ; r5 = cur_x
        lms     r7, (CB_ZP_SCANLINE)            ; r7 = scanline (447..0)

        from    r7
        add     r7
        iwt     r4, #CB_SCR_ROAD_X
        to      r1
        add     r4

        iwt     r6, #$CE00                      ; -$3200
        iwt     r8, #$3200                      ; +$3200

        move    r13, r15
        from    r5
        to      r5
        add     r3

        from    r5
        cmp     r6
        blt     @seg_term
        nop
        from    r8
        cmp     r5
        blt     @seg_term
        nop

        from    r5
        stw     (r1)
        dec     r1
        dec     r1
        dec     r7
        bmi     @seg_term
        nop

        loop
        nop

        sms     (CB_ZP_SCANLINE), r7
        ibt     r3, #0
        return

@seg_term:
        ibt     r3, #1
        return
endfunction

; ==============================================================================
; Single 512B-Cached Spline-Walk Window (spans cb_road_math.i -> cb_road_curve.i)
; Houses: cb_road_sdiv32_16 + _cb_road_spline_walk_cached (with inlined interp_seg
;         & inline pair read, <= 512 B!)
; ==============================================================================
.align 16
cb_road_spline_cache_start:
.export cb_road_spline_cache_start
cb_road_spline_cache_prime:
        cache
        jmp     r11
        nop

; ------------------------------------------------------------------------------
; cb_road_sdiv32_16
; Exact C++/68000 truncating signed 32-by-16 integer division: s16(cdiv(num, den)).
; Fast-paths num == 0 in 5 cycles (eliminates 33 divisions on straightaways!).
; In:       r1 = num_hi, r2 = num_lo, r3 = den
; Out:      r3 = signed 16-bit quotient s16(cdiv(num, den)) (0 if den == 0)
; Clobbers: r0..r8, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_road_sdiv32_16
        from    r1
        or      r2
        beq     @sdiv_ret0
        nop
        moves   r0, r3
        bne     @sdiv_nz
        nop
@sdiv_ret0:
        ibt     r3, #0
        return

@sdiv_nz:
        from    r1
        to      r8
        xor     r3

        moves   r0, r1
        bpl     @num_pos
        nop
        with    r2
        not
        with    r1
        not
        with    r2
        add     #1
        with    r1
        adc     #0
@num_pos:

        moves   r0, r3
        bpl     @den_pos
        nop
        with    r3
        not
        inc     r3
@den_pos:

        from    r1
        cmp     r3
        bcc     @rem_ready
        nop

        ibt     r4, #0
        ibt     r12, #16
        move    r13, r15
        with    r1
        add     r1
        with    r4
        adc     r4
        bcs     @hi_sub
        nop
        from    r4
        cmp     r3
        bcc     @hi_next
        nop
@hi_sub:
        with    r4
        sub     r3
@hi_next:
        loop
        nop
        move    r1, r4

@rem_ready:
        move    r4, r1
        ibt     r5, #0
        ibt     r12, #16
        move    r13, r15
        with    r5
        add     r5
        with    r2
        add     r2
        with    r4
        adc     r4
        bcs     @lo_sub
        nop
        from    r4
        cmp     r3
        bcc     @lo_next
        nop
@lo_sub:
        with    r4
        sub     r3
        inc     r5
@lo_next:
        loop
        nop

        moves   r0, r8
        bpl     @quo_pos
        nop
        from    r5
        not
        add     #1
        move    r3, r0
        return

@quo_pos:
        move    r3, r5
        return
endfunction

.endif ; __CB_ROAD_MATH_DEFINED__
